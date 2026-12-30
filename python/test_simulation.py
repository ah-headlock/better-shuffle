"""Offline tests: a fake Spotify plus simulated car drives.
Run:  python -m unittest test_simulation -v"""

import dataclasses
import random
import tempfile
import unittest
from collections import Counter
from datetime import datetime, timedelta, timezone
from pathlib import Path

import better_shuffle as bs
from shuffle_engine import Track, TrackMatcher, space_out
from state import State


def make_library(rng):
    tracks = []
    # One dominant artist: 40 tracks over 4 albums.
    for i in range(40):
        tracks.append(Track(f"spotify:track:big{i}", f"Big {i}", ("big",), ("Big Artist",), f"bigalb{i % 4}",
                            datetime(2024, 1, 1, tzinfo=timezone.utc)))
    # 32 other artists with 5 tracks each, 2 albums each.
    for a in range(32):
        for i in range(5):
            tracks.append(Track(f"spotify:track:a{a}t{i}", f"Song {a}-{i}", (f"art{a}",), (f"Artist {a}",),
                                f"alb{a}-{i % 2}", datetime(2024, 6, 1, tzinfo=timezone.utc)))
    rng.shuffle(tracks)
    return tracks


class FakeSpotify:
    def __init__(self, tracks):
        self.source = list(tracks)
        self.playlists = {}
        self.deleted = set()
        self.log = []          # recently played, oldest first
        self.paused_on = None  # (context, track) after a drive ends

    def playlist(self, pid):
        if pid == "SRC":
            return {"id": "SRC", "uri": "spotify:playlist:SRC", "name": "Car Mix"}
        if pid not in self.playlists:
            raise bs.SpotifyError(404, "nope")
        return {"id": pid, "uri": f"spotify:playlist:{pid}", "name": pid}

    def playlist_in_library(self, pid):
        return pid in self.playlists and pid not in self.deleted

    def delete_playlist(self, uri):
        self.deleted.add(uri.split(":")[-1])

    def playlist_tracks(self, pid):
        return list(self.source)

    def create_playlist(self, name, desc):
        pid = f"T{len(self.playlists)}"
        self.playlists[pid] = []
        return {"id": pid, "uri": f"spotify:playlist:{pid}"}

    def set_description(self, pid, desc):
        self.last_desc = desc

    def replace_tracks(self, pid, uris):
        self.playlists[pid] = list(uris)

    def recently_played(self):
        return self.log[-50:]

    def playback_state(self):
        if not self.paused_on:
            return None
        ctx, t = self.paused_on
        return {"is_playing": False, "context": {"uri": ctx}, "item": {"uri": t}}


class SimulationTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.rng = random.Random(42)
        self.lib = make_library(self.rng)
        self.by_uri = {t.uri: t for t in self.lib}
        self.hated = {t.uri for t in self.lib[:5]}
        self.sp = FakeSpotify(self.lib)
        self.state = State(Path(self.tmp.name) / "state.db")
        self.cfg = {**bs.DEFAULTS, "client_id": "x", "sources": [bs.Source({"source": "SRC"})]}
        self.swapped = set()  # songs Spotify logs under a different ID
        self.quiet = lambda *a, **k: None

    def tearDown(self):
        self.state.close()
        self.tmp.cleanup()

    def as_logged(self, uri: str) -> Track:
        t = self.by_uri[uri]
        return dataclasses.replace(t, uri=uri + "-alt") if uri in self.swapped else t

    def drive(self, start: datetime, n_tracks: int):
        """Resume the shuffled playlist from the top, as the car does."""
        s = self.state.source("playlist:SRC")
        order = self.sp.playlists[s["target_id"]]
        t, heard = start, []
        for uri in order:
            if len(heard) >= n_tracks:
                break
            if uri in self.hated:
                t += timedelta(seconds=8)     # skipped: Spotify doesn't log it
                continue
            t += timedelta(minutes=3, seconds=30)
            self.sp.log.append({"track": self.as_logged(uri), "played_at": t, "context_uri": s["target_uri"]})
            heard.append(uri)
        self.sp.paused_on = (s["target_uri"], heard[-1])
        return heard, t

    def test_weeks_of_driving_with_swapped_ids(self):
        """Spotify logs some songs under another version's ID (over 1 in 5 in real use)."""
        self.swapped = {t.uri for t in self.lib if self.rng.random() < 0.25}
        self.test_weeks_of_driving()

    def test_weeks_of_driving(self):
        now = datetime(2026, 12, 1, 17, tzinfo=timezone.utc)
        bs.rebuild(self.sp, self.state, self.cfg, now=now, rng=self.rng, log=self.quiet)

        # Scored independently of the code: a "repeat" is hearing a song again
        # before every non-hated song has been heard once since the last full pass.
        everything = {t.uri for t in self.lib} - self.hated
        heard_this_pass: set[str] = set()
        passes, repeats, total_heard = 0, [], 0
        last_anchor = None

        for day in range(30):
            for hour in (8, 17):
                start = datetime(2026, 12, 2, hour, tzinfo=timezone.utc) + timedelta(days=day)
                heard, end = self.drive(start, 14)
                for i, uri in enumerate(heard):
                    if i == 0 and uri == last_anchor:
                        continue  # resuming the song you stopped on
                    total_heard += 1
                    if uri in heard_this_pass:
                        repeats.append((day, hour, uri))
                    heard_this_pass.add(uri)
                    if heard_this_pass >= everything:
                        passes += 1
                        heard_this_pass = set()
                last_anchor = heard[-1]
                # hourly job runs after the drive
                after = end + timedelta(minutes=45)
                bs.sync(self.sp, self.state, self.cfg, log=self.quiet)
                bs.rebuild(self.sp, self.state, self.cfg, now=after, rng=self.rng, log=self.quiet)

        stats = self.state.stats(TrackMatcher(self.lib))
        print(f"\n  songs heard over 30 days of commuting: {total_heard}")
        print(f"  full passes through the playlist: {passes}")
        print(f"  repeats before a pass was complete: {len(repeats)} {repeats[:5]}")
        repeats_within_cycle = len(repeats)
        cycles_completed = passes
        print(f"  skips logged on hated tracks: {[stats[u].skips for u in self.hated]}")
        self.assertEqual(repeats_within_cycle, 0)
        self.assertGreaterEqual(cycles_completed, 3)
        for u in self.hated:
            self.assertGreaterEqual(stats[u].skips, 3)

        # Hated tracks should now be buried at the end of the playlist.
        order = self.sp.playlists[self.state.source("playlist:SRC")["target_id"]]
        self.assertTrue(set(order[-5:]) == self.hated, "skipped tracks not buried at the end")
        # Skips must only ever hit the hated tracks.
        all_skipped = {u for (u,) in self.state.db.execute("SELECT DISTINCT uri FROM skips")}
        self.assertEqual(all_skipped, self.hated)

    def test_spacing(self):
        rng = random.Random(1)
        worst_artist, album_back_to_back, tail_share = 99, 0, []
        for _ in range(50):
            order = list(self.lib)
            rng.shuffle(order)
            out = space_out(order, artist_gap=4, album_gap=2)
            self.assertEqual(sorted(t.uri for t in out), sorted(t.uri for t in self.lib))
            last = {}
            for i, t in enumerate(out[:-5]):  # the last few leftovers can't always be spaced
                if t.primary_artist in last:
                    worst_artist = min(worst_artist, i - last[t.primary_artist] - 1)
                last[t.primary_artist] = i
            album_back_to_back += sum(a.album_id == b.album_id for a, b in zip(out, out[1:]))
            tail_share.append(sum(t.primary_artist == "big" for t in out[-40:]) / 40)
        print(f"\n  min tracks between same artist (excluding the final 5 of 200): {worst_artist}")
        print(f"  same-album back-to-back across 50 runs: {album_back_to_back}")
        print(f"  dominant artist share of the last 40 tracks: {max(tail_share):.0%} (it's 20% of the library)")
        self.assertGreaterEqual(worst_artist, 3)  # 4 normally, 3 for the 20%-of-library artist
        self.assertEqual(album_back_to_back, 0)
        self.assertLess(max(tail_share), 0.35)

    def test_pure_random_for_comparison(self):
        rng = random.Random(1)
        order = list(self.lib)
        rng.shuffle(order)
        close = sum(a.primary_artist == b.primary_artist for a, b in zip(order, order[1:]))
        print(f"\n  (plain random shuffle: {close} same-artist back-to-back pairs in one 200-track list)")

    # --- one listen at a time
    def start(self):
        self.now = datetime(2026, 12, 1, 8, tzinfo=timezone.utc)
        bs.rebuild(self.sp, self.state, self.cfg, now=self.now, rng=self.rng, log=self.quiet)
        s = self.state.source("playlist:SRC")
        self.target = s["target_uri"]
        return list(self.sp.playlists[s["target_id"]])

    def finish(self, uri, minutes):
        at = self.now + timedelta(minutes=minutes)
        self.sp.log.append({"track": self.as_logged(uri), "played_at": at, "context_uri": self.target})

    def sync(self, minutes):
        bs.sync(self.sp, self.state, self.cfg, now=self.now + timedelta(minutes=minutes), log=self.quiet)
        return sorted(u for (u,) in self.state.db.execute("SELECT uri FROM skips"))

    def test_skip_next_to_a_swapped_song(self):
        order = self.start()
        self.swapped = {order[2]}
        self.finish(order[0], 3)
        self.finish(order[2], 7)
        self.assertEqual(self.sync(10), [order[1]])
        self.assertEqual(self.state.consumed("playlist:SRC"), set(order[:3]))

    def test_skips_just_before_parking(self):
        order = self.start()
        self.finish(order[0], 3)
        self.sp.paused_on = (self.target, order[3])
        self.assertEqual(self.sync(60), sorted(order[1:3]))        # found on a later scheduled run
        self.assertEqual(self.sync(90), sorted(order[1:3]))        # and not counted twice
        self.finish(order[3], 95)
        self.assertEqual(self.sync(100), sorted(order[1:3]))

    def test_things_that_are_not_skips(self):
        order = self.start()
        self.finish(order[0], 3)
        self.finish(order[9], 7)                                   # picked a song
        self.finish(order[11], 90)                                 # a separate listen
        self.assertEqual(self.sync(95), [])

    def test_deleted_copy_is_recreated(self):
        self.start()
        self.sp.delete_playlist(self.target)
        bs.rebuild(self.sp, self.state, self.cfg, now=self.now + timedelta(hours=1), rng=self.rng, log=self.quiet)
        self.assertEqual(len(self.sp.playlists), 2)
        self.assertNotEqual(self.state.source("playlist:SRC")["target_uri"], self.target)

    def test_stop_can_delete_the_copy(self):
        self.start()
        bs.stop(self.sp, self.state, "playlist:SRC", delete_copy=True)
        self.assertEqual(self.sp.deleted, {self.target.split(":")[-1]})
        self.assertIsNone(self.state.source("playlist:SRC")["target_id"])

    def test_two_songs_with_the_same_title_are_uncertain(self):
        a = Track("a", "Beyoncé Song", ("x",), ("X",), "1")
        m = TrackMatcher([a, dataclasses.replace(a, uri="b"), dataclasses.replace(a, uri="c", name="Other")])
        other = dataclasses.replace(a, uri="z", name="beyonce song")
        self.assertEqual(m.match(other), "a")
        self.assertIsNone(m.certain(other))
        self.assertIsNone(m.match(dataclasses.replace(a, uri="z", artist_names=("Y",))))


if __name__ == "__main__":
    unittest.main()
