#!/bin/bash
set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
INSTALL_APP=false
LAUNCH_APP=false
NATIVE_BUILD="${DOPPIKO_NATIVE_BUILD:-false}"
SIGN_IDENTITY="${DOPPIKO_SIGN_IDENTITY:-}"
if [ -z "$SIGN_IDENTITY" ]; then
    SIGN_IDENTITY="$(/usr/bin/security find-identity -v -p codesigning | /usr/bin/awk '/Apple Development:/ { print $2; exit }')"
fi
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
if [ -f /Library/Developer/CommandLineTools/usr/include/swift/module.modulemap ] && \
   [ -f /Library/Developer/CommandLineTools/usr/include/swift/bridging.modulemap ]; then
    NATIVE_BUILD=true
fi
for arg in "$@"; do
    case "$arg" in
        --install) INSTALL_APP=true ;;
        --launch) INSTALL_APP=true; LAUNCH_APP=true ;;
        --native) NATIVE_BUILD=true ;;
        --help|-h)
            cat <<'HELP'
Build Doppiko.app with the macOS Command Line Tools.

Usage: ./scripts/build.sh [--install] [--launch] [--native]
  --install  Install in ~/Applications; preserve the previous Doppiko build.
  --launch   Install and launch the app.
  --native   Compile this dependency-free app directly with swiftc.
HELP
            exit 0
            ;;
        *) printf 'Unknown option: %s\n' "$arg" >&2; exit 2 ;;
    esac
done

cd "$PROJECT_ROOT"
printf 'Building Doppiko…\n'
if [ -n "${DOPPIKO_EXECUTABLE:-}" ]; then
    BIN_PATH="$DOPPIKO_EXECUTABLE"
