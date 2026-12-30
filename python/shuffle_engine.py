"""Pure shuffle logic: weighting and spacing. No Spotify or database code here,
so it can be tested on its own."""

from __future__ import annotations

import math
import random
import unicodedata
from collections import Counter
from dataclasses import dataclass
from datetime import datetime


@dataclass(frozen=True)
class Track:
    uri: str
    name: str
    artist_ids: tuple[str, ...]
    artist_names: tuple[str, ...]
    album_id: str
    added_at: datetime | None = None

    @property
    def primary_artist(self) -> str:
        return self.artist_ids[0] if self.artist_ids else f"unknown:{self.uri}"

    def label(self) -> str:
        artists = ", ".join(self.artist_names) or "?"
        return f"{artists} - {self.name}"


class TrackMatcher:
    """Matches a song from Spotify's history to the playlist's version of it.
    Spotify can log a different ID for the same recording than the one in the
    playlist, so fall back to title + main artist when the ID isn't there."""

    def __init__(self, pool: list[Track]):
        self.uris: set[str] = set()
        self._by_key: dict[tuple, list[str]] = {}
        for t in pool:
            if t.uri not in self.uris:
                self.uris.add(t.uri)
                self._by_key.setdefault(self._key(t), []).append(t.uri)

    @staticmethod
    def _key(t: Track) -> tuple:
        def fold(s: str) -> str:
            s = unicodedata.normalize("NFKD", s)
            return "".join(c for c in s if not unicodedata.combining(c)).casefold().strip()
        return fold(t.name), fold(t.artist_names[0] if t.artist_names else "")

    def match(self, t: Track) -> str | None:
        if t.uri in self.uris:
            return t.uri
        found = self._by_key.get(self._key(t))
        return found[0] if found else None

    def certain(self, t: Track) -> str | None:
        """Like match, but None if several songs share the title and artist."""
        if t.uri in self.uris:
            return t.uri
        found = self._by_key.get(self._key(t)) or []
        return found[0] if len(found) == 1 else None


@dataclass
class TrackStats:
    last_played: datetime | None = None
    plays: int = 0
    skips: int = 0

    @property
    def net_skips(self) -> float:
        # A full listen cancels out half a skip, so a track you skipped once
        # but have played through plenty of times isn't punished forever.
        return max(0.0, self.skips - 0.5 * self.plays)


@dataclass
class WeightConfig:
    staleness_boost: float = 1.0   # up to (1 + boost)x for tracks not heard in ~6 months
    staleness_days: int = 180
    fresh_boost: float = 3.0       # multiplier for tracks recently added to the source
    fresh_days: int = 30
    skip_penalty: float = 0.7      # how hard each net skip pushes a track back


def compute_weight(track: Track, stats: TrackStats, now: datetime, cfg: WeightConfig) -> float:
    w = 1.0

    # Staleness: how long since you last heard it. Never heard (as far as our
    # history goes) counts as fully stale.
    if stats.last_played is not None:
        days = max(0.0, (now - stats.last_played).total_seconds() / 86400)
    else:
        days = cfg.staleness_days
    w *= 1.0 + cfg.staleness_boost * min(days, cfg.staleness_days) / cfg.staleness_days

    # Freshly added to the playlist.
    if track.added_at is not None and (now - track.added_at).days <= cfg.fresh_days:
        w *= cfg.fresh_boost

    # Skips.
    w /= 1.0 + cfg.skip_penalty * stats.net_skips
    return max(w, 1e-6)


def weighted_order(tracks: list[Track], weights: dict[str, float], rng: random.Random) -> list[Track]:
    """Weighted random permutation (Efraimidis-Spirakis). Heavier tracks tend
    to land earlier, but every order is still possible."""
    keyed = []
    for t in tracks:
        u = rng.random() or 1e-12
        keyed.append((math.log(u) / weights.get(t.uri, 1.0), t))
    keyed.sort(key=lambda kv: kv[0], reverse=True)
    return [t for _, t in keyed]


def _gaps(tracks: list[Track], wanted: int, key, slack: float = 0.85) -> dict[str, int]:
    """Per-artist (or per-album) gap. An artist that makes up a big share of
    the list gets a smaller gap so the rule stays achievable; everyone else
    gets the full gap. `slack` leaves room so the big artist isn't forced
    into a rigid every-Nth-track pattern."""
    n = len(tracks)
    out = {}
    for k, c in Counter(key(t) for t in tracks).items():
        if c <= 1 or wanted <= 0:
            out[k] = wanted
        else:
            out[k] = max(0, min(wanted, int((n * slack - 1) / (c - 1)) - 1))
    return out


