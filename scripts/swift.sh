#!/bin/bash
set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SWIFT_BIN="${DOPPIKO_SWIFT:-$(command -v swift)}"
SWIFT_SDK="${DOPPIKO_SDK:-}"
DOPPIKO_DEVELOPER_DIR="${DEVELOPER_DIR:-}"

# Some upgraded Command Line Tools installations contain two SwiftBridging
# module maps. Prefer a complete installed Xcode toolchain and its matching SDK
# for this process; never modify CLT, xcode-select, or the global module cache.
if [ -z "${DOPPIKO_SWIFT:-}" ] && \
   [ -f /Library/Developer/CommandLineTools/usr/include/swift/module.modulemap ] && \
   [ -f /Library/Developer/CommandLineTools/usr/include/swift/bridging.modulemap ]; then
    for xcode_app in /Applications/Xcode.app /Applications/Xcode-15.4.0.app; do
        candidate_developer="$xcode_app/Contents/Developer"
        candidate_swift="$candidate_developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift"
        candidate_sdk="$candidate_developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"
        if [ -x "$candidate_swift" ] && [ -d "$candidate_sdk" ]; then
            SWIFT_BIN="$candidate_swift"
            SWIFT_SDK="$candidate_sdk"
            DOPPIKO_DEVELOPER_DIR="$candidate_developer"
            break
        fi
    done
fi

if [ -z "$SWIFT_SDK" ]; then
    SWIFT_SDK="$(xcrun --sdk macosx --show-sdk-path)"
fi
SWIFTC_BIN="$(dirname "$SWIFT_BIN")/swiftc"
MODULE_CACHE="${DOPPIKO_MODULE_CACHE:-}"
CACHE_HINT="$PROJECT_ROOT/.build/module-cache-location"
if [ -z "$MODULE_CACHE" ] && [ -f "$CACHE_HINT" ] && [ -O "$CACHE_HINT" ]; then
    hinted_cache="$(cat "$CACHE_HINT")"
    if [ -d "$hinted_cache" ] && [ -O "$hinted_cache" ] && [ -w "$hinted_cache" ]; then
        MODULE_CACHE="$hinted_cache"
    fi
fi
MODULE_CACHE="${MODULE_CACHE:-$PROJECT_ROOT/.build/module-cache}"
mkdir -p "$MODULE_CACHE"
export SDKROOT="$SWIFT_SDK"
if [ -n "$DOPPIKO_DEVELOPER_DIR" ]; then
    export DEVELOPER_DIR="$DOPPIKO_DEVELOPER_DIR"
fi
export SWIFT_EXEC="$SWIFTC_BIN"

# A build launched by a background automation host can otherwise inherit its
# severe CPU/I/O throttling. This affects only this compiler and its children;
# it does not alter system settings or the running Doppiko app.
DOPPIKO_SWIFT_RUNNER=()
if [ -x /usr/sbin/taskpolicy ] && [ "${DOPPIKO_BUILD_BACKGROUND:-false}" != true ]; then
    DOPPIKO_SWIFT_RUNNER=(/usr/sbin/taskpolicy -a)
fi

case "${1:-}" in
    compile)
        shift
        exec "${DOPPIKO_SWIFT_RUNNER[@]}" "$SWIFTC_BIN" -sdk "$SWIFT_SDK" -module-cache-path "$MODULE_CACHE" "$@"
        ;;
    build|test)
        action="$1"
        shift
        exec "${DOPPIKO_SWIFT_RUNNER[@]}" "$SWIFT_BIN" "$action" --sdk "$SWIFT_SDK" --disable-index-store \
            -Xswiftc -module-cache-path -Xswiftc "$MODULE_CACHE" "$@"
        ;;
    package)
        exec "${DOPPIKO_SWIFT_RUNNER[@]}" "$SWIFT_BIN" "$@" --sdk "$SWIFT_SDK"
        ;;
    *)
        exec "${DOPPIKO_SWIFT_RUNNER[@]}" "$SWIFT_BIN" -sdk "$SWIFT_SDK" -module-cache-path "$MODULE_CACHE" "$@"
        ;;
esac
