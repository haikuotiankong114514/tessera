import Combine
import Foundation
@preconcurrency import WebKit

// Real URL scheme, worker, Rust scan and layout. Only the receiving WebKit
// task is replaced so this suite can run without a WebContent process.
private final class LayoutTask: NSObject, WKURLSchemeTask {
  let request: URLRequest
  var code: Int?
  var body = Data()
  var done = false
  init(_ query: String) {
    request = URLRequest(url: URL(string: "tessera://app/layout?" + query)!)
  }
  func didReceive(_ response: URLResponse) {
    assert(code == nil && !done)
    code = (response as? HTTPURLResponse)?.statusCode
    assert((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Cache-Control") == "no-store")
  }
  func didReceive(_ data: Data) {
    assert(code != nil && !done)
    body.append(data)
  }
  func didFinish() { assert(code != nil && !done); done = true }
  func didFailWithError(_ error: Error) { fatalError(error.localizedDescription) }
}

extension NativeTests {
  @MainActor private static func testLegendUpdates() {
    let store = Store(volumeReader: { ([], []) })
    defer { store.close() }
    var all = 0, legend = 0
    var filters = [Int?]()
    let global = store.objectWillChange.sink { all += 1 }
    let local = store.legend.objectWillChange.sink { legend += 1 }
    store.render = { [weak store] in filters.append(store?.categoryFilter) }
    withExtendedLifetime((global, local)) {
      for _ in 0..<50 {
        store.setCategory(3)
        store.setCategory(3)
      }
      assert(all == 0 && legend == 100 && filters.count == 100)
      for (i, filter) in filters.enumerated() {
        assert(filter == (i.isMultiple(of: 2) ? 3 : nil))
      }
    }
  }

  private static func testMainCPUTime() {
    var trace = LayoutDiagnostics()
    for (before, after): (UInt64, UInt64) in [(0, 1), (2, 0), (3, 2), (4, 4), (5, 500_005)] {
      trace.record(session: 0, id: before, generation: 1, view: 0, width: 2, height: 3,
                   force: false, bytes: 0, queued: 0, started: 100, returned: 200, copied: 300,
                   received: 700_300, finished: 800_000, mainCpuQueued: before, mainCpuReceived: after)
    }
    assert(trace.samples.compactMap { $0["mainThreadCpuMs"] as? Double } == [0, 0.5])
    assert(trace.samples.allSatisfy { $0["mainMs"] as? Double == 0.7 })
  }

  @MainActor private static func testRenderReadout() {
    let store = Store(volumeReader: { ([], []) })
    defer { store.close() }
    store.showRenderStatus = true
    var all = 0, readout = 0
    let browser = store.objectWillChange.sink { all += 1 }
    let local = store.renderMetrics.objectWillChange.sink { readout += 1 }
    withExtendedLifetime((browser, local)) {
      for n in 1...100 {
        let sample = RenderStatus(gpu: true, frameMs: Double(n) / 10, fps: 60, rects: 400, busy: true)
        store.renderMetrics.update(sample)
        store.renderMetrics.update(sample)
      }
      assert(all == 0 && readout == 100)
      store.generation &+= 1
      assert(store.renderMetrics.status == nil && all == 1)
      store.renderMetrics.update(RenderStatus(gpu: true, frameMs: 1, fps: 60, rects: 10, busy: true))
      store.showRenderStatus = false
      assert(store.renderMetrics.status == nil && all == 2)
    }
  }

  @MainActor static func testMapBridge(in root: URL) throws {
    testRenderReadout()
    testLegendUpdates()
    testMainCPUTime()
    try testMapLevelBridge(in: root)
    let dir = root.appendingPathComponent("layout")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    try Data(repeating: 42, count: 4096).write(to: dir.appendingPathComponent("map-private-item"))
    let store = Store(volumeReader: { ([], []) })
    defer { store.close() }
    store.start(dir)
    try wait { store.status.done }
    store.monitor?.stop()
    let coordinator = Treemap.Coordinator(store)
    let previousNotice = store.notice
    store.notice = nil
    coordinator.chooseExport()
    assert(store.notice != nil, "do not silently drop exports while the map is unavailable")
    store.notice = previousNotice
    let generation = store.generation
    func send(_ id: Int, force: Bool, width: String = "800") -> LayoutTask {
      let task = LayoutTask(
        "generation=\(generation)&view=0&logical=false&width=\(width)&height=500&force=\(force)&trace=\(id)")
      coordinator.serve(task)
      return task
    }
    let first = send(1, force: true)
    try wait { first.done }
    assert(first.code == 200 && first.body.prefix(4) == Data("TSRL".utf8))
    assert(coordinator.diagnostics.samples.isEmpty)
    store.showRenderStatus = true
    let repeated = send(2, force: false)
    let forced = send(3, force: true)
    try wait { repeated.done && forced.done }
    assert(repeated.code == 204 && repeated.body.isEmpty)
    assert(forced.code == 200 && forced.body == first.body)
    let samples = coordinator.diagnostics.samples
    assert(samples.count == 2 && samples[0]["status"] as? Int == 204)
    assert(samples[1]["id"] as? UInt64 == 3 && samples[1]["bytes"] as? Int == first.body.count)
    for field in ["queueMs", "rustMs", "copyMs", "mainMs", "finishMs"] {
      assert((samples[1][field] as? Double ?? -1) >= 0)
    }
    let invalid = send(4, force: true, width: "nan")
    assert(invalid.code == 409 && invalid.done && invalid.body.isEmpty)
    var scan = store.status
    scan.error = "map-private-item"
    let metrics: [String: Any] = ["layoutTrace": [], "errors": ["private-error"], "requests": 5]
    for interactive in [true, false] {
      let data = try coordinator.diagnostics.report(
        generation: generation, scan: scan, renderer: metrics, interactive: interactive)
      let json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
      assert((json["nativeLayoutTrace"] as? [Any])?.count == 2)
      let text = String(decoding: data, as: UTF8.self)
      assert(text.contains("map-private-item") == !interactive)
      assert(text.contains("private-error") == !interactive)
      assert(text.contains("requests") == !interactive)
    }
    let oldSession = send(5, force: true)
    coordinator.diagnostics.reset()
    try wait { oldSession.done }
    assert(coordinator.diagnostics.samples.isEmpty)
    store.setSearchText("map-private", immediately: true)
    try wait { store.listTotal == 1 }
    let search = store.searchID
    let oldQuery = send(7, force: true)
    assert(oldQuery.code == 412 && oldQuery.done && oldQuery.body.isEmpty)
    let hit = LayoutTask("generation=\(generation)&view=0&logical=false&width=800&height=500"
      + "&force=true&search=\(search)")
    coordinator.serve(hit)
    try wait { hit.done }
    assert(hit.code == 200 && !hit.body.isEmpty)
    let inFlight = LayoutTask(hit.request.url!.query!)
    coordinator.serve(inFlight)
    store.setSearchText("")
    try wait { inFlight.done }
    assert(inFlight.code == 412 && inFlight.body.isEmpty)
    let stale = send(6, force: true)
    store.generation &+= 1
    try wait { stale.done }
    assert(stale.code == 409 && stale.body.isEmpty)
    assert(coordinator.tasks.isEmpty && coordinator.diagnostics.samples.isEmpty)
  }

  @MainActor private static func testMapLevelBridge(in root: URL) throws {
    let dir = root.appendingPathComponent("levels")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    for n in 0..<180 {
      try Data(repeating: 42, count: n == 0 ? 524288 : 4096)
        .write(to: dir.appendingPathComponent("tile-\(n).txt"))
    }
    let store = Store(volumeReader: { ([], []) })
    defer { store.close() }
    store.start(dir)
    try wait { store.status.done }
    store.monitor?.stop()
    store.webReady = true
    let coordinator = Treemap.Coordinator(store)
    let generation = store.generation
    let fit = "7,4,3,29,16,19,18,17,16,42"
    func send(_ token: UInt32, force: Bool = true, metrics: String? = nil) -> LayoutTask {
      let task = LayoutTask(
        "generation=\(generation)&view=0&logical=false&width=300&height=220"
        + "&level=\(token)&force=\(force)&fit=\(metrics ?? fit)")
      coordinator.serve(task)
      return task
    }
    // Decode only direct children, exactly like the renderer on a double-click.
    func tiles(_ task: LayoutTask) throws -> (ids: [UInt32], count: Int) {
      try wait { task.done }
      assert(task.code == 200 && task.body.prefix(4) == Data("TSRL".utf8))
      let bytes = task.body
      func u32(_ offset: Int) -> UInt32 {
        UInt32(littleEndian: bytes.withUnsafeBytes {
          $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
        })
      }
      let header = Int(UInt16(littleEndian: bytes.withUnsafeBytes {
        $0.loadUnaligned(fromByteOffset: 6, as: UInt16.self)
      }))
      var ids = [UInt32](), count = 0
      for i in 0..<Int(u32(8)) {
        let base = header + i * Int(u32(12))
        guard bytes[base + 46] == 1 else { continue }
        if bytes[base + 47] == 3 { count = Int(u32(base + 12)) }
        else { ids.append(u32(base)) }
      }
      return (ids, count)
    }
    func action(_ name: String, _ token: UInt32, ids: [UInt32] = [], count: Int = 0) {
      coordinator.receive([
        "generation": generation, "view": UInt32(0), "logical": false, "level": token,
        "action": name, "ids": ids.map { NSNumber(value: $0) }, "count": count, "holds": 2,
      ])
    }
    let rootToken = store.mapLevel
    let malformed = send(rootToken, metrics: "1,2,nan")
    assert(malformed.done && malformed.code == 409)
    let first = try tiles(send(rootToken))
    assert(first.count + first.ids.count == 180 && first.count > 1)
    let late = send(rootToken)
    action("open-level", rootToken, ids: first.ids, count: first.count)
    let token = store.mapLevel
    assert(token != rootToken && store.inMapLevel && store.mapHiddenIDs == first.ids.sorted())
    try wait { late.done }
    assert(late.code == 409 && late.body.isEmpty)
    let stale = send(rootToken)
    assert(stale.done && stale.code == 409)
    action("open-level", rootToken, ids: first.ids, count: first.count)
    action("select", rootToken, ids: first.ids)
    assert(store.selection.isEmpty && store.mapLevel == token)
    let second = try tiles(send(token))
    assert(!second.ids.isEmpty && second.count > 1 && second.count + second.ids.count == first.count)
    assert(Set(second.ids).isDisjoint(with: first.ids))
    let repeated = send(token, force: false)
    try wait { repeated.done }
    assert(repeated.code == 204 && repeated.body.isEmpty)
    action("open-level", token, ids: second.ids, count: second.count)
    let nestedToken = store.mapLevel
    let nested = try tiles(send(nestedToken))
    assert(nestedToken != token && Set(nested.ids).isDisjoint(with: first.ids + second.ids))
    assert(nested.count + nested.ids.count == second.count)
    action("level-up", nestedToken)
    let back = store.mapLevel
    assert(back != token && store.inMapLevel && store.mapHiddenIDs == first.ids.sorted())
    action("level-info", token, count: 0)
    assert(store.inMapLevel && back == store.mapLevel)
    let restored = try tiles(send(back))
    assert(Set(restored.ids) == Set(second.ids) && restored.count == second.count)
    action("level-info", back, count: 0)
    assert(!store.inMapLevel && store.mapHiddenIDs.isEmpty && !store.canGoForward)
    assert(coordinator.tasks.isEmpty)
  }
}
