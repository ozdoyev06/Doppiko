#!/bin/bash
set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
INSTALL_APP=false
LAUNCH_APP=false
QA_BUILD=false
PROFILE=release
for arg in "$@"; do
    case "$arg" in
        --install) INSTALL_APP=true ;;
        --launch) INSTALL_APP=true; LAUNCH_APP=true ;;
        --qa) QA_BUILD=true ;;
        --debug) PROFILE=debug ;;
        --help|-h)
            cat <<'HELP'
Build the native Rust Doppiko app and both Rust helpers. Requires Rust and macOS 14+.
Usage: ./scripts/build.sh [--install] [--launch] [--qa] [--debug]
  --install  Install in ~/Applications, retaining the previous signed app.
  --launch   Install and open the app; a running copy is never forcibly stopped.
  --qa       Stage a separately located signed QA app without installing it.
  --debug    Use the development profile for local verification.
HELP
            exit 0 ;;
        *) printf 'Unknown option: %s\n' "$arg" >&2; exit 2 ;;
    esac
done
if [ "$QA_BUILD" = true ] && [ "$INSTALL_APP" = true ]; then
    printf 'Use --qa without --install/--launch.\n' >&2
    exit 2
fi
cd "$PROJECT_ROOT"
export MACOSX_DEPLOYMENT_TARGET=14.0
CARGO="${DOPPIKO_CARGO:-$HOME/.cargo/bin/cargo}"
if [ ! -x "$CARGO" ]; then CARGO="$(command -v cargo)"; fi
if [ "$PROFILE" = release ]; then
    "$CARGO" build --locked --release --bins --jobs 2
else
    "$CARGO" build --locked --bins --jobs 2
fi
BIN_DIR="$PROJECT_ROOT/target/$PROFILE"
SIGN_IDENTITY="${DOPPIKO_SIGN_IDENTITY:-}"
if [ -z "$SIGN_IDENTITY" ]; then
    SIGN_IDENTITY="$(/usr/bin/security find-identity -v -p codesigning | /usr/bin/awk '/Apple Development:/ { print $2; exit }')"
fi
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
mkdir -p "$PROJECT_ROOT/dist"
BUILD_STAGE="$(mktemp -d "$PROJECT_ROOT/dist/.Doppiko.rust.XXXXXX")"
INSTALL_STAGE=""
cleanup() {
    # Only private mktemp directories created by this invocation are removed.
    if [ -n "$BUILD_STAGE" ]; then /bin/rm -rf -- "$BUILD_STAGE"; fi
    if [ -n "$INSTALL_STAGE" ]; then /bin/rm -rf -- "$INSTALL_STAGE"; fi
}
trap cleanup EXIT
APP_STAGE="$BUILD_STAGE/Doppiko.app"
mkdir -p "$APP_STAGE/Contents/MacOS" "$APP_STAGE/Contents/Helpers" "$APP_STAGE/Contents/Resources"
cp "$BIN_DIR/Doppiko" "$APP_STAGE/Contents/MacOS/Doppiko"
cp "$BIN_DIR/doppiko-hotkey" "$APP_STAGE/Contents/Helpers/DoppikoHotkeyHelper"
cp "$BIN_DIR/doppiko-wake" "$APP_STAGE/Contents/Helpers/DoppikoWakeHelper"
cp "$PROJECT_ROOT/Info.plist" "$APP_STAGE/Contents/Info.plist"
cp "$PROJECT_ROOT/Resources/AppIcon.icns" "$APP_STAGE/Contents/Resources/AppIcon.icns"
cp "$PROJECT_ROOT/THIRD_PARTY_NOTICES.md" "$APP_STAGE/Contents/Resources/THIRD_PARTY_NOTICES.md"
/usr/bin/ditto "$PROJECT_ROOT/Resources/ThirdParty" "$APP_STAGE/Contents/Resources/ThirdParty"
/usr/bin/plutil -lint "$APP_STAGE/Contents/Info.plist"
for helper in DoppikoHotkeyHelper DoppikoWakeHelper; do
    case "$helper" in
        DoppikoHotkeyHelper) identifier=app.doppiko.hotkey-helper ;;
        DoppikoWakeHelper) identifier=app.doppiko.wake-helper ;;
    esac
    /usr/bin/codesign --force --sign "$SIGN_IDENTITY" --timestamp=none --identifier "$identifier" "$APP_STAGE/Contents/Helpers/$helper"
    /usr/bin/codesign --verify --strict "$APP_STAGE/Contents/Helpers/$helper"
done
/usr/bin/codesign --force --sign "$SIGN_IDENTITY" --timestamp=none "$APP_STAGE"
/usr/bin/codesign --verify --strict --verbose=1 "$APP_STAGE"
if [ "$QA_BUILD" = true ]; then
    mkdir -p "$PROJECT_ROOT/dist/RustQA"
    APP_OUTPUT="$PROJECT_ROOT/dist/RustQA/Doppiko.app"
else
    APP_OUTPUT="$PROJECT_ROOT/dist/Doppiko.app"
fi
if [ -e "$APP_OUTPUT" ]; then
    OUTPUT_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP_OUTPUT/Contents/Info.plist" 2>/dev/null || true)"
    [ "$OUTPUT_ID" = app.doppiko.desktop ] || { printf 'Unrelated output: %s\n' "$APP_OUTPUT" >&2; exit 1; }
    mv "$APP_OUTPUT" "$BUILD_STAGE/previous-output.app"
fi
mv "$APP_STAGE" "$APP_OUTPUT"
printf 'Built: %s\n' "$APP_OUTPUT"
if [ "$INSTALL_APP" = true ]; then
    APPS_DIR="$HOME/Applications"
    mkdir -p "$APPS_DIR"
    INSTALL_STAGE="$(mktemp -d "$APPS_DIR/.Doppiko.rust.XXXXXX")"
    /usr/bin/ditto "$APP_OUTPUT" "$INSTALL_STAGE/Doppiko.app"
    /usr/bin/codesign --verify --strict "$INSTALL_STAGE/Doppiko.app"
    INSTALLED_APP="$APPS_DIR/Doppiko.app"
    BACKUP_APP=""
    if [ -e "$INSTALLED_APP" ]; then
        EXISTING_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$INSTALLED_APP/Contents/Info.plist" 2>/dev/null || true)"
        [ "$EXISTING_ID" = app.doppiko.desktop ] || { printf 'Unrelated app: %s\n' "$INSTALLED_APP" >&2; exit 1; }
        BACKUP_DIR="$APPS_DIR/Doppiko Builds"
        mkdir -p "$BACKUP_DIR"
        BACKUP_APP="$BACKUP_DIR/Doppiko-Rust-before-$(date '+%Y%m%d-%H%M%S')-$$.app"
        mv "$INSTALLED_APP" "$BACKUP_APP"
    fi
    if ! mv "$INSTALL_STAGE/Doppiko.app" "$INSTALLED_APP"; then
        if [ -n "$BACKUP_APP" ]; then mv "$BACKUP_APP" "$INSTALLED_APP"; fi
        exit 1
    fi
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$INSTALLED_APP"
    printf 'Installed: %s\n' "$INSTALLED_APP"
    if [ -n "$BACKUP_APP" ]; then printf 'Previous app retained: %s\n' "$BACKUP_APP"; fi
    if [ "$LAUNCH_APP" = true ]; then /usr/bin/open "$INSTALLED_APP"; fi
fi
