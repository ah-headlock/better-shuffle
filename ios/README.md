# Better Shuffle for iOS

A native iPhone app version of Better Shuffle. It keeps a shuffled copy of the
Spotify playlists you choose. Play the copy with Spotify's shuffle **off**:

- No repeats until you've heard the whole playlist (it remembers across drives)
- The same artist kept 4 songs apart and the same album 2 apart
- New songs and songs you haven't heard in a while come up sooner
- Skipped songs get pushed back, and after 3 net skips go to the end
- Reshuffles automatically when you get out of the car (Shortcuts automation)

Everything runs on the phone. No server needed.

## What you need

- A Mac with **Xcode 15 or later** (iOS 17 SDK). A macOS VM works. Note that
  Apple's licence only allows macOS VMs on Apple hardware.
- An iPhone on iOS 17+, and a cable or Wi-Fi pairing between it and the Mac.
  In a VM, the iPhone has to be passed through to the guest over USB.
- An Apple ID. A free one works, but apps you install with it **stop opening
  after 7 days** until you run them again from Xcode. The paid Apple Developer
  Program removes that, and adds TestFlight and the App Store.
- Spotify Premium (needed for Spotify Development Mode).

## Build and install

1. Install XcodeGen once: `brew install xcodegen`
2. In this folder, run `xcodegen generate`. That creates `BetterShuffle.xcodeproj`.
3. Open it. Select the **BetterShuffle** target → **Signing & Capabilities**:
   - Team: your Apple ID (a "Personal Team" is fine)
   - Bundle Identifier: change `com.example.bettershuffle` to something unique,
     e.g. `com.yourname.bettershuffle`
4. On the iPhone, turn on **Settings → Privacy & Security → Developer Mode**
   (it appears after the phone has been connected to Xcode once). Restart when asked.
5. Pick your iPhone as the run destination and press **Run** (⌘R).
6. With a free account, the first launch is blocked until you trust yourself as a
   developer: **Settings → General → VPN & Device Management** → your Apple ID → **Trust**.

To run the engine's unit tests, press **⌘U**. They check spacing, weighting,
section order and the new-song boost.

## Spotify app (one time)

In <https://developer.spotify.com/dashboard>, create an app (or reuse the one
from the Python version). Add this **Redirect URI** exactly:

```
bettershuffle-login://callback
```

Tick **Web API** and save. Copy the **Client ID** into Better Shuffle's setup
screen, then tap **Connect Spotify**. The app walks you through this too.

## Using it

1. **Add a playlist** (or Liked Songs). Spotify's 2026 rules only let apps read
   playlists you own or collaborate on. For anyone else's playlist, copy its songs
   into one of your own first.
2. It creates "*Name* (Better Shuffle)" in your Spotify library. Open it in
   Spotify, turn **shuffle off**, and play from the top once. After that, let the car resume as normal.
3. **Set up the car trigger** (instructions are in the app as well):
   Shortcuts → Automation → **+** → **CarPlay** (or **Bluetooth** → your car) →
   **Disconnects** → **Run Immediately** → New Blank Automation → add
   **Better Shuffle → Reshuffle Playlists**.

When the automation runs, it reads your recent listening history (Spotify keeps
the last 50 plays), works out what you skipped, and reshuffles. The song you
stopped on stays at #1, so when the car resumes it flows straight into songs you
haven't heard.

The app also refreshes when you open it, when you pull down on the main screen,
and occasionally in the background when iOS allows it.

## Project layout

```
project.yml                      XcodeGen project definition
BetterShuffle/
  BetterShuffleApp.swift         app entry, background refresh
  ReshuffleIntent.swift          the Shortcuts action
  Core/Models.swift              data types and settings
  Core/ShuffleEngine.swift       weighting + spacing (pure, unit-tested)
  Core/SpotifyClient.swift       Web API + PKCE login, tokens in Keychain
  Core/ShuffleController.swift   sync, skip detection, cycles, rebuild
  UI/                            SwiftUI screens
BetterShuffleTests/              engine unit tests
```

The logic is a direct port of the Python version, which was checked by a
30-day simulated-commute test: no repeats within a pass, skips detected only on
the songs actually skipped, and artist spacing held.

## If you publish it later

- **Spotify:** Development Mode allows 5 users per Client ID, and lifting that
  needs Extended Quota, which is out of reach for an indie app. That's why the
  app has each user bring their own Client ID: everyone is then the only user of
  their own Spotify app. Setup takes about five minutes, and the app explains each step.
- **App Store review** may question an app that requires users to create a
  developer account. Explain the Spotify limit in the review notes. TestFlight
  (up to 10,000 testers) is an easier first step.
- **Naming:** Spotify's branding rules restrict using "Spotify" in app names and
  icons. "Better Shuffle" is fine. Check their design guidelines before shipping.
- Before shipping, add an app icon (`Assets.xcassets`) and a privacy policy.
  Everything stays on the device, so that's a short one.

## Not compiled yet

This was written without a Mac, so it hasn't been built yet. If Xcode reports
errors on the first build, paste them in and they'll be quick fixes.
