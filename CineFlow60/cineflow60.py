"""CineFlow 60 - Offline 60fps Cinema Player with MX Player-style Library & Controls."""

from __future__ import annotations

import ctypes
import datetime
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path
from typing import Any

# Ensure bundled libmpv-2.dll and VapourSynth DLLs are discoverable before importing python-mpv.
APP_DIR = Path(__file__).resolve().parent
ENGINE_DIR = APP_DIR / "engine"
MV60_SCRIPT = (ENGINE_DIR / "mv60.vpy").as_posix()
THUMB_CACHE_DIR = APP_DIR / "thumb_cache"
SUBS_CACHE_DIR = Path(r"D:\CineFlow_Subs") if Path("D:\\").exists() else (APP_DIR / "subs_cache")
SUBS_CACHE_DIR.mkdir(parents=True, exist_ok=True)
META_CACHE_PATH = APP_DIR / "cineflow_meta_cache.json"

try:
    import vapoursynth as _vs  # noqa: F401
    VS_DLL_DIR = Path(_vs.__file__).resolve().parent
except Exception:
    VS_DLL_DIR = None

for _dll_dir in (ENGINE_DIR, VS_DLL_DIR, Path(sys.executable).resolve().parent):
    if _dll_dir and _dll_dir.exists():
        os.environ["PATH"] = str(_dll_dir) + os.pathsep + os.environ.get("PATH", "")
        if hasattr(os, "add_dll_directory"):
            os.add_dll_directory(str(_dll_dir))

import mpv  # noqa: E402
from brightness_helper import ScreenBrightnessController  # noqa: E402
from exporter import probe_media  # noqa: E402
from sub_translator import (  # noqa: E402
    _find_ffmpeg,
    fetch_online_english_srt,
    find_or_extract_srt,
    translate_srt_to_target,
)
from library_manager import (  # noqa: E402
    VIDEO_EXTS,
    LibraryMetaWorker,
    format_size,
    natural_sort_key,
    scan_video_library,
)
from PySide6.QtCore import QEvent, QPoint, QSize, Qt, QThread, QTimer, QUrl, Signal  # noqa: E402
from PySide6.QtGui import (  # noqa: E402
    QAction,
    QDesktopServices,
    QDragEnterEvent,
    QDropEvent,
    QIcon,
    QKeySequence,
    QPixmap,
    QShortcut,
)
from PySide6.QtWidgets import (  # noqa: E402
    QApplication,
    QCheckBox,
    QComboBox,
    QDialog,
    QFileDialog,
    QFrame,
    QGridLayout,
    QHBoxLayout,
    QInputDialog,
    QLabel,
    QLineEdit,
    QListView,
    QListWidget,
    QListWidgetItem,
    QMainWindow,
    QMenu,
    QMessageBox,
    QProgressBar,
    QPushButton,
    QSlider,
    QSplitter,
    QStackedWidget,
    QToolTip,
    QVBoxLayout,
    QWidget,
    QWidgetAction,
)
from video_delegate import ROLE_META, VideoItemDelegate  # noqa: E402

SUB_EXTS = {".srt", ".ass", ".ssa", ".vtt", ".sub"}
CONFIG_PATH = APP_DIR / "cineflow_state.json"


def _norm_key(path_str: str) -> str:
    return os.path.normcase(os.path.normpath(path_str)) if path_str else ""

MODES: dict[str, dict[str, Any]] = {
    "eco": {
        "label": "Eco",
        "tooltip": "Ultra-low battery & GPU (~5-10% GPU): Hardware decode, 60fps interpolation OFF",
        "vf": False,
        "props": {
            "hwdec": "auto-safe",
            "interpolation": False,
            "video-sync": "audio",
            "scale": "spline36",
            "cscale": "spline36",
            "dscale": "mitchell",
            "deband": False,
            "sharpen": 0.0,
        },
    },
    "smooth": {
        "label": "Smooth 60fps",
        "tooltip": "Real Optical-Flow 60fps (MVTools): Generates true 60fps motion frames",
        "vf": True,
        "props": {
            "hwdec": "no",
            "video-sync": "audio",
            "interpolation": False,
            "scale": "spline36",
            "cscale": "spline36",
            "dscale": "mitchell",
            "deband": False,
            "sharpen": 0.0,
        },
    },
    "ultra": {
        "label": "Ultra Sharp 60fps",
        "tooltip": "Charger Cinema Mode: Real Optical-Flow 60fps + 720p/1080p clarity boost + deband",
        "vf": True,
        "props": {
            "hwdec": "no",
            "video-sync": "audio",
            "interpolation": False,
            "scale": "ewa_lanczossharp",
            "cscale": "spline36",
            "dscale": "mitchell",
            "deband": True,
            "sharpen": 0.35,
        },
    },
}

ASPECT_MODES: list[tuple[str, str, float, str, bool, str]] = [
    # (key, label, panscan, video_aspect_override, keepaspect, video_unscaled)
    ("fit", "Fit to Screen", 0.0, "-1", True, "no"),
    ("crop", "Crop", 1.0, "-1", True, "no"),
    ("100", "100%", 0.0, "-1", True, "yes"),
    ("stretch", "Stretch", 0.0, "-1", False, "no"),
]

EQ_PRESETS: dict[str, tuple[str, str]] = {
    "off": ("Normal (Flat)", ""),
    "voice": ("Clear Voice (Dialogue)", "lavfi=[equalizer=f=300:t=q:w=1:g=-3,equalizer=f=2200:t=q:w=1.2:g=6,equalizer=f=4500:t=q:w=1.2:g=3]"),
    "bass": ("Bass Boost", "lavfi=[equalizer=f=70:t=q:w=1.2:g=7,equalizer=f=140:t=q:w=1.2:g=4]"),
    "cinema": ("Cinema Surround", "lavfi=[equalizer=f=80:t=q:w=1.2:g=4,equalizer=f=2500:t=q:w=1.2:g=4,equalizer=f=8000:t=q:w=1.2:g=4]"),
    "night": ("Night Loudness", "lavfi=[acompressor=threshold=-20dB:ratio=4:makeup=4dB]"),
    "voice_lock": ("Voice Lock (Night Pro)", "lavfi=[acompressor=threshold=-22dB:ratio=6:attack=5:release=150:makeup=5dB,equalizer=f=250:t=q:w=1:g=-3,equalizer=f=2200:t=q:w=1.2:g=6,equalizer=f=4500:t=q:w=1.2:g=3]"),
}

SUB_SIZES: list[tuple[str, int]] = [
    ("Small (36)", 36),
    ("Normal (46)", 46),
    ("Large (58)", 58),
    ("Extra Large (72)", 72),
]

SUB_COLORS: list[tuple[str, str]] = [
    ("White", "#FFFFFFFF"),
    ("Yellow", "#FFFFFF55"),
    ("Cyan", "#FF38F2FF"),
    ("Green", "#FF4ADE80"),
]

SUB_BACKS: list[tuple[str, str]] = [
    ("Semi-Black Box", "#AF000000"),
    ("Solid Black Box", "#FF000000"),
    ("No Box", "#00000000"),
]


def format_time(seconds: float | None) -> str:
    """Format seconds into MM:SS or H:MM:SS."""
    if not seconds or seconds < 0:
        return "00:00"
    total = int(seconds)
    h, rem = divmod(total, 3600)
    m, s = divmod(rem, 60)
    if h > 0:
        return f"{h}:{m:02d}:{s:02d}"
    return f"{m:02d}:{s:02d}"


def load_state() -> dict[str, Any]:
    """Load saved library preferences, playback positions, volume, and mode."""
    default: dict[str, Any] = {
        "mode": "smooth",
        "volume": 85,
        "recent": [],
        "positions": {},
        "watched": [],
        "custom_folders": [],
        "view_mode": "grid",
        "sort_by": "name",
        "loop_mode": "off",
        "aspect_mode": "fit",
        "auto_next": True,
        "brightness": 50,
        "gamma": 0,
        "eq": "off",
        "sub_size": 46,
        "sub_color": "#FFFFFFFF",
        "sub_back": "#AF000000",
        "private_pin_hash": "",
        "security_question": "",
        "security_answer_hash": "",
        "private_folders": [],
        "private_videos": [],
        "intro_map": {},
    }
    if not CONFIG_PATH.exists():
        return default
    try:
        data = json.loads(CONFIG_PATH.read_text(encoding="utf-8"))
        for k, v in default.items():
            data.setdefault(k, v)
        return data
    except Exception:
        return default


def save_state(state: dict[str, Any]) -> None:
    """Persist app state locally for offline resume."""
    try:
        CONFIG_PATH.write_text(json.dumps(state, indent=2), encoding="utf-8")
    except Exception:
        pass


class SeekSlider(QSlider):
    """Clickable horizontal slider with YouTube-style hover scene preview signals."""

    hover_changed = Signal(float, int)  # (hover_sec, global_x)
    hover_left = Signal()

    def __init__(self, orientation: Qt.Orientation, parent: QWidget | None = None) -> None:
        super().__init__(orientation, parent)
        self.setMouseTracking(True)
        self.duration_provider = lambda: 0.0

    def _ratio_for_x(self, x: float) -> float:
        pad = 7.0
        span = max(1.0, float(self.width()) - (2.0 * pad))
        return max(0.0, min(1.0, (x - pad) / span))

    def mousePressEvent(self, event) -> None:
        if event.button() == Qt.MouseButton.LeftButton and self.maximum() > self.minimum():
            ratio = self._ratio_for_x(event.position().x())
            val = self.minimum() + int(ratio * (self.maximum() - self.minimum()))
            self.setSliderDown(True)
            self.setValue(val)
            self.sliderPressed.emit()
            self.sliderMoved.emit(val)
            event.accept()
            return
        super().mousePressEvent(event)

    def mouseMoveEvent(self, event) -> None:
        dur = float(self.duration_provider() or 0.0)
        ratio = self._ratio_for_x(event.position().x())
        if dur > 0:
            gpos = event.globalPosition().toPoint() if hasattr(event, "globalPosition") else self.mapToGlobal(event.pos())
            self.hover_changed.emit(ratio * dur, gpos.x())
        if self.isSliderDown() and self.maximum() > self.minimum():
            val = self.minimum() + int(ratio * (self.maximum() - self.minimum()))
            self.setValue(val)
            self.sliderMoved.emit(val)
            event.accept()
            return
        super().mouseMoveEvent(event)

    def leaveEvent(self, event) -> None:
        self.hover_left.emit()
        super().leaveEvent(event)

    def mouseReleaseEvent(self, event) -> None:
        if event.button() == Qt.MouseButton.LeftButton and self.isSliderDown():
            self.setSliderDown(False)
            self.sliderReleased.emit()
            event.accept()
            return
        super().mouseReleaseEvent(event)


