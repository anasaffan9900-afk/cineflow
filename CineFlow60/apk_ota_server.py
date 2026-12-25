"""Lightweight LAN HTTP server so CineFlow Mobile can pull in-place APK updates directly from Laptop."""

from __future__ import annotations

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import re
import socket
import threading

APK_CANDIDATES = [
    Path(r"c:\test\CineFlowMobile\CineFlow-MX-24fps.apk"),
    Path(r"C:\Users\hurairah\Downloads\CineFlow-MX-24fps.apk"),
]
PUBSPEC_PATH = Path(r"c:\test\CineFlowMobile\pubspec.yaml")
DEFAULT_PORT = 8765


def find_latest_apk() -> Path | None:
    for p in APK_CANDIDATES:
        if p.exists() and p.stat().st_size > 1024 * 1024:
            return p
    return None


def read_apk_version() -> str:
    try:
        txt = PUBSPEC_PATH.read_text(encoding="utf-8")
        m = re.search(r"^version:\s*([^\s#]+)", txt, re.MULTILINE)
        if m:
            return m.group(1)
    except Exception:
        pass
    return "Latest"


def get_local_ips() -> list[str]:
    ips: list[str] = []
    try:
        hostname = socket.gethostname()
        for info in socket.getaddrinfo(hostname, None, socket.AF_INET):
            ip = info[4][0]
            if not ip.startswith("127.") and ip not in ips:
                ips.append(ip)
    except Exception:
        pass
    return ips


class _ApkOtaHandler(BaseHTTPRequestHandler):
    def log_message(self, format: str, *args) -> None:  # noqa: A002
        return

    def do_GET(self) -> None:  # noqa: N802
        apk = find_latest_apk()
        if self.path.startswith("/version.json"):
            payload = {
                "version": read_apk_version(),
                "size": apk.stat().st_size if apk else 0,
                "ready": bool(apk),
            }
            raw = json.dumps(payload).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)
            return

        if self.path.startswith("/CineFlow-MX-24fps.apk") and apk:
            size = apk.stat().st_size
            self.send_response(200)
            self.send_header("Content-Type", "application/vnd.android.package-archive")
            self.send_header("Content-Length", str(size))
            self.end_headers()
            with apk.open("rb") as f:
                while True:
                    chunk = f.read(65536)
                    if not chunk:
                        break
                    self.wfile.write(chunk)
            return

        self.send_response(404)
        self.end_headers()


class _ReuseServer(ThreadingHTTPServer):
    allow_reuse_address = os.name != "nt"


def is_port_in_use(port: int = DEFAULT_PORT) -> bool:
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=0.35):
            return True
    except OSError:
        return False


def start_apk_ota_server(port: int = DEFAULT_PORT, daemon: bool = True) -> _ReuseServer | None:
    if is_port_in_use(port):
        return None
    try:
        srv = _ReuseServer(("0.0.0.0", port), _ApkOtaHandler)
    except OSError:
        return None
    t = threading.Thread(target=srv.serve_forever, daemon=daemon, name="CineFlowApkOta")
    t.start()
    return srv


if __name__ == "__main__":
    server = start_apk_ota_server(daemon=False)
    if server:
        print(f"CineFlow OTA Update Server running on port {DEFAULT_PORT} | IPs: {get_local_ips()}", flush=True)
        try:
            threading.Event().wait()
        except KeyboardInterrupt:
            server.shutdown()
    else:
        print(f"CineFlow OTA Update Server already active on port {DEFAULT_PORT}.", flush=True)
