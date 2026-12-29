import AppKit
import SwiftUI

extension NativeTests {
  // Exercise confirmation policy with in-memory rows, without a scan or a sheet.
  @MainActor static func testSelectionSnapshot() {
    let store = Store(volumeReader: { ([], []) })
    defer { store.close() }
    let row = ListEntry(id: 1, name: "one", disk: 1, logical: 1, dir: false)
    let other = ListEntry(id: 2, name: "two", disk: 2, logical: 2, dir: false)
    store.listVisible = true
    store.entries = [row, other]
    assert(store.selectionSnapshot.outsideList == 0)
    store.select([1, 2])
    let loaded = store.selectionSnapshot
    assert(!loaded.needsConfirmation(permanent: false))
    assert(loaded.needsConfirmation(permanent: true))
    assert(loaded.needsConfirmation(permanent: false, alwaysConfirm: true))
    store.entries.reverse()
    assert(store.selectionSnapshot == loaded)
    store.entries = [row]
    let request = store.selectionSnapshot
    assert(request.ids == [1, 2] && request.outsideList == 1)
    assert(request.summary.contains("2") && request.summary.contains("1"))
    assert(request.needsConfirmation(permanent: false))
    assert(request.needsConfirmation(permanent: true))
    store.select([1, 3])
    assert(store.selectionSnapshot != request, "same counts but different IDs")
    store.select([1, 2])
    store.view = 5
    assert(store.selectionSnapshot != request)
    store.view = 0
    store.generation &+= 1
    assert(store.selectionSnapshot != request, "IDs may be reused after rescan")
    store.listVisible = false
    assert(store.selectionSnapshot.outsideList == nil && store.selection == [1, 2])
    assert(!store.selectionSnapshot.needsConfirmation(permanent: false))
  }

  @MainActor static func testBrowserPreferences() {
    let name = "Tessera-browser-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: name)!
    defer { defaults.removePersistentDomain(forName: name) }
    defaults.set("unrelated", forKey: "other")
    let first = Store(volumeReader: { ([], []) }, browserDefaults: defaults)
    defer { first.close() }
    first.setLogical(true)
    first.setColorByAge(true)
    first.listVisible = true
    first.inspectorVisible = false
    first.browser.filesWidth = 292
    first.browser.detailsWidth = 288
    first.setListSort(.modifiedAscending)
    let restored = Store(volumeReader: { ([], []) }, browserDefaults: defaults)
    defer { restored.close() }
    assert(restored.logical && restored.colorByAge && restored.listVisible && !restored.inspectorVisible)
    assert(restored.listSort == .modifiedAscending && restored.browser.filesWidth == 292)
    assert(restored.browser.detailsWidth == 288)
    let isolated = BrowserPreferences(nil)
    assert(!isolated.listVisible && isolated.inspectorVisible && !isolated.colorByAge)
    assert(isolated.listSort == .sizeDescending && !isolated.logical)
    restored.browser.filesWidth = .nan
    restored.browser.detailsWidth = 2000
    assert(restored.browser.filesWidth == 210 && restored.browser.detailsWidth == 300)
    restored.resetBrowserPreferences()
    let reset = BrowserPreferences(defaults)
    assert(reset.filesWidth == 210 && reset.detailsWidth == 210)
    assert(!reset.logical && !reset.listVisible && reset.inspectorVisible && !reset.colorByAge)
    assert(reset.listSort == .sizeDescending && defaults.string(forKey: "other") == "unrelated")
  }

  @MainActor static func testQuickLook(in root: URL) throws {
    let fm = FileManager.default
    let folder = root.appendingPathComponent("quick-look", isDirectory: true)
    let sub = folder.appendingPathComponent("sub", isDirectory: true)
    try fm.createDirectory(at: sub, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: folder) }
    let one = folder.appendingPathComponent("first.txt"), two = folder.appendingPathComponent("last.txt")
    try Data([1]).write(to: one)
    try Data([2]).write(to: two)
    let store = Store(volumeReader: { ([], []) })
    defer { store.close() }
    store.start(folder)
    try wait { store.status.done }
    store.monitor?.stop()
    let core = store.handle!
    let children = try decode([Entry].self, ts_children(core.pointer, 0, 0, false))
    let first = children.first { $0.name == "first.txt" }!
    let last = children.first { $0.name == "last.txt" }!
    let dir = children.first { $0.dir }!
    assert(PreviewFile(dir) == nil)
    func altered(_ entry: Entry, path: String, flags: UInt16) throws -> Entry {
      var value = try JSONSerialization.jsonObject(with: JSONEncoder().encode(entry)) as! [String: Any]
      value["pathBytes"] = Array(path.utf8)
      value["flags"] = flags
      return try JSONDecoder().decode(Entry.self, from: JSONSerialization.data(withJSONObject: value))
    }
    let cloud = try altered(first, path: first.path, flags: 32)
    assert(PreviewFile(cloud) == nil)
    let alias = root.appendingPathComponent("link")
    try fm.createSymbolicLink(at: alias, withDestinationURL: folder)
    defer { try? fm.removeItem(at: alias) }
    let linked = try altered(first, path: alias.appendingPathComponent(first.name).path, flags: 0)
    assert(PreviewFile(linked) == nil, "a symlink in a parent must not bypass inode verification")

