"""CineFlow Transfer — High-Speed Offline Local Wi-Fi File/Folder/APK Server.

Serves a clean dark mobile-friendly web UI on http://<LAN-IP>:9090 so any
phone or laptop on the same Wi-Fi/Hotspot can download shared movies/folders/APKs
or upload files straight to D:\\CineFlow_Received at full local Wi-Fi speed
(streaming 4 MB chunks, HTTP Range support, minimal RAM).
"""

from __future__ import annotations

import html
import mimetypes
import os
import re
import socket
import threading
import time
import urllib.parse
import zipfile
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Callable

CHUNK_SIZE = 4 * 1024 * 1024  # 4 MB high-speed streaming chunks
DEFAULT_PORT = 9090


def get_local_ip() -> str:
    # Works completely offline (no internet required) and avoids loopback/link-local.
    candidates: list[str] = []
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.connect(("10.255.255.255", 1))
        ip = s.getsockname()[0]
        s.close()
        if ip and not ip.startswith(("127.", "169.254.")):
            candidates.append(ip)
    except Exception:
        pass
    try:
        for info in socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET):
            ip = info[4][0]
            if ip and not ip.startswith(("127.", "169.254.")) and ip not in candidates:
                candidates.append(ip)
    except Exception:
        pass
    for prefix in ("192.168.", "10.", "172."):
        for ip in candidates:
            if ip.startswith(prefix):
                return ip
    return candidates[0] if candidates else "127.0.0.1"


def default_receive_dir() -> Path:
    d = Path(r"D:\CineFlow_Received") if Path("D:\\").exists() else (Path.home() / "Downloads" / "CineFlow_Received")
    d.mkdir(parents=True, exist_ok=True)
    return d


def _fmt_size(n: int) -> str:
    for u in ("B", "KB", "MB", "GB", "TB"):
        if n < 1024 or u == "TB":
            return f"{n:.1f} {u}" if u != "B" else f"{n} B"
        n /= 1024.0
    return f"{n:.1f} B"


def _safe_filename(name: str) -> str:
    base = os.path.basename(urllib.parse.unquote(name)).strip()
    clean = re.sub(r'[\\/:*?"<>|]+', "_", base)
    return clean or f"upload_{int(time.time())}"


