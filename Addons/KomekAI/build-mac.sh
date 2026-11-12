#!/bin/bash
set -euo pipefail
KOMEK_ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$KOMEK_ROOT"
[ "$(uname -s)" = Darwin ] || { echo 'macOS 14+ is required.' >&2; exit 2; }
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Info.plist)"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo 'Invalid module version.' >&2; exit 2; }
ZIP_NAME="KomekAI-$VERSION-macOS.zip"
SIGN_IDENTITY="${KOMEK_SIGN_IDENTITY:-}"
if [ -z "$SIGN_IDENTITY" ]; then
  SIGN_IDENTITY="$(/usr/bin/security find-identity -v -p codesigning | /usr/bin/awk '/Developer ID Application:/ { print $2; exit }')"
fi
if [ -z "$SIGN_IDENTITY" ]; then
  SIGN_IDENTITY="$(/usr/bin/security find-identity -v -p codesigning | /usr/bin/awk '/Apple Development:/ { print $2; exit }')"
fi
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
# A standalone build keeps its own cache; in the monorepo reuse the host's
# compiler modules without introducing a runtime dependency on Doppiko.
if [ -z "${KOMEK_MODULE_CACHE:-}" ] && [ -d "$KOMEK_ROOT/../../.build/test-module-cache" ]; then
  export KOMEK_MODULE_CACHE="$KOMEK_ROOT/../../.build/test-module-cache"
fi
BIN="$KOMEK_ROOT/.build/native-release/KomekHead"
mkdir -p "$(dirname "$BIN")" dist
if [ -n "${KOMEK_EXECUTABLE:-}" ]; then
  BIN="$KOMEK_EXECUTABLE"
else
  ./scripts/swift.sh compile -target "$(uname -m)-apple-macosx14.0" \
    -parse-as-library -emit-executable -whole-module-optimization -O \
    "$KOMEK_ROOT"/Sources/KomekHead/*.swift -o "$BIN"
fi
STAGE="$(mktemp -d "$KOMEK_ROOT/dist/.Komek.build.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
APP="$STAGE/Komek.AI Head Control.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/KomekHead"
cp Info.plist "$APP/Contents/Info.plist"
ICON="$KOMEK_ROOT/.build/AppIcon.icns"
if [ ! -f "$ICON" ] || [ scripts/make-icon.swift -nt "$ICON" ]; then
  ./scripts/swift.sh scripts/make-icon.swift "$ICON"
fi
cp "$ICON" "$APP/Contents/Resources/AppIcon.icns"
/usr/bin/plutil -lint "$APP/Contents/Info.plist"
/usr/bin/codesign --force --sign "$SIGN_IDENTITY" --timestamp=none --options runtime --entitlements KomekHead.entitlements "$APP"
/usr/bin/codesign --verify --strict "$APP"
OUTPUT="$KOMEK_ROOT/dist/Komek.AI Head Control.app"
if [ -e "$OUTPUT" ]; then mv "$OUTPUT" "$STAGE/previous.app"; fi
mv "$APP" "$OUTPUT"
/usr/bin/ditto -c -k --keepParent --sequesterRsrc "$OUTPUT" "$KOMEK_ROOT/dist/$ZIP_NAME"
/usr/bin/shasum -a 256 "$KOMEK_ROOT/dist/$ZIP_NAME" | /usr/bin/awk -v name="$ZIP_NAME" '{print $1 "  " name}' > "$KOMEK_ROOT/dist/SHA256SUMS.txt"
echo "Built separate optional module: $OUTPUT"
