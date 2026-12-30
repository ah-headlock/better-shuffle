#!/usr/bin/env python3
"""Better Shuffle for Spotify.

Keeps a shuffled copy of each playlist you choose. Play the copy with
Spotify's shuffle OFF and you get:
  * no repeats until you've heard the whole playlist (remembered across drives)
  * the same artist kept apart, and no back-to-back tracks off one album
  * a lean toward tracks you haven't heard in a while and recent additions
  * tracks you keep skipping pushed back, and eventually to the end

Commands:
  auth        one-time Spotify login
  playlists   list your playlists and their links
  sync        read recent listening history and record plays and skips
  rebuild     rewrite the shuffled playlists
  run         sync then rebuild (this is what the schedule runs)
  status      show cycle progress and most-skipped tracks
  reset       start a fresh cycle for a playlist
  stop        stop shuffling a playlist, optionally deleting the copy
  schedule    run it automatically every 30 minutes (Windows)
  unschedule  stop running it automatically
"""

from __future__ import annotations

import argparse
import contextlib
import json
import os
import random
import re
import subprocess
import sys
import time
import urllib.error
from datetime import datetime, timedelta, timezone
from pathlib import Path

from shuffle_engine import Track, TrackMatcher, WeightConfig, build_order
from spotify_api import SpotifyClient, SpotifyError, TokenStore, authorize, playlist_id_from, track_from_json
from state import State

HERE = Path(__file__).resolve().parent

DEFAULTS = {
    "redirect_uri": "http://127.0.0.1:8888/callback",
    "artist_gap": 4,
    "album_gap": 2,
    "max_tracks": 500,
    "bury_after_net_skips": 3,
    "skip_detection_max_jump": 5,
    "quiet_minutes": 20,          # don't rebuild within this long of your last play from it
    "resume_anchor": True,        # keep the track you stopped on at #1 so a car resume flows on
    "rebuild_every_hours": 24,    # rebuild at least this often even if nothing changed
    "weights": {},
}


# --------------------------------------------------------------------------- config

class SourceUnreadable(Exception):
    pass


class Source:
    def __init__(self, raw: dict):
        ref = raw["source"].strip()
        self.liked = ref.lower() in ("liked", "liked songs", "saved")
        self.playlist_id = None if self.liked else playlist_id_from(ref)
        self.key = "liked" if self.liked else f"playlist:{self.playlist_id}"
        self.target_name = raw.get("target_name")

    def matches_context(self, ctx: str | None) -> bool:
        if not ctx:
            return False
        if self.liked:
            return ctx.endswith(":collection")
        return ctx == f"spotify:playlist:{self.playlist_id}"

    def fetch(self, client) -> tuple[str, list[Track]]:
        if self.liked:
            name, tracks = "Liked Songs", client.liked_tracks()
        else:
            try:
                name = client.playlist(self.playlist_id)["name"]
                tracks = client.playlist_tracks(self.playlist_id)
            except SpotifyError as e:
                if e.status in (403, 404):
                    raise SourceUnreadable(
                        f"Can't read the tracks of playlist {self.playlist_id}. Since Spotify's 2026 API "
                        "changes, apps can only read tracks from playlists you own or collaborate on. "
                        "If it's someone else's playlist, copy its songs into a playlist of your own "
                        "and point the config at that."
                    ) from None
                raise
        seen, unique = set(), []
        for t in tracks:
            if t.uri not in seen:
                seen.add(t.uri)
                unique.append(t)
        return name, unique


def load_config(path: Path) -> dict:
    if not path.exists():
        raise SystemExit(f"No config at {path}. Copy config.example.json to config.json and fill it in.")
    cfg = {**DEFAULTS, **json.loads(path.read_text(encoding="utf-8-sig"))}
    if not cfg.get("client_id") or "PASTE" in cfg["client_id"]:
        raise SystemExit("Put your Spotify app's Client ID in config.json first (see README).")
    cfg["sources"] = [Source(p) for p in cfg.get("playlists", [])]
    return cfg


def data_dir_for(config: Path) -> Path:
    """Where the login and history live. On Windows that's the local app data
    folder, so they aren't uploaded if the script sits in OneDrive."""
    beside = config.resolve().parent
    if (beside / "tokens.json").exists() or not os.environ.get("LOCALAPPDATA"):
        return beside
    d = Path(os.environ["LOCALAPPDATA"]) / "BetterShuffle"
    d.mkdir(parents=True, exist_ok=True)
    return d


