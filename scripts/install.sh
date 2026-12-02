#!/bin/bash
# Injects the depth filter into Alfred 6.
# Modifies /Applications/Alfred 6.app in place; run scripts/uninstall.sh to restore.

set -euo pipefail

APP="/Applications/Alfred 6.app"
BIN="$APP/Contents/MacOS/Alfred"
PREF_APP="$APP/Contents/Preferences/Alfred Preferences.app"
PREF_BIN="$PREF_APP/Contents/MacOS/Alfred Preferences"
FRAMEWORKS="$APP/Contents/Frameworks"
DYLIB="libAlfredDepthFilter.dylib"
UI_DYLIB="libAlfredTweaksUI.dylib"
SUPPORT="$HOME/Library/Application Support/alfred-depth-filter"
BACKUP="$SUPPORT/Alfred 6.app.backup"
ENTITLEMENTS="$SUPPORT/entitlements.plist"
REPO="$(cd "$(dirname "$0")/.." && pwd)"

if [[ ! -d "$APP" ]]; then
    echo "Alfred 6 not found at $APP" >&2
    exit 1
fi

if pgrep -f "$BIN" >/dev/null 2>&1; then
    echo "Alfred is running. Quit it (Cmd+Q from the Alfred window) and re-run." >&2
    exit 1
fi

if pgrep -f "$PREF_BIN" >/dev/null 2>&1; then
    echo "Alfred Preferences is open. Close its window and re-run." >&2
    exit 1
fi

echo "==> Building"
make -C "$REPO" >/dev/null
[[ -f "$REPO/build/$DYLIB" ]] || { echo "build failed" >&2; exit 1; }
[[ -f "$REPO/build/$UI_DYLIB" ]] || { echo "UI build failed" >&2; exit 1; }

mkdir -p "$SUPPORT"

if [[ ! -d "$BACKUP" ]]; then
    echo "==> Backing up to $BACKUP"
    ditto "$APP" "$BACKUP"
else
    echo "==> Backup already present at $BACKUP"
fi

if [[ ! -f "$ENTITLEMENTS" ]]; then
    echo "==> Saving entitlements"
    codesign -d --entitlements :- "$APP" >"$ENTITLEMENTS" 2>/dev/null || true
fi

echo "==> Installing dylib"
cp "$REPO/build/$DYLIB" "$FRAMEWORKS/$DYLIB"
chmod 755 "$FRAMEWORKS/$DYLIB"
cp "$REPO/build/$UI_DYLIB" "$FRAMEWORKS/$UI_DYLIB"
chmod 755 "$FRAMEWORKS/$UI_DYLIB"

echo "==> Patching load commands"
python3 "$REPO/scripts/add_load_command.py" "$BIN" "@rpath/$DYLIB" --arch arm64
python3 "$REPO/scripts/add_load_command.py" "$PREF_BIN" "@rpath/$UI_DYLIB" --arch arm64

echo "==> Re-signing (ad-hoc, deepest first)"
codesign --force --sign - "$FRAMEWORKS/$DYLIB"
codesign --force --sign - "$FRAMEWORKS/$UI_DYLIB"
codesign --force --sign - --preserve-metadata=identifier "$FRAMEWORKS/Alfred Framework.framework"
codesign --force --sign - --preserve-metadata=identifier "$APP/Contents/Alfred UI/Alfred UI.app"
codesign --force --sign - --preserve-metadata=identifier "$APP/Contents/Preferences/Alfred Preferences.app"
SIGN_ARGS=(--force --sign - --preserve-metadata=identifier)
if [[ -s "$ENTITLEMENTS" ]]; then
    SIGN_ARGS+=(--entitlements "$ENTITLEMENTS")
fi
codesign "${SIGN_ARGS[@]}" "$APP"

echo "==> Verifying"
codesign --verify --strict "$APP"
otool -L "$BIN" | grep -q "$DYLIB" || { echo "load command missing" >&2; exit 1; }
otool -L "$PREF_BIN" | grep -q "$UI_DYLIB" || { echo "UI load command missing" >&2; exit 1; }

cat <<'EOF'

Injected.

Caveats:
  * The re-sign changes Alfred's cdhash, so macOS drops its Accessibility and
    Full Disk Access grants. Re-add Alfred in System Settings > Privacy & Security.
  * This Alfred is an ad-hoc signed repack that already loads an unknown
    macked.app.dylib; re-signing does not touch it, but it hooks the same
    framework and load order is not guaranteed.
  * Updating Alfred overwrites all of this. Uninstall before updating.

Config: ~/.config/alfred-depth-filter.json (created on first search)
Log:    /tmp/alfred-depth-filter.log when "debugLog": true
UI:     Alfred Preferences > Tweaks (below Advanced)
Undo:   scripts/uninstall.sh
EOF
