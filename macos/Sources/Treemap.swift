import Darwin
import SwiftUI
import UniformTypeIdentifiers
@preconcurrency import WebKit

struct Treemap: NSViewRepresentable {
  @ObservedObject var store: Store
  func makeCoordinator() -> Coordinator { Coordinator(store) }
  func makeNSView(context: Context) -> WKWebView {
    Self.makeWebView(coordinator: context.coordinator, store: store)
  }
  static func makeWebView(coordinator: Coordinator, store: Store, frame: CGRect = .zero)
    -> WKWebView
  {
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .nonPersistent()
    configuration.setURLSchemeHandler(coordinator, forURLScheme: "tessera")
    configuration.userContentController.add(coordinator, name: "tessera")
    let web = WKWebView(frame: frame, configuration: configuration)
    web.underPageBackgroundColor = .clear
    web.navigationDelegate = coordinator
    web.allowsBackForwardNavigationGestures = false
    coordinator.web = web
    store.render = { [weak coordinator] in coordinator?.update() }
    store.exportDiagnostics = { [weak coordinator] in coordinator?.chooseExport() }
    web.load(URLRequest(url: URL(string: "tessera://app/macos.html")!))
    return web
  }
  func updateNSView(_ web: WKWebView, context: Context) { context.coordinator.update() }
  static func dismantleNSView(_ web: WKWebView, coordinator: Coordinator) {
    web.configuration.userContentController.removeScriptMessageHandler(forName: "tessera")
    coordinator.tasks = [:]
    coordinator.store.render = nil
    coordinator.store.exportDiagnostics = nil
    coordinator.store.webReady = false
  }

  @MainActor
  final class Coordinator: NSObject, WKURLSchemeHandler, WKScriptMessageHandler,
    WKNavigationDelegate
  {
    let store: Store
    weak var web: WKWebView?
    var tasks = [ObjectIdentifier: WKURLSchemeTask]()
    var updates = MapUpdates()
    var diagnosticGeneration: UInt32?
    var diagnostics = LayoutDiagnostics()
    private let diagnosticsFile: URL? = {
      let args = CommandLine.arguments
      guard let i = args.firstIndex(of: "--diagnostics"), args.count > i + 1 else { return nil }
      return URL(fileURLWithPath: args[i + 1])
    }()
    init(_ store: Store) { self.store = store }
    func update() {
      guard store.webReady, let web else { return }
      let dark = web.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
      let accent = NSColor.controlAccentColor.usingColorSpace(.sRGB) ?? .systemBlue
      let hex = String(
        format: "#%02x%02x%02x", Int(accent.redComponent * 255), Int(accent.greenComponent * 255),
        Int(accent.blueComponent * 255))
      let next = MapState(
        generation: store.generation, view: store.view, logical: store.logical,
        scanning: store.isScanning, ready: store.handle != nil,
        rev: store.scanFrames &+ store.status.rev,
        scheme: dark ? "dark" : "light", accent: hex, selection: store.selection,
        reduced: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
        lang: Locale.preferredLanguages.first?.hasPrefix("zh") == true ? "zh-CN" : "en",
        active: store.active && !(web.window?.isMiniaturized ?? false),
        showStats: store.showRenderStatus, filter: store.categoryFilter,
        level: store.mapLevel, inLevel: store.inMapLevel,
        colorByAge: store.colorByAge, searchID: store.searchID)
      let lastProps = updates.last
      if var props = updates.message(for: next) {
        if lastProps?.generation != next.generation ||
          (diagnosticsFile == nil && lastProps?.showStats == true && !next.showStats)
        {
          diagnostics.reset()
        }
        if diagnosticsFile != nil { props["traceLayouts"] = true }
        web.callAsyncJavaScript(
          "window.tessera?.update(state)", arguments: ["state": props], in: nil, in: .page
        ) { [weak self] result in
          if case .failure(let error) = result {
            if self?.updates.last == next { self?.updates = MapUpdates() }
            NSLog("Tessera render: %@", error.localizedDescription)
          }
        }
      }
      if store.status.done, diagnosticGeneration != store.generation, let url = diagnosticsFile {
        diagnosticGeneration = store.generation
        let generation = store.generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
          guard let self, self.store.generation == generation else { return }
          self.export(to: url, interactive: false)
        }
      }
    }

