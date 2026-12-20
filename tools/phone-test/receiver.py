#!/usr/bin/env python3
"""A throwaway receiver for the iPhone test day. Standard library only.

An iPhone app sends small raw audio pages over a private Tailscale network. This server stores each
page in its own folder, so that compare.py can check them afterwards against the real page store.
It never touches the real library.

    python3 receiver.py --address <Tailscale IPv4> --port 8765 --folder <new folder> --pendant-id <ID>

Requests (every request needs `Authorization: Bearer <key>`; the key is in <folder>/receiver.key):
    GET  /hello                                    -> 200 {"pendantID": "..."}
    PUT  /pages/<session>/<run>/<sequence>-<page>.raw, header X-SHA256 (hex)
                                                   -> 200 {"sha256": "..."} after fsync
                                                      400 bad name or header, 401 wrong key,
                                                      409 other content under this name,
                                                      411 no Content-Length, 413 over 1 MB,
                                                      422 the hash does not match
    POST /log                                      -> appends text to <folder>/phone.log, 200 after fsync
"""
import argparse
import fcntl
import hashlib
import hmac
import ipaddress
import json
import os
import re
import secrets
import socket
import stat
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

KEY_FILE_NAME = "receiver.key"
LOG_FILE_NAME = "phone.log"
MAX_BODY = 1024 * 1024
DRAIN_LIMIT = 8 * 1024 * 1024  # a body this size over the limit is read and dropped before the 413
DRAIN_SMALL = 64 * 1024  # an error answer first drops a body up to this size
DRAIN_CHUNK = 16 * 1024  # read in pieces: the body is never kept
DRAIN_TIMEOUT = 2.0
SOCKET_TIMEOUT = 20.0

# The Mac app names a page <session>/<run>/<sequence>-<page>.raw, with plain decimal numbers
# (Swift `String(Int)` and "\(Int)": no padding, no sign). Leading zeros are refused, so that one
# page cannot have two names. fullmatch, not `$`, so that a trailing newline does not pass.
_NUMBER = r"(0|[1-9][0-9]{0,18})"
PAGE_PATH = re.compile(rf"/pages/{_NUMBER}/{_NUMBER}/{_NUMBER}-{_NUMBER}\.raw")
HEX64 = re.compile(r"[0-9a-fA-F]{64}")
DIGITS = re.compile(r"[0-9]{1,12}")
PENDANT_ID = re.compile(r"[A-Za-z0-9._-]+")

REPO_ROOT = os.path.realpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
TAILSCALE_NET = ipaddress.ip_network("100.64.0.0/10")


# ---------------------------------------------------------------- start rules

def check_address(address: str) -> None:
    if address == "127.0.0.1":  # for the tests
        return
    try:
        ip = ipaddress.IPv4Address(address)
    except ValueError:
        raise ValueError("the address must be an IPv4 address in 100.64.0.0/10 (Tailscale)") from None
    if ip not in TAILSCALE_NET:
        raise ValueError("the address must be in 100.64.0.0/10 (Tailscale)")


def _inside(path: str, parent: str) -> bool:
    return path == parent or path.startswith(parent.rstrip(os.sep) + os.sep)


def check_folder(folder: str) -> str:
    """Returns the real path of the folder, or raises ValueError. Creates nothing."""
    real = os.path.realpath(os.path.abspath(os.path.expanduser(folder)))  # follows links, removes ../
    library = os.path.realpath(os.path.join(os.path.expanduser("~"), "Library"))
    if _inside(real, library):
        raise ValueError("the folder must not be inside ~/Library")
    if _inside(real, REPO_ROOT):
        raise ValueError("the folder must not be inside the repository")
    # Other spellings (another case on a case-insensitive volume, /System/Volumes/Data/...) differ as
    # strings but are the same folder: walk up and compare each ancestor that exists with the file system.
    for protected, label in ((library, "~/Library"), (REPO_ROOT, "the repository")):
        current = real
        while True:
            if os.path.exists(current) and os.path.exists(protected) and os.path.samefile(current, protected):
                raise ValueError(f"the folder must not be inside {label}")
            parent = os.path.dirname(current)
            if parent == current:
                break
            current = parent
    return real


def check_pendant_id(value: str) -> str:
    if not PENDANT_ID.fullmatch(value) or value in (".", ".."):
        raise ValueError("the pendant ID may have only letters, digits, '.', '_' and '-'")
    return value


