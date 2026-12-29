import AppKit
import Combine
import Foundation

@main struct NativeTests {
  @MainActor private static func testProgressObservers() {
    let store = Store(volumeReader: { ([], []) })
    defer { store.close() }
    store.listVisible = true
    store.select([1])
    var global = 0, scans = 0, lists = 0
    let browser = store.objectWillChange.sink { global += 1 }
    let scan = store.scanProgress.objectWillChange.sink { scans += 1 }
    let list = store.list.objectWillChange.sink { lists += 1 }
    withExtendedLifetime((browser, scan, list)) {
      for n in 1...100 {
        // Empty files advance the file count without changing bytes.
        let tick = ScanStatus(files: UInt64(n))
        store.status = tick
        store.status = tick
        let id: UInt32 = n.isMultiple(of: 2) ? 1 : 2
        store.entries = [ListEntry(id: id, name: "item", disk: 0, logical: 0, dir: false)]
        assert(store.selectionSnapshot.outsideList == (id == 1 ? 0 : 1))
      }
      assert(scans == 100 && lists == 100 && global == 0)
      store.status.done = true
      store.status.rev &+= 1
      assert(scans == 102 && global == 1)
      store.status = ScanStatus()
      assert(scans == 103 && global == 2)
    }
  }

  @MainActor static func wait(_ condition: () -> Bool, seconds: Double = 10, line: UInt = #line)
    throws
  {
    let deadline = Date().addingTimeInterval(seconds)
    while !condition() {
      if Date() > deadline { throw NSError(domain: "TestTimeout", code: Int(line)) }
      RunLoop.current.run(until: Date().addingTimeInterval(0.01))
    }
  }
  @MainActor static func main() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(
      "tessera-native-tests-" + UUID().uuidString, isDirectory: true)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    NSApplication.shared.setActivationPolicy(.prohibited)
    testProgressObservers()
    try testMapState()
    try testSearchAndAge(in: root)
    try testMapBridge(in: root)
    try testSlowVolumeRefresh()
    try testListPaging(in: root)
    try testLiveList(in: root)
    try testQueuedNavigation(in: root)
    try testMapLevels(in: root)
    try testQueuedSelection(in: root)
    try testFileList(in: root)
    if CommandLine.arguments.contains("--list-only") {
      print(
        "Passed map state, layout scheme and diagnostics, slow volumes, map levels, list paging, live ordering, directory removal and AppKit list interactions"
      )
      return
    }
    try testTrashUndoSafety(in: root)
    try testBatchRemoval(in: root)
    try testAccessSetup(in: root)
    let fixture = root.appendingPathComponent("fixture.txt")
    try Data(repeating: 1, count: 16001).write(to: fixture)
    let modified = Date(timeIntervalSince1970: 1_700_000_001)
    try fm.setAttributes([.modificationDate: modified], ofItemAtPath: fixture.path)
    let core = CoreHandle(url: root)
    try wait { (try? decode(ScanStatus.self, ts_status(core.pointer)).done) == true }
    let status = try decode(ScanStatus.self, ts_status(core.pointer))
    assert(status.files == 1 && status.logical == 16001)
    let list = try decode([Entry].self, ts_children(core.pointer, 0, 0, false))
    assert(list.count == 1)
    let file = list[0]
    let details = try decode(Entry.self, ts_details(core.pointer, file.id))
    assert(details.modified == 1_700_000_001_000)
    assert(details.flags & 0xf000 == 0)
    assert(
      String(decoding: unpack(ts_tile_name(core.pointer, file.id)), as: UTF8.self) == file.name)
    assert(unpack(ts_tile_name(core.pointer, UInt32.max)).isEmpty)
    let layout = unpack(ts_layout(core.pointer, 0, 800, 600, false, false))
    assert(layout.count >= 36)
    assert(Array(layout.prefix(4)) == [84, 83, 82, 76])
    let headerSize = layout.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 6, as: UInt16.self) }
    let recordSize = layout.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 12, as: UInt32.self) }
    assert(UInt16(littleEndian: headerSize) >= 36 && UInt32(littleEndian: recordSize) >= 56)
    assert(
      unpack(ts_layout(core.pointer, 0, 800, 600, false, false)).isEmpty,
      "unchanged picture must not cross the WebKit bridge")
    let validated = try decode(Entry.self, ts_validate(core.pointer, file.id))
    assert(validated.identity == file.identity)
    try Data([2]).write(to: root.appendingPathComponent("replacement"))
    try fm.removeItem(at: file.url)
    try fm.moveItem(at: root.appendingPathComponent("replacement"), to: file.url)
    let staleDetails = try decode(Entry.self, ts_details(core.pointer, file.id))
    assert(staleDetails.modified == nil)
    let rejected =
      try JSONSerialization.jsonObject(with: unpack(ts_validate(core.pointer, file.id)))
      as! [String: Any]
    assert(rejected["error"] as? String == "staleTarget")
    let raw = root.path.utf8.map { $0 }
    _ = raw.withUnsafeBufferPointer { unpack(ts_refresh(core.pointer, $0.baseAddress, $0.count)) }
    let replacement = try decode([Entry].self, ts_children(core.pointer, 0, 0, false))[0]
    try SecureRemoval.remove(replacement)
    assert(!fm.fileExists(atPath: file.url.path))
    let stableElapsed = try decode(ScanStatus.self, ts_status(core.pointer)).elapsedMs
    RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    let elapsedAfter = try decode(ScanStatus.self, ts_status(core.pointer)).elapsedMs
    assert(elapsedAfter == stableElapsed)
    // Removing a directory must not traverse a symlink to its sibling.
    let outside = root.appendingPathComponent("outside.txt")
    try Data([1]).write(to: outside)
    let folder = root.appendingPathComponent("symlink-fixture", isDirectory: true)
    try fm.createDirectory(at: folder, withIntermediateDirectories: false)
    try fm.createSymbolicLink(
      at: folder.appendingPathComponent("link"), withDestinationURL: outside)
    _ = raw.withUnsafeBufferPointer { unpack(ts_refresh(core.pointer, $0.baseAddress, $0.count)) }
    let folderEntry = try decode([Entry].self, ts_children(core.pointer, 0, 0, false)).first {
      $0.name == "symlink-fixture"
    }!
    try SecureRemoval.remove(folderEntry)
    assert(!fm.fileExists(atPath: folder.path) && fm.fileExists(atPath: outside.path))
    try fm.removeItem(at: outside)
    // Real native state transitions, using disposable files only.
    try Data([1, 2, 3]).write(to: root.appendingPathComponent("trash-test"))
    let store = Store()
    store.start(root)
    try wait { store.status.done }
    let own = try decode([Entry].self, ts_children(store.handle!.pointer, 0, 0, false))[0]
    store.select([own.id])
    try wait { store.selected != nil }
    let localOnly = CommandLine.arguments.contains("--local-only")
    if !localOnly {
      store.remove(permanent: false)
      try wait { !store.operation }
      assert(!fm.fileExists(atPath: own.url.path), store.notice ?? "Trash move failed")
      assert(store.canUndo)
      store.undo()
      try wait { !store.operation }
      assert(fm.fileExists(atPath: own.url.path))
    }
    let touch = TouchBarAnchor.Controller(store)
    touch.install()
    guard let bar = touch.bar else { fatalError("Touch Bar missing") }
    _ = touch.touchBar(bar, makeItemForIdentifier: touch.identifier("undo"))
    _ = touch.touchBar(bar, makeItemForIdentifier: touch.identifier("stop"))
    touch.refresh()
    assert(touch.buttons["stop"]?.isEnabled == false)
    store.close()

    let cacheStore = Store()
    let first = root.appendingPathComponent("first-location", isDirectory: true)
    let other = root.appendingPathComponent("second-location", isDirectory: true)
    try fm.createDirectory(at: first, withIntermediateDirectories: false)
    try fm.createDirectory(at: other, withIntermediateDirectories: false)
    try Data([1]).write(to: first.appendingPathComponent("initial.txt"))
    cacheStore.start(first)
    try wait { cacheStore.status.done }
    let firstScan = cacheStore.handle!
    let watched = cacheStore.liveUpdatesAvailable
    cacheStore.start(first)
    assert(
      cacheStore.handle === firstScan, "clicking the active location must not restart its scan")
    cacheStore.start(other)
    try wait { cacheStore.status.done }
    if !localOnly || !watched {
      try Data([8, 9]).write(to: first.appendingPathComponent("added-while-away.txt"))
    }
    cacheStore.start(first)
    if localOnly && !watched {
      assert(cacheStore.handle !== firstScan, "an unwatched tree must not be reused")
      try wait { cacheStore.status.done && cacheStore.status.files == 2 }
      print("Verified a fresh scan after leaving an unwatched folder")
    } else {
      assert(
        cacheStore.handle === firstScan && cacheStore.status.done,
        "switching back should reuse the scan")
      if !localOnly { try wait { cacheStore.status.files == 2 } }
    }
    cacheStore.rescan()
    assert(cacheStore.handle !== firstScan, "manual rescan must start a fresh scan")
    try wait { cacheStore.status.done }
    cacheStore.close()
    if localOnly {
      print("Passed local native tests including selection bursts, navigation, map levels, layout, file identity, temporary removal, Touch Bar state and cache policy. Skipped system Trash/Undo and FSEvents delivery.")
      return
    }
    print(
      "Native tests passed: C ABI, binary layout, unchanged-layout suppression, identity replacement, descriptor-relative delete, elapsed time, Trash + Undo, Touch Bar state, and access setup."
    )
  }

  @MainActor static func testListPaging(in root: URL) throws {
    let folder = root.appendingPathComponent("pages", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    func addFiles(_ indices: Range<Int>) throws {
      for i in indices {
        try Data(repeating: 1, count: i % 4 + 1).write(to: folder.appendingPathComponent("f-\(i)"))
      }
    }
    try addFiles(0..<100)
    let store = Store(volumeReader: { ([], []) })
    defer {
      store.close()
      assert(store.listTotal == nil)
    }
    store.listVisible = true
    store.start(folder)
    try wait { store.status.done && store.entries.count == 100 && !store.listLoading }
    assert(store.listTotal == 100 && !store.listHasMore)
    store.monitor?.stop()
    try addFiles(100..<215)
    store.rescan()
    assert(store.listTotal == nil && store.entries.isEmpty)
    try wait { store.status.done && store.entries.count == 100 && !store.listLoading }
    assert(store.listTotal == 215 && store.listHasMore)
    var totals = [Int?]()
    let observer = store.list.$total.sink { totals.append($0) }
    defer { observer.cancel() }
    store.loadList(reset: false)
    store.setLogical(true) // supersede the pending append with a new first page
    try wait { !store.listLoading }
    assert(store.entries.count == 100)
    store.loadList(reset: false)
    store.loadList(reset: false)
    try wait { !store.listLoading }
    assert(store.entries.count == 200 && store.listTotal == 215)
    store.loadList(reset: false)
    assert(store.listTotal == 215 && store.listLoading)
    try wait { !store.listLoading }
    assert(store.entries.count == 215 && Set(store.entries.map(\.id)).count == 215)
    assert(!store.listHasMore && store.listTotal == 215 && totals == [215])
    assert(store.entries.map(\.logical) == store.entries.map(\.logical).sorted(by: >))
    try testQueuedListReads(in: folder)
  }

  @MainActor static func testQueuedListReads(in folder: URL) throws {
    let store = Store(volumeReader: { ([], []) })
    defer { store.close() }
    store.start(folder)
    try wait { store.status.done && !store.pollBusy }
    store.monitor?.stop()
    let read = store.readListPage
    let calls = DispatchSemaphore(value: 0)
    store.readListPage = { core, id, offset, limit, logical in
      calls.signal()
      return read(core, id, offset, limit, logical)
    }

    // Hold the serial worker until every request is queued. Count actual
    // page reads, not just the ones whose results reach the UI.
    func queued(_ expected: Int, _ changes: () -> Void) throws {
      let gate = DispatchSemaphore(value: 0), drained = DispatchSemaphore(value: 0)
      store.worker.async { _ = gate.wait(timeout: .now() + 20) }
      changes()
      store.worker.async { DispatchQueue.main.async { drained.signal() } }
      gate.signal()
      try wait { drained.wait(timeout: .now()) == .success }
      for _ in 0..<expected { assert(calls.wait(timeout: .now()) == .success) }
      assert(calls.wait(timeout: .now()) == .timedOut)
      assert(!store.listLoading)
    }

    try queued(0) {
      for _ in 0..<100 {
        store.listVisible = true
        store.listVisible = false
      }
    }
    assert(store.entries.isEmpty && !store.listHasMore)
    try queued(1) {
      store.listVisible = true
      for _ in 0..<99 { store.setLogical(!store.logical) }
    }
    assert(store.logical && store.entries.count == 100 && store.listHasMore)
    try queued(1) {
      store.loadList(reset: false)
      store.loadList(reset: false)
    }
    assert(store.entries.count == 200 && store.listHasMore)
    let selected = store.entries.last!.id
    try queued(1) {
      store.loadList(reset: false)
      store.select([selected])
      store.listVisible = false
      assert(store.listTotal == nil)
      store.listVisible = true
    }
    assert(store.entries.count == 200 && store.selected?.id == selected && store.listTotal == 215)

    // Supersede an append that already entered the reader. The replacement
    // has the same generation, view and size mode, so only its ticket differs.
    let entered = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
    store.readListPage = { core, id, offset, limit, logical in
      let page = read(core, id, offset, limit, logical)
      entered.signal()
      _ = resume.wait(timeout: .now() + 20)
      // Tag the obsolete reply to detect even a transient stale total.
      return page.map {
        ListPage(entries: $0.entries, hasMore: $0.hasMore, total: $0.total + 1, rev: $0.rev)
      }
    }
    var counts = [Int]()
    let observer = store.list.$entries.sink { counts.append($0.count) }
    var totals = [Int?]()
    let totalObserver = store.list.$total.sink { totals.append($0) }
    defer { observer.cancel(); totalObserver.cancel() }
    store.loadList(reset: false)
    try wait { entered.wait(timeout: .now()) == .success }
    store.readListPage = read
    store.loadList(reset: true)
    resume.signal()
    try wait { !store.listLoading }
    assert(!counts.contains(215) && store.entries.count == 200 && store.listHasMore)
    assert(totals == [215])
    store.readListPage = { _, _, _, _, _ in nil }
    store.loadList(reset: false)
    try wait { !store.listLoading }
    assert(store.listTotal == 215 && store.entries.count == 200 && store.listLoadFailed)
    store.readListPage = read
    store.retryList()
    try wait { !store.listLoading }
    assert(!store.listLoadFailed && store.entries.count == 215 && !store.listHasMore)
    assert(store.listProgress.contains("215"))
    store.readListPage = { _, _, _, _, _ in nil }
    store.loadList(reset: true)
    try wait { !store.listLoading }
    assert(store.listTotal == nil && store.entries.isEmpty && !store.listHasMore && store.listLoadFailed)
    store.readListPage = read
    store.retryList()
    try wait { !store.listLoading }
    assert(!store.listLoadFailed && store.entries.count == 215 && store.listTotal == 215)
    store.listVisible = false
    assert(store.listProgress.isEmpty && !store.listLoadFailed)
  }

  @MainActor static func testQueuedSelection(in root: URL) throws {
    let fm = FileManager.default
    let base = root.appendingPathComponent("selections", isDirectory: true)
    try fm.createDirectory(at: base, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: base) }
    for name in ["first", "second"] {
      try Data([1]).write(to: base.appendingPathComponent(name))
    }
    let store = Store(volumeReader: { ([], []) })
    defer { store.close() }
    store.start(base)
    try wait { store.status.done && !store.pollBusy }
    store.monitor?.stop()
    let core = store.handle!
    let rows = try decode(ListPage.self, ts_list_page(core.pointer, 0, 0, 100, false))
      .entries.sorted { $0.id < $1.id }
    let low = rows[0].id, high = rows[1].id
    var published = [UInt32]()
    let observer = store.$selected.compactMap { $0?.id }.sink { published.append($0) }
    defer { observer.cancel() }

    func blocked(_ body: () throws -> Void) rethrows {
      let gate = DispatchSemaphore(value: 0)
      store.worker.async { _ = gate.wait(timeout: .now() + 20) }
      defer { gate.signal() }
      try body()
    }

    // One live ID plus 9,999 obsolete IDs. Only the first and final snapshots
    // should reach the serial worker, and only the final result may publish.
    let before = store.selectionRequest
    blocked {
      var ids = Array(UInt32(100_000)..<UInt32(110_000))
      for i in 0..<100 {
        ids[0] = i.isMultiple(of: 2) ? low : high
        ids[1] = UInt32(200_000 + i)
        store.select(ids)
      }
      assert(store.selection.count == 10_000 && store.selectionRequest == before + 1)
    }
    try wait { store.selection == [high] && store.selected?.id == high }
    assert(store.selectionRequest == before + 2 && published == [high])

    // Poll's callback asks to validate the same IDs again. The first read
    // sees the old tree, then the queued refresh removes the lower ID.
    published.removeAll()
    let path = Array(store.root!.path.utf8)
    try blocked {
      store.poll(core, generation: store.generation)
      store.select([low, high])
      try fm.removeItem(at: base.appendingPathComponent(rows[0].name))
      store.worker.async {
        _ = path.withUnsafeBufferPointer { unpack(ts_refresh(core.pointer, $0.baseAddress, $0.count)) }
      }
    }
    try wait { store.selection == [high] && store.selected?.id == high }
    assert(store.selectionRequest == before + 4 && published == [high])

    // An obsolete callback must not launch another read or leave the new
    // generation busy. The new scan can reuse an ID for a different file.
    published.removeAll()
    blocked {
      store.select([low])
      store.select([high])
      store.rescan()
    }
    try wait { store.status.done && !store.pollBusy }
    assert(store.selection.isEmpty && store.selected == nil && published.isEmpty)
    assert(store.selectionRequest == before + 5)
    let page = try decode(ListPage.self, ts_list_page(store.handle!.pointer, 0, 0, 100, false))
    let survivor = page.entries[0]
    store.select([survivor.id])
    try wait { store.selected?.name == survivor.name }
    assert(store.selectionRequest == before + 6 && published == [survivor.id])
  }

  @MainActor static func testQueuedNavigation(in root: URL) throws {
    let fm = FileManager.default
    let base = root.appendingPathComponent("navigation", isDirectory: true)
    let first = base.appendingPathComponent("first", isDirectory: true)
    let second = base.appendingPathComponent("second", isDirectory: true)
    try fm.createDirectory(at: first, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: base) }
    try fm.createDirectory(at: second, withIntermediateDirectories: false)
    try Data([1]).write(to: base.appendingPathComponent("file"))
    let store = Store(volumeReader: { ([], []) })
    defer { store.close() }
    store.listVisible = true
    store.start(base)
    try wait { store.status.done && store.entries.count == 3 }
    store.monitor?.stop()
    let a = store.entries.first { $0.name == "first" }!.id
    let b = store.entries.first { $0.name == "second" }!.id
    let file = store.entries.first { $0.name == "file" }!.id
    func drain() throws {
      let barrier = DispatchSemaphore(value: 0)
      store.worker.async { DispatchQueue.main.async { barrier.signal() } }
      try wait { barrier.wait(timeout: .now()) == .success }
    }

    // No main-queue callback can run between commands in each pair.
    store.navigate(a)
    store.navigate(b)
    try drain()
    assert(store.view == b && store.history == [0] && store.forward.isEmpty)
    store.navigate(a)
    store.navigate(a)
    try drain()
    assert(store.view == a && store.history == [0, b])
    store.goBack()
    store.goBack()
    try drain()
    assert(store.view == 0 && store.history.isEmpty && store.forward == [a, b])
    store.goForward()
    store.goForward()
    try drain()
    assert(store.view == a && store.history == [0, b] && store.forward.isEmpty)
    store.goBack()
    try drain()
    assert(store.view == b && store.history == [0] && store.forward == [a])
    store.goBack()
    store.goForward()
    try drain()
    assert(store.view == b && store.history == [0] && store.forward == [a])

    try fm.removeItem(at: first)
    let revision = store.status.rev
    store.dirty.insert(store.root!)
    store.flushDirty()
    try wait { store.status.rev != revision && !store.listLoading }
    store.goForward()
    try drain()
    assert(store.view == b && store.history == [0] && store.forward.isEmpty)
    store.navigate(a)
    try drain()
    store.navigate(file)
    try drain()
    assert(store.view == b && store.history == [0] && store.forward.isEmpty)
  }

  @MainActor static func testMapLevels(in root: URL) throws {
    let fm = FileManager.default
    let dir = root.appendingPathComponent("map-layers", isDirectory: true)
    let sub = dir.appendingPathComponent("sub", isDirectory: true)
    try fm.createDirectory(at: sub, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    for name in ["one", "two", "three"] {
      try Data([1]).write(to: dir.appendingPathComponent(name))
    }
    try Data([1]).write(to: sub.appendingPathComponent("nested"))
    let store = Store(volumeReader: { ([], []) })
    defer { store.close() }
    store.listVisible = true
    store.start(dir)
    try wait { store.status.done && store.entries.count == 4 && store.crumbs.last?.id == 0 }
    store.monitor?.stop()
    let rows = store.entries
    let files = rows.filter { !$0.dir }.map(\.id).sorted()
    let folder = rows.first { $0.dir }!.id
    assert(store.mapLevel == 0 && !store.canGoUp && !store.canGoBack && !store.canGoForward)

    // Supersede both reads before either callback can run. Changing just the
    // map must neither reload the list nor allow an old detail to reappear.
    store.select([files[0]])
    store.navigate(folder)
    store.openMapLevel(ids: [], count: 4, holds: 6)
    let barrier = DispatchSemaphore(value: 0)
    store.worker.async { DispatchQueue.main.async { barrier.signal() } }
    try wait { barrier.wait(timeout: .now()) == .success }
    assert(store.view == 0 && store.mapLevel == 1 && store.inMapLevel && store.mapHiddenIDs.isEmpty)
    assert(store.entries == rows && store.listTotal == 4 && !store.listLoading)
    assert(store.history.isEmpty && store.forward.isEmpty && store.selected == nil && !store.canDelete)
    assert(store.canGoUp && store.canGoBack && !store.canGoForward)
    store.openMapLevel(ids: [], count: 1, holds: 2)
    assert(store.mapLevel == 1)
    store.openMapLevel(ids: [files[2], files[0], files[2]], count: 2, holds: 6)
    let hidden = [files[0], files[2]]
    assert(store.mapLevel == 2 && store.mapHiddenIDs == hidden)
    store.openMapLevel(ids: hidden, count: 1, holds: 2)
    assert(store.mapLevel == 2)
    store.select([files[0], files[1]])
    try wait { store.selected?.id == files[0] }
    store.updateMapLevel(count: 1, holds: 4)
    assert(store.mapLayers.last?.title == tr("1 small folder", "1 个小文件夹"))
    assert(store.mapLevel == 2 && store.mapHiddenIDs == hidden && store.entries == rows)
    let loaded = store.selectionSnapshot
    assert(loaded.hiddenOnMap == 0 && loaded.outsideList == 0 && !loaded.needsConfirmation(permanent: false))
    store.listVisible = false
    let closed = store.selectionSnapshot
    assert(closed.ids == loaded.ids && closed.hiddenOnMap == 1 && closed.outsideList == nil)
    assert(closed.needsConfirmation(permanent: false))
    store.listVisible = true
    assert(store.selectionSnapshot.hiddenOnMap == 0 && store.selectionSnapshot.outsideList == 2)
    try wait { store.entries == rows }
    assert(store.selectionSnapshot == loaded)

    let touch = TouchBarAnchor.Controller(store)
    touch.install()
    guard let bar = touch.bar else { fatalError("Touch Bar missing") }
    for name in ["up", "back"] {
      _ = touch.touchBar(bar, makeItemForIdentifier: touch.identifier(name))
      assert(touch.buttons[name]?.isEnabled == true)
    }
    touch.up()
    assert(store.mapLevel == 3 && store.mapLayers.count == 1 && store.mapHiddenIDs.isEmpty)
    assert(store.selection.isEmpty && store.selected == nil && store.canGoForward)
    touch.back()
    assert(store.mapLevel == 4 && !store.inMapLevel && !store.canGoUp && !store.canGoBack)
    store.goForward()
    store.goForward()
    assert(store.mapLevel == 6 && store.mapHiddenIDs == hidden && !store.canGoForward)
    store.select(Array(loaded.ids))
    assert(store.selectionSnapshot != loaded, "revisiting a layer must invalidate an old confirmation")
    store.openMapLevel(ids: [files[1], files[2]], count: 1, holds: 2)
    assert(store.mapHiddenIDs == files)
    store.leaveMapLayers(to: 1)
    assert(store.mapLayers.count == 1 && store.mapHiddenIDs.isEmpty)
    store.goForward()
    assert(store.mapHiddenIDs == hidden)
    store.updateMapLevel(count: 0, holds: 0)
    assert(store.mapLayers.count == 1 && !store.canGoForward)
    store.navigate(0)
    assert(!store.inMapLevel && store.canGoForward && store.history.isEmpty)
    store.openMapLevel(ids: [files[1]], count: 3, holds: 0)
    assert(!store.canGoForward && store.mapHiddenIDs == [files[1]])
    let beforeMode = store.mapLevel
    store.setLogical(true)
    assert(!store.inMapLevel && !store.canGoForward && store.mapLevel == beforeMode + 1)
    try wait { !store.listLoading }
    store.notice = nil
    store.openMapLevel(ids: Array(1...402), count: 1, holds: 2)
    assert(store.notice != nil && !store.inMapLevel)
    store.openMapLevel(ids: [0x8000_0000], count: 1, holds: 2)
    assert(!store.inMapLevel)

    // An automatic retreat must not supersede an explicit folder click.
    store.openMapLevel(ids: files, count: 1, holds: 4)
    store.navigate(folder)
    store.updateMapLevel(count: 0, holds: 0)
    try wait { store.view == folder && store.up == 0 && store.entries.count == 1 }
    assert(!store.canGoForward && store.mapHiddenIDs.isEmpty)
    store.openMapLevel(ids: [], count: 1, holds: 2)
    store.goUp()
    assert(store.view == folder && !store.inMapLevel)
    store.goBack()
    store.goForward() // cancel a pending directory Back before replaying levels
    assert(store.view == folder && !store.inMapLevel)
    store.goForward()
    assert(store.inMapLevel)
    store.goBack()
    store.goBack()
    try wait { store.view == 0 && store.entries.count == 4 }
    assert(!store.inMapLevel && store.forward == [folder])
    store.openMapLevel(ids: files, count: 1, holds: 4)
    assert(!store.canGoForward)
    store.navigate(folder)
    try wait { store.view == folder && store.entries.count == 1 }
    assert(!store.inMapLevel && store.mapHiddenIDs.isEmpty && !store.canGoForward)
    store.openMapLevel(ids: [], count: 1, holds: 2)
    let beforeScan = store.mapLevel
    store.rescan()
    assert(store.mapLevel == beforeScan + 1 && !store.inMapLevel && !store.canGoForward)
    try wait { store.status.done && store.view == 0 && store.entries.count == 4 }
  }

  @MainActor static func testLiveList(in root: URL) throws {
    let fm = FileManager.default
    let parent = root.appendingPathComponent("parent", isDirectory: true)
    let child = parent.appendingPathComponent("child", isDirectory: true)
    let sibling = root.appendingPathComponent("sibling", isDirectory: true)
    try fm.createDirectory(at: child, withIntermediateDirectories: true)
    try fm.createDirectory(at: sibling, withIntermediateDirectories: false)
    defer {
      try? fm.removeItem(at: parent)
      try? fm.removeItem(at: sibling)
    }
    for i in 0..<215 {
      try Data([1]).write(to: child.appendingPathComponent("file-\(i)"))
    }
    let store = Store(volumeReader: { ([], []) })
    defer { store.close() }
    store.listVisible = true
    store.setLogical(true)
    store.start(root)
    try wait { store.status.done && store.entries.count == 2 }
    // Feed the same dirty-directory path as FSEvents, deterministically.
    store.monitor?.stop()
    let base = store.root!
    let core = store.handle!
    let parentID = store.entries.first { $0.name == "parent" }!.id
    var firstView: UInt32?
    store.render = { [weak store] in
      guard let store, firstView == nil, store.view == parentID else { return }
      firstView = store.view
      assert(store.entries.isEmpty && store.selection.isEmpty && store.crumbs.isEmpty)
      assert(store.listTotal == nil)
    }
    store.select([parentID])
    store.navigate(parentID)
    try wait { store.view == parentID && store.entries.first?.name == "child" }
    assert(firstView == parentID)
    store.render = nil
    let childID = store.entries[0].id
    store.navigate(childID)
    try wait { store.view == childID && store.entries.count == 100 }
    store.loadList(reset: false)
    try wait { store.entries.count == 200 }
    let original = store.entries
    func refresh(_ path: URL) throws {
      let rev = store.status.rev
      store.dirty.insert(path)
      store.flushDirty()
      try wait { store.status.rev != rev && !store.listLoading }
    }
    try Data([1]).write(to: sibling.appendingPathComponent("unrelated"))
    try refresh(base.appendingPathComponent("sibling"))
    assert(store.entries == original)
    let current = base.appendingPathComponent("parent/child")
    try Data(repeating: 2, count: 8192).write(to: child.appendingPathComponent("large"))
    try refresh(current)
    assert(store.entries.count == 200 && store.entries.first?.name == "large")
    assert(store.listTotal == 216)

    // The tree can advance before the UI has polled the new revision.
    try Data(repeating: 3, count: 16384).write(to: child.appendingPathComponent("larger"))
    let bytes = Array(current.path.utf8)
    _ = bytes.withUnsafeBufferPointer { unpack(ts_refresh(core.pointer, $0.baseAddress, $0.count)) }
    store.loadList(reset: false)
    try wait { !store.listLoading }
    assert(store.entries.first?.name == "larger")
    assert(!store.listHasMore, "a revision change must not require a second click")
    assert(store.entries.count == 217 && Set(store.entries.map(\.id)).count == 217)
    assert(!store.listHasMore)
    let exact = try decode(ListPage.self, ts_list_page(core.pointer, childID, 117, 100, true))
    assert(exact.entries.count == 100 && !exact.hasMore)
    assert(exact.total == 217 && store.listTotal == 217)
    store.select([store.entries[0].id])
    try wait { store.selected != nil }
    try fm.removeItem(at: parent)
    try refresh(base)
    try wait { store.view == 0 && store.entries.first?.name == "sibling" }
    assert(store.crumbs.last?.id == 0 && store.up == nil)
    assert(store.selection.isEmpty && store.selected == nil)
    let removed = try decode([Entry].self, ts_children(core.pointer, childID, 0, true))
    assert(removed.isEmpty)
  }

  @MainActor static func testAccessSetup(in root: URL) throws {
    let fm = FileManager.default
    let first = root.appendingPathComponent("authorized", isDirectory: true)
    let other = root.appendingPathComponent("authorized-other", isDirectory: true)
    try fm.createDirectory(at: first, withIntermediateDirectories: false)
    try fm.createDirectory(at: other, withIntermediateDirectories: false)
    defer {
      try? fm.removeItem(at: first)
      try? fm.removeItem(at: other)
    }
    let preferencesName = "Tessera-access-tests-" + UUID().uuidString
    let preferences = UserDefaults(suiteName: preferencesName)!
    defer { preferences.removePersistentDomain(forName: preferencesName) }
    preferences.set(true, forKey: "tessera.accessSetupCompleted.v1")
    let setupStore = Store(requireAccessSetup: true, preferences: preferences)
    assert(setupStore.accessSetupPresented, "the old Continue flag did not verify any grants")
    let locations = setupStore.scanPermissionLocations.map { $0.url.lastPathComponent }
    assert(["Desktop", "Documents", "Downloads", "Pictures", "Movies", "Music", "com~apple~CloudDocs"]
      .allSatisfy(locations.contains))
    setupStore.start(first)
    setupStore.finishAccessSetup()
    assert(setupStore.handle == nil, "access setup must precede the first scan")
    try wait { !setupStore.accessSetupBusy }
    setupStore.omitFinderAccess()
    setupStore.rememberFolderAccess([other])
    assert(!setupStore.canFinishAccessSetup, "selecting a different folder must not allow the scan")
    let missing = root.appendingPathComponent("missing", isDirectory: true)
    setupStore.requestFolderAccess([missing, first])
    assert(!setupStore.canFinishAccessSetup, "the preflight must complete before a scan can start")
    try wait { !setupStore.accessSetupBusy }
    assert(setupStore.folderAccessStatus(missing) == .unavailable)
    assert(setupStore.folderAccessStatus(first) == .allowed)
    assert(setupStore.canFinishAccessSetup)
    setupStore.finishAccessSetup()
    try wait { setupStore.status.done }
    assert(!setupStore.accessSetupPresented && setupStore.root?.lastPathComponent == "authorized")
    setupStore.close()
    let reopened = Store(requireAccessSetup: true, preferences: preferences)
    assert(!reopened.accessSetupPresented && reopened.skipFinderAccess)
    assert(reopened.folderAccessStatus(first) == .unchecked, "restored bookmarks need a fresh check")
    let new = root.appendingPathComponent("authorized-neighbor", isDirectory: true)
    reopened.start(new)
    assert(reopened.accessSetupPresented && reopened.handle == nil,
      "folder grants must compare path components instead of string prefixes")
    try wait { !reopened.accessSetupBusy }
    reopened.cancelAccessSetup()
    assert(reopened.pendingScan == nil && !reopened.accessSetupPresented)
    reopened.start(first)
    try wait { reopened.status.done }
    let child = other.resolvingSymlinksInPath().appendingPathComponent("missing-child", isDirectory: true)
    assert(reopened.folderAccessStatus(child) == .unchecked)
    reopened.start(child)
    try wait { reopened.accessSetupPresented && !reopened.accessSetupBusy }
    assert(reopened.root?.lastPathComponent == "authorized", "a failed open must preserve the old scan")
    assert(!reopened.canFinishAccessSetup && reopened.folderAccessStatus(child) == .unavailable)
    try fm.createDirectory(at: child, withIntermediateDirectories: false)
    reopened.requestFolderAccess([child])
    try wait { !reopened.accessSetupBusy }
    assert(reopened.canFinishAccessSetup)
    reopened.finishAccessSetup()
    try wait { reopened.root?.lastPathComponent == "missing-child" && reopened.status.done }
    try fm.removeItem(at: child)
    reopened.rescan()
    try wait { reopened.accessSetupPresented && !reopened.accessSetupBusy }
    assert(!reopened.canFinishAccessSetup && reopened.folderAccessStatus(child) == .unavailable)
    reopened.cancelAccessSetup()
    reopened.close()
    try fm.createDirectory(at: child, withIntermediateDirectories: false)
    let retry = Store(requireAccessSetup: true, preferences: preferences)
    retry.requestFolderAccess([child])
    try wait { !retry.accessSetupBusy }
    assert(retry.folderAccessStatus(child) == .allowed)
    try fm.removeItem(at: child)
    retry.requestFolderAccess([child])
    try wait { !retry.accessSetupBusy }
    assert(retry.folderAccessStatus(child) == .unavailable, "explicit retries must bypass cached successes")
    retry.close()

    preferences.set(true, forKey: "tessera.fullDiskSetupPending.v2")
    let resumed = Store(requireAccessSetup: true, preferences: preferences)
    assert(resumed.accessSetupPresented && resumed.accessScope == .fullDisk,
      "relaunching from System Settings should resume Full Disk Access setup")
    resumed.cancelAccessSetup()
    assert(!resumed.accessSetupPresented && resumed.accessScope == .folders)
    assert(!preferences.bool(forKey: "tessera.fullDiskSetupPending.v2"))
    preferences.removeObject(forKey: "tessera.grantedFolders.v1")
    let expired = Store(requireAccessSetup: true, preferences: preferences)
    assert(expired.accessSetupPresented && !expired.canFinishAccessSetup,
      "a saved folder scope alone cannot replace missing bookmarks")
    expired.close()
  }
}

