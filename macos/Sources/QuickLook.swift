import AppKit
import Darwin
import Quartz
import SwiftUI
import WebKit

// Keep the opened inode alive until Quick Look stops using it. An NSURL file
// reference follows that inode, unlike a Swift URL bridged back to a pathname.
final class PreviewFile: @unchecked Sendable {
  let reference: NSURL
  let descriptor: Int32
  let name: String

  static func eligible(_ entry: Entry) -> Bool {
    // Directory, inaccessible, deleted, reparse point or cloud placeholder.
    !entry.dir && entry.identity != nil && entry.flags & 0x37 == 0
  }

  init?(_ entry: Entry) {
    guard Self.eligible(entry), let identity = entry.identity else { return nil }
    let policy = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
    guard policy >= 0, setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD,
      IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0 else { return nil }
    defer {
      _ = setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, policy)
    }
    func matches(_ info: stat) -> Bool {
      info.st_mode & S_IFMT == S_IFREG && info.st_flags & UInt32(SF_DATALESS) == 0
        && info.st_dev == identity.device && info.st_ino == identity.inode
    }
    // macOS may shorten /private/var to /var in an otherwise canonical URL.
    let raw = entry.url.path
    let path = ["/var/", "/tmp/", "/etc/"].contains(where: raw.hasPrefix) ? "/private" + raw : raw
    var info = stat()
    guard fstatat(AT_FDCWD, path, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0, matches(info) else { return nil }
    let fd = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
    guard fd >= 0 else { return nil }
    guard fstat(fd, &info) == 0, matches(info),
      let ref = CFURLCreateFileReferenceURL(nil, entry.url as CFURL, nil)?.takeRetainedValue() as NSURL?,
      ref.isFileReferenceURL(), let resolved = ref.filePathURL,
      fstatat(AT_FDCWD, resolved.path, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0, matches(info),
      fstatat(AT_FDCWD, path, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0, matches(info)
    else {
      Darwin.close(fd)
      return nil
    }
    descriptor = fd
    reference = ref
    name = entry.name
  }

  deinit { Darwin.close(descriptor) }
}

private extension Notification.Name {
  static let togglePreview = Notification.Name("TesseraTogglePreview")
  static let dismissPreview = Notification.Name("TesseraDismissPreview")
}

extension Store {
  var canQuickLook: Bool {
    guard handle != nil, !operation, !isScanning, selection.count == 1 else { return false }
    guard let selected else { return true } // The inspector may still be resolving the ID.
    return selection.contains(selected.id) && PreviewFile.eligible(selected)
  }

  func toggleQuickLook() { NotificationCenter.default.post(name: .togglePreview, object: self) }
  func dismissQuickLook() { NotificationCenter.default.post(name: .dismissPreview, object: self) }
}

// No Quick Look process is needed to exercise resolution, cancellation and
// invalidation. The presenter owns the preview view, the session owns the file.
@MainActor final class PreviewSession {
  private struct Request: Equatable {
    let generation, view, level, search, id: UInt32
  }
  private var request: Request?
  private var work: DispatchWorkItem?
  private var watch: DispatchSourceFileSystemObject?
  private var ticket: UInt64 = 0
  private let present: (PreviewFile?) -> Void
  var active: Bool { request != nil }

  init(present: @escaping (PreviewFile?) -> Void) { self.present = present }

  func toggle(_ store: Store) {
    if active { close() }
    else { update(store, opening: true) }
  }

  func update(_ store: Store, opening: Bool = false) {
    guard opening || active else { return }
    guard store.canQuickLook, let id = store.selection.first, let core = store.handle else {
      close()
      return
    }
    let next = Request(generation: store.generation, view: store.view, level: store.mapLevel,
                       search: store.searchID, id: id)
    guard request != next else { return }
    if let old = request, old.generation != next.generation || old.view != next.view
      || old.level != next.level || old.search != next.search {
      close()
      return
    }
    close()
    request = next
    let expected = store.selected?.identity
    let token = ticket
    let item = DispatchWorkItem { [weak self, weak store] in
      let entry = try? decode(Entry.self, ts_details(core.pointer, id))
      let file = entry.flatMap { item in
        item.id == id && (expected == nil || expected == item.identity) ? PreviewFile(item) : nil
      }
      DispatchQueue.main.async {
        guard let self, self.ticket == token else { return }
        self.work = nil
        guard let store, store.handle === core, store.canQuickLook,
          store.generation == next.generation, store.view == next.view, store.mapLevel == next.level,
          store.searchID == next.search, store.selection == [id] else {
          self.close()
          return
        }
        guard let file else {
          self.close()
          store.notice = tr("Quick Look requires an unchanged local file.", "快速查看仅支持未被替换的本地文件。")
          return
        }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: file.descriptor,
          eventMask: [.delete, .rename, .revoke, .write, .attrib], queue: .main)
        source.setEventHandler { [weak self] in
          guard let self, self.ticket == token else { return }
          self.close()
        }
        source.setCancelHandler { [file] in withExtendedLifetime(file) {} }
        self.watch = source
        source.resume()
        self.present(file)
      }
    }
    work = item
    store.worker.async(execute: item)
  }

  func close() {
    guard active else { return }
    ticket &+= 1
    work?.cancel()
    work = nil
    request = nil
    present(nil)
    watch?.cancel()
    watch = nil
  }
}

struct QuickLookAnchor: NSViewRepresentable {
  @ObservedObject var store: Store