def fetch_pools(client, cfg: dict, only: str | None = None, log=print) -> dict[str, tuple[str, list[Track]]]:
    """Name and songs of each source playlist. One that can't be read is logged
    and left out, so it doesn't stop the others."""
    pools = {}
    for src in cfg["sources"]:
        if only and only not in (src.key, src.playlist_id):
            continue
        try:
            pools[src.key] = src.fetch(client)
        except SourceUnreadable as e:
            log(str(e))
    return pools


# --------------------------------------------------------------------------- sync

GAP_PLAYING = timedelta(minutes=45)   # longest gap between two songs of one listen
GAP_STOPPED = timedelta(hours=3)      # how long after you stop the paused song still counts


def find_skips(heard: list[tuple[str | None, datetime]], build_at, max_jump: int,
               stopped_on: str | None = None, now: datetime | None = None,
               still_playing: bool = False) -> list[tuple[str, datetime]]:
    """Work out skips from gaps in the listening history.

    Spotify only logs songs that finish, so going from #7 to #10 of the shuffled
    list means #8 and #9 were skipped. A big jump is treated as you picking a
    song. `heard` is (uri, finished_at) in time order, with uri None for a song
    that couldn't be placed. `stopped_on` is the song loaded in the player, which
    catches skips made just before stopping. Returns (uri, finish time of the
    song before the gap); that time identifies the gap, so the same skip isn't
    counted again once the next song finishes."""
    steps = [(u, t, GAP_PLAYING) for u, t in heard]
    if stopped_on and now:
        steps.append((stopped_on, now, GAP_PLAYING if still_playing else GAP_STOPPED))
    out = []
    for (ua, ta, _), (ub, tb, limit) in zip(steps, steps[1:]):
        if not ua or not ub or tb - ta > limit:
            continue
        ba, bb = build_at(ta), build_at(tb)
        if not ba or ba != bb or ua not in ba[1] or ub not in ba[1]:
            continue
        order = ba[1]
        between = order[order.index(ua) + 1:order.index(ub)]
        if 1 <= len(between) <= max_jump:
            out += [(u, ta) for u in between]
    return out


def sync(client, state: State, cfg: dict, pools: dict | None = None, now: datetime | None = None, log=print) -> None:
    now = now or datetime.now(timezone.utc)
    if pools is None:
        pools = fetch_pools(client, cfg, log=log)
    new = state.add_plays(client.recently_played())
    log(f"Sync: {len(new)} new play(s) recorded.")

    try:
        playback = client.playback_state() or {}
    except SpotifyError:
        playback = {}
    since = min([p["played_at"] for p in new] + [now]) - timedelta(days=1)

    for src in cfg["sources"]:
        if src.key not in pools:
            continue
        matcher = TrackMatcher(pools[src.key][1])
        target = state.source(src.key)["target_uri"]

        # Anything you heard from the shuffled copy or the original counts
        # toward this cycle.
        for p in new:
            if p["context_uri"] and (p["context_uri"] == target or src.matches_context(p["context_uri"])):
                uri = matcher.match(p["track"]) or p["track"].uri
                state.mark_consumed(src.key, uri, "played", p["played_at"])

        if not target:
            continue
        heard = [(matcher.certain(t), at) for t, at in state.plays_in_context(target, since)]
        stopped_on = None
        if (playback.get("context") or {}).get("uri") == target:
            track = track_from_json(playback.get("item"))
            stopped_on = matcher.certain(track) if track else None
        skipped = 0
        for uri, after in find_skips(heard, lambda t: state.build_at(src.key, t), cfg["skip_detection_max_jump"],
                                     stopped_on, now, bool(playback.get("is_playing"))):
            if state.add_skip(uri, src.key, after):
                state.mark_consumed(src.key, uri, "skipped", after)
                skipped += 1
        if skipped:
            log(f"{pools[src.key][0]}: {skipped} skip(s) detected.")


# --------------------------------------------------------------------------- rebuild

def playback_in(client, target_uri: str | None) -> dict | None:
    """Current playback state if it's in the shuffled playlist (playing or paused)."""
    if not target_uri:
        return None
    try:
        pb = client.playback_state()
    except SpotifyError:
        return None
    if pb and (pb.get("context") or {}).get("uri") == target_uri:
        return pb
    return None


