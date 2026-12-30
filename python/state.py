"""SQLite state: play history, inferred skips, per-playlist cycle progress,
and the order of each shuffled playlist as it was written."""

from __future__ import annotations

import json
import sqlite3
from datetime import datetime, timedelta, timezone
from pathlib import Path

from shuffle_engine import Track, TrackMatcher, TrackStats


def ts(dt: datetime) -> str:
    """Sortable UTC timestamp string."""
    return dt.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")


def from_ts(s: str) -> datetime:
    return datetime.strptime(s, "%Y-%m-%dT%H:%M:%S.%fZ").replace(tzinfo=timezone.utc)


SCHEMA = """
CREATE TABLE IF NOT EXISTS plays (
    uri TEXT NOT NULL,
    played_at TEXT NOT NULL,
    context_uri TEXT,
    name TEXT,
    artist_ids TEXT,
    artist_names TEXT,
    album_id TEXT,
    PRIMARY KEY (uri, played_at)
);
CREATE TABLE IF NOT EXISTS skips (
    uri TEXT NOT NULL,
    source_key TEXT NOT NULL,
    inferred_from TEXT NOT NULL,      -- played_at of the song before the skip
    PRIMARY KEY (uri, source_key, inferred_from)
);
CREATE TABLE IF NOT EXISTS sources (
    source_key TEXT PRIMARY KEY,
    target_id TEXT,
    target_uri TEXT,
    cycle INTEGER NOT NULL DEFAULT 1
);
CREATE TABLE IF NOT EXISTS consumed (
    source_key TEXT NOT NULL,
    uri TEXT NOT NULL,
    how TEXT NOT NULL,                -- 'played' or 'skipped'
    at TEXT NOT NULL,
    PRIMARY KEY (source_key, uri)
);
CREATE TABLE IF NOT EXISTS builds (
    source_key TEXT NOT NULL,
    built_at TEXT NOT NULL,
    uris TEXT NOT NULL,               -- JSON list, in playlist order
    pool_sig TEXT,                    -- fingerprint of the source playlist at build time
    PRIMARY KEY (source_key, built_at)
);
CREATE TABLE IF NOT EXISTS summaries (
    source_key TEXT PRIMARY KEY,
    data TEXT NOT NULL                -- JSON, what the app shows
);
"""


TRACK_COLS = "uri, name, artist_ids, artist_names, album_id"


def _track(row) -> Track:
    uri, name, ids, names, album = row
    return Track(uri, name, tuple(json.loads(ids)), tuple(json.loads(names)), album)