# ---------------------------------------------------------------- disk

def fsync_dir(path: str) -> None:
    fd = os.open(path, os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def full_fsync(fd: int) -> None:
    """Makes the drive write out what it holds (see Sources/PendantKit/DiskFlush.swift: on macOS `fsync`
    only hands the data to the drive). When F_FULLFSYNC fails, the error goes up: no silent fall back."""
    if hasattr(fcntl, "F_FULLFSYNC"):
        fcntl.fcntl(fd, fcntl.F_FULLFSYNC)
    else:  # Linux: fsync also makes the drive write out
        os.fsync(fd)


def _read_regular(path: str):
    """The bytes of a regular file, never through a symbolic link. None when it does not exist."""
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    except FileNotFoundError:
        return None
    with os.fdopen(fd, "rb") as f:
        if not stat.S_ISREG(os.fstat(f.fileno()).st_mode):
            raise OSError("not a regular file")
        return f.read()


def _make_dirs(root: str, parts) -> str:
    """Makes root/part/part..., one level at a time, never through a symbolic link, with fsync."""
    current = root
    for part in parts:
        nxt = os.path.join(current, part)
        try:
            os.mkdir(nxt, 0o700)
        except FileExistsError:
            pass
        fsync_dir(current)  # also when the folder was there: an earlier sync may have failed
        if os.path.islink(nxt) or not os.path.isdir(nxt):
            raise OSError("not a real folder")
        current = nxt
    return current


class Store:
    def __init__(self, folder: str, pendant_id: str):
        self.folder = folder
        self.pendant_id = pendant_id
        self.pages = os.path.join(folder, "pages")
        self.lock = threading.Lock()  # one write at a time; this is a throwaway tool for one phone

    def put_page(self, parts, data: bytes) -> str:
        """Returns 'stored', 'same' or 'conflict'. 'stored' and 'same' mean: the file and every folder
        above it are synced, and the drive wrote them out. 'same' syncs too: the page may be visible
        after an earlier request whose sync failed."""
        *dirs, name = parts
        with self.lock:
            directory = _make_dirs(self.folder, ["pages", *dirs])
            final = os.path.join(directory, name)
            existing = _read_regular(final)
            result = "same"
            if existing is None:
                tmp = os.path.join(directory, f".tmp-{secrets.token_hex(8)}")
                fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
                try:
                    with os.fdopen(fd, "wb") as f:
                        f.write(data)
                        f.flush()
                        os.fsync(f.fileno())
                    try:
                        os.link(tmp, final)  # fails when the name exists: never replaces a page
                        result = "stored"
                    except FileExistsError:
                        existing = _read_regular(final)  # another writer was first: compare again
                        if existing is None:
                            raise OSError("the page name vanished") from None
                finally:
                    try:
                        os.unlink(tmp)
                    except FileNotFoundError:
                        pass
            if result == "same" and existing != data:
                return "conflict"
            self._make_durable(directory, final)
            return result

    def _make_durable(self, directory: str, final: str) -> None:
        fd = os.open(final, os.O_RDONLY | os.O_NOFOLLOW)
        try:
            os.fsync(fd)
            current = directory
            while True:  # the folder of the page, and each folder above it, up to the receiver folder
                fsync_dir(current)
                if current == self.folder:
                    break
                current = os.path.dirname(current)
            full_fsync(fd)
        finally:
            os.close(fd)

    def append_log(self, text: str) -> None:
        with self.lock:
            fd = os.open(os.path.join(self.folder, LOG_FILE_NAME),
                         os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NOFOLLOW, 0o600)
            with os.fdopen(fd, "ab") as f:
                f.write(text.encode("utf-8"))
                f.flush()
                os.fsync(f.fileno())
                fsync_dir(self.folder)
                full_fsync(f.fileno())


_CONTROL = {c: None for c in list(range(0x00, 0x20)) + list(range(0x7F, 0xA0)) if chr(c) not in "\n\t"}
_CONTROL.update({0x2028: None, 0x2029: None})


def clean_log_text(raw: bytes) -> str:
    """Text that holds no control character except newline and tab."""
    text = raw.decode("utf-8", errors="replace").translate(_CONTROL)
    if text and not text.endswith("\n"):
        text += "\n"
    return text


# ---------------------------------------------------------------- server

def print_fault(error) -> None:
    """One fixed line: no traceback, no path and no address of the phone."""
    kind = "connection" if isinstance(error, (ConnectionError, TimeoutError, socket.timeout)) else "server"
    print(f"{time.strftime('%H:%M:%S')} {kind} error", file=sys.stderr, flush=True)


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "receiver"
    sys_version = ""
    timeout = SOCKET_TIMEOUT  # the socket timeout: a phone that disappears does not hold a thread

    # -- output: time, method, status and size only; never names, headers or the key
    def log_message(self, format, *args):  # noqa: A002 (called by send_error for errors)
        pass

    def log_request(self, code="-", size="-"):
        method = getattr(self, "command", None) or "-"
        if not re.fullmatch(r"[A-Z]{1,10}", method):
            method = "-"
        print(f"{time.strftime('%H:%M:%S')} {method} {code} {self._seen}", file=sys.stderr, flush=True)

    _seen = 0

    _consumed = False

    def handle_one_request(self):
        self._seen = 0  # a connection can carry several requests
        self._consumed = False
        super().handle_one_request()

    # -- helpers
    def _target(self) -> str:
        """The request target exactly as the phone sent it. The base class changes `self.path`
        (for example it turns a leading '//' into '/'), so the raw request line is used."""
        parts = self.raw_requestline.decode("iso-8859-1").rstrip("\r\n").split(" ")
        return parts[1] if len(parts) == 3 else ""

    def _authorized(self) -> bool:
        header = self.headers.get("Authorization", "")
        scheme, _, token = header.partition(" ")
        if scheme != "Bearer":
            token = ""
        return hmac.compare_digest(token.encode("utf-8"), self.server.key.encode("ascii"))

    def _reply(self, status: int, payload=None, close=False):
        body = b"" if payload is None else json.dumps(payload).encode("utf-8")
        if close:
            self.close_connection = True
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        if self.close_connection:
            self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)

    def _drain(self, length: int) -> None:
        """Reads and drops a body, in pieces, within a short time. Nothing of it is kept or stored."""
        self._consumed = True
        old = self.connection.gettimeout()
        try:
            self.connection.settimeout(DRAIN_TIMEOUT)
            remaining = length
            while remaining > 0:
                chunk = self.rfile.read(min(remaining, DRAIN_CHUNK))
                if not chunk:
                    break
                remaining -= len(chunk)
        except (OSError, ValueError):
            pass
        finally:
            try:
                self.connection.settimeout(old)
            except OSError:
                pass

    def _drain_if_small(self) -> None:
        values = self.headers.get_all("Content-Length") or []
        if self._consumed or self.headers.get("Transfer-Encoding") is not None or len(values) != 1:
            return
        value = values[0].strip()
        if DIGITS.fullmatch(value) and value.isascii() and 0 < int(value) <= DRAIN_SMALL:
            self._drain(int(value))

    def _fail(self, status: int, message: str):
        # A small body is dropped first, so that the answer reaches the phone and not a reset.
        # The connection is closed afterwards.
        self._drain_if_small()
        self._reply(status, {"error": message}, close=True)

    def _body_length(self):
        """The Content-Length, or None after an error answer was sent."""
        if self.headers.get("Transfer-Encoding") is not None:
            self._fail(400, "chunked bodies are not accepted")
            return None
        values = self.headers.get_all("Content-Length") or []
        if not values:
            self._fail(411, "Content-Length is required")
            return None
        if len(values) != 1 or not DIGITS.fullmatch(values[0].strip()) or not values[0].strip().isascii():
            self._fail(400, "bad Content-Length")
            return None
        length = int(values[0].strip())
        if length > MAX_BODY:
            if length <= DRAIN_LIMIT:
                self._drain(length)  # the phone sees the 413 and not a broken connection; a huge claim is not read
            self._fail(413, "body too large")
            return None
        return length

    def _read_body(self, length: int):
        """Exactly `length` bytes, or None when the body ends early or the phone stops."""
        self._consumed = True
        try:
            data = self.rfile.read(length)
        except (OSError, ValueError):
            data = b""
        if len(data) != length:
            try:
                self._reply(408, {"error": "the body ended early"}, close=True)
            except OSError:
                self.close_connection = True
            return None
        self._seen = length
        return data

    def handle_expect_100(self):
        if not self._authorized():
            self._consumed = True  # the body is not sent before the 100: do not wait for it
            self._fail(401, "unauthorized")
            return False
        return super().handle_expect_100()

    # -- methods
    def do_GET(self):
        if not self._authorized():
            return self._fail(401, "unauthorized")
        if self._target() == "/hello":
            return self._reply(200, {"pendantID": self.server.store.pendant_id})
        self._fail(404, "not found")

    def do_PUT(self):
        if not self._authorized():
            return self._fail(401, "unauthorized")
        # The raw path is checked first, before any decoding.
        target = self._target()
        match = PAGE_PATH.fullmatch(target)
        if not match:
            if target.startswith("/pages"):
                return self._fail(400, "bad page name")
            return self._fail(404, "not found")
        digest = self.headers.get("X-SHA256", "")
        if not HEX64.fullmatch(digest):
            return self._fail(400, "X-SHA256 is required")
        length = self._body_length()
        if length is None:
            return
        data = self._read_body(length)
        if data is None:
            return
        if hashlib.sha256(data).hexdigest() != digest.lower():
            return self._reply(422, {"error": "hash mismatch"})
        parts = [match.group(1), match.group(2), f"{match.group(3)}-{match.group(4)}.raw"]
        try:
            result = self.server.store.put_page(parts, data)
        except OSError as error:
            print_fault(error)
            return self._fail(500, "could not store the page")
        if result == "conflict":
            return self._reply(409, {"error": "other content under this name"})
        self._reply(200, {"sha256": digest.lower()})

    def do_POST(self):
        if not self._authorized():
            return self._fail(401, "unauthorized")
        if self._target() != "/log":
            return self._fail(404, "not found")
        length = self._body_length()
        if length is None:
            return
        data = self._read_body(length)
        if data is None:
            return
        try:
            self.server.store.append_log(clean_log_text(data))
        except OSError as error:
            print_fault(error)
            return self._fail(500, "could not write the log")
        self._reply(200, {"ok": True})

    def _other(self):
        if not self._authorized():
            return self._fail(401, "unauthorized")
        self._fail(405, "method not allowed")

    do_DELETE = do_PATCH = do_OPTIONS = do_HEAD = _other