    var presented = [String]()
    weak var opened: PreviewFile?
    let session = PreviewSession { file in
      opened = file
      if let file {
        assert(file.reference.isFileReferenceURL())
        presented.append(file.name)
      }
    }
    defer { session.close() }
    store.select([first.id, last.id])
    session.toggle(store)
    assert(!session.active && !store.canQuickLook)
    store.select([first.id])
    let gate = DispatchSemaphore(value: 0)
    store.worker.async { _ = gate.wait(timeout: .now() + 15) }
    session.toggle(store)
    store.select([last.id])
    session.update(store)
    gate.signal()
    try wait { opened?.name == last.name }
    assert(presented == [last.name])
    try fm.removeItem(at: two)
    try wait { !session.active && opened == nil }
    store.select([first.id])
    try wait { store.selected?.id == first.id }
    session.toggle(store)
    try wait { opened?.name == first.name }
    let ref = opened!.reference
    try Data([3]).write(to: one, options: .atomic)
    try wait { !session.active && opened == nil }
    assert(PreviewFile(first) == nil && ref.filePathURL == nil)
    let stale = try altered(last, path: one.path, flags: 0)
    assert(PreviewFile(stale) == nil)
    session.toggle(store)
    store.rescan()
    session.update(store)
    assert(!session.active)
    try wait { store.status.done }
    assert(presented == [last.name, first.name])
  }

  @MainActor static func testFileList(in root: URL) throws {
    testSelectionSnapshot()
    testBrowserPreferences()
    try testQuickLook(in: root)
    let fm = FileManager.default
    let folder = root.appendingPathComponent("table", isDirectory: true)
    let sub = folder.appendingPathComponent("inside", isDirectory: true)
    try fm.createDirectory(at: sub, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: folder) }
    try Data(repeating: 42, count: 80_000).write(to: sub.appendingPathComponent("only"))
    for index in 1...214 {
      try Data(repeating: 1, count: index).write(to: folder.appendingPathComponent("item-\(index)"))
    }
    let store = Store(volumeReader: { ([], []) })
    defer { store.close() }
    store.setLogical(true)
    store.start(folder)
    try wait { store.status.done }
    store.monitor?.stop()
    store.listVisible = true
    try wait { !store.listLoading && store.entries.count == 100 }
    let core = store.handle!
    var ids = [UInt32.max, store.entries[0].id, 0]
    let kept = ids.withUnsafeMutableBufferPointer {
      ts_live_ids(core.pointer, $0.baseAddress, $0.count)
    }
    assert(kept == 2 && Array(ids.prefix(kept)) == [store.entries[0].id, 0])
    assert(ts_live_ids(core.pointer, nil, 0) == 0)
    let host = NSHostingView(rootView: FileList(store: store))
    host.frame = NSRect(x: 0, y: 0, width: 260, height: 400)
    let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = host
    defer { window.contentView = nil }
    host.layoutSubtreeIfNeeded()
    func findTable(_ view: NSView) -> NSTableView? {
      if let table = view as? NSTableView { return table }
      for child in view.subviews {
        if let table = findTable(child) { return table }
      }
      return nil
    }
    let table = findTable(host)!
    let coordinator = table.delegate as! FileList.Coordinator
    func layout() {
      host.needsLayout = true
      host.layoutSubtreeIfNeeded()
      table.layoutSubtreeIfNeeded()
    }
    func cell(_ row: Int) -> NSTableCellView {
      table.scrollRowToVisible(row)
      layout()
      let cell = table.view(atColumn: 0, row: row, makeIfNecessary: true) as! NSTableCellView
      let item = store.entries[row]
      assert(cell.textField?.stringValue == item.name)
      let kind = item.dir ? tr("Folder", "文件夹") : tr("File", "文件")
      let icon = cell.subviews.first { $0.accessibilityRole() == .image }
      assert(icon?.accessibilityLabel() == kind)
      let size = sizeText(store.logical ? item.logical : item.disk)
      assert(cell.subviews.compactMap { ($0 as? NSTextField)?.stringValue }.contains(size))
      return cell
    }
    func symbol(_ row: Int) -> Data {
      let view = cell(row).subviews.first { $0.accessibilityRole() == .image }!
      let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 16, pixelsHigh: 16,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 64, bitsPerPixel: 32)!
      NSGraphicsContext.saveGraphicsState()
      defer { NSGraphicsContext.restoreGraphicsState() }
      NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
      NSColor.clear.setFill()
      NSRect(x: 0, y: 0, width: 16, height: 16).fill(using: .copy)
      view.draw(view.bounds)
      let pixels = Data(bytes: bitmap.bitmapData!, count: 16 * 64)
      assert(pixels.contains { $0 != 0 }, "missing file symbol")
      return pixels
    }
    func footer() -> NSButton {
      let row = store.entries.count
      table.scrollRowToVisible(row)
      layout()
      return table.view(atColumn: 0, row: row, makeIfNecessary: true) as! NSButton
    }
    func refresh() throws {
      let revision = store.status.rev
      store.dirty.insert(store.root!)
      store.flushDirty()
      try wait { store.status.rev != revision && !store.listLoading }
      layout()
    }

    layout()
    assert(table.numberOfRows == 101 && table.allowsMultipleSelection)
    assert(!coordinator.tableView(table, shouldSelectRow: 100))
    assert(store.entries[0].dir)
    let directory = store.entries[0].id
    let first = store.entries[1], last = store.entries[99]
    table.selectAll(nil)
    assert(table.selectedRowIndexes == IndexSet(integersIn: 0..<100))
    assert(store.selection == Set(store.entries.map(\.id)))
    table.selectRowIndexes([1, 99], byExtendingSelection: false)
    assert(store.selection == [first.id, last.id])
    table.selectRowIndexes([100], byExtendingSelection: false)
    assert(store.selection == [first.id, last.id] && table.selectedRowIndexes == [1, 99])
    for style in [NSAppearance.Name.aqua, .darkAqua] {
      NSAppearance(named: style)!.performAsCurrentDrawingAppearance {
        assert(symbol(0) != symbol(1), "folder and file symbols should differ")
      }
    }
    _ = cell(99)
    _ = cell(1)

    // The last selected ID moves outside page one without being deleted.
    // The visible bottom row changes but the footer stays in place.
    let button = footer()
    let bottom = cell(99)
    try Data(repeating: 9, count: 5000).write(to: folder.appendingPathComponent("larger"))
    try refresh()
    assert(store.entries[2].id == first.id && table.selectedRowIndexes == [2])
    assert(store.selection == [first.id, last.id])
    assert(store.selectionSnapshot.outsideList == 1)
    assert(store.entries[99].id != last.id && cell(99) === bottom)
    assert(footer() === button && button.target === coordinator && button.isEnabled)
    // A status refresh in flight must not eat the user's Load More action.
    store.poll(core, generation: store.generation)
    assert(button.sendAction(button.action, to: button.target))
    layout()
    assert(store.listLoading && !button.isEnabled)
    try wait { !store.listLoading && !store.pollBusy }
    layout()
    assert(table.numberOfRows == 201 && table.selectedRowIndexes == [2, 100])
    assert(store.selectionSnapshot.outsideList == 0)
    _ = cell(100)  // the former button now represents an ordinary file
    let before = store.entries
    store.setLogical(false)
    try wait { !store.listLoading }
    layout()
    let sizes = store.entries.map(\.disk)
    assert(sizes.count == 200 && sizes == sizes.sorted(by: >))
    let visibleSelection = Set(table.selectedRowIndexes.map { store.entries[$0].id })
    assert(visibleSelection == store.selection.intersection(store.entries.map(\.id)))
    _ = cell(1)
    store.setLogical(true)
    try wait { !store.listLoading }
    layout()
    assert(store.entries == before && table.selectedRowIndexes == [2, 100])
    _ = cell(1)

    // The old append is ahead of the reopen on the serial queue. It may
    // finish, but must never publish its rows, even for a single update.
    var published = [Int]()
    let observation = store.list.$entries.dropFirst().sink { published.append($0.count) }
    let oldButton = footer()
    assert(oldButton.sendAction(oldButton.action, to: oldButton.target))
    store.listVisible = false
    assert(store.entries.isEmpty && !store.listLoading && !store.listHasMore)
    table.deselectAll(nil)
    assert(store.selection == [first.id, last.id])
    layout()
    store.listVisible = true
    try wait { !store.listLoading }
    layout()
    observation.cancel()
    assert(published == [0, 200] && table.numberOfRows == 201)
    assert(oldButton.target == nil && table.selectedRowIndexes == [2, 100])
    let more = footer()
    assert(more.sendAction(more.action, to: more.target))
    try wait { !store.listLoading }
    layout()
    assert(table.numberOfRows == 216 && !store.listHasMore)
    _ = cell(200)
    _ = cell(215)

    try fm.removeItem(at: folder.appendingPathComponent(first.name))
    try refresh()
    try wait { store.selection == [last.id] && store.selected?.id == last.id }
    assert(table.numberOfRows == 215 && table.selectedRowIndexes == [99])
    try fm.removeItem(at: folder.appendingPathComponent(last.name))
    try refresh()
    try wait { store.selection.isEmpty && store.selected == nil }
    assert(!store.canDelete && table.selectedRowIndexes.isEmpty)

    // Dispatch the table's real double action with a deterministic clicked row.
    final class Click: NSTableView {
      var row = 0
      override var clickedRow: Int { row }
    }
    let click = Click()
    click.row = 1
    assert(NSApp.sendAction(table.doubleAction!, to: table.target, from: click))
    click.row = 0
    assert(NSApp.sendAction(table.doubleAction!, to: table.target, from: click))
    try wait { store.view == directory && store.entries.first?.name == "only" }
    layout()
    assert(store.history == [0] && table.numberOfRows == 1)
    assert(table.visibleRect.contains(table.rect(ofRow: 0)), "new folder must be visible")
    _ = cell(0)
    store.goBack()
    try wait { store.view == 0 && store.entries.count == 100 }
    layout()
    assert(table.numberOfRows == 101)
    var checked = false
    store.render = { [weak store] in
      guard let store, store.view == directory else { return }
      checked = true
      assert(store.entries.isEmpty && !store.listHasMore && store.selection.isEmpty)
    }
    store.navigate(directory)
    try wait { store.view == directory && store.entries.count == 1 }
    store.render = nil
    assert(checked)
    try fm.removeItem(at: sub)
    try refresh()
    try wait { store.view == 0 && store.entries.count == 100 }
    layout()
    assert(table.numberOfRows == 101 && !store.entries.contains(where: { $0.dir }))
    store.loadList(reset: false)
    store.rescan()
    table.selectRowIndexes([1], byExtendingSelection: false)
    assert(store.entries.isEmpty && store.selection.isEmpty)
    try wait { store.status.done && !store.listLoading && store.entries.count == 100 }
    layout()
    assert(table.numberOfRows == 101 && table.selectedRowIndexes.isEmpty)

    // An actual downward gesture may reach the threshold during inertia.
    // Layout and programmatic scrolls do not represent new user input.
    func wheel(_ y: CGFloat, _ phase: NSEvent.Phase, momentum: NSEvent.Phase = []) {
      coordinator.scrolled(table, deltaY: y, phase: phase, momentum: momentum)
    }
    table.scrollRowToVisible(0)
    layout()
    wheel(-1, .began)
    wheel(0, .ended)
    assert(!store.listLoading)
    _ = footer()
    layout()
    assert(!store.listLoading && store.entries.count == 100)
    wheel(-1, [], momentum: .began)
    assert(store.listLoading)
    wheel(-1, [], momentum: .changed)
    try wait { !store.listLoading }
    layout()
    assert(table.numberOfRows == 201 && store.selection.isEmpty)
    _ = footer()
    wheel(-1, [], momentum: .changed)
    wheel(0, [], momentum: .ended)
    wheel(-1, [], momentum: .changed)
    wheel(1, [])
    wheel(1, .began)
    wheel(0, .cancelled)
    wheel(-1, [], momentum: .changed)
    assert(!store.listLoading && store.entries.count == 200)

    // Exercise the NSScrollView input path with a local, phase-less wheel
    // event and close before the serial worker can publish the final page.
    let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                        wheel1: -16, wheel2: 0, wheel3: 0)!
    let scrollEvent = NSEvent(cgEvent: event)!
    assert(scrollEvent.scrollingDeltaY < 0 && scrollEvent.phase.isEmpty)
    var counts = [Int]()
    let changes = store.list.$entries.dropFirst().sink { counts.append($0.count) }
    table.enclosingScrollView!.scrollWheel(with: scrollEvent)
    assert(store.listLoading)
    store.listVisible = false
    layout()
    wheel(-1, [])
    assert(store.entries.isEmpty && !store.listLoading)
    store.listVisible = true
    try wait { !store.listLoading }
    layout()
    changes.cancel()
    assert(counts == [0, 200] && table.numberOfRows == 201)

    // AppKit still moves the selection and keeps focus before the append.
    _ = cell(198)
    table.selectRowIndexes([197], byExtendingSelection: false)
    assert(window.makeFirstResponder(table))
    let down = NSEvent.keyEvent(
      with: .keyDown, location: .zero, modifierFlags: [.numericPad, .function],
      timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
      context: nil, characters: "\u{f701}", charactersIgnoringModifiers: "\u{f701}",
      isARepeat: false, keyCode: 125)!
    table.keyDown(with: down)
    assert(store.listLoading && table.selectedRow == 198)
    let selectedID = store.entries[198].id
    try wait { !store.listLoading }
    layout()
    assert(!store.listHasMore && table.numberOfRows == 213)
    assert(store.selection == [selectedID] && window.firstResponder === table)
    _ = cell(212)
    wheel(-1, .began)
    assert(!store.listLoading)

    // Sorting applies to the full ranked result, including all pages.
    let menu = (table.enclosingScrollView!.superview as! FileList.ListView).sort
    for mode in ListSort.allCases {
      assert(menu.selectItem(withTag: Int(mode.rawValue)))
      assert(menu.sendAction(menu.action, to: menu.target))
      try wait { !store.listLoading }
      layout()
      assert(store.listSort == mode && store.entries.count == 213)
      assert(store.selection == [selectedID] && table.selectedRowIndexes.count == 1)
      assert(store.entries[table.selectedRow].id == selectedID)
      if mode == .sizeAscending {
        assert(store.entries.map(\.logical) == store.entries.map(\.logical).sorted())
      } else if mode == .modifiedAscending {
        assert(table.rowHeight > 24 && store.entries.first?.modified != nil)
        // Move an offscreen file above the first row without changing row
        // count or mode. Refresh the symbol, name, size and date in place.
        let top = cell(0)
        let file = store.entries.last { !$0.dir }!
        let stamp = Date(timeIntervalSince1970: 1_700_000_001)
        try fm.setAttributes([.modificationDate: stamp], ofItemAtPath: folder.appendingPathComponent(file.name).path)
        try refresh()
        assert(store.entries.first?.id == file.id && cell(0) === top)
        assert(top.toolTip == stamp.formatted(date: .abbreviated, time: .shortened))
        assert(store.entries[table.selectedRow].id == selectedID)
      }
    }
    store.setListSort(.sizeDescending)
    try wait { !store.listLoading }
    layout()
    assert(menu.selectedTag() == Int(ListSort.sizeDescending.rawValue) && table.rowHeight == 24)
    store.listVisible = false
    store.setSearchText("item-", immediately: true)
    try wait { store.searchID != 0 && !store.listLoading && !store.entries.isEmpty }
    layout()
    assert(!store.listVisible && store.showFileList && table.rowHeight > 24)
    assert(store.entries.first?.path != nil && cell(0).toolTip == store.entries.first?.path)
    table.selectRowIndexes([0], byExtendingSelection: false)
    assert(store.selection == [store.entries[0].id])
    store.setSearchText("")
    assert(!store.showFileList && store.entries.isEmpty && store.selection.isEmpty)
    store.listVisible = true

    // An old gesture must not carry into the next scan. A fresh request can
    // still be cancelled immediately on window close.
    store.rescan()
    try wait { store.status.done && !store.listLoading && store.entries.count == 100 }
    layout()
    _ = cell(94)
    wheel(-1, [], momentum: .changed)
    assert(!store.listLoading)
    wheel(-1, .began)
    assert(store.listLoading)
    store.close()
    assert(store.entries.isEmpty && !store.listHasMore && !store.listLoading && !store.canDelete)
  }
}