extension NativeTests {
  @MainActor static func testBatchRemoval(in root: URL) throws {
    let fm = FileManager.default
    let fixture = root.appendingPathComponent("batch-removal", isDirectory: true)
    let base = fixture.appendingPathComponent("source", isDirectory: true)
    let sink = fixture.appendingPathComponent("destination", isDirectory: true)
    try fm.createDirectory(at: base, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: fixture) }
    try fm.createDirectory(at: sink, withIntermediateDirectories: false)
    let siblings = ["box-old", "box.copy", "box2"]
    let denied = (1...8).map { "denied-\($0)" }
    let files = siblings + denied + ["box/nested/file", "retry", "other", "keep/child",
                                     "protected/victim", "one", "two"]
    for path in files {
      let url = base.appendingPathComponent(path)
      try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data([1]).write(to: url)
    }
    // Always use a private destination, including on hosts with a real Trash.
    let transfer: @Sendable (URL) throws -> URL? = { url in
      let target = sink.appendingPathComponent(url.lastPathComponent)
      try FileManager.default.moveItem(at: url, to: target)
      return target
    }
    let deny: @Sendable (URL) throws -> URL? = { _ in
      throw NSError(domain: "BatchRemovalTest", code: 1, userInfo: [
        NSLocalizedDescriptionKey: "Denied by fixture\n" + String(repeating: "very long\n", count: 200)
      ])
    }
    let store = Store(volumeReader: { ([], []) })
    defer { store.close() }
    store.moveToTrash = transfer
    store.listVisible = false
    store.start(base)
    try wait { store.status.done && !store.pollBusy }
    store.monitor?.stop()
    let core = store.handle!
    func children(_ id: UInt32) throws -> [String: UInt32] {
      let entries = try decode([Entry].self, ts_children(core.pointer, id, 0, false))
      return Dictionary(uniqueKeysWithValues: entries.map { ($0.name, $0.id) })
    }
    let ids = try children(0)
    let nested = try children(ids["box"]!)["nested"]!
    let leaf = try children(nested)["file"]!
    let keep = ids["keep"]!
    let both = [keep, try children(keep)["child"]!]
    let other = ids["other"]!
    let parent = ids["protected"]!
    let victim = try children(parent)["victim"]!

