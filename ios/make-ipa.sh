#!/bin/bash
# Builds Better Shuffle for a real iPhone, unsigned, and saves it to the Desktop
# as BetterShuffle.ipa. No Apple Account needed: it's signed later, on Windows.
# Usage: bash make-ipa.sh [project folder]
P="$1"
if [ -z "$P" ]; then
  FOUND="$(find "$HOME" -maxdepth 6 -type d \( -path "$HOME/Library" -o -name '.Trash' \) -prune -o -type d -name BetterShuffle.xcodeproj -print 2>/dev/null)"
  N="$(printf '%s' "$FOUND" | grep -c .)"
  if [ "$N" -ne 1 ]; then
    echo "Found $N Better Shuffle projects:"; echo "$FOUND"
    echo "Run again with the right folder: bash make-ipa.sh /path/to/folder"; exit 1
  fi
  P="$(dirname "$FOUND")"
fi
if ! xcodebuild -version >/dev/null 2>&1; then
  echo "Terminal can't find Xcode. Run this, then try again:"
  echo "  sudo xcode-select -s /Applications/Xcode.app"; exit 1
fi
W="$(mktemp -d)"; LOG="$W/build.log"; OUT="$HOME/Desktop/BetterShuffle.ipa"
echo "Building $P (this can take a few minutes)..."
if ! xcodebuild -project "$P/BetterShuffle.xcodeproj" -scheme BetterShuffle -configuration Release \
  -destination 'generic/platform=iOS' -derivedDataPath "$W/dd" \
  CODE_SIGNING_ALLOWED=NO build > "$LOG" 2>&1; then
  grep "error:" "$LOG" | sort -u | head -20; tail -5 "$LOG"
  echo "Build failed. Full log: $LOG"; exit 1
fi
APP="$W/dd/Build/Products/Release-iphoneos/BetterShuffle.app"
[ -d "$APP" ] || { echo "Built, but the app wasn't where expected. Log: $LOG"; exit 1; }
mkdir "$W/Payload" && cp -R "$APP" "$W/Payload/" && cd "$W" && zip -qry new.ipa Payload && mv -f new.ipa "$OUT" \
  || { echo "Couldn't package the app."; exit 1; }
echo "Done: $OUT ($(du -h "$OUT" | cut -f1))"
