#!/bin/bash
# Restores Alfred 6 from the backup taken by install.sh.

set -euo pipefail

APP="/Applications/Alfred 6.app"
BIN="$APP/Contents/MacOS/Alfred"
PREF_BIN="$APP/Contents/Preferences/Alfred Preferences.app/Contents/MacOS/Alfred Preferences"
SUPPORT="$HOME/Library/Application Support/alfred-depth-filter"
BACKUP="$SUPPORT/Alfred 6.app.backup"

if [[ ! -d "$BACKUP" ]]; then
    echo "No backup at $BACKUP" >&2
    exit 1
fi

if pgrep -f "$BIN" >/dev/null 2>&1; then
    echo "Alfred is running. Quit it and re-run." >&2
    exit 1
fi

if pgrep -f "$PREF_BIN" >/dev/null 2>&1; then
    echo "Alfred Preferences is open. Close its window and re-run." >&2
    exit 1
fi

echo "==> Removing $APP"
rm -rf "$APP"

echo "==> Restoring from backup"
ditto "$BACKUP" "$APP"

echo "==> Verifying"
codesign --verify --strict "$APP"

echo "Restored. Re-add Accessibility / Full Disk Access for Alfred if needed."
