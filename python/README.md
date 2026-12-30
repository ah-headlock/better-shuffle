# Better Shuffle for Spotify

Keeps a shuffled copy of the playlists you choose. You play the copy on your
phone **with Spotify's shuffle off**, and it gives you:

- **No repeats until you've heard the whole playlist.** It remembers what you've
  heard across drives and days. Once every song has had its turn, a new cycle starts.
- **Spacing.** The same artist is kept at least 4 songs apart and the same album
  2 apart. An artist who makes up a big share of the playlist gets a slightly
  smaller gap so they're spread through the list rather than piling up at the end.
- **Smart leaning.** Songs you haven't heard in a long time and songs you've just
  added come up sooner. Songs you skip are pushed back. After 3 net skips (a full
  listen cancels out half a skip), a song is buried at the very end.
- **Car-friendly.** It won't rewrite the playlist while you're listening or for
  20 minutes after. When it does rebuild, the song you stopped on stays at #1,
  so when the car resumes Spotify it carries straight on into songs you haven't heard.

It's plain Python 3.10+ with no packages to install.

## How it works

Spotify doesn't let apps replace the shuffle button, so this does the shuffling
itself and writes the result as a normal playlist. Every 30 minutes it:

1. reads your last 50 plays from Spotify's "recently played" history
2. marks those songs as heard for this cycle, and works out skips: Spotify only
   logs songs that play to the end, so if the log goes from song #7 to song #10 of
   the shuffled list, #8 and #9 were skipped. It also checks the song you stopped
   on, to catch skips just before you parked
3. if anything changed, rewrites the playlist: unheard songs first (weighted and
   spaced), then songs already heard this cycle, then buried songs

## Setup

### 1. Create a Spotify app (5 minutes, one time)

1. Go to <https://developer.spotify.com/dashboard> and log in. Since February 2026,
   Development Mode needs a **Premium** account.
2. **Create app.** Give it any name, e.g. "Better Shuffle".
3. Add the Redirect URI **exactly**: `http://127.0.0.1:8888/callback`
   (Spotify no longer accepts `localhost`; it has to be `127.0.0.1`).
4. Under "Which API/SDKs are you planning to use", tick **Web API**. Save.
5. Copy the **Client ID**. You don't need the client secret, because this uses PKCE.
6. If you later get a 403 saying the user isn't registered, open the app's
   **User Management** and add your Spotify account's email.

### 2. Configure

If there's no `config.json` yet, copy `config.example.json` to `config.json`.
On Windows, type `python` instead of `python3` in the commands below.

Put your Client ID in `config.json`, then log in:

```
python3 better_shuffle.py auth
```

A browser window opens. Approve it, and it saves your login (see "Good to know" for where).
On a machine without a browser, use `python3 better_shuffle.py auth --manual` and
paste back the address you get redirected to.

To find your playlist links:

```
python3 better_shuffle.py playlists
```

Put the ones you want in the `playlists` list in `config.json`. Use `"liked"` for
Liked Songs. **Spotify's 2026 rules only let apps read tracks from playlists you
own or collaborate on.** For someone else's playlist (including Spotify-made
mixes), select all its songs, add them to a new playlist of your own, and use that.

### 3. First run

```
python3 better_shuffle.py rebuild --dry-run   # preview the first 25 songs
python3 better_shuffle.py run                 # create the shuffled playlist(s)
```

### 4. On your phone

- Open **"Car Mix (Better Shuffle)"** (or whatever you named it).
- Turn **shuffle off** for it, including Smart Shuffle, then play from the top once.
- After that, just let the car resume as normal.

### 5. Run it automatically

It has to run regularly to catch your plays. The history only holds your last
50, which is about three hours of driving.

**Windows:**

```
python better_shuffle.py schedule
```

This runs it every 30 minutes in the background while you're logged in and the PC
is awake (`--minutes 15` to change that). `unschedule` turns it off. Move the
folder afterwards and you'll need to run `schedule` again.

