# AlfredTweaks

Small tweaks for Alfred 6, injected as dylibs and driven from a native
**Tweaks** tab in Alfred Preferences (below Advanced).

## Tweaks

### File search depth filter

Filters Alfred's file-search results by folder depth and by excluded path
components, so `node_modules`, `build`, `.git` and similar trees stop crowding
out real results.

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

Nothing else is touched: snippets, clipboard, workflows, web searches and app
launching use other paths.

UI (`libAlfredTweaksUI.dylib`, Alfred Preferences process):

- `-[AlfredPreferencesTabBarView prepareTabBarForLaunch]` — after Alfred builds
  its sidebar, adds a `tweaks` item with
  `addItemWithID:label:imageName:contentClass:` and moves it directly below
  `advanced`.
- `ATTweaksViewController` — the pane, conforming to the `AlfredPreferencesTab`
  protocol (`-view`).

## Config

`~/.config/alfred-depth-filter.json`, created on first search, reloaded on mtime
change (checked at most every 200 ms). The Tweaks pane edits this file.

```json
{
  "enabled": true,
  "maxDepth": 4,
  "rootOverrides": [{ "path": "/Users/you/Code", "maxDepth": 5, "relative": false }],
  "excludeEnabled": true,
  "excludePathComponents": ["node_modules", ".git", "Pods", ".venv", "__pycache__", "target"],
  "allowPrefixes": ["/Applications", "/System/Applications"],
  "headroomMultiplier": 8,
  "debugLog": false
}
```

`maxDepth` counts from `/`: `/Users/you` is 2, `/Users/you/file.txt` is 3.
`rootOverrides` use an absolute depth unless `"relative": true`, which counts
from that folder. `allowPrefixes` always win; paths under them are never dropped.
`enabled: false` keeps everything, `excludeEnabled: false` keeps depth filtering
but ignores the component list. `ALFRED_DEPTH_FILTER_CONFIG` overrides the path
(used by the tests).

## Build and install

```sh
make            # build/libAlfredDepthFilter.dylib, build/libAlfredTweaksUI.dylib
make test       # path logic + swizzle tests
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
- `/tmp/alfred-depth-filter.stats.json` — last query's kept/total, shown in the pane.
- `/tmp/alfred-tweaks-ui.log` — UI dylib install/injection notes.

## Caveats

- Re-signing changes the cdhash: re-grant Accessibility and Full Disk Access.
- The installed Alfred is an ad-hoc signed repack that already loads
  `macked.app.dylib`. That dylib stays untouched, but it hooks the same framework.
- Updates overwrite the patch; run `scripts/uninstall.sh` first.
- No Hardened Runtime on this binary, so no library-validation problem. If Alfred
  is ever signed properly again, re-signing to inject also drops the Developer ID.
