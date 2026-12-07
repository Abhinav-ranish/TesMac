#!/bin/bash
# Builds dist/TesMac.app and dist/TesMac.dmg on a Mac with the Xcode command-line tools.
#
#   ./scripts/build.sh                                   # ad-hoc signed, for trying it out
#   SIGN_IDENTITY="Developer ID Application: NAME (TEAMID)" ./scripts/build.sh
#   SIGN_IDENTITY="..." NOTARY_PROFILE=tesmac ./scripts/build.sh   # also notarize + staple
#
# Env: BUNDLE_ID (default com.tesmac.app), VERSION (0.1.0), UNIVERSAL=1 (arm64 + x86_64, needs full Xcode).
set -euo pipefail
cd "$(dirname "$0")/.."

BUNDLE_ID="${BUNDLE_ID:-com.tesmac.app}"
VERSION="${VERSION:-0.1.0}"
BUILD="${BUILD:-$(date +%Y%m%d%H%M)}"
SIGN_IDENTITY="${SIGN_IDENTITY:--}"

if [[ "$(uname)" != "Darwin" ]]; then
  echo "build.sh must run on macOS." >&2
  exit 1
fi

ARCH_FLAGS=()
if [[ "${UNIVERSAL:-0}" == "1" ]]; then ARCH_FLAGS=(--arch arm64 --arch x86_64); fi

echo "==> swift build (release)"
swift build -c release ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"}
BIN_DIR="$(swift build -c release ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"} --show-bin-path)"

APP="dist/TesMac.app"
rm -rf dist
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/TesMac" "$APP/Contents/MacOS/TesMac"
cp -R web "$APP/Contents/Resources/web"
sed -e "s/BUNDLE_ID/$BUNDLE_ID/" -e "s/>VERSION</>$VERSION</" -e "s/>BUILD</>$BUILD</" \
  Support/Info.plist > "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist" >/dev/null

echo "==> codesign ($SIGN_IDENTITY)"
if [[ "$SIGN_IDENTITY" == "-" ]]; then
  codesign --force --deep --sign - "$APP"
else
  codesign --force --deep --options runtime --timestamp --sign "$SIGN_IDENTITY" "$APP"
fi
codesign --verify --strict --verbose=1 "$APP"

echo "==> dmg"
STAGE="$(mktemp -d)"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname TesMac -srcfolder "$STAGE" -ov -format UDZO dist/TesMac.dmg >/dev/null
rm -rf "$STAGE"
if [[ "$SIGN_IDENTITY" != "-" ]]; then
  codesign --force --timestamp --sign "$SIGN_IDENTITY" dist/TesMac.dmg
fi

if [[ -n "${NOTARY_PROFILE:-}" ]]; then
  echo "==> notarize (keychain profile $NOTARY_PROFILE)"
  xcrun notarytool submit dist/TesMac.dmg --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple dist/TesMac.dmg
fi

echo
echo "Built $APP and dist/TesMac.dmg"
echo "Run it: open $APP"