  func makeCoordinator() -> Controller { Controller(store: store) }
  func makeNSView(context: Context) -> Anchor {
    let view = Anchor()
    view.controller = context.coordinator
    return view
  }
  func updateNSView(_ view: Anchor, context: Context) {
    context.coordinator.session.update(store)
  }
  static func dismantleNSView(_ view: Anchor, coordinator: Controller) {
    view.controller = nil
    coordinator.attach(nil)
  }

  final class Anchor: NSView {
    weak var controller: Controller?
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      controller?.attach(window)
    }
  }

  @MainActor final class Controller: NSObject, NSWindowDelegate {
    let store: Store
    weak var window: NSWindow?
    private var panel: NSPanel?
    private var monitor: Any?
    lazy var session = PreviewSession { [weak self] file in self?.present(file) }

    init(store: Store) { self.store = store }

    func attach(_ owner: NSWindow?) {
      guard owner !== window || owner == nil else { return }
      let center = NotificationCenter.default
      center.removeObserver(self)
      if let monitor { NSEvent.removeMonitor(monitor) }
      monitor = nil
      session.close()
      window = owner
      guard let owner else { return }
      center.addObserver(self, selector: #selector(toggle), name: .togglePreview, object: store)
      center.addObserver(self, selector: #selector(dismiss), name: .dismissPreview, object: store)
      center.addObserver(self, selector: #selector(refresh), name: .tesseraState, object: store)
      center.addObserver(self, selector: #selector(dismiss), name: NSWindow.willCloseNotification, object: owner)
      monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
        self?.handle(event) == true ? nil : event
      }
    }

    @objc private func toggle() { session.toggle(store) }
    @objc private func dismiss() { session.close() }
    @objc private func refresh() { session.update(store) }

    // Only the map and the file table own Space. Leave field editors, the
    // sidebar, buttons, menu shortcuts and other windows to AppKit.
    func handle(_ event: NSEvent) -> Bool {
      guard let window, let source = event.window, source === window || source === panel,
        source.attachedSheet == nil, !(source.firstResponder is NSText),
        event.modifierFlags.intersection([.shift, .command, .option, .control]).isEmpty
      else { return false }
      if source !== panel {
        var view = source.firstResponder as? NSView
        while let v = view {
          if v is NSTextField || v is NSControl && !(v is NSTableView) { return false }
          if v is WKWebView || (v as? NSTableView)?.tableColumns.first?.identifier.rawValue == "files" { break }
          view = v.superview
        }
        guard view != nil else { return false }
      }
      if event.keyCode == 53 && session.active { session.close(); return true }
      guard event.keyCode == 49, session.active || store.canQuickLook else { return false }
      if !event.isARepeat { toggle() }
      return true
    }

    private func present(_ file: PreviewFile?) {
      if let old = panel {
        panel = nil
        old.delegate = nil
        old.parent?.removeChildWindow(old)
        old.close()
      }
      guard let file, let window else { return }
      let frame = NSRect(x: 0, y: 0, width: 680, height: 500)
      guard let preview = QLPreviewView(frame: frame, style: .normal) else { return }
      let panel = NSPanel(contentRect: frame, styleMask: [.titled, .closable, .resizable],
                          backing: .buffered, defer: false)
      panel.isReleasedWhenClosed = false
      panel.title = file.name
      panel.delegate = self
      panel.contentView = preview
      preview.autostarts = false
      preview.shouldCloseWithWindow = true
      preview.previewItem = file.reference
      panel.setFrameOrigin(NSPoint(x: window.frame.midX - panel.frame.width / 2,
                                   y: window.frame.midY - panel.frame.height / 2))
      self.panel = panel
      window.addChildWindow(panel, ordered: .above)
      panel.orderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
      guard notification.object as? NSWindow === panel else { return }
      panel?.delegate = nil
      if let panel { panel.parent?.removeChildWindow(panel) }
      panel = nil
      session.close()
    }
  }
}