    func chooseExport() {
      guard store.showRenderStatus, store.webReady, let window = web?.window else {
        store.notice = tr("The map is not ready. Try exporting again.", "树图尚未就绪，请稍后重新导出。")
        return
      }
      let save = NSSavePanel()
      save.allowedContentTypes = [.json]
      save.nameFieldStringValue = "Tessera-Rendering.json"
      let session = diagnostics.session
      save.beginSheetModal(for: window) { [weak self] result in
        guard let self, result == .OK, let url = save.url else { return }
        guard self.diagnostics.session == session, self.store.showRenderStatus else {
          self.store.notice = tr("Diagnostics changed. Please export again.", "诊断会话已变更，请重新导出。")
          return
        }
        self.export(to: url, interactive: true)
      }
    }

    private func export(to url: URL, interactive: Bool) {
      guard store.webReady, let web else {
        store.notice = tr("Rendering metrics unavailable.", "暂时无法获取渲染数据。")
        return
      }
      let session = diagnostics.session
      let generation = store.generation
      web.callAsyncJavaScript(
        "return window.tessera.measure()", arguments: [:], in: nil, in: .page
      ) { [weak self] result in
        guard let self else { return }
        guard self.store.generation == generation, self.diagnostics.session == session,
          case .success(let value) = result, let renderer = value as? [String: Any]
        else {
          self.store.notice = tr("Rendering metrics unavailable.", "暂时无法获取渲染数据。")
          return
        }
        let trace = self.diagnostics
        let scan = self.store.status
        let write = DispatchWorkItem { [weak self] in
          do {
            let data = try trace.report(
              generation: generation, scan: scan, renderer: renderer, interactive: interactive)
            try data.write(to: url, options: .atomic)
          } catch {
            DispatchQueue.main.async { self?.store.notice = error.localizedDescription }
          }
        }
        DispatchQueue.global(qos: .utility).async(execute: write)
      }
    }
    func userContentController(
      _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
    ) {
      guard message.frameInfo.isMainFrame, message.frameInfo.request.url?.scheme == "tessera",
        let body = message.body as? [String: Any]
      else { return }
      receive(body)
    }