    // A rejected descendant cannot be swept along by a valid parent.
    let replacement = fixture.appendingPathComponent("replacement")
    try Data([2]).write(to: replacement)
    let victimURL = base.appendingPathComponent("protected/victim")
    try fm.removeItem(at: victimURL)
    try fm.moveItem(at: replacement, to: victimURL)
    store.select([parent, victim])
    store.remove(permanent: false)
    assert(store.operation)
    try wait { !store.operation }
    assert(fm.fileExists(atPath: victimURL.path))
    assert(store.notice?.contains("victim") == true && store.notice?.contains(reasonText("staleTarget")) == true)

    // Replace the second file after preflight but before its final validation.
    try Data([3]).write(to: replacement)
    let second = base.appendingPathComponent("two")
    store.moveToTrash = { url in
      if url.lastPathComponent == "one" {
        try FileManager.default.removeItem(at: second)
        try FileManager.default.moveItem(at: replacement, to: second)
      }
      return try transfer(url)
    }
    store.select([ids["one"]!, ids["two"]!])
    store.remove(permanent: false)
    try wait { !store.operation }
    assert(fm.fileExists(atPath: second.path) && fm.fileExists(atPath: sink.appendingPathComponent("one").path))
    assert(store.notice?.contains("two") == true)

    // Punctuation before '/' in byte order must not interrupt the subtree.
    store.moveToTrash = { url in
      try url.lastPathComponent == "retry" ? deny(url) : transfer(url)
    }
    let retry = ids["retry"]!
    store.select([ids["box"]!, nested, leaf, retry] + siblings.map { ids[$0]! })
    store.remove(permanent: false)
    try wait { !store.operation }
    assert(store.canUndo && store.selection == [retry])
    assert(store.notice?.contains("retry") == true && store.notice?.contains("Denied by fixture") == true)
    for path in siblings + ["box/nested/file"] {
      assert(fm.fileExists(atPath: sink.appendingPathComponent(path).path))
    }
    store.moveToTrash = transfer
    store.remove(permanent: false)
    try wait { !store.operation }
    assert(store.selection.isEmpty && fm.fileExists(atPath: sink.appendingPathComponent("retry").path))

