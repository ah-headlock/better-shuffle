"""Better Shuffle as a standalone Windows app (built into BetterShuffle.exe).

Opened normally it shows the app window: a page served only to this PC, in an
Edge window without the browser bars. Started as `BetterShuffle.exe run --log`
by Task Scheduler it reshuffles in the background and exits.

Everything it keeps is in %LOCALAPPDATA%\\BetterShuffle: the Client ID and
settings, the Spotify login, and the listening history."""

from __future__ import annotations

import contextlib
import http.server
import io
import json
import os
import secrets
import subprocess
import sys
import threading
import time
import urllib.parse
import urllib.request
import webbrowser
from pathlib import Path

import app_api
import better_shuffle as bs
from spotify_api import TokenStore, authorize

HERE = Path(getattr(sys, "_MEIPASS", Path(__file__).resolve().parent))
DATA = Path(os.environ.get("LOCALAPPDATA") or Path.home()) / "BetterShuffle"
CONFIG = DATA / "config.json"
LINKS = ("https://open.spotify.com/", "https://developer.spotify.com/")
LOGIN_MINUTES = 15


class App:
    def __init__(self):
        self.token = secrets.token_urlsafe(24)
        self.windows = 0
        self.jobs = 0
        self.last_seen = time.time() + 120      # give the window time to open
        self.lock = threading.Lock()
        self.login: threading.Event | None = None

    def connect(self) -> dict:
        """Spotify sign-in, in the person's normal browser."""
        self.cancel_login()
        stop = self.login = threading.Event()
        until = time.time() + LOGIN_MINUTES * 60
        try:
            cfg = bs.load_config(CONFIG)
            with contextlib.redirect_stdout(io.StringIO()):
                authorize(cfg["client_id"], cfg["redirect_uri"], TokenStore(DATA / "tokens.json"),
                          cancelled=lambda: stop.is_set() or time.time() > until)
        except (Exception, SystemExit) as e:
            return {"ok": False, "error": str(e), "cancelled": stop.is_set()}
        return app_api.call(CONFIG, "state", {})

    def cancel_login(self) -> None:
        if self.login:
            self.login.set()

    def handle(self, action: str, data: dict) -> dict:
        if action == "open":
            if data["url"].startswith(LINKS):
                webbrowser.open(data["url"])
            return {"ok": True}
        if action == "connect":
            return self.connect()
        if action == "cancel_connect":
            self.cancel_login()
            return {"ok": True}
        return app_api.call(CONFIG, action, data)

    def idle(self) -> bool:
        with self.lock:
            return not self.windows and not self.jobs and time.time() > self.last_seen + 6


def make_server(app: App) -> http.server.ThreadingHTTPServer:
    page = (HERE / "ui.html").read_text(encoding="utf-8").replace("__TOKEN__", app.token).encode()

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def allowed(self) -> bool:
            """Only this app's own window: right address and right token."""
            query = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
            given = self.headers.get("X-Token") or query.get("t", [""])[0]
            return (self.headers.get("Host") == f"127.0.0.1:{self.server.server_port}"
                    and secrets.compare_digest(given.encode(), app.token.encode()))

        def send(self, code: int, body: bytes, kind: str) -> None:
            self.send_response(code)
            self.send_header("Content-Type", kind)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("Referrer-Policy", "no-referrer")
            self.send_header("X-Frame-Options", "DENY")
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):  # noqa: N802
            path = urllib.parse.urlparse(self.path).path
            if path == "/favicon.ico":
                self.send(200, (HERE / "app.ico").read_bytes(), "image/x-icon")
            elif not self.allowed():
                self.send(403, b"Open Better Shuffle from its own icon.", "text/plain")
            elif path == "/":
                self.send(200, page, "text/html; charset=utf-8")
            elif path == "/ping":
                self.send(200, b"better-shuffle", "text/plain")
            elif path == "/alive":
                self.stay_open()
            else:
                self.send(404, b"", "text/plain")

        def stay_open(self) -> None:
            """Held by the window for as long as it's open, so the app knows when to quit."""
            with app.lock:
                app.windows += 1
            try:
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.end_headers()
                while True:
                    self.wfile.write(b": still here\n\n")
                    self.wfile.flush()
                    time.sleep(2)
            except OSError:
                pass
            finally:
                with app.lock:
                    app.windows -= 1
                    app.last_seen = time.time()

        def do_POST(self):  # noqa: N802
            if not self.allowed() or not self.path.startswith("/api/"):
                self.send(403, b"{}", "application/json")
                return
            with app.lock:
                app.jobs += 1
            try:
                raw = self.rfile.read(int(self.headers.get("Content-Length") or 0))
                out = app.handle(self.path[5:], json.loads(raw or b"{}"))
            except Exception as e:  # shown in the window
                out = {"ok": False, "error": str(e) or type(e).__name__}
            finally:
                with app.lock:
                    app.jobs -= 1
                    app.last_seen = max(app.last_seen, time.time())
            with contextlib.suppress(OSError):
                self.send(200, json.dumps(out).encode(), "application/json")

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    server.daemon_threads = True
    return server


