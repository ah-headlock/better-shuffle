"""Minimal Spotify Web API client (standard library only).

Uses the endpoint paths from Spotify's February 2026 changes:
/playlists/{id}/items (not /tracks) and POST /me/playlists.
Auth is Authorization Code with PKCE, so no client secret is needed."""

from __future__ import annotations

import base64
import hashlib
import http.server
import json
import os
import secrets
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import webbrowser
from datetime import datetime, timezone
from pathlib import Path

from shuffle_engine import Track

API = "https://api.spotify.com/v1"
AUTH_URL = "https://accounts.spotify.com/authorize"
TOKEN_URL = "https://accounts.spotify.com/api/token"
SCOPES = " ".join([
    "playlist-read-private",
    "playlist-read-collaborative",
    "playlist-modify-private",
    "playlist-modify-public",
    "user-library-read",
    "user-read-recently-played",
    "user-read-playback-state",
])


class SpotifyError(RuntimeError):
    def __init__(self, status: int, message: str):
        super().__init__(f"Spotify API {status}: {message}")
        self.status = status


def parse_ts(s: str | None) -> datetime | None:
    if not s:
        return None
    return datetime.fromisoformat(s.replace("Z", "+00:00")).astimezone(timezone.utc)


def track_from_json(obj: dict | None, added_at: str | None = None) -> Track | None:
    """Turn a Spotify track object into a Track. Skips local files, podcast
    episodes and unavailable tracks."""
    if not obj or obj.get("type", "track") != "track" or obj.get("is_local") or not obj.get("uri"):
        return None
    artists = obj.get("artists") or []
    album = obj.get("album") or {}
    return Track(
        uri=obj["uri"],
        name=obj.get("name") or "?",
        artist_ids=tuple(a.get("id") or a.get("name") or "?" for a in artists),
        artist_names=tuple(a.get("name") or "?" for a in artists),
        album_id=album.get("id") or album.get("name") or obj["uri"],
        added_at=parse_ts(added_at),
    )


def playlist_id_from(ref: str) -> str:
    """Accept a playlist ID, spotify:playlist:ID URI, or open.spotify.com link."""
    ref = ref.strip()
    if ref.startswith("spotify:playlist:"):
        return ref.split(":")[-1]
    if "open.spotify.com" in ref:
        path = urllib.parse.urlparse(ref).path.rstrip("/")
        return path.split("/")[-1]
    return ref


# --------------------------------------------------------------------------- auth

class TokenStore:
    def __init__(self, path: Path):
        self.path = path

    def load(self) -> dict | None:
        if self.path.exists():
            return json.loads(self.path.read_text(encoding="utf-8"))
        return None

    def save(self, data: dict) -> None:
        self.path.parent.mkdir(parents=True, exist_ok=True)
        self.path.write_text(json.dumps(data, indent=2), encoding="utf-8")
        try:
            os.chmod(self.path, 0o600)
        except OSError:
            pass


def _post_form(url: str, fields: dict) -> dict:
    data = urllib.parse.urlencode(fields).encode()
    req = urllib.request.Request(url, data=data, headers={"Content-Type": "application/x-www-form-urlencoded"})
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            return json.loads(r.read())
    except urllib.error.HTTPError as e:
        raise SpotifyError(e.code, e.read().decode(errors="replace")) from None


