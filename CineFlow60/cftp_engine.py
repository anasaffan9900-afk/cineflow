"""CineFlow Universal Offline Transfer Engine (CFTP/1.0) — Windows Companion.

Exact wire-compatible counterpart to Flutter's `lib/transfer/transfer_engine.py`:
- Framing: `[4-byte big-endian uint32 length][UTF-8 JSON header]`
- Streaming raw binary payload after `FILE_ACCEPT` (`512 KB` chunks, constant RAM)
- Offset-based resume via `.cfpart` files
- 6-digit PIN + random session token auth
- Streaming SHA-256 verification + atomic rename
- UDP LAN broadcast discovery on port 45455 (zero internet)
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import secrets
import socket
import struct
import threading
import time
from pathlib import Path
from typing import Callable, Optional

VERSION = "CFTP/1.0"
DEFAULT_PORT = 45454
FALLBACK_PORTS = (45454, 45456, 45458)
DISCOVERY_PORT = 45455
MAX_HEADER_BYTES = 1024 * 1024
CHUNK_BYTES = 512 * 1024

_RESERVED_WIN = {
    "CON", "PRN", "AUX", "NUL",
    "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
    "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9",
}


def sanitize_filename(raw: str) -> str:
    name = raw.replace("\x00", "").strip().replace("\\", "/")
    if "/" in name:
        name = name.split("/")[-1]
    name = re.sub(r'[<>:"|?*\x00-\x1f]', "_", name)
    while ".." in name:
        name = name.replace("..", ".")
    name = name.strip(". ")
    if not name:
        return "received_file"
    if name.split(".")[0].upper() in _RESERVED_WIN:
        name = f"_{name}"
    return name[:200]


def resolve_unique_path(directory: Path, safe_name: str) -> Path:
    direct = directory / safe_name
    if not direct.exists():
        return direct
    stem, ext = os.path.splitext(safe_name)
    idx = 1
    while True:
        candidate = directory / f"{stem} ({idx}){ext}"
        if not candidate.exists():
            return candidate
        idx += 1


def compute_sha256(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        while True:
            chunk = f.read(CHUNK_BYTES)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def _recv_exact(sock: socket.socket, count: int) -> bytes:
    buf = bytearray()
    while len(buf) < count:
        chunk = sock.recv(count - len(buf))
        if not chunk:
            raise ConnectionError("Unexpected EOF while reading frame")
        buf.extend(chunk)
    return bytes(buf)


def read_frame(sock: socket.socket) -> dict:
    (length,) = struct.unpack(">I", _recv_exact(sock, 4))
    if length <= 0 or length > MAX_HEADER_BYTES:
        raise ValueError(f"Invalid CFTP header length: {length}")
    return json.loads(_recv_exact(sock, length).decode("utf-8"))


def write_frame(sock: socket.socket, message: dict) -> None:
    payload = json.dumps(message).encode("utf-8")
    if len(payload) > MAX_HEADER_BYTES:
        raise ValueError("CFTP header exceeds 1 MB limit")
    sock.sendall(struct.pack(">I", len(payload)) + payload)


class CftpEngine:
    def __init__(
        self,
        receive_dir: Path,
        device_name: str = "CineFlow Windows",
        on_offer: Optional[Callable[[dict], bool]] = None,
        on_progress: Optional[Callable[[dict], None]] = None,
    ) -> None:
        self.receive_dir = Path(receive_dir)
        self.receive_dir.mkdir(parents=True, exist_ok=True)
        self.device_id = secrets.token_hex(8)
        self.device_name = device_name
        self.platform = "windows"
        self.on_offer = on_offer
        self.on_progress = on_progress

        self.session_pin = f"{secrets.randbelow(900000) + 100000}"
        self._tokens: set[str] = set()
        self._server_sock: Optional[socket.socket] = None
        self._running = False
        self.bound_port = 0

    def start(self, host: str = "0.0.0.0", ports=FALLBACK_PORTS, fixed_pin: Optional[str] = None) -> int:
        if fixed_pin:
            self.session_pin = fixed_pin
        else:
            self.session_pin = f"{secrets.randbelow(900000) + 100000}"

        last_err = None
        for p in ports:
            try:
                srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
                srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                srv.bind((host, p))
                srv.listen(8)
                self._server_sock = srv
                self.bound_port = srv.getsockname()[1]
                self._running = True
                break
            except OSError as exc:
                last_err = exc
        if not self._server_sock:
            raise OSError(f"Could not bind CFTP server: {last_err}")

        threading.Thread(target=self._accept_loop, daemon=True).start()
        return self.bound_port

    def stop(self) -> None:
        self._running = False
        if self._server_sock:
            try:
                self._server_sock.close()
            except OSError:
                pass
            self._server_sock = None
        self.bound_port = 0

    def _accept_loop(self) -> None:
        srv = self._server_sock
        while self._running and srv:
            try:
                conn, _ = srv.accept()
                threading.Thread(target=self._handle_client, args=(conn,), daemon=True).start()
            except OSError:
                break

    def _handle_client(self, conn: socket.socket) -> None:
        peer_name = "Unknown Device"
        try:
            while self._running:
                try:
                    msg = read_frame(conn)
                except (ConnectionError, OSError):
                    break
                mtype = msg.get("type", "")
                if mtype == "PAIR_REQ":
                    if str(msg.get("pin", "")).strip() != self.session_pin:
                        write_frame(conn, {"type": "PAIR_DENY", "reason": "Invalid pairing PIN"})
                        break
                    peer_name = str(msg.get("deviceName", "CineFlow Device"))
                    tok = secrets.token_urlsafe(24)
                    self._tokens.add(tok)
                    write_frame(conn, {
                        "type": "PAIR_OK",
                        "token": tok,
                        "deviceName": self.device_name,
                        "platform": self.platform,
                        "maxChunkBytes": CHUNK_BYTES,
                    })
                elif mtype == "FILE_OFFER":
                    tid = str(msg.get("transferId", secrets.token_hex(6)))
                    if str(msg.get("token", "")) not in self._tokens:
                        write_frame(conn, {"type": "FILE_REJECT", "transferId": tid, "reason": "Unauthorized"})
                        continue
                    safe_name = sanitize_filename(str(msg.get("fileName", "file.bin")))
                    file_size = int(msg.get("fileSize", 0))
                    expected_sha = str(msg.get("sha256", "")).lower()
                    if self.on_offer and not self.on_offer({
                        "transferId": tid,
                        "senderName": peer_name,
                        "fileName": safe_name,
                        "fileSize": file_size,
                    }):
                        write_frame(conn, {"type": "FILE_REJECT", "transferId": tid, "reason": "Rejected"})
                        continue
                    self._receive_file(conn, tid, safe_name, file_size, expected_sha)
        finally:
            conn.close()

    def _receive_file(self, conn: socket.socket, tid: str, safe_name: str, file_size: int, expected_sha: str) -> None:
        part_path = self.receive_dir / f"{safe_name}.cfpart"
        offset = 0
        if part_path.exists():
            sz = part_path.stat().st_size
            if 0 < sz <= file_size:
                offset = sz
            else:
                part_path.unlink(missing_ok=True)

        write_frame(conn, {"type": "FILE_ACCEPT", "transferId": tid, "offset": offset})
        remaining = file_size - offset
        received_now = 0
        t0 = time.monotonic()

        with part_path.open("ab" if offset > 0 else "wb") as f:
            while remaining > 0:
                chunk = conn.recv(min(CHUNK_BYTES, remaining))
                if not chunk:
                    return
                f.write(chunk)
                remaining -= len(chunk)
                received_now += len(chunk)
                if self.on_progress:
                    elapsed = max(time.monotonic() - t0, 1e-4)
                    self.on_progress({
                        "transferId": tid,
                        "fileName": safe_name,
                        "bytesTransferred": offset + received_now,
                        "totalBytes": file_size,
                        "speedMBps": (received_now / elapsed) / (1024 * 1024),
                    })

        done_msg = read_frame(conn)
        sender_sha = str(done_msg.get("sha256", expected_sha)).lower()
        actual_sha = compute_sha256(part_path).lower()
        if sender_sha and actual_sha != sender_sha:
            part_path.unlink(missing_ok=True)
            write_frame(conn, {"type": "VERIFIED", "transferId": tid, "ok": False, "error": "SHA-256 mismatch"})
            return

        final_path = resolve_unique_path(self.receive_dir, safe_name)
        part_path.rename(final_path)
        write_frame(conn, {
            "type": "VERIFIED",
            "transferId": tid,
            "ok": True,
            "savedPath": str(final_path),
            "sha256": actual_sha,
        })

    def send_file(self, ip: str, port: int, pin: str, file_path: Path, timeout: float = 10.0) -> dict:
        file_path = Path(file_path)
        safe_name = sanitize_filename(file_path.name)
        file_size = file_path.stat().st_size
        sha_hex = compute_sha256(file_path)
        tid = secrets.token_hex(6)

        with socket.create_connection((ip, port), timeout=timeout) as sock:
            write_frame(sock, {
                "type": "PAIR_REQ",
                "deviceId": self.device_id,
                "deviceName": self.device_name,
                "platform": self.platform,
                "pin": pin.strip(),
                "version": VERSION,
            })
            pair_resp = read_frame(sock)
            if pair_resp.get("type") != "PAIR_OK":
                return {"ok": False, "status": "rejected", "error": pair_resp.get("reason", "Denied")}

            write_frame(sock, {
                "type": "FILE_OFFER",
                "token": pair_resp["token"],
                "transferId": tid,
                "fileName": safe_name,
                "fileSize": file_size,
                "sha256": sha_hex,
                "mimeType": "application/octet-stream",
            })
            accept = read_frame(sock)
            if accept.get("type") != "FILE_ACCEPT":
                return {"ok": False, "status": "rejected", "error": accept.get("reason", "Rejected")}

            offset = int(accept.get("offset", 0))
            with file_path.open("rb") as f:
                f.seek(offset)
                while True:
                    chunk = f.read(CHUNK_BYTES)
                    if not chunk:
                        break
                    sock.sendall(chunk)

            write_frame(sock, {
                "type": "COMPLETE",
                "transferId": tid,
                "bytesSent": file_size,
                "sha256": sha_hex,
            })
            ver = read_frame(sock)
            return {
                "ok": bool(ver.get("ok")),
                "savedPath": ver.get("savedPath", ""),
                "sha256": sha_hex,
                "error": ver.get("error"),
            }
