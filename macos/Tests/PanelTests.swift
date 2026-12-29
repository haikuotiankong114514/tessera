import AppKit
import SwiftUI

// Exercise the real Content hierarchy and its list and inspector. A focusable
// NSView stands in for WebKit so this test needs no renderer process.
private final class TestSurface: NSView {
  override var acceptsFirstResponder: Bool { true }
}

struct PanelTestMap: NSViewRepresentable {
  @ObservedObject var store: Store
  func makeNSView(context: Context) -> NSView { TestSurface() }
  func updateNSView(_ view: NSView, context: Context) {}
}

@main @MainActor struct PanelTests {
  static func find<T: NSView>(_ view: NSView, _ type: T.Type, where test: (T) -> Bool) -> T? {
    if let item = view as? T, test(item) { return item }
    for child in view.subviews {
      if let item = find(child, type, where: test) { return item }
    }
    return nil
  }

  static func main() throws {
    NSApplication.shared.setActivationPolicy(.prohibited)
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("panel-tests-" + UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    for index in 1...215 {
      try Data(repeating: 1, count: index).write(to: root.appendingPathComponent("file-\(index)"))
    }
    let store = Store(volumeReader: { ([], []) })
    defer { store.close() }
    store.start(root)
    let host = NSHostingView(rootView: Content(store: store))
    host.frame = NSMakeRect(0, 0, 1430, 830)
    let window = NSWindow(contentRect: host.frame, styleMask: [.titled, .resizable],
                          backing: .buffered, defer: false)
    window.contentView = host
    func settle(_ seconds: Double = 0.04) {
      host.needsLayout = true
      host.layoutSubtreeIfNeeded()
      RunLoop.current.run(until: Date().addingTimeInterval(seconds))
      host.layoutSubtreeIfNeeded()
    }
    func wait(line: UInt = #line, _ condition: () -> Bool) {
      let end = Date().addingTimeInterval(8)
      while !condition() && Date() < end { settle(0.01) }
      precondition(condition(), "panel test timed out", line: line)
    }
    func files() -> NSTableView? {
      find(host, NSTableView.self) { $0.tableColumns.first?.identifier.rawValue == "files" }
    }
    func surface() -> TestSurface? { find(host, TestSurface.self) { _ in true } }

    wait { store.status.done && surface() != nil }
    settle(0.15)
    let map = surface()!
    var parent: NSView? = map.superview
    while let p = parent, !(p is NSSplitView) { parent = p.superview }
    let split = parent as! NSSplitView
    func show(_ list: Bool, _ inspector: Bool) {
      store.listVisible = list
      store.inspectorVisible = inspector
      wait { !store.listLoading && (files() != nil) == list }
      settle()
      precondition(surface() === map && !window.isVisible)
      precondition(split.arrangedSubviews.count == 1 + (list ? 1 : 0) + (inspector ? 1 : 0))
      precondition(map.frame.width >= 280)
      if !list { precondition(store.entries.isEmpty && !store.listHasMore) }
    }
    func move(_ divider: Int, to position: CGFloat) {
      split.setPosition(position, ofDividerAt: divider)
      settle()
    }
    func closeTo(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) <= 1 }
    var selection = Set<UInt32>()
    weak var released: NSTableView?
    autoreleasepool { @MainActor in
      show(true, true)
      let table = files()!
      released = table
      precondition(table.numberOfRows == 101)
      table.selectRowIndexes([1, 5], byExtendingSelection: false)
      selection = store.selection
      precondition(selection.count == 2)
      store.loadList(reset: false)
      wait { !store.listLoading && table.numberOfRows == 201 }
      precondition(window.makeFirstResponder(table))
      move(0, to: 250)
      move(1, to: split.bounds.width - split.dividerThickness - 240)
      precondition(closeTo(table.bounds.width, 250))
      precondition(closeTo(split.arrangedSubviews.last!.bounds.width, 240))
      show(true, false)
      precondition(files() === table && window.firstResponder === table)
      show(true, true)
      precondition(files() === table && window.firstResponder === table)
      precondition(closeTo(split.arrangedSubviews.last!.bounds.width, 240))
      precondition(closeTo(table.bounds.width, 250))
      show(false, true)
      precondition(window.firstResponder !== table)
    }
    wait { released == nil }
    precondition(window.makeFirstResponder(map))
    show(true, true)
    precondition(window.firstResponder === map)
    precondition(closeTo(files()!.bounds.width, 250))
    precondition(files()!.selectedRowIndexes == [1, 5] && store.selection == selection)
    precondition(files()!.numberOfRows == 201)
    window.setContentSize(NSMakeSize(900, 560))
    settle(0.1)
    precondition(host.frame.size == NSMakeSize(900, 560))
    precondition(map.frame.width >= 280 && files()!.bounds.width >= 210)
    precondition(split.arrangedSubviews.last!.bounds.width >= 210)
    // Overflow the breadcrumb strip in a narrow window. Only the map's
    // level changes; the directory table, page and map view must survive.
    let openTable = files()!
    let originalRows = store.entries
    for row in originalRows.prefix(7) {
      store.openMapLevel(ids: [row.id], count: 123456, holds: 6)
    }
    settle(0.1)
    precondition(store.mapLayers.count == 7 && store.selection.isEmpty)
    precondition(host.frame.size == NSMakeSize(900, 560) && map.frame.width >= 280)
    precondition(files() === openTable && openTable.numberOfRows == 201 && surface() === map)
    store.leaveMapLayers(to: 1)
    store.goForward()
    settle()
    precondition(store.mapLayers.count == 2 && store.entries == originalRows)
    store.navigate(store.view)
    store.select(Array(selection))
    settle()
    precondition(!store.inMapLevel && files() === openTable && surface() === map)
    show(false, false)
    precondition(closeTo(map.frame.width, split.bounds.width))
    show(true, true)
    precondition(store.selection == selection && files()!.numberOfRows == 201)
    window.setContentSize(NSMakeSize(1430, 830))
    settle(0.1)
    move(0, to: 0)
    precondition(closeTo(files()!.bounds.width, 210))
    move(0, to: split.bounds.width)
    precondition(closeTo(files()!.bounds.width, 380))
    move(1, to: 0)
    precondition(closeTo(split.arrangedSubviews.last!.bounds.width, 300))
    move(1, to: split.bounds.width)
    precondition(closeTo(split.arrangedSubviews.last!.bounds.width, 210))
    show(false, false)
    print("Native panel tests passed: resize, focus, selection, paging, release, map identity")
  }
}
