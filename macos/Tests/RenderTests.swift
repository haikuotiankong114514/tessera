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
    let crowded = root.appendingPathComponent("crowded")
    try FileManager.default.createDirectory(at: crowded, withIntermediateDirectories: false)
    // More than maxPerDir, even if the test machine has a very large screen.
    for n in 0..<420 {
      try Data(repeating: 1, count: 4096).write(to: crowded.appendingPathComponent("small-\(n)"))
    }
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
    let empty = children.first { $0.name == "empty" }!
    let crowdedID = children.first { $0.name == "crowded" }!.id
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
    assert(store.renderMetrics.status == nil)
    store.showRenderStatus = true
    store.scanFrames &+= 1
    coordinator.update()
    try wait { store.renderMetrics.status != nil && !coordinator.diagnostics.samples.isEmpty }
    assert(store.renderMetrics.status!.rects > 0)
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
    assert(store.renderMetrics.status == nil)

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
    assert(store.renderMetrics.status == nil, "late stats must be ignored after closing diagnostics")
    try checkGroup(web, store: store, folder: crowdedID)
    store.close()
  }

  // Observe actual layout responses without substituting a fixture for WebKit.
  // Derive the click coordinates from the first layout, not a fixed font or DPR.
  @MainActor static func checkGroup(_ web: WKWebView, store: Store, folder: UInt32) throws {
    var installed = false
    web.callAsyncJavaScript(
      """
      const fetchLayout = window.fetch;
      window.groupPictures = [];
      window.fetch = async (...args) => {
        const response = await fetchLayout(...args);
        const url = new URL(response.url);
        if (url.pathname === '/layout' && Number(url.searchParams.get('view')) === folder &&
            response.status === 200) {
          const data = new DataView(await response.clone().arrayBuffer());
          const picture = {level: Number(url.searchParams.get('level')), ids: [],
            band: url.searchParams.get('fit')?.split(',').length === 10};
          const header = data.getUint16(6, true), stride = data.getUint32(12, true);
          for (let i = 0; i < data.getUint32(8, true); i++) {
            const off = header + stride*i;
            if (data.getUint8(off+46) !== 1) continue;
            if (data.getUint8(off+47) === 3) {
              picture.x = data.getFloat32(off+16, true) + data.getFloat32(off+24, true)/2;
              picture.y = data.getFloat32(off+20, true) + data.getFloat32(off+28, true)/2;
            } else picture.ids.push(data.getUint32(off, true));
          }
          window.groupPictures.push(picture);
        }
        return response;
      };
      return true;
      """, arguments: ["folder": folder], in: nil, in: .page
    ) { result in installed = (try? result.get() as? Bool) == true }
    try wait { installed }
    store.navigate(folder)
    try wait { store.view == folder }
    var passed: Bool?
    web.callAsyncJavaScript(
      """
      const canvas = document.getElementById('map');
      const ready = async (level) => {
        for (let i=0; i<300; i++) {
          const p = window.groupPictures.find(p => p.level === level);
          if (p && tessera.measure().stats.rects > 0) return p;
          await new Promise(resolve => setTimeout(resolve, 10));
        }
        throw Error('Missing group level ' + level);
      };
      const first = await ready(0);
      if (!first.band || !Number.isFinite(first.x)) return false;
      canvas.dispatchEvent(new PointerEvent('pointermove', {clientX:first.x, clientY:first.y}));
      const tip = document.getElementById('tip');
      if (tip.hidden || !tip.textContent) throw Error('Group hover failed');
      canvas.dispatchEvent(new PointerEvent('pointerleave'));
      if (!tip.hidden) throw Error('Group tooltip stuck');
      canvas.dispatchEvent(new MouseEvent('dblclick', {clientX:first.x, clientY:first.y}));
      const next = await ready(1);
      if (!next.ids.length || next.ids.some(id => first.ids.includes(id))) return false;
      canvas.dispatchEvent(new KeyboardEvent('keydown', {key:'Backspace'}));
      const parent = await ready(2);
      return parent.ids.length === first.ids.length && parent.ids.every(id => first.ids.includes(id));
      """, arguments: [:], in: nil, in: .page
    ) { result in
      if case .failure(let error) = result { print("Group navigation: \(error)") }
      passed = (try? result.get() as? Bool) ?? false
    }
    try wait({ passed != nil }, seconds: 15)
    assert(passed == true && !store.inMapLevel && store.view == folder && store.canGoForward)
  }
}