def space_out(
    ordered: list[Track],
    artist_gap: int = 4,
    album_gap: int = 2,
    seed_recent: list[Track] | None = None,
    lookahead: int = 250,
) -> list[Track]:
    """Re-sequence a (weighted) order so the same artist doesn't come up again
    within `artist_gap` tracks and the same album within `album_gap` tracks.
    Stays as close to the input order as the rules allow.

    seed_recent: tracks heard just before this list starts (so the first song
    isn't by the artist you just listened to)."""
    a_gaps = _gaps(ordered, artist_gap, lambda t: t.primary_artist)
    b_gaps = _gaps(ordered, album_gap, lambda t: t.album_id)

    remaining = list(ordered)
    result: list[Track] = []
    left_by_artist = Counter(t.primary_artist for t in remaining)

    # Position each artist/album was last heard at (seed tracks count as
    # negative positions, i.e. just before the list starts).
    last_artist: dict[str, int] = {}
    last_album: dict[str, int] = {}
    seed = list(seed_recent or [])
    for i, t in enumerate(seed):
        pos = i - len(seed)
        for a in t.artist_ids:
            last_artist[a] = pos
        last_album[t.album_id] = pos

    def since(d: dict[str, int], k: str) -> int:
        """How many tracks have played since k was last heard."""
        return len(result) - d[k] - 1 if k in d else 10**9

    def artist_ok(t: Track) -> bool:
        return all(since(last_artist, a) >= a_gaps.get(a, artist_gap) for a in t.artist_ids)

    def album_ok(t: Track) -> bool:
        return since(last_album, t.album_id) >= b_gaps.get(t.album_id, album_gap)

    def last_seen_distance(t: Track) -> int:
        return min(since(last_artist, a) for a in t.artist_ids) if t.artist_ids else 10**9

    while remaining:
        window = remaining[:lookahead]
        pick = None

        # Urgency: if an artist has so many tracks left that they can only fit
        # with their gap if we place one now, place one now. Stops a dominant
        # artist from piling up at the end of the list.
        if artist_gap:
            n_left = len(remaining)
            urgent = {a for a, c in left_by_artist.items()
                      if c and (c - 1) * (a_gaps.get(a, artist_gap) + 1) + 1 >= n_left}
            if urgent:
                for i, t in enumerate(remaining):
                    if t.primary_artist in urgent and artist_ok(t) and album_ok(t):
                        pick = i
                        break

        if pick is None:
            pick = next((i for i, t in enumerate(window) if artist_ok(t) and album_ok(t)), None)
        if pick is None:
            pick = next((i for i, t in enumerate(window) if artist_ok(t)), None)
        if pick is None:
            # Nothing satisfies the rules: take whichever artist we've gone
            # longest without hearing.
            pick = max(range(len(window)), key=lambda i: last_seen_distance(window[i]))

        t = remaining.pop(pick)
        left_by_artist[t.primary_artist] -= 1
        pos = len(result)
        for a in t.artist_ids:
            last_artist[a] = pos
        last_album[t.album_id] = pos
        result.append(t)

    return result


def build_order(
    unplayed: list[Track],
    played: list[Track],
    buried: list[Track],
    stats: dict[str, TrackStats],
    now: datetime,
    weight_cfg: WeightConfig,
    artist_gap: int,
    album_gap: int,
    rng: random.Random,
    seed_recent: list[Track] | None = None,
) -> list[Track]:
    """Full playlist order: tracks not yet heard this cycle first, then the
    ones already heard (so the playlist never runs dry), then tracks you keep
    skipping at the very end."""
    weights = {
        t.uri: compute_weight(t, stats.get(t.uri, TrackStats()), now, weight_cfg)
        for t in unplayed + played + buried
    }
    out: list[Track] = []
    for section in (unplayed, played, buried):
        if not section:
            continue
        seed = (list(seed_recent or []) + out)[-max(artist_gap, album_gap, 1):]
        out += space_out(weighted_order(section, weights, rng), artist_gap, album_gap, seed)
    return out
