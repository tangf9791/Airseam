# -*- coding: utf-8 -*-
"""High-speed authenticated LAN file transfer server for Airseam (Windows <-> Mac)."""

from __future__ import annotations

import hmac
import json
import os
import re
import secrets
import threading
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Callable

DEFAULT_FILE_PORT = 24815
MAX_FILE_BYTES = 200 * 1024 * 1024      # 200 MB per file
MAX_BATCH_BYTES = 500 * 1024 * 1024     # 500 MB per batch
_CHUNK_BYTES = 64 * 1024
_MAX_PORT_TRIES = 20

_INVALID_WIN_CHARS = re.compile(r'[<>:"/\\|?*\x00-\x1f]')


def sanitize_filename(raw_name: str) -> str:
    """Strip directory components and illegal Windows filename characters."""
    name = (raw_name or "").replace("\\", "/").split("/")[-1].strip()
    name = _INVALID_WIN_CHARS.sub("_", name).strip(". ")
    if not name or name in (".", ".."):
        return "airseam-file"
    return name[:180]


def unique_dest_path(target_dir: Path, filename: str) -> Path:
    """Return a non-colliding file path inside target_dir."""
    safe = sanitize_filename(filename)
    cand = target_dir / safe
    if not cand.exists():
        return cand
    stem = cand.stem
    suffix = cand.suffix
    for idx in range(1, 1000):
        alt = target_dir / f"{stem} ({idx}){suffix}"
        if not alt.exists():
            return alt
    return target_dir / f"{stem}-{secrets.token_hex(3)}{suffix}"


def default_download_dir() -> Path:
    return Path.home() / "Downloads" / "Airseam"


class _TransferHandler(BaseHTTPRequestHandler):
    server_version = "AirseamFileTransfer/4.1"

    def log_message(self, fmt, *args):
        pass

    def _check_auth(self) -> bool:
        expected: str = getattr(self.server, "airseam_token", "")
        if not expected:
            return True
        got = (self.headers.get("X-Airseam-Token") or "").strip()
        if not hmac.compare_digest(got, expected):
            self.send_response(403)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(b'{"ok":false,"error":"forbidden"}')
            return False
        return True

    def do_GET(self):
        if not self._check_auth():
            return
        if not self.path.startswith("/file/"):
            self.send_error(404, "not found")
            return
        fid = self.path[len("/file/"):].split("?", 1)[0].strip()
        owner: FileTransferServer = self.server.owner  # type: ignore[attr-defined]
        path = owner.lookup_file(fid)
        if path is None or not path.is_file():
            self.send_error(404, "file not found")
            return
        try:
            size = path.stat().st_size
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", str(size))
            encoded = urllib.parse.quote(path.name, safe="")
            self.send_header("Content-Disposition", f"attachment; filename*=UTF-8''{encoded}")
            self.end_headers()
            with open(path, "rb") as f:
                while True:
                    chunk = f.read(_CHUNK_BYTES)
                    if not chunk:
                        break
                    self.wfile.write(chunk)
        except OSError:
            pass

    def do_POST(self):
        if not self._check_auth():
            return
        if self.path.split("?", 1)[0] != "/upload":
            self.send_error(404, "not found")
            return
        raw_cl = self.headers.get("Content-Length") or "0"
        try:
            content_len = int(raw_cl)
        except ValueError:
            self.send_error(400, "invalid Content-Length")
            return
        if content_len < 0 or content_len > MAX_FILE_BYTES:
            self.send_response(413)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(b'{"ok":false,"error":"file_too_large"}')
            return

        raw_name = self.headers.get("X-File-Name") or "airseam-file"
        decoded_name = urllib.parse.unquote(raw_name)
        owner: FileTransferServer = self.server.owner  # type: ignore[attr-defined]
        dest_dir = owner.download_dir
        try:
            dest_dir.mkdir(parents=True, exist_ok=True)
            dest = unique_dest_path(dest_dir, decoded_name)
            remaining = content_len
            written = 0
            with open(dest, "wb") as out:
                while remaining > 0:
                    chunk = self.rfile.read(min(_CHUNK_BYTES, remaining))
                    if not chunk:
                        break
                    out.write(chunk)
                    written += len(chunk)
                    remaining -= len(chunk)
            if written != content_len:
                dest.unlink(missing_ok=True)
                self.send_error(400, "incomplete upload")
                return
        except OSError as exc:
            self.send_response(500)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(json.dumps({"ok": False, "error": str(exc)}).encode("utf-8"))
            return

        owner._notify_uploaded(dest)
        body = json.dumps({"ok": True, "name": dest.name, "size": written}).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


