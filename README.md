# AlfredTweaks

Small tweaks for Alfred 6, injected as dylibs and driven from a native
**Tweaks** tab in Alfred Preferences (below Advanced).

## Tweaks

Each tweak is a card in the pane with its own switch. Tweaks default to off;
flipping the switch edits `tweaks.<id>.enabled` in the config file and the
filter process picks it up on the next search.

The tab icon is set in the config: `sparkle` (the hand-drawn mockup glyph) or
one of `sf.sparkles`, `sf.star`, `sf.bolt`, `sf.tools`, `sf.gear`, `sf.bulb`,
`sf.flag` (filled, bold SF Symbols). `tabIconSize` (16–56) and
`tabIconOffsetX` / `tabIconOffsetY` (−24…24) place it. Icons above ~40 pt overlap
the tab label.

### Finder path in the ⌘ subtitle

While a file result is selected, holding ⌘ normally replaces the subtitle with
`Reveal file in Finder` (or `Open in Finder` for folders). This tweak appends
the result's path, tilde-abbreviated:

```
Reveal file in Finder ~/Desktop/folder/pizza.txt
```

It hooks `-[AlfredDefaultResultsView replaceQueryPlaceholder:withText:]`, the
last step before the modifier label reaches the subtitle field, so Alfred's own
font, colour and truncation still apply. Enable it with
`tweaks.revealPath.enabled`; fallback labels such as `Search for '…' in Finder`
are left untouched.

### File search depth filter

Filters Alfred's file-search results by folder depth and by excluded path
components, so `node_modules`, `build`, `.git` and similar trees stop crowding
out real results.

### Hide folder contents

Drops everything inside the folders you list while keeping the folders
themselves in results, so a media library or archive never contributes items
but the folder is still one search away.

Alfred can't do this on its own: its metadata callers only support an include
scope, the `alfred:ignore` tag isn't recursive, and Spotlight Privacy hides the
folder as well as its contents. This tweak has its own switch, so it works with
the depth filter off. Turn it on, then add folders with **Add Folder…** in the
Tweaks pane, or list absolute paths under `hiddenFolders`.

A path is dropped only when it is strictly inside one of the folders; the
folder itself is always kept. Hidden folders win over `allowPrefixes`, since
the folder was chosen explicitly.

## Hooks

Filter (`libAlfredDepthFilter.dylib`, main Alfred process):

- `-[AlfredMetadataQuerier calculateLimit]` — returns the original limit times
  `headroomMultiplier`, so deep files cannot exhaust `MDQuerySetMaxCount` before
  the filter runs.
- `-[AlfredMetadataQuerier updateResults:scopeFolderMatchTerms:]` — brackets the
  query with a thread-local scope.
- `MDQueryGetResultCount` / `MDQueryGetResultAtIndex` — patched in the Alfred
  Framework `__got`, so only the file-search query is filtered while it
  enumerates. The folder browser's own queries are untouched.
- `-[AlfredMetadataQuerier notifyObservers:]` — legacy second pass; filters the
  same results if they reach it.
- `-[AlfredDefaultResultsView replaceQueryPlaceholder:withText:]` — appends the
  tilde-abbreviated file path to the ⌘ modifier label (reveal-path tweak).

Nothing else is touched: snippets, clipboard, workflows, web searches and app
launching use other paths.

UI (`libAlfredTweaksUI.dylib`, Alfred Preferences process):

- `-[AlfredPreferencesTabBarView prepareTabBarForLaunch]` — after Alfred builds
  its sidebar, adds a `tweaks` item with
  `addItemWithID:label:imageName:contentClass:` and moves it directly below
  `advanced`.
- `ATTweaksViewController` — the pane, conforming to the `AlfredPreferencesTab`
  protocol (`-view`).
- `-[AlfredPreferencesTabBarItem drawRect:]` — paints the tab's sparkles glyph.
  Alfred's style kit has no such image name, so the item is created with a name
  that resolves to nothing and the glyph is drawn over the item's icon slot.

## Config

`~/.config/alfred-depth-filter.json`, created on first search, reloaded on mtime
change (checked at most every 200 ms). The Tweaks pane edits this file.

```json
{
  "tweaks": {
    "depthFilter": { "enabled": false },
    "revealPath": { "enabled": false },
    "hideContents": { "enabled": false }
  },
  "tabIcon": "sparkle",
  "tabIconSize": 30,
  "tabIconOffsetX": 0,
  "tabIconOffsetY": 0,
  "maxDepth": 4,
  "rootOverrides": [{ "path": "/Users/you/Code", "maxDepth": 5, "relative": false }],
  "excludeEnabled": true,
  "excludePathComponents": ["node_modules", ".git", "Pods", ".venv", "__pycache__", "target"],
  "hiddenFolders": ["/Users/you/Music/Library"],
  "allowPrefixes": ["/Applications", "/System/Applications"],
  "headroomMultiplier": 8,
  "debugLog": false
}
```

`maxDepth` counts from `/`: `/Users/you` is 2, `/Users/you/file.txt` is 3.
`rootOverrides` use an absolute depth unless `"relative": true`, which counts
from that folder. `allowPrefixes` always win; paths under them are never dropped.
`tweaks.depthFilter.enabled` is the filter's switch and starts `false`, so a
fresh install changes nothing until it is turned on. `hiddenFolders` are
absolute paths; `tweaks.hideContents.enabled` applies them independently of
the depth filter. A top-level `"enabled"`
from older configs is still honored as a fallback. `excludeEnabled: false`
keeps depth filtering but ignores the component list.
`ALFRED_DEPTH_FILTER_CONFIG` overrides the path (used by the tests).

## Build and install

```sh
make            # build/libAlfredDepthFilter.dylib, build/libAlfredTweaksUI.dylib
make test       # path logic + swizzle tests
make ui-test    # renders the pane to /tmp/alfred-tweaks-pane.png
scripts/install.sh
```

`install.sh` backs up the app to `~/Library/Application Support/alfred-depth-filter/`,
adds `LC_LOAD_DYLIB` entries to `Contents/MacOS/Alfred` and to
`Contents/Preferences/Alfred Preferences.app/Contents/MacOS/Alfred Preferences`
(arm64 slice only, header padding only), then re-signs ad-hoc deepest-first with
the original entitlements.

## Runtime files

- `~/.config/alfred-depth-filter.json` — settings.
- `/tmp/alfred-depth-filter.log` — per-result keep/drop when `debugLog` is on.
- `/tmp/alfred-depth-filter.stats.json` — last query's kept/total, written by the filter.
- `/tmp/alfred-tweaks-ui.log` — UI dylib install/injection notes.

## Caveats

- Re-signing changes the cdhash: re-grant Accessibility and Full Disk Access.
- The installed Alfred is an ad-hoc signed repack that already loads
  `macked.app.dylib`. That dylib stays untouched, but it hooks the same framework.
- Updates overwrite the patch; run `scripts/uninstall.sh` first.
- No Hardened Runtime on this binary, so no library-validation problem. If Alfred
  is ever signed properly again, re-signing to inject also drops the Developer ID.