# --------------------------------------------------------------------------- window

def browser() -> Path | None:
    """Edge comes with Windows 10 and 11. Chrome works the same way."""
    for var in ("ProgramFiles(x86)", "ProgramFiles", "LOCALAPPDATA"):
        for tail in (r"Microsoft\Edge\Application\msedge.exe", r"Google\Chrome\Application\chrome.exe"):
            if os.environ.get(var) and (p := Path(os.environ[var]) / tail).exists():
                return p
    return None


def open_window(url: str) -> None:
    if getattr(sys, "frozen", False) and sys.platform == "win32":
        import ctypes
        ctypes.windll.kernel32.SetDllDirectoryW(None)   # so the browser loads its own files, not ours
    exe = browser()
    if exe:
        subprocess.Popen([str(exe), f"--app={url}", "--window-size=1060,900", "--no-first-run",
                          "--no-default-browser-check", f"--user-data-dir={DATA / 'window'}"])
    else:
        webbrowser.open(url)


def already_open() -> str | None:
    try:
        url = json.loads((DATA / "app.json").read_text())["url"]
        with urllib.request.urlopen(url.replace("/?", "/ping?"), timeout=2) as r:
            return url if r.read() == b"better-shuffle" else None
    except (OSError, ValueError, KeyError):
        return None


def fix_schedule() -> None:
    """If the app was moved, or replaces the script version, point the
    automatic run at this copy of it."""
    if not getattr(sys, "frozen", False):
        return
    with contextlib.suppress(Exception, SystemExit):
        minutes = bs.scheduled_minutes()
        if minutes:
            with contextlib.redirect_stdout(io.StringIO()):
                bs.schedule(CONFIG, minutes)


def show() -> None:
    url = already_open()
    if url:
        open_window(url)
        return
    app = App()
    server = make_server(app)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    url = f"http://127.0.0.1:{server.server_port}/?t={app.token}"
    note = DATA / "app.json"
    note.write_text(json.dumps({"url": url}))
    threading.Thread(target=fix_schedule, daemon=True).start()
    open_window(url)
    while not app.idle():
        time.sleep(1)
    note.unlink(missing_ok=True)


def selftest() -> None:
    """Used by build.bat: does the packaged app have everything it needs?"""
    import sqlite3
    import ssl
    ssl.create_default_context()
    sqlite3.connect(":memory:").close()
    app = App()
    server = make_server(app)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    base = f"http://127.0.0.1:{server.server_port}"
    with urllib.request.urlopen(f"{base}/?t={app.token}", timeout=10) as r:
        assert b"Better Shuffle" in r.read()
    with urllib.request.urlopen(f"{base}/favicon.ico", timeout=10) as r:
        assert r.read()
    req = urllib.request.Request(f"{base}/api/state", b"{}", {"X-Token": app.token})
    with urllib.request.urlopen(req, timeout=30) as r:
        assert json.loads(r.read())["ok"]


def main() -> None:
    DATA.mkdir(parents=True, exist_ok=True)
    args = sys.argv[1:]
    if args == ["selftest"]:
        selftest()
    elif args:
        bs.main(["--config", str(CONFIG), *args])
    else:
        try:
            show()
        except Exception as e:
            if sys.platform != "win32":
                raise
            import ctypes
            ctypes.windll.user32.MessageBoxW(None, f"Better Shuffle couldn't start.\n\n{e}", "Better Shuffle", 0x10)
            sys.exit(1)


if __name__ == "__main__":
    main()