    store.moveToTrash = deny
    store.select(denied.map { ids[$0]! })
    store.remove(permanent: false)
    try wait { !store.operation }
    let summary = store.notice ?? ""
    assert(store.selection.count == denied.count && summary.contains("denied-"))
    assert(summary.count < 600 && summary.split(separator: "\n").count <= 5)

    // Completion runs on the main queue, so these edits precede publication.
    // Returning to the same IDs is a new choice too.
    for returnToOriginal in [false, true] {
      store.select(both)
      store.remove(permanent: false)
      assert(store.operation)
      store.select([other])
      if returnToOriginal { store.select(both) }
      try wait { !store.operation }
      assert(store.selection == (returnToOriginal ? Set(both) : [other]))
    }
  }
}

extension NativeTests {
  @MainActor static func testTrashUndoSafety(in root: URL) throws {
    let fm = FileManager.default
    let fixture = root.appendingPathComponent("undo-safety", isDirectory: true)
    let base = fixture.appendingPathComponent("scan", isDirectory: true)
    let folder = base.appendingPathComponent("folder", isDirectory: true)
    let sink = fixture.appendingPathComponent("sink", isDirectory: true)
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: fixture) }
    try fm.createDirectory(at: sink, withIntermediateDirectories: false)
    let payload = folder.appendingPathComponent("payload")
    let moved = sink.appendingPathComponent("payload")
    let other = base.appendingPathComponent("other")
    let unmapped = base.appendingPathComponent("unmapped")
    try Data([1]).write(to: payload)
    try Data([2]).write(to: other)
    try Data([3]).write(to: unmapped)

    let store = Store(volumeReader: { ([], []) })
    defer { store.close() }
    store.moveToTrash = { url in
      let target = sink.appendingPathComponent(url.lastPathComponent)
      try FileManager.default.moveItem(at: url, to: target)
      return url.lastPathComponent == "unmapped" ? nil : target
    }
    store.start(base)
    try wait { store.status.done && !store.pollBusy }
    store.monitor?.stop()
    let core = store.handle!
    let entries = try decode([Entry].self, ts_children(core.pointer, 0, 0, false))
    let parent = entries.first { $0.name == "folder" }!
    let child = try decode([Entry].self, ts_children(core.pointer, parent.id, 0, false))[0]
    store.select(entries.filter { !$0.dir }.map(\.id) + [child.id])
    store.remove(permanent: false)
    try wait { !store.operation }
    assert(store.selection.isEmpty && store.canUndo)
    assert(store.notice?.contains(tr("Finder", "访达")) == true)
    assert(!fm.fileExists(atPath: unmapped.path) && fm.fileExists(atPath: moved.path))

    func undo() throws {
      assert(store.canUndo)
      store.undo()
      try wait { !store.operation }
    }
    // Even a link pointing to the original directory is not a safe destination.
    let saved = fixture.appendingPathComponent("saved")
    try fm.moveItem(at: folder, to: saved)
    try fm.createSymbolicLink(at: folder, withDestinationURL: saved)
    try undo()
    assert(fm.fileExists(atPath: moved.path) && !fm.fileExists(atPath: payload.path))
    assert((try? Data(contentsOf: other)) == Data([2]))
    assert(store.undoBatches.last?.count == 1)

    try fm.removeItem(at: folder)
    try fm.createDirectory(at: folder, withIntermediateDirectories: false)
    try undo()
    assert(fm.fileExists(atPath: moved.path) && !fm.fileExists(atPath: payload.path))
    try fm.removeItem(at: folder)
    try fm.moveItem(at: saved, to: folder)
    try Data([4]).write(to: payload)
    try undo()
    assert((try? Data(contentsOf: payload)) == Data([4]) && fm.fileExists(atPath: moved.path))
    try fm.removeItem(at: payload)

    // A replacement at the private Trash path must also survive untouched.
    let original = sink.appendingPathComponent("saved")
    try fm.moveItem(at: moved, to: original)
    try Data([5]).write(to: moved)
    try undo()
    assert(!fm.fileExists(atPath: payload.path) && (try? Data(contentsOf: moved)) == Data([5]))
    try fm.removeItem(at: moved)
    try fm.moveItem(at: original, to: moved)
    try undo()
    assert(!store.canUndo && (try? Data(contentsOf: payload)) == Data([1]))
    assert(!fm.fileExists(atPath: unmapped.path))
  }
}
