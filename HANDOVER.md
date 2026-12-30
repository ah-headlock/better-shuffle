# Better Shuffle: handover

*Updated 26 Dec 2026. Picks up from the chat that built the Python tool and the iOS app.*

## Status, 26 Dec 2026

- The iOS app **compiles and runs** in the iPhone 17 simulator (iOS 26.5) inside the VM. The original 5 engine tests pass. Login, reading a playlist and creating/reshuffling the copy all work against Kai's real account.
- **Spotify's history only lists songs that finish**, not songs played for 30 s. Pressing next partway therefore counts as a skip. History can also lag.
- **Spotify can log a different track ID** from the one in the playlist (seen with "The Blend"). That broke skip detection and the heard count.
- Fixed, tests pass, and confirmed on Kai's real history (1 skip detected): `TrackMatcher` (falls back to title + main artist) and `SkipDetector` in `ShuffleEngine.swift`; skips just before stopping are found from the song loaded in the player; "Most skipped" gets song names from the playlist. Skips just before stopping are covered by unit tests only so far. The `src/ios/` docs here include the fix.
- **Stop shuffling** can now delete the shuffled copy too (`DELETE /me/library` with the playlist URI; needs `playlist-modify-public`). Spotify never truly deletes playlists, so the "was the copy deleted?" check now uses `GET /me/library/contains`. Kai confirmed both work.
- **Signing**: Xcode in the VM gives "An unknown error occurred" at Apple Account sign-in, a widely reported result in macOS VMs. Not working around Apple's check with faked serials or VM hiding. Plan (untested): build an unsigned `.ipa` in the VM with `make-ipa.sh`, then sign and install it from Windows with AltServer.
- **Next**: set up the Python version on the PC and check it after a real drive. If ARTC allows sideloading, the iPhone install and car trigger can follow. State isn't shared between installs, so the phone creates its own copy. The simulator's copy has been stopped and deleted.
- **Current direction: the Python version on Kai's Windows PC.** His iPhone is an ARTC work phone, so sideloading needs a yes from ARTC's mobile policy owner. The iOS app is parked, working in the simulator.
- **Python version updated**: track matching, skips before parking, deleted-copy check, `stop [--delete-copy]`, and `schedule`/`unschedule` (Windows Task Scheduler, every 30 min). Login, history and log live in `%LOCALAPPDATA%\BetterShuffle`, outside OneDrive. 10 tests pass, including a month with 25% swapped IDs: 0 repeats, against 554 with the old code. Not yet run on Windows or against real Spotify.
- **Windows app**: a Claude artifact (https://claude.ai/artifact/L5XDosaW9b2VZcff2Hh6Xz) using the `desktop` capability with `full-access`, installed from the Claude desktop app. It runs `python better_shuffle.py api <action> <base64 JSON>` (`app_api.py`) in Kai's folder; the scheduled task does the background runs. A `run.lock` stops the two overlapping. Tested against a stand-in Spotify and desktop API on Linux, not yet on Windows.
- **Standalone exe (27 Dec)**, so Kai can give it to other people: `app.py` serves `ui.html` on 127.0.0.1 with a per-run token and opens it in an Edge app window. First run shows a setup pop-up (instructions, Client ID, Connect Spotify). Data is in `%LOCALAPPDATA%\BetterShuffle`; the exe schedules itself with `run --log`. Kai builds it on Windows with `build.bat` (PyInstaller) into `dist\BetterShuffle.exe`. Tested on Linux with a stand-in Spotify; the Windows build itself is not yet tested. The exe is unsigned, so SmartScreen will warn.
- **The latest Python source is in Kai's folder**, `Better Shuffle/better-shuffle/`. The `src/python/` docs here are still the older version.

## What this is

Kai's replacement for Spotify's shuffle. Spotify won't let apps take over the shuffle
button, so the tool does the shuffling itself and writes a **pre-shuffled copy** of each
chosen playlist, e.g. "Car Mix (Better Shuffle)". Kai plays that copy **with Spotify's
shuffle off**, mostly from his iPhone in the car.

## Features (all implemented)

- **No repeats until the whole playlist has been heard**, tracked across drives and days in "cycles" (shown as "rounds" in the app).
- **Spacing**: same artist ≥ 4 songs apart, same album ≥ 2. An artist who makes up a big share of the playlist gets a smaller per-artist gap (formula with 0.85 slack), plus an "urgency" rule so they don't pile up at the end.
- **Weighting** (Efraimidis–Spirakis weighted shuffle):
  - staleness: up to 2× for songs not heard in 180 days; never-heard counts as fully stale
  - fresh boost: 3× for songs added in the last 30 days
  - skip penalty: divide by 1 + 0.7 × net skips, where net skips = skips − 0.5 × plays
- **Burying**: 3+ net skips sends a song to the very end.
- **Playlist order**: [unheard this cycle] → [already heard this cycle] → [buried].
- **Skip detection**: Spotify's history only lists songs that finish. If the history jumps from #7 to #10 of the shuffled list, #8 and #9 were skipped. Jumps of more than 5 count as Kai picking a song, not skipping. The order of each rebuild is stored so plays can be matched to the order that was live at the time.
- **Cycle carry-over**: songs heard after the last unheard one (the playlist runs on into the heard section) count toward the new cycle.
- **Car-safe rebuilding**:
  - doesn't rebuild while the playlist is playing, or within 20 min of the last play from it (unless forced)
  - "resume anchor": the song Kai stopped on is kept at #1, so the car's auto-resume flows into unheard songs
  - only rebuilds when something changed (a signature of the source playlist plus the count of songs heard), or every 24 h
- **Seed**: the last 5 plays seed the spacing, so the first song isn't by the artist just heard.

## Spotify API constraints (verified Dec 2026)

- **February 2026 Development Mode rules**: needs Premium, 1 Client ID per developer, 5 authorised users per app, fewer endpoints. Extended Quota needs about 250k monthly users, so it's out of reach.
- **Endpoint paths**:
  - `/playlists/{id}/tracks` is now `/playlists/{id}/items`
  - creating a playlist is `POST /me/playlists`
  - the field `track` in playlist items is now `item` (the code accepts both)
- **Only playlists the user owns or collaborates on** return their items. For others, Kai copies the songs into his own playlist first.
- **Still available**: `GET /me/tracks` (Liked Songs), `/me/player/recently-played` (last 50 plays), `/me/player`.
- **Redirect URIs**: `localhost` is banned. Use `http://127.0.0.1:8888/callback` (Python) or the custom scheme `bettershuffle-login://callback` (iOS). Both are added to the same Spotify app.
- **Auth**: PKCE, so no client secret is needed.

## Two versions

### 1. Python CLI (`better-shuffle/`): done and tested

- Standard library only, Python 3.10+.
- Files: `better_shuffle.py` (CLI), `shuffle_engine.py`, `spotify_api.py`, `state.py` (SQLite), `config.example.json`, `README.md`, `test_simulation.py`.
- Commands: `auth [--manual]`, `playlists`, `sync`, `rebuild [--dry-run --force --only]`, `run`, `status`, `reset`.
- Simulation test (30 days, 2 drives a day, 200 songs, one artist making up 20%):
  - 0 repeats within a pass and 4 full passes
  - skips detected only on the songs actually skipped
  - artist gap ≥ 3, no back-to-back albums
- Was meant to run hourly on Home Assistant. Kai **doesn't have HA running**, so this was parked in favour of the iOS app.

### 2. iOS app (`BetterShuffleiOS/`): running in the simulator

- SwiftUI, iOS 17+, Swift 5 language mode, XcodeGen `project.yml`. About 1,800 lines.
- `Core/ShuffleEngine.swift`: a direct port of the engine, plus `SplitMix64` for seeded tests.
- `Core/SpotifyClient.swift`:
  - PKCE login via SwiftUI's `webAuthenticationSession`
  - tokens in the Keychain, readable after first unlock
  - handles 401/429/5xx retries
- `Core/ShuffleController.swift`:
  - `@MainActor @Observable` singleton, the port of sync and rebuild
  - JSON state in Application Support
  - raw plays kept 45 days; lifetime stats aggregated separately
- `ReshuffleIntent.swift`: an App Intent called "Reshuffle Playlists" (force defaults to true), for a Shortcuts automation that runs **when the car disconnects** (CarPlay or Bluetooth).
- `BetterShuffleApp.swift`: also syncs when the app opens, plus a `BGAppRefreshTask` backup (`app.bettershuffle.refresh`).
- UI:
  - Setup screen: bring-your-own Client ID, with a copy button for the redirect URI
  - Connect, Home (playlists with progress, Reshuffle now, last run log)
  - Playlist picker (playlists Kai doesn't own are greyed out), source detail (most skipped, new round, stop shuffling)
  - Settings, and car trigger instructions
- `BetterShuffleTests/ShuffleEngineTests.swift`: checks spacing, seed, weights, section order and the new-song boost.
- **Bring-your-own Client ID** was chosen so the app can be published later despite Spotify's 5-user limit.

## Where things are now

- Kai has a **fresh macOS VM**: VMware Workstation on his AMD Windows PC, booted via OpenCore (OC4VM), running Tahoe.
- **Next steps** (already given to Kai):
  1. Give the VM ≥ 120 GB free disk, 12–16 GB RAM and 4+ cores.
  2. ~~Sign in with an Apple ID.~~ Doesn't work in the VM; see Signing above.
  3. Install Xcode from the App Store, or the .xip from developer.apple.com. Then run `sudo xcodebuild -license accept`.
  4. Install Homebrew, then `brew install xcodegen`.
  5. Unzip the project, run `xcodegen generate`, then `open BetterShuffle.xcodeproj`.
  6. **First compile**: pick an iPhone simulator destination and press ⌘B. That compiles without signing. Done: it built, and the Simulator does run in the VM.
  7. Signing: add the Apple ID in Xcode, set the team, and change the bundle ID from `com.example.bettershuffle`.
  8. Connect the iPhone through VMware (VM → Removable Devices → Apple iPhone → Connect). Trust the computer, turn on Developer Mode and restart, then ⌘R. With a free account, also trust the developer under Settings → General → VPN & Device Management.
- **Free Apple ID**: the app stops opening after 7 days until it's re-run from Xcode. The paid program (about A$149 a year) removes that.

## Compile-risk spots to check first if errors come up

- `@Environment(\.webAuthenticationSession).authenticate(using:callbackURLScheme:)` in `UI/SetupViews.swift`. It may be deprecated in newer SDKs (a warning only), or the signature may differ.
- `.result(dialog: "\(summary)")` in `ReshuffleIntent.swift`.
- `Scene.onChange(of:)` and `.backgroundTask(.appRefresh(...))` in `BetterShuffleApp.swift`.
- Concurrency warnings: Swift 5 mode is set on purpose to avoid Swift 6 strict-concurrency errors.
- Closures that destructure tuples in `ForEach` and `zip(...).filter { $0... $1... }` in the tests.

## Later and optional

- Publishing: App Store review may question requiring a Spotify developer account (explain it in the review notes); TestFlight is the easier first step. Spotify's branding rules restrict "Spotify" in the app name. Needs an app icon and a short privacy policy (all data stays on the device).
- Python version: could run on a future Home Assistant box via `shell_command` plus an hourly automation. HA's container has Python 3, and the tool needs no packages.
- Kai offered his local Qwen model (LM Studio, via the local-offload skill). It was judged a poor fit for this work: a few tightly coupled files with no compiler available. It also needs a shell on Kai's PC.

## Source code

- Both zips were delivered in the original chat: `better-shuffle.zip` and `BetterShuffleiOS.zip`.
- All source files are also saved as docs in the **Better Shuffle** claude.ai Project, under `src/python/` and `src/ios/`.