def pool_signature(pool: list[Track], consumed: set[str]) -> str:
    """Changes when tracks are added/removed or you hear/skip something new.
    Uses a count rather than timestamps because plays made offline in the car
    can show up in your history hours later, stamped with the original time."""
    import hashlib
    uris = {t.uri for t in pool}
    digest = hashlib.sha1("\n".join(sorted(uris)).encode()).hexdigest()[:16]
    return f"{digest}:{len(consumed & uris)}"


def rebuild(client, state: State, cfg: dict, pools: dict | None = None, now: datetime | None = None, rng: random.Random | None = None,
            force: bool = False, dry_run: bool = False, only: str | None = None, log=print) -> None:
    now = now or datetime.now(timezone.utc)
    rng = rng or random.Random()
    wcfg = WeightConfig(**cfg.get("weights", {}))
    if pools is None:
        pools = fetch_pools(client, cfg, only, log)

    for src in cfg["sources"]:
        if only and only not in (src.key, src.playlist_id):
            continue
        if src.key not in pools:
            continue
        name, pool = pools[src.key]
        if not pool:
            log(f"{name}: no playable tracks, skipping.")
            continue
        matcher = TrackMatcher(pool)
        s = state.source(src.key)

        # Make sure the shuffled copy still exists (you might have deleted it).
        if s["target_id"] and not client.playlist_in_library(s["target_id"]):
            s["target_id"] = s["target_uri"] = None

        pb = playback_in(client, s["target_uri"])
        last = state.last_play_in_context(s["target_uri"]) if s["target_uri"] else None
        if not force:
            if pb and pb.get("is_playing"):
                log(f"{name}: you're listening to it right now, leaving it alone.")
                continue
            if last and now - last[1] < timedelta(minutes=cfg["quiet_minutes"]):
                log(f"{name}: played from it in the last {cfg['quiet_minutes']} min, waiting until you've stopped.")
                continue
            # Nothing heard, skipped or added since the last build? Leave it.
            lb = state.last_build(src.key)
            if lb and s["target_id"]:
                changed = (
                    lb["pool_sig"] != pool_signature(pool, state.consumed(src.key))
                    or now - lb["built_at"] > timedelta(hours=cfg["rebuild_every_hours"])
                )
                if not changed:
                    log(f"{name}: nothing new since the last rebuild.")
                    continue

        stats = state.stats(matcher)
        bury_at = cfg["bury_after_net_skips"]
        buried = [t for t in pool if bury_at and stats[t.uri].net_skips >= bury_at]
        buried_uris = {t.uri for t in buried}
        consumed = state.consumed(src.key)
        unplayed = [t for t in pool if t.uri not in consumed and t.uri not in buried_uris]
        cycle = s["cycle"]
        if not unplayed:
            # Songs heard after the last unheard one (the playlist keeps going
            # into the already-heard section) belong to the new cycle.
            finished_at = state.latest_consumed_at(src.key)
            carried = []
            if finished_at and s["target_uri"]:
                contexts = [s["target_uri"]] + ([] if src.liked else [f"spotify:playlist:{src.playlist_id}"])
                carried = [(matcher.match(t) or t.uri, at) for t, at in state.plays_after(contexts, finished_at)]
            if dry_run:
                cycle += 1
                consumed = {u for u, _ in carried}
            else:
                cycle = state.new_cycle(src.key)
                for uri, at in carried:
                    state.mark_consumed(src.key, uri, "played", at)
                consumed = state.consumed(src.key)
            unplayed = [t for t in pool if t.uri not in consumed and t.uri not in buried_uris]
            log(f"{name}: you've heard everything, starting cycle {cycle}.")
        played = [t for t in pool if t.uri in consumed and t.uri not in buried_uris]

        order = build_order(
            unplayed, played, buried, stats, now, wcfg,
            cfg["artist_gap"], cfg["album_gap"], rng,
            seed_recent=state.recent_tracks(5),
        )
        # Resume anchor: when the car reconnects, Spotify tries to resume the
        # track you were on. Keeping that track at #1 means it carries on
        # straight into unheard songs instead of landing mid-way through the
        # already-heard section.
        if cfg["resume_anchor"]:
            anchor_uri = None
            if pb and pb.get("item"):
                item = track_from_json(pb["item"])
                anchor_uri = matcher.match(item) if item else None
            elif last and now - last[1] < timedelta(hours=12):
                anchor_uri = matcher.match(last[0])
            anchor = next((t for t in order if t.uri == anchor_uri), None)
            if anchor:
                order = [anchor] + [t for t in order if t is not anchor]

        if cfg["max_tracks"]:
            order = order[:cfg["max_tracks"]]
        uris = [t.uri for t in order]

        eligible = len(pool) - len(buried)
        local = now.astimezone().strftime("%a %d %b %H:%M")
        desc = (f"Better Shuffle of {name}. Cycle {cycle}: {len(unplayed)} of {eligible} still to hear. "
                f"Play with shuffle off. Rebuilt {local}.")

        if dry_run:
            log(f"{name} (dry run) - cycle {cycle}, {len(unplayed)}/{eligible} unheard, {len(buried)} buried. First 25:")
            for i, t in enumerate(order[:25], 1):
                log(f"  {i:2}. {t.label()}")
            continue

        if not s["target_id"]:
            target_name = src.target_name or f"{name} (Better Shuffle)"
            pl = client.create_playlist(target_name, desc)
            state.set_target(src.key, pl["id"], pl["uri"])
            s["target_id"], s["target_uri"] = pl["id"], pl["uri"]
            log(f"Created playlist '{target_name}'.")

        client.replace_tracks(s["target_id"], uris)
        try:
            client.set_description(s["target_id"], desc)
        except SpotifyError:
            pass  # cosmetic
        state.record_build(src.key, now, uris, pool_signature(pool, consumed))
        log(f"{name}: wrote {len(uris)} tracks (cycle {cycle}, {len(unplayed)} unheard first, {len(buried)} buried at the end).")


