import AppKit
import Darwin
import SwiftUI
import WebKit

// Polling every 200 ms misses both ends of a pause and can miss a short
// foreground visit entirely. Account for transitions on AppKit's clock.
private struct ForegroundClock {
  private var accumulated = 0.0
  private var entered: TimeInterval?
  var running: Bool { entered != nil }

  mutating func setRunning(_ value: Bool, at now: TimeInterval) -> Bool {
    guard value != running else { return false }
    if let entered { accumulated += now - entered }
    entered = value ? now : nil
    return true
  }

  func elapsed(at now: TimeInterval) -> TimeInterval {
    accumulated + (entered.map { now - $0 } ?? 0)
  }
}

/// A foreground probe built separately from the application. Exercise the real
/// SwiftUI panels, WebKit renderer, scheme handler, Rust scan and live updates.
/// Never open a user-supplied scan path or persist browser settings.
@main @MainActor final class MotionTests: NSObject, NSApplicationDelegate, NSWindowDelegate {
  private var window: NSWindow?
  private weak var motionWeb: WKWebView?
  private var foregroundClock = ForegroundClock()
  private var peakThermalState = ProcessInfo.ThermalState.nominal
  private var stopping = false
  private let output: URL
  private let seconds: Int
  private var progress: [String: Any]

  init(output: URL, seconds: Int) {
    self.output = output
    self.seconds = seconds
    progress = ["seconds": seconds]
  }

  static func main() {
    let args = Array(CommandLine.arguments.dropFirst()).filter { !$0.hasPrefix("-psn_") }
    guard args.count <= 2, let seconds = Int(args.first ?? "1800"), (10...3600).contains(seconds)
    else {
      fputs("Usage: Tessera [seconds 10-3600] [new report directory]\n", stderr)
      exit(2)
    }
    let folder = args.count == 2
      ? URL(fileURLWithPath: args[1], isDirectory: true)
      : Bundle.main.bundleURL.deletingLastPathComponent()
        .appendingPathComponent("Motion-" + UUID().uuidString, isDirectory: true)
    let test = MotionTests(output: folder, seconds: seconds)
    do {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
      try test.publish("starting")
      print("Motion results: \(folder.path)")
      fflush(stdout)
    } catch {
      fputs("Cannot create motion results: \(error.localizedDescription)\n", stderr)
      exit(1)
    }
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    app.delegate = test
    withExtendedLifetime(test) { app.run() }
  }

  private func publish(_ stage: String) throws {
    progress["stage"] = stage
    let data = try JSONSerialization.data(withJSONObject: progress, options: [.sortedKeys])
    try data.write(to: output.appendingPathComponent("progress.json"), options: .atomic)
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    Task {
      do {
        try await run()
        exit(progress["stage"] as? String == "complete" ? 0 : 1)
      } catch {
        progress["error"] = error.localizedDescription
        try? publish("failed")
        fputs("Motion test failed: \(error.localizedDescription)\n", stderr)
        exit(1)
      }
    }
  }