def authorize(client_id: str, redirect_uri: str, store: TokenStore, manual: bool = False,
              cancelled=lambda: False) -> None:
    """One-time login. Opens the browser, catches the redirect on 127.0.0.1,
    and saves a refresh token. With manual=True (headless box), prints the URL
    and asks you to paste back the address you were redirected to. `cancelled`
    is checked every second, so the app can give up waiting."""
    verifier = secrets.token_urlsafe(64)[:128]
    challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
    state = secrets.token_urlsafe(16)
    url = AUTH_URL + "?" + urllib.parse.urlencode({
        "client_id": client_id,
        "response_type": "code",
        "redirect_uri": redirect_uri,
        "code_challenge_method": "S256",
        "code_challenge": challenge,
        "scope": SCOPES,
        "state": state,
    })

    if manual:
        print("Open this URL in a browser, log in, then paste the full address\n"
              "you get sent to (it will fail to load, that's fine):\n\n" + url + "\n")
        returned = input("Redirected URL: ").strip()
        qs = urllib.parse.parse_qs(urllib.parse.urlparse(returned).query)
    else:
        parsed = urllib.parse.urlparse(redirect_uri)
        captured: dict = {}

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):  # noqa: N802
                captured.update(urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query))
                self.send_response(200)
                self.send_header("Content-Type", "text/html")
                self.end_headers()
                self.wfile.write(b"<title>Better Shuffle</title><body style='font:20px sans-serif;padding:40px'>"
                                 b"<h2>All done here</h2>You can close this tab and go back to Better Shuffle.")

            def log_message(self, *args):
                pass

        class Server(http.server.HTTPServer):
            allow_reuse_address = sys.platform != "win32"   # on Windows it would let two apps share the port

        try:
            server = Server((parsed.hostname, parsed.port or 80), Handler)
        except OSError:
            raise SystemExit(f"Another program is using port {parsed.port}, which the Spotify sign-in needs. "
                             "Close it, or restart the PC, then try again.") from None
        server.timeout = 1
        print("Opening Spotify login in your browser. If it doesn't open, visit:\n" + url)
        webbrowser.open(url)
        try:
            while "code" not in captured and "error" not in captured:
                server.handle_request()
                if cancelled():
                    raise SystemExit("Sign-in cancelled.")
        finally:
            server.server_close()
        qs = captured

    if "error" in qs:
        why = qs["error"][0]
        raise SystemExit("Spotify wasn't given permission. Try again and choose Agree." if why == "access_denied"
                         else f"Spotify refused authorisation: {why}")
    if qs.get("state", [""])[0] != state:
        raise SystemExit("State mismatch in the redirect; try again.")

    tok = _post_form(TOKEN_URL, {
        "grant_type": "authorization_code",
        "code": qs["code"][0],
        "redirect_uri": redirect_uri,
        "client_id": client_id,
        "code_verifier": verifier,
    })
    tok["expires_at"] = time.time() + tok.get("expires_in", 3600) - 60
    store.save(tok)
    print("Authorised. Tokens saved to", store.path)


# --------------------------------------------------------------------------- client

