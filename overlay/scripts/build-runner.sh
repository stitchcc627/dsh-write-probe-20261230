#!/usr/bin/env bash
# Build the self-developed phone-control Runner (WebDriverAgent route) as an
# unsigned IPA for 全能签. Runs on macOS (GitHub Actions xcode-27 runner).
#
# The Runner is a separate XCUITest runner app: iOS does not let one app
# drive other apps from its sandbox, so automation lives in this runner and
# the main app talks to it on 127.0.0.1:8100 (WDA) / 8200 (custom protocol).
set -euo pipefail

WDA_REPO="${WDA_REPO:-https://github.com/appium/WebDriverAgent.git}"
WDA_REF="${WDA_REF:-v16.15.3}"  # pinned, as Poki does; bump deliberately
WORK="${RUNNER_WORK:-$PWD/build/runner}"
OUT="${RUNNER_OUT:-$PWD/build/PocketFishLab-Runner-unsigned.ipa}"

mkdir -p "$WORK"
if [ ! -d "$WORK/WebDriverAgent/.git" ]; then
  git clone --depth 1 --branch "$WDA_REF" "$WDA_REPO" "$WORK/WebDriverAgent" \
    || git clone "$WDA_REPO" "$WORK/WebDriverAgent"
fi
cd "$WORK/WebDriverAgent"
git fetch --depth 1 origin "$WDA_REF" 2>/dev/null && git checkout -q FETCH_HEAD || true
echo "WebDriverAgent rev: $(git rev-parse HEAD)"
# BSD license must travel with the build.
cp LICENSE "$WORK/WDA-LICENSE.txt" 2>/dev/null || true

xcodebuild build-for-testing \
  -project WebDriverAgent.xcodeproj \
  -scheme WebDriverAgentRunner \
  -destination 'generic/platform=iOS' \
  -derivedDataPath "$WORK/DerivedData" \
  ARCHS=arm64 ONLY_ACTIVE_ARCH=NO \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
  | tail -n 80

APP="$(find "$WORK/DerivedData/Build/Products" -maxdepth 2 -name 'WebDriverAgentRunner-Runner.app' | head -n 1)"
test -d "$APP" || { echo "runner app not found"; find "$WORK/DerivedData" -name '*.app' | head; exit 1; }
echo "runner app: $APP"
plutil -p "$APP/Info.plist" | grep -E 'CFBundleIdentifier|CFBundleName' || true

# Strip any embedded signatures so 全能签 can re-sign cleanly.
find "$APP" -name '_CodeSignature' -type d -prune -exec rm -rf {} +
find "$APP" -name 'embedded.mobileprovision' -delete

rm -rf "$WORK/Payload" "$OUT"
mkdir -p "$WORK/Payload"
cp -R "$APP" "$WORK/Payload/"
(cd "$WORK" && zip -qry "$OUT" Payload)
# Slim variant: drop the XCTest frameworks Xcode copied in; at runtime they
# come from the mounted Developer Disk Image. Smaller, needs DDI mounted.
SLIM="${OUT%.ipa}-slim.ipa"
rm -rf "$WORK/Payload" "$SLIM"
mkdir -p "$WORK/Payload"
cp -R "$APP" "$WORK/Payload/"
rm -rf "$WORK/Payload/"*.app/Frameworks/XCTest*.framework \
       "$WORK/Payload/"*.app/Frameworks/XC*.framework 2>/dev/null || true
find "$WORK/Payload" -name '*.dSYM' -type d -prune -exec rm -rf {} +
(cd "$WORK" && zip -qry "$SLIM" Payload)
ls -lh "$SLIM"; shasum -a 256 "$SLIM"
ls -lh "$OUT"
shasum -a 256 "$OUT"
unzip -l "$OUT" | head -30