class State:
    def __init__(self, path: Path):
        self.db = sqlite3.connect(path, timeout=30)
        self.db.executescript(SCHEMA)

    def close(self):
        self.db.commit()
        self.db.close()

    # --- plays
    def add_plays(self, plays: list[dict]) -> list[dict]:
        """Insert plays; return only the ones we hadn't seen before."""
        new = []
        for p in plays:
            t: Track = p["track"]
            cur = self.db.execute(
                "INSERT OR IGNORE INTO plays VALUES (?,?,?,?,?,?,?)",
                (t.uri, ts(p["played_at"]), p.get("context_uri"), t.name,
                 json.dumps(t.artist_ids), json.dumps(t.artist_names), t.album_id),
            )
            if cur.rowcount:
                new.append(p)
        self.db.commit()
        return new

    def plays_in_context(self, context_uri: str, since: datetime) -> list[tuple[Track, datetime]]:
        rows = self.db.execute(
            f"SELECT {TRACK_COLS}, played_at FROM plays WHERE context_uri=? AND played_at>=? ORDER BY played_at",
            (context_uri, ts(since)),
        ).fetchall()
        return [(_track(r[:5]), from_ts(r[5])) for r in rows]

    def recent_tracks(self, n: int) -> list[Track]:
        rows = self.db.execute(f"SELECT {TRACK_COLS} FROM plays ORDER BY played_at DESC LIMIT ?", (n,)).fetchall()
        return [_track(r) for r in reversed(rows)]

    def stats(self, matcher: TrackMatcher) -> dict[str, TrackStats]:
        """Lifetime stats for each song in a playlist, counting plays logged
        under another version's ID."""
        out = {u: TrackStats() for u in matcher.uris}
        rows = self.db.execute(f"SELECT {TRACK_COLS}, MAX(played_at), COUNT(*) FROM plays GROUP BY uri")
        for r in rows:
            uri = matcher.match(_track(r[:5]))
            if uri:
                st, last = out[uri], from_ts(r[5])
                st.last_played = max(last, st.last_played) if st.last_played else last
                st.plays += r[6]
        for u, n in self.db.execute("SELECT uri, COUNT(*) FROM skips GROUP BY uri"):
            if u in out:
                out[u].skips = n
        return out

    # --- skips
    def add_skip(self, uri: str, source_key: str, inferred_from: datetime) -> bool:
        cur = self.db.execute("INSERT OR IGNORE INTO skips VALUES (?,?,?)", (uri, source_key, ts(inferred_from)))
        self.db.commit()
        return bool(cur.rowcount)

    # --- sources / cycles
    def source(self, key: str) -> dict:
        row = self.db.execute("SELECT target_id, target_uri, cycle FROM sources WHERE source_key=?", (key,)).fetchone()
        if not row:
            self.db.execute("INSERT INTO sources (source_key) VALUES (?)", (key,))
            self.db.commit()
            return {"target_id": None, "target_uri": None, "cycle": 1}
        return {"target_id": row[0], "target_uri": row[1], "cycle": row[2]}

    def set_target(self, key: str, target_id: str, target_uri: str) -> None:
        self.source(key)
        self.db.execute("UPDATE sources SET target_id=?, target_uri=? WHERE source_key=?", (target_id, target_uri, key))
        self.db.commit()

    def mark_consumed(self, key: str, uri: str, how: str, at: datetime) -> None:
        self.db.execute("INSERT OR IGNORE INTO consumed VALUES (?,?,?,?)", (key, uri, how, ts(at)))
        self.db.commit()

    def consumed(self, key: str) -> set[str]:
        return {u for (u,) in self.db.execute("SELECT uri FROM consumed WHERE source_key=?", (key,))}

    def plays_after(self, context_uris: list[str], after: datetime) -> list[tuple[Track, datetime]]:
        q = ",".join("?" * len(context_uris))
        rows = self.db.execute(
            f"SELECT {TRACK_COLS}, played_at FROM plays WHERE context_uri IN ({q}) AND played_at>? ORDER BY played_at",
            (*context_uris, ts(after)),
        ).fetchall()
        return [(_track(r[:5]), from_ts(r[5])) for r in rows]

    def forget(self, key: str) -> None:
        """Drop a playlist's progress. Lifetime plays and skips are kept."""
        for table in ("consumed", "builds", "sources", "summaries"):
            self.db.execute(f"DELETE FROM {table} WHERE source_key=?", (key,))
        self.db.commit()

    def new_cycle(self, key: str) -> int:
        self.db.execute("DELETE FROM consumed WHERE source_key=?", (key,))
        self.db.execute("UPDATE sources SET cycle=cycle+1 WHERE source_key=?", (key,))
        self.db.commit()
        return self.source(key)["cycle"]

    # --- summaries for the app
    def save_summary(self, key: str, data: dict) -> None:
        self.db.execute("INSERT OR REPLACE INTO summaries VALUES (?,?)", (key, json.dumps(data)))
        self.db.commit()

    def summary(self, key: str) -> dict | None:
        row = self.db.execute("SELECT data FROM summaries WHERE source_key=?", (key,)).fetchone()
        return json.loads(row[0]) if row else None

    # --- builds
    def latest_consumed_at(self, key: str) -> datetime | None:
        row = self.db.execute("SELECT MAX(at) FROM consumed WHERE source_key=?", (key,)).fetchone()
        return from_ts(row[0]) if row and row[0] else None

    def last_play_in_context(self, context_uri: str) -> tuple[Track, datetime] | None:
        row = self.db.execute(
            f"SELECT {TRACK_COLS}, played_at FROM plays WHERE context_uri=? ORDER BY played_at DESC LIMIT 1",
            (context_uri,),
        ).fetchone()
        return (_track(row[:5]), from_ts(row[5])) if row else None

    def last_build(self, key: str) -> dict | None:
        row = self.db.execute(
            "SELECT built_at, uris, pool_sig FROM builds WHERE source_key=? ORDER BY built_at DESC LIMIT 1", (key,)
        ).fetchone()
        if not row:
            return None
        return {"built_at": from_ts(row[0]), "uris": json.loads(row[1]), "pool_sig": row[2]}

    def record_build(self, key: str, built_at: datetime, uris: list[str], pool_sig: str = "") -> None:
        self.db.execute("INSERT OR REPLACE INTO builds VALUES (?,?,?,?)", (key, ts(built_at), json.dumps(uris), pool_sig))
        cutoff = ts(built_at - timedelta(days=21))
        self.db.execute("DELETE FROM builds WHERE source_key=? AND built_at<?", (key, cutoff))
        self.db.commit()

    def build_at(self, key: str, when: datetime) -> tuple[datetime, list[str]] | None:
        """The playlist order that was live at a given moment."""
        row = self.db.execute(
            "SELECT built_at, uris FROM builds WHERE source_key=? AND built_at<=? ORDER BY built_at DESC LIMIT 1",
            (key, ts(when)),
        ).fetchone()
        return (from_ts(row[0]), json.loads(row[1])) if row else None
