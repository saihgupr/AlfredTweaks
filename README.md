# <sup><img src="assets/icon.png" width="48" height="48" align="middle" alt="AlfredTweaks" /></sup> AlfredTweaks

Small tweaks for [Alfred](https://www.alfredapp.com) that add a **Tweaks** tab to Alfred Preferences, just below Advanced. Each tweak has its own switch and starts off, so a fresh install leaves Alfred's results alone until you turn one on.

- **File Search Depth Filter** — hides deep results and vendored folders from file search
- **Hide Folder Contents** — hides the items inside chosen folders, not the folders themselves
- **Finder Path in ⌘ Subtitle** — shows the file path while ⌘ is held on a result

Unofficial and not affiliated with Running with Crayons Ltd. Apple Silicon, macOS 12 or later, Alfred 6.

<p align="center">
  <img src="assets/tweaks-pane.png" width="900" alt="Alfred Preferences with the Tweaks tab open below Advanced, showing the three tweak cards" />
</p>

## Tweaks

### File Search Depth Filter

Filters Alfred's file-search results by folder depth and by excluded path components, so `node_modules`, `build`, `.git` and similar trees stop crowding out real results.

Turn it on and set **Max depth** (1–30 in the pane). Leave **Hide vendored folders** on to skip `node_modules`, `.git`, `Pods`, `.venv`, `__pycache__` and `target` wherever they appear in a path; turn the checkbox off to keep the depth limit and stop skipping them.

`maxDepth` counts from `/`: `/Users/you` is 2 and `/Users/you/file.txt` is 3. With the default of 4, `/Users/you/Documents/notes.txt` stays and `/Users/you/Documents/Project/notes.txt` is dropped. Per-folder depths go in `rootOverrides`, and `allowPrefixes` are exempt from both the depth limit and the excluded folders.

Alfred's metadata query limit is raised by `headroomMultiplier` (8 by default) so deep files can't fill `MDQuerySetMaxCount` before the filter runs; the extra results are filtered out in the same pass. The filter only touches Alfred's file-search queries: the folder browser, snippets, clipboard, workflows, web searches and app launching use other paths.

### Hide Folder Contents

Drops everything inside the folders you list while keeping the folders themselves in results, so a media library or archive never contributes items but the folder is still one search away.

Alfred can't do this on its own: its metadata callers only support an include scope, the `alfred:ignore` tag isn't recursive, and Spotlight Privacy hides the folder as well as its contents. This tweak has its own switch, so it works with the depth filter off. Turn it on, then add folders with **Add Folder…** in the Tweaks pane, or list absolute paths under `hiddenFolders`. The list shows four folders at a time and scrolls when you add more; the minus button removes one.

A path is dropped only when it is strictly inside one of the folders; the folder itself always stays. Hidden folders win over `allowPrefixes`, since you chose the folder explicitly.

### Finder Path in ⌘ Subtitle

While a file result is selected, holding ⌘ normally replaces the subtitle with `Reveal file in Finder` (or `Open in Finder` for folders). This tweak appends the result's path, tilde-abbreviated:

```
Reveal file in Finder ~/Desktop/folder/pizza.txt
```

It hooks `-[AlfredDefaultResultsView replaceQueryPlaceholder:withText:]`, the last step before the modifier label reaches the subtitle field, so Alfred's own font, colour and truncation still apply. Fallback labels such as `Search for '…' in Finder` are left untouched.

### The Tweaks tab

**Alfred Preferences → Tweaks**, below Advanced, shows a card for each tweak. Switching a card on expands it to show its settings; flipping a switch or changing a setting saves it to the config file, and the filter picks it up on the next search.

The tab icon is set in the config: `sparkle` (the hand-drawn mockup glyph) or one of `sf.sparkles`, `sf.star`, `sf.bolt`, `sf.tools`, `sf.gear`, `sf.bulb`, `sf.flag` (filled, bold SF Symbols). `tabIconSize` (16–56) and `tabIconOffsetX` / `tabIconOffsetY` (−24…24) place it. Icons above ~40 pt overlap the tab label.

## Install

1. Install Alfred 6 into Applications, if it isn't there already.
2. Install Apple's developer tools: `xcode-select --install`
3. Quit Alfred and Alfred Preferences, then paste this into Terminal:

   ```sh
   git clone https://github.com/saihgupr/AlfredTweaks.git ~/AlfredTweaks && ~/AlfredTweaks/scripts/install.sh
   ```

`install.sh` builds the two dylibs, backs up Alfred, copies them into `Alfred 6.app/Contents/Frameworks`, adds the load commands and re-signs. Open Alfred, then Alfred Preferences: **Tweaks** is below **Advanced**.

Because Alfred is signed again, macOS drops its Accessibility and Full Disk Access grants. Re-add Alfred under **System Settings → Privacy & Security → Accessibility** and **Full Disk Access**; file search needs Full Disk Access to see protected folders.

## Updating

To get new AlfredTweaks tweaks and fixes, quit Alfred and Alfred Preferences, then paste this into Terminal:

```sh
cd ~/AlfredTweaks && git pull && scripts/install.sh
```

Alfred itself updates on its own and overwrites the injection. Run `~/AlfredTweaks/scripts/uninstall.sh` before updating Alfred, then `~/AlfredTweaks/scripts/install.sh` after the new version is installed.

## How it works

- Everything is built on your Mac from this source, into two dylibs: `libAlfredDepthFilter.dylib` for Alfred and `libAlfredTweaksUI.dylib` for Alfred Preferences.
- An untouched copy of the official Alfred is kept in `~/Library/Application Support/alfred-depth-filter/Alfred 6.app.backup`. `scripts/uninstall.sh` puts it back.
- The patched apps get one extra `LC_LOAD_DYLIB` each, in the arm64 slice only, written into existing header padding so no code or segment offsets move. They are then re-signed ad hoc, deepest first, with Alfred's original entitlements.
- The filter works inside Alfred's file search: it brackets `-[AlfredMetadataQuerier updateResults:scopeFolderMatchTerms:]` and patches the `MDQueryGetResultCount` and `MDQueryGetResultAtIndex` slots in Alfred Framework so only the file-search query is filtered. The folder browser's own queries are untouched.
- The UI dylib works inside Alfred Preferences: it adds the Tweaks tab with Alfred's own tab bar and draws the glyph over the item's icon slot, since Alfred's style kit has no such image name.
- Settings live in `~/.config/alfred-depth-filter.json`; the filter reloads them when the file changes (checked at most every 200 ms). Nothing runs in the background, and neither dylib goes online.

<details>
<summary><strong>What exactly is hooked?</strong></summary>

**Filter (`libAlfredDepthFilter.dylib`, Alfred process)**

- `-[AlfredMetadataQuerier calculateLimit]` — returns the original limit times `headroomMultiplier`, up to 20,000, so deep files can't exhaust `MDQuerySetMaxCount` before the filter runs.
- `-[AlfredMetadataQuerier updateResults:scopeFolderMatchTerms:]` — brackets the query with a thread-local scope.
- `MDQueryGetResultCount` / `MDQueryGetResultAtIndex` — patched in Alfred Framework's `__got`, so only the file-search query is filtered while it enumerates.
- `-[AlfredMetadataQuerier notifyObservers:]` — legacy second pass; filters the same results if they reach it.
- `-[AlfredDefaultResultsView replaceQueryPlaceholder:withText:]` — appends the tilde-abbreviated file path to the ⌘ modifier label (the reveal-path tweak).

**UI (`libAlfredTweaksUI.dylib`, Alfred Preferences process)**

- `-[AlfredPreferencesTabBarView prepareTabBarForLaunch]` — after Alfred builds its sidebar, adds a `tweaks` item with `addItemWithID:label:imageName:contentClass:` and moves it directly below `advanced`.
- `ATTweaksViewController` — the pane, conforming to the `AlfredPreferencesTab` protocol (`-view`).
- `-[AlfredPreferencesTabBarItem drawRect:]` — paints the tab's glyph over the item's icon slot.

Nothing else is touched: snippets, clipboard, workflows, web searches and app launching use other paths.

</details>

## Settings

`~/.config/alfred-depth-filter.json`, created when Alfred first loads the filter and reloaded on mtime change (checked at most every 200 ms). The Tweaks pane edits this file.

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
  "allowPrefixes": [
    "/Applications",
    "/System/Applications",
    "/System/Library/CoreServices",
    "/usr/bin",
    "/bin",
    "/sbin",
    "/opt/homebrew/bin",
    "/Users/you/Applications"
  ],
  "headroomMultiplier": 8,
  "debugLog": false
}
```

- `maxDepth` counts from `/`: `/Users/you` is 2 and `/Users/you/file.txt` is 3. `rootOverrides` use an absolute depth unless `"relative": true`, which counts from that folder; when several match, the longest path wins.
- `allowPrefixes` exempt paths from the depth limit and excluded components. Hidden folders still win over them, since the folder was chosen explicitly.
- `excludeEnabled: false` keeps depth filtering but ignores `excludePathComponents`.
- `hiddenFolders` are absolute paths; `tweaks.hideContents.enabled` applies them independently of the depth filter.
- `headroomMultiplier` is clamped to 1–32; 1 turns the extra headroom off.
- `debugLog: true` writes a line per result to `/tmp/alfred-depth-filter.log`.
- A top-level `"enabled"` from older configs is still honored as a fallback for the depth filter. `ALFRED_DEPTH_FILTER_CONFIG` overrides the config path (used by the tests).

## FAQ

<details>
<summary><strong>Is it safe?</strong></summary>

The two dylibs are built from this source on your Mac and run only inside Alfred and Alfred Preferences. They don't scan file contents, read history or passwords, or go online: the filter only reads the paths of Alfred's file-search results, and the pane only edits the config file and adds the Tweaks tab.

</details>

<details>
<summary><strong>What are the security tradeoffs?</strong></summary>

Patching Alfred changes what protects it:

- The patched Alfred is signed ad hoc, not by Running with Crayons, and loads two dylibs from its own `Contents/Frameworks` folder. Other software running as you can change that folder, so it can change what Alfred loads. The `macked.app.dylib` already in Alfred is left untouched, but it hooks the same framework.
- Re-signing changes Alfred's cdhash. Anything that trusts Alfred by its signature sees a different app: Accessibility and Full Disk Access have to be granted again. Alfred's original entitlements are kept.
- Alfred updates overwrite the patch. Run `scripts/uninstall.sh` before updating and `scripts/install.sh` after.
- A full copy of the original Alfred is kept in `~/Library/Application Support/alfred-depth-filter/Alfred 6.app.backup`; `scripts/uninstall.sh` restores it.

</details>

<details>
<summary><strong>Why does macOS ask for Accessibility and Full Disk Access again?</strong></summary>

macOS ties those grants to the app's signature, and the patched Alfred is signed differently from the original. Switch **Alfred** on under **System Settings → Privacy & Security → Accessibility** and **Full Disk Access**. The grants stay for that copy until the next re-sign, which happens when you re-run `scripts/install.sh` or update Alfred. If file search still misses folders like Desktop, Documents or Downloads, check Full Disk Access first.

</details>

<details>
<summary><strong>Does it run in the background?</strong></summary>

No. The filter does nothing while Alfred is closed, and the Tweaks pane only loads inside Alfred Preferences. There's no launch agent, helper app, menu bar item or network connection.

</details>

<details>
<summary><strong>Will an Alfred update remove the tweaks?</strong></summary>

Yes. Alfred's updater replaces the app and the injection goes with it. Run `~/AlfredTweaks/scripts/uninstall.sh` before updating, then `~/AlfredTweaks/scripts/install.sh` after. If you already updated Alfred over the patched copy, remove the stale backup folder (`~/Library/Application Support/alfred-depth-filter/Alfred 6.app.backup`) before running `scripts/install.sh` so it backs up the new Alfred.

</details>

<details>
<summary><strong>Why is a deep file still showing up?</strong></summary>

A few paths are kept on purpose:

- Anything under `allowPrefixes` (by default `/Applications`, `/System/Applications`, `/System/Library/CoreServices`, `/usr/bin`, `/bin`, `/sbin`, `/opt/homebrew/bin` and `~/Applications`).
- Anything under a matching `rootOverrides` path whose depth allows it.
- Excluded components match whole path components only: `/Users/you/node_modules-notes/file` stays, `/Users/you/node_modules/file` goes.
- The folder itself in **Hide Folder Contents** always stays; only what's inside it goes.
- With the depth filter off, it drops nothing. With **Hide Folder Contents** off, its folders are left alone.

</details>

<details>
<summary><strong>Why is nothing filtered after changing the config by hand?</strong></summary>

The filter reloads on the file's modification time, checked at most every 200 ms and applied on the next search. Check that the JSON is valid: if it isn't, the filter keeps its previous settings rather than dropping everything. `debugLog: true` writes a line per result and a `depth-filter: loaded …` line to `/tmp/alfred-depth-filter.log`.

</details>

<details>
<summary><strong>Does it work on Intel Macs?</strong></summary>

No. The build is arm64 only, and `scripts/install.sh` patches only the arm64 slice in Alfred and Alfred Preferences. It's for Apple Silicon Macs.

</details>

## Uninstall

Quit Alfred and Alfred Preferences, then paste this into Terminal:

```sh
~/AlfredTweaks/scripts/uninstall.sh
```

It puts the original Alfred back from the backup and verifies its signature. Your settings stay in `~/.config/alfred-depth-filter.json`; delete that file to remove them too. macOS may ask you to grant Accessibility and Full Disk Access to the restored Alfred again.

## Build and test

```sh
make            # build/libAlfredDepthFilter.dylib, build/libAlfredTweaksUI.dylib
make test       # path logic + swizzle tests
make ui-test    # renders the pane to /tmp/alfred-tweaks-pane.png
```

## Files

- `~/.config/alfred-depth-filter.json` — settings.
- `~/Library/Application Support/alfred-depth-filter/` — the clean Alfred backup and its original entitlements.
- `/tmp/alfred-depth-filter.log` — per-result keep/drop when `debugLog` is on.
- `/tmp/alfred-depth-filter.stats.json` — last query's kept/total, written by the filter.
- `/tmp/alfred-tweaks-ui.log` — UI dylib install/injection notes.

## Contributing

PRs need a screenshot or screen recording of the change.

## Support & Feedback

If you encounter any issues, bugs, or have feature requests, please [open an issue on GitHub](https://github.com/saihgupr/AlfredTweaks/issues).

AlfredTweaks is open-source and free. If you find it useful, consider giving it a star on GitHub or making a donation to support development!

[![ko-fi](https://ko-fi.com/img/githubbutton_sm.svg)](https://ko-fi.com/saihgupr)
