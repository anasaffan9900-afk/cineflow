"""Offline movie/folder scanner and cached thumbnail generator for CineFlow 60."""

from __future__ import annotations

import hashlib
import json
import os
import re
import subprocess
import threading
from collections import deque
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import Any

from PySide6.QtCore import QThread, Signal

VIDEO_EXTS = {
    ".mkv", ".mp4", ".avi", ".mov", ".webm", ".m4v", ".flv", ".ts", ".m2ts", ".wmv", ".mpg", ".mpeg"
}
SKIP_DIR_NAMES = {
    "$recycle.bin",
    "system volume information",
    "windows",
    "program files",
    "program files (x86)",
    "programdata",
    "appdata",
    "node_modules",
    ".git",
    "__pycache__",
    ".venv",
    "venv",
    "thumb_cache",
    "cineflow_mobile_exports",
}
MOBILE_EXPORT_SUFFIX_RE = re.compile(r"_(?:24|48|60)fps_mobile$", re.IGNORECASE)
NO_WINDOW = getattr(subprocess, "CREATE_NO_WINDOW", 0)


def natural_sort_key(text: str) -> list[Any]:
    """Sort titles naturally so Episode 2 comes before Episode 10."""
    return [int(part) if part.isdigit() else part.lower() for part in re.split(r"(\d+)", text)]


def format_size(num_bytes: int) -> str:
    """Format byte size into MB or GB."""
    if num_bytes <= 0:
        return "0 MB"
    gb = num_bytes / (1024 ** 3)
    if gb >= 1.0:
        return f"{gb:.2f} GB"
    return f"{num_bytes / (1024 ** 2):.0f} MB"


def default_scan_roots() -> list[Path]:
    """Return user video libraries and secondary drives (e.g. D:\\) for auto-discovery."""
    roots: list[Path] = []
    seen: set[str] = set()

    def _add(p: Path) -> None:
        try:
            if p.exists() and p.is_dir():
                key = str(p.resolve()).lower()
                if key not in seen:
                    seen.add(key)
                    roots.append(p)
        except Exception:
            pass

    home = Path.home()
    for sub in ("Videos", "Downloads", "Desktop"):
        _add(home / sub)

    # Scan non-OS fixed/removable drives (like D:\, E:\) cleanly.
    sys_drive = os.environ.get("SystemDrive", "C:").rstrip("\\/").upper()
    for letter in "DEFGHIJKLMNOPQRSTUVWXYZ":
        if f"{letter}:" == sys_drive:
            continue
        _add(Path(f"{letter}:\\"))

    return roots