class Server(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True
    request_queue_size = 32

    def handle_error(self, request, client_address):
        print_fault(sys.exc_info()[1])


def make_server(address: str, port: int, folder: str, pendant_id: str, timeout: float = SOCKET_TIMEOUT,
                announce: bool = False) -> Server:
    check_address(address)
    check_pendant_id(pendant_id)
    real = check_folder(folder)
    os.makedirs(real, mode=0o700, exist_ok=True)
    key_path = os.path.join(real, KEY_FILE_NAME)
    try:
        fd = os.open(key_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
        with os.fdopen(fd, "w") as f:  # first start: a new random key of 32 bytes
            f.write(secrets.token_hex(32) + "\n")
            f.flush()
            os.fsync(f.fileno())
        fsync_dir(real)
        if announce:
            print(f"New key written to {key_path} (mode 600). Copy it to the phone from there.", flush=True)
    except FileExistsError:
        if announce:
            print(f"Key file: {key_path}", flush=True)
    fd = os.open(key_path, os.O_RDONLY | os.O_NOFOLLOW)  # never through a symbolic link
    with os.fdopen(fd, "r") as f:
        info = os.fstat(f.fileno())
        if not stat.S_ISREG(info.st_mode) or stat.S_IMODE(info.st_mode) != 0o600:
            raise ValueError("the key file must be a regular file with mode 600")
        key = f.read().strip()
        full_fsync(f.fileno())  # a test of F_FULLFSYNC on this volume: no start without it
    if not HEX64.fullmatch(key):
        raise ValueError("the key file is damaged: delete it to make a new key")

    handler = type("BoundHandler", (Handler,), {"timeout": timeout})
    server = Server((address, port), handler)
    server.key = key
    server.store = Store(real, pendant_id)
    return server


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description="A receiver for the iPhone test day.")
    parser.add_argument("--address", required=True, help="a Tailscale IPv4 address (100.64.0.0/10)")
    parser.add_argument("--port", type=int, default=8765)
    parser.add_argument("--folder", required=True, help="a new folder outside ~/Library and outside the repository")
    parser.add_argument("--pendant-id", required=True)
    args = parser.parse_args(argv)
    try:
        server = make_server(args.address, args.port, args.folder, args.pendant_id, announce=True)
    except (ValueError, OSError) as error:
        print(f"error: {error}", file=sys.stderr)
        return 2
    print(f"Listening on {args.address}:{server.server_address[1]}. Stop with Ctrl-C.", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
