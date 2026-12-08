#!/bin/bash
set -euo pipefail

installed="$HOME/Applications/Doppiko.app"
desktop="$HOME/Desktop/Doppiko.app"
bundle_id() {
    /usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$1/Contents/Info.plist" 2>/dev/null
}
[ "$(bundle_id "$installed")" = app.doppiko.desktop ]
/usr/bin/codesign --verify --strict "$installed"

archive=""
move_old_copy() {
    local app="$1"
    [ -d "$app" ] && [ ! -L "$app" ] || return 0
    [ "$(bundle_id "$app" || true)" = app.doppiko.desktop ] || return 0

    while read -r pid executable; do
        if [ "$executable" = "$app/Contents/MacOS/Doppiko" ]; then
            kill -TERM "$pid" 2>/dev/null || true
        fi
    done < <(/bin/ps -axo pid=,command=)

    if [ -z "$archive" ]; then
        archive="$(mktemp -d "$HOME/.Trash/Doppiko-older.XXXXXX")"
    fi
    local destination="$archive/${app##*/}"
    if [ -e "$destination" ]; then
        destination="$(mktemp -d "$archive/copy.XXXXXX")/${app##*/}"
    fi
    /bin/mv "$app" "$destination"
    printf 'Moved old copy to Trash: %s\n' "$app"
}

move_old_copy "$desktop"
move_old_copy /Applications/Doppiko.app
for app in "$HOME/Applications/Doppiko Builds"/Doppiko-*.app; do
    move_old_copy "$app"
done

if [ -L "$desktop" ] && [ "$(readlink "$desktop")" = "$installed" ]; then
    exit 0
fi

if [ -e "$desktop" ] || [ -L "$desktop" ]; then
    printf 'Desktop shortcut not created: another item already uses %s\n' "$desktop" >&2
    exit 1
fi

ln -s "$installed" "$desktop"
printf 'Desktop shortcut: %s\n' "$desktop"