elif [ "$NATIVE_BUILD" = true ]; then
    # Avoid SwiftPM's xcodebuild SDK discovery on incomplete CLT upgrades.
    # This executable has no external package dependencies.
    BIN_PATH="$PROJECT_ROOT/.build/native-release/Doppiko"
    mkdir -p "$(dirname "$BIN_PATH")"
    "$PROJECT_ROOT/scripts/swift.sh" compile \
        -target "$(uname -m)-apple-macosx14.0" \
        -parse-as-library -emit-executable -whole-module-optimization -O \
        "$PROJECT_ROOT"/Sources/Doppiko/*.swift -o "$BIN_PATH"
else
    "$PROJECT_ROOT/scripts/swift.sh" build --configuration release --jobs 2
    BIN_DIR="$("$PROJECT_ROOT/scripts/swift.sh" build --configuration release --show-bin-path)"
    BIN_PATH="$BIN_DIR/Doppiko"
fi
BIN_DIR="$(dirname "$BIN_PATH")"
if [ ! -x "$BIN_PATH" ]; then
    printf 'The Doppiko executable was not produced.\n' >&2
    exit 1
fi

# The launcher is a separate, permission-free process. Compile the same pure
# chord policy used by the app tests; do not duplicate it or link the main app.
HELPER_BIN="$PROJECT_ROOT/.build/native-release/DoppikoHotkeyHelper"
mkdir -p "$(dirname "$HELPER_BIN")"
if [ ! -x "$HELPER_BIN" ] || \
   [ "$PROJECT_ROOT/Sources/DoppikoHotkeyHelper/main.swift" -nt "$HELPER_BIN" ] || \
   [ "$PROJECT_ROOT/Sources/Doppiko/HotkeyLaunchPolicy.swift" -nt "$HELPER_BIN" ] || \
   [ "$PROJECT_ROOT/Sources/Doppiko/ActivationChord.swift" -nt "$HELPER_BIN" ]; then
    "$PROJECT_ROOT/scripts/swift.sh" compile \
        -target "$(uname -m)-apple-macosx14.0" \
        -parse-as-library -emit-executable -whole-module-optimization -O \
        "$PROJECT_ROOT/Sources/DoppikoHotkeyHelper/main.swift" \
        "$PROJECT_ROOT/Sources/Doppiko/HotkeyLaunchPolicy.swift" \
        "$PROJECT_ROOT/Sources/Doppiko/ActivationChord.swift" \
        -o "$HELPER_BIN"
fi

# A small CPU-only worker is bundled; the optional 31 MB wake model downloads
# only after voice activation selects this fallback. Runtime sources/tools are
# checksum-pinned and cached locally by the setup script.
python3 "$PROJECT_ROOT/scripts/setup-wake-runtime.py" --runtime-only > "$PROJECT_ROOT/.build/wake-runtime-setup.json"
WAKE_HELPER_BIN="$PROJECT_ROOT/.build/wake-runtime/1.8.3/DoppikoWakeHelper"
if [ ! -x "$WAKE_HELPER_BIN" ]; then
    printf 'The local voice activation worker was not produced.\n' >&2
    exit 1
fi

mkdir -p "$PROJECT_ROOT/dist"
BUILD_STAGE="$(mktemp -d "$PROJECT_ROOT/dist/.Doppiko.build.XXXXXX")"
INSTALL_STAGE=""
cleanup() {
    if [ -n "$BUILD_STAGE" ] && [ -d "$BUILD_STAGE" ]; then
        rm -rf "$BUILD_STAGE"
    fi
    if [ -n "$INSTALL_STAGE" ] && [ -d "$INSTALL_STAGE" ]; then
        rm -rf "$INSTALL_STAGE"
    fi
}
trap cleanup EXIT

APP_STAGE="$BUILD_STAGE/Doppiko.app"
mkdir -p "$APP_STAGE/Contents/MacOS" "$APP_STAGE/Contents/Resources" "$APP_STAGE/Contents/Helpers"
cp "$BIN_PATH" "$APP_STAGE/Contents/MacOS/Doppiko"
cp "$HELPER_BIN" "$APP_STAGE/Contents/Helpers/DoppikoHotkeyHelper"
python3 "$PROJECT_ROOT/scripts/setup-agent-desktop.py" "$APP_STAGE/Contents/Helpers"
cp "$WAKE_HELPER_BIN" "$APP_STAGE/Contents/Helpers/DoppikoWakeHelper"
CUA_DRIVER_REUSED=false
INSTALLED_CUA_DRIVER="$HOME/Applications/Doppiko.app/Contents/Helpers/cua-driver"
if [ -x "$INSTALLED_CUA_DRIVER" ] && /usr/bin/codesign --verify --strict "$INSTALLED_CUA_DRIVER" >/dev/null 2>&1; then
    # The pinned driver is unchanged between app builds. Reuse its already
    # verified signature instead of extracting and re-signing a 27 MB binary.
    /bin/cp -c "$INSTALLED_CUA_DRIVER" "$APP_STAGE/Contents/Helpers/cua-driver"
    CUA_DRIVER_REUSED=true
else
    python3 "$PROJECT_ROOT/scripts/setup-cua-driver.py" "$APP_STAGE/Contents/Helpers/cua-driver"
fi
cp "$PROJECT_ROOT/Info.plist" "$APP_STAGE/Contents/Info.plist"
/usr/bin/plutil -lint "$APP_STAGE/Contents/Info.plist"

# Keep generated and raw resources in the standard macOS resources directory.
# The current app uses system symbols and does not call SwiftPM's Bundle.module.
for resource_bundle in "$BIN_DIR"/*.bundle; do
    if [ -d "$resource_bundle" ]; then
        /usr/bin/ditto "$resource_bundle" "$APP_STAGE/Contents/Resources/$(basename "$resource_bundle")"
    fi
done
if [ -d "$PROJECT_ROOT/Sources/Doppiko/Resources" ]; then
    /usr/bin/ditto "$PROJECT_ROOT/Sources/Doppiko/Resources" "$APP_STAGE/Contents/Resources"
fi

ICON_CACHE="$PROJECT_ROOT/.build/AppIcon.icns"
ICON_TOOL="$PROJECT_ROOT/scripts/make-icon.swift"
ICON_MARKER="$PROJECT_ROOT/Sources/Doppiko/DoppikoMarker.swift"
if [ ! -s "$ICON_CACHE" ] || [ "$ICON_TOOL" -nt "$ICON_CACHE" ] || [ "$ICON_MARKER" -nt "$ICON_CACHE" ]; then
    "$PROJECT_ROOT/scripts/swift.sh" compile -parse-as-library "$ICON_TOOL" "$ICON_MARKER" -o "$BUILD_STAGE/make-icon"
    "$BUILD_STAGE/make-icon" "$ICON_CACHE"
fi
cp "$ICON_CACHE" "$APP_STAGE/Contents/Resources/AppIcon.icns"
/usr/bin/codesign --force --sign "$SIGN_IDENTITY" --timestamp=none \
    --identifier app.doppiko.hotkey-helper "$APP_STAGE/Contents/Helpers/DoppikoHotkeyHelper"
/usr/bin/codesign --force --sign "$SIGN_IDENTITY" --timestamp=none --identifier app.doppiko.wake-helper "$APP_STAGE/Contents/Helpers/DoppikoWakeHelper"
if [ "$CUA_DRIVER_REUSED" = true ]; then
    /usr/bin/codesign --verify --strict "$APP_STAGE/Contents/Helpers/cua-driver"
else
    /usr/bin/codesign --force --sign "$SIGN_IDENTITY" --timestamp=none --identifier app.doppiko.cua-driver "$APP_STAGE/Contents/Helpers/cua-driver"
fi
for helper in agent-desktop agent-desktop-macos-helper; do
    /usr/bin/codesign --force --sign "$SIGN_IDENTITY" --timestamp=none --identifier "app.doppiko.$helper" "$APP_STAGE/Contents/Helpers/$helper"
    /usr/bin/codesign --verify --strict "$APP_STAGE/Contents/Helpers/$helper"
done
/usr/bin/codesign --verify --strict "$APP_STAGE/Contents/Helpers/cua-driver"
/usr/bin/codesign --force --sign "$SIGN_IDENTITY" --timestamp=none "$APP_STAGE"
/usr/bin/codesign --verify --strict "$APP_STAGE/Contents/Helpers/DoppikoHotkeyHelper"
/usr/bin/codesign --verify --strict --verbose=1 "$APP_STAGE"

APP_OUTPUT="$PROJECT_ROOT/dist/Doppiko.app"
if [ -e "$APP_OUTPUT" ]; then
    OUTPUT_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP_OUTPUT/Contents/Info.plist" 2>/dev/null || true)"
    if [ "$OUTPUT_ID" != "app.doppiko.desktop" ]; then
        printf 'Refusing to replace an unrelated item: %s\n' "$APP_OUTPUT" >&2
        exit 1
    fi
    # This is a generated output of the same app, replaced only after staging
    # and signature verification have completed successfully.
    mv "$APP_OUTPUT" "$BUILD_STAGE/previous-output.app"
fi
mv "$APP_STAGE" "$APP_OUTPUT"
printf 'Built: %s\n' "$APP_OUTPUT"

if [ "$INSTALL_APP" = true ]; then
    APPS_DIR="$HOME/Applications"
    mkdir -p "$APPS_DIR"
    INSTALL_STAGE="$(mktemp -d "$APPS_DIR/.Doppiko.install.XXXXXX")"
    /bin/cp -cRp "$APP_OUTPUT" "$INSTALL_STAGE/Doppiko.app"
    /usr/bin/codesign --verify --strict "$INSTALL_STAGE/Doppiko.app"
    INSTALLED_APP="$APPS_DIR/Doppiko.app"
    BACKUP_APP=""
    if [ -e "$INSTALLED_APP" ]; then
        EXISTING_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$INSTALLED_APP/Contents/Info.plist" 2>/dev/null || true)"
        if [ "$EXISTING_ID" != "app.doppiko.desktop" ]; then
            printf 'Refusing to replace an unrelated app: %s\n' "$INSTALLED_APP" >&2
            exit 1
        fi
        BACKUP_DIR="$APPS_DIR/Doppiko Builds"
        mkdir -p "$BACKUP_DIR"
        BACKUP_APP="$BACKUP_DIR/Doppiko-$(date '+%Y%m%d-%H%M%S')-$$.app"
        mv "$INSTALLED_APP" "$BACKUP_APP"
    fi
    if ! mv "$INSTALL_STAGE/Doppiko.app" "$INSTALLED_APP"; then
        if [ -n "$BACKUP_APP" ] && [ -e "$BACKUP_APP" ]; then
            mv "$BACKUP_APP" "$INSTALLED_APP"
        fi
        printf 'Installation failed; the previous app was restored.\n' >&2
        exit 1
    fi
    printf 'Installed: %s\n' "$INSTALLED_APP"
    if [ -n "$BACKUP_APP" ]; then
        printf 'Previous build: %s\n' "$BACKUP_APP"
    fi
    if ! /bin/bash "$PROJECT_ROOT/scripts/refresh-installed-app.sh"; then
        printf 'Installed, but could not finish refreshing the Desktop shortcut or moving older copies.\n' >&2
    fi
    if [ "$LAUNCH_APP" = true ]; then
        while read -r running_pid running_command; do
            if [ "$running_command" = "$INSTALLED_APP/Contents/MacOS/Doppiko" ]; then
                kill -TERM "$running_pid" 2>/dev/null || true
            fi
        done < <(/bin/ps -axo pid=,command=)
        sleep 0.3
        /usr/bin/open "$INSTALLED_APP"
        printf 'Launched Doppiko.\n'
    fi
fi