def scan_video_library(extra_roots: list[str] | None = None, max_depth: int = 4) -> list[dict[str, Any]]:
    """Scan local folders and secondary drives for offline video files."""
    roots = default_scan_roots()
    seen_roots = {str(r).lower() for r in roots}
    for raw in extra_roots or []:
        p = Path(raw)
        if p.exists() and p.is_dir() and str(p).lower() not in seen_roots:
            seen_roots.add(str(p).lower())
            roots.append(p)

    results: list[dict[str, Any]] = []
    seen_files: set[str] = set()

    def _walk(folder: Path, depth: int) -> None:
        if depth > max_depth:
            return
        try:
            entries = list(os.scandir(folder))
        except Exception:
            return

        for entry in entries:
            try:
                name_low = entry.name.lower()
                if entry.is_dir(follow_symlinks=False):
                    if name_low.startswith(".") or name_low in SKIP_DIR_NAMES:
                        continue
                    _walk(Path(entry.path), depth + 1)
                elif entry.is_file(follow_symlinks=False):
                    ext = Path(entry.name).suffix.lower()
                    if ext not in VIDEO_EXTS:
                        continue
                    full_path = os.path.normpath(entry.path)
                    norm_key = os.path.normcase(full_path)
                    if norm_key in seen_files:
                        continue
                    seen_files.add(norm_key)
                    st = entry.stat(follow_symlinks=False)
                    parent = str(Path(full_path).parent)
                    folder_label = Path(parent).name or parent
                    results.append({
                        "path": full_path,
                        "name": entry.name,
                        "stem": Path(entry.name).stem,
                        "folder": parent,
                        "folder_name": folder_label,
                        "size_bytes": int(st.st_size),
                        "mtime": float(st.st_mtime),
                        "ext": ext.lstrip(".").upper(),
                    })
            except Exception:
                continue

    for root in roots:
        _walk(root, 0)

    # Hide Mobile Export copies (*_24/48/60fps_Mobile.mp4) when the source movie exists in the same folder.
    folder_stems: set[tuple[str, str]] = set()
    for it in results:
        if not MOBILE_EXPORT_SUFFIX_RE.search(it["stem"]):
            folder_stems.add((os.path.normcase(it["folder"]), it["stem"].lower()))

    deduped: list[dict[str, Any]] = []
    for it in results:
        m = MOBILE_EXPORT_SUFFIX_RE.search(it["stem"])
        if m:
            base_stem = it["stem"][:m.start()].lower()
            if (os.path.normcase(it["folder"]), base_stem) in folder_stems:
                continue
        deduped.append(it)
    results = deduped

    results.sort(key=lambda item: (item["folder"].lower(), natural_sort_key(item["name"])))
    return results


def _probe_basic(path: str) -> dict[str, Any]:
    """Read width, height, and duration using ffprobe."""
    cmd = [
        "ffprobe",
        "-v",
        "quiet",
        "-print_format",
        "json",
        "-show_format",
        "-show_streams",
        path,
    ]
    raw = subprocess.check_output(cmd, creationflags=NO_WINDOW, text=True, encoding="utf-8", errors="replace", timeout=8)
    info = json.loads(raw)
    v_stream = next((s for s in info.get("streams", []) if s.get("codec_type") == "video"), None)
    width = int(v_stream.get("width", 0)) if v_stream else 0
    height = int(v_stream.get("height", 0)) if v_stream else 0
    duration = float(info.get("format", {}).get("duration") or (v_stream.get("duration") if v_stream else 0) or 0.0)
    return {"width": width, "height": height, "duration": duration}


def _generate_thumb(path: str, thumb_path: Path, duration: float) -> bool:
    """Capture a crisp aspect-preserved thumbnail preview (~480px) without stretching portraits."""
    seek_sec = 25.0
    if duration > 20:
        seek_sec = max(5.0, min(45.0, duration * 0.10))
    elif duration > 2:
        seek_sec = duration * 0.3

    cmd = [
        "ffmpeg",
        "-y",
        "-v",
        "quiet",
        "-ss",
        f"{seek_sec:.1f}",
        "-i",
        path,
        "-frames:v",
        "1",
        "-vf",
        "scale='if(gte(iw,ih),min(iw,480),-2)':'if(gte(iw,ih),-2,min(ih,480))'",
        "-q:v",
        "2",
        str(thumb_path),
    ]
    try:
        subprocess.run(cmd, creationflags=NO_WINDOW, check=False, timeout=12)
        return thumb_path.exists() and thumb_path.stat().st_size > 200
    except Exception:
        return False