def _build_html(items: list[dict], recv_dir: str, ip: str, port: int) -> bytes:
    rows = []
    for idx, it in enumerate(items):
        name = html.escape(it["name"])
        kind = "FOLDER (.zip)" if it["is_dir"] else "FILE"
        size = _fmt_size(it["size"])
        rows.append(
            f'<div class="card">'
            f'  <div class="info"><div class="name">{name}</div>'
            f'  <div class="meta">{kind} • {size}</div></div>'
            f'  <a class="btn" href="/dl/{idx}">Download</a>'
            f'</div>'
        )
    cards_html = "\n".join(rows) if rows else '<div class="empty">No files shared yet from Laptop.<br>Use Upload below to send files to Laptop!</div>'
    page = f"""<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>CineFlow Transfer</title>
<style>
  *{{box-sizing:border-box;font-family:system-ui,-apple-system,Segoe UI,Roboto,sans-serif}}
  body{{margin:0;background:#070a10;color:#f1f5f9;padding:18px}}
  .wrap{{max-width:640px;margin:0 auto}}
  h1{{margin:0 0 4px;font-size:22px;color:#38f2ff}}
  .sub{{color:#94a3b8;font-size:13px;margin-bottom:18px}}
  .box{{background:#0f1624;border:1px solid #1e2a40;border-radius:14px;padding:14px;margin-bottom:16px}}
  .box h2{{margin:0 0 10px;font-size:14px;color:#cbd5e1;letter-spacing:.5px;text-transform:uppercase}}
  .card{{display:flex;align-items:center;gap:12px;background:#131c2e;border:1px solid #22324d;border-radius:10px;padding:10px 12px;margin-bottom:8px}}
  .info{{flex:1;min-width:0}}
  .name{{font-weight:600;font-size:14px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}}
  .meta{{color:#94a3b8;font-size:12px;margin-top:2px}}
  .btn{{background:#00d4ff;color:#05131c;text-decoration:none;border:none;border-radius:8px;padding:8px 14px;font-weight:700;font-size:13px;cursor:pointer;display:inline-block}}
  .btn:hover{{background:#67e8f9}}
  .empty{{color:#64748b;font-size:13px;text-align:center;padding:18px 8px}}
  input[type=file]{{width:100%;color:#cbd5e1;background:#131c2e;border:1px dashed #334a6f;border-radius:10px;padding:14px;margin-bottom:10px}}
  .prog{{height:8px;background:#1e293b;border-radius:99px;overflow:hidden;margin-top:10px;display:none}}
  .bar{{height:100%;width:0%;background:linear-gradient(90deg,#00d4ff,#34d399);transition:width .1s}}
  #status{{margin-top:8px;font-size:13px;color:#34d399}}
</style>
</head>
<body>
<div class="wrap">
  <h1>CineFlow Transfer ⚡</h1>
  <div class="sub">Offline High-Speed Wi-Fi • http://{ip}:{port} • Saves to {html.escape(recv_dir)}</div>

  <div class="box">
    <h2>Send to Laptop (Upload Movie / APK / Files)</h2>
    <input id="files" type="file" multiple>
    <div style="display:flex;gap:10px;flex-wrap:wrap">
      <button class="btn" onclick="uploadAll()">Send Files</button>
      <button class="btn" style="background:#34d399" onclick="location.reload()">Complete</button>
    </div>
    <div class="prog" id="prog"><div class="bar" id="bar"></div></div>
    <div id="status"></div>
  </div>

  <div class="box">
    <h2>Receive from Laptop ({len(items)})</h2>
    {cards_html}
  </div>
</div>
<script>
async function uploadAll(){{
  const inp = document.getElementById('files');
  const status = document.getElementById('status');
  const prog = document.getElementById('prog');
  const bar = document.getElementById('bar');
  if(!inp.files.length){{ status.textContent='Pehle file select karo!'; return; }}
  prog.style.display='block';
  for(let i=0;i<inp.files.length;i++){{
    const f = inp.files[i];
    const t0 = Date.now();
    await new Promise((resolve, reject) => {{
      const xhr = new XMLHttpRequest();
      xhr.open('PUT', '/upload/' + encodeURIComponent(f.name), true);
      xhr.upload.onprogress = e => {{
        if(e.lengthComputable){{
          const pct = Math.round(e.loaded * 100 / e.total);
          const secs = Math.max(0.1, (Date.now()-t0)/1000);
          const mbps = (e.loaded / (1024*1024) / secs);
          const eta = mbps > 0.05 ? ((e.total - e.loaded) / (1024*1024) / mbps).toFixed(1) : '--';
          bar.style.width = pct + '%';
          status.textContent = `Sending (${{i+1}}/${{inp.files.length}}): ${{f.name}} — ${{pct}}%  |  ${{mbps.toFixed(1)}} MB/s  |  ${{eta}} Sec Left`;
        }}
      }};
      xhr.onload = () => xhr.status >= 200 && xhr.status < 300 ? resolve() : reject(xhr.statusText);
      xhr.onerror = () => reject('Network error');
      xhr.send(f);
    }});
  }}
  bar.style.width = '100%';
  status.textContent = 'All files sent to Laptop! ✅';
  inp.value = '';
}}
</script>
</body>
</html>"""
    return page.encode("utf-8")