class SpotifyClient:
    def __init__(self, client_id: str, store: TokenStore):
        self.client_id = client_id
        self.store = store
        self.tok = store.load()
        if not self.tok:
            raise SystemExit("Not authorised yet. Run:  python better_shuffle.py auth")

    def _access_token(self) -> str:
        if time.time() >= self.tok.get("expires_at", 0):
            self._refresh()
        return self.tok["access_token"]

    def _refresh(self) -> None:
        try:
            new = _post_form(TOKEN_URL, {
                "grant_type": "refresh_token",
                "refresh_token": self.tok["refresh_token"],
                "client_id": self.client_id,
            })
        except SpotifyError as e:
            if e.status == 400:
                raise SystemExit("Spotify login has expired. Run:  python better_shuffle.py auth") from None
            raise
        self.tok["access_token"] = new["access_token"]
        if new.get("refresh_token"):  # PKCE refresh tokens rotate
            self.tok["refresh_token"] = new["refresh_token"]
        self.tok["expires_at"] = time.time() + new.get("expires_in", 3600) - 60
        self.store.save(self.tok)

    def request(self, method: str, path: str, params: dict | None = None, body=None, _retries: int = 4):
        url = path if path.startswith("http") else API + path
        if params:
            url += ("&" if "?" in url else "?") + urllib.parse.urlencode(params)
        data = json.dumps(body).encode() if body is not None else None
        req = urllib.request.Request(url, data=data, method=method, headers={
            "Authorization": f"Bearer {self._access_token()}",
            "Content-Type": "application/json",
        })
        try:
            with urllib.request.urlopen(req, timeout=30) as r:
                raw = r.read()
                return json.loads(raw) if raw else None
        except urllib.error.HTTPError as e:
            msg = e.read().decode(errors="replace")
            if _retries > 0 and e.code == 401:
                self._refresh()
                return self.request(method, path, params, body, _retries - 1)
            if _retries > 0 and e.code == 429:
                time.sleep(min(int(e.headers.get("Retry-After", "5")), 60) + 1)
                return self.request(method, path, params, body, _retries - 1)
            if _retries > 0 and e.code >= 500:
                time.sleep(3)
                return self.request(method, path, params, body, _retries - 1)
            try:
                msg = json.loads(msg)["error"]["message"]
            except (ValueError, KeyError, TypeError):
                pass
            raise SpotifyError(e.code, msg) from None

    def _paged(self, path: str, params: dict | None = None):
        page = self.request("GET", path, params)
        while page:
            yield from page.get("items") or []
            nxt = page.get("next")
            page = self.request("GET", nxt) if nxt else None

    # --- reads
    def me(self) -> dict:
        return self.request("GET", "/me")

    def my_playlists(self):
        return self._paged("/me/playlists", {"limit": 50})

    def playlist(self, pid: str) -> dict:
        return self.request("GET", f"/playlists/{pid}", {"fields": "id,uri,name,owner(id),snapshot_id"})

    def playlist_in_library(self, pid: str) -> bool:
        """False if you've deleted the playlist. Spotify only takes a deleted
        playlist out of your library, so asking for the playlist itself would
        still find it."""
        try:
            res = self.request("GET", "/me/library/contains", {"uris": f"spotify:playlist:{pid}"})
            if isinstance(res, list) and res:
                return bool(res[0])
        except SpotifyError:
            pass
        try:
            self.playlist(pid)
            return True
        except SpotifyError as e:
            if e.status == 404:
                return False
            raise

    def playlist_tracks(self, pid: str) -> list[Track]:
        out = []
        for entry in self._paged(f"/playlists/{pid}/items", {"limit": 50}):
            obj = entry.get("item") or entry.get("track")  # field renamed in 2026
            t = track_from_json(obj, entry.get("added_at"))
            if t:
                out.append(t)
        return out

    def liked_tracks(self) -> list[Track]:
        out = []
        for entry in self._paged("/me/tracks", {"limit": 50}):
            t = track_from_json(entry.get("track") or entry.get("item"), entry.get("added_at"))
            if t:
                out.append(t)
        return out

    def recently_played(self) -> list[dict]:
        """Last 50 plays. Each: {'track': Track, 'played_at': datetime, 'context_uri': str|None}.
        In practice only songs played to the end show up here."""
        res = self.request("GET", "/me/player/recently-played", {"limit": 50}) or {}
        out = []
        for it in res.get("items") or []:
            t = track_from_json(it.get("track") or it.get("item"))
            if t:
                out.append({
                    "track": t,
                    "played_at": parse_ts(it["played_at"]),
                    "context_uri": (it.get("context") or {}).get("uri"),
                })
        return out

    def playback_state(self) -> dict | None:
        return self.request("GET", "/me/player")

    # --- writes
    def create_playlist(self, name: str, description: str) -> dict:
        return self.request("POST", "/me/playlists", body={
            "name": name, "public": False, "description": description,
        })

    def set_description(self, pid: str, description: str) -> None:
        self.request("PUT", f"/playlists/{pid}", body={"description": description})

    def delete_playlist(self, uri: str) -> None:
        """Deletes a playlist the way the Spotify app does: out of the library."""
        try:
            self.request("DELETE", "/me/library", {"uris": uri})
        except SpotifyError as e:
            if e.status != 404:  # already gone
                raise

    def replace_tracks(self, pid: str, uris: list[str]) -> None:
        first, rest = uris[:100], uris[100:]
        self.request("PUT", f"/playlists/{pid}/items", body={"uris": first})
        for i in range(0, len(rest), 100):
            self.request("POST", f"/playlists/{pid}/items", body={"uris": rest[i:i + 100]})