class LibraryMetaWorker(QThread):
    """Parallel 4-worker background prober & visible-first thumbnail generator."""

    item_ready = Signal(str, dict)
    scan_done = Signal()

    def __init__(self, items: list[dict[str, Any]], cache_dir: Path, meta_cache_path: Path) -> None:
        super().__init__()
        self.items = list(items)
        self.cache_dir = cache_dir
        self.meta_cache_path = meta_cache_path
        self._stop = False
        self._q_lock = threading.Lock()
        self._by_path: dict[str, dict[str, Any]] = {it["path"]: it for it in self.items}
        self._queue: deque[str] = deque(it["path"] for it in self.items)

    def stop(self) -> None:
        self._stop = True

    def prioritize_paths(self, paths: list[str]) -> None:
        """Move visible/folder paths to the front of the extraction queue."""
        if not paths:
            return
        with self._q_lock:
            seen_prio: list[str] = []
            seen_set: set[str] = set()
            for p in paths:
                if p in self._by_path and p not in seen_set:
                    seen_set.add(p)
                    seen_prio.append(p)
            if not seen_prio:
                return
            remaining = [p for p in self._queue if p not in seen_set]
            self._queue = deque(seen_prio + remaining)

    def _pop_next(self) -> dict[str, Any] | None:
        with self._q_lock:
            while self._queue and not self._stop:
                p = self._queue.popleft()
                item = self._by_path.get(p)
                if item is not None:
                    return item
            return None

    def run(self) -> None:
        self.cache_dir.mkdir(parents=True, exist_ok=True)
        cache: dict[str, dict[str, Any]] = {}
        if self.meta_cache_path.exists():
            try:
                cache = json.loads(self.meta_cache_path.read_text(encoding="utf-8"))
            except Exception:
                cache = {}

        cache_lock = threading.Lock()
        pending_work: list[dict[str, Any]] = []
        for item in self.items:
            if self._stop:
                break
            path = item["path"]
            size_b = item.get("size_bytes", 0)
            mtime = item.get("mtime", 0)
            cached = cache.get(path)
            tpath = (cached or {}).get("thumb_path", "")
            if (
                cached
                and cached.get("size_bytes") == size_b
                and abs(float(cached.get("mtime", 0)) - float(mtime)) < 2.0
                and isinstance(tpath, str)
                and tpath.endswith("_v2.jpg")
                and Path(tpath).exists()
            ):
                self.item_ready.emit(path, cached)
            else:
                pending_work.append(item)

        with self._q_lock:
            pending_set = {it["path"] for it in pending_work}
            self._queue = deque(p for p in self._queue if p in pending_set)

        dirty_count = 0

        def _flush_cache() -> None:
            with cache_lock:
                snapshot = json.dumps(cache, indent=2)
            try:
                self.meta_cache_path.write_text(snapshot, encoding="utf-8")
            except Exception:
                pass

        def _worker() -> None:
            nonlocal dirty_count
            while not self._stop:
                item = self._pop_next()
                if item is None:
                    return
                path = item["path"]
                size_b = item.get("size_bytes", 0)
                mtime = item.get("mtime", 0)

                meta = {"width": 0, "height": 0, "duration": 0.0}
                try:
                    meta = _probe_basic(path)
                except Exception:
                    pass

                digest = hashlib.md5(path.lower().encode("utf-8")).hexdigest()[:16]
                legacy_file = self.cache_dir / f"{digest}.jpg"
                if legacy_file.exists():
                    try:
                        legacy_file.unlink()
                    except Exception:
                        pass
                thumb_file = self.cache_dir / f"{digest}_v2.jpg"
                if not thumb_file.exists():
                    _generate_thumb(path, thumb_file, meta.get("duration", 0.0))

                record = {
                    "size_bytes": size_b,
                    "mtime": mtime,
                    "width": meta.get("width", 0),
                    "height": meta.get("height", 0),
                    "duration": meta.get("duration", 0.0),
                    "thumb_path": str(thumb_file) if thumb_file.exists() else "",
                }
                should_flush = False
                with cache_lock:
                    cache[path] = record
                    dirty_count += 1
                    if dirty_count % 8 == 0:
                        should_flush = True
                self.item_ready.emit(path, record)
                if should_flush:
                    _flush_cache()

        if pending_work and not self._stop:
            with ThreadPoolExecutor(max_workers=4) as pool:
                futures = [pool.submit(_worker) for _ in range(4)]
                for f in futures:
                    try:
                        f.result()
                    except Exception:
                        pass
            _flush_cache()

        self.scan_done.emit()
