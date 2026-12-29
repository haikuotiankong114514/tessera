import Foundation

extension NativeTests {
  @MainActor static func testSearchAndAge(in root: URL) throws {
    let fm = FileManager.default
    let location = root.appendingPathComponent("search", isDirectory: true)
    let folder = location.appendingPathComponent("A folder", isDirectory: true)
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: location) }
    func add(_ path: String, bytes: Int, days: Int) throws {
      let url = location.appendingPathComponent(path)
      try Data(repeating: 1, count: bytes).write(to: url)
      let date = Date(timeIntervalSinceNow: -Double(days) * 86400)
      try fm.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }
    try add("A folder/old copy.ZIP", bytes: 301, days: 600)
    try add("new.zip", bytes: 27, days: 0)
    try add("notes.pdf", bytes: 151, days: 2600)
    for i in 0..<107 {
      try add(String(format: "A folder/image-%03d.jpg", i), bytes: 10, days: 45)
    }
    let store = Store(volumeReader: { ([], []) })
    defer { store.close() }
    store.setLogical(true)
    store.start(location)
    store.setSearchText(".zip >100B >6mo", immediately: true)
    try wait { store.status.done && store.listTotal == 1 && !store.listLoading }
    store.monitor?.stop()
    let zip = store.entries[0]
    assert(store.isSearching && store.showFileList && !store.listVisible)
    assert(zip.name == "old copy.ZIP" && zip.path?.hasSuffix("/A folder/old copy.ZIP") == true)
    assert(zip.modified != nil && store.searchBytes == 301 && store.searchID != 0)
    let first = store.searchID
    store.openListItem(zip.id)
    try wait { store.view == zip.parent && store.selected?.id == zip.id && !store.listLoading }
    assert(store.searchID == first && store.selection == [zip.id])

    func query(_ text: String, count: Int) throws {
      store.setSearchText(text, immediately: true)
      try wait { store.searchID != 0 && store.listTotal == count && !store.listLoading }
    }
    // The search root is independent of the directory being browsed.
    try query(".zip", count: 2)
    assert(store.entries.map(\.logical) == [301, 27] && store.selection.isEmpty)
    // The second click is in the current folder. It must also cancel an
    // outstanding click to a different destination on the serial worker.
    let clicks = DispatchSemaphore(value: 0)
    store.worker.async { _ = clicks.wait(timeout: .now() + 10) }
    store.openListItem(store.entries[1].id)
    store.openListItem(zip.id)
    clicks.signal()
    try wait { store.selected?.id == zip.id }
    assert(store.view == zip.parent && store.history == [0])
    store.setListSort(.modifiedDescending)
    try wait { !store.listLoading }
    assert(store.entries.map(\.name) == ["new.zip", "old copy.ZIP"])
    store.setListSort(.sizeAscending)
    try wait { !store.listLoading }
    assert(store.entries.map(\.logical) == [27, 301])
    try query("\"A folder\"", count: 1)
    assert(store.entries[0].dir && store.searchBytes == 1371)
    store.goBack()
    try wait { store.view == 0 }
    let navigation = DispatchSemaphore(value: 0)
    store.worker.async { _ = navigation.wait(timeout: .now() + 10) }
    store.openListItem(store.entries[0].id)
    store.setSearchText(".mov >1GB >1y", immediately: true)
    navigation.signal()
    try wait { store.listTotal == 0 && !store.listLoading }
    assert(store.view == 0 && store.history.isEmpty, "old folder reply changed a new search")
    assert(store.entries.isEmpty && store.searchBytes == 0)
    store.setSearchText(">42oops", immediately: true)
    try wait { store.searchError != nil }
    assert(store.searchID == 0 && store.entries.isEmpty && store.searchError!.contains(">42oops"))
    // Only the final request may run when multiple keystrokes queue up.
    let gate = DispatchSemaphore(value: 0)
    store.worker.async { _ = gate.wait(timeout: .now() + 10) }
    store.setListSort(.nameDescending)
    store.setSearchText(".zip", immediately: true)
    store.setSearchText(".pdf", immediately: true)
    store.setSearchText(".jpg")
    gate.signal()
    try wait { store.listTotal == 107 && store.entries.count == 100 && !store.listLoading }
    assert(store.entries[0].name == "image-106.jpg" && store.listHasMore)
    store.loadList(reset: false)
    try wait { !store.listLoading }
    assert(store.entries.count == 107 && Set(store.entries.map(\.id)).count == 107)
    assert(!store.listHasMore && store.entries.last?.name == "image-000.jpg")
    let last = store.entries.last!
    store.openListItem(last.id)
    try wait { store.view == last.parent && store.selected?.id == last.id }
    assert(store.entries.last?.id == last.id && store.entries.count == 107)

    let previous = store.searchID
    try add("extra.jpg", bytes: 30, days: 12)
    store.dirty.insert(location)
    store.flushDirty()
    try wait { store.searchID != previous && store.listTotal == 108 && !store.listLoading }
    // Live changes re-rank the previously loaded prefix. Loading the new
    // tail is an explicit user action, but totals already cover all hits.
    assert(store.entries.count == 107 && store.listHasMore && store.searchBytes == 1100)
    store.loadList(reset: false)
    try wait { !store.listLoading }
    assert(store.entries.count == 108 && store.entries.last?.name == "extra.jpg")
    let logicalSearch = store.searchID
    store.setLogical(false)
    try wait { store.searchID != 0 && store.searchID != logicalSearch && store.listTotal == 108 }
    let allocated = store.entries.reduce(UInt64(0)) { $0 + $1.disk }
    assert(store.searchBytes == allocated)
    store.setLogical(true)
    store.setSearchText("")
    assert(!store.isSearching && !store.showFileList && store.entries.isEmpty)
    store.goBack()
    try wait { store.view == 0 }
    store.setCategory(1)
    store.setColorByAge(true)
    try wait { store.categories.count == 5 }
    assert(store.categoryFilter == nil && store.categories.map(\.bytes) == [27, 30, 1070, 301, 151])
    store.setCategory(3)
    store.setColorByAge(false)
    assert(store.categoryFilter == nil)
    store.listVisible = true
    store.setListSort(.nameAscending)
    try wait { store.listTotal == 4 && !store.listLoading }
    assert(store.entries.map(\.name) == ["A folder", "extra.jpg", "new.zip", "notes.pdf"])
    store.setListSort(.modifiedAscending)
    try wait { !store.listLoading }
    assert(store.entries.first?.name == "notes.pdf")
    store.setSearchText(".jpg")
    store.close()
    assert(store.searchText.isEmpty && store.searchID == 0 && !store.listLoading)
    print("Passed global search, query errors, search navigation, stale replies, live reranking and age bands")
  }
}
