# alfred-depth-filter

Filters Alfred 6 file-search results by folder depth and excluded path components.

## Hooks

- `-[AlfredMetadataQuerier calculateLimit]` — returns the original limit times
  `headroomMultiplier`, so deep files cannot exhaust `MDQuerySetMaxCount` before
  the filter runs.
- `-[AlfredMetadataQuerier notifyObservers:]` — drops results whose path exceeds
  `maxDepth` or contains an excluded component. Alfred builds its results array
  and hands it to this method; anything without a recognisable path is kept.

Nothing else is touched: `AlfredFolderBrowserQuerier` (folder navigation),
snippets, clipboard, workflows and web searches use other classes.

## Config

`~/.config/alfred-depth-filter.json`, created on first search, reloaded on mtime
change (checked at most every 200 ms).

```json
{
  "maxDepth": 4,
  "rootOverrides": [{ "path": "/Users/you/Code", "maxDepth": 5, "relative": false }],
  "excludePathComponents": ["node_modules", ".git", "Pods", ".venv", "__pycache__", "target"],
  "allowPrefixes": ["/Applications", "/System/Applications"],
  "headroomMultiplier": 8,
  "debugLog": false
}
```

`maxDepth` counts from `/`: `/Users/you` is 2, `/Users/you/file.txt` is 3.
`rootOverrides` use an absolute depth unless `"relative": true`, which counts
from that folder. `allowPrefixes` always win; paths under them are never dropped.
`ALFRED_DEPTH_FILTER_CONFIG` overrides the path (used by the tests).

## Build and install

```sh
make            # build/libAlfredDepthFilter.dylib
make test       # path logic tests
scripts/install.sh
```

`install.sh` backs up the app to `~/Library/Application Support/alfred-depth-filter/`,
adds an `LC_LOAD_DYLIB` to `Contents/MacOS/Alfred` (arm64 slice only, header
padding only), and re-signs ad-hoc deepest-first with the original entitlements.

## Caveats

- Re-signing changes the cdhash: re-grant Accessibility and Full Disk Access.
- The installed Alfred is an ad-hoc signed repack that already loads
  `macked.app.dylib`. That dylib stays untouched, but it hooks the same framework.
- Updates overwrite the patch; run `scripts/uninstall.sh` first.
- No Hardened Runtime on this binary, so no library-validation problem. If Alfred
  is ever signed properly again, re-signing to inject also drops the Developer ID
  and may trip its own integrity checks.
