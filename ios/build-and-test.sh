#!/bin/bash
# Builds Better Shuffle and runs its tests inside the macOS VM.
# Usage: bash build-and-test.sh
# Installs nothing and signs nothing. The report is saved next to this script
# and copied to the clipboard.
cd "$(dirname "$0")" || exit 1
SRC="$PWD"
WORK="$HOME/BetterShuffleBuild"
REPORT="$SRC/build-report.txt"
FULL="$SRC/build-full.log"
: > "$REPORT"; : > "$FULL"

say() { echo "$*" | tee -a "$REPORT"; }
finish() {
  say ""; say "RESULT: $1"
  pbcopy < "$REPORT" 2>/dev/null && echo && echo "Report copied to the clipboard. Paste it into the chat."
  echo "Saved at: $REPORT"
  exit "$2"
}
# Errors first, then the tail for context.
show_errors() {
  grep -E "error:|warning: .*(deprecated|concurren|isolat)|XCTAssert|failed" "$1" | sort -u | head -60 | tee -a "$REPORT"
  say "--- last lines ---"; tail -15 "$1" | tee -a "$REPORT"
}

say "== Better Shuffle build report: $(date) =="
say "macOS $(sw_vers -productVersion) ($(sw_vers -buildVersion)), $(uname -m), $(sysctl -n hw.ncpu) cores"
say "Free disk: $(df -h "$HOME" | awk 'NR==2{print $4}')"

DEV="$(xcode-select -p 2>/dev/null)"
say "Developer dir: ${DEV:-none}"
if ! xcodebuild -version >/dev/null 2>&1; then
  ls -d /Applications/Xcode*.app 2>/dev/null | tee -a "$REPORT"
  say "Xcode isn't usable yet. If it's installed, run:"
  say "  sudo xcode-select -s /Applications/Xcode.app && sudo xcodebuild -license accept && sudo xcodebuild -runFirstLaunch"
  say "If not, install Xcode from the App Store or developer.apple.com first."
  finish "STOPPED: Xcode not ready" 1
fi
xcodebuild -version | tee -a "$REPORT"
xcodebuild -showsdks 2>/dev/null | grep -i "iphone" | tee -a "$REPORT"

mkdir -p "$WORK"
rsync -a --exclude build-report.txt --exclude build-full.log "$SRC/" "$WORK/" || finish "STOPPED: couldn't copy the source" 1
cd "$WORK" || finish "STOPPED: no work folder" 1

say ""; say "== 1. Engine tests (native, no Simulator) =="
swift test > /tmp/bs-test.log 2>&1; T=$?
cat /tmp/bs-test.log >> "$FULL"
if [ $T -eq 0 ]; then grep -E "Executed .* tests" /tmp/bs-test.log | tail -1 | tee -a "$REPORT"; say "TESTS PASSED"
else show_errors /tmp/bs-test.log; say "TESTS FAILED"; fi

say ""; say "== 2. iPhone app build (unsigned) =="
if ! command -v xcodegen >/dev/null; then
  for p in /opt/homebrew/bin /usr/local/bin; do [ -x "$p/xcodegen" ] && PATH="$p:$PATH"; done
fi
if ! command -v xcodegen >/dev/null; then
  say "XcodeGen isn't installed. Install Homebrew (https://brew.sh), then run: brew install xcodegen"
  finish "PARTIAL: tests exit code $T, app not built" 1
fi
xcodegen generate > /tmp/bs-gen.log 2>&1 || { cat /tmp/bs-gen.log | tee -a "$REPORT"; finish "STOPPED: XcodeGen failed" 1; }

xcodebuild -project BetterShuffle.xcodeproj -scheme BetterShuffle -configuration Debug \
  -destination 'generic/platform=iOS' -derivedDataPath "$WORK/DerivedData" \
  CODE_SIGNING_ALLOWED=NO build > /tmp/bs-build.log 2>&1; B=$?
cat /tmp/bs-build.log >> "$FULL"
if [ $B -eq 0 ]; then
  grep -E "warning:" /tmp/bs-build.log | sort -u | head -20 | tee -a "$REPORT"; say "APP BUILD SUCCEEDED"
else show_errors /tmp/bs-build.log; say "APP BUILD FAILED"
  grep -q "is not installed" /tmp/bs-build.log && say "If it says the iOS platform is missing, run: xcodebuild -downloadPlatform iOS"
fi

[ $T -eq 0 ] && [ $B -eq 0 ] && finish "ALL GOOD: ready to sign and put on the iPhone" 0
finish "tests exit code $T, app build exit code $B" 1