**Home Assistant (no extra box needed).** HA's own container has Python 3, and this
needs nothing else. Copy the folder, with `config.json` and your `tokens.json` (run `auth` on your PC first), into `/config/better_shuffle/`, then add to `configuration.yaml`:

```yaml
shell_command:
  better_shuffle: "python3 /config/better_shuffle/better_shuffle.py run"
```

and an automation:

```yaml
automation:
  - alias: Better Shuffle hourly
    trigger:
      - platform: time_pattern
        minutes: 7
    action:
      - service: shell_command.better_shuffle
```

**Linux / Raspberry Pi (cron):**

```
7 * * * * cd /path/to/better-shuffle && /usr/bin/python3 better_shuffle.py run >> shuffle.log 2>&1
```

## BetterShuffle.exe

`build.bat` packages everything into `dist\BetterShuffle.exe`, which runs on
Windows 10 and 11 without Python. Whoever opens it is walked through getting their
own Spotify Client ID, then signs in. Their settings, login and history are kept in
`%LOCALAPPDATA%\BetterShuffle`; nothing personal is inside the exe. Run `build.bat`
again after changing any of the code.

## The desktop app

The Better Shuffle app is a Claude artifact installed as a Windows app. It runs this
script through `app_api.py`, so keep both files in this folder. The automatic run
doesn't need the app to be open.

## Commands

| Command | What it does |
|---|---|
| `auth` | One-time login (`--manual` for headless) |
| `playlists` | List your playlists and links |
| `sync` | Read recent history and record plays and skips |
| `rebuild` | Rewrite the shuffled playlists (`--dry-run`, `--force`, `--only <id or liked>`) |
| `run` | `sync` then `rebuild`. This is the one to schedule |
| `status` | Cycle progress and your most-skipped songs |
| `reset <id or liked>` | Start a fresh cycle |
| `stop <id or liked>` | Stop shuffling a playlist (`--delete-copy` also deletes the copy from Spotify) |
| `schedule` / `unschedule` | Turn the automatic run on or off (Windows) |

## Tuning (`config.json`)

| Setting | Default | Meaning |
|---|---|---|
| `artist_gap` | 4 | Minimum songs between the same artist |
| `album_gap` | 2 | Minimum songs between the same album |
| `max_tracks` | 500 | Length of the shuffled copy (it's rebuilt long before you reach the end) |
| `bury_after_net_skips` | 3 | Net skips before a song is sent to the end. `0` turns burying off |
| `skip_detection_max_jump` | 5 | A jump of more than this many songs counts as you picking a song, not skipping |
| `quiet_minutes` | 20 | Don't rebuild within this long of your last play from the playlist |
| `resume_anchor` | true | Keep the song you stopped on at #1 |
| `rebuild_every_hours` | 24 | Reshuffle at least this often even if nothing changed |
| `weights.staleness_boost` | 1.0 | Up to (1 + this)× more likely for songs not heard in `staleness_days` |
| `weights.fresh_boost` | 3.0 | Multiplier for songs added in the last `fresh_days` |
| `weights.skip_penalty` | 0.7 | How hard each net skip pushes a song back |

## Good to know

- Plays made offline (no signal in the car) count once your phone reconnects and
  Spotify uploads them. Up to 50 plays can sit in the history, so a run after you
  get home still catches the whole drive.
- Pressing next partway through a song counts as a skip, even late in the song,
  because Spotify only logs songs that finish.
- Spotify sometimes logs a different version of a song from the one in your
  playlist. Those are matched by title and main artist.
- Plays from the **original** playlist also count toward the cycle, so playing it
  directly doesn't cause repeats in the shuffled copy.
- Delete the shuffled copy in Spotify and the next run recreates it.
- Your login (`tokens.json`), history (`state.db`) and `shuffle.log` live in
  `%LOCALAPPDATA%\BetterShuffle` on Windows, so OneDrive doesn't upload them.
  Elsewhere they sit next to the config. Keep `tokens.json` private.
- Offline tests: `python3 -m unittest test_simulation -v` simulates 30 days of
  commuting against a fake Spotify.