# --------------------------------------------------------------------------- run

@contextlib.contextmanager
def only_one(data_dir: Path, wait: float = 90):
    """Stops the scheduled run and the app from working at the same time."""
    lock, start = data_dir / "run.lock", time.time()
    while True:
        try:
            os.close(os.open(lock, os.O_CREAT | os.O_EXCL))
            break
        except (FileExistsError, PermissionError):
            try:
                if time.time() - lock.stat().st_mtime > 900:   # left behind by a crash
                    lock.unlink()
                    continue
            except OSError:
                pass
            if time.time() - start > wait:
                raise SystemExit("Another reshuffle is still running. Try again in a minute.") from None
            time.sleep(0.5)
    try:
        yield
    finally:
        with contextlib.suppress(OSError):
            lock.unlink()


def run(client, state: State, cfg: dict, force: bool = False, dry_run: bool = False,
        only: str | None = None, log=print) -> None:
    pools = fetch_pools(client, cfg, log=log)
    sync(client, state, cfg, pools, log=log)
    rebuild(client, state, cfg, pools, force=force, dry_run=dry_run, only=only, log=log)
    for src in cfg["sources"]:
        if src.key in pools:
            state.save_summary(src.key, summarise(state, src, *pools[src.key], cfg))


def summarise(state: State, src: Source, name: str, pool: list[Track], cfg: dict) -> dict:
    """What the app shows for a playlist."""
    s, stats, consumed = state.source(src.key), state.stats(TrackMatcher(pool)), state.consumed(src.key)
    bury_at = cfg["bury_after_net_skips"]
    buried = {t.uri for t in pool if bury_at and stats[t.uri].net_skips >= bury_at}
    eligible = [t for t in pool if t.uri not in buried]
    by_uri = {t.uri: t for t in pool}
    build = state.last_build(src.key) or {"uris": [], "built_at": None}
    ahead = [by_uri[u] for u in build["uris"] if u in by_uri and u not in consumed and u not in buried]
    skipped = sorted((t for t in pool if stats[t.uri].skips),
                     key=lambda t: (-stats[t.uri].net_skips, -stats[t.uri].skips))[:12]

    def song(t: Track) -> dict:
        return {"title": t.name, "artist": ", ".join(t.artist_names) or "?"}
    return {
        "name": name, "round": s["cycle"], "copy": s["target_id"],
        "total": len(eligible), "left": sum(t.uri not in consumed for t in eligible), "buried": len(buried),
        "built": build["built_at"].isoformat() if build["built_at"] else None,
        "next": [{**song(t), "by": t.primary_artist} for t in ahead[:72]],
        "skipped": [{**song(t), "skips": stats[t.uri].skips, "plays": stats[t.uri].plays,
                     "buried": t.uri in buried} for t in skipped],
    }


