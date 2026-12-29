import AppKit
import Foundation
import WebKit

/// Exercises WebKit's actual binary scheme bridge without displaying a window.
@main struct RenderTests {
  @MainActor static func wait(_ condition: () -> Bool, seconds: Double = 10) throws {
    let deadline = Date().addingTimeInterval(seconds)
    while !condition() {
      if Date() > deadline { throw NSError(domain: "RendererTimeout", code: 1) }
      RunLoop.current.run(until: Date().addingTimeInterval(0.01))
    }
  }
  @MainActor static func main() throws {
    NSApplication.shared.setActivationPolicy(.prohibited)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "tessera-render-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(
      at: root.appendingPathComponent("empty"), withIntermediateDirectories: false)
    for n in 0..<50 {
      try Data(repeating: UInt8(n), count: 4096 * (n + 1)).write(
        to: root.appendingPathComponent("file-\(n).txt"))
    }
    let store = Store()
    let coordinator = Treemap.Coordinator(store)
    let web = Treemap.makeWebView(
      coordinator: coordinator, store: store, frame: CGRect(x: 0, y: 0, width: 800, height: 600))
    store.start(root)
    store.active = true
    do { try wait { store.webReady && store.status.done } } catch {
      print("WebKit not ready: \(String(describing:store.notice)); \(String(describing:web.url))")
      throw error
    }
    let children = try decode([Entry].self, ts_children(store.handle!.pointer, 0, 0, false))
    let file = children.first { !$0.dir }!
    let empty = children.first { $0.dir }!
    var hoverName: String?
    web.callAsyncJavaScript(
      "return (await fetch(url)).text()",
      arguments: [
        "url": "tessera://app/tile-name?generation=\(store.generation)&id=\(file.id)"
      ], in: nil, in: .page
    ) { result in
      if case .success(let value) = result { hoverName = value as? String }
    }
    try wait { hoverName != nil }
    assert(hoverName == file.name)
    var stats: [String: Any]?
    var resultError: String?
    RunLoop.current.run(until: Date().addingTimeInterval(0.8))
    web.callAsyncJavaScript("return window.tessera.measure()", arguments: [:], in: nil, in: .page) {
      result in
      switch result {
      case .success(let value): stats = value as? [String: Any]
      case .failure(let error): resultError = error.localizedDescription
      }
    }
    try wait { stats != nil || resultError != nil }
    guard let stats, let requests = stats["requests"] as? Int, requests > 0,
      (stats["errors"] as? [String])?.isEmpty == true
    else {
      print(
        "Renderer diagnostics: \(String(describing:stats)) \(String(describing:resultError)) \(String(describing:store.notice))"
      )
      throw NSError(domain: "TesseraRenderer", code: 1)
    }
    print(
      String(
        data: try JSONSerialization.data(withJSONObject: stats, options: [.sortedKeys]),
        encoding: .utf8)!)
    assert(store.renderStatus == nil)
    store.showRenderStatus = true
    store.scanFrames &+= 1
    coordinator.update()
    try wait { store.renderStatus != nil && !coordinator.diagnostics.samples.isEmpty }
    assert(store.renderStatus!.rects > 0)
    let id = coordinator.diagnostics.samples.last!["id"] as! UInt64
    var joined: Bool?
    web.callAsyncJavaScript(
      """
      for (let i=0; i<200; i++) {
        const sample = tessera.measure().layoutTrace.find(r => r.id === id);
        if (sample) return sample.generation === generation && sample.status === status;
        await new Promise(resolve => setTimeout(resolve, 10));
      }
      return false;
      """, arguments: [
        "id": id, "generation": store.generation,
        "status": coordinator.diagnostics.samples.last!["status"] as! Int,
      ], in: nil, in: .page
    ) { result in
      if case .success(let ok) = result { joined = ok as? Bool } else { joined = false }
    }
    try wait { joined != nil }
    assert(joined == true, "Renderer and native layout trace did not match")
    store.showRenderStatus = false
    coordinator.update()
    assert(coordinator.diagnostics.samples.isEmpty)
    store.renderStatus = nil

    // The first empty layout is delivered in full. The last one is a 204
    // because only the scan state changed. Exercise the real scheme handler.
    var messages: [String]?
    web.callAsyncJavaScript(
      """
      const state = {generation, view, logical:false, scanning:true, ready:true, rev:1,
        active:true, scheme:'light', accent:'#0066ff', selection:[], reduced:true,
        showStats:false, lang:'en'};
      const waitFor = async condition => {
        for (let i=0; i<200; i++) {
          if (condition()) return;
          await new Promise(resolve => setTimeout(resolve, 10));
        }
        throw Error("Empty layout timed out");
      };
      const originalFetch = window.fetch;
      const statuses = [];
      window.fetch = async (...args) => {
        const response = await originalFetch(...args);
        if (response.url.startsWith('tessera://app/layout')) statuses.push(response.status);
        return response;
      };
      try {
        const before = tessera.measure().requests;
        tessera.update(state);
        await waitFor(() => tessera.measure().requests > before);
        const el = document.getElementById('message');
        const during = el.textContent;
        tessera.update({...state, scanning:false});
        await waitFor(() => statuses.length >= 2);
        window.webkit.messageHandlers.tessera.postMessage({
          generation, action:'render-status', stats:tessera.measure().stats
        });
        return [statuses.join(','), during, el.textContent];
      } finally {
        window.fetch = originalFetch;
      }
      """, arguments: ["generation": store.generation, "view": empty.id], in: nil, in: .page
    ) { result in
      switch result {
      case .success(let value): messages = value as? [String]
      case .failure(let error): resultError = error.localizedDescription
      }
    }
    try wait { messages != nil || resultError != nil }
    assert(
      messages == ["200,204", "Discovering files…", "No files to display"],
      resultError ?? "Unexpected empty view responses: \(String(describing: messages))")
    assert(store.renderStatus == nil, "late stats must be ignored after closing diagnostics")
    store.close()
  }
}