class SeekPreviewPopup(QFrame):
    """Floating YouTube-style thumbnail + timestamp card above SeekSlider."""

    def __init__(self, parent: QWidget | None = None) -> None:
        super().__init__(
            parent,
            Qt.WindowType.ToolTip | Qt.WindowType.FramelessWindowHint,
        )
        self.setAttribute(Qt.WidgetAttribute.WA_ShowWithoutActivating, True)
        self.setAttribute(Qt.WidgetAttribute.WA_TransparentForMouseEvents, True)
        self.setStyleSheet("""
            SeekPreviewPopup {
                background-color: #090e17;
                border: 1.5px solid #00d4ff;
                border-radius: 8px;
            }
        """)
        lay = QVBoxLayout(self)
        lay.setContentsMargins(4, 4, 4, 5)
        lay.setSpacing(4)

        self.img_lbl = QLabel("Loading...")
        self.img_lbl.setFixedSize(208, 117)
        self.img_lbl.setAlignment(Qt.AlignmentFlag.AlignCenter)
        self.img_lbl.setStyleSheet(
            "background-color: #000000; color: #94a3b8; font-size: 11px; border-radius: 5px;"
        )
        lay.addWidget(self.img_lbl)

        self.time_lbl = QLabel("00:00")
        self.time_lbl.setAlignment(Qt.AlignmentFlag.AlignCenter)
        self.time_lbl.setStyleSheet(
            "color: #ffffff; font-family: Consolas, monospace; font-size: 12px; font-weight: 800;"
        )
        lay.addWidget(self.time_lbl)
        self.adjustSize()

    def show_preview(self, gx: int, slider_top_gy: int, min_gx: int, max_gx: int, time_str: str, pix: QPixmap | None) -> None:
        self.time_lbl.setText(time_str)
        if pix is not None and not pix.isNull():
            self.img_lbl.setPixmap(
                pix.scaled(
                    self.img_lbl.size(),
                    Qt.AspectRatioMode.KeepAspectRatio,
                    Qt.TransformationMode.SmoothTransformation,
                )
            )
            self.img_lbl.setText("")
        else:
            self.img_lbl.setPixmap(QPixmap())
            self.img_lbl.setText("Loading scene...")

        w = self.width()
        h = self.height()
        x = max(min_gx, min(max_gx - w, gx - (w // 2)))
        y = max(10, slider_top_gy - h - 10)
        self.move(x, y)
        if not self.isVisible():
            self.show()


class SeekPreviewWorker(QThread):
    """Background fast keyframe extractor (latest request wins) for SeekPreviewPopup."""

    frame_ready = Signal(str, int, bytes)

    def __init__(self) -> None:
        super().__init__()
        self._lock = threading.Lock()
        self._cond = threading.Condition(self._lock)
        self._pending: tuple[str, int] | None = None
        self._stopped = False

    def request_frame(self, video_path: str, bucket_sec: int) -> None:
        with self._lock:
            self._pending = (video_path, max(0, int(bucket_sec)))
            self._cond.notify()

    def stop(self) -> None:
        with self._lock:
            self._stopped = True
            self._pending = None
            self._cond.notify_all()

    def run(self) -> None:
        ffmpeg = _find_ffmpeg()
        if not ffmpeg:
            return
        no_win = getattr(subprocess, "CREATE_NO_WINDOW", 0)
        while True:
            with self._lock:
                while self._pending is None and not self._stopped:
                    self._cond.wait()
                if self._stopped:
                    return
                req = self._pending
                self._pending = None

            video_path, sec = req
            try:
                pre = max(0, sec - 4)
                trim = sec - pre
                cmd = [
                    ffmpeg, "-y", "-v", "error",
                    "-ss", str(pre),
                    "-i", video_path,
                ]
                if trim > 0:
                    cmd.extend(["-ss", str(trim)])
                cmd.extend([
                    "-map", "0:v:0",
                    "-frames:v", "1",
                    "-vf", "scale=240:-2",
                    "-q:v", "3",
                    "-f", "image2pipe",
                    "-vcodec", "mjpeg",
                    "-",
                ])
                res = subprocess.run(
                    cmd,
                    capture_output=True,
                    creationflags=no_win,
                    timeout=5,
                )
                if res.returncode == 0 and len(res.stdout) > 200 and not self._stopped:
                    self.frame_ready.emit(video_path, sec, res.stdout)
            except Exception:
                pass


class LibraryScanThread(QThread):
    """Background filesystem scanner so opening CineFlow is instant."""

    scanned = Signal(list)

    def __init__(self, extra_folders: list[str]) -> None:
        super().__init__()
        self.extra_folders = extra_folders

    def run(self) -> None:
        items = scan_video_library(extra_roots=self.extra_folders)
        self.scanned.emit(items)


class SubTranslateThread(QThread):
    """Background thread to extract & translate existing .srt / ESub tracks to Hinglish."""

    done = Signal(str, bool, str)
    no_sub_found = Signal(str)
    failed = Signal(str)

    def __init__(
        self,
        video_path: str,
        explicit_srt: str | None = None,
        force: bool = False,
    ) -> None:
        super().__init__()
        self.video_path = video_path
        self.explicit_srt = explicit_srt
        self.force = force
        self.cancel_event = threading.Event()

    def run(self) -> None:
        try:
            vp = Path(self.video_path)
            cached = SUBS_CACHE_DIR / f"{vp.stem}.hinglish.srt"
            part_flag = SUBS_CACHE_DIR / f".{vp.stem}.hinglish.part"
            if not self.force and not self.explicit_srt and cached.exists() and cached.stat().st_size > 20 and not part_flag.exists():
                self.done.emit(str(cached), True, self.video_path)
                return

            srt = Path(self.explicit_srt) if self.explicit_srt else find_or_extract_srt(self.video_path)
            if srt and srt.exists() and not self.cancel_event.is_set():
                out_path, used_online = translate_srt_to_target(
                    srt, mode="hinglish", out_path=cached if not self.explicit_srt else None
                )
                if not self.cancel_event.is_set():
                    self.done.emit(str(out_path), used_online, self.video_path)
                return

            # Fast online studio English .srt fetch (~5s) for movies without embedded subtitles
            if not self.explicit_srt and not self.cancel_event.is_set():
                with tempfile.TemporaryDirectory() as td:
                    dl_srt = Path(td) / "online_eng.srt"
                    if fetch_online_english_srt(self.video_path, dl_srt) and not self.cancel_event.is_set():
                        out_path, used_online = translate_srt_to_target(
                            dl_srt, mode="hinglish", out_path=cached
                        )
                        if not self.cancel_event.is_set():
                            self.done.emit(str(out_path), used_online, self.video_path)
                        return

            if not self.cancel_event.is_set():
                self.no_sub_found.emit(self.video_path)
        except Exception as exc:
            if not self.cancel_event.is_set():
                self.failed.emit(str(exc))


class CineFlowWindow(QMainWindow):
    """Main offline 60fps MX-style cinema player and movie library."""

    def __init__(self, initial_files: list[str] | None = None) -> None:
        super().__init__()
        self.state = load_state()
        self.current_mode = self.state.get("mode", "smooth")
        if self.current_mode not in MODES:
            self.current_mode = "smooth"

        self.current_file: str | None = None
        self.playlist: list[str] = []
        self.playlist_index: int = -1
        self.shuffle_enabled: bool = False
        self.voice_boost_on: bool = False
        self.amoled_vignette_on: bool = False
        self.all_videos: list[dict[str, Any]] = []
        self.video_by_path: dict[str, dict[str, Any]] = {}
        self.last_played_path: str | None = (self.state.get("recent") or [None])[0]
        self.selected_folder_key: str = "__FOLDERS__"
        self.view_mode: str = self.state.get("view_mode", "list")
        self.sort_by: str = self.state.get("sort_by", "name")
        self.loop_mode: str = self.state.get("loop_mode", "off")
        self.aspect_mode: str = self.state.get("aspect_mode", "fit")
        self.rotate_deg: int = 0
        self.brightness_pct: int = max(0, min(100, int(self.state.get("brightness", 50))))
        self.gamma_boost: int = max(0, min(45, int(self.state.get("gamma", 0))))
        self.eq_key: str = self.state.get("eq", "off")
        if self.eq_key not in EQ_PRESETS:
            self.eq_key = "off"
        self.sub_size: int = int(self.state.get("sub_size", 46))
        self.sub_color: str = str(self.state.get("sub_color", "#FFFFFFFF"))
        self.sub_back: str = str(self.state.get("sub_back", "#AF000000"))
        self.private_unlocked = False
        self.decoy_unlocked = False
        self.stealth_private = bool(self.state.get("stealth_private", False))
        self._brand_tap_times: list[float] = []
        self._hold_2x_active = False
        self._pre_hold_speed = 1.0
        self.sleep_remaining_sec = 0
        self.sleep_after_eof = False
        self.screen_bright_supported = False
        self.show_remaining_time = False

        self.is_seeking = False
        self.is_fullscreen = False
        self.is_locked = False
        self.always_on_top = False
        self._eof_handled_for: str | None = None
        self.speed_steps = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0]
        self.last_mouse_pos = QPoint()

        self.scan_thread: LibraryScanThread | None = None
        self.meta_worker: LibraryMetaWorker | None = None
        self.sub_thread: SubTranslateThread | None = None
        self._retired_threads: list[QThread] = []
        self._seek_preview_cache: dict[tuple[str, int], QPixmap] = {}
        self._seek_hover_sec: float = 0.0
        self._seek_hover_gx: int = 0
        self._seek_hover_active: bool = False
        self.seek_preview_worker = SeekPreviewWorker()
        self.seek_preview_worker.frame_ready.connect(self._on_seek_preview_ready)
        self.seek_preview_worker.start()

        self.setWindowTitle("CineFlow 60 — MX Cinema Player")
        self.resize(1220, 740)
        self.setMinimumSize(940, 560)
        self.setAcceptDrops(True)

        icon_path = APP_DIR / "CineFlow60.ico"
        if icon_path.exists():
            self.setWindowIcon(QIcon(str(icon_path)))

        self._build_ui()
        self._apply_styles()
        self._init_player()
        self._setup_shortcuts()
        self._apply_aspect_mode(self.aspect_mode, show_osd=False, save=False)
        self.set_gamma(self.gamma_boost, show_osd=False, save=False)
        self.set_eq(self.eq_key, show_osd=False, save=False)
        self._apply_sub_style(show_osd=False, save=False)
        self._update_loop_btn()
        self._set_player_bars_mode(in_player=False)

        self.sleep_timer = QTimer(self)
        self.sleep_timer.setInterval(1000)
        self.sleep_timer.timeout.connect(self._on_sleep_tick)

        self.screen_bright = ScreenBrightnessController(self)
        self.screen_bright.initialized.connect(self._on_screen_bright_init)

        self.poll_timer = QTimer(self)
        self.poll_timer.setInterval(150)
        self.poll_timer.timeout.connect(self._sync_ui_from_player)
        self.poll_timer.start()

        self.idle_timer = QTimer(self)
        self.idle_timer.setSingleShot(True)
        self.idle_timer.setInterval(2600)
        self.idle_timer.timeout.connect(self._hide_chrome_in_fullscreen)

        self._hold_2x_timer = QTimer(self)
        self._hold_2x_timer.setSingleShot(True)
        self._hold_2x_timer.setInterval(300)
        self._hold_2x_timer.timeout.connect(self._activate_hold_2x)

        QApplication.instance().installEventFilter(self)

        # Load cached metadata immediately & trigger background scan.
        self._load_cached_meta_map()
        QTimer.singleShot(80, self.refresh_library)

        if initial_files:
            QTimer.singleShot(180, lambda: self.open_paths(initial_files))

    def _build_ui(self) -> None:
        root = QWidget()
        root_layout = QVBoxLayout(root)
        root_layout.setContentsMargins(0, 0, 0, 0)
        root_layout.setSpacing(0)
        self.setCentralWidget(root)

        # === TOP BAR ===
        self.top_bar = QFrame()
        self.top_bar.setObjectName("TopBar")
        self.top_bar.setFixedHeight(50)
        top_layout = QHBoxLayout(self.top_bar)
        top_layout.setContentsMargins(14, 6, 14, 6)
        top_layout.setSpacing(8)

        self.back_lib_btn = QPushButton("← Library")
        self.back_lib_btn.setObjectName("GhostBtn")
        self.back_lib_btn.setToolTip("Return to Movie Library (Backspace)")
        self.back_lib_btn.clicked.connect(self.stop_playback)
        top_layout.addWidget(self.back_lib_btn)

        self.brand_badge = QLabel("CINEFLOW 60")
        self.brand_badge.setObjectName("BrandBadge")
        self.brand_badge.setCursor(Qt.CursorShape.PointingHandCursor)
        self.brand_badge.setToolTip("Triple-Click to Unlock Secret Stealth Vault")
        self.brand_badge.setContextMenuPolicy(Qt.ContextMenuPolicy.CustomContextMenu)
        self.brand_badge.customContextMenuRequested.connect(
            lambda pos: self.private_unlocked and self._show_stealth_vault_menu(pos)
        )
        top_layout.addWidget(self.brand_badge)

        self.title_label = QLabel("Offline Movie Library")
        self.title_label.setObjectName("TitleLabel")
        top_layout.addWidget(self.title_label, 1)

        self.fps_badge = QLabel("SCANNING...")
        self.fps_badge.setObjectName("FpsBadge")
        top_layout.addWidget(self.fps_badge)

        # Hidden compatibility placeholders so keyboard shortcuts/state sync don't break
        self.playlist_btn = QPushButton("Playlist")
        self.playlist_btn.setCheckable(True)
        self.playlist_btn.hide()
        self.skip_intro_btn = QPushButton("+75s")
        self.skip_intro_btn.hide()
        self.eq_btn = QPushButton("EQ ▾")
        self.eq_btn.hide()
        self.sleep_btn = QPushButton("Sleep ▾")
        self.sleep_btn.hide()

        self.night_btn = QPushButton("Night")
        self.night_btn.setObjectName("GhostBtn")
        self.night_btn.setCheckable(True)
        self.night_btn.clicked.connect(self._cycle_night_gamma)
        self.night_btn.setContextMenuPolicy(Qt.ContextMenuPolicy.CustomContextMenu)
        self.night_btn.customContextMenuRequested.connect(lambda _p: self._show_brightness_menu())
        self.night_btn.setToolTip("Click: Night Boost | Right-Click: Brightness & Dark Scene Slider")
        top_layout.addWidget(self.night_btn)

        self.audio_btn = QPushButton("Audio ▾")
        self.audio_btn.setObjectName("GhostBtn")
        self.audio_btn.setToolTip("Select Audio Track & Sync (A)")
        self.audio_btn.clicked.connect(self._show_audio_menu)
        top_layout.addWidget(self.audio_btn)

        self.sub_btn = QPushButton("Sub ▾")
        self.sub_btn.setObjectName("GhostBtn")
        self.sub_btn.setToolTip("Subtitles & Style (S)")
        self.sub_btn.clicked.connect(self._show_subtitle_menu)
        top_layout.addWidget(self.sub_btn)

        self.rotate_btn = QPushButton("Rotate")
        self.rotate_btn.setObjectName("GhostBtn")
        self.rotate_btn.setToolTip("Rotate Screen 90°")
        self.rotate_btn.clicked.connect(self._cycle_rotate)
        top_layout.addWidget(self.rotate_btn)

        self.more_btn = QPushButton("⋮")
        self.more_btn.setObjectName("GhostBtn")
        self.more_btn.setToolTip("More Player Tools (Playlist, EQ, Sleep, Brightness, Pin, Export)")
        self.more_btn.setFixedWidth(34)
        self.more_btn.clicked.connect(self._show_player_more_menu)
        top_layout.addWidget(self.more_btn)

        # Keep hidden compatibility refs so existing methods/shortcuts stay safe
        self.pin_btn = QPushButton("Pin")
        self.pin_btn.setCheckable(True)
        self.pin_btn.clicked.connect(self._toggle_pin)
        self.pin_btn.hide()

        self.export_btn = QPushButton("Mobile Export")
        self.export_btn.clicked.connect(self.open_export_dialog)
        self.export_btn.hide()

        self.open_btn = QPushButton("Open File")
        self.open_btn.setObjectName("AccentBtn")
        self.open_btn.clicked.connect(self.open_file_dialog)
        top_layout.addWidget(self.open_btn)

        root_layout.addWidget(self.top_bar)

        # === CENTER STACK ===
        self.stack = QStackedWidget()
        root_layout.addWidget(self.stack, 1)

        # --- PAGE 0: MX PLAYER LIBRARY (Folders + Movie Grid/List) ---
        lib_page = QWidget()
        lib_page.setObjectName("LibraryPage")
        lib_layout = QVBoxLayout(lib_page)
        lib_layout.setContentsMargins(14, 12, 14, 12)
        lib_layout.setSpacing(10)

        # Library Filter/Action Bar (MX Player Style)
        lib_toolbar = QHBoxLayout()
        lib_toolbar.setSpacing(8)

        self.folder_back_btn = QPushButton("← Folders")
        self.folder_back_btn.setObjectName("CtrlBtn")
        self.folder_back_btn.setVisible(False)
        self.folder_back_btn.clicked.connect(lambda: self._select_library_section("__FOLDERS__"))
        lib_toolbar.addWidget(self.folder_back_btn)

        self.tab_folders_btn = QPushButton("Folders")
        self.tab_folders_btn.setObjectName("ModePill")
        self.tab_folders_btn.setCheckable(True)
        self._folder_tap_count = 0
        self._last_folder_tap = 0.0
        self.tab_folders_btn.clicked.connect(self._on_folders_tab_clicked)
        lib_toolbar.addWidget(self.tab_folders_btn)

        self.tab_all_btn = QPushButton("Videos")
        self.tab_all_btn.setObjectName("ModePill")
        self.tab_all_btn.setCheckable(True)
        self.tab_all_btn.clicked.connect(lambda: self._select_library_section("__ALL__"))
        lib_toolbar.addWidget(self.tab_all_btn)

        self.tab_resume_btn = QPushButton("Resume")
        self.tab_resume_btn.setObjectName("ModePill")
        self.tab_resume_btn.setCheckable(True)
        self.tab_resume_btn.clicked.connect(lambda: self._select_library_section("__CONTINUE__"))
        lib_toolbar.addWidget(self.tab_resume_btn)

        self.private_btn = QPushButton("Private 🔒")
        self.private_btn.setObjectName("ModePill")
        self.private_btn.setCheckable(True)
        self.private_btn.setToolTip("Click: Private Vault | Right-Click: Stealth & Decoy PIN Options")
        self.private_btn.setContextMenuPolicy(Qt.ContextMenuPolicy.CustomContextMenu)
        self.private_btn.customContextMenuRequested.connect(self._show_stealth_vault_menu)
        self.private_btn.clicked.connect(self._toggle_private_vault)
        self.private_btn.setVisible(False)
        lib_toolbar.addWidget(self.private_btn)

        self.private_settings_btn = QPushButton("PIN & Security ⚙")
        self.private_settings_btn.setObjectName("CtrlBtn")
        self.private_settings_btn.setToolTip("Private Folder PIN & Security Question")
        self.private_settings_btn.clicked.connect(self._show_private_security_dialog)
        self.private_settings_btn.setVisible(False)
        lib_toolbar.addWidget(self.private_settings_btn)

        self.search_edit = QLineEdit()
        self.search_edit.setObjectName("SearchInput")
        self.search_edit.setPlaceholderText("Search movies, series, folders...")
        self.search_edit.setClearButtonEnabled(True)
        self.search_edit.textChanged.connect(self._render_video_list)
        lib_toolbar.addWidget(self.search_edit, 1)

        self.sort_combo = QComboBox()
        self.sort_combo.setObjectName("SortCombo")
        self.sort_combo.addItem("Sort: Name (A-Z)", "name")
        self.sort_combo.addItem("Sort: Latest First", "newest")
        self.sort_combo.addItem("Sort: Size", "size")
        idx_sort = self.sort_combo.findData(self.sort_by)
        if idx_sort >= 0:
            self.sort_combo.setCurrentIndex(idx_sort)
        self.sort_combo.currentIndexChanged.connect(self._on_sort_changed)
        lib_toolbar.addWidget(self.sort_combo)

        self.grid_btn = QPushButton("Grid")
        self.grid_btn.setObjectName("ModePill")
        self.grid_btn.setCheckable(True)
        self.grid_btn.clicked.connect(lambda: self._set_view_mode("grid"))
        lib_toolbar.addWidget(self.grid_btn)

        self.list_btn = QPushButton("List")
        self.list_btn.setObjectName("ModePill")
        self.list_btn.setCheckable(True)
        self.list_btn.clicked.connect(lambda: self._set_view_mode("list"))
        lib_toolbar.addWidget(self.list_btn)

        new_folder_btn = QPushButton("+ New")
        new_folder_btn.setObjectName("CtrlBtn")
        new_folder_btn.setToolTip("Create a new folder on device")
        new_folder_btn.clicked.connect(lambda: self._create_new_folder_dialog())
        lib_toolbar.addWidget(new_folder_btn)

        refresh_btn = QPushButton("Refresh")
        refresh_btn.setObjectName("CtrlBtn")
        refresh_btn.clicked.connect(self.refresh_library)
        lib_toolbar.addWidget(refresh_btn)

        transfer_btn = QPushButton("Transfer ⇄")
        transfer_btn.setObjectName("CtrlBtn")
        transfer_btn.setToolTip("High-Speed Offline Wi-Fi Send/Receive (Movie, Folder, APK)")
        transfer_btn.clicked.connect(self._open_transfer_dialog)
        lib_toolbar.addWidget(transfer_btn)

        self.settings_btn = QPushButton("Settings ▾")
        self.settings_btn.setObjectName("CtrlBtn")
        self.settings_btn.setToolTip("Add Scan Folder, Pin, Mobile Export, PIN Security & Clear History")
        self.settings_btn.clicked.connect(self._show_library_settings_menu)
        lib_toolbar.addWidget(self.settings_btn)

        self.resume_fab_btn = QPushButton("▶ Resume")
        self.resume_fab_btn.setObjectName("ResumeFabBtn")
        self.resume_fab_btn.setToolTip("Resume last watched movie")
        self.resume_fab_btn.clicked.connect(self._resume_last_movie)
        lib_toolbar.addWidget(self.resume_fab_btn)

        lib_layout.addLayout(lib_toolbar)

        # Split Folder Sidebar + Movie Grid/List
        splitter = QSplitter(Qt.Orientation.Horizontal)
        splitter.setHandleWidth(4)

        folder_panel = QFrame()
        folder_panel.setObjectName("FolderPanel")
        folder_panel.setMinimumWidth(220)
        folder_panel.setMaximumWidth(300)
        fp_layout = QVBoxLayout(folder_panel)
        fp_layout.setContentsMargins(8, 10, 8, 8)
        fp_layout.setSpacing(6)

        hdr = QLabel("FOLDERS & LISTS")
        hdr.setObjectName("PanelHeader")
        fp_layout.addWidget(hdr)

        self.folder_list = QListWidget()
        self.folder_list.setObjectName("FolderList")
        self.folder_list.setContextMenuPolicy(Qt.ContextMenuPolicy.CustomContextMenu)
        self.folder_list.customContextMenuRequested.connect(self._show_sidebar_folder_menu)
        self.folder_list.currentItemChanged.connect(self._on_folder_selected)
        fp_layout.addWidget(self.folder_list, 1)

        hint_lbl = QLabel("Auto-scans D:\\, Videos, Downloads, Desktop.\nDouble-click any movie to play.")
        hint_lbl.setObjectName("HintLabel")
        hint_lbl.setWordWrap(True)
        fp_layout.addWidget(hint_lbl)

        splitter.addWidget(folder_panel)

        self.video_list = QListWidget()
        self.video_list.setObjectName("VideoList")
        self.video_list.setMouseTracking(True)
        self.video_list.setResizeMode(QListView.ResizeMode.Adjust)
        self.video_list.setWrapping(True)
        self.video_list.setMovement(QListView.Movement.Static)
        self.video_list.setUniformItemSizes(True)
        self.video_list.setContextMenuPolicy(Qt.ContextMenuPolicy.CustomContextMenu)
        self.video_list.customContextMenuRequested.connect(self._show_video_context_menu)
        self.video_list.itemDoubleClicked.connect(self._play_library_item)
        self.video_list.itemActivated.connect(self._play_library_item)

        self.video_delegate = VideoItemDelegate(self.video_list)
        self.video_list.setItemDelegate(self.video_delegate)
        self.video_list.viewport().installEventFilter(self)
        splitter.addWidget(self.video_list)
        splitter.setStretchFactor(0, 0)
        splitter.setStretchFactor(1, 1)

        lib_layout.addWidget(splitter, 1)
        self.stack.addWidget(lib_page)

        # --- PAGE 1: VIDEO SURFACE + COLLAPSIBLE PLAYLIST DRAWER ---
        player_page = QWidget()
        player_layout = QHBoxLayout(player_page)
        player_layout.setContentsMargins(0, 0, 0, 0)
        player_layout.setSpacing(0)

        self.video_surface = QWidget()
        self.video_surface.setObjectName("VideoSurface")
        self.video_surface.setAttribute(Qt.WidgetAttribute.WA_NativeWindow, True)
        self.video_surface.setAttribute(Qt.WidgetAttribute.WA_DontCreateNativeAncestors, True)
        self.video_surface.setUpdatesEnabled(False)
        player_layout.addWidget(self.video_surface, 1)

        self.playlist_drawer = QFrame()
        self.playlist_drawer.setObjectName("PlaylistDrawer")
        self.playlist_drawer.setFixedWidth(295)
        self.playlist_drawer.setVisible(False)
        pd_layout = QVBoxLayout(self.playlist_drawer)
        pd_layout.setContentsMargins(10, 10, 10, 10)
        pd_layout.setSpacing(8)

        pd_top = QHBoxLayout()
        self.playlist_hdr = QLabel("UP NEXT PLAYLIST")
        self.playlist_hdr.setObjectName("PanelHeader")
        pd_top.addWidget(self.playlist_hdr, 1)

        self.auto_next_chk = QCheckBox("Auto-Next")
        self.auto_next_chk.setChecked(bool(self.state.get("auto_next", True)))
        self.auto_next_chk.toggled.connect(self._on_auto_next_toggled)
        pd_top.addWidget(self.auto_next_chk)
        pd_layout.addLayout(pd_top)

        self.playlist_widget = QListWidget()
        self.playlist_widget.setObjectName("PlaylistWidget")
        self.playlist_widget.itemDoubleClicked.connect(self._on_playlist_item_clicked)
        pd_layout.addWidget(self.playlist_widget, 1)

        player_layout.addWidget(self.playlist_drawer)
        self.stack.addWidget(player_page)

        # === LOCK BAR (MX Screen Lock mode) ===
        self.lock_bar = QFrame()
        self.lock_bar.setObjectName("LockBar")
        self.lock_bar.setFixedHeight(42)
        self.lock_bar.setVisible(False)
        lock_layout = QHBoxLayout(self.lock_bar)
        lock_layout.setContentsMargins(14, 4, 14, 4)
        lock_lbl = QLabel("Screen Locked — Controls & accidental clicks disabled")
        lock_lbl.setStyleSheet("color: #94a3b8; font-weight: 600;")
        lock_layout.addWidget(lock_lbl)
        lock_layout.addStretch()
        unlock_btn = QPushButton("Unlock Screen")
        unlock_btn.setObjectName("AccentBtn")
        unlock_btn.clicked.connect(self._toggle_lock)
        lock_layout.addWidget(unlock_btn)
        root_layout.addWidget(self.lock_bar)

        # === BOTTOM MX PLAYER CONTROLS BAR ===
        self.bottom_bar = QFrame()
        self.bottom_bar.setObjectName("BottomBar")
        bottom_layout = QVBoxLayout(self.bottom_bar)
        bottom_layout.setContentsMargins(14, 7, 14, 10)
        bottom_layout.setSpacing(6)

        # Seek Row
        seek_row = QHBoxLayout()
        seek_row.setSpacing(10)

        self.time_cur = QLabel("00:00")
        self.time_cur.setObjectName("TimeLabel")
        seek_row.addWidget(self.time_cur)

        self.seek_slider = SeekSlider(Qt.Orientation.Horizontal)
        self.seek_slider.setObjectName("SeekSlider")
        self.seek_slider.setRange(0, 10000)
        self.seek_slider.duration_provider = self._safe_duration
        self.seek_slider.sliderPressed.connect(self._on_seek_start)
        self.seek_slider.sliderMoved.connect(self._on_seek_move)
        self.seek_slider.sliderReleased.connect(self._on_seek_end)
        self.seek_slider.hover_changed.connect(self._on_seek_hover)
        self.seek_slider.hover_left.connect(self._on_seek_hover_left)
        seek_row.addWidget(self.seek_slider, 1)

        self.seek_preview_popup = SeekPreviewPopup(self)
        self._seek_preview_timer = QTimer(self)
        self._seek_preview_timer.setSingleShot(True)
        self._seek_preview_timer.setInterval(0)
        self._seek_preview_timer.timeout.connect(self._dispatch_seek_preview)

        self.time_tot = QPushButton("00:00")
        self.time_tot.setObjectName("TimeToggleBtn")
        self.time_tot.setToolTip("Click to toggle Total / Remaining time")
        self.time_tot.clicked.connect(self._toggle_remaining_time)
        seek_row.addWidget(self.time_tot)

        bottom_layout.addLayout(seek_row)

        # MX Transport & Utility Grid (Column 1 stays 100% dead-center!)
        ctrl_grid = QGridLayout()
        ctrl_grid.setContentsMargins(0, 0, 0, 0)
        ctrl_grid.setHorizontalSpacing(8)

        left_box = QHBoxLayout()
        left_box.setSpacing(6)

        self.lock_btn = QPushButton("Lock")
        self.lock_btn.setObjectName("CtrlBtn")
        self.lock_btn.setToolTip("Lock Screen Controls (Ctrl+L)")
        self.lock_btn.clicked.connect(self._toggle_lock)
        left_box.addWidget(self.lock_btn)

        self.speed_btn = QPushButton("1.0x ▾")
        self.speed_btn.setObjectName("CtrlBtn")
        self.speed_btn.setToolTip("Playback Speed")
        self.speed_btn.clicked.connect(self._show_speed_menu)
        left_box.addWidget(self.speed_btn)

        self.aspect_btn = QPushButton("Fit")
        self.aspect_btn.setObjectName("CtrlBtn")
        self.aspect_btn.setToolTip("Click: Switch Fit / Crop / 100% / Stretch (Z) | Right-Click: Menu")
        self.aspect_btn.clicked.connect(self._cycle_aspect_mode)
        self.aspect_btn.setContextMenuPolicy(Qt.ContextMenuPolicy.CustomContextMenu)
        self.aspect_btn.customContextMenuRequested.connect(lambda _p: self._show_aspect_menu())
        left_box.addWidget(self.aspect_btn)

        self.bright_btn = QPushButton("Bright 50% ▾")
        self.bright_btn.setObjectName("CtrlBtn")
        self.bright_btn.setToolTip("Video Brightness (Shift+Up / Down or Scroll Left Side)")
        self.bright_btn.clicked.connect(self._show_brightness_menu)
        self.bright_btn.hide()

        self.loop_btn = QPushButton("Loop: Off")
        self.loop_btn.setObjectName("CtrlBtn")
        self.loop_btn.setToolTip("Repeat Off / All / One")
        self.loop_btn.clicked.connect(self._cycle_loop_mode)
        left_box.addWidget(self.loop_btn)
        left_box.addStretch(1)

        center_box = QHBoxLayout()
        center_box.setSpacing(6)

        self.prev_btn = QPushButton("|<")
        self.prev_btn.setObjectName("CtrlBtn")
        self.prev_btn.setToolTip("Previous Movie (P / PageUp)")
        self.prev_btn.clicked.connect(self.play_prev)
        center_box.addWidget(self.prev_btn)

        self.back_btn = QPushButton("-10s")
        self.back_btn.setObjectName("CtrlBtn")
        self.back_btn.clicked.connect(lambda: self.seek_relative(-10))
        center_box.addWidget(self.back_btn)

        self.play_btn = QPushButton("▶")
        self.play_btn.setObjectName("PlayBtn")
        self.play_btn.setToolTip("Play / Pause (Space)")
        self.play_btn.clicked.connect(self.toggle_pause)
        center_box.addWidget(self.play_btn)

        self.fwd_btn = QPushButton("+10s")
        self.fwd_btn.setObjectName("CtrlBtn")
        self.fwd_btn.clicked.connect(lambda: self.seek_relative(10))
        center_box.addWidget(self.fwd_btn)

        self.next_btn = QPushButton(">|")
        self.next_btn.setObjectName("NextBtn")
        self.next_btn.setToolTip("Next Movie / Episode (N / PageDown)")
        self.next_btn.clicked.connect(self.play_next)
        center_box.addWidget(self.next_btn)

        right_box = QHBoxLayout()
        right_box.setSpacing(6)
        right_box.addStretch(1)

        # Single clean 60fps Mode Selector pill (keeps bottom bar uncluttered)
        self.mode_buttons: dict[str, QPushButton] = {}
        self.mode_btn = QPushButton(f"{MODES[self.current_mode]['label']} ▾")
        self.mode_btn.setObjectName("ModePill")
        self.mode_btn.setCheckable(True)
        self.mode_btn.setToolTip("Switch Eco / Smooth 60fps / Ultra Sharp 60fps (Keys 1 / 2 / 3)")
        self.mode_btn.clicked.connect(self._show_mode_menu)
        right_box.addWidget(self.mode_btn)

        init_vol = int(self.state.get("volume", 85))
        self.mute_btn = QPushButton(f"Vol {init_vol}%")
        self.mute_btn.setObjectName("CtrlBtn")
        self.mute_btn.clicked.connect(self.toggle_mute)
        right_box.addWidget(self.mute_btn)

        self.vol_slider = QSlider(Qt.Orientation.Horizontal)
        self.vol_slider.setObjectName("VolSlider")
        self.vol_slider.setRange(0, 200)
        self.vol_slider.setFixedWidth(72)
        self.vol_slider.setValue(init_vol)
        self.vol_slider.valueChanged.connect(self.set_volume)
        right_box.addWidget(self.vol_slider)

        self.fs_btn = QPushButton("Full")
        self.fs_btn.setObjectName("CtrlBtn")
        self.fs_btn.setToolTip("Fullscreen (F)")
        self.fs_btn.clicked.connect(self.toggle_fullscreen)
        right_box.addWidget(self.fs_btn)

        ctrl_grid.addLayout(left_box, 0, 0)
        ctrl_grid.addLayout(center_box, 0, 1)
        ctrl_grid.addLayout(right_box, 0, 2)
        ctrl_grid.setColumnStretch(0, 1)
        ctrl_grid.setColumnStretch(1, 0)
        ctrl_grid.setColumnStretch(2, 1)

        bottom_layout.addLayout(ctrl_grid)
        root_layout.addWidget(self.bottom_bar)

        self._set_view_mode(self.view_mode, save=False)

    def _apply_styles(self) -> None:
        self.setStyleSheet("""
            QMainWindow, QWidget#LibraryPage {
                background-color: #000000;
                color: #ffffff;
                font-family: "Segoe UI", sans-serif;
                font-size: 13px;
            }
            QWidget#VideoSurface {
                background-color: #000000;
            }
            QFrame#TopBar, QFrame#BottomBar, QFrame#LockBar {
                background-color: transparent;
                border-color: rgba(255, 255, 255, 0.06);
            }
            QFrame#TopBar { border-bottom: 1px solid rgba(255, 255, 255, 0.06); }
            QFrame#BottomBar, QFrame#LockBar { border-top: 1px solid rgba(255, 255, 255, 0.06); }
            QFrame#FolderPanel, QFrame#PlaylistDrawer {
                background-color: #07090d;
                border: 1px solid #181e29;
                border-radius: 10px;
            }
            QFrame#PlaylistDrawer {
                border-radius: 0px;
                border-top: none;
                border-bottom: none;
                border-right: none;
            }
            QLabel#BrandBadge {
                background-color: #00d4ff;
                color: #05121c;
                font-weight: 800;
                font-size: 11px;
                letter-spacing: 1px;
                padding: 4px 10px;
                border-radius: 6px;
            }
            QLabel#TitleLabel {
                color: #f1f5f9;
                font-weight: 600;
                font-size: 13px;
            }
            QLabel#FpsBadge {
                background-color: #162033;
                color: #5eead4;
                border: 1px solid #263854;
                font-weight: 700;
                font-size: 11px;
                padding: 4px 10px;
                border-radius: 6px;
            }
            QLabel#PanelHeader {
                color: #94a3b8;
                font-weight: 800;
                font-size: 11px;
                letter-spacing: 0.8px;
                padding: 2px 4px;
            }
            QLabel#HintLabel {
                color: #64748b;
                font-size: 11px;
                padding: 4px;
            }
            QLineEdit#SearchInput, QComboBox#SortCombo {
                background-color: #111827;
                color: #e2e8f0;
                border: 1px solid #233047;
                border-radius: 8px;
                padding: 6px 11px;
            }
            QLineEdit#SearchInput:focus {
                border-color: #00d4ff;
            }
            QListWidget#FolderList, QListWidget#PlaylistWidget {
                background-color: transparent;
                border: none;
                color: #cbd5e1;
                outline: none;
            }
            QListWidget#FolderList::item, QListWidget#PlaylistWidget::item {
                padding: 8px 10px;
                border-radius: 7px;
                margin-bottom: 2px;
            }
            QListWidget#FolderList::item:hover, QListWidget#PlaylistWidget::item:hover {
                background-color: #172236;
            }
            QListWidget#FolderList::item:selected, QListWidget#PlaylistWidget::item:selected {
                background-color: #0e3a53;
                color: #38f2ff;
                font-weight: 700;
            }
            QListWidget#VideoList {
                background-color: #000000;
                border: 1px solid #181e29;
                border-radius: 10px;
                padding: 6px;
                outline: none;
            }
            QPushButton#AccentBtn {
                background-color: #00b4d8;
                color: #05131c;
                font-weight: 800;
                border: none;
                border-radius: 7px;
                padding: 6px 13px;
            }
            QPushButton#AccentBtn:hover { background-color: #38d9ff; }
            QPushButton#ResumeFabBtn {
                background-color: rgba(33, 150, 243, 0.30);
                color: #ffffff;
                font-weight: 700;
                border: 1px solid rgba(255, 255, 255, 0.32);
                border-radius: 17px;
                padding: 7px 15px;
            }
            QPushButton#ResumeFabBtn:hover { background-color: rgba(33, 150, 243, 0.48); }
            QPushButton#PlayBtn {
                background-color: rgba(255, 255, 255, 0.10);
                color: #ffffff;
                font-weight: 700;
                font-size: 16px;
                border: 1.5px solid rgba(255, 255, 255, 0.58);
                border-radius: 21px;
                min-width: 42px;
                max-width: 42px;
                min-height: 42px;
                max-height: 42px;
                padding: 0px;
            }
            QPushButton#PlayBtn:hover {
                background-color: rgba(255, 255, 255, 0.22);
                border-color: rgba(255, 255, 255, 0.85);
            }
            QPushButton#NextBtn {
                background-color: transparent;
                color: rgba(255, 255, 255, 0.90);
                border: 1px solid rgba(255, 255, 255, 0.18);
                border-radius: 7px;
                padding: 5px 11px;
                font-weight: 600;
            }
            QPushButton#NextBtn:hover {
                background-color: rgba(255, 255, 255, 0.12);
                color: #ffffff;
            }
            QPushButton#CtrlBtn, QPushButton#GhostBtn {
                background-color: transparent;
                color: rgba(255, 255, 255, 0.88);
                border: 1px solid transparent;
                border-radius: 7px;
                padding: 5px 9px;
                font-weight: 600;
            }
            QPushButton#CtrlBtn:hover, QPushButton#GhostBtn:hover {
                background-color: rgba(255, 255, 255, 0.10);
                border-color: rgba(255, 255, 255, 0.20);
                color: #ffffff;
            }
            QPushButton#GhostBtn:checked {
                background-color: rgba(0, 212, 255, 0.16);
                color: #67e8f9;
                border-color: rgba(0, 212, 255, 0.45);
            }
            QPushButton#ModePill {
                background-color: transparent;
                color: rgba(255, 255, 255, 0.68);
                border: 1px solid rgba(255, 255, 255, 0.16);
                border-radius: 13px;
                padding: 5px 11px;
                font-weight: 600;
                font-size: 12px;
            }
            QPushButton#ModePill:hover {
                background-color: rgba(255, 255, 255, 0.08);
                border-color: rgba(255, 255, 255, 0.40);
                color: #ffffff;
            }
            QPushButton#ModePill:checked {
                background-color: rgba(0, 212, 255, 0.14);
                color: #38f2ff;
                border: 1px solid rgba(0, 212, 255, 0.55);
            }
            QLabel#TimeLabel {
                color: #cbd5e1;
                font-family: "Consolas", monospace;
                font-size: 12px;
                min-width: 56px;
            }
            QPushButton#TimeToggleBtn {
                background: transparent;
                border: none;
                color: #94a3b8;
                font-family: "Consolas", monospace;
                font-size: 12px;
                min-width: 62px;
                text-align: right;
            }
            QPushButton#TimeToggleBtn:hover { color: #38f2ff; }
            QSlider::groove:horizontal {
                height: 6px;
                background: #232d42;
                border-radius: 3px;
            }
            QSlider::sub-page:horizontal {
                background: #00d4ff;
                border-radius: 3px;
            }
            QSlider::handle:horizontal {
                background: #ffffff;
                width: 14px;
                height: 14px;
                margin: -4px 0;
                border-radius: 7px;
            }
            QMenu {
                background-color: #111827;
                color: #e2e8f0;
                border: 1px solid #28354f;
                border-radius: 6px;
                padding: 4px;
            }
            QMenu::item { padding: 6px 14px; border-radius: 4px; }
            QMenu::item:selected { background-color: #0e3a53; color: #38f2ff; }
        """)

    def _init_player(self) -> None:
        self.player = mpv.MPV(
            wid=str(int(self.video_surface.winId())),
            vo="gpu",
            hwdec="auto-safe",
            keep_open="yes",
            osc=False,
            osd_level=1,
            input_default_bindings=False,
            input_vo_keyboard=False,
            sub_auto="exact",
            ao="wasapi",
            autosync=0,
            framedrop="vo",
            hr_seek="yes",
            hr_seek_framedrop="yes",
            audio_buffer=0.05,
            audio_stream_silence=True,
            initial_audio_sync=True,
            audio_pitch_correction=True,
            audio_channels="stereo",
            audio_normalize_downmix=True,
            correct_downscaling=True,
            sigmoid_upscaling=True,
            dither_depth="auto",
            tone_mapping="bt.2390",
            volume_max=200,
            volume=int(self.state.get("volume", 85)),
        )
        self.set_mode(self.current_mode, save=False)

    def _setup_shortcuts(self) -> None:
        bindings = [
            ("Space", self.toggle_pause),
            ("K", self.toggle_pause),
            ("F", self.toggle_fullscreen),
            ("Escape", self._handle_escape),
            ("Backspace", self._handle_backspace),
            ("N", self.play_next),
            ("PgDown", self.play_next),
            ("P", self.play_prev),
            ("PgUp", self.play_prev),
            ("L", self._toggle_playlist_drawer_shortcut),
            ("Shift+R", self._cycle_ab_loop),
            (".", self._frame_step),
            ("Z", self._cycle_aspect_mode),
            ("M", self.toggle_mute),
            ("A", self.cycle_audio),
            ("S", self.cycle_subtitle),
            ("I", self.skip_intro),
            ("F12", self.capture_screenshot),
            ("[", lambda: self.adjust_audio_delay(-0.1)),
            ("]", lambda: self.adjust_audio_delay(0.1)),
            ("Left", lambda: self.seek_relative(-10)),
            ("Right", lambda: self.seek_relative(10)),
            ("Shift+Left", lambda: self.seek_relative(-30)),
            ("Shift+Right", lambda: self.seek_relative(30)),
            ("Up", lambda: self.adjust_volume(5)),
            ("Down", lambda: self.adjust_volume(-5)),
            ("Shift+Up", lambda: self.adjust_brightness(5)),
            ("Shift+Down", lambda: self.adjust_brightness(-5)),
            ("B", lambda: self.set_gamma(0)),
            ("Delete", self._delete_selected_library_item),
            ("F2", self._rename_selected_library_item),
            ("1", lambda: self.set_mode("eco")),
            ("2", lambda: self.set_mode("smooth")),
            ("3", lambda: self.set_mode("ultra")),
            ("Ctrl+O", self.open_file_dialog),
            ("Ctrl+L", self._toggle_lock),
        ]
        for key, fn in bindings:
            sc = QShortcut(QKeySequence(key), self)
            sc.activated.connect(lambda f=fn, k=key: self._dispatch_shortcut(k, f))

    def _dispatch_shortcut(self, key: str, fn) -> None:
        if self.is_locked and key != "Ctrl+L":
            return
        if self.stack.currentIndex() == 0 and key in ("Space", "K", "Left", "Right", "Up", "Down", "Shift+Up", "Shift+Down", "B", "I", "F12", "1", "2", "3", "Z", "A", "S", "M", "L", "N", "P"):
            return
        fn()

    def _set_player_bars_mode(self, in_player: bool) -> None:
        self.back_lib_btn.setVisible(in_player)
        self.fps_badge.setVisible(not in_player)
        self.night_btn.setVisible(in_player)
        self.audio_btn.setVisible(in_player)
        self.sub_btn.setVisible(in_player)
        self.rotate_btn.setVisible(in_player)
        self.more_btn.setVisible(in_player)
        self.open_btn.setVisible(not in_player)
        self.bottom_bar.setVisible(in_player and not self.is_locked)
        if not in_player:
            self.playlist_drawer.setVisible(False)
            self.playlist_btn.setChecked(False)
            self.lock_bar.setVisible(False)

    # === LIBRARY SCANNING & VIEW ===
    def _load_cached_meta_map(self) -> None:
        self._meta_cache: dict[str, dict[str, Any]] = {}
        if META_CACHE_PATH.exists():
            try:
                self._meta_cache = json.loads(META_CACHE_PATH.read_text(encoding="utf-8"))
            except Exception:
                self._meta_cache = {}

    def refresh_library(self) -> None:
        if self.scan_thread and self.scan_thread.isRunning():
            return
        if self.meta_worker and self.meta_worker.isRunning():
            self.meta_worker.stop()
            self.meta_worker.wait(1500)
        if self.stack.currentIndex() == 0:
            self.fps_badge.setText("SCANNING MOVIES...")
        self.scan_thread = LibraryScanThread(list(self.state.get("custom_folders", [])))
        self.scan_thread.scanned.connect(self._on_library_scanned)
        self.scan_thread.start()

    def _on_library_scanned(self, items: list[dict[str, Any]]) -> None:
        # Dedup by canonical OS path (case-insensitive on Windows) and avoid Mobile Export copies.
        deduped_items: list[dict[str, Any]] = []
        seen: set[str] = set()
        for it in items:
            k = _norm_key(it["path"])
            if k in seen:
                continue
            seen.add(k)
            deduped_items.append(it)
        items = deduped_items

        for rpath in self.state.get("recent", []):
            p = Path(rpath)
            rk = _norm_key(str(p))
            if rk in seen:
                continue
            if p.exists() and p.is_file():
                try:
                    if re.search(r"_(?:24|48|60)fps_mobile$", p.stem, re.I):
                        continue
                    st = p.stat()
                    items.append({
                        "path": os.path.normpath(str(p)),
                        "name": p.name,
                        "stem": p.stem,
                        "folder": os.path.normpath(str(p.parent)),
                        "folder_name": p.parent.name or str(p.parent),
                        "size_bytes": int(st.st_size),
                        "mtime": float(st.st_mtime),
                        "ext": p.suffix.lstrip(".").upper(),
                    })
                    seen.add(rk)
                except Exception:
                    pass

        for item in items:
            cached = self._meta_cache.get(item["path"], {})
            item["width"] = cached.get("width", 0)
            item["height"] = cached.get("height", 0)
            item["duration"] = cached.get("duration", 0.0)
            item["thumb_path"] = cached.get("thumb_path", "")
            item["size_str"] = format_size(item["size_bytes"])

        self.all_videos = items
        self.video_by_path = {x["path"]: x for x in items}
        self._populate_folders()
        self._render_video_list()

        if self.stack.currentIndex() == 0:
            self.fps_badge.setText(f"{self._public_video_count()} MOVIES • READY")

        self.meta_worker = LibraryMetaWorker(items, THUMB_CACHE_DIR, META_CACHE_PATH)
        self.meta_worker.item_ready.connect(self._on_meta_item_ready)
        self.meta_worker.start()
        self._prioritize_visible_thumbs()

    def _prioritize_visible_thumbs(self) -> None:
        if not self.meta_worker or not self.meta_worker.isRunning():
            return
        vis_paths: list[str] = []
        for i in range(self.video_list.count()):
            meta = self.video_list.item(i).data(ROLE_META)
            if isinstance(meta, dict) and not meta.get("is_folder") and not meta.get("thumb_path"):
                p = meta.get("path")
                if p:
                    vis_paths.append(p)
        if vis_paths:
            self.meta_worker.prioritize_paths(vis_paths)

    def _on_meta_item_ready(self, path: str, meta: dict[str, Any]) -> None:
        self._meta_cache[path] = meta
        item = self.video_by_path.get(path)
        if not item:
            return
        item["width"] = meta.get("width", 0)
        item["height"] = meta.get("height", 0)
        item["duration"] = meta.get("duration", 0.0)
        item["thumb_path"] = meta.get("thumb_path", "")

        for i in range(self.video_list.count()):
            lw_item = self.video_list.item(i)
            row_data = lw_item.data(ROLE_META)
            if isinstance(row_data, dict) and row_data.get("path") == path:
                lw_item.setData(ROLE_META, self._build_card_payload(item))
                break

    def _private_sets(self) -> tuple[set[str], set[str]]:
        priv_f = {_norm_key(x) for x in self.state.get("private_folders", [])}
        priv_v = {_norm_key(x) for x in self.state.get("private_videos", [])}
        return priv_f, priv_v

    def _public_video_count(self) -> int:
        priv_f, priv_v = self._private_sets()
        return sum(
            1 for v in self.all_videos
            if _norm_key(v["folder"]) not in priv_f and _norm_key(v["path"]) not in priv_v
        )

    def _populate_folders(self) -> None:
        prev_key = self.selected_folder_key
        self.folder_list.blockSignals(True)
        self.folder_list.clear()

        positions = self.state.get("positions", {})
        priv_set, priv_videos = self._private_sets()
        public_videos = [
            v for v in self.all_videos
            if _norm_key(v["folder"]) not in priv_set and _norm_key(v["path"]) not in priv_videos
        ]
        continue_count = sum(1 for x in public_videos if positions.get(x["path"], 0) > 10)

        folders_item = QListWidgetItem("Folders")
        folders_item.setData(Qt.ItemDataRole.UserRole, "__FOLDERS__")
        self.folder_list.addItem(folders_item)

        all_item = QListWidgetItem(f"All Videos ({len(public_videos)})")
        all_item.setData(Qt.ItemDataRole.UserRole, "__ALL__")
        self.folder_list.addItem(all_item)

        cont_item = QListWidgetItem(f"Continue Watching ({continue_count})")
        cont_item.setData(Qt.ItemDataRole.UserRole, "__CONTINUE__")
        self.folder_list.addItem(cont_item)

        folders: dict[str, tuple[str, int]] = {}
        for v in public_videos:
            fkey = v["folder"]
            if fkey not in folders:
                folders[fkey] = (v["folder_name"], 0)
            lbl, cnt = folders[fkey]
            folders[fkey] = (lbl, cnt + 1)
        for cf in self.state.get("custom_folders", []):
            cf_norm = os.path.normpath(cf)
            if _norm_key(cf_norm) in priv_set:
                continue
            if os.path.isdir(cf_norm) and not any(_norm_key(k) == _norm_key(cf_norm) for k in folders):
                folders[cf_norm] = (Path(cf_norm).name or cf_norm, 0)

        if self.stack.currentIndex() == 0:
            self.fps_badge.setText(f"{len(public_videos)} MOVIES • READY")

        for fpath, (flabel, cnt) in sorted(folders.items(), key=lambda kv: natural_sort_key(kv[1][0])):
            f_item = QListWidgetItem(f"{flabel} ({cnt})")
            f_item.setData(Qt.ItemDataRole.UserRole, fpath)
            f_item.setToolTip(fpath)
            self.folder_list.addItem(f_item)

        target_row = 0
        for idx in range(self.folder_list.count()):
            if self.folder_list.item(idx).data(Qt.ItemDataRole.UserRole) == prev_key:
                target_row = idx
                break
        self.folder_list.setCurrentRow(target_row)
        self.selected_folder_key = self.folder_list.item(target_row).data(Qt.ItemDataRole.UserRole)
        self.folder_list.blockSignals(False)

    def _select_library_section(self, key: str) -> None:
        priv_f, _ = self._private_sets()
        if key != "__PRIVATE__" and _norm_key(key) not in priv_f:
            self.private_unlocked = False
            self.decoy_unlocked = False
        self.selected_folder_key = key
        for idx in range(self.folder_list.count()):
            if self.folder_list.item(idx).data(Qt.ItemDataRole.UserRole) == key:
                self.folder_list.blockSignals(True)
                self.folder_list.setCurrentRow(idx)
                self.folder_list.blockSignals(False)
                break
        self._render_video_list()

    def _on_folder_selected(self, current: QListWidgetItem | None, _prev) -> None:
        if not current:
            return
        key = current.data(Qt.ItemDataRole.UserRole) or "__FOLDERS__"
        priv_f, _ = self._private_sets()
        if key != "__PRIVATE__" and _norm_key(key) not in priv_f:
            self.private_unlocked = False
            self.decoy_unlocked = False
        self.selected_folder_key = key
        self._render_video_list()

    def _on_sort_changed(self) -> None:
        self.sort_by = str(self.sort_combo.currentData() or "name")
        self.state["sort_by"] = self.sort_by
        save_state(self.state)
        self._render_video_list()

    def _set_view_mode(self, mode: str, save: bool = True) -> None:
        self.view_mode = "list" if mode == "list" else "grid"
        self.grid_btn.setChecked(self.view_mode == "grid")
        self.list_btn.setChecked(self.view_mode == "list")
        if self.selected_folder_key != "__FOLDERS__":
            self._apply_list_layout_mode(self.view_mode)
        if save:
            self.state["view_mode"] = self.view_mode
            save_state(self.state)

    def _apply_list_layout_mode(self, delegate_mode: str) -> None:
        self.video_delegate.set_view_mode(delegate_mode)
        if delegate_mode in ("list", "folders"):
            self.video_list.setViewMode(QListView.ViewMode.ListMode)
            self.video_list.setWrapping(False)
            self.video_list.setSpacing(2)
        else:
            self.video_list.setViewMode(QListView.ViewMode.IconMode)
            self.video_list.setWrapping(True)
            self.video_list.setSpacing(6)
        self.video_list.doItemsLayout()

    def _add_custom_folder(self) -> None:
        folder = QFileDialog.getExistingDirectory(self, "Select Movie Folder", str(Path.home()))
        if not folder:
            return
        custom = list(self.state.get("custom_folders", []))
        if folder not in custom:
            custom.append(folder)
            self.state["custom_folders"] = custom
            save_state(self.state)
        self.refresh_library()

    def _build_card_payload(self, item: dict[str, Any]) -> dict[str, Any]:
        positions = self.state.get("positions", {})
        watched_set = set(self.state.get("watched", []))
        payload = dict(item)
        payload["display_name"] = item["stem"].replace(".", " ")
        payload["pos"] = float(positions.get(item["path"], 0.0) or 0.0)
        payload["watched"] = item["path"] in watched_set
        payload["is_current"] = item["path"] == self.last_played_path
        return payload

    def _filtered_sorted_videos(self) -> list[dict[str, Any]]:
        query = self.search_edit.text().strip().lower()
        positions = self.state.get("positions", {})
        priv_folders, priv_videos = self._private_sets()
        sel_key_norm = _norm_key(self.selected_folder_key)
        seen_paths: set[str] = set()
        filtered = []
        for item in self.all_videos:
            p_norm = _norm_key(item["path"])
            if p_norm in seen_paths:
                continue
            f_norm = _norm_key(item["folder"])
            in_priv = f_norm in priv_folders or p_norm in priv_videos
            if self.selected_folder_key == "__PRIVATE__":
                if self.decoy_unlocked or not (in_priv and self.private_unlocked):
                    continue
            elif sel_key_norm in priv_folders:
                if not (self.private_unlocked and f_norm == sel_key_norm):
                    continue
            else:
                if in_priv:
                    continue
                if self.selected_folder_key == "__CONTINUE__":
                    if float(positions.get(item["path"], 0.0) or 0.0) <= 10:
                        continue
                elif self.selected_folder_key != "__ALL__":
                    if f_norm != sel_key_norm:
                        continue

            if query:
                hay = f"{item['name']} {item['folder_name']}".lower()
                if query not in hay:
                    continue
            seen_paths.add(p_norm)
            filtered.append(item)

        if self.sort_by == "newest":
            filtered.sort(key=lambda x: x["mtime"], reverse=True)
        elif self.sort_by == "size":
            filtered.sort(key=lambda x: x["size_bytes"], reverse=True)
        else:
            filtered.sort(key=lambda x: natural_sort_key(x["name"]))
        return filtered

    def _render_video_list(self) -> None:
        self.video_list.clear()
        is_folders = self.selected_folder_key == "__FOLDERS__"
        is_priv_view = self.selected_folder_key == "__PRIVATE__"
        is_custom_folder = not is_folders and self.selected_folder_key not in ("__ALL__", "__CONTINUE__", "__PRIVATE__")
        self.folder_back_btn.setVisible(is_custom_folder or is_priv_view)
        self.tab_folders_btn.setChecked(is_folders)
        self.tab_all_btn.setChecked(self.selected_folder_key == "__ALL__")
        self.tab_resume_btn.setChecked(self.selected_folder_key == "__CONTINUE__")
        self.private_btn.setChecked(is_priv_view or self.private_unlocked)
        if hasattr(self, "private_settings_btn"):
            self.private_settings_btn.setVisible(is_priv_view and self.private_unlocked)

        if is_folders:
            self._apply_list_layout_mode("folders")
            query = self.search_edit.text().strip().lower()
            positions = self.state.get("positions", {})
            watched_set = set(self.state.get("watched", []))
            priv_set, priv_videos = self._private_sets()
            active_folder = _norm_key(str(Path(self.last_played_path).parent)) if self.last_played_path else ""
            folders: dict[str, dict[str, Any]] = {}
            for item in self.all_videos:
                fkey = item["folder"]
                f_norm = _norm_key(fkey)
                p_norm = _norm_key(item["path"])
                if f_norm in priv_set or p_norm in priv_videos:
                    continue
                if query and query not in item["folder_name"].lower() and query not in item["name"].lower():
                    continue
                if fkey not in folders:
                    folders[fkey] = {
                        "is_folder": True,
                        "folder": fkey,
                        "folder_name": item["folder_name"],
                        "count": 0,
                        "new_count": 0,
                        "watched_count": 0,
                        "next_up": "",
                        "is_active": f_norm == active_folder,
                    }
                folders[fkey]["count"] += 1
                pos = float(positions.get(item["path"], 0.0) or 0.0)
                dur = float(item.get("duration", 0.0) or 0.0)
                is_watched = item["path"] in watched_set or (dur > 60 and pos >= dur * 0.88)
                if is_watched:
                    folders[fkey]["watched_count"] += 1
                elif not folders[fkey]["next_up"]:
                    ep_m = re.search(r"(S\d{1,2}E\d{1,2}|E\d{1,2})", item["name"], re.I)
                    folders[fkey]["next_up"] = ep_m.group(1).upper() if ep_m else item["stem"][:14]
                is_new = pos <= 10 and item["path"] not in watched_set
                if is_new:
                    folders[fkey]["new_count"] += 1

            for cf in self.state.get("custom_folders", []):
                cf_norm = os.path.normpath(cf)
                cf_low = _norm_key(cf_norm)
                if cf_low in priv_set or not os.path.isdir(cf_norm):
                    continue
                if any(_norm_key(k) == cf_low for k in folders):
                    continue
                fname = Path(cf_norm).name or cf_norm
                if query and query not in fname.lower():
                    continue
                folders[cf_norm] = {
                    "is_folder": True,
                    "folder": cf_norm,
                    "folder_name": fname,
                    "count": 0,
                    "new_count": 0,
                    "watched_count": 0,
                    "next_up": "",
                    "is_active": cf_low == active_folder,
                }

            for fdata in sorted(folders.values(), key=lambda x: natural_sort_key(x["folder_name"])):
                lw_item = QListWidgetItem()
                lw_item.setData(Qt.ItemDataRole.UserRole, fdata["folder"])
                lw_item.setData(ROLE_META, fdata)
                lw_item.setToolTip(fdata["folder"])
                self.video_list.addItem(lw_item)
            return

        self._apply_list_layout_mode(self.view_mode)
        for item in self._filtered_sorted_videos():
            lw_item = QListWidgetItem()
            lw_item.setData(Qt.ItemDataRole.UserRole, item["path"])
            lw_item.setData(ROLE_META, self._build_card_payload(item))
            lw_item.setToolTip(item["path"])
            self.video_list.addItem(lw_item)
        self._prioritize_visible_thumbs()

    def _resume_last_movie(self) -> None:
        priv_folders = set(self.state.get("private_folders", []))
        priv_videos = set(self.state.get("private_videos", []))
        if self.last_played_path and Path(self.last_played_path).exists():
            is_priv = (
                str(Path(self.last_played_path).parent) in priv_folders
                or self.last_played_path in priv_videos
            )
            if not is_priv or (self.selected_folder_key == "__PRIVATE__" and self.private_unlocked):
                self.open_paths([self.last_played_path])
                return
        public_videos = [
            x for x in self.all_videos
            if x["folder"] not in priv_folders and x["path"] not in priv_videos
        ]
        if public_videos:
            first_folder = public_videos[0]["folder"]
            q = [x["path"] for x in public_videos if x["folder"] == first_folder]
            self._start_playlist(q, 0)
        else:
            self.open_file_dialog()

    def _play_library_item(self, item: QListWidgetItem) -> None:
        meta = item.data(ROLE_META)
        if isinstance(meta, dict) and meta.get("is_folder"):
            self._select_library_section(meta["folder"])
            return
        path = item.data(Qt.ItemDataRole.UserRole)
        if not path:
            return
        queue = [self.video_list.item(i).data(Qt.ItemDataRole.UserRole) for i in range(self.video_list.count())]
        queue = [q for q in queue if q]
        idx = queue.index(path) if path in queue else 0
        self._start_playlist(queue, idx)

    def _show_sidebar_folder_menu(self, pos: QPoint) -> None:
        item = self.folder_list.itemAt(pos)
        if not item:
            return
        key = item.data(Qt.ItemDataRole.UserRole)
        if not key or str(key).startswith("__"):
            return
        self._open_folder_context_menu(str(key), self.folder_list.mapToGlobal(pos))

    def _open_folder_context_menu(self, fpath: str, global_pos: QPoint) -> None:
        priv_list = list(self.state.get("private_folders", []))
        is_priv = _norm_key(fpath) in {_norm_key(x) for x in priv_list}
        menu = QMenu(self)
        menu.addAction("Open Folder").triggered.connect(lambda: self._select_library_section(fpath))
        if self.selected_folder_key == "__PRIVATE__" or is_priv:
            menu.addAction("Unlock from Private").triggered.connect(
                lambda: self._toggle_folder_privacy(fpath)
            )
        menu.addSeparator()
        menu.addAction("Create New Folder Inside...").triggered.connect(
            lambda: self._create_new_folder_dialog(default_parent=fpath)
        )
        menu.addAction("Rename Folder...").triggered.connect(
            lambda: self._rename_folder_dialog(fpath)
        )
        menu.addAction("Delete Folder Permanently 🗑️").triggered.connect(
            lambda: self._delete_folder_permanently(fpath)
        )
        menu.addSeparator()
        menu.addAction("Open in File Explorer").triggered.connect(
            lambda: subprocess.Popen(["explorer", os.path.normpath(fpath)])
        )
        menu.addAction("Copy Path").triggered.connect(
            lambda: QApplication.clipboard().setText(os.path.normpath(fpath))
        )
        menu.addAction("Properties").triggered.connect(
            lambda: self._show_properties_dialog(fpath, is_folder=True)
        )
        menu.exec(global_pos)

    def _show_video_context_menu(self, pos: QPoint) -> None:
        item = self.video_list.itemAt(pos)
        if not item:
            return
        meta = item.data(ROLE_META)
        if isinstance(meta, dict) and meta.get("is_folder"):
            self._open_folder_context_menu(meta["folder"], self.video_list.mapToGlobal(pos))
            return
        path = item.data(Qt.ItemDataRole.UserRole)
        if not path:
            return

        menu = QMenu(self)
        act_play = menu.addAction("Play / Resume")
        act_start = menu.addAction("Play from Beginning")
        watched_set = set(self.state.get("watched", []))
        priv_videos = list(self.state.get("private_videos", []))
        is_priv_vid = _norm_key(path) in {_norm_key(x) for x in priv_videos}
        act_mark = menu.addAction("Mark as New" if path in watched_set else "Mark as Watched")
        act_priv = None
        if self.selected_folder_key == "__PRIVATE__" or is_priv_vid:
            act_priv = menu.addAction("Remove from Private")
        positions_map = self.state.get("positions", {})
        act_rm_resume = None
        if float(positions_map.get(path, 0.0) or 0.0) > 10 or self.selected_folder_key == "__CONTINUE__":
            act_rm_resume = menu.addAction("Remove from Resume History")
        act_clear_all_resume = None
        if self.selected_folder_key == "__CONTINUE__" and positions_map:
            act_clear_all_resume = menu.addAction("Clear All Resume History 🧹")
        menu.addSeparator()
        act_rename = menu.addAction("Rename File...")
        act_move = menu.addAction("Move Movie to Another Folder...")
        act_new_folder = menu.addAction("Create New Folder...")
        act_delete = menu.addAction("Delete Permanently from Device 🗑️")
        menu.addSeparator()
        act_export = menu.addAction("Export 60fps MP4 for Mobile")
        act_loc = menu.addAction("Open File Location")
        act_copy_path = menu.addAction("Copy Path")
        act_props = menu.addAction("Properties")

        chosen = menu.exec(self.video_list.mapToGlobal(pos))
        if chosen == act_play:
            self._play_library_item(item)
        elif act_priv is not None and chosen == act_priv:
            self._toggle_video_privacy(path)
        elif act_rm_resume is not None and chosen == act_rm_resume:
            self.state.setdefault("positions", {}).pop(path, None)
            if _norm_key(self.last_played_path) == _norm_key(path):
                self.last_played_path = ""
            save_state(self.state)
            self._populate_folders()
            self._render_video_list()
        elif act_clear_all_resume is not None and chosen == act_clear_all_resume:
            self._clear_all_resume_history()
        elif chosen == act_rename:
            self._rename_video_dialog(path)
        elif chosen == act_move:
            self._move_movie_dialog(path)
        elif chosen == act_new_folder:
            self._create_new_folder_dialog(default_parent=str(Path(path).parent))
        elif chosen == act_delete:
            self._delete_video_permanently(path)
        elif chosen == act_copy_path:
            QApplication.clipboard().setText(os.path.normpath(path))
        elif chosen == act_props:
            self._show_properties_dialog(path, is_folder=False)
        elif chosen == act_start:
            self.state.setdefault("positions", {}).pop(path, None)
            save_state(self.state)
            self._play_library_item(item)
        elif chosen == act_mark:
            w = list(self.state.get("watched", []))
            if path in w:
                w.remove(path)
            else:
                w.append(path)
                self.state.setdefault("positions", {}).pop(path, None)
            self.state["watched"] = w
            save_state(self.state)
            self._render_video_list()
        elif chosen == act_export:
            ExportDialog(self, initial_file=path).exec()
        elif chosen == act_loc:
            subprocess.Popen(["explorer", "/select,", os.path.normpath(path)])

    def _create_new_folder_dialog(self, default_parent: str | None = None) -> str | None:
        parent_dir = (
            os.path.normpath(default_parent)
            if default_parent and os.path.isdir(default_parent)
            else str(Path.home() / "Videos" if (Path.home() / "Videos").exists() else Path.home())
        )
        name, ok = QInputDialog.getText(
            self,
            "Create New Folder",
            f"Create inside:\n{parent_dir}\n\nFolder Name:",
        )
        clean_name = re.sub(r'[\\/:*?"<>|]+', "_", name.strip()) if ok else ""
        if not ok or not clean_name or clean_name in (".", ".."):
            return None
        new_path = os.path.normpath(os.path.join(parent_dir, clean_name))
        try:
            os.makedirs(new_path, exist_ok=True)
        except Exception as exc:
            QMessageBox.warning(self, "Folder Error", f"Folder create nahi ho paya:\n{exc}")
            return None
        custom = list(self.state.get("custom_folders", []))
        if all(_norm_key(c) != _norm_key(new_path) for c in custom):
            custom.append(new_path)
            self.state["custom_folders"] = custom
            save_state(self.state)
        self.refresh_library()
        return new_path

    def _move_movie_dialog(self, src_path: str) -> None:
        src = Path(src_path)
        if not src.exists():
            QMessageBox.warning(self, "Missing File", "Yeh movie file disk par nahi mili.")
            return
        cur_parent_key = _norm_key(str(src.parent))
        folder_map: dict[str, str] = {}
        for v in self.all_videos:
            fk = _norm_key(v["folder"])
            if fk != cur_parent_key and os.path.isdir(v["folder"]):
                folder_map[fk] = v["folder"]
        for cf in self.state.get("custom_folders", []):
            fk = _norm_key(cf)
            if fk != cur_parent_key and os.path.isdir(cf):
                folder_map[fk] = os.path.normpath(cf)
        for std in (Path.home() / "Videos", Path.home() / "Downloads", Path("D:\\")):
            if std.exists() and std.is_dir():
                fk = _norm_key(str(std))
                if fk != cur_parent_key:
                    folder_map.setdefault(fk, str(std))

        dlg = QDialog(self)
        dlg.setWindowTitle(f"Move '{src.name}' to Folder")
        dlg.resize(480, 420)
        lay = QVBoxLayout(dlg)
        lw = QListWidget()
        for fpath in sorted(folder_map.values(), key=lambda p: natural_sort_key(Path(p).name or p)):
            it = QListWidgetItem(f"{Path(fpath).name or fpath}   —   {fpath}")
            it.setData(Qt.ItemDataRole.UserRole, fpath)
            lw.addItem(it)
        lay.addWidget(lw, 1)

        btn_row = QHBoxLayout()
        new_btn = QPushButton("+ New Folder...")
        browse_btn = QPushButton("Browse...")
        move_btn = QPushButton("Move Here")
        move_btn.setObjectName("ModePill")
        btn_row.addWidget(new_btn)
        btn_row.addWidget(browse_btn)
        btn_row.addStretch(1)
        btn_row.addWidget(move_btn)
        lay.addLayout(btn_row)

        chosen_dest: list[str] = []

        def _pick_and_close(folder: str) -> None:
            chosen_dest.append(folder)
            dlg.accept()

        lw.itemDoubleClicked.connect(lambda it: _pick_and_close(it.data(Qt.ItemDataRole.UserRole)))
        move_btn.clicked.connect(
            lambda: lw.currentItem() and _pick_and_close(lw.currentItem().data(Qt.ItemDataRole.UserRole))
        )
        new_btn.clicked.connect(lambda: (
            (created := self._create_new_folder_dialog(default_parent=str(src.parent)))
            and _pick_and_close(created)
        ))
        browse_btn.clicked.connect(lambda: (
            (picked := QFileDialog.getExistingDirectory(dlg, "Select Destination Folder", str(src.parent)))
            and _pick_and_close(picked)
        ))

        if dlg.exec() != QDialog.DialogCode.Accepted or not chosen_dest:
            return

        dest_dir = Path(chosen_dest[0])
        dest_dir.mkdir(parents=True, exist_ok=True)
        dst = dest_dir / src.name
        if dst.exists():
            i = 1
            while (dest_dir / f"{src.stem}_{i}{src.suffix}").exists():
                i += 1
            dst = dest_dir / f"{src.stem}_{i}{src.suffix}"

        if self.current_file and _norm_key(self.current_file) == _norm_key(src_path):
            self.stop_playback()
        try:
            shutil.move(str(src), str(dst))
        except Exception as exc:
            QMessageBox.warning(self, "Move Failed", f"Movie move nahi ho payi:\n{exc}")
            return

        dst_str = os.path.normpath(str(dst))
        positions = self.state.setdefault("positions", {})
        if src_path in positions:
            positions[dst_str] = positions.pop(src_path)
        watched = self.state.get("watched", [])
        if src_path in watched:
            self.state["watched"] = [dst_str if p == src_path else p for p in watched]
        recent = self.state.get("recent", [])
        if src_path in recent:
            self.state["recent"] = [dst_str if p == src_path else p for p in recent]
        priv_v = self.state.get("private_videos", [])
        if any(_norm_key(p) == _norm_key(src_path) for p in priv_v):
            self.state["private_videos"] = [
                dst_str if _norm_key(p) == _norm_key(src_path) else p for p in priv_v
            ]
        custom = list(self.state.get("custom_folders", []))
        if all(_norm_key(c) != _norm_key(str(dest_dir)) for c in custom):
            custom.append(os.path.normpath(str(dest_dir)))
            self.state["custom_folders"] = custom
        save_state(self.state)
        self.refresh_library()

    def _delete_video_permanently(self, target_path: str) -> None:
        p = Path(target_path)
        size_lbl = format_size(p.stat().st_size) if p.exists() else ""
        reply = QMessageBox.warning(
            self,
            "Delete Permanently from Device",
            f"'{p.name}' ({size_lbl})\n\nKya aap is movie ko laptop se PERMANENTLY delete karna chahte hain?\nYeh Recycle Bin me nahi jayegi — hamesha ke liye delete hogi!",
            QMessageBox.StandardButton.Yes | QMessageBox.StandardButton.Cancel,
            QMessageBox.StandardButton.Cancel,
        )
        if reply != QMessageBox.StandardButton.Yes:
            return
        if self.current_file and _norm_key(self.current_file) == _norm_key(target_path):
            self.stop_playback()
        try:
            if p.exists():
                self._set_win_hidden(str(p), False)
                p.unlink()
        except Exception as exc:
            QMessageBox.warning(self, "Delete Failed", f"Delete nahi ho paya:\n{exc}")
            return

        t_key = _norm_key(target_path)
        self.state.setdefault("positions", {}).pop(target_path, None)
        self.state["watched"] = [x for x in self.state.get("watched", []) if _norm_key(x) != t_key]
        self.state["recent"] = [x for x in self.state.get("recent", []) if _norm_key(x) != t_key]
        self.state["private_videos"] = [x for x in self.state.get("private_videos", []) if _norm_key(x) != t_key]
        save_state(self.state)
        if _norm_key(self.last_played_path) == t_key:
            self.last_played_path = ""
        self._meta_cache.pop(target_path, None)
        self.refresh_library()

    def _delete_selected_library_item(self) -> None:
        if self.stack.currentIndex() != 0:
            return
        item = self.video_list.currentItem()
        if not item:
            return
        meta = item.data(ROLE_META)
        if isinstance(meta, dict) and meta.get("is_folder"):
            self._delete_folder_permanently(meta["folder"])
        else:
            path = item.data(Qt.ItemDataRole.UserRole)
            if path:
                self._delete_video_permanently(str(path))

    def _rename_selected_library_item(self) -> None:
        if self.stack.currentIndex() != 0:
            return
        item = self.video_list.currentItem()
        if not item:
            return
        meta = item.data(ROLE_META)
        if isinstance(meta, dict) and meta.get("is_folder"):
            self._rename_folder_dialog(meta["folder"])
        else:
            path = item.data(Qt.ItemDataRole.UserRole)
            if path:
                self._rename_video_dialog(str(path))

    def _is_protected_root(self, folder_path: str) -> bool:
        p = Path(os.path.normpath(folder_path))
        if p == p.parent:  # Drive root like C:\ or D:\
            return True
        home = Path(os.path.normpath(str(Path.home())))
        return _norm_key(str(p)) == _norm_key(str(home))

    def _delete_folder_permanently(self, folder_path: str) -> None:
        import shutil

        if self._is_protected_root(folder_path):
            QMessageBox.warning(
                self,
                "Protected Folder",
                f"'{folder_path}' ek root/system folder hai — isko delete nahi kiya ja sakta!",
            )
            return
        p = Path(folder_path)
        if not p.exists():
            return
        file_count = 0
        total_bytes = 0
        for root, _dirs, files in os.walk(p):
            for fn in files:
                file_count += 1
                try:
                    total_bytes += os.path.getsize(os.path.join(root, fn))
                except OSError:
                    pass
        reply = QMessageBox.warning(
            self,
            "Delete Folder Permanently",
            f"Folder: '{p.name}'\nLocation: {p.parent}\nFiles: {file_count} ({format_size(total_bytes)})\n\n"
            "Kya aap is folder aur iske andar ki SAARI files ko laptop se PERMANENTLY delete karna chahte hain?\n"
            "Yeh Recycle Bin me nahi jayegi!",
            QMessageBox.StandardButton.Yes | QMessageBox.StandardButton.Cancel,
            QMessageBox.StandardButton.Cancel,
        )
        if reply != QMessageBox.StandardButton.Yes:
            return
        f_key = _norm_key(str(p))
        if self.current_file and _norm_key(self.current_file).startswith(f_key + os.sep):
            self.stop_playback()
        try:
            self._set_win_hidden(str(p), False)
            for root, dirs, files in os.walk(p):
                for name in dirs + files:
                    self._set_win_hidden(os.path.join(root, name), False)
            shutil.rmtree(str(p))
        except Exception as exc:
            QMessageBox.warning(self, "Delete Folder Failed", f"Folder delete nahi ho paya:\n{exc}")
            return

        prefix = f_key + os.sep
        self.state["positions"] = {
            k: v for k, v in self.state.get("positions", {}).items()
            if not _norm_key(k).startswith(prefix)
        }
        self.state["watched"] = [x for x in self.state.get("watched", []) if not _norm_key(x).startswith(prefix)]
        self.state["recent"] = [x for x in self.state.get("recent", []) if not _norm_key(x).startswith(prefix)]
        self.state["private_videos"] = [x for x in self.state.get("private_videos", []) if not _norm_key(x).startswith(prefix)]
        self.state["private_folders"] = [x for x in self.state.get("private_folders", []) if _norm_key(x) != f_key and not _norm_key(x).startswith(prefix)]
        self.state["extra_folders"] = [x for x in self.state.get("extra_folders", []) if _norm_key(x) != f_key and not _norm_key(x).startswith(prefix)]
        if _norm_key(self.last_played_path).startswith(prefix):
            self.last_played_path = ""
        if _norm_key(self.selected_folder_key) == f_key:
            self.selected_folder_key = "__FOLDERS__"
        save_state(self.state)
        self.refresh_library()

    def _rename_folder_dialog(self, folder_path: str) -> None:
        if self._is_protected_root(folder_path):
            QMessageBox.warning(self, "Protected Folder", "Root folder rename nahi ho sakta.")
            return
        p = Path(folder_path)
        new_name, ok = QInputDialog.getText(self, "Rename Folder", "New Folder Name:", text=p.name)
        clean = re.sub(r'[\\/:*?"<>|]+', "_", new_name.strip()) if ok else ""
        if not ok or not clean or clean in (".", "..") or clean == p.name:
            return
        new_path = p.parent / clean
        if new_path.exists():
            QMessageBox.warning(self, "Rename Failed", f"'{clean}' naam ka folder pehle se maujood hai.")
            return
        try:
            os.rename(str(p), str(new_path))
        except Exception as exc:
            QMessageBox.warning(self, "Rename Failed", f"Folder rename nahi ho paya:\n{exc}")
            return
        old_prefix = _norm_key(str(p))
        def _swap(val: str) -> str:
            nv = _norm_key(val)
            if nv == old_prefix:
                return str(new_path)
            if nv.startswith(old_prefix + os.sep):
                return str(new_path) + val[len(str(p)):]
            return val
        self.state["positions"] = {_swap(k): v for k, v in self.state.get("positions", {}).items()}
        self.state["watched"] = [_swap(x) for x in self.state.get("watched", [])]
        self.state["recent"] = [_swap(x) for x in self.state.get("recent", [])]
        self.state["private_videos"] = [_swap(x) for x in self.state.get("private_videos", [])]
        self.state["private_folders"] = [_swap(x) for x in self.state.get("private_folders", [])]
        self.state["extra_folders"] = [_swap(x) for x in self.state.get("extra_folders", [])]
        if _norm_key(self.selected_folder_key) == old_prefix:
            self.selected_folder_key = str(new_path)
        save_state(self.state)
        self.refresh_library()

    def _rename_video_dialog(self, target_path: str) -> None:
        p = Path(target_path)
        new_stem, ok = QInputDialog.getText(self, "Rename File", f"New name ({p.suffix}):", text=p.stem)
        clean = re.sub(r'[\\/:*?"<>|]+', "_", new_stem.strip()) if ok else ""
        if not ok or not clean or clean == p.stem:
            return
        new_path = p.parent / f"{clean}{p.suffix}"
        if new_path.exists():
            QMessageBox.warning(self, "Rename Failed", f"'{new_path.name}' pehle se maujood hai.")
            return
        if self.current_file and _norm_key(self.current_file) == _norm_key(target_path):
            self.stop_playback()
        try:
            os.rename(str(p), str(new_path))
            for ext in (".srt", ".hinglish.srt", ".hindi_dub.m4a"):
                side = p.parent / f"{p.stem}{ext}"
                if side.exists():
                    try:
                        os.rename(str(side), str(p.parent / f"{clean}{ext}"))
                    except OSError:
                        pass
        except Exception as exc:
            QMessageBox.warning(self, "Rename Failed", f"File rename nahi ho paya:\n{exc}")
            return
        t_key = _norm_key(target_path)
        np = str(new_path)
        if target_path in self.state.get("positions", {}):
            self.state["positions"][np] = self.state["positions"].pop(target_path)
        self.state["watched"] = [np if _norm_key(x) == t_key else x for x in self.state.get("watched", [])]
        self.state["recent"] = [np if _norm_key(x) == t_key else x for x in self.state.get("recent", [])]
        self.state["private_videos"] = [np if _norm_key(x) == t_key else x for x in self.state.get("private_videos", [])]
        if _norm_key(self.last_played_path) == t_key:
            self.last_played_path = np
        save_state(self.state)
        self.refresh_library()

    def _show_properties_dialog(self, path: str, is_folder: bool = False) -> None:
        from datetime import datetime
        p = Path(path)
        if not p.exists():
            return
        st = p.stat()
        mod = datetime.fromtimestamp(st.st_mtime).strftime("%Y-%m-%d %H:%M:%S")
        if is_folder:
            f_cnt = 0
            tot_b = 0
            for root, _dirs, files in os.walk(p):
                for fn in files:
                    f_cnt += 1
                    try:
                        tot_b += os.path.getsize(os.path.join(root, fn))
                    except OSError:
                        pass
            info = (
                f"Folder: {p.name}\n"
                f"Path: {os.path.normpath(str(p))}\n"
                f"Total Files: {f_cnt}\n"
                f"Total Size: {format_size(tot_b)}\n"
                f"Modified: {mod}"
            )
        else:
            meta = self._meta_cache.get(str(p), {})
            res = f"{meta.get('width', '?')}x{meta.get('height', '?')}" if meta.get("width") else "Unknown"
            dur = format_time(float(meta.get("duration", 0) or 0)) if meta.get("duration") else "Unknown"
            info = (
                f"File: {p.name}\n"
                f"Path: {os.path.normpath(str(p))}\n"
                f"Format: {p.suffix.upper().lstrip('.')}\n"
                f"Size: {format_size(st.st_size)}\n"
                f"Resolution: {res}\n"
                f"Duration: {dur}\n"
                f"Modified: {mod}"
            )
        QMessageBox.information(self, "Properties", info)

    # === PLAYLIST & PLAYBACK ===
    def open_file_dialog(self) -> None:
        files, _ = QFileDialog.getOpenFileNames(
            self,
            "Select Movie",
            str(Path("D:\\") if Path("D:\\").exists() else Path.home()),
            "Video Files (*.mkv *.mp4 *.avi *.mov *.webm *.m4v *.ts *.wmv);;All Files (*.*)",
        )
        if files:
            self.open_paths(files)

    def open_paths(self, paths: list[str]) -> None:
        videos: list[str] = []
        subs: list[str] = []
        for raw in paths:
            p = Path(raw)
            if not p.exists():
                continue
            ext = p.suffix.lower()
            if ext in SUB_EXTS:
                subs.append(str(p))
            elif ext in VIDEO_EXTS or p.is_file():
                videos.append(str(p))

        for sub in subs:
            if self.current_file:
                try:
                    self.player.sub_add(sub)
                    self.player.show_text(f"Subtitle added: {Path(sub).name}", 1800)
                except Exception:
                    pass

        if videos:
            if len(videos) == 1:
                # Auto-load sibling videos from the same folder for Next/Prev!
                folder = Path(videos[0]).parent
                siblings = sorted(
                    [str(f) for f in folder.iterdir() if f.is_file() and f.suffix.lower() in VIDEO_EXTS],
                    key=lambda s: natural_sort_key(Path(s).name),
                )
                queue = siblings if videos[0] in siblings else videos
                self._start_playlist(queue, queue.index(videos[0]))
            else:
                self._start_playlist(videos, 0)

    def _start_playlist(self, queue: list[str], index: int) -> None:
        if not queue:
            return
        self.playlist = queue
        self._play_playlist_index(max(0, min(index, len(queue) - 1)))

    def _play_playlist_index(self, index: int, auto: bool = False) -> None:
        if not self.playlist or index < 0 or index >= len(self.playlist):
            return
        self._save_current_position()

        target = self.playlist[index]
        self.playlist_index = index
        self.current_file = target
        self.last_played_path = target
        self._eof_handled_for = None

        self.stack.setCurrentIndex(1)
        self._set_player_bars_mode(in_player=True)
        self._refresh_playlist_drawer()

        counter = f"[{index + 1} / {len(self.playlist)}]  " if len(self.playlist) > 1 else ""
        self.title_label.setText(f"{counter}{Path(target).name}")
        self.setWindowTitle(f"{Path(target).name} — CineFlow 60")

        saved_pos = self.state.get("positions", {}).get(target, 0)
        if self.sub_thread and self.sub_thread.isRunning():
            self.sub_thread.cancel_event.set()
        try:
            for tr in list(self.player.track_list or []):
                if tr.get("type") == "sub" and tr.get("external"):
                    self.player.command("sub-remove", tr["id"])
        except Exception:
            pass
        self.player.play(target)
        self.player.pause = False
        self.top_bar.setVisible(True)
        self.bottom_bar.setVisible(not self.is_locked)
        self.idle_timer.start()
        QTimer.singleShot(550, lambda p=target: self._auto_enable_hinglish(p))
        QTimer.singleShot(900, self._maybe_auto_skip_intro)
        if auto:
            try:
                self.player.show_text(f"Playing Next: {Path(target).stem}", 2000)
            except Exception:
                pass
        if saved_pos and saved_pos > 10 and not auto:
            QTimer.singleShot(450, lambda pos=saved_pos: self._resume_to(pos))

        self._record_recent(target)
        self._update_prev_next_buttons()

    def _update_prev_next_buttons(self) -> None:
        has_many = len(self.playlist) > 1
        self.prev_btn.setEnabled(has_many and (self.playlist_index > 0 or self.loop_mode == "all"))
        self.next_btn.setEnabled(has_many and (self.playlist_index < len(self.playlist) - 1 or self.loop_mode == "all"))

    def has_next(self) -> bool:
        return self.playlist_index + 1 < len(self.playlist)

    def play_next(self, auto: bool = False) -> None:
        if not self.playlist:
            return
        if self.shuffle_enabled and len(self.playlist) > 1:
            import random
            choices = [i for i in range(len(self.playlist)) if i != self.playlist_index]
            self._play_playlist_index(random.choice(choices), auto=auto)
            return
        nxt = self.playlist_index + 1
        if nxt >= len(self.playlist):
            if self.loop_mode == "all":
                nxt = 0
            else:
                try:
                    self.player.show_text("End of Playlist", 1400)
                except Exception:
                    pass
                return
        self._play_playlist_index(nxt, auto=auto)

    def play_prev(self) -> None:
        if not self.playlist:
            return
        prv = self.playlist_index - 1
        if prv < 0:
            if self.loop_mode == "all":
                prv = len(self.playlist) - 1
            else:
                try:
                    self.player.show_text("First Video in Playlist", 1400)
                except Exception:
                    pass
                return
        self._play_playlist_index(prv)

    def _refresh_playlist_drawer(self) -> None:
        self.playlist_widget.clear()
        total = len(self.playlist)
        self.playlist_hdr.setText(f"UP NEXT PLAYLIST ({self.playlist_index + 1}/{total})")
        for idx, path in enumerate(self.playlist):
            prefix = "▶  " if idx == self.playlist_index else f"{idx + 1}.  "
            lw = QListWidgetItem(f"{prefix}{Path(path).stem.replace('.', ' ')}")
            lw.setData(Qt.ItemDataRole.UserRole, idx)
            lw.setToolTip(path)
            self.playlist_widget.addItem(lw)
        if 0 <= self.playlist_index < self.playlist_widget.count():
            self.playlist_widget.setCurrentRow(self.playlist_index)

    def _on_playlist_item_clicked(self, item: QListWidgetItem) -> None:
        idx = item.data(Qt.ItemDataRole.UserRole)
        if isinstance(idx, int):
            self._play_playlist_index(idx)

    def _toggle_playlist_drawer(self) -> None:
        vis = self.playlist_btn.isChecked()
        self.playlist_drawer.setVisible(vis)

    def _toggle_playlist_drawer_shortcut(self) -> None:
        if self.stack.currentIndex() == 1:
            self.playlist_btn.setChecked(not self.playlist_btn.isChecked())
            self._toggle_playlist_drawer()

    def _on_auto_next_toggled(self, checked: bool) -> None:
        self.state["auto_next"] = checked
        save_state(self.state)

    def _resume_to(self, pos: float) -> None:
        try:
            dur = self.player.duration or 0
            if dur > 0 and pos < dur - 20:
                self.player.time_pos = pos
                self.player.show_text(f"Resumed at {format_time(pos)}", 1800)
        except Exception:
            pass

    def _record_recent(self, path: str) -> None:
        recent = [x for x in self.state.get("recent", []) if x != path]
        recent.insert(0, path)
        self.state["recent"] = recent[:20]
        save_state(self.state)

    def _save_current_position(self) -> None:
        if not self.current_file:
            return
        try:
            pos = self.player.time_pos
            dur = self.player.duration
            if pos is not None and dur:
                positions = self.state.setdefault("positions", {})
                watched = list(self.state.get("watched", []))
                if pos > dur - 25:
                    positions.pop(self.current_file, None)
                    if self.current_file not in watched:
                        watched.append(self.current_file)
                    self.state["watched"] = watched
                elif pos > 10:
                    positions[self.current_file] = round(float(pos), 1)
                save_state(self.state)
        except Exception:
            pass

    def toggle_pause(self) -> None:
        if not self.current_file or self.is_locked:
            return
        try:
            self.player.pause = not bool(self.player.pause)
        except Exception:
            pass

    def stop_playback(self) -> None:
        self._on_seek_hover_left()
        self._save_current_position()
        self.idle_timer.stop()
        self.top_bar.setVisible(True)
        self.setCursor(Qt.CursorShape.ArrowCursor)
        if self.is_locked:
            self.is_locked = False
        try:
            self.player.command("stop")
        except Exception:
            pass
        self.current_file = None
        self.stack.setCurrentIndex(0)
        self._set_player_bars_mode(in_player=False)
        self.title_label.setText("Offline Movie Library")
        self.fps_badge.setText(f"{self._public_video_count()} MOVIES • READY")
        self.setWindowTitle("CineFlow 60 — MX Cinema Player")
        self.time_cur.setText("00:00")
        self.time_tot.setText("00:00")
        self.seek_slider.setValue(0)
        self._populate_folders()
        self._render_video_list()
        if self.is_fullscreen:
            self._exit_fullscreen()

    # === 60FPS MODES & MX PLAYER CONTROLS ===
    def set_mode(self, mode_key: str, save: bool = True) -> None:
        if mode_key not in MODES:
            return
        self.current_mode = mode_key
        for k, btn in self.mode_buttons.items():
            btn.setChecked(k == mode_key)
        if hasattr(self, "mode_btn"):
            short_lbl = {"eco": "Eco", "smooth": "Smooth 60", "ultra": "Ultra 60"}.get(
                mode_key, MODES[mode_key]["label"]
            )
            self.mode_btn.setText(f"{short_lbl} ▾")
            self.mode_btn.setChecked(mode_key != "eco")

        cfg = MODES[mode_key]
        for prop, val in cfg["props"].items():
            try:
                setattr(self.player, prop.replace("-", "_"), val)
            except Exception:
                try:
                    self.player[prop] = val
                except Exception:
                    pass

        try:
            if cfg.get("vf") and Path(MV60_SCRIPT).exists():
                self.player.command(
                    "vf",
                    "set",
                    f'vapoursynth=file="{MV60_SCRIPT}":buffered-frames=2:concurrent-frames=1',
                )
            else:
                self.player.command("vf", "clr", "")
            if self.current_file:
                self.player.seek(0, reference="relative")
        except Exception:
            pass

        try:
            self.player.show_text(f"Mode: {MODES[mode_key]['label']}", 1600)
        except Exception:
            pass

        if save:
            self.state["mode"] = mode_key
            save_state(self.state)

    def _safe_duration(self) -> float:
        try:
            return float(self.player.duration or 0.0)
        except Exception:
            return 0.0

    def seek_relative(self, seconds: int) -> None:
        if not self.current_file or self.is_locked:
            return
        try:
            self.player.seek(seconds, reference="relative")
            sign = "+" if seconds > 0 else ""
            self.player.show_text(f"{sign}{seconds}s", 900)
        except Exception:
            pass

    def _on_seek_start(self) -> None:
        self.is_seeking = True

    def _on_seek_move(self, value: int) -> None:
        dur = self._safe_duration()
        if dur:
            sec = (value / 10000.0) * dur
            self.time_cur.setText(format_time(sec))
            ratio = max(0.0, min(1.0, value / 10000.0))
            local_x = int(7 + ratio * max(1, self.seek_slider.width() - 14))
            gx = self.seek_slider.mapToGlobal(QPoint(local_x, 0)).x()
            self._on_seek_hover(sec, gx)

    def _on_seek_end(self) -> None:
        try:
            dur = self._safe_duration()
            if dur:
                target_sec = (self.seek_slider.value() / 10000.0) * dur
                self._seek_lock_until = time.monotonic() + 0.85
                self.player.command("seek", f"{target_sec:.3f}", "absolute+exact")
        except Exception:
            pass
        self._on_seek_hover_left()
        self.is_seeking = False

    def _toggle_remaining_time(self) -> None:
        self.show_remaining_time = not self.show_remaining_time

    def set_volume(self, value: int) -> None:
        try:
            self.player.volume = value
            self.state["volume"] = value
            self.mute_btn.setText("Muted" if bool(self.player.mute) else f"Vol {value}%")
            save_state(self.state)
        except Exception:
            pass

    def adjust_volume(self, delta: int) -> None:
        if self.is_locked:
            return
        val = max(0, min(200, self.vol_slider.value() + delta))
        self.vol_slider.setValue(val)
        try:
            self.player.show_text(f"Volume: {val}%", 900)
        except Exception:
            pass

    def _on_screen_bright_init(self, supported: bool, cur_pct: int) -> None:
        self.screen_bright_supported = supported
        if supported:
            self.brightness_pct = max(0, min(100, int(cur_pct)))
            self.bright_btn.setText(f"Bright {self.brightness_pct}% ▾")
            try:
                self.player.brightness = 0
            except Exception:
                pass
        else:
            self.set_brightness(self.brightness_pct, show_osd=False, save=False)

    def set_brightness(self, pct: int, show_osd: bool = True, save: bool = True) -> None:
        """Adjust real laptop screen backlight (MX Player style), falling back to gamma."""
        val = max(0, min(100, int(pct)))
        self.brightness_pct = val
        self.bright_btn.setText(f"Bright {val}% ▾")
        if self.screen_bright_supported:
            self.screen_bright.set_brightness(val)
            try:
                self.player.brightness = 0
                if show_osd and self.current_file:
                    self.player.show_text(f"Screen Brightness: {val}%", 900)
            except Exception:
                pass
        else:
            # Fallback on external monitors without WMI: use gamma curve (keeps blacks deep).
            try:
                self.player.brightness = 0
                self.player.gamma = int(round((val - 50) * 0.6))
                if show_osd and self.current_file:
                    self.player.show_text(f"Video Brightness: {val}%", 900)
            except Exception:
                pass
        if save:
            self.state["brightness"] = val
            save_state(self.state)

    def adjust_brightness(self, delta: int) -> None:
        if self.is_locked:
            return
        self.set_brightness(self.brightness_pct + delta, show_osd=True, save=True)

    def set_gamma(self, boost: int, show_osd: bool = True, save: bool = True) -> None:
        """VLC-style Night/Gamma boost (brightens dark scenes while keeping true blacks)."""
        val = max(0, min(45, int(boost)))
        self.gamma_boost = val
        try:
            self.player.brightness = 0
            self.player.gamma = val
            if show_osd and self.current_file:
                self.player.show_text("Night Gamma: Normal" if val == 0 else f"Night Gamma: +{val}", 900)
        except Exception:
            pass
        if save:
            self.state["gamma"] = val
            save_state(self.state)
        self.night_btn.setChecked(val > 0)
        self.night_btn.setText("Night" if val == 0 else f"Night +{val}")

    def _cycle_night_gamma(self) -> None:
        steps = [0, 15, 30]
        cur = min(steps, key=lambda x: abs(x - self.gamma_boost))
        nxt = steps[(steps.index(cur) + 1) % len(steps)]
        self.set_gamma(nxt, show_osd=True, save=True)

    def _cycle_rotate(self) -> None:
        self.rotate_deg = (self.rotate_deg + 90) % 360
        try:
            self.player.video_rotate = self.rotate_deg
            self.player.show_text(f"Rotate: {self.rotate_deg}°", 1000)
        except Exception:
            pass
        self.rotate_btn.setText("Rotate" if self.rotate_deg == 0 else f"Rotate {self.rotate_deg}°")

    def _show_brightness_menu(self) -> None:
        menu = QMenu(self)
        panel = QWidget(menu)
        lay = QVBoxLayout(panel)
        lay.setContentsMargins(12, 10, 12, 10)
        lay.setSpacing(6)

        mode_name = "Screen Backlight" if self.screen_bright_supported else "Display Brightness"
        hdr = QLabel(f"{mode_name}: {self.brightness_pct}%")
        hdr.setStyleSheet("color: #38f2ff; font-weight: 700;")
        lay.addWidget(hdr)

        slider = QSlider(Qt.Orientation.Horizontal)
        slider.setRange(0, 100)
        slider.setFixedWidth(185)
        slider.setValue(self.brightness_pct)
        slider.valueChanged.connect(lambda v: (hdr.setText(f"{mode_name}: {v}%"), self.set_brightness(v)))
        lay.addWidget(slider)

        ghdr = QLabel(f"Dark Scene Boost (VLC Gamma): +{self.gamma_boost}")
        ghdr.setStyleSheet("color: #cbd5e1; font-weight: 600; margin-top: 6px;")
        lay.addWidget(ghdr)

        gslider = QSlider(Qt.Orientation.Horizontal)
        gslider.setRange(0, 45)
        gslider.setFixedWidth(185)
        gslider.setValue(self.gamma_boost)
        gslider.valueChanged.connect(lambda v: (ghdr.setText(f"Dark Scene Boost (VLC Gamma): +{v}"), self.set_gamma(v)))
        lay.addWidget(gslider)

        tip = QLabel("Tip: Scroll LEFT side of video for Screen Brightness")
        tip.setStyleSheet("color: #94a3b8; font-size: 11px; margin-top: 2px;")
        lay.addWidget(tip)

        w_act = QWidgetAction(menu)
        w_act.setDefaultWidget(panel)
        menu.addAction(w_act)
        menu.addSeparator()
        menu.addAction("Reset Dark Scene Boost (Normal)").triggered.connect(lambda: self.set_gamma(0))
        menu.exec(self.bright_btn.mapToGlobal(QPoint(0, -menu.sizeHint().height())))

    def toggle_mute(self) -> None:
        try:
            muted = not bool(self.player.mute)
            self.player.mute = muted
            self.mute_btn.setText("Muted" if muted else f"Vol {self.vol_slider.value()}%")
        except Exception:
            pass

    def _cycle_ab_loop(self) -> None:
        try:
            a_val = self.player["ab-loop-a"]
            b_val = self.player["ab-loop-b"]
            if a_val in (None, "no"):
                pos = float(self.player.time_pos or 0.0)
                self.player["ab-loop-a"] = pos
                self.player.show_text(f"A–B Loop: Point A set ({format_time(pos)})", 1800)
            elif b_val in (None, "no"):
                pos = float(self.player.time_pos or 0.0)
                if pos <= float(a_val) + 0.5:
                    self.player.show_text("Point B must be after Point A", 1500)
                    return
                self.player["ab-loop-b"] = pos
                self.player.show_text(
                    f"A–B Loop ON: {format_time(float(a_val))} → {format_time(pos)}", 2000
                )
            else:
                self.player["ab-loop-a"] = "no"
                self.player["ab-loop-b"] = "no"
                self.player.show_text("A–B Loop: Cleared", 1400)
        except Exception:
            pass

    def _toggle_shuffle(self) -> None:
        self.shuffle_enabled = not self.shuffle_enabled
        try:
            self.player.show_text(
                f"Shuffle: {'ON' if self.shuffle_enabled else 'OFF'}", 1400
            )
        except Exception:
            pass

    def _frame_step(self) -> None:
        try:
            self.player.command("frame-step")
        except Exception:
            pass

    def _show_speed_menu(self) -> None:
        dlg = QDialog(self)
        dlg.setWindowTitle("Playback Speed (0.25x – 4.0x)")
        dlg.setFixedWidth(340)
        lay = QVBoxLayout(dlg)
        cur = round(float(self.player.speed or 1.0), 2)
        lbl = QLabel(f"Speed: {cur:.2f}x")
        lbl.setStyleSheet("color: #38f2ff; font-weight: 700; font-size: 14px;")
        lbl.setAlignment(Qt.AlignmentFlag.AlignCenter)
        lay.addWidget(lbl)
        slider = QSlider(Qt.Orientation.Horizontal)
        slider.setRange(25, 400)
        slider.setValue(int(cur * 100))
        slider.valueChanged.connect(
            lambda v: (lbl.setText(f"Speed: {v / 100:.2f}x"), self._set_speed(v / 100))
        )
        lay.addWidget(slider)
        preset_row = QHBoxLayout()
        for spd in (0.5, 1.0, 1.25, 1.5, 2.0, 3.0):
            b = QPushButton(f"{spd:g}x")
            b.clicked.connect(lambda _c=False, s=spd: (slider.setValue(int(s * 100)), dlg.accept()))
            preset_row.addWidget(b)
        lay.addLayout(preset_row)
        dlg.exec()

    def _set_speed(self, spd: float) -> None:
        try:
            self.player.speed = spd
            self.speed_btn.setText(f"{spd:g}x ▾")
            self.player.show_text(f"Speed: {spd:g}x", 1200)
        except Exception:
            pass

    def _show_aspect_menu(self) -> None:
        menu = QMenu(self)
        for key, label, _ps, _ao, _ka, _vu in ASPECT_MODES:
            act = menu.addAction(f"{'✓ ' if key == self.aspect_mode else '   '}{label}")
            act.triggered.connect(lambda _c=False, k=key: self._apply_aspect_mode(k))
        menu.exec(self.aspect_btn.mapToGlobal(QPoint(0, -menu.sizeHint().height())))

    def _cycle_aspect_mode(self) -> None:
        keys = [m[0] for m in ASPECT_MODES]
        idx = (keys.index(self.aspect_mode) + 1) % len(keys) if self.aspect_mode in keys else 0
        self._apply_aspect_mode(keys[idx])

    def _apply_aspect_mode(self, mode_key: str, show_osd: bool = True, save: bool = True) -> None:
        if mode_key == "fill":
            mode_key = "crop"
        entry = next((m for m in ASPECT_MODES if m[0] == mode_key), ASPECT_MODES[0])
        key, label, panscan, aspect_ov, keepaspect, unscaled = entry
        self.aspect_mode = key
        short_lbl = "Fit" if key == "fit" else label
        self.aspect_btn.setText(short_lbl)
        try:
            self.player["video-unscaled"] = unscaled
            self.player["panscan"] = panscan
            self.player["video-aspect-override"] = aspect_ov
            self.player["keepaspect"] = keepaspect
            if show_osd and self.current_file:
                self.player.show_text(f"Screen: {label}", 1200)
        except Exception:
            pass
        if save:
            self.state["aspect_mode"] = key
            save_state(self.state)

    def _cycle_loop_mode(self) -> None:
        order = ["off", "all", "one"]
        idx = (order.index(self.loop_mode) + 1) % len(order) if self.loop_mode in order else 0
        self.loop_mode = order[idx]
        self.state["loop_mode"] = self.loop_mode
        save_state(self.state)
        self._update_loop_btn()
        self._update_prev_next_buttons()
        try:
            self.player.show_text(f"Repeat: {self.loop_mode.upper()}", 1200)
        except Exception:
            pass

    def _update_loop_btn(self) -> None:
        labels = {"off": "Loop: Off", "all": "Loop: All", "one": "Loop: 1"}
        self.loop_btn.setText(labels.get(self.loop_mode, "Loop: Off"))

    def adjust_audio_delay(self, delta: float) -> None:
        try:
            cur = float(self.player.audio_delay or 0.0)
            nxt = round(cur + delta, 2)
            self.player.audio_delay = nxt
            self.player.show_text(f"Audio Sync: {nxt:+.1f}s", 1400)
        except Exception:
            pass

    def cycle_audio(self) -> None:
        if not self.current_file:
            return
        try:
            self.player.command("cycle", "audio")
            aid = self.player.aid
            self.player.show_text(f"Audio Track: #{aid}", 1500)
        except Exception:
            pass

    def _show_audio_menu(self) -> None:
        if not self.current_file:
            return
        menu = QMenu(self)
        tracks = [t for t in (self.player.track_list or []) if t.get("type") == "audio"]
        cur_aid = self.player.aid
        if tracks:
            for tr in tracks:
                tid = tr.get("id")
                lang = (tr.get("lang") or "und").upper()
                title = tr.get("title") or tr.get("codec") or f"Track {tid}"
                mark = "✓ " if tid == cur_aid else "   "
                act = menu.addAction(f"{mark}#{tid}: {lang} ({title})")
                act.triggered.connect(lambda _c=False, i=tid: self._set_audio_track(i))
        else:
            no_act = menu.addAction("No audio tracks detected")
            no_act.setEnabled(False)

        menu.addSeparator()
        cur_delay = float(self.player.audio_delay or 0.0)
        sync_menu = menu.addMenu(f"Audio Sync ({cur_delay:+.1f}s)")
        sync_menu.addAction("Delay -0.1s").triggered.connect(lambda: self.adjust_audio_delay(-0.1))
        sync_menu.addAction("Delay +0.1s").triggered.connect(lambda: self.adjust_audio_delay(0.1))
        sync_menu.addAction("Reset (0.0s)").triggered.connect(lambda: self._reset_audio_delay())
        vb_act = menu.addAction("Voice Booster (Loud Dialogue)")
        vb_act.setCheckable(True)
        vb_act.setChecked(self.voice_boost_on)
        vb_act.triggered.connect(self._toggle_voice_booster)
        menu.exec(self.audio_btn.mapToGlobal(QPoint(0, self.audio_btn.height())))

    def _toggle_voice_booster(self) -> None:
        self.voice_boost_on = not self.voice_boost_on
        try:
            if self.voice_boost_on:
                self.player.command(
                    "af",
                    "add",
                    "@cfvoice:lavfi=[highpass=f=220,lowpass=f=3600,acompressor=threshold=-20dB:ratio=4:attack=5:release=60,volume=2.0]",
                )
                self.player.show_text("Voice Booster: ON (Loud Dialogue)", 1800)
            else:
                self.player.command("af", "remove", "@cfvoice")
                self.player.show_text("Voice Booster: OFF", 1500)
        except Exception:
            pass

    def _toggle_amoled_vignette(self) -> None:
        self.amoled_vignette_on = not self.amoled_vignette_on
        try:
            if self.amoled_vignette_on:
                self.player.command("vf", "add", "@cfvig:lavfi=[vignette=angle=PI/7:mode=forward]")
                self.player.gamma = -4
                self.player.show_text("AMOLED Eye Care: Soft ON", 1800)
            else:
                self.player.command("vf", "remove", "@cfvig")
                self.player.gamma = 0
                self.player.show_text("AMOLED Eye Care: OFF", 1500)
        except Exception:
            pass

    def _set_audio_track(self, tid: int) -> None:
        try:
            self.player.aid = tid
            self.player.show_text(f"Audio: #{tid}", 1400)
        except Exception:
            pass

    def _reset_audio_delay(self) -> None:
        try:
            self.player.audio_delay = 0.0
            self.player.show_text("Audio Sync: 0.0s", 1200)
        except Exception:
            pass

    def cycle_subtitle(self) -> None:
        if not self.current_file:
            return
        try:
            self.player.command("cycle", "sub")
            sid = self.player.sid
            label = "Off" if sid is False or sid == "no" else f"#{sid}"
            self.player.show_text(f"Subtitle: {label}", 1500)
        except Exception:
            pass

    def _set_secondary_sub(self, tid: Any) -> None:
        try:
            if tid == "no":
                self.player.secondary_sid = "no"
                self.player.show_text("Dual-Sub: OFF", 1400)
            else:
                self.player.secondary_sid = tid
                self.player.secondary_sub_pos = 10
                self.player.show_text(f"Dual-Sub ON (Top: #{tid})", 1600)
        except Exception:
            pass

    def _auto_enable_dual_sub(self) -> None:
        try:
            tracks = [t for t in (self.player.track_list or []) if t.get("type") == "sub"]
            if len(tracks) < 2:
                self.player.show_text("Dual-Sub ke liye 2 subtitle tracks chahiye (e.g. Eng + Hinglish)", 2200)
                return
            hi_tr = next(
                (t for t in tracks if "hinglish" in str(t.get("title", "")).lower()
                 or "hinglish" in str(t.get("external-filename", "")).lower()
                 or str(t.get("lang", "")).lower() in ("hi", "hin")),
                tracks[-1],
            )
            en_tr = next(
                (t for t in tracks if t.get("id") != hi_tr.get("id")
                 and str(t.get("lang", "")).lower() in ("en", "eng")),
                next((t for t in tracks if t.get("id") != hi_tr.get("id")), None),
            )
            if hi_tr and en_tr:
                self.player.sid = hi_tr.get("id")
                self.player.secondary_sid = en_tr.get("id")
                self.player.secondary_sub_pos = 10
                self.player.show_text("Dual-Sub ON: Hinglish (Bottom) + English (Top)", 2200)
        except Exception:
            pass

    def _maybe_auto_skip_intro(self) -> None:
        if not self.current_file:
            return
        folder = str(Path(self.current_file).parent)
        auto_map = self.state.get("auto_skip_folders", {})
        if not auto_map.get(folder, False):
            return
        try:
            pos = float(self.player.time_pos or 0.0)
            if pos < 12.0:
                sec = self._current_intro_seconds()
                self.player.time_pos = float(sec)
                self.player.show_text(f"Auto-Skipped Intro (+{sec}s) — Series Memory", 2200)
        except Exception:
            pass

    def _toggle_auto_skip_series(self) -> None:
        if not self.current_file:
            return
        folder = str(Path(self.current_file).parent)
        auto_map = self.state.setdefault("auto_skip_folders", {})
        new_val = not bool(auto_map.get(folder, False))
        auto_map[folder] = new_val
        save_state(self.state)
        try:
            self.player.show_text(
                f"Auto-Skip Intro (Series): {'ON' if new_val else 'OFF'} (+{self._current_intro_seconds()}s)",
                2000,
            )
        except Exception:
            pass

    def _save_intro_here_for_series(self) -> None:
        if not self.current_file:
            return
        try:
            now_pos = int(self.player.time_pos or 0)
        except Exception:
            return
        if now_pos < 10 or now_pos > 600:
            try:
                self.player.show_text("Intro time 0:10 – 10:00 ke beech hona chahiye", 1800)
            except Exception:
                pass
            return
        self._set_intro_seconds(now_pos, for_folder=True)
        folder = str(Path(self.current_file).parent)
        self.state.setdefault("auto_skip_folders", {})[folder] = True
        save_state(self.state)

    def _activate_hinglish_smart(self) -> None:
        if not self.current_file:
            return
        vp = Path(self.current_file)
        cached = SUBS_CACHE_DIR / f"{vp.stem}.hinglish.srt"
        try:
            self.player.secondary_sid = "no"
        except Exception:
            pass
        if cached.exists() and cached.stat().st_size > 20:
            try:
                self.player.command("sub-add", str(cached), "select", "Hinglish")
                self.player.show_text("Hinglish Subtitle ON", 1500)
                return
            except Exception:
                pass
        tracks = [t for t in (self.player.track_list or []) if t.get("type") == "sub"]
        if tracks or find_or_extract_srt(self.current_file):
            self._start_hindi_sub_translate(force=False, silent=False)
        else:
            self._open_ai_sub_dialog()

    def _show_subtitle_menu(self) -> None:
        if not self.current_file:
            return
        menu = QMenu(self)
        cur_sid = self.player.sid
        cur_sec = False
        try:
            cur_sec = self.player.secondary_sid
        except Exception:
            pass
        dual_on = cur_sec not in (False, "no", None)

        off_mark = "✓ " if (cur_sid is False or cur_sid == "no") and not dual_on else "   "
        menu.addAction(f"{off_mark}Off").triggered.connect(
            lambda: (self._set_secondary_sub("no"), self._set_sub_track("no"))
        )

        tracks = [t for t in (self.player.track_list or []) if t.get("type") == "sub"]
        eng_tr = next(
            (
                t for t in tracks
                if "hinglish" not in str(t.get("title", "")).lower()
                and "hinglish" not in str(t.get("external-filename", "")).lower()
                and str(t.get("lang", "")).lower() in ("en", "eng", "und", "")
            ),
            None,
        )
        if eng_tr is not None:
            eid = eng_tr.get("id")
            e_mark = "✓ " if (eid == cur_sid and not dual_on) else "   "
            menu.addAction(f"{e_mark}English (Original)").triggered.connect(
                lambda _c=False, i=eid: (self._set_secondary_sub("no"), self._set_sub_track(i))
            )

        hi_tr = next(
            (
                t for t in tracks
                if "hinglish" in str(t.get("title", "")).lower()
                or "hinglish" in str(t.get("external-filename", "")).lower()
                or str(t.get("lang", "")).lower() in ("hi", "hin")
            ),
            None,
        )
        h_mark = "✓ " if (hi_tr is not None and hi_tr.get("id") == cur_sid and not dual_on) else "   "
        menu.addAction(f"{h_mark}Hinglish").triggered.connect(self._activate_hinglish_smart)

        d_mark = "✓ " if dual_on else "   "
        menu.addAction(f"{d_mark}Dual (English + Hinglish)").triggered.connect(self._auto_enable_dual_sub)

        menu.exec(self.sub_btn.mapToGlobal(QPoint(0, self.sub_btn.height())))

    def _retire_sub_thread(self) -> None:
        old = self.sub_thread
        if old is not None:
            old.cancel_event.set()
            try:
                old.done.disconnect()
                old.no_sub_found.disconnect()
                old.failed.disconnect()
            except Exception:
                pass
            if old.isRunning():
                self._retired_threads.append(old)
                old.finished.connect(
                    lambda t=old: (self._retired_threads.remove(t) if t in self._retired_threads else None, t.deleteLater())
                )
            else:
                old.deleteLater()
            self.sub_thread = None

    def _auto_enable_hinglish(self, video_path: str) -> None:
        if not self.current_file or Path(self.current_file) != Path(video_path):
            return
        self._start_hindi_sub_translate(force=False, silent=True)

    def _start_hindi_sub_translate(self, force: bool = False, silent: bool = False) -> None:
        if not self.current_file:
            return
        if self.sub_thread and self.sub_thread.isRunning():
            if not force:
                return
        self._retire_sub_thread()
        self._sub_silent = silent
        if not silent:
            try:
                self.player.show_text("Loading Hinglish subtitle...", 2500)
            except Exception:
                pass
        t = SubTranslateThread(self.current_file, force=force)
        t.done.connect(self._on_hindi_sub_ready)
        t.no_sub_found.connect(self._on_no_sub_found)
        t.failed.connect(self._on_hindi_sub_failed)
        self.sub_thread = t
        t.start()

    def _on_no_sub_found(self, src_video: str = "") -> None:
        if src_video and (not self.current_file or Path(self.current_file) != Path(src_video)):
            return
        if getattr(self, "_sub_silent", False):
            try:
                self.player.show_text("No subtitle • Open Sub ▾ -> AI Sub", 2600)
            except Exception:
                pass
        else:
            self._open_ai_sub_dialog()

    def _open_ai_sub_dialog(self) -> None:
        if not self.current_file:
            return
        dur_sec = 0.0
        try:
            dur_sec = float(self.player.duration or 0.0)
        except Exception:
            dur_sec = 0.0
        dlg = AiSubDialog(self, self.current_file, dur_sec)
        if dlg.exec() == QDialog.DialogCode.Accepted and dlg.out_srt and Path(dlg.out_srt).exists():
            self._on_hindi_sub_ready(dlg.out_srt, True, self.current_file)

    def _on_hindi_sub_ready(self, out_path: str, used_online: bool, src_video: str = "") -> None:
        if src_video and (not self.current_file or Path(self.current_file) != Path(src_video)):
            return
        try:
            try:
                self.player.command("sub-add", out_path, "select")
            except Exception:
                self.player.sub_add(out_path)
            self.player.sub_visibility = True
            self.player.show_text("Hinglish Subtitle ON", 2000)
        except Exception:
            pass

    def _on_hindi_sub_failed(self, err: str) -> None:
        if not getattr(self, "_sub_silent", False):
            QMessageBox.information(self, "Subtitle", err)

    def _set_sub_style(self, size: int | None = None, color: str | None = None, back: str | None = None) -> None:
        if size is not None:
            self.sub_size = size
            self.state["sub_size"] = size
        if color is not None:
            self.sub_color = color
            self.state["sub_color"] = color
        if back is not None:
            self.sub_back = back
            self.state["sub_back"] = back
        save_state(self.state)
        self._apply_sub_style(show_osd=True, save=False)

    def _apply_sub_style(self, show_osd: bool = False, save: bool = False) -> None:
        try:
            self.player.sub_font_size = self.sub_size
            self.player.sub_color = self.sub_color
            self.player.sub_back_color = self.sub_back
            if show_osd and self.current_file:
                self.player.show_text(f"Subtitle Size: {self.sub_size}", 1200)
        except Exception:
            pass

    def _current_intro_seconds(self) -> int:
        if not self.current_file:
            return 75
        intro_map = self.state.get("intro_map", {})
        if self.current_file in intro_map:
            return int(intro_map[self.current_file])
        folder = str(Path(self.current_file).parent)
        if folder in intro_map:
            return int(intro_map[folder])
        dur = 0.0
        try:
            dur = float(self.player.duration or 0.0)
        except Exception:
            dur = 0.0
        if dur <= 0:
            dur = float(self.video_by_path.get(self.current_file, {}).get("duration", 0.0) or 0.0)
        if dur > 3600:
            return 120  # Full movies (>60m)
        if dur > 0 and dur < 1500:
            return 45   # Short episodes/clips (<25m)
        return 75       # Standard series episodes (25m-60m)

    def _refresh_intro_btn(self) -> None:
        sec = self._current_intro_seconds()
        self.skip_intro_btn.setText(f"+{sec}s")

    def _set_intro_seconds(self, seconds: int, for_folder: bool = True) -> None:
        if not self.current_file:
            return
        sec = max(10, min(600, int(seconds)))
        intro_map = self.state.setdefault("intro_map", {})
        key = str(Path(self.current_file).parent) if for_folder else self.current_file
        intro_map[key] = sec
        save_state(self.state)
        self._refresh_intro_btn()
        scope = "Series/Folder" if for_folder else "This Movie"
        try:
            self.player.show_text(f"Intro Skip set to {sec}s ({scope})", 1600)
        except Exception:
            pass

    def _show_intro_menu(self, pos: QPoint | None = None) -> None:
        if not self.current_file:
            return
        menu = QMenu(self)
        cur_sec = self._current_intro_seconds()
        for preset_sec in (30, 45, 60, 75, 90, 120, 150):
            mark = "✓ " if cur_sec == preset_sec else "   "
            menu.addAction(f"{mark}+{preset_sec}s (Save for Folder)").triggered.connect(
                lambda _c=False, s=preset_sec: self._set_intro_seconds(s, for_folder=True)
            )
        menu.addSeparator()
        try:
            now_pos = int(self.player.time_pos or 0)
            if 10 <= now_pos <= 600:
                menu.addAction(f"Mark Current Time ({format_time(now_pos)}) for Series Folder").triggered.connect(
                    lambda _c=False, s=now_pos: self._set_intro_seconds(s, for_folder=True)
                )
                menu.addAction(f"Mark Current Time ({format_time(now_pos)}) for This Movie Only").triggered.connect(
                    lambda _c=False, s=now_pos: self._set_intro_seconds(s, for_folder=False)
                )
        except Exception:
            pass
        gpos = self.skip_intro_btn.mapToGlobal(QPoint(0, self.skip_intro_btn.height()))
        menu.exec(gpos)

    def skip_intro(self) -> None:
        if not self.current_file or self.is_locked:
            return
        # 1. Auto-detect MKV Chapter if present in first 5 minutes
        try:
            chapters = self.player.chapter_list or []
            cur_pos = float(self.player.time_pos or 0.0)
            for ch in chapters:
                ctime = float(ch.get("time", 0.0) or 0.0)
                if cur_pos + 8.0 < ctime <= 300.0:
                    self.player.time_pos = ctime
                    self.player.show_text(f"Skipped Intro (Chapter: {format_time(ctime)})", 1500)
                    return
        except Exception:
            pass
        # 2. Otherwise use per-movie/folder custom or duration-aware skip
        sec = self._current_intro_seconds()
        self.seek_relative(sec)

    def capture_screenshot(self) -> None:
        if not self.current_file:
            return
        try:
            out_dir = Path.home() / "Pictures" / "CineFlow"
            out_dir.mkdir(parents=True, exist_ok=True)
            stamp = datetime.datetime.now().strftime("%Y%m%d_%H%M%S")
            stem = Path(self.current_file).stem[:32].replace(" ", "_")
            out_path = out_dir / f"{stem}_{stamp}.png"
            self.player.screenshot_to_file(str(out_path), "video")
            self.player.show_text(f"Screenshot saved: {out_path.name}", 2000)
        except Exception as exc:
            try:
                self.player.show_text(f"Snap failed: {exc}", 1800)
            except Exception:
                pass

    def _show_eq_menu(self) -> None:
        menu = QMenu(self)
        for key, (label, _af) in EQ_PRESETS.items():
            mark = "✓ " if self.eq_key == key else "   "
            menu.addAction(f"{mark}{label}").triggered.connect(lambda _c=False, k=key: self.set_eq(k))
        menu.exec(self.eq_btn.mapToGlobal(QPoint(0, self.eq_btn.height())))

    def set_eq(self, key: str, show_osd: bool = True, save: bool = True) -> None:
        if key not in EQ_PRESETS:
            key = "off"
        self.eq_key = key
        label, af_str = EQ_PRESETS[key]
        self.eq_btn.setText("EQ ▾" if key == "off" else f"EQ: {label.split(' ')[0]} ▾")
        try:
            self.player.af = af_str
            if show_osd and self.current_file:
                self.player.show_text(f"Audio EQ: {label}", 1400)
        except Exception:
            pass
        if save:
            self.state["eq"] = key
            save_state(self.state)

    def _show_sleep_menu(self) -> None:
        menu = QMenu(self)
        menu.addAction("Off").triggered.connect(lambda: self._set_sleep_timer(0, after_eof=False))
        for mins in (15, 30, 45, 60):
            menu.addAction(f"{mins} Minutes").triggered.connect(lambda _c=False, m=mins: self._set_sleep_timer(m * 60, after_eof=False))
        menu.addAction("After This Movie Ends").triggered.connect(lambda: self._set_sleep_timer(0, after_eof=True))
        menu.exec(self.sleep_btn.mapToGlobal(QPoint(0, self.sleep_btn.height())))

    def _set_sleep_timer(self, seconds: int, after_eof: bool = False) -> None:
        self.sleep_timer.stop()
        self.sleep_after_eof = after_eof
        self.sleep_remaining_sec = max(0, int(seconds))
        if after_eof:
            self.sleep_btn.setText("Sleep: EOF ▾")
            if self.current_file:
                self.player.show_text("Sleep: Will stop after this movie", 1600)
        elif self.sleep_remaining_sec > 0:
            mins = max(1, (self.sleep_remaining_sec + 59) // 60)
            self.sleep_btn.setText(f"Sleep {mins}m ▾")
            self.sleep_timer.start()
            if self.current_file:
                self.player.show_text(f"Sleep Timer: {mins} min", 1500)
        else:
            self.sleep_btn.setText("Sleep ▾")
            if self.current_file:
                self.player.show_text("Sleep Timer: Off", 1200)

    def _on_sleep_tick(self) -> None:
        if self.sleep_remaining_sec <= 0:
            self.sleep_timer.stop()
            return
        self.sleep_remaining_sec -= 1
        if self.sleep_remaining_sec <= 0:
            self.sleep_timer.stop()
            self.sleep_btn.setText("Sleep ▾")
            if self.current_file:
                try:
                    self.player.pause = True
                    self._save_current_position()
                    self.player.show_text("Sleep Timer Finished — Paused", 2500)
                except Exception:
                    pass
        elif self.sleep_remaining_sec % 15 == 0 or self.sleep_remaining_sec < 60:
            mins = max(1, (self.sleep_remaining_sec + 59) // 60)
            self.sleep_btn.setText(f"Sleep {mins}m ▾" if self.sleep_remaining_sec >= 60 else f"Sleep {self.sleep_remaining_sec}s ▾")

    def _show_more_menu(self) -> None:
        menu = QMenu(self)
        act_pin = menu.addAction(f"{'✓ ' if self.always_on_top else '   '}Always on Top (Pin)")
        act_pin.triggered.connect(lambda: (self.pin_btn.setChecked(not self.pin_btn.isChecked()), self._toggle_pin()))
        menu.addAction("Mobile Export (24fps / 48fps / 60fps)").triggered.connect(self.open_export_dialog)
        menu.addAction("Open Movie File...").triggered.connect(self.open_file_dialog)
        menu.exec(self.cursor().pos())

    SECURITY_QUESTIONS = [
        "What is your age?",
        "What is your name / nickname?",
        "What is your favourite movie?",
        "What is your birth city?",
    ]

    def _hash_pin(self, pin: str) -> str:
        return hashlib.sha256(f"cineflow_pin:{pin}".encode("utf-8")).hexdigest()

    def _hash_answer(self, ans: str) -> str:
        return hashlib.sha256(f"cineflow_ans:{ans.strip().lower()}".encode("utf-8")).hexdigest()

    def _clear_all_resume_history(self) -> None:
        reply = QMessageBox.question(
            self,
            "Clear Resume History",
            "Saari Continue Watching / Resume history clear karni hai?\n\nMovies delete nahi hongi, sirf Resume list clear hogi.",
            QMessageBox.StandardButton.Yes | QMessageBox.StandardButton.Cancel,
            QMessageBox.StandardButton.Cancel,
        )
        if reply != QMessageBox.StandardButton.Yes:
            return
        self.state["positions"] = {}
        self.last_played_path = ""
        save_state(self.state)
        self._populate_folders()
        self._render_video_list()

    def _show_mode_menu(self) -> None:
        menu = QMenu(self)
        for key in ("eco", "smooth", "ultra"):
            cfg = MODES[key]
            mark = "✓ " if key == self.current_mode else "   "
            act = menu.addAction(f"{mark}{cfg['label']}")
            act.triggered.connect(lambda _c=False, k=key: self.set_mode(k))
        menu.exec(self.mode_btn.mapToGlobal(QPoint(0, -menu.sizeHint().height())))

    def _show_player_more_menu(self) -> None:
        menu = QMenu(self)
        pl_mark = "✓ " if self.playlist_drawer.isVisible() else ""
        menu.addAction(f"{pl_mark}Playlist / Up Next (L)").triggered.connect(self._toggle_playlist_drawer_shortcut)
        menu.addAction("Skip Intro (+75s) (I)").triggered.connect(self.skip_intro)
        if self.current_file:
            _f = str(Path(self.current_file).parent)
            _as_on = bool(self.state.get("auto_skip_folders", {}).get(_f, False))
            _as_act = menu.addAction(
                f"Auto-Skip Intro (Series Memory: {self._current_intro_seconds()}s)"
            )
            _as_act.setCheckable(True)
            _as_act.setChecked(_as_on)
            _as_act.triggered.connect(self._toggle_auto_skip_series)
            menu.addAction("Save Current Time as Series Intro Skip").triggered.connect(
                self._save_intro_here_for_series
            )
        menu.addAction(f"Brightness & Dark Scene ({self.brightness_pct}%)").triggered.connect(self._show_brightness_menu)
        vig_act = menu.addAction("AMOLED Eye Care (Dark Edges)")
        vig_act.setCheckable(True)
        vig_act.setChecked(self.amoled_vignette_on)
        vig_act.triggered.connect(self._toggle_amoled_vignette)
        menu.addAction("Audio Equalizer (EQ)").triggered.connect(self._show_eq_menu)
        menu.addAction("Sleep Timer").triggered.connect(self._show_sleep_menu)
        menu.addAction("A–B Repeat Loop (Shift+R)").triggered.connect(self._cycle_ab_loop)
        sh_act = menu.addAction("Shuffle Playlist")
        sh_act.setCheckable(True)
        sh_act.setChecked(self.shuffle_enabled)
        sh_act.triggered.connect(self._toggle_shuffle)
        menu.addAction("Next Frame Step (.)").triggered.connect(self._frame_step)
        menu.addAction("Screenshot (F12)").triggered.connect(self.capture_screenshot)
        menu.addSeparator()
        pin_act = menu.addAction("Always on Top (Pin)")
        pin_act.setCheckable(True)
        pin_act.setChecked(self.pin_btn.isChecked())
        pin_act.triggered.connect(lambda: (self.pin_btn.setChecked(pin_act.isChecked()), self._toggle_pin()))
        menu.addAction("Export 60fps MP4 for Mobile").triggered.connect(self.open_export_dialog)
        menu.exec(self.more_btn.mapToGlobal(QPoint(0, self.more_btn.height())))

    def _on_folders_tab_clicked(self) -> None:
        now = time.monotonic()
        if now - self._last_folder_tap <= 0.75:
            self._folder_tap_count += 1
        else:
            self._folder_tap_count = 1
        self._last_folder_tap = now
        if self._folder_tap_count >= 3:
            self._folder_tap_count = 0
            self._toggle_private_vault()
            return
        self._select_library_section("__FOLDERS__")

    def _show_private_security_dialog(self) -> None:
        dlg = QDialog(self)
        dlg.setWindowTitle("Private Folder Security")
        dlg.setFixedWidth(360)
        lay = QVBoxLayout(dlg)
        lay.setSpacing(8)

        def _btn(text: str, fn) -> None:
            b = QPushButton(text)
            b.setStyleSheet("text-align: left; padding: 8px 12px;")
            b.clicked.connect(lambda: (dlg.accept(), fn()))
            lay.addWidget(b)

        _btn("Change Private PIN (Old → New)", self._change_pin_dialog)
        _btn("Forgot / Reset PIN via Security Question", self._reset_pin_via_security_question)
        has_q = bool(self.state.get("security_question") and self.state.get("security_answer_hash"))
        _btn(
            "Update Security Question & Answer" if has_q else "Set Security Question & Answer",
            self._set_security_question_dialog,
        )
        dlg.exec()

    def _open_transfer_dialog(self) -> None:
        from transfer_server import TransferServer, _fmt_size

        if not hasattr(self, "_transfer_server") or self._transfer_server is None:
            self._transfer_server = TransferServer(log_cb=None)
        srv = self._transfer_server

        dlg = QDialog(self)
        dlg.setWindowTitle("CineFlow Transfer — Offline High-Speed Share")
        dlg.resize(580, 520)
        dlg.setStyleSheet("""
            QDialog { background-color: #0a0d12; color: #ffffff; font-family: "Segoe UI", sans-serif; }
            QLabel { color: #e2e8f0; }
            QListWidget { background-color: #141b29; color: #e2e8f0; border: 1px solid #22324d; border-radius: 10px; padding: 6px; }
        """)
        root_lay = QVBoxLayout(dlg)
        root_lay.setContentsMargins(18, 16, 18, 16)

        t_stack = QStackedWidget()
        root_lay.addWidget(t_stack, 1)

        # === PAGE 0: HUB (100% Same as Mobile: Big Green Send + Big Blue Receive) ===
        hub_page = QWidget()
        hub_lay = QVBoxLayout(hub_page)
        hub_lay.setSpacing(12)
        hub_lay.addStretch(1)

        h_title = QLabel("CineFlow Transfer")
        h_title.setAlignment(Qt.AlignmentFlag.AlignCenter)
        h_title.setStyleSheet("font-size: 26px; font-weight: 800; color: #ffffff;")
        hub_lay.addWidget(h_title)

        h_sub = QLabel("Offline High-Speed Wi-Fi Share (Zero Data)")
        h_sub.setAlignment(Qt.AlignmentFlag.AlignCenter)
        h_sub.setStyleSheet("font-size: 13px; color: #94a3b8; margin-bottom: 18px;")
        hub_lay.addWidget(h_sub)

        circles_row = QHBoxLayout()
        circles_row.setSpacing(56)
        circles_row.addStretch(1)

        send_wrap = QVBoxLayout()
        send_big = QPushButton("➤")
        send_big.setFixedSize(102, 102)
        send_big.setCursor(Qt.CursorShape.PointingHandCursor)
        send_big.setStyleSheet(
            "QPushButton { background-color: #16c76b; color: #ffffff; font-size: 38px; font-weight: 800; border-radius: 51px; border: none; }"
            "QPushButton:hover { background-color: #22d878; }"
        )
        send_lbl = QLabel("Send")
        send_lbl.setAlignment(Qt.AlignmentFlag.AlignCenter)
        send_lbl.setStyleSheet("font-size: 17px; font-weight: 700; margin-top: 6px;")
        send_wrap.addWidget(send_big, 0, Qt.AlignmentFlag.AlignCenter)
        send_wrap.addWidget(send_lbl)
        circles_row.addLayout(send_wrap)

        recv_wrap = QVBoxLayout()
        recv_big = QPushButton("↓")
        recv_big.setFixedSize(102, 102)
        recv_big.setCursor(Qt.CursorShape.PointingHandCursor)
        recv_big.setStyleSheet(
            "QPushButton { background-color: #2196f3; color: #ffffff; font-size: 42px; font-weight: 800; border-radius: 51px; border: none; }"
            "QPushButton:hover { background-color: #38a5ff; }"
        )
        recv_lbl = QLabel("Receive")
        recv_lbl.setAlignment(Qt.AlignmentFlag.AlignCenter)
        recv_lbl.setStyleSheet("font-size: 17px; font-weight: 700; margin-top: 6px;")
        recv_wrap.addWidget(recv_big, 0, Qt.AlignmentFlag.AlignCenter)
        recv_wrap.addWidget(recv_lbl)
        circles_row.addLayout(recv_wrap)

        circles_row.addStretch(1)
        hub_lay.addLayout(circles_row)

        hub_lay.addSpacing(22)
        pills_row = QHBoxLayout()
        pills_row.setSpacing(14)
        hist_pill = QPushButton("🕒  History")
        hist_pill.setStyleSheet("QPushButton { background-color: #141b29; color: #ffffff; border: 1px solid #26344d; border-radius: 18px; padding: 12px 20px; font-weight: 700; font-size: 14px; } QPushButton:hover { border-color: #818cf8; }")
        pc_pill = QPushButton("📱  Open Received")
        pc_pill.setStyleSheet("QPushButton { background-color: #141b29; color: #ffffff; border: 1px solid #26344d; border-radius: 18px; padding: 12px 20px; font-weight: 700; font-size: 14px; } QPushButton:hover { border-color: #34d399; }")
        pc_pill.clicked.connect(lambda: subprocess.Popen(["explorer", str(srv.receive_dir)]))
        pills_row.addWidget(hist_pill)
        pills_row.addWidget(pc_pill)
        hub_lay.addLayout(pills_row)

        hub_ip = QLabel(f"Local IP: {srv.ip}  •  Saves to {srv.receive_dir}")
        hub_ip.setAlignment(Qt.AlignmentFlag.AlignCenter)
        hub_ip.setStyleSheet("color: #64748b; font-size: 12px; margin-top: 10px;")
        hub_lay.addWidget(hub_ip)
        hub_lay.addStretch(1)
        t_stack.addWidget(hub_page)

        # === PAGE 1: SEND / SHARE ===
        send_page = QWidget()
        send_lay = QVBoxLayout(send_page)
        send_lay.setSpacing(10)
        s_top = QHBoxLayout()
        s_back = QPushButton("← Back")
        s_back.clicked.connect(lambda: t_stack.setCurrentIndex(0))
        s_title = QLabel("Send Movies / Folders / APKs")
        s_title.setStyleSheet("font-size: 17px; font-weight: 800; color: #16c76b;")
        s_top.addWidget(s_back)
        s_top.addWidget(s_title, 1)
        send_lay.addLayout(s_top)

        shared_list = QListWidget()
        send_lay.addWidget(shared_list, 1)

        def _refresh_list() -> None:
            shared_list.clear()
            for it in srv.shared:
                kind = "FOLDER" if it["is_dir"] else "FILE"
                shared_list.addItem(f"[{kind}] {it['name']}  ({_fmt_size(it['size'])})")

        _refresh_list()

        s_btns = QHBoxLayout()
        add_file_btn = QPushButton("+ Add File")
        add_folder_btn = QPushButton("+ Add Folder")
        next_send_btn = QPushButton("NEXT")
        next_send_btn.setStyleSheet("background-color: #16c76b; color: #ffffff; font-weight: 800; padding: 9px 28px; border-radius: 18px; border: none;")

        def _add_files() -> None:
            files, _ = QFileDialog.getOpenFileNames(dlg, "Select Movies / APKs / Files")
            for f in files:
                srv.add_path(f)
            _refresh_list()

        def _add_folder() -> None:
            folder = QFileDialog.getExistingDirectory(dlg, "Select Folder to Share")
            if folder:
                srv.add_path(folder)
            _refresh_list()

        def _rm_selected() -> None:
            r = shared_list.currentRow()
            if r >= 0:
                srv.remove_index(r)
                _refresh_list()

        shared_list.setContextMenuPolicy(Qt.ContextMenuPolicy.CustomContextMenu)
        shared_list.customContextMenuRequested.connect(
            lambda _p: (_rm_selected())
        )

        def _scan_phone_qr_and_send() -> None:
            if not srv.shared:
                QMessageBox.information(dlg, "No Files Selected", "Pehle '+ Add File' ya '+ Add Folder' se files add karo.")
                return
            try:
                import cv2
            except Exception as exc:
                QMessageBox.warning(dlg, "Webcam QR Error", f"OpenCV load error:\n{exc}")
                return
            cap = cv2.VideoCapture(0)
            if not cap.isOpened():
                QMessageBox.warning(dlg, "Camera Not Found", "Laptop webcam open nahi ho paya. 'Enter Phone IP' option use karo.")
                return
            detector = cv2.QRCodeDetector()
            found_raw = ""
            while True:
                ok, frame = cap.read()
                if not ok:
                    break
                data, pts, _ = detector.detectAndDecode(frame)
                if pts is not None and len(pts) > 0:
                    p = pts[0].astype(int)
                    for i in range(4):
                        cv2.line(frame, tuple(p[i]), tuple(p[(i + 1) % 4]), (0, 255, 130), 3)
                cv2.putText(frame, "Align Phone QR in Frame (Press Q to Cancel)", (18, 34), cv2.FONT_HERSHEY_SIMPLEX, 0.7, (0, 212, 255), 2)
                cv2.imshow("CineFlow — Scan Phone QR", frame)
                if data and (data.strip().startswith("http") or '"CFTP/1.0"' in data):
                    found_raw = data.strip()
                    break
                if (cv2.waitKey(1) & 0xFF) in (ord("q"), 27):
                    break
            cap.release()
            cv2.destroyAllWindows()
            if not found_raw:
                return
            _send_to_target(found_raw)

        def _enter_phone_ip_and_send() -> None:
            if not srv.shared:
                QMessageBox.information(dlg, "No Files Selected", "Pehle '+ Add File' ya '+ Add Folder' se files add karo.")
                return
            text, ok = QInputDialog.getText(
                dlg,
                "Send to Phone IP",
                "Phone ka Receive link daalo (e.g. http://192.168.43.1:9090):",
                text="http://192.168.43.1:9090",
            )
            if ok and text.strip():
                _send_to_target(text.strip())

        def _send_to_target(target_raw: str) -> None:
            import http.client
            import json as _json
            import urllib.parse

            t_stack.setCurrentIndex(3)
            QTimer.singleShot(0, lambda: _update_tx_ui("SEND", "Preparing...", 0, 1, 0.0, 0.0, False))

            def _upload_worker() -> None:
                cftp_payload = None
                if target_raw.startswith("{"):
                    try:
                        parsed = _json.loads(target_raw)
                        if parsed.get("proto") == "CFTP/1.0":
                            cftp_payload = parsed
                    except Exception:
                        cftp_payload = None

                if cftp_payload:
                    from cftp_engine import CftpEngine
                    cli = CftpEngine(srv.receive_dir, device_name="CineFlow Windows")
                    ip = str(cftp_payload["ip"])
                    port = int(cftp_payload.get("port", 45454))
                    pin = str(cftp_payload.get("pin", ""))
                    for it in list(srv.shared):
                        p = Path(it["path"])
                        if not p.is_file():
                            continue
                        sz = p.stat().st_size
                        _emit_tx("SEND", p.name, 0, sz, 0.0, 0.0, False)
                        try:
                            res = cli.send_file(ip, port, pin, p)
                            if res.get("ok"):
                                _emit_tx("SEND", p.name, sz, sz, 0.0, 0.0, True)
                                _on_log(f"Sent (CFTP SHA-256 ✓): {p.name}")
                            else:
                                _on_log(f"CFTP Error ({p.name}): {res.get('error', 'failed')}")
                        except Exception as exc:
                            _on_log(f"CFTP Error ({p.name}): {exc}")
                    _on_log("All files processed! ✅")
                    return

                # Streaming HTTP PUT fallback (512 KB chunks — constant RAM, safe for 4GB+ movies)
                base_url = target_raw.rstrip("/")
                if not base_url.startswith("http"):
                    base_url = "http://" + base_url
                u = urllib.parse.urlparse(base_url)
                host = u.hostname or ""
                port = u.port or 9090
                for it in list(srv.shared):
                    p = Path(it["path"])
                    if not p.is_file():
                        _on_log(f"Skipped folder (use Show Laptop QR for zip): {p.name}")
                        continue
                    try:
                        size = p.stat().st_size
                        sent = 0
                        t0 = time.monotonic()
                        conn = http.client.HTTPConnection(host, port, timeout=180)
                        path_enc = f"/upload/{urllib.parse.quote(p.name)}"
                        conn.putrequest("PUT", path_enc)
                        conn.putheader("Content-Length", str(size))
                        conn.putheader("Content-Type", "application/octet-stream")
                        conn.endheaders()
                        last_ui = 0.0
                        _emit_tx("SEND", p.name, 0, size, 0.0, 0.0, False)
                        with open(p, "rb") as fh:
                            while True:
                                chunk = fh.read(512 * 1024)
                                if not chunk:
                                    break
                                conn.send(chunk)
                                sent += len(chunk)
                                now = time.monotonic()
                                if now - last_ui >= 0.12 or sent >= size:
                                    last_ui = now
                                    spd = (sent / max(0.05, now - t0)) / (1024 * 1024)
                                    eta = ((size - sent) / (1024 * 1024)) / spd if spd > 0.05 else 0.0
                                    _emit_tx("SEND", p.name, sent, size, spd, eta, sent >= size)
                        resp = conn.getresponse()
                        resp.read()
                        conn.close()
                        secs = max(0.05, time.monotonic() - t0)
                        spd = size / (1024 * 1024) / secs
                        if 200 <= resp.status < 300:
                            _emit_tx("SEND", p.name, size, size, spd, 0.0, True)
                            _on_log(f"Sent to Phone: {p.name} ({spd:.1f} MB/s) ✅")
                        else:
                            _on_log(f"Send error ({p.name}): HTTP {resp.status}")
                    except Exception as exc:
                        _on_log(f"Send error ({p.name}): {exc}")
                _on_log("All files processed! ✅")

            threading.Thread(target=_upload_worker, daemon=True).start()

        def _on_next_clicked() -> None:
            if not srv.shared:
                QMessageBox.information(dlg, "Select Files First", "Pehle '+ Add File' ya '+ Add Folder' se file add karo.")
                return
            m = QMenu(dlg)
            m.addAction("Scan Phone QR (Webcam)").triggered.connect(_scan_phone_qr_and_send)
            m.addAction("Enter Phone IP Manually").triggered.connect(_enter_phone_ip_and_send)
            m.addAction("Show Laptop QR (Phone downloads)").triggered.connect(_ensure_live_and_show_qr)
            m.exec(next_send_btn.mapToGlobal(QPoint(0, -m.sizeHint().height())))

        remove_btn = QPushButton("Remove")
        remove_btn.clicked.connect(_rm_selected)
        add_file_btn.clicked.connect(_add_files)
        add_folder_btn.clicked.connect(_add_folder)
        next_send_btn.clicked.connect(_on_next_clicked)
        s_btns.addWidget(add_file_btn)
        s_btns.addWidget(add_folder_btn)
        s_btns.addWidget(remove_btn)
        s_btns.addStretch(1)
        s_btns.addWidget(next_send_btn)
        send_lay.addLayout(s_btns)
        t_stack.addWidget(send_page)

        # === PAGE 2: RECEIVE / LIVE QR & TRANSFER ===
        recv_page = QWidget()
        recv_lay = QVBoxLayout(recv_page)
        recv_lay.setSpacing(10)
        r_top = QHBoxLayout()
        r_back = QPushButton("← Back")
        r_back.clicked.connect(lambda: t_stack.setCurrentIndex(0))
        r_title = QLabel("Waiting for sender / receiver...")
        r_title.setStyleSheet("font-size: 17px; font-weight: 800; color: #38bdf8;")
        copy_btn = QPushButton("Copy Link")
        copy_btn.clicked.connect(lambda: QApplication.clipboard().setText(srv.url()))
        r_top.addWidget(r_back)
        r_top.addWidget(r_title, 1)
        r_top.addWidget(copy_btn)
        recv_lay.addLayout(r_top)

        qr_card = QFrame()
        qr_card.setStyleSheet("background-color: #ffffff; border-radius: 16px;")
        qr_card_lay = QVBoxLayout(qr_card)
        qr_card_lay.setAlignment(Qt.AlignmentFlag.AlignCenter)
        qr_label = QLabel()
        qr_label.setFixedSize(196, 196)
        qr_label.setAlignment(Qt.AlignmentFlag.AlignCenter)
        url_lbl = QLabel(srv.url())
        url_lbl.setStyleSheet("color: #0e74e8; font-size: 18px; font-weight: 800; margin-top: 6px;")
        url_lbl.setAlignment(Qt.AlignmentFlag.AlignCenter)
        qr_card_lay.addWidget(qr_label)
        qr_card_lay.addWidget(url_lbl)
        qr_tip = QLabel("Same Wi-Fi ya Hotspot pe connect karke Scan QR karo")
        qr_tip.setStyleSheet("color: #475569; font-size: 11px; margin-bottom: 4px;")
        qr_tip.setAlignment(Qt.AlignmentFlag.AlignCenter)
        qr_card_lay.addWidget(qr_tip)
        recv_lay.addWidget(qr_card, 0, Qt.AlignmentFlag.AlignCenter)

        send_prog = QProgressBar()
        send_prog.setRange(0, 100)
        send_prog.setValue(0)
        send_prog.setVisible(False)
        send_prog.setStyleSheet(
            "QProgressBar { background-color: #141b29; border: 1px solid #22324d; border-radius: 6px; height: 14px; text-align: center; color: #ffffff; font-size: 10px; }"
            "QProgressBar::chunk { background-color: #16c76b; border-radius: 5px; }"
        )
        recv_lay.addWidget(send_prog)

        log_box = QListWidget()
        log_box.setMaximumHeight(110)
        recv_lay.addWidget(log_box)

        def _refresh_qr() -> None:
            url_lbl.setText(srv.url())
            try:
                import io
                import qrcode
                img = qrcode.make(srv.url())
                buf = io.BytesIO()
                img.save(buf, format="PNG")
                px = QPixmap()
                px.loadFromData(buf.getvalue())
                qr_label.setPixmap(
                    px.scaled(188, 188, Qt.AspectRatioMode.KeepAspectRatio, Qt.TransformationMode.SmoothTransformation)
                )
            except Exception:
                qr_label.setText(srv.url())

        def _on_log(msg: str) -> None:
            QTimer.singleShot(0, lambda m=msg: (log_box.addItem(m), log_box.scrollToBottom()))

        srv.log_cb = _on_log

        def _ensure_live_and_show_qr() -> None:
            if not srv.running:
                try:
                    srv.start()
                except Exception as exc:
                    QMessageBox.warning(dlg, "Transfer Error", str(exc))
                    return
            _refresh_qr()
            t_stack.setCurrentIndex(2)

        r_bot = QHBoxLayout()
        send_more_btn = QPushButton("Send Files")
        send_more_btn.setStyleSheet("background-color: transparent; color: #16c76b; border: 1.5px solid #16c76b; border-radius: 18px; padding: 8px 18px; font-weight: 700;")
        send_more_btn.clicked.connect(lambda: t_stack.setCurrentIndex(1))
        complete_btn = QPushButton("Complete")
        complete_btn.setStyleSheet("background-color: #16c76b; color: #ffffff; border: none; border-radius: 18px; padding: 9px 22px; font-weight: 800;")
        complete_btn.clicked.connect(lambda: (srv.stop(), dlg.accept(), self.refresh_library()))
        r_bot.addWidget(send_more_btn)
        r_bot.addStretch(1)
        r_bot.addWidget(complete_btn)
        recv_lay.addLayout(r_bot)
        t_stack.addWidget(recv_page)

        # === PAGE 3: LIVE TRANSFERRING (100% Same InShare Style as Mobile) ===
        tx_page = QWidget()
        tx_lay = QVBoxLayout(tx_page)
        tx_lay.setContentsMargins(0, 0, 0, 0)
        tx_lay.setSpacing(0)

        tx_hdr = QFrame()
        tx_hdr.setStyleSheet("background-color: #16c76b; border-radius: 10px 10px 0px 0px;")
        tx_hdr_lay = QHBoxLayout(tx_hdr)
        tx_hdr_lay.setContentsMargins(14, 12, 14, 12)
        tx_close_btn = QPushButton("✕")
        tx_close_btn.setStyleSheet("background: transparent; color: #ffffff; font-size: 18px; font-weight: 800; border: none;")
        tx_close_btn.clicked.connect(lambda: t_stack.setCurrentIndex(2))
        tx_hdr_title = QLabel("Transferring... 0%")
        tx_hdr_title.setStyleSheet("color: #ffffff; font-size: 18px; font-weight: 800;")
        tx_dir_lbl = QLabel("⇅")
        tx_dir_lbl.setStyleSheet("color: #ffffff; font-size: 20px; font-weight: 800;")
        tx_hdr_lay.addWidget(tx_close_btn)
        tx_hdr_lay.addWidget(tx_hdr_title, 1)
        tx_hdr_lay.addWidget(tx_dir_lbl)
        tx_lay.addWidget(tx_hdr)

        tx_banner = QFrame()
        tx_banner.setStyleSheet("background: qlineargradient(x1:0,y1:0,x2:1,y2:0, stop:0 #eab308, stop:1 #16c76b);")
        tx_ban_lay = QHBoxLayout(tx_banner)
        tx_ban_lay.setContentsMargins(18, 12, 18, 12)
        tx_speed_lbl = QLabel("0.0 MB/s")
        tx_speed_lbl.setStyleSheet("color: #ffffff; font-size: 28px; font-weight: 900;")
        tx_eta_lbl = QLabel("0.0\nSec Left")
        tx_eta_lbl.setAlignment(Qt.AlignmentFlag.AlignRight | Qt.AlignmentFlag.AlignVCenter)
        tx_eta_lbl.setStyleSheet("color: #ffffff; font-size: 15px; font-weight: 800;")
        tx_ban_lay.addWidget(tx_speed_lbl)
        tx_ban_lay.addStretch(1)
        tx_ban_lay.addWidget(tx_eta_lbl)
        tx_lay.addWidget(tx_banner)

        tx_body = QVBoxLayout()
        tx_body.setContentsMargins(14, 12, 14, 12)
        tx_body.setSpacing(8)
        tx_summary_lbl = QLabel("Waiting for files...")
        tx_summary_lbl.setStyleSheet("color: #94a3b8; font-size: 12px; font-weight: 700;")
        tx_body.addWidget(tx_summary_lbl)

        tx_list = QListWidget()
        tx_list.setStyleSheet(
            "QListWidget { background-color: #141b29; border: 1px solid #22324d; border-radius: 12px; padding: 6px; }"
            "QListWidget::item { padding: 8px; border-bottom: 1px solid #1e293b; color: #f8fafc; font-size: 13px; }"
        )
        tx_body.addWidget(tx_list, 1)

        tx_prog_bar = QProgressBar()
        tx_prog_bar.setRange(0, 100)
        tx_prog_bar.setValue(0)
        tx_prog_bar.setStyleSheet(
            "QProgressBar { background-color: #141b29; border: 1px solid #22324d; border-radius: 6px; height: 14px; text-align: center; color: #ffffff; font-size: 10px; font-weight: 700; }"
            "QProgressBar::chunk { background-color: #16c76b; border-radius: 5px; }"
        )
        tx_body.addWidget(tx_prog_bar)

        tx_bot = QHBoxLayout()
        tx_send_btn = QPushButton("Send Files")
        tx_send_btn.setStyleSheet("background-color: transparent; color: #16c76b; border: 1.5px solid #16c76b; border-radius: 18px; padding: 8px 18px; font-weight: 700;")
        tx_send_btn.clicked.connect(lambda: t_stack.setCurrentIndex(1))
        tx_done_btn = QPushButton("Complete")
        tx_done_btn.setStyleSheet("background-color: #16c76b; color: #ffffff; border: none; border-radius: 18px; padding: 9px 24px; font-weight: 800;")
        tx_done_btn.clicked.connect(lambda: (srv.stop(), dlg.accept(), self.refresh_library()))
        tx_bot.addWidget(tx_send_btn)
        tx_bot.addStretch(1)
        tx_bot.addWidget(tx_done_btn)
        tx_body.addLayout(tx_bot)
        tx_lay.addLayout(tx_body, 1)
        t_stack.addWidget(tx_page)

        tx_state: dict[str, dict] = {}

        def _update_tx_ui(direction: str, name: str, done_bytes: int, total_bytes: int, spd: float, eta: float, finished: bool) -> None:
            if t_stack.currentIndex() != 3:
                t_stack.setCurrentIndex(3)
            pct = int((done_bytes / max(1, total_bytes)) * 100) if total_bytes > 0 else (100 if finished else 0)
            tx_state[name] = {
                "dir": direction,
                "done": done_bytes,
                "total": total_bytes,
                "pct": pct,
                "finished": finished,
            }
            all_done = len(tx_state) > 0 and all(v["finished"] for v in tx_state.values())
            tx_hdr_title.setText("Completed ✅" if all_done else f"Transferring... {pct}%")
            tx_speed_lbl.setText(f"{spd:.1f} MB/s")
            tx_eta_lbl.setText("0.0\nSec Left" if all_done else f"{eta:.1f}\nSec Left")
            tx_prog_bar.setValue(100 if all_done else pct)
            tot_all = sum(v["total"] for v in tx_state.values())
            tx_summary_lbl.setText(f"{len(tx_state)} file(s), total {_fmt_size(tot_all)}")
            tx_list.clear()
            for fn, info in tx_state.items():
                arrow = "↑ SEND" if info["dir"] == "SEND" else "↓ RECEIVE"
                mark = "  ✓" if info["finished"] else f"  {info['pct']}%"
                tx_list.addItem(f"{arrow}  •  {fn}\n{_fmt_size(info['done'])} / {_fmt_size(info['total'])}{mark}")

        def _emit_tx(direction: str, name: str, done_bytes: int, total_bytes: int, spd: float, eta: float, finished: bool) -> None:
            QTimer.singleShot(
                0,
                lambda d=direction, n=name, db=done_bytes, tb=total_bytes, s=spd, e=eta, f=finished: _update_tx_ui(d, n, db, tb, s, e, f),
            )

        srv.progress_cb = _emit_tx

        send_big.clicked.connect(lambda: t_stack.setCurrentIndex(1))
        recv_big.clicked.connect(_ensure_live_and_show_qr)
        hist_pill.clicked.connect(_ensure_live_and_show_qr)

        dlg.exec()
        srv.log_cb = None
        srv.progress_cb = None

    def _show_library_settings_menu(self) -> None:
        dlg = QDialog(self)
        dlg.setWindowTitle("Settings — CineFlow 60")
        dlg.setFixedWidth(360)
        lay = QVBoxLayout(dlg)
        lay.setSpacing(8)

        def _sec(title: str) -> None:
            lbl = QLabel(title)
            lbl.setStyleSheet("color: #38f2ff; font-weight: 700; font-size: 11px; margin-top: 8px;")
            lay.addWidget(lbl)

        def _btn(text: str, fn) -> None:
            b = QPushButton(text)
            b.setStyleSheet("text-align: left; padding: 8px 12px;")
            b.clicked.connect(lambda: (dlg.accept(), fn()))
            lay.addWidget(b)

        _sec("LIBRARY & STORAGE")
        _btn("Add Scan Folder...", self._add_custom_folder)
        _btn("Create New Folder...", self._create_new_folder_dialog)
        _btn("Clear All Resume History", self._clear_all_resume_history)

        _sec("TOOLS & WINDOW")
        pin_cb = QPushButton(
            "✓ Always on Top (Pin): ON" if self.pin_btn.isChecked() else "Always on Top (Pin): OFF"
        )
        pin_cb.setStyleSheet("text-align: left; padding: 8px 12px;")
        pin_cb.clicked.connect(
            lambda: (self.pin_btn.setChecked(not self.pin_btn.isChecked()), self._toggle_pin(), dlg.accept())
        )
        lay.addWidget(pin_cb)
        _btn("Export 60fps MP4 for Mobile", self.open_export_dialog)

        dlg.exec()

    def _ensure_pin_or_verify(self, prompt_title: str = "Private PIN") -> bool:
        stored = self.state.get("private_pin_hash", "")
        if not stored:
            dlg = QDialog(self)
            dlg.setWindowTitle("Set Private PIN & Recovery Question")
            dlg.resize(390, 260)
            lay = QVBoxLayout(dlg)
            lay.addWidget(QLabel("Enter 4-6 Digit Private PIN:"))
            pin_ed = QLineEdit()
            pin_ed.setEchoMode(QLineEdit.EchoMode.Password)
            pin_ed.setMaxLength(6)
            lay.addWidget(pin_ed)
            lay.addWidget(QLabel("Security Question (agar PIN bhul jao to reset karne ke liye):"))
            q_combo = QComboBox()
            q_combo.addItems(self.SECURITY_QUESTIONS)
            lay.addWidget(q_combo)
            lay.addWidget(QLabel("Your Answer:"))
            ans_ed = QLineEdit()
            lay.addWidget(ans_ed)
            btn_row = QHBoxLayout()
            cancel_btn = QPushButton("Cancel")
            save_btn = QPushButton("Save PIN")
            save_btn.setObjectName("ModePill")
            btn_row.addStretch(1)
            btn_row.addWidget(cancel_btn)
            btn_row.addWidget(save_btn)
            lay.addLayout(btn_row)
            cancel_btn.clicked.connect(dlg.reject)
            save_btn.clicked.connect(dlg.accept)
            if dlg.exec() != QDialog.DialogCode.Accepted:
                return False
            pin = pin_ed.text().strip()
            ans = ans_ed.text().strip()
            if len(pin) < 4:
                QMessageBox.warning(self, "PIN Too Short", "PIN kam se kam 4 digits ka rakhein.")
                return False
            if not ans:
                QMessageBox.warning(self, "Answer Required", "Recovery ke liye Security Question ka answer zaroor likhein.")
                return False
            self.state["private_pin_hash"] = self._hash_pin(pin)
            self.state["security_question"] = q_combo.currentText()
            self.state["security_answer_hash"] = self._hash_answer(ans)
            save_state(self.state)
            self.decoy_unlocked = False
            return True

        dlg = QDialog(self)
        dlg.setWindowTitle(prompt_title)
        dlg.resize(360, 150)
        lay = QVBoxLayout(dlg)
        lay.addWidget(QLabel("Enter your 4-6 digit Private PIN:"))
        pin_ed = QLineEdit()
        pin_ed.setEchoMode(QLineEdit.EchoMode.Password)
        pin_ed.setMaxLength(6)
        lay.addWidget(pin_ed)
        btn_row = QHBoxLayout()
        forgot_btn = QPushButton("Forgot PIN?")
        cancel_btn = QPushButton("Cancel")
        ok_btn = QPushButton("Unlock")
        ok_btn.setObjectName("ModePill")
        btn_row.addWidget(forgot_btn)
        btn_row.addStretch(1)
        btn_row.addWidget(cancel_btn)
        btn_row.addWidget(ok_btn)
        lay.addLayout(btn_row)
        action_state = {"mode": "cancel"}

        def _accept_ok() -> None:
            action_state["mode"] = "ok"
            dlg.accept()

        def _accept_forgot() -> None:
            action_state["mode"] = "forgot"
            dlg.accept()

        cancel_btn.clicked.connect(dlg.reject)
        ok_btn.clicked.connect(_accept_ok)
        forgot_btn.clicked.connect(_accept_forgot)
        pin_ed.returnPressed.connect(_accept_ok)
        if dlg.exec() != QDialog.DialogCode.Accepted:
            return False
        if action_state["mode"] == "forgot":
            return self._reset_pin_via_security_question()

        clean = pin_ed.text().strip()
        decoy = self.state.get("decoy_pin_hash", "")
        if decoy and self._hash_pin(clean) == decoy and prompt_title == "Unlock Private Folders":
            self.decoy_unlocked = True
            return True
        if self._hash_pin(clean) != stored:
            QMessageBox.warning(self, "Wrong PIN", "Incorrect Private PIN.")
            return False
        self.decoy_unlocked = False
        return True

    def _reset_pin_via_security_question(self) -> bool:
        q = self.state.get("security_question", "")
        ahash = self.state.get("security_answer_hash", "")
        if not q or not ahash:
            QMessageBox.information(
                self,
                "Security Question Not Set",
                "Security Question abhi set nahi hai.\n\nPurana PIN daalkar Settings > Set Security Question se set karein.",
            )
            return False
        dlg = QDialog(self)
        dlg.setWindowTitle("Reset Forgotten PIN 🔐")
        dlg.resize(380, 210)
        lay = QVBoxLayout(dlg)
        lay.addWidget(QLabel(f"Question: {q}"))
        ans_ed = QLineEdit()
        ans_ed.setPlaceholderText("Enter your security answer")
        lay.addWidget(ans_ed)
        lay.addWidget(QLabel("New 4-6 Digit PIN:"))
        new_ed = QLineEdit()
        new_ed.setEchoMode(QLineEdit.EchoMode.Password)
        new_ed.setMaxLength(6)
        lay.addWidget(new_ed)
        btn_row = QHBoxLayout()
        c_btn = QPushButton("Cancel")
        r_btn = QPushButton("Reset PIN")
        r_btn.setObjectName("ModePill")
        btn_row.addStretch(1)
        btn_row.addWidget(c_btn)
        btn_row.addWidget(r_btn)
        lay.addLayout(btn_row)
        c_btn.clicked.connect(dlg.reject)
        r_btn.clicked.connect(dlg.accept)
        if dlg.exec() != QDialog.DialogCode.Accepted:
            return False
        if self._hash_answer(ans_ed.text()) != ahash:
            QMessageBox.warning(self, "Wrong Answer", "Security Answer galat hai.")
            return False
        np = new_ed.text().strip()
        if len(np) < 4:
            QMessageBox.warning(self, "PIN Too Short", "New PIN kam se kam 4 digits ka rakhein.")
            return False
        self.state["private_pin_hash"] = self._hash_pin(np)
        save_state(self.state)
        self.decoy_unlocked = False
        QMessageBox.information(self, "PIN Reset", "Private PIN reset ho gaya!")
        return True

    def _change_pin_dialog(self) -> None:
        if not self.state.get("private_pin_hash"):
            self._ensure_pin_or_verify("Set Private PIN")
            return
        dlg = QDialog(self)
        dlg.setWindowTitle("Change Private PIN")
        dlg.resize(360, 190)
        lay = QVBoxLayout(dlg)
        lay.addWidget(QLabel("Old PIN:"))
        old_ed = QLineEdit()
        old_ed.setEchoMode(QLineEdit.EchoMode.Password)
        old_ed.setMaxLength(6)
        lay.addWidget(old_ed)
        lay.addWidget(QLabel("New 4-6 Digit PIN:"))
        new_ed = QLineEdit()
        new_ed.setEchoMode(QLineEdit.EchoMode.Password)
        new_ed.setMaxLength(6)
        lay.addWidget(new_ed)
        btn_row = QHBoxLayout()
        c_btn = QPushButton("Cancel")
        s_btn = QPushButton("Change PIN")
        s_btn.setObjectName("ModePill")
        btn_row.addStretch(1)
        btn_row.addWidget(c_btn)
        btn_row.addWidget(s_btn)
        lay.addLayout(btn_row)
        c_btn.clicked.connect(dlg.reject)
        s_btn.clicked.connect(dlg.accept)
        if dlg.exec() != QDialog.DialogCode.Accepted:
            return
        if self._hash_pin(old_ed.text().strip()) != self.state.get("private_pin_hash"):
            QMessageBox.warning(self, "Wrong PIN", "Old PIN galat hai.")
            return
        np = new_ed.text().strip()
        if len(np) < 4:
            QMessageBox.warning(self, "PIN Too Short", "New PIN kam se kam 4 digits ka rakhein.")
            return
        self.state["private_pin_hash"] = self._hash_pin(np)
        save_state(self.state)
        QMessageBox.information(self, "PIN Changed", "Private PIN change ho gaya!")

    def _set_security_question_dialog(self) -> None:
        if self.state.get("private_pin_hash") and not self._ensure_pin_or_verify("Verify Current PIN"):
            return
        dlg = QDialog(self)
        dlg.setWindowTitle("Set Security Question")
        dlg.resize(390, 190)
        lay = QVBoxLayout(dlg)
        lay.addWidget(QLabel("Choose Security Question:"))
        q_combo = QComboBox()
        q_combo.addItems(self.SECURITY_QUESTIONS)
        cur_q = self.state.get("security_question", "")
        if cur_q in self.SECURITY_QUESTIONS:
            q_combo.setCurrentText(cur_q)
        lay.addWidget(q_combo)
        lay.addWidget(QLabel("Your Answer:"))
        ans_ed = QLineEdit()
        lay.addWidget(ans_ed)
        btn_row = QHBoxLayout()
        c_btn = QPushButton("Cancel")
        s_btn = QPushButton("Save")
        s_btn.setObjectName("ModePill")
        btn_row.addStretch(1)
        btn_row.addWidget(c_btn)
        btn_row.addWidget(s_btn)
        lay.addLayout(btn_row)
        c_btn.clicked.connect(dlg.reject)
        s_btn.clicked.connect(dlg.accept)
        if dlg.exec() != QDialog.DialogCode.Accepted:
            return
        ans = ans_ed.text().strip()
        if not ans:
            return
        self.state["security_question"] = q_combo.currentText()
        self.state["security_answer_hash"] = self._hash_answer(ans)
        save_state(self.state)
        QMessageBox.information(self, "Saved", "Security Question & Answer save ho gaya!")

    def _toggle_private_vault(self) -> None:
        if self.selected_folder_key == "__PRIVATE__" or self.private_unlocked or self.decoy_unlocked:
            self.private_unlocked = False
            self.decoy_unlocked = False
            self._populate_folders()
            self._select_library_section("__FOLDERS__")
            return
        if not self._ensure_pin_or_verify("Unlock Private Folders"):
            self.private_btn.setChecked(False)
            return
        if not self.decoy_unlocked:
            self.private_unlocked = True
        self._populate_folders()
        self._select_library_section("__PRIVATE__")

    def _show_stealth_vault_menu(self, pos: QPoint) -> None:
        menu = QMenu(self)
        act_stealth = menu.addAction("Hide 'Private 🔒' Button (Stealth Mode — 3-Click CINEFLOW 60 to Open)")
        act_stealth.setCheckable(True)
        act_stealth.setChecked(self.stealth_private)
        act_stealth.triggered.connect(self._toggle_stealth_mode)
        menu.addAction("Set Decoy PIN (Opens Empty Fake Vault)").triggered.connect(self._set_decoy_pin)
        menu.addSeparator()
        menu.addAction("Change Private PIN (Old -> New)").triggered.connect(self._change_pin_dialog)
        menu.addAction("Set / Update Security Question").triggered.connect(self._set_security_question_dialog)
        menu.exec(self.private_btn.mapToGlobal(pos))

    def _toggle_stealth_mode(self) -> None:
        self.stealth_private = not self.stealth_private
        self.state["stealth_private"] = self.stealth_private
        save_state(self.state)
        self.private_btn.setVisible(not self.stealth_private)
        if self.stealth_private:
            QMessageBox.information(
                self,
                "Stealth Mode ON",
                "Private button ab hide ho gaya hai.\n\nSecret Vault kholne ke liye top-left 'CINEFLOW 60' badge par 3 baar click karein!",
            )

    def _set_decoy_pin(self) -> None:
        if not self._ensure_pin_or_verify("Verify Real PIN"):
            return
        pin, ok = QInputDialog.getText(
            self,
            "Set Decoy PIN",
            "Enter a fake PIN (leave empty to disable Decoy):",
            QLineEdit.EchoMode.Password,
        )
        if not ok:
            return
        clean = pin.strip()
        if not clean:
            self.state["decoy_pin_hash"] = ""
            save_state(self.state)
            QMessageBox.information(self, "Decoy Disabled", "Decoy PIN removed.")
            return
        if self._hash_pin(clean) == self.state.get("private_pin_hash", ""):
            QMessageBox.warning(self, "Invalid Decoy", "Decoy PIN aapke real PIN se alag hona chahiye.")
            return
        self.state["decoy_pin_hash"] = self._hash_pin(clean)
        save_state(self.state)
        QMessageBox.information(self, "Decoy Active", "Ab yeh PIN daalne par khali Fake Vault khulega.")

    @staticmethod
    def _set_win_hidden(target_path: str, hidden: bool) -> None:
        """Apply/clear Windows Hidden+System attributes so locked items stay hidden in Explorer & other players."""
        if os.name != "nt" or not target_path:
            return
        try:
            attrs = 0x02 | 0x04 if hidden else 0x80
            ctypes.windll.kernel32.SetFileAttributesW(str(target_path), attrs)
        except Exception:
            pass

    def _toggle_folder_privacy(self, folder_path: str) -> None:
        if not self._ensure_pin_or_verify("Confirm Private PIN"):
            return
        target_key = _norm_key(folder_path)
        priv = list(self.state.get("private_folders", []))
        remaining = [x for x in priv if _norm_key(x) != target_key]
        locking = len(remaining) == len(priv)
        if locking:
            remaining.append(os.path.normpath(folder_path))
        self.state["private_folders"] = remaining
        save_state(self.state)
        self._set_win_hidden(folder_path, locking)
        self._populate_folders()
        self._render_video_list()

    def _toggle_video_privacy(self, video_path: str) -> None:
        if not self._ensure_pin_or_verify("Confirm Private PIN"):
            return
        target_key = _norm_key(video_path)
        priv = list(self.state.get("private_videos", []))
        remaining = [x for x in priv if _norm_key(x) != target_key]
        locking = len(remaining) == len(priv)
        if locking:
            remaining.append(os.path.normpath(video_path))
        self.state["private_videos"] = remaining
        save_state(self.state)
        self._set_win_hidden(video_path, locking)
        self._populate_folders()
        self._render_video_list()

    def _set_sub_track(self, sid: Any) -> None:
        try:
            self.player.sid = sid
            self.player.show_text("Subtitles Off" if sid == "no" else f"Subtitle: #{sid}", 1400)
        except Exception:
            pass

    def _load_subtitle_file(self) -> None:
        start_dir = str(Path(self.current_file).parent) if self.current_file else str(Path.home())
        path, _ = QFileDialog.getOpenFileName(
            self, "Load Subtitle", start_dir, "Subtitles (*.srt *.ass *.ssa *.vtt *.sub);;All Files (*.*)"
        )
        if path:
            try:
                self.player.sub_add(path)
                self.player.show_text(f"Loaded: {Path(path).name}", 1600)
            except Exception:
                pass

    def _adjust_sub_delay(self, delta: float) -> None:
        try:
            nxt = round(float(self.player.sub_delay or 0.0) + delta, 2)
            self.player.sub_delay = nxt
            self.player.show_text(f"Sub Sync: {nxt:+.1f}s", 1300)
        except Exception:
            pass

    def _toggle_lock(self) -> None:
        if self.stack.currentIndex() != 1:
            return
        self.is_locked = not self.is_locked
        if self.is_locked:
            self.top_bar.setVisible(False)
            self.bottom_bar.setVisible(False)
            self.playlist_drawer.setVisible(False)
            self.playlist_btn.setChecked(False)
            self.lock_bar.setVisible(True)
            try:
                self.player.show_text("Screen Locked", 1200)
            except Exception:
                pass
        else:
            self.lock_bar.setVisible(False)
            self.top_bar.setVisible(True)
            self.bottom_bar.setVisible(True)
            try:
                self.player.show_text("Screen Unlocked", 1200)
            except Exception:
                pass

    def _toggle_pin(self) -> None:
        self.always_on_top = self.pin_btn.isChecked()
        self.setWindowFlag(Qt.WindowType.WindowStaysOnTopHint, self.always_on_top)
        self.show()

    def toggle_fullscreen(self) -> None:
        if self.is_locked:
            return
        if self.is_fullscreen:
            self._exit_fullscreen()
        else:
            self.is_fullscreen = True
            self.showFullScreen()
            self.fs_btn.setText("Exit")
            self.idle_timer.start()

    def _exit_fullscreen(self) -> None:
        if not self.is_fullscreen:
            return
        self.is_fullscreen = False
        self.idle_timer.stop()
        if self.is_locked:
            self.lock_bar.setVisible(True)
        else:
            self.top_bar.setVisible(True)
            self.bottom_bar.setVisible(self.stack.currentIndex() == 1)
        self.setCursor(Qt.CursorShape.ArrowCursor)
        self.showNormal()
        self.fs_btn.setText("Full")

    def _handle_escape(self) -> None:
        if self.is_fullscreen:
            self._exit_fullscreen()

    def _handle_backspace(self) -> None:
        if self.stack.currentIndex() == 1 and not self.is_locked:
            self.stop_playback()

    def _hide_chrome_in_fullscreen(self) -> None:
        if self.stack.currentIndex() == 1 and self.current_file:
            try:
                if bool(self.player.pause):
                    return
            except Exception:
                pass
            self.top_bar.setVisible(False)
            self.bottom_bar.setVisible(False)
            self.lock_bar.setVisible(False)
            self._on_seek_hover_left()
            if self.is_fullscreen:
                self.setCursor(Qt.CursorShape.BlankCursor)

    def _sync_ui_from_player(self) -> None:
        if not self.current_file:
            return
        try:
            pos = self.player.time_pos
            dur = self.player.duration
            paused = bool(self.player.pause)
            self.play_btn.setText("▶" if paused else "❚❚")

            if pos is not None and dur and dur > 0 and not self.is_seeking and time.monotonic() >= getattr(self, "_seek_lock_until", 0.0):
                self.time_cur.setText(format_time(pos))
                if self.show_remaining_time:
                    self.time_tot.setText(f"-{format_time(max(0.0, dur - pos))}")
                else:
                    self.time_tot.setText(format_time(dur))
                self.seek_slider.setValue(int((pos / dur) * 10000))

            src_fps = self.player.container_fps
            vf_fps = self.player.estimated_vf_fps
            mode_lbl = MODES[self.current_mode]["label"].upper()
            if src_fps and vf_fps:
                self.fps_badge.setText(f"{src_fps:.0f}fps → {vf_fps:.0f}fps • {mode_lbl}")
            else:
                self.fps_badge.setText(f"PLAYING • {mode_lbl}")
            self._refresh_intro_btn()

            # Handle Auto-Next / Loop on End of File
            if bool(self.player.eof_reached) and self._eof_handled_for != self.current_file:
                self._eof_handled_for = self.current_file
                if self.sleep_after_eof:
                    self.sleep_after_eof = False
                    self.sleep_btn.setText("Sleep ▾")
                    self.player.pause = True
                    self._save_current_position()
                    self.player.show_text("Sleep: Stopped after movie", 2200)
                elif self.loop_mode == "one":
                    self.player.time_pos = 0
                    self.player.pause = False
                    self._eof_handled_for = None
                elif self.auto_next_chk.isChecked() and (self.has_next() or self.loop_mode == "all"):
                    self.state.setdefault("positions", {}).pop(self.current_file, None)
                    w = list(self.state.get("watched", []))
                    if self.current_file not in w:
                        w.append(self.current_file)
                    self.state["watched"] = w
                    save_state(self.state)
                    self.play_next(auto=True)
        except Exception:
            pass

    def dragEnterEvent(self, event: QDragEnterEvent) -> None:
        if event.mimeData().hasUrls():
            event.acceptProposedAction()

    def dropEvent(self, event: QDropEvent) -> None:
        paths = [u.toLocalFile() for u in event.mimeData().urls() if u.isLocalFile()]
        if paths:
            self.open_paths(paths)

    def _activate_hold_2x(self) -> None:
        if self.stack.currentIndex() != 1 or not self.current_file or self.is_locked:
            return
        try:
            self._pre_hold_speed = float(self.player.speed or 1.0)
            self._hold_2x_active = True
            self.player.speed = 2.0
            self.player.show_text("2.0x ▶▶ Hold Speed", 3000)
        except Exception:
            self._hold_2x_active = False

    def eventFilter(self, watched, event) -> bool:
        etype = event.type()
        vlist = getattr(self, "video_list", None)
        if vlist is not None and watched == vlist.viewport() and etype == QEvent.Type.MouseButtonRelease:
            if event.button() == Qt.MouseButton.LeftButton:
                pos = event.position().toPoint() if hasattr(event, "position") else event.pos()
                lw_item = vlist.itemAt(pos)
                if lw_item is not None:
                    vrect = vlist.visualItemRect(lw_item)
                    btn_r = VideoItemDelegate.more_button_rect(vrect, self.video_delegate.view_mode)
                    if btn_r.contains(pos):
                        self._show_video_context_menu(pos)
                        return True

        brand = getattr(self, "brand_badge", None)
        if brand is not None and watched == brand and etype == QEvent.Type.MouseButtonPress:
            now = time.monotonic()
            self._brand_tap_times = [t for t in self._brand_tap_times if now - t <= 1.2] + [now]
            if len(self._brand_tap_times) >= 3:
                self._brand_tap_times.clear()
                if self.stack.currentIndex() == 1:
                    self.stop_playback()
                self._toggle_private_vault()
                return True

        surf = getattr(self, "video_surface", None)
        if surf is not None and watched == surf and not self.is_locked:
            if etype == QEvent.Type.MouseButtonPress and event.button() == Qt.MouseButton.LeftButton:
                self._hold_2x_timer.start()
            elif etype == QEvent.Type.MouseButtonRelease and event.button() == Qt.MouseButton.LeftButton:
                self._hold_2x_timer.stop()
                if self._hold_2x_active:
                    self._hold_2x_active = False
                    try:
                        self.player.speed = self._pre_hold_speed
                        self.player.show_text(f"Speed: {self._pre_hold_speed:g}x", 1000)
                    except Exception:
                        pass
                    return True
            elif etype == QEvent.Type.Wheel:
                delta = event.angleDelta().y()
                if delta != 0:
                    step = 5 if delta > 0 else -5
                    px = event.position().x() if hasattr(event, "position") else (surf.width() / 2)
                    if px < (surf.width() / 2):
                        self.adjust_brightness(step)
                    else:
                        self.adjust_volume(step)
                    return True

        stack = getattr(self, "stack", None)
        if stack is not None and stack.currentIndex() == 1 and etype == QEvent.Type.MouseMove:
            gpos = event.globalPosition().toPoint() if hasattr(event, "globalPosition") else self.last_mouse_pos
            if (gpos - self.last_mouse_pos).manhattanLength() > 4:
                self.last_mouse_pos = gpos
                if self.is_locked:
                    self.lock_bar.setVisible(True)
                else:
                    self.top_bar.setVisible(True)
                    self.bottom_bar.setVisible(True)
                self.setCursor(Qt.CursorShape.ArrowCursor)
                self.idle_timer.start()

        if surf is not None and etype == QEvent.Type.MouseButtonDblClick and watched == surf and not self.is_locked:
            self._hold_2x_timer.stop()
            self._hold_2x_active = False
            self.toggle_fullscreen()
            return True
        return super().eventFilter(watched, event)

    def open_export_dialog(self) -> None:
        dlg = ExportDialog(self, initial_file=self.current_file)
        dlg.exec()

    def resizeEvent(self, event) -> None:
        super().resizeEvent(event)
        if hasattr(self, "video_list") and (self.view_mode == "list" or self.selected_folder_key == "__FOLDERS__"):
            self.video_list.doItemsLayout()

    def _on_seek_hover(self, sec: float, gx: int) -> None:
        if not self.current_file or self.is_locked:
            return
        self._seek_hover_active = True
        self._seek_hover_sec = sec
        self._seek_hover_gx = gx
        bucket = int(round(sec))
        pix = self._seek_preview_cache.get((self.current_file, bucket))
        top_gy = self.seek_slider.mapToGlobal(QPoint(0, 0)).y()
        win_left = self.mapToGlobal(QPoint(8, 0)).x()
        win_right = win_left + max(240, self.width() - 16)
        self.seek_preview_popup.show_preview(gx, top_gy, win_left, win_right, format_time(sec), pix)
        if pix is None:
            self.seek_preview_worker.request_frame(self.current_file, bucket)

    def _dispatch_seek_preview(self) -> None:
        if not self._seek_hover_active or not self.current_file:
            return
        bucket = int(round(self._seek_hover_sec))
        if (self.current_file, bucket) not in self._seek_preview_cache:
            self.seek_preview_worker.request_frame(self.current_file, bucket)

    def _on_seek_preview_ready(self, video_path: str, bucket: int, jpeg_bytes: bytes) -> None:
        pix = QPixmap()
        if not pix.loadFromData(jpeg_bytes, "JPG"):
            return
        if len(self._seek_preview_cache) > 200:
            self._seek_preview_cache.pop(next(iter(self._seek_preview_cache)))
        self._seek_preview_cache[(video_path, bucket)] = pix
        if self._seek_hover_active and self.current_file == video_path:
            cur_bucket = int(round(self._seek_hover_sec))
            if abs(cur_bucket - bucket) <= 3:
                top_gy = self.seek_slider.mapToGlobal(QPoint(0, 0)).y()
                win_left = self.mapToGlobal(QPoint(8, 0)).x()
                win_right = win_left + max(240, self.width() - 16)
                self.seek_preview_popup.show_preview(
                    self._seek_hover_gx, top_gy, win_left, win_right, format_time(self._seek_hover_sec), pix
                )

    def _on_seek_hover_left(self) -> None:
        self._seek_hover_active = False
        self._seek_preview_timer.stop()
        if hasattr(self, "seek_preview_popup"):
            self.seek_preview_popup.hide()

    def closeEvent(self, event) -> None:
        self._on_seek_hover_left()
        self.seek_preview_worker.stop()
        self.seek_preview_worker.wait(1000)
        self._save_current_position()
        self.poll_timer.stop()
        self.screen_bright.stop()
        self._retire_sub_thread()
        for t in list(self._retired_threads):
            t.wait(1500)
        if self.meta_worker and self.meta_worker.isRunning():
            self.meta_worker.stop()
            self.meta_worker.wait(1000)
        try:
            self.player.terminate()
        except Exception:
            pass
        super().closeEvent(event)


def _fmt_eta(sec: float) -> str:
    sec = max(0, int(round(sec)))
    mins, s = divmod(sec, 60)
    if mins >= 60:
        hrs, mins = divmod(mins, 60)
        return f"{hrs}h {mins}m"
    if mins > 0:
        return f"{mins} min {s:02d} sec"
    return f"{s} sec"


class AiSubWorker(QThread):
    """Runs ai_sub_worker.py in an isolated subprocess so GUI/libmpv never crashes."""

    progress = Signal(float, float, float, float, str)  # pct, done_s, total_s, eta_s, preview
    finished_ok = Signal(str, int)
    failed = Signal(str)

    def __init__(self, video_path: str, out_path: str) -> None:
        super().__init__()
        self.video_path = video_path
        self.out_path = out_path
        self._cancelled = False
        self._proc: subprocess.Popen | None = None

    def cancel(self) -> None:
        self._cancelled = True
        if self._proc and self._proc.poll() is None:
            try:
                self._proc.terminate()
            except Exception:
                pass

    def run(self) -> None:
        try:
            py_exe = Path(sys.executable)
            if py_exe.name.lower() == "pythonw.exe" and py_exe.with_name("python.exe").exists():
                py_exe = py_exe.with_name("python.exe")
            no_win = getattr(subprocess, "CREATE_NO_WINDOW", 0)
            self._proc = subprocess.Popen(
                [str(py_exe), str(APP_DIR / "ai_sub_worker.py"), self.video_path, self.out_path],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                encoding="utf-8",
                errors="replace",
                creationflags=no_win,
            )
            done_path = ""
            done_cues = 0
            err_msg = ""
            if self._proc.stdout:
                for line in self._proc.stdout:
                    if self._cancelled:
                        break
                    line = line.strip()
                    if not line.startswith("{"):
                        continue
                    try:
                        d = json.loads(line)
                    except Exception:
                        continue
                    ev = d.get("event")
                    if ev == "init":
                        self.progress.emit(
                            1.0,
                            0.0,
                            float(d.get("total_sec", 0.0)),
                            float(d.get("eta_sec", 0.0)),
                            str(d.get("preview", "Starting AI...")),
                        )
                    elif ev == "progress":
                        self.progress.emit(
                            float(d.get("pct", 0.0)),
                            float(d.get("done_sec", 0.0)),
                            float(d.get("total_sec", 0.0)),
                            float(d.get("eta_sec", 0.0)),
                            str(d.get("preview", "")),
                        )
                    elif ev == "done":
                        done_path = str(d.get("out_path", self.out_path))
                        done_cues = int(d.get("cues", 0))
                    elif ev == "error":
                        err_msg = str(d.get("message", "AI subtitle error"))

            rc = self._proc.wait()
            if self._cancelled:
                return
            if err_msg:
                self.failed.emit(err_msg)
            elif rc == 0 and done_path and Path(done_path).exists():
                self.finished_ok.emit(done_path, done_cues)
            else:
                stderr_txt = self._proc.stderr.read().strip() if self._proc.stderr else ""
                self.failed.emit(stderr_txt or f"AI worker exited ({rc})")
        except Exception as exc:
            if not self._cancelled:
                self.failed.emit(str(exc))


class AiSubDialog(QDialog):
    """Progress dialog showing exact estimated minutes to generate full-movie AI Hinglish sub."""

    def __init__(self, parent: QWidget | None, video_path: str, duration_sec: float = 0.0) -> None:
        super().__init__(parent)
        self.video_path = video_path
        vp = Path(video_path)
        self.out_srt = str(SUBS_CACHE_DIR / f"{vp.stem}.hinglish.srt")
        self.worker: AiSubWorker | None = None

        self.setWindowTitle("AI Hinglish Subtitle Generator — CineFlow")
        self.setMinimumWidth(500)
        self.setStyleSheet("""
            QDialog { background-color: #0e131d; color: #e6edf3; font-family: "Segoe UI", sans-serif; }
            QLabel { color: #cbd5e1; }
            QPushButton {
                background-color: #1c263b; color: #e2e8f0; border: 1px solid #2f4060;
                border-radius: 7px; padding: 7px 14px; font-weight: 700;
            }
            QPushButton:hover { background-color: #273552; }
            QPushButton#StartBtn { background-color: #00b4d8; color: #05131c; border: none; font-weight: 800; }
            QProgressBar {
                background-color: #161e2e; border: 1px solid #2b3a57; border-radius: 6px;
                text-align: center; color: #ffffff; height: 22px; font-weight: 700;
            }
            QProgressBar::chunk { background-color: #00d4ff; border-radius: 5px; }
        """)

        lay = QVBoxLayout(self)
        lay.setContentsMargins(20, 18, 20, 18)
        lay.setSpacing(10)

        est_sec = max(12.0, duration_sec / 45.0) if duration_sec > 0 else 90.0
        dur_lbl = format_time(duration_sec) if duration_sec > 0 else "Unknown"
        self.title_lbl = QLabel(f"<b>{vp.name}</b><br>Movie Length: {dur_lbl}")
        self.title_lbl.setWordWrap(True)
        lay.addWidget(self.title_lbl)

        self.eta_lbl = QLabel(f"Estimated: ~8 sec (Online) • ~{_fmt_eta(est_sec)} (Offline AI)")
        self.eta_lbl.setStyleSheet("color: #38f2ff; font-size: 13.5px; font-weight: 700;")
        lay.addWidget(self.eta_lbl)

        self.bar = QProgressBar()
        self.bar.setRange(0, 100)
        self.bar.setValue(0)
        lay.addWidget(self.bar)

        self.preview_lbl = QLabel("Pehle 5 sec me online studio subtitle dhoondhega; na mile to Turbo AI banayega.")
        self.preview_lbl.setWordWrap(True)
        self.preview_lbl.setStyleSheet("color: #94a3b8; font-size: 12px;")
        lay.addWidget(self.preview_lbl)

        btns = QHBoxLayout()
        btns.addStretch(1)
        self.cancel_btn = QPushButton("Cancel")
        self.cancel_btn.clicked.connect(self._on_cancel)
        btns.addWidget(self.cancel_btn)

        self.start_btn = QPushButton("Start Fast Hinglish")
        self.start_btn.setObjectName("StartBtn")
        self.start_btn.clicked.connect(self._start_worker)
        btns.addWidget(self.start_btn)
        lay.addLayout(btns)

    def _start_worker(self) -> None:
        self.start_btn.setEnabled(False)
        self.preview_lbl.setText("Searching instant online subtitle / starting Turbo AI...")
        self.worker = AiSubWorker(self.video_path, self.out_srt)
        self.worker.progress.connect(self._on_progress)
        self.worker.finished_ok.connect(self._on_done)
        self.worker.failed.connect(self._on_failed)
        self.worker.start()

    def _on_progress(self, pct: float, done_s: float, total_s: float, eta_s: float, preview: str) -> None:
        self.bar.setValue(int(pct))
        if pct >= 35.0 and "Lines" not in preview and total_s <= 4000 and done_s <= total_s and "Translating" not in preview and "Translated" in preview:
            self.eta_lbl.setText(f"Time Left: ~{_fmt_eta(eta_s)}   •   {int(pct)}%")
        elif total_s > 200 and done_s > 0:
            self.eta_lbl.setText(f"Time Left: ~{_fmt_eta(eta_s)}   •   {format_time(done_s)} / {format_time(total_s)}")
        else:
            self.eta_lbl.setText(f"Time Left: ~{_fmt_eta(eta_s)}")
        if preview:
            self.preview_lbl.setText(preview)

    def _on_done(self, out_path: str, cues: int) -> None:
        self.bar.setValue(100)
        self.out_srt = out_path
        self.accept()

    def _on_failed(self, msg: str) -> None:
        self.start_btn.setEnabled(True)
        QMessageBox.warning(self, "AI Subtitle", msg)

    def _on_cancel(self) -> None:
        if self.worker and self.worker.isRunning():
            self.worker.cancel()
            self.worker.wait(1500)
        self.reject()

    def closeEvent(self, event) -> None:
        if self.worker and self.worker.isRunning():
            self.worker.cancel()
            self.worker.wait(1500)
        super().closeEvent(event)


class ExportWorker(QThread):
    """Background worker running offline 60fps export in an isolated subprocess."""

    progress = Signal(float, float, str)
    finished_ok = Signal(bool, str)
    failed = Signal(str)

    def __init__(self, in_path: str, out_path: str, preset: str, codec: str, audio_idx: int) -> None:
        super().__init__()
        self.in_path = in_path
        self.out_path = out_path
        self.preset = preset
        self.codec = codec
        self.audio_idx = audio_idx
        self._cancelled = False
        self._proc: subprocess.Popen | None = None

    def cancel(self) -> None:
        self._cancelled = True
        if self._proc and self._proc.poll() is None:
            try:
                self._proc.terminate()
            except Exception:
                pass

    def run(self) -> None:
        try:
            py_exe = Path(sys.executable)
            if py_exe.name.lower() == "pythonw.exe" and py_exe.with_name("python.exe").exists():
                py_exe = py_exe.with_name("python.exe")

            cmd = [
                str(py_exe),
                str(APP_DIR / "exporter.py"),
                self.in_path,
                self.out_path,
                "--preset",
                self.preset,
                "--codec",
                self.codec,
                "--audio",
                str(self.audio_idx),
            ]
            no_win = getattr(subprocess, "CREATE_NO_WINDOW", 0)
            self._proc = subprocess.Popen(
                cmd,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                encoding="utf-8",
                errors="replace",
                creationflags=no_win,
            )
            if self._proc.stdout:
                for line in self._proc.stdout:
                    if self._cancelled:
                        break
                    line = line.strip()
                    if not line.startswith("{"):
                        continue
                    try:
                        d = json.loads(line)
                        self.progress.emit(float(d["pct"]), float(d["speed"]), str(d["eta"]))
                    except Exception:
                        pass

            rc = self._proc.wait()
            if self._cancelled:
                try:
                    Path(self.out_path).unlink(missing_ok=True)
                except Exception:
                    pass
                self.finished_ok.emit(False, self.out_path)
            elif rc != 0:
                err = self._proc.stderr.read() if self._proc.stderr else ""
                self.failed.emit(err.strip() or f"Export exited with code {rc}.")
            else:
                self.finished_ok.emit(True, self.out_path)
        except Exception as exc:
            self.failed.emit(str(exc))


class ExportDialog(QDialog):
    """Clean dialog to export any movie offline as a 60fps MP4 for mobile."""

    def __init__(self, parent: QWidget | None = None, initial_file: str | None = None) -> None:
        super().__init__(parent)
        self.setWindowTitle("Export for Mobile (24fps / 60fps) — CineFlow")
        self.setMinimumWidth(540)
        self.worker: ExportWorker | None = None
        self.last_output: str | None = None

        self.setStyleSheet("""
            QDialog { background-color: #0e131d; color: #e6edf3; font-family: "Segoe UI", sans-serif; }
            QLabel { color: #cbd5e1; }
            QLineEdit, QComboBox {
                background-color: #161e2e; color: #f1f5f9; border: 1px solid #2b3a57;
                border-radius: 6px; padding: 6px 10px;
            }
            QPushButton {
                background-color: #1c263b; color: #e2e8f0; border: 1px solid #2f4060;
                border-radius: 7px; padding: 7px 14px; font-weight: 600;
            }
            QPushButton:hover { background-color: #273552; }
            QPushButton#StartBtn {
                background-color: #00b4d8; color: #05131c; border: none; font-weight: 800;
            }
            QPushButton#StartBtn:hover { background-color: #38d9ff; }
            QProgressBar {
                background-color: #161e2e; border: 1px solid #2b3a57; border-radius: 6px;
                text-align: center; color: #ffffff; height: 20px;
            }
            QProgressBar::chunk { background-color: #00d4ff; border-radius: 5px; }
        """)

        layout = QVBoxLayout(self)
        layout.setSpacing(10)
        layout.setContentsMargins(20, 18, 20, 18)

        info = QLabel(
            "Offline Mobile MP4 banaye (Android / Realme P1 5G par 100% smooth).\n"
            "Tip: 24fps Smooth Mobile ultra-fast export hota hai aur har phone par 0-lag chalta hai."
        )
        info.setStyleSheet("color: #94a3b8; font-size: 12px;")
        layout.addWidget(info)

        layout.addWidget(QLabel("Movie File:"))
        in_row = QHBoxLayout()
        self.in_edit = QLineEdit(initial_file or "")
        self.in_edit.setPlaceholderText("Select .mkv / .mp4 movie...")
        in_row.addWidget(self.in_edit, 1)
        browse_in = QPushButton("Browse")
        browse_in.clicked.connect(self._browse_input)
        in_row.addWidget(browse_in)
        layout.addLayout(in_row)

        layout.addWidget(QLabel("Output MP4:"))
        out_row = QHBoxLayout()
        self.out_edit = QLineEdit()
        out_row.addWidget(self.out_edit, 1)
        browse_out = QPushButton("Save As")
        browse_out.clicked.connect(self._browse_output)
        out_row.addWidget(browse_out)
        layout.addLayout(out_row)

        opts_row = QHBoxLayout()
        v1 = QVBoxLayout()
        v1.addWidget(QLabel("Export Preset:"))
        self.preset_box = QComboBox()
        self.preset_box.addItem("24fps Smooth Mobile (Ultra-Fast • 0-Lag)", "mobile24")
        self.preset_box.addItem("48fps Cinema Smooth (2x Mobile • Best Balance)", "mobile48")
        self.preset_box.addItem("60fps Fast Mobile (BlockFPS • ~3.9x speed)", "fast")
        self.preset_box.addItem("60fps Ultra Smooth (FlowFPS • ~2.7x speed)", "ultra")
        self.preset_box.currentIndexChanged.connect(self._update_output_suffix)
        v1.addWidget(self.preset_box)
        opts_row.addLayout(v1, 1)

        v2 = QVBoxLayout()
        v2.addWidget(QLabel("Video Codec (Intel QSV):"))
        self.codec_box = QComboBox()
        self.codec_box.addItem("H.264 (Universal Mobile)", "h264")
        self.codec_box.addItem("HEVC / H.265 (Smaller Size)", "hevc")
        v2.addWidget(self.codec_box)
        opts_row.addLayout(v2, 1)
        layout.addLayout(opts_row)

        layout.addWidget(QLabel("Audio Track (AAC Stereo for Mobile):"))
        self.audio_box = QComboBox()
        layout.addWidget(self.audio_box)

        self.progress_bar = QProgressBar()
        self.progress_bar.setRange(0, 100)
        layout.addWidget(self.progress_bar)

        self.status_lbl = QLabel("Ready to export offline.")
        self.status_lbl.setStyleSheet("color: #67e8f9; font-weight: 600;")
        layout.addWidget(self.status_lbl)

        btn_row = QHBoxLayout()
        self.open_folder_btn = QPushButton("Open Output Folder")
        self.open_folder_btn.setVisible(False)
        self.open_folder_btn.clicked.connect(self._open_folder)
        btn_row.addWidget(self.open_folder_btn)
        btn_row.addStretch()

        self.cancel_btn = QPushButton("Close")
        self.cancel_btn.clicked.connect(self._on_cancel_or_close)
        btn_row.addWidget(self.cancel_btn)

        self.start_btn = QPushButton("Start Export")
        self.start_btn.setObjectName("StartBtn")
        self.start_btn.clicked.connect(self._start_export)
        btn_row.addWidget(self.start_btn)
        layout.addLayout(btn_row)

        if initial_file:
            self._populate_for_file(initial_file)

    def _update_output_suffix(self) -> None:
        in_p = self.in_edit.text().strip()
        if not in_p:
            return
        p = Path(in_p)
        preset = self.preset_box.currentData()
        tag = "24fps_Mobile" if preset == "mobile24" else ("48fps_Mobile" if preset == "mobile48" else "60fps_Mobile")
        out_dir = Path.home() / "Downloads" / "CineFlow_Mobile_Exports"
        out_dir.mkdir(parents=True, exist_ok=True)
        self.out_edit.setText(str(out_dir / f"{p.stem}_{tag}.mp4"))

    def _populate_for_file(self, path: str) -> None:
        p = Path(path)
        self.in_edit.setText(str(p))
        self._update_output_suffix()
        self.audio_box.clear()
        try:
            meta = probe_media(str(p))
            for tr in meta.get("audio_tracks", []):
                self.audio_box.addItem(tr["label"], tr["index"])
            if self.audio_box.count() == 0:
                self.audio_box.addItem("Default Audio (Track #1)", 0)
            dur = format_time(meta.get("duration", 0))
            self.status_lbl.setText(
                f"Detected: {meta['width']}x{meta['height']} @ {meta['fps']:.2f}fps • Duration {dur}"
            )
        except Exception as exc:
            self.audio_box.addItem("Default Audio (Track #1)", 0)
            self.status_lbl.setText(f"Could not probe details: {exc}")

    def _browse_input(self) -> None:
        path, _ = QFileDialog.getOpenFileName(
            self, "Select Movie", str(Path.home()), "Video Files (*.mkv *.mp4 *.avi *.mov *.webm *.m4v)"
        )
        if path:
            self._populate_for_file(path)

    def _browse_output(self) -> None:
        cur = self.out_edit.text().strip() or str(Path.home() / "movie_60fps_Mobile.mp4")
        path, _ = QFileDialog.getSaveFileName(self, "Save 60fps MP4", cur, "MP4 Video (*.mp4)")
        if path:
            self.out_edit.setText(path)

    def _start_export(self) -> None:
        in_p = self.in_edit.text().strip()
        out_p = self.out_edit.text().strip()
        if not in_p or not Path(in_p).exists():
            QMessageBox.warning(self, "Missing File", "Please select a valid movie file.")
            return
        if not out_p:
            QMessageBox.warning(self, "Missing Output", "Please choose an output MP4 path.")
            return

        self.start_btn.setEnabled(False)
        self.open_folder_btn.setVisible(False)
        self.cancel_btn.setText("Cancel")
        self.progress_bar.setValue(0)
        self.status_lbl.setText("Starting 60fps export...")

        self.worker = ExportWorker(
            in_p,
            out_p,
            self.preset_box.currentData(),
            self.codec_box.currentData(),
            int(self.audio_box.currentData() or 0),
        )
        self.worker.progress.connect(self._on_progress)
        self.worker.finished_ok.connect(self._on_done)
        self.worker.failed.connect(self._on_error)
        self.worker.start()

    def _on_progress(self, pct: float, speed: float, eta: str) -> None:
        self.progress_bar.setValue(int(pct))
        self.status_lbl.setText(f"Converting: {pct:.1f}% • Speed: {speed:.2f}x • ETA: {eta}")

    def _on_done(self, ok: bool, out_p: str) -> None:
        self.start_btn.setEnabled(True)
        self.cancel_btn.setText("Close")
        if ok:
            self.progress_bar.setValue(100)
            self.last_output = out_p
            self.open_folder_btn.setVisible(True)
            size_mb = Path(out_p).stat().st_size / (1024 * 1024) if Path(out_p).exists() else 0
            self.status_lbl.setText(f"Done! Saved {Path(out_p).name} ({size_mb:.1f} MB) — copy to phone!")
        else:
            self.progress_bar.setValue(0)
            self.status_lbl.setText("Export cancelled.")

    def _on_error(self, msg: str) -> None:
        self.start_btn.setEnabled(True)
        self.cancel_btn.setText("Close")
        self.status_lbl.setText(f"Error: {msg}")
        QMessageBox.critical(self, "Export Failed", msg)

    def _open_folder(self) -> None:
        if self.last_output and Path(self.last_output).exists():
            QDesktopServices.openUrl(QUrl.fromLocalFile(str(Path(self.last_output).parent)))

    def _on_cancel_or_close(self) -> None:
        if self.worker and self.worker.isRunning():
            self.worker.cancel()
            self.cancel_btn.setText("Stopping...")
        else:
            self.close()

    def closeEvent(self, event) -> None:
        if self.worker and self.worker.isRunning():
            self.worker.cancel()
            self.worker.wait(3000)
        super().closeEvent(event)


def main() -> int:
    try:
        from apk_ota_server import start_apk_ota_server
        start_apk_ota_server(daemon=True)
    except Exception:
        pass
    app = QApplication(sys.argv)
    app.setApplicationName("CineFlow 60")
    initial = [arg for arg in sys.argv[1:] if Path(arg).exists()]
    win = CineFlowWindow(initial_files=initial)
    win.showMaximized()
    return app.exec()


if __name__ == "__main__":
    raise SystemExit(main())
