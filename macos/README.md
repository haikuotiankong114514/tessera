# Tessera for Mac

A macOS fork of [Tessera by 4zuma](https://github.com/4zuma/tessera). The `macos`
branch adds a native SwiftUI/AppKit shell and Touch Bar. The Rust tree, layout
format, and WebGL/Canvas renderer are shared with upstream. The WebView hosts
only the map; it receives visible rectangles, not the file tree.

## Find and inspect files

Press **⌘F** to search the entire scan, even while browsing a subfolder.
Typing during a scan queues the query until the tree is ready. Results list
the full path and matching tiles stay bright. Double-click a file to locate
its parent on the map, or a folder to enter it. Escape clears the query and
restores the file list preference.

| Query | Matches |
| --- | --- |
| `"old copy"` | Names containing that phrase |
| `.zip .7z >500MB` | Either suffix and over 500 MiB in the selected size mode |
| `>6mo` | Files last modified over 180 days ago |
| `.mov >1GB >1y` | Movies over 1 GiB last modified over a year ago |

Search uses binary units. `>1m` means one MiB and `>1mo` means 30 days.
File ages use the scan's compact logarithmic scale, so cutoffs are approximate.
Matching a folder by name counts that folder once and lights its contents.
The **File Age** legend shows the current folder's totals. Select a band to
combine it with search. Folder colors represent a size-weighted average.

Choose a sort order above the list. Size follows the toolbar setting.
The first sort by modification time reads file metadata for the entire
result set. Subsequent pages reuse that order. Unknown dates sort last.
Press **Space** with one local regular file selected in the list or map to
toggle Quick Look. Cloud placeholders and symlinks are excluded. Use
**⌥⌘C** to copy paths, leaving **⌘C** available for text.

Settings remembers panel widths, visibility, sort order, size mode and
coloring. Restore View Defaults leaves scan permissions untouched. Queries,
selections and search results are kept in memory only.

## Explore small items

Double-click a group of small files or folders, or right-click it and choose
**Zoom In**. When the group belongs to a nested folder, the first step opens
that folder. Each subsequent level sets aside the items already drawn above
it. Dashed edges and a tooltip mark tiles shown out of proportion to make them
selectable. Folder tiles reserve space for the size label using the Mac font
and current language. If font measurement fails, the map uses classic insets.

Use Back, Up, a breadcrumb or Backspace with the map focused to leave a level.
Forward reopens it within the same directory. The ellipsis shows earlier steps.
Entering another directory, starting a scan or changing the size mode resets
the levels. A live update that empties a level returns to its parent.

The file list and file type totals still cover the whole directory. Moving
between levels clears the selection. Closing the list preserves it and flags
selected items set aside on earlier levels before cleanup. A group itself has
no filesystem actions. Each trail can set aside up to 100,000 IDs. The normal
directory list remains available at that limit.

## Build and test

Requires macOS 14 or newer, Xcode command-line tools, a current stable Rust
compiler and Node 24. From the repository root:

```sh
rustup target add aarch64-apple-darwin x86_64-apple-darwin
macos/build.sh --universal
macos/test.sh
macos/test-renderer.sh
```

`macos/build.sh` without `--universal` builds for the current Mac. The application
is in `macos/build`. Development builds use an ad hoc signature. `test.sh`
uses disposable directories for deletion and Trash/Undo checks. The renderer
smoke test exercises the real WebKit bridge without opening a window; it does
not measure visible animation performance or test the physical Touch Bar.

For a focused check, run `macos/test.sh --list-only`. It builds the Rust
bridge and exercises the native list in a hidden AppKit window, with synthetic
files and injected volume results. Tests cover selection across live changes,
paging, size modes, navigation, removal, and stale requests. It also runs
two nested map levels, stale navigation events, and the layout scheme handler
with a real Rust scan and an in-process substitute
for the receiving WebKit task. The full command also runs `macos/test-panels.sh` and
`python3 -B macos/Tests/test_layout_summary.py`. The panel suite checks resizing at
900 × 560 and 1430 × 830, focus, page restoration and table release with a
placeholder map, including a seven-level trail at the narrower size. Neither
test exercises Finder, Trash or display timing. The WebKit smoke test uses
layout coordinates from a 420-file folder to double-click a group and return
with Backspace.
Run `npm run check && npm test` in `app` to test the renderer adapter with
the production engine, binary codec and simulated browser events.

Use `macos/test.sh --local-only` to include the native ABI, file replacement,
disposable deletion, symlink, cache and Touch Bar controller checks on a host
without system Trash or file event delivery. A private directory stands in
for Trash to test partial recovery, replaced files, redirected paths and
name collisions. The local subset skips system Trash and live event delivery. If the system refuses to install the
watcher, the status bar shows Manual refresh and the test requires a fresh
scan with updated contents on return to that location.
The default test command still requires both system integrations.

### File list and selection

The file list loads 100 rows at a time. Scrolling down to the last eight
loaded items or moving down with the keyboard requests the next page. Each
trackpad gesture, including inertia, can trigger one request. Load More
remains available. Resizing and programmatic scrolling never start a page.
The breadcrumb bar reports loaded and total items. Retry repeats a failed
page without losing rows already loaded. Closing the list drops row views.
Reopening restores the loaded prefix. A live reordering can move selected
items beyond that prefix. The breadcrumb bar then reports how many selected
items are outside loaded rows. Moving these items to Trash requires confirming
the whole selection. Permanent deletion always requires confirmation. A
changed selection, folder or scan invalidates a pending confirmation.
Batch removal validates selected items, excludes descendants of selected
folders and checks each remaining target again. After partial failure, review
the failed items left selected before retrying. A newer selection takes
precedence. Undo requires the original directory and the same item in Trash.
It preserves existing files at the destination and lets you retry failed items.
If macOS provides no recovery path, use Finder to put the item back.

## Sustained animation test

### Native window

Build with `macos/build.sh` on the test Mac, then run
`macos/test-motion.sh 1800` in a graphical login session. For a short
sanity check, use `macos/test-motion.sh 30`. To build without launching,
use `macos/test-motion.sh --build-only` and open
`macos/build/TesseraMotion.app` in Finder. This test has its own app ID.
It uses the production SwiftUI panels, WKWebView, Rust scanner and event
monitor, with 400 disposable files in a new temporary directory. It
cannot be pointed at your files. It moves a synthetic pointer every 80 ms,
toggles a category once per second and changes a file every five seconds.
The list stays open in modification order. If the revision is unchanged
after three seconds, the test requests a directory refresh and counts it
in `manualRefreshes`.

The default is 1,800 foreground seconds. The window title shows elapsed
foreground time. Switching away or hiding the window pauses the workload.
The probe times activation and visibility changes directly. The renderer
counts its own animation intervals, so the two clocks can differ slightly
at startup, resumption and shutdown.
The test stops after twice the requested duration plus 30 wall-clock seconds.
Close the window to export an interrupted run. Check for Reduce Motion
and keep window dimensions, display refresh, power and background load
consistent for comparisons.

Foreground snapshots record logical CPU count, Low Power Mode and the
highest sampled thermal state. Where available, `firstLoad1m`, `lastLoad1m`
and `peakLoad1m` describe the system-wide one-minute load average at those
samples. These readings can flag runs taken under different conditions.
They cannot identify which process caused a delay.

A new `Motion-<UUID>` directory beside the test app receives `progress.json`
every ten seconds and `report.json` on exit. An optional second argument
specifies a new output directory. To summarize a report, run
`python3 macos/Tools/summarize-layout.py path/to/report.json`.
Check `motion.fullRun`, the recorded active time and revision count before
comparing frame rates. Complete runs require the full foreground duration,
at least 95% active animation coverage, refresh activity, native layout
samples and no renderer errors. Completion alone makes no FPS guarantee.

### Fixed rendering workload

From `app`, run `npm run dev` and open
`/motion-bench.html?seconds=180&tiles=400` on the local server. Keep the tab
visible and its dimensions fixed. The synthetic map exercises the same painter
and animation engine as the Mac app. It cycles through live layout transitions,
age filters and hover every ten seconds. Add `&canvas` to force Canvas 2D.
Add `&uhd` for a fixed 1920 × 1080 CSS viewport at 2× scale. Both backing
stores are 3840 × 2160, and the preview scales to fit the window. Try 900
tiles for two-line labels and 5,000 for dense geometry without labels.
The benchmark is separate from the shipping bundle. It reads no files from a
scan. Record the viewport, scale and GPU mode when comparing results.

In the app, enable rendering diagnostics before the interaction and export
afterwards. `renderer.pacing` covers the session, including older samples
that have left the 600-entry trace. Only consecutive scheduled animation
frames count. Background time and the gaps between animations are excluded.
Each window ends after at least one continuous second, then starts afresh.
Percentiles use 0.25 ms histogram bins capped at 250 ms. The maximum interval
is exact. Compare the slowest full window, P95, P99 and runs above 25 ms
with CPU draw cost. These measure callback cadence and command submission.
Use Instruments to confirm presentation timing on a physical display.

For a sustained run, compare `first60Fps` and `last60Fps`. Each divides
the total intervals by the total duration of its 60 complete animation
windows. They appear after 60 windows and overlap until 120. Check
`nonOverlappingRanges` in the summary. `windowsBelow55` counts complete
windows below 55 FPS and `longestBelow55` measures the longest consecutive
run. Pauses break a run. This threshold flags deeper slowdowns on a 60 Hz
display. Individual missed deadlines can occur even above 55 FPS.

The `slowFrames` section analyzes up to 120 recent animation gaps above
25 ms. It separates the preceding draw, synchronous decode and application
of layout data, and any matching layout request in flight. Overlap is
computed with callback start times on the page clock. Only unique matching
request IDs in the same scan generation contribute native stage durations.
Long tasks are included where supported. An absent field means the browser
did not supply the data. A matching request alone cannot explain a stall.
The traces have independent retention limits, so older gaps may outlive
their layout records. Use `animationPacing` for session-wide totals.

`byPreviousPhase` can include a phase inherited from an earlier frame.
`byTrigger` groups gaps by the first new event marked for the callback
that ends the gap. `none` means the animation continued without a new
mark. An event can arrive after the stall started. Its `waitMs` runs to
the callback timestamp and is omitted when WebKit timestamps that frame
earlier than the event.

## SSD scanning and measurement

The Darwin scanner preserves the upstream approach: work stealing, one reusable
64 KiB query buffer per worker, batched metadata through `getattrlistbulk`, and
batched tree writes after I/O. It falls back to directory enumeration and
`fstatat` where the bulk operation is unavailable. The default uses performance
cores on Apple Silicon and physical cores on Intel; the CLI can override it.
Hard links are counted once, and scanning does not follow symlinks or read file
contents. Darwin workers disable automatic materialization of cloud files.

```sh
cargo build --release -p tessera-cli
python3 scripts/bench-macos.py /Applications/Xcode.app --label Xcode.app > /tmp/tessera-bench.json
cargo test --release -p tessera-core layout_bench -- --ignored --nocapture
```

The matrix interleaves thread counts and reports five warm samples per count.
It also measures idle CPU with FSEvents enabled. Treat the first observation
separately: the script does not purge caches. `private_bytes` on Darwin is the
process physical footprint, not the Windows private commit metric.

For the Svelte/Tauri comparison build, run `npm run build` in `app`, then
`cargo build --release -p tessera-app` at the root. This comparison build uses
the real Darwin scan core. Set `TESSERA_BENCH_ROOT` to an absolute folder path when launching its executable to auto-scan the same test folder. It is not the macOS distribution app. Compare using
identical scan roots and view sizes; include all attributable WebKit processes
when measuring memory. The native app executable accepts `--scan PATH` and
`--diagnostics FILE` for local scan and binary-bridge diagnostics. Use a visible
window and Instruments for frame pacing and input latency.

## Trace map requests

For an interactive sample, open Help → Show Rendering Diagnostics, then
toggle the list, resize or navigate. Use Help → Export Rendering Diagnostics
to save a local JSON snapshot before switching diagnostics off. This export
excludes file names, paths, error text and the user agent. It includes node
numbers, dimensions, timing and aggregate scan sizes. The separate
`--diagnostics FILE` mode samples two seconds after completion and retains
the previous CLI fields, including errors. Neither mode uploads a report.

```sh
python3 macos/Tools/summarize-layout.py Tessera-Rendering.json --group-by size
```

The latest 120 layout records on each side are kept in memory. The summary
joins unique generation and request ID pairs after checking dimensions, view,
force and response status. Compare accepted 200 responses separately from
unchanged 204 responses. Stale and failed responses have their own counts.
Older exports contain aggregate successful round trips only.

| Metric | Interval |
| --- | --- |
| `queueMs` | From dispatch to the serial core worker starting |
| `rustMs`, `copyMs` | Rust layout call, then Swift copying and freeing the buffer |
| `mainMs`, `finishMs` | Returning to the main queue, then completing the URL scheme response |
| `mainThreadCpuMs` | CPU used by the main thread from enqueue to callback entry, when available |
| `roundTripMs` | Browser request start through body receipt, or response headers for 204 |
| `decodedMs`, `applyMs` | Decoding then applying the layout to the engine |
| `nextFrameMs` | From applying the layout to an animation frame callback, when available |

The summary also groups up to 600 observed engine draws by the first
trigger for a frame (hover, selection, filter, resize or layout). `waitMs`
runs from that trigger to the animation callback timestamp. `intervalMs`
is only recorded while the engine schedules continued animation. Intervals
do not bridge inactive or hidden periods. `over25ms` counts samples longer
than 25 ms. The observer never keeps an idle drawing loop awake.

Compare `mainThreadCpuMs` with the elapsed time from enqueue to callback
entry. This includes any UI work while the worker was running. Adding it
to the elapsed stages would count that time twice.

The per-request remainder `unattributedMs` includes unmeasured scheduling and
transport, plus clock precision effects. It can be negative. A callback does
not establish when the compositor presented the frame. Compare with diagnostics
off when measuring perceived responsiveness.

## Storage and cleanup

The map's allocated and logical totals describe enumerated files. APFS clones,
snapshots, shared capacity and unreadable directories can make these totals
mismatch volume usage; the inspector shows capacity separately. Scanning works
without Full Disk Access for selected folders. Scan and Cleanup Permissions
lists saved folders separately from verified access. Before scanning a saved
folder or a child, Tessera checks the requested directory in the background.
If access fails, the current scan stays open. Restore access and click Retry.
Open setup again from Help to add locations or authorize Finder. For a whole-disk scan, open Full Disk
Access from setup and use the add button to select Tessera from the copied
folder path. Setup requests Finder automation only
when you choose to authorize it. Empty Trash has a separate confirmation and
affects the entire user's Trash.

Touch Bar defaults change for choosing a location, scanning, browsing and
selection. All actions also exist in the window or menu. Do not consider the
physical Touch Bar, Intel runtime or macOS 14 runtime validated by a build or a
headless smoke test alone.

## Package and release

```sh
macos/package.sh /tmp/Tessera-macOS-developer.dmg
```

If the build environment cannot attach disk images, append `--no-mount` to
the developer command. This creates an HFS+ image, compresses it and verifies
its checksum. Use a new output filename. This mode is for local ad hoc builds.

By default, Universal builds remap the checkout and Cargo home paths in Rust
messages and strip the linker's debug map before signing. If you supply
`RUSTFLAGS` or `CARGO_ENCODED_RUSTFLAGS`, include your own path remaps.

For a public beta, first acquire a Developer ID Application identity and set up
a `notarytool` Keychain profile. Build Universal, verify the app on both target
architectures, and run:

```sh
TESSERA_SIGN_IDENTITY='Developer ID Application: …' \
TESSERA_NOTARY_PROFILE='tessera-notary' \
macos/package.sh /tmp/Tessera-macOS-beta.dmg --notarize
```

The script signs with Hardened Runtime, notarizes and staples the app and DMG,
and prints the SHA-256. Test installation on a clean Mac before creating a GitHub
pre-release for the beta. No signing secrets are kept in this repo.
The public beta must wait for signing credentials and foreground acceptance.
