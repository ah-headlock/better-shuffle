"""The commands behind the Better Shuffle app. Each call prints one line of JSON:
{"ok": true, ...} or {"ok": false, "error": "..."}. Input is base64 JSON, so
playlist names with quotes or accents survive the command line."""

from __future__ import annotations

import base64
import contextlib
import io
import json
import re
import urllib.error
from datetime import datetime
from pathlib import Path

import better_shuffle as bs
from spotify_api import SpotifyClient, SpotifyError, TokenStore
from state import State

SETTINGS = {  # name: (lowest, highest)
    "artist_gap": (0, 20), "album_gap": (0, 20), "max_tracks": (50, 5000),
    "bury_after_net_skips": (0, 20), "quiet_minutes": (0, 240),
}


def read_config(path: Path) -> dict:
    return json.loads(path.read_text(encoding="utf-8-sig")) if path.exists() else {"playlists": []}


def write_config(path: Path, raw: dict) -> None:
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(raw, indent=2, ensure_ascii=False), encoding="utf-8")
    tmp.replace(path)


def has_client_id(raw: dict) -> bool:
    return bool(raw.get("client_id")) and "PASTE" not in raw["client_id"]


def sources(raw: dict) -> list[tuple[dict, bs.Source]]:
    return [(p, bs.Source(p)) for p in raw.get("playlists", []) if "REPLACE_ME" not in p["source"]]


def last_run(log: Path) -> dict | None:
    if not log.exists():
        return None
    blocks = log.read_text(encoding="utf-8", errors="replace")[-20_000:].split("--- ")
    when, _, body = blocks[-1].partition("\n")
    return {"when": when.strip(), "lines": [x for x in body.splitlines() if x.strip()][-12:]}


class Api:
    def __init__(self, config: Path):
        self.config = config
        self.dir = bs.data_dir_for(config)
        self.raw = read_config(config)
        self.db = State(self.dir / "state.db")

    def client(self) -> SpotifyClient:
        return SpotifyClient(bs.load_config(self.config)["client_id"], TokenStore(self.dir / "tokens.json"))

    def state(self, _=None) -> dict:
        return {
            "client_id": has_client_id(self.raw),
            "connected": (self.dir / "tokens.json").exists(),
            "every": bs.scheduled_minutes(),
            "settings": {k: self.raw.get(k, bs.DEFAULTS[k]) for k in SETTINGS},
            "playlists": [{
                "key": s.key, "copy_name": p.get("target_name"),
                "summary": self.db.summary(s.key),
            } for p, s in sources(self.raw)],
            "last": last_run(self.dir / "shuffle.log"),
        }

    def set_client(self, data: dict) -> dict:
        cid = data["client_id"].strip()
        if not re.fullmatch(r"[0-9a-fA-F]{32}", cid):
            raise SystemExit("That doesn't look like a Client ID. It's 32 letters and numbers.")
        if cid != self.raw.get("client_id"):   # a login belongs to one Client ID
            (self.dir / "tokens.json").unlink(missing_ok=True)
        self.raw["client_id"] = cid
        write_config(self.config, self.raw)
        return self.state()

    def set_settings(self, data: dict) -> dict:
        for k, v in data.items():
            low, high = SETTINGS[k]
            self.raw[k] = max(low, min(high, int(v)))
        write_config(self.config, self.raw)
        return self.state()

    def run(self, data: dict) -> dict:
        lines: list[str] = []
        try:
            with bs.only_one(self.dir):
                bs.run(self.client(), self.db, bs.load_config(self.config), force=data.get("force", False),
                       only=data.get("only"), log=lambda m: lines.append(str(m)))
        except (SpotifyError, urllib.error.URLError, TimeoutError, ConnectionError, SystemExit) as e:
            lines.append(f"Error: {e}")
            raise
        finally:
            with open(self.dir / "shuffle.log", "a", encoding="utf-8") as f:
                f.write(f"--- {datetime.now():%Y-%m-%d %H:%M}\n" + "\n".join(lines) + "\n")
        return self.state()

    def playlists(self, _=None) -> dict:
        client = self.client()
        me = client.me()["id"]
        added = {s.key for _, s in sources(self.raw)}
        copies = {self.db.source(k)["target_id"] for k in added}
        out = [{"source": "liked", "name": "Liked Songs", "mine": True, "added": "liked" in added}]
        for p in client.my_playlists():
            if p and p["id"] not in copies:
                out.append({"source": p["external_urls"]["spotify"], "name": p["name"],
                            "mine": (p.get("owner") or {}).get("id") == me or bool(p.get("collaborative")),
                            "added": f"playlist:{p['id']}" in added})
        return {"playlists": out}

    def add(self, data: dict) -> dict:
        key = bs.Source(data).key
        if key not in {s.key for _, s in sources(self.raw)}:
            self.raw["playlists"] = [p for p, _ in sources(self.raw)] + [
                {"source": data["source"], "target_name": f"{data['name']} (Better Shuffle)"}]
            write_config(self.config, self.raw)
        return self.run({"force": True, "only": key})

    def stop(self, data: dict) -> dict:
        with bs.only_one(self.dir), contextlib.redirect_stdout(io.StringIO()):
            bs.stop(self.client() if data["delete_copy"] else None, self.db, data["key"], data["delete_copy"])
            self.raw["playlists"] = [p for p, s in sources(self.raw) if s.key != data["key"]]
            write_config(self.config, self.raw)
        return self.state()

    def new_round(self, data: dict) -> dict:
        self.db.new_cycle(data["key"])
        return self.run({"force": True, "only": data["key"]})

    def schedule(self, data: dict) -> dict:
        with contextlib.redirect_stdout(io.StringIO()):
            if data["every"]:
                bs.schedule(self.config, int(data["every"]))
            else:
                bs.unschedule()
        return self.state()


ACTIONS = ("state", "set_client", "set_settings", "run", "playlists", "add", "stop", "new_round", "schedule")


def call(config: Path, action: str, data: dict) -> dict:
    api = None
    try:
        if action not in ACTIONS:
            raise SystemExit(f"Unknown action {action}")
        api = Api(config)
        out = {"ok": True, **getattr(api, action)(data)}
    except (urllib.error.URLError, TimeoutError, ConnectionError) as e:
        out = {"ok": False, "error": f"Couldn't reach Spotify. Check your internet connection. ({e})"}
    except (Exception, SystemExit) as e:  # the app shows whatever went wrong
        out = {"ok": False, "error": str(e) or type(e).__name__}
    finally:
        if api:
            api.db.close()
    return out


def main(config: Path, action: str, payload: str) -> None:
    print(json.dumps(call(config, action, json.loads(base64.b64decode(payload)) if payload else {})))