# --------------------------------------------------------------------------- status

def status(client, state: State, cfg: dict) -> None:
    pools = fetch_pools(client, cfg)
    for src in cfg["sources"]:
        if src.key not in pools:
            continue
        name, pool = pools[src.key]
        s = state.source(src.key)
        stats = state.stats(TrackMatcher(pool))
        consumed = state.consumed(src.key) & {t.uri for t in pool}
        bury_at = cfg["bury_after_net_skips"]
        buried = [t for t in pool if bury_at and stats[t.uri].net_skips >= bury_at]
        print(f"\n{name}")
        print(f"  Cycle {s['cycle']}: heard {len(consumed)} of {len(pool) - len(buried)}")
        print(f"  Shuffled copy: {s['target_uri'] or '(not created yet)'}")
        skippy = sorted((t for t in pool if stats[t.uri].skips), key=lambda t: -stats[t.uri].net_skips)[:10]
        if skippy:
            print("  Most skipped:")
            for t in skippy:
                st = stats[t.uri]
                flag = "  <- buried" if t in buried else ""
                print(f"    {st.skips} skips / {st.plays} plays  {t.label()}{flag}")
        if buried:
            print(f"  {len(buried)} track(s) buried at the end. If you never want them, remove them from the original.")


# --------------------------------------------------------------------------- stop and schedule

def stop(client, state: State, key: str, delete_copy: bool) -> None:
    uri = state.source(key)["target_uri"]
    if delete_copy and uri and uri != key.replace("playlist:", "spotify:playlist:", 1):
        client.delete_playlist(uri)
        print("Deleted the shuffled copy.")
    state.forget(key)
    print("Stopped. Now take it out of \"playlists\" in config.json, or the next run will start it again.")


TASK = "Better Shuffle"


def schtasks(*args: str):
    return subprocess.run(["schtasks", *args], capture_output=True,
                          creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))


def _text(raw: bytes) -> str:
    return raw.decode("utf-8", "replace").strip()


def scheduled_minutes() -> int | None:
    """How often the scheduled task runs, or None if it's off."""
    if sys.platform != "win32":
        return None
    r = schtasks("/Query", "/TN", TASK, "/XML")
    found = re.search(r"<Interval>PT(?:(\d+)H)?(?:(\d+)M)?</Interval>", r.stdout.replace(b"\0", b"").decode("latin-1"))
    if r.returncode or not found:
        return None
    return int(found[1] or 0) * 60 + int(found[2] or 0)


def run_command(config: Path) -> str:
    """What the scheduled task runs."""
    exe = Path(sys.executable)
    if getattr(sys, "frozen", False):        # the packaged app runs itself
        return f'"{exe}" run --log'
    quiet = exe.with_name("pythonw.exe")   # no console window popping up
    cmd = f'"{quiet if quiet.exists() else exe}" "{HERE / "better_shuffle.py"}"'
    if config.resolve() != HERE / "config.json":
        cmd += f' --config "{config.resolve()}"'
    return cmd + " run --log"


def schedule(config: Path, minutes: int = 30) -> None:
    if sys.platform != "win32":
        raise SystemExit("This sets up Windows Task Scheduler. On Linux or a Mac use cron (see README).")
    cmd = run_command(config)
    if len(cmd) > 261:
        raise SystemExit("The folder path is too long for Task Scheduler. Move the folder somewhere shorter.")
    r = schtasks("/Create", "/F", "/SC", "MINUTE", "/MO", str(minutes), "/TN", TASK, "/TR", cmd)
    if r.returncode:
        raise SystemExit(f"Couldn't create the scheduled task. {_text(r.stderr)}")
    print(f"Scheduled every {minutes} minutes while you're logged in. Log: {data_dir_for(config) / 'shuffle.log'}")


def unschedule() -> None:
    if sys.platform != "win32":
        raise SystemExit("Nothing to do: this is for Windows Task Scheduler.")
    if schtasks("/Delete", "/F", "/TN", TASK).returncode:
        raise SystemExit("Couldn't remove the scheduled task (it may not exist).")