class TransferServer:
    def __init__(
        self,
        log_cb: Callable[[str], None] | None = None,
        port: int = DEFAULT_PORT,
        progress_cb: Callable[[str, str, int, int, float, float, bool], None] | None = None,
    ) -> None:
        self.port = port
        self.ip = get_local_ip()
        self.receive_dir = default_receive_dir()
        self.log_cb = log_cb
        self.progress_cb = progress_cb
        self.shared: list[dict] = []
        self._httpd: ThreadingHTTPServer | None = None
        self._thread: threading.Thread | None = None
        self.running = False

    def _emit_progress(
        self,
        direction: str,
        name: str,
        done_bytes: int,
        total_bytes: int,
        speed_mbps: float,
        eta_sec: float,
        finished: bool,
    ) -> None:
        cb = self.progress_cb
        if cb:
            try:
                cb(direction, name, done_bytes, total_bytes, speed_mbps, eta_sec, finished)
            except Exception:
                pass

    def url(self) -> str:
        return f"http://{self.ip}:{self.port}"

    def _log(self, msg: str) -> None:
        if self.log_cb:
            try:
                self.log_cb(msg)
            except Exception:
                pass

    def add_path(self, path_str: str) -> bool:
        p = Path(path_str)
        if not p.exists():
            return False
        if any(it["path"] == str(p) for it in self.shared):
            return False
        if p.is_dir():
            tot = 0
            for root, _dirs, files in os.walk(p):
                for fn in files:
                    try:
                        tot += os.path.getsize(os.path.join(root, fn))
                    except OSError:
                        pass
            self.shared.append({"path": str(p), "name": p.name, "is_dir": True, "size": tot})
        else:
            self.shared.append({"path": str(p), "name": p.name, "is_dir": False, "size": p.stat().st_size})
        return True

    def remove_index(self, idx: int) -> None:
        if 0 <= idx < len(self.shared):
            self.shared.pop(idx)

    def clear_shared(self) -> None:
        self.shared.clear()

    def start(self) -> str:
        if self.running:
            return self.url()
        self.ip = get_local_ip()
        owner = self

        class _Handler(BaseHTTPRequestHandler):
            def log_message(self, fmt: str, *args) -> None:
                return

            def do_GET(self) -> None:
                if self.path in ("/", "/index.html"):
                    body = _build_html(owner.shared, str(owner.receive_dir), owner.ip, owner.port)
                    self.send_response(200)
                    self.send_header("Content-Type", "text/html; charset=utf-8")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                    return

                if self.path.startswith("/dl/"):
                    try:
                        idx = int(self.path.split("/dl/")[1].split("?")[0])
                        it = owner.shared[idx]
                    except Exception:
                        self.send_error(404)
                        return
                    p = Path(it["path"])
                    if not p.exists():
                        self.send_error(404)
                        return
                    t0 = time.monotonic()
                    if it["is_dir"]:
                        zip_name = f"{p.name}.zip"
                        self.send_response(200)
                        self.send_header("Content-Type", "application/zip")
                        self.send_header("Content-Disposition", f'attachment; filename="{zip_name}"')
                        self.end_headers()
                        owner._log(f"Sending folder: {p.name} ...")
                        with zipfile.ZipFile(self.wfile, "w", compression=zipfile.ZIP_STORED) as zf:
                            for root, _dirs, files in os.walk(p):
                                for fn in files:
                                    fp = os.path.join(root, fn)
                                    arc = os.path.relpath(fp, p.parent)
                                    try:
                                        zf.write(fp, arcname=arc)
                                    except Exception:
                                        pass
                        owner._log(f"Sent folder: {p.name} ({time.monotonic()-t0:.1f}s)")
                        return

                    size = p.stat().st_size
                    mime = mimetypes.guess_type(str(p))[0] or "application/octet-stream"
                    start, end = 0, size - 1
                    rng = self.headers.get("Range")
                    status = 200
                    if rng and rng.startswith("bytes="):
                        m = re.match(r"bytes=(\d*)-(\d*)", rng)
                        if m:
                            if m.group(1):
                                start = int(m.group(1))
                            if m.group(2):
                                end = min(size - 1, int(m.group(2)))
                            status = 206
                    length = max(0, end - start + 1)
                    self.send_response(status)
                    self.send_header("Content-Type", mime)
                    self.send_header("Accept-Ranges", "bytes")
                    self.send_header("Content-Disposition", f'attachment; filename="{p.name}"')
                    if status == 206:
                        self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
                    self.send_header("Content-Length", str(length))
                    self.end_headers()
                    owner._log(f"Sending: {p.name} ({_fmt_size(length)})")
                    sent = 0
                    last_ui = 0.0
                    try:
                        with open(p, "rb") as f:
                            f.seek(start)
                            rem = length
                            while rem > 0:
                                data = f.read(min(CHUNK_SIZE, rem))
                                if not data:
                                    break
                                self.wfile.write(data)
                                sent += len(data)
                                rem -= len(data)
                                now = time.monotonic()
                                if now - last_ui >= 0.12 or rem == 0:
                                    last_ui = now
                                    spd = (sent / max(0.05, now - t0)) / (1024 * 1024)
                                    eta = (rem / (1024 * 1024)) / spd if spd > 0.05 else 0.0
                                    owner._emit_progress("SEND", p.name, sent, length, spd, eta, rem == 0)
                    except (BrokenPipeError, ConnectionResetError):
                        pass
                    secs = max(0.05, time.monotonic() - t0)
                    spd = sent / (1024 * 1024) / secs
                    owner._emit_progress("SEND", p.name, sent, length, spd, 0.0, True)
                    owner._log(f"Sent: {p.name} ({spd:.1f} MB/s)")
                    return

                self.send_error(404)

            def do_PUT(self) -> None:
                if not self.path.startswith("/upload/"):
                    self.send_error(404)
                    return
                fname = _safe_filename(self.path[len("/upload/"):])
                out = owner.receive_dir / fname
                if out.exists():
                    stem, suf = out.stem, out.suffix
                    k = 1
                    while (owner.receive_dir / f"{stem}_{k}{suf}").exists():
                        k += 1
                    out = owner.receive_dir / f"{stem}_{k}{suf}"
                cl = int(self.headers.get("Content-Length") or 0)
                t0 = time.monotonic()
                got = 0
                last_ui = 0.0
                owner._log(f"Receiving: {out.name} ({_fmt_size(cl)})...")
                owner._emit_progress("RECEIVE", out.name, 0, cl, 0.0, 0.0, False)
                with open(out, "wb") as f:
                    rem = cl
                    while rem > 0:
                        chunk = self.rfile.read(min(CHUNK_SIZE, rem))
                        if not chunk:
                            break
                        f.write(chunk)
                        got += len(chunk)
                        rem -= len(chunk)
                        now = time.monotonic()
                        if now - last_ui >= 0.12 or rem == 0:
                            last_ui = now
                            spd = (got / max(0.05, now - t0)) / (1024 * 1024)
                            eta = (rem / (1024 * 1024)) / spd if spd > 0.05 else 0.0
                            owner._emit_progress("RECEIVE", out.name, got, cl, spd, eta, rem == 0)
                secs = max(0.05, time.monotonic() - t0)
                spd = got / (1024 * 1024) / secs
                owner._emit_progress("RECEIVE", out.name, got, cl, spd, 0.0, True)
                owner._log(f"Received: {out.name} — {_fmt_size(got)} ({spd:.1f} MB/s)")
                resp = b'{"ok":true}'
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(resp)))
                self.end_headers()
                self.wfile.write(resp)

        # Try port 9090, fallback cleanly if busy
        for cand_port in (self.port, self.port + 1, self.port + 2):
            try:
                self._httpd = ThreadingHTTPServer(("0.0.0.0", cand_port), _Handler)
                self.port = cand_port
                break
            except OSError:
                continue
        if self._httpd is None:
            raise RuntimeError("Transfer port unavailable")
        self.running = True
        self._thread = threading.Thread(target=self._httpd.serve_forever, daemon=True)
        self._thread.start()
        self._log(f"Transfer Server LIVE: {self.url()}")
        return self.url()

    def stop(self) -> None:
        self.running = False
        if self._httpd is not None:
            try:
                self._httpd.shutdown()
                self._httpd.server_close()
            except Exception:
                pass
            self._httpd = None
        self._log("Transfer Server Stopped.")
