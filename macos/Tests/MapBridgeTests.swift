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
  @MainActor static func testMapBridge(in root: URL) throws {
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
    let stale = send(6, force: true)
    store.generation &+= 1
    try wait { stale.done }
    assert(stale.code == 409 && stale.body.isEmpty)
    assert(coordinator.tasks.isEmpty && coordinator.diagnostics.samples.isEmpty)
  }
}