  // Closing the window or quitting still flushes a partial report.
  func windowShouldClose(_ sender: NSWindow) -> Bool { stopping = true; return false }
  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    stopping = true
    return .terminateCancel
  }

  func applicationDidBecomeActive(_ notification: Notification) { updateForeground() }
  func applicationDidResignActive(_ notification: Notification) { updateForeground() }
  func windowDidChangeOcclusionState(_ notification: Notification) { updateForeground() }

  private func updateForeground() {
    guard let web = motionWeb, let window else { return }
    // Store.active mirrors app activation on a later main-actor task. Read
    // AppKit directly here so that timer and clock change at the same edge.
    let active = NSApp.isActive && window.occlusionState.contains(.visible)
    guard foregroundClock.setRunning(active, at: ProcessInfo.processInfo.systemUptime) else { return }
    web.callAsyncJavaScript("window.motionPaused = paused", arguments: ["paused": !active],
                            in: nil, in: .page)
  }

  private func findWebView(_ view: NSView) -> WKWebView? {
    if let web = view as? WKWebView { return web }
    for child in view.subviews {
      if let web = findWebView(child) { return web }
    }
    return nil
  }

  private func evaluate(_ web: WKWebView, _ script: String) async throws -> Any {
    var result: Result<Any, Error>?
    web.callAsyncJavaScript(script, arguments: [:], in: nil, in: .page) { result = $0 }
    for _ in 0..<200 {
      if let result { return try result.get() }
      try await Task.sleep(for: .milliseconds(50))
    }
    throw failure("WebKit timed out.")
  }

  // Sample alongside foreground snapshots only. System load is a shared
  // one-minute average and does not attribute work to Tessera.
  private func recordConditions() {
    let system = ProcessInfo.processInfo
    progress["logicalCPUs"] = system.processorCount
    progress["lowPowerModeSeen"] = system.isLowPowerModeEnabled || progress["lowPowerModeSeen"] as? Bool == true
    let state = system.thermalState
    if state.rawValue > peakThermalState.rawValue { peakThermalState = state }
    switch peakThermalState {
    case .nominal: progress["peakThermalState"] = "nominal"
    case .fair: progress["peakThermalState"] = "fair"
    case .serious: progress["peakThermalState"] = "serious"
    case .critical: progress["peakThermalState"] = "critical"
    @unknown default: progress["peakThermalState"] = "unknown"
    }
    var load = 0.0
    if getloadavg(&load, 1) == 1, load.isFinite, load >= 0 {
      if progress["firstLoad1m"] == nil { progress["firstLoad1m"] = load }
      progress["lastLoad1m"] = load
      progress["peakLoad1m"] = max(load, progress["peakLoad1m"] as? Double ?? 0)
    }
  }

  private func record(_ pacing: [String: Any]) {
    for key in ["intervals", "over25ms", "over50ms", "maxIntervalMs", "p95ms", "p99ms",
                "drawP95ms", "lastFps", "worstFps", "slowAfterHeavyDraw", "windows",
                "first60Fps", "last60Fps", "windowsBelow55", "longestBelow55"] {
      progress[key] = pacing[key]
    }
    let active = pacing["activeMs"] as? Double ?? 0
    let intervals = pacing["intervals"] as? Int ?? 0
    progress["activeFps"] = active > 0 ? Double(intervals) * 1000 / active : 0
    progress["activeSeconds"] = active / 1000
  }

  private func run() async throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.appendingPathComponent("tessera-motion-" + UUID().uuidString)
    try files.createDirectory(at: root, withIntermediateDirectories: false,
                              attributes: [.posixPermissions: 0o700])
    defer { try? files.removeItem(at: root) }
    let types = ["txt", "png", "zip", "mov", "mp3"]
    for n in 0..<400 {
      let file = root.appendingPathComponent("sample-\(n)." + types[n % types.count])
      try Data(repeating: UInt8(n % 255), count: 1024 + (n * 997) % 3072)
        .write(to: file, options: .withoutOverwriting)
    }
    let changing = root.appendingPathComponent("sample-0.txt")
    let store = Store(volumeReader: { ([], []) })
    defer { store.close() }
    store.showRenderStatus = true
    store.inspectorVisible = false
    store.listVisible = true
    store.setListSort(.modifiedDescending)
    store.start(root)

    let bounds = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1160, height: 730)
    let frame = NSRect(x: 0, y: 0, width: min(1600, bounds.width), height: min(880, bounds.height - 60))
    let panel = NSWindow(contentRect: frame, styleMask: [.titled, .closable],
                         backing: .buffered, defer: false)
    window = panel
    panel.delegate = self
    panel.contentView = NSHostingView(rootView: Content(store: store).disabled(true).allowsHitTesting(false))
    panel.center()
    panel.makeKeyAndOrderFront(nil)
    NSApp.activate()
    for _ in 0..<300 {
      if stopping { try publish("interrupted"); return }
      if store.webReady && store.status.done && (store.renderMetrics.status?.rects ?? 0) > 0 { break }
      try await Task.sleep(for: .milliseconds(100))
    }
    guard store.status.done, store.status.error == nil, store.status.files == 400,
      store.webReady, let view = panel.contentView, let web = findWebView(view),
      let coordinator = web.navigationDelegate as? Treemap.Coordinator,
      (store.renderMetrics.status?.rects ?? 0) > 0
    else { throw failure("The fixture scan or visible WebKit map did not become ready.") }

    // Only drive ordinary pointer events. The engine decides when to draw,
    // and its own diagnostics exclude idle and hidden periods.
    _ = try await evaluate(web, """
      const canvas = document.getElementById('map');
      let i = 0;
      window.motionPaused = true;
      window.motionTimer = setInterval(() => {
        if (document.hidden || window.motionPaused) return;
        canvas.dispatchEvent(new PointerEvent('pointermove', {
          clientX: innerWidth * (0.5 + 0.42 * Math.sin(i * 0.61)),
          clientY: innerHeight * (0.5 + 0.42 * Math.cos(i * 0.37))
        }));
        i++;
      }, 80);
      return true;
      """)

    let generation = store.generation, revision = store.status.rev
    progress["scanMs"] = store.status.elapsedMs
    progress["liveUpdates"] = store.liveUpdatesAvailable
    progress["reducedMotion"] = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    progress["displayMaxHz"] = panel.screen?.maximumFramesPerSecond ?? 0
    try publish("running")
    let clock = ContinuousClock()
    let start = clock.now
    motionWeb = web
    defer { motionWeb = nil }
    var visible = 0.0, previous: Bool?
    var tick = -1, changes = 0, fallbacks = 0, nextReport = 0
    var pending: UInt32?
    while !stopping {
      updateForeground()
      let wall = Int(start.duration(to: clock.now).components.seconds)
      let foreground = foregroundClock.running
      visible = foregroundClock.elapsed(at: ProcessInfo.processInfo.systemUptime)
      progress["elapsed"] = wall
      progress["foregroundSeconds"] = visible
      progress["paused"] = !foreground
      if visible >= Double(seconds) || wall >= 2 * seconds + 30
        || generation != store.generation || !store.webReady { break }
      if foreground != previous {
        nextReport = wall
        previous = foreground
        if !foreground { panel.title = "Tessera Motion · Paused" }
      }
      if wall >= nextReport {
        // Do not wake a suspended WebContent process. Keep the last snapshot
        // and its timestamp visible until the window returns to the foreground.
        if foreground {
          recordConditions()
          let snapshot = try await evaluate(web, "return window.tessera.measurePacing();")
          if let pacing = snapshot as? [String: Any] {
            record(pacing)
            progress["sampledAt"] = wall
          }
        }
        progress["changes"] = changes
        progress["manualRefreshes"] = fallbacks
        progress["revisions"] = store.status.rev &- revision
        try publish("running")
        nextReport = wall + 10
      }
      // Activation can change while awaiting the WebKit snapshot.
      if foreground && foregroundClock.running && store.active && !stopping && Int(visible) != tick {
        tick = Int(visible)
        panel.title = "Tessera Motion · \(tick) / \(seconds) s"
        if let id = store.categoryFilter { store.setCategory(id) }
        else if let category = store.categories.first(where: { $0.bytes > 0 }) {
          store.setCategory(category.id)
        }
        if tick % 5 == 1 {
          // Give the normal FSEvents path three seconds before injecting
          // a dirty directory on systems without working event delivery.
          pending = store.status.rev
          let bytes = changes.isMultiple(of: 2) ? 65536 : 1024
          try await Task.detached(priority: .utility) {
            try Data(repeating: 1, count: bytes).write(to: changing, options: .atomic)
          }.value
          changes += 1
        } else if tick % 5 == 4, pending == store.status.rev, let directory = store.root {
          store.dirty.insert(directory)
          store.flushDirty()
          fallbacks += 1
        }
      }
      try await Task.sleep(for: .milliseconds(200))
    }

    // A close request can end the loop between two polls. Include that
    // partial interval, then stop sending timer changes during export.
    motionWeb = nil
    visible = foregroundClock.elapsed(at: ProcessInfo.processInfo.systemUptime)
    if foregroundClock.running { recordConditions() }
    progress["elapsed"] = Int(start.duration(to: clock.now).components.seconds)
    progress["foregroundSeconds"] = visible
    progress["paused"] = !foregroundClock.running
    guard var renderer = try await evaluate(web, """
      clearInterval(window.motionTimer);
      return window.tessera.measure();
      """) as? [String: Any]
    else { throw failure("Missing renderer diagnostics.") }
    let pacing = renderer["pacing"] as? [String: Any] ?? [:]
    let active = pacing["activeMs"] as? Double ?? 0
    record(pacing)
    progress["sampledAt"] = progress["elapsed"]
    let errors = (renderer["errors"] as? [String])?.count ?? -1
    let revisions = generation == store.generation ? store.status.rev &- revision : 0
    progress["changes"] = changes
    progress["manualRefreshes"] = fallbacks
    progress["revisions"] = revisions
    progress["rendererErrors"] = errors
    let complete = generation == store.generation && errors == 0 && revisions > 0
      && visible >= Double(seconds) && active >= Double(seconds) * 950
      && !coordinator.diagnostics.samples.isEmpty
    let stage = stopping ? "interrupted" : complete ? "complete" : "incomplete"
    progress["stage"] = stage
    renderer["motion"] = progress
    let data = try coordinator.diagnostics.report(
      generation: store.generation, scan: store.status, renderer: renderer, interactive: true)
    try data.write(to: output.appendingPathComponent("report.json"), options: .withoutOverwriting)
    try publish(stage)
  }

  private func failure(_ text: String) -> Error {
    NSError(domain: "Tessera.Motion", code: 1, userInfo: [NSLocalizedDescriptionKey: text])
  }
}
