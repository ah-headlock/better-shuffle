# Better Shuffle

A better shuffle for Spotify. It keeps a properly shuffled copy of the playlists you
choose, remembers what you've heard, and doesn't repeat a song until you've been
through the whole playlist.

It's a small Windows app. You need Spotify Premium.

## What it does

- **No repeats.** Every song gets a turn before any comes back, even if that takes
  weeks of listening. Then a new round starts.
- **Spreads artists out.** Songs by the same artist are kept at least 4 apart, and
  songs from the same album at least 2 apart. An artist who makes up a big part of
  the playlist gets a smaller gap.
- **Brings the right songs forward.** Songs you've just added, or haven't heard in a
  long time, tend to come up sooner.
- **Learns from your skips.** Songs you skip get pushed back. Skip one often enough
  and it goes to the very end.
- **Stays out of your way.** It doesn't change a playlist while you're listening to it.
  The song you stopped on stays at the top, so you can pick up where you left off.

Your original playlists are never changed.

## How it works

Spotify doesn't let other apps replace its shuffle button. So Better Shuffle does the
shuffling itself and saves the result as a normal playlist, such as
"Road Trip (Better Shuffle)". You play that copy **with Spotify's shuffle turned off**,
on any device.

By default, once automatic reshuffling is on, it does this every 30 minutes:

1. **Reads your history.** Spotify provides your last 50 plays.
2. **Works out what you heard and skipped.** Spotify only lists songs that finish. If
   you go from song 7 to song 10 in the copy, you skipped 8 and 9. A jump of more than
   5 songs counts as you choosing a song, not skipping.
3. **Reshuffles if something changed**, or if it's been a day. The new order is:
   1. songs you haven't heard this round
   2. songs you have heard this round
   3. songs you keep skipping

It waits until 20 minutes after you stop listening before it changes anything.

## Getting started

1. Download `BetterShuffle.exe` from this repository's **Releases** page and open it.
   It runs on Windows 10 and 11, with nothing else to install.
2. Windows may warn you about it, because the app isn't signed. If you're happy to
   run it, choose **More info**, then **Run anyway**.
3. Follow the setup steps in the app. Spotify asks everyone who uses a tool like this
   to register it under their own account and get a free **Client ID**. It takes about
   five minutes, and you only do it once.
4. Choose **Add a playlist**. The shuffled copy appears in your Spotify library.
5. In **Settings**, set **Reshuffle automatically** to every 30 minutes.
6. In Spotify, open the copy, turn shuffle off (including Smart Shuffle), and play.

## Settings

| Setting | Default | What it does |
|---|---|---|
| Songs between the same artist | 4 | The smallest gap between two songs by one artist |
| Songs between the same album | 2 | The smallest gap between two songs from one album |
| Songs in the copy | 500 | How long the shuffled playlist can be |
| Skips before a song goes to the end | 3 | 0 means never. Hearing a song through cancels half a skip |
| Minutes to wait after you stop listening | 20 | How long it leaves the playlist alone |

## Good to know

- **The PC has to be on**, with you logged in, for automatic reshuffling. Spotify only
  keeps your last 50 plays, so a long gap can miss some.
- **It only works with playlists you own or collaborate on**, plus Liked Songs. That's a
  Spotify rule. For anyone else's playlist, copy the songs into one of your own first.
- **Offline plays count later**, once your phone reconnects and Spotify updates your history.
- **To stop**, choose **Stop shuffling**. You can delete the copy at the same time.

## Privacy

Your settings, Spotify login and listening history are stored on your PC, in
`%LOCALAPPDATA%\BetterShuffle`. There's no Better Shuffle server: the app talks directly
to Spotify. Its window also loads a font from Google Fonts.

## For developers

| Folder | What's in it |
|---|---|
| [`python/`](python/) | The Windows app and a command-line version for Windows, Mac and Linux. Python 3.10+, standard library only |
| [`ios/`](ios/) | An iPhone version in SwiftUI. It runs in the iPhone simulator but hasn't been released |

- **Build the exe:** run `python\build.bat` on Windows. The result is `python\dist\BetterShuffle.exe`.
- **Run the tests:** in `python/`, run `python -m unittest test_simulation -v`. They
  simulate a month of listening against a stand-in for Spotify.

Each folder has its own README with more detail.

---

Better Shuffle isn't made or endorsed by Spotify.