class FileTransferServer:
    """Thread-safe authenticated LAN file transfer server."""

    def __init__(
        self,
        download_dir: Path | None = None,
        on_uploaded: Callable[[Path], None] | None = None,
        log_fn=None,
    ):
        self.download_dir = Path(download_dir) if download_dir else default_download_dir()
        self._on_uploaded = on_uploaded
        self._log_fn = log_fn or (lambda _m: None)
        self._lock = threading.Lock()
        self._files: dict[str, Path] = {}
        self._httpd: ThreadingHTTPServer | None = None
        self._thread: threading.Thread | None = None
        self.port: int = 0
        self._token: str = ""

    @property
    def running(self) -> bool:
        return self._httpd is not None

    def start(self, port: int = DEFAULT_FILE_PORT, token: str = "") -> tuple[bool, str]:
        if self._httpd is not None:
            self._token = token.strip()
            self._httpd.airseam_token = self._token  # type: ignore[attr-defined]
            return True, f"port {self.port}"
        self._token = token.strip()
        start_port = max(1024, int(port)) if port > 0 else 0
        tries = 1 if start_port == 0 else _MAX_PORT_TRIES
        for offset in range(tries):
            cand = 0 if start_port == 0 else start_port + offset
            try:
                httpd = ThreadingHTTPServer(("0.0.0.0", cand), _TransferHandler)
            except OSError:
                continue
            httpd.daemon_threads = True
            httpd.airseam_token = self._token  # type: ignore[attr-defined]
            httpd.owner = self  # type: ignore[attr-defined]
            self._httpd = httpd
            self.port = int(httpd.server_address[1])
            self._thread = threading.Thread(
                target=httpd.serve_forever, daemon=True, name="airseam-file-srv"
            )
            self._thread.start()
            return True, f"port {self.port}"
        return False, "no available file transfer port"

    def stop(self) -> None:
        httpd = self._httpd
        self._httpd = None
        self._thread = None
        self.port = 0
        if httpd is not None:
            try:
                httpd.shutdown()
                httpd.server_close()
            except OSError:
                pass
        with self._lock:
            self._files.clear()

    def register_files(self, paths: list[str | Path]) -> list[dict]:
        """Register local regular files for authenticated download by Mac."""
        offered: list[dict] = []
        total_bytes = 0
        with self._lock:
            # Keep registry bounded
            if len(self._files) > 200:
                self._files.clear()
            for raw in paths:
                try:
                    p = Path(raw).resolve()
                    if not p.is_file():
                        continue
                    size = p.stat().st_size
                except OSError:
                    continue
                if size < 0 or size > MAX_FILE_BYTES:
                    self._log_fn(f"file transfer: skipped oversized file {p.name} ({size} bytes)")
                    continue
                if total_bytes + size > MAX_BATCH_BYTES:
                    self._log_fn(f"file transfer: batch cap reached, skipped {p.name}")
                    break
                total_bytes += size
                fid = secrets.token_urlsafe(9)
                self._files[fid] = p
                offered.append({
                    "id": fid,
                    "name": p.name,
                    "size": int(size),
                })
        return offered

    def lookup_file(self, file_id: str) -> Path | None:
        with self._lock:
            return self._files.get(file_id)

    def _notify_uploaded(self, saved: Path) -> None:
        self._log_fn(f"file transfer: received from Mac -> {saved}")
        if self._on_uploaded is not None:
            try:
                self._on_uploaded(saved)
            except Exception:  # noqa: BLE001
                pass