def log_to_file(path: Path) -> None:
    """Send output to a log file, keeping the last run or so of a big one."""
    if path.exists() and path.stat().st_size > 500_000:
        path.write_text(path.read_text(encoding="utf-8", errors="replace")[-100_000:], encoding="utf-8")
    sys.stdout = sys.stderr = open(path, "a", encoding="utf-8", buffering=1)
    print(f"--- {datetime.now():%Y-%m-%d %H:%M}")


# --------------------------------------------------------------------------- main

def main(argv=None) -> None:
    ap = argparse.ArgumentParser(description="Better Shuffle for Spotify", formatter_class=argparse.RawDescriptionHelpFormatter,
                                 epilog=__doc__)
    ap.add_argument("--config", type=Path, default=HERE / "config.json")
    sub = ap.add_subparsers(dest="cmd", required=True)
    a = sub.add_parser("auth")
    a.add_argument("--manual", action="store_true", help="for headless machines: paste the redirect URL back in")
    sub.add_parser("playlists")
    sub.add_parser("sync")
    for name in ("rebuild", "run"):
        r = sub.add_parser(name)
        r.add_argument("--force", action="store_true", help="rebuild even if you're listening to it right now")
        r.add_argument("--dry-run", action="store_true", help="show the new order without writing it")
        r.add_argument("--only", help="just this playlist (ID or 'liked')")
        r.add_argument("--log", action="store_true", help="write output to shuffle.log instead of the screen")
    sub.add_parser("status")
    rs = sub.add_parser("reset")
    rs.add_argument("source", help="playlist ID or 'liked'")
    st = sub.add_parser("stop")
    st.add_argument("source", help="playlist ID, link or 'liked'")
    st.add_argument("--delete-copy", action="store_true", help="also delete the shuffled copy from Spotify")
    sc = sub.add_parser("schedule")
    sc.add_argument("--minutes", type=int, default=30, help="how often to run (default 30)")
    sub.add_parser("unschedule")
    ap_ = sub.add_parser("api", help="used by the Better Shuffle app")
    ap_.add_argument("action")
    ap_.add_argument("payload", nargs="?", default="")
    args = ap.parse_args(argv)
    if getattr(args, "only", None):
        args.only = playlist_id_from(args.only)

    if args.cmd == "api":
        import app_api
        app_api.main(args.config, args.action, args.payload)
        return
    if args.cmd == "unschedule":
        unschedule()
        return
    data_dir = data_dir_for(args.config)
    if getattr(args, "log", False):
        log_to_file(data_dir / "shuffle.log")
    elif sys.stdout and hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(errors="replace")   # song titles the console can't show
    cfg = load_config(args.config)
    if args.cmd == "schedule":
        schedule(args.config, args.minutes)
        return
    store = TokenStore(data_dir / "tokens.json")

    if args.cmd == "auth":
        authorize(cfg["client_id"], cfg["redirect_uri"], store, manual=args.manual)
        return

    client = SpotifyClient(cfg["client_id"], store)
    state = State(data_dir / "state.db")
    try:
        if args.cmd == "playlists":
            me = client.me()["id"]
            for p in client.my_playlists():
                if not p:
                    continue
                mine = (p.get("owner") or {}).get("id") == me or p.get("collaborative")
                note = "" if mine else "   (not yours - copy it first)"
                print(f"{p['name']}\n    {p['external_urls']['spotify']}{note}")
        elif args.cmd == "sync":
            sync(client, state, cfg)
        elif args.cmd == "rebuild":
            rebuild(client, state, cfg, force=args.force, dry_run=args.dry_run, only=args.only)
        elif args.cmd == "run":
            with only_one(data_dir):
                run(client, state, cfg, force=args.force, dry_run=args.dry_run, only=args.only)
        elif args.cmd == "status":
            status(client, state, cfg)
        elif args.cmd == "reset":
            key = "liked" if args.source == "liked" else f"playlist:{playlist_id_from(args.source)}"
            state.source(key)
            print(f"{key}: now on cycle {state.new_cycle(key)}.")
        elif args.cmd == "stop":
            key = "liked" if args.source == "liked" else f"playlist:{playlist_id_from(args.source)}"
            stop(client, state, key, args.delete_copy)
    except SpotifyError as e:
        sys.exit(str(e))
    except (urllib.error.URLError, TimeoutError, ConnectionError) as e:
        sys.exit(f"Couldn't reach Spotify: {e}")
    finally:
        state.close()


if __name__ == "__main__":
    main()