    func receive(_ body: [String: Any]) {
      guard let action = body["action"] as? String else { return }
      if action == "ready" {
        updates = MapUpdates()
        store.webReady = true
        update()
        return
      }
      guard (body["generation"] as? NSNumber)?.uint32Value == store.generation else { return }
      switch action {
      case "select", "navigate", "context", "open-level", "level-up", "level-info",
        "level-context", "folder-context":
        guard store.active, store.handle != nil, store.webReady,
          web?.window?.isMiniaturized != true,
          MapState.matches(
            body, generation: store.generation, view: store.view, logical: store.logical,
            level: store.mapLevel, searchID: store.searchID)
        else { return }
      default: break
      }
      switch action {
      case "render-status":
        if store.showRenderStatus, let stats = body["stats"], let data = try? JSONSerialization.data(withJSONObject: stats)
        {
          store.renderMetrics.update(try? JSONDecoder().decode(RenderStatus.self, from: data))
        }
      case "select":
        guard let ids = body["ids"] as? [NSNumber], ids.count <= 100_000 else {
          store.notice = tr("Map selection rejected. Selection unchanged.", "无法接收树图选区，原选区已保留。")
          updates = MapUpdates()
          update()
          return
        }
        store.select(ids.map(\.uint32Value))
      case "navigate": if let id = body["id"] as? UInt32, id < 0x8000_0000 { store.navigate(id) }
      case "open-level":
        guard let group = MapGroup(body, info: false) else {
          store.notice = tr("This group could not be opened. Try refreshing the map.",
                            "无法展开这一组，请尝试刷新树图。")
          return
        }
        store.openMapLevel(ids: group.ids, count: group.count, holds: group.holds)
      case "level-up":
        if store.inMapLevel { store.mapLevelUp() }
      case "level-info":
        guard store.inMapLevel, let group = MapGroup(body, info: true) else { return }
        store.updateMapLevel(count: group.count, holds: group.holds)
      case "level-context", "folder-context":
        showGroupMenu(body, folder: action == "folder-context")
      case "context": showContextMenu()
      case "error": store.notice = body["message"] as? String
      default: break
      }
    }
    func webView(
      _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
      decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) { decisionHandler(navigationAction.request.url?.scheme == "tessera" ? .allow : .cancel) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
      store.webReady = false
      webView.reload()
      store.notice = tr(
        "The map process restarted; the scan data was preserved.", "树图进程已重启，扫描数据已保留。")
    }
    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
      serve(urlSchemeTask)
    }
    func serve(_ urlSchemeTask: WKURLSchemeTask) {
      let key = ObjectIdentifier(urlSchemeTask)
      tasks[key] = urlSchemeTask
      guard let url = urlSchemeTask.request.url, url.host == "app" else {
        finish(urlSchemeTask, key: key, data: nil, mime: "text/plain", code: 404)
        return
      }
      if url.path == "/tile-name" {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ key: String) -> String { items.first { $0.name == key }?.value ?? "" }
        guard let generation = UInt32(value("generation")), generation == store.generation,
          let core = store.handle, let id = UInt32(value("id")), id < 0x8000_0000
        else {
          finish(urlSchemeTask, key: key, data: nil, mime: "text/plain", code: 404)
          return
        }
        store.worker.async { [weak self] in
          let name = unpack(ts_tile_name(core.pointer, id))
          DispatchQueue.main.async {
            guard let self, let task = self.tasks[key] else { return }
            let valid = self.store.generation == generation && !name.isEmpty
            self.finish(
              task, key: key, data: valid ? name : nil, mime: "text/plain; charset=utf-8",
              code: valid ? 200 : 404)
          }
        }
      } else if url.path == "/layout" {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ key: String) -> String { items.first { $0.name == key }?.value ?? "" }
        guard let generation = UInt32(value("generation")), generation == store.generation,
          let core = store.handle, let view = UInt32(value("view")),
          let width = Float(value("width")), let height = Float(value("height")), width.isFinite,
          height.isFinite, width > 0, height > 0, width <= 16384, height <= 16384
        else {
          finish(urlSchemeTask, key: key, data: nil, mime: "text/plain", code: 409)
          return
        }
        let logical = value("logical") == "true"
        let force = value("force") == "true"
        let level = items.first { $0.name == "level" }
        let fit = items.first { $0.name == "fit" }
        let metrics = fit?.value.flatMap(mapSizeFit)
        let token = store.mapLevel
        let inLevel = store.inMapLevel
        guard (level == nil ? token == 0 : UInt32(level?.value ?? "") == token),
          fit == nil || metrics != nil,
          !inLevel || (view == store.view && logical == store.logical)
        else {
          finish(urlSchemeTask, key: key, data: nil, mime: "text/plain", code: 409)
          return
        }
        // A search can finish between JS issuing a request and the worker
        // returning its layout. Do not present that race as an I/O failure.
        let search = items.first { $0.name == "search" }
        let searchID = store.searchID
        guard search == nil ? searchID == 0 : UInt32(search?.value ?? "") == searchID else {
          finish(urlSchemeTask, key: key, data: nil, mime: "text/plain", code: 412)
          return
        }
        let hidden = store.mapHiddenIDs
        let trace = store.showRenderStatus || diagnosticsFile != nil ? UInt64(value("trace")) : nil
        let session = diagnostics.session
        let mainCpuQueued = trace == nil ? 0 : clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let queued = trace == nil ? 0 : DispatchTime.now().uptimeNanoseconds
        store.worker.async { [weak self] in
          let started = trace == nil ? 0 : DispatchTime.now().uptimeNanoseconds
          let buffer = hidden.withUnsafeBufferPointer { ids in
            (metrics ?? []).withUnsafeBufferPointer { fit in
              ts_layout_map(
                core.pointer, view, width, height, logical, force, ids.baseAddress, ids.count,
                inLevel, fit.isEmpty ? nil : fit.baseAddress)
            }
          }
          let returned = trace == nil ? 0 : DispatchTime.now().uptimeNanoseconds
          let data = unpack(buffer)
          let copied = trace == nil ? 0 : DispatchTime.now().uptimeNanoseconds
          DispatchQueue.main.async {
            let received = trace == nil ? 0 : DispatchTime.now().uptimeNanoseconds
            let mainCpuReceived = trace == nil ? 0 : clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            guard let self, let urlSchemeTask = self.tasks[key] else { return }
            guard self.store.searchID == searchID else {
              self.finish(urlSchemeTask, key: key, data: nil, mime: "text/plain", code: 412)
              return
            }
            guard self.store.generation == generation, self.store.mapLevel == token,
              !force || !data.isEmpty
            else {
              self.finish(urlSchemeTask, key: key, data: nil, mime: "text/plain", code: 409)
              return
            }
            self.finish(
              urlSchemeTask, key: key, data: data, mime: "application/octet-stream",
              code: data.isEmpty ? 204 : 200)
            if let trace {
              self.diagnostics.record(
                session: session, id: trace, generation: generation, view: view,
                width: width, height: height, force: force, bytes: data.count, queued: queued,
                started: started, returned: returned, copied: copied, received: received,
                finished: DispatchTime.now().uptimeNanoseconds,
                mainCpuQueued: mainCpuQueued, mainCpuReceived: mainCpuReceived)
            }
          }
        }
      } else {
        guard !url.pathComponents.contains(".."),
          let root = Bundle.main.resourceURL?.appendingPathComponent("web")
        else {
          finish(urlSchemeTask, key: key, data: nil, mime: "text/plain", code: 404)
          return
        }
        let file = root.appendingPathComponent(String(url.path.dropFirst()))
        guard file.standardizedFileURL.pathComponents.starts(with: root.pathComponents) else {
          finish(urlSchemeTask, key: key, data: nil, mime: "text/plain", code: 404)
          return
        }
        let type =
          file.pathExtension == "js"
          ? "application/javascript" : file.pathExtension == "css" ? "text/css" : "text/html"
        let data = try? Data(contentsOf: file)
        finish(urlSchemeTask, key: key, data: data, mime: type, code: data == nil ? 404 : 200)
      }
    }
    func finish(
      _ task: WKURLSchemeTask, key: ObjectIdentifier, data: Data?, mime: String, code: Int
    ) {
      guard tasks.removeValue(forKey: key) != nil, let url = task.request.url else { return }
      let response = HTTPURLResponse(
        url: url, statusCode: code, httpVersion: "HTTP/1.1",
        headerFields: [
          "Content-Type": mime, "Cache-Control": "no-store",
          "Content-Length": String(data?.count ?? 0),
        ])!
      task.didReceive(response)
      if let data { task.didReceive(data) }
      task.didFinish()
    }
    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
      tasks.removeValue(forKey: ObjectIdentifier(urlSchemeTask))
    }
    // A synthetic group is not a file. Never offer actions on an unrelated
    // selection. Revalidate the original click after the tracking loop.
    func showGroupMenu(_ body: [String: Any], folder: Bool) {
      let menu = NSMenu()
      let item = NSMenuItem(
        title: folder ? tr("Open Folder", "进入文件夹") : tr("Zoom In", "展开小项目"),
        action: #selector(openGroup(_:)), keyEquivalent: "")
      var request = body
      request["action"] = folder ? "navigate" : "open-level"
      item.representedObject = request
      item.target = self
      menu.addItem(item)
      menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }
    @objc private func openGroup(_ item: NSMenuItem) {
      if let request = item.representedObject as? [String: Any] { receive(request) }
    }
    func showContextMenu() {
      let menu = NSMenu()
      func add(_ title: String, _ selector: Selector, _ enabled: Bool) {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
        item.target = self
        item.isEnabled = enabled
        menu.addItem(item)
      }
      add(tr("Show in Finder", "在 Finder 中显示"), #selector(reveal), !store.selection.isEmpty)
      add(tr("Copy Path", "复制路径"), #selector(copyPath), !store.selection.isEmpty)
      menu.addItem(.separator())
      add(tr("Move to Trash", "移入废纸篓"), #selector(trash), store.canDelete)
      add(tr("Delete Permanently…", "永久删除…"), #selector(purge), store.canDelete)
      menu.autoenablesItems = false
      menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }
    @objc func reveal() { store.reveal() }
    @objc func copyPath() { store.copyPaths() }
    @objc func trash() { store.remove(permanent: false) }
    @objc func purge() { store.remove(permanent: true) }
  }
}
