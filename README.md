# Tessera for Mac

A macOS disk space analyzer based on [Tessera by 4zuma](https://github.com/4zuma/tessera). Scan a disk or folder, see where the space goes in an interactive treemap, and clean up files using the Mac's Trash.

## Try the developer build

Tessera targets **macOS 14 or later** on **Apple Silicon and Intel**. [Download the v0.2.0 Universal DMG](https://github.com/haikuotiankong114514/tessera/releases/download/Mac-v0.2.0/Tessera-for-Mac-0.2.0.dmg), or browse [macOS builds](https://github.com/haikuotiankong114514/tessera/releases) for other releases. This is an early-access developer build with ad hoc signing. Developer ID signing, notarization, and foreground acceptance are pending for a public beta.

## Using Tessera

- Set up scan and cleanup permissions before the first scan. Request access to common folders and mounted volumes in order, add other folders, or enable Full Disk Access in System Settings. Choose whether to authorize Finder for Empty Trash on the same page.
- Choose a disk in the sidebar or press `⌘O` to scan a folder. Double-click a folder or a group of small items to explore it. Use Back to return to the previous level.
- Press `⌘F` to search the whole scan. For example, `.mov >1GB >1y` finds movies larger than 1 GiB last modified over a year ago. Choose **File Age** to filter by age on the map.
- Sort the list by size, name or modification time. Select a single local file and press **Space** for Quick Look.
- Toggle between **Allocated** and **Logical** size and inspect a file's details or show it in Finder. APFS clones, snapshots, shared space, and unreadable directories can make scan totals differ from volume usage.
- Press `⌘Delete` to move the selection to Trash and `⌘Z` to undo the move during the current scan. Scan and Cleanup Permissions is available from the Help menu.
- Switching back within 30 seconds can reuse one completed scan, while its watcher reconciles small changes. Manual Rescan always starts fresh.
- On Macs with a Touch Bar, controls change as you choose a location, scan, browse, and select files.

## How the port works

The app uses SwiftUI and AppKit for the window and controls, with Tessera's shared Rust file tree and WebGL/Canvas treemap. The Darwin scanner reads directory metadata in batches with reusable worker buffers. It counts hard links once and avoids downloading cloud placeholders during enumeration. FSEvents updates changed directories as you browse.

On a 16 GB M1 MacBook Pro, a CLI scan of **167,226 entries** in `Xcode.app` took a median of **362 ms with four threads** and **1,067 ms with one thread**, using five warm runs per thread count. A startup disk scan enumerated approximately 2.06 million entries in 11.68 s and reported 836 inaccessible items. The benchmark command and cache settings are documented in the [macOS development guide](macos/README.md).

## Build from source

With Xcode command-line tools, stable Rust, and Node 24 installed, run the following from the repository root.

```sh
rustup target add aarch64-apple-darwin x86_64-apple-darwin
macos/build.sh --universal
```

The app is built at `macos/build/Tessera for Mac.app`. See the [macOS development guide](macos/README.md) for tests, benchmarking, and packaging.

## Credits and license

Original Tessera by [4zuma and upstream contributors](https://github.com/4zuma/tessera/graphs/contributors). [OpenAI Codex](https://github.com/codex) helped implement the macOS port.

Available under the [MIT License](LICENSE-MIT) or [Apache License 2.0](LICENSE-APACHE), at your option.
