import AppKit
import Combine
import CoreServices
import Darwin
import Foundation

func unpack(_ buffer: TSBuffer) -> Data {
  defer { ts_free(buffer) }
  guard let pointer = buffer.ptr, buffer.len > 0 else { return Data() }
  return Data(bytes: pointer, count: buffer.len)
}
func decode<T: Decodable>(_ type: T.Type, _ buffer: TSBuffer) throws -> T {
  try JSONDecoder().decode(type, from: unpack(buffer))
}
final class CoreHandle: @unchecked Sendable {
  let pointer: UnsafeMutableRawPointer
  init(url: URL, threads: UInt32 = 0) {
    let path = url.withUnsafeFileSystemRepresentation { p in
      Array(
        UnsafeBufferPointer(
          start: UnsafeRawPointer(p!).assumingMemoryBound(to: UInt8.self), count: strlen(p!)))
    }
    pointer = path.withUnsafeBufferPointer { ts_create($0.baseAddress, $0.count, threads)! }
  }
  func cancel() { ts_cancel(pointer) }
  deinit {
    ts_cancel(pointer)
    ts_release(pointer)
  }
}
struct ScanStatus: Codable, Equatable {
  var files: UInt64 = 0, dirs: UInt64 = 0, scanned: UInt64 = 0, logical: UInt64 = 0
  var errors: UInt64 = 0, nodes: UInt64 = 0, treeBytes: UInt64 = 0, elapsedMs: UInt64 = 0
  var done = false
  var rev: UInt32 = 0
  var error: String?
  var capacity: UInt64 = 0, free: UInt64 = 0
}
// A scan can publish counters ten times per second. Keep those ticks
// local to the progress views while the rest of the window stays usable.
@MainActor final class ScanProgress: ObservableObject {
  @Published fileprivate(set) var status = ScanStatus()
}

struct FileIdentity: Codable, Hashable {
  let device: Int32
  let inode: UInt64
}
struct Entry: Codable, Identifiable, Hashable {
  let id: UInt32
  let name: String
  let path: String
  let pathBytes: [UInt8]
  let disk: UInt64
  let logical: UInt64
  let dir: Bool
  let flags: UInt16
  let modified: Int64?
  let lockReason: String?
  let files: UInt64
  let dirs: UInt64
  let parent: UInt32?
  let identity: FileIdentity?
  var url: URL {
    var terminated = pathBytes.map { CChar(bitPattern: $0) }
    terminated.append(0)
    return terminated.withUnsafeBufferPointer {
      URL(fileURLWithFileSystemRepresentation: $0.baseAddress!, isDirectory: dir, relativeTo: nil)
    }
  }
}
struct ListEntry: Decodable, Identifiable, Equatable {
  let id: UInt32
  let name: String
  let disk: UInt64
  let logical: UInt64
  let dir: Bool
  var path: String?
  var parent: UInt32?
  var modified: Int64?
}

// The AppKit table and its progress label share a stable subscription
// across navigation, paging and changes to the visible sort order.
@MainActor final class ListPresentation: ObservableObject {
  @Published fileprivate(set) var entries = [ListEntry]()
  @Published fileprivate(set) var loading = false
  @Published fileprivate(set) var hasMore = false
  @Published fileprivate(set) var total: Int?
  @Published fileprivate(set) var failed = false
}

struct ListPage: Decodable {
  let entries: [ListEntry]
  let hasMore: Bool
  let total: Int
  let rev: UInt32
  var search: UInt32?
  var error: String?
}

private struct SearchReply: Decodable {
  let id: UInt32?
  let rev: UInt32?
  let bytes: UInt64?
  let error: String?
  let word: String?
}

struct Nav: Decodable {
  struct Crumb: Decodable, Equatable {
    let id: UInt32
    let name: String
  }
  let up: UInt32?
  let crumbs: [Crumb]
}
struct CategoryTotal: Decodable, Identifiable, Equatable {
  let id: Int
  let bytes: UInt64
  var ageLabel: String {
    switch id {
    case 0: return tr("Under 7 days", "不足 7 天")
    case 1: return tr("7–29 days", "7 至 29 天")
    case 2: return tr("30–364 days", "30 至 364 天")
    case 3: return tr("1–3 years", "1 到 3 年内")
    case 4: return tr("3 years or more", "3 年及以上")
    default: return tr("Unknown date", "时间未知")
    }
  }
  var label: String {
    let names = [
      ("Other", "其他"), ("Video", "视频"), ("Images", "图像"), ("Audio", "音频"), ("Archives", "压缩包"),
      ("Disk images", "磁盘映像"), ("Apps", "应用"), ("Games", "游戏"), ("Documents", "文档"),
      ("Development", "开发"), ("Cache", "缓存"), ("System", "系统"),
    ]
    guard names.indices.contains(id) else { return tr("Other", "其他") }
    return tr(names[id].0, names[id].1)
  }
}
struct Volume: Identifiable {
  let url: URL
  let name: String
  let capacity: Int64
  let free: Int64
  var id: URL { url }
}
func sizeText(_ bytes: UInt64) -> String {
  ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
}
func tr(_ en: String, _ zh: String) -> String {
  Locale.preferredLanguages.first?.hasPrefix("zh") == true ? zh : en
}
func reasonText(_ key: String) -> String {
  switch key {
  case "staleTarget":
    return tr(
      "The file changed since the scan. Refresh and select it again.", "文件在扫描后发生变化，请刷新并重新选择。")
  case "scanning": return tr("Wait for the scan to finish.", "请等待扫描结束。")
  case "homeRoot": return tr("The home folder itself cannot be deleted.", "不能删除用户主目录本身。")
  case "volumeRoot", "systemRoot", "systemProtected", "readOnly":
    return tr("This location is protected or read-only.", "此位置受保护或只读。")
  case "cancelled": return tr("Scan stopped — partial results", "扫描已停止 — 当前为部分结果")
  default: return key
  }
}

// Diagnostic samples arrive several times per second. Only the status
// readout observes them, so they do not invalidate the whole browser.
@MainActor final class RenderMetrics: ObservableObject {
  @Published private(set) var status: RenderStatus?
  func update(_ value: RenderStatus?) {
    if status != value { status = value }
  }
}

// Only the inspector observes the legend. The map receives the active
// filter through its existing render callback, even when the pane is closed.
@MainActor final class MapLegend: ObservableObject {
  @Published fileprivate(set) var totals = [CategoryTotal]()
  @Published fileprivate(set) var filter: Int?
}

struct RenderStatus: Decodable, Equatable {
  let gpu: Bool
  let frameMs: Double
  let fps: Int
  var lastWindowFps: Double?
  let rects: Int
  let busy: Bool
}

enum ScanAccessScope: String {
  case folders, fullDisk
}

struct ScanPermissionLocation: Identifiable {
  let name: String
  let url: URL
  var id: URL { url }
}

enum FolderAccessStatus {
  case unchecked, requesting, allowed, denied, unavailable
  var failed: Bool { self == .denied || self == .unavailable }

  static func request(_ url: URL) -> FolderAccessStatus {
    let policy = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
    guard policy >= 0, setiopolicy_np(
      IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD,
      IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0
    else { return .unavailable }
    defer {
      _ = setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, policy)
    }
    let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard fd >= 0 else {
      return errno == EPERM || errno == EACCES ? .denied : .unavailable
    }
    Darwin.close(fd)
    return .allowed
  }
}

enum FinderAccess {
  case unchecked, needsConsent, allowed, denied, unavailable

  static func check(prompt: Bool) -> FinderAccess {
    let descriptor = NSAppleEventDescriptor(bundleIdentifier: "com.apple.finder")
    guard let target = descriptor.aeDesc else { return .unavailable }
    let result = withExtendedLifetime(descriptor) {
      AEDeterminePermissionToAutomateTarget(
        target, AEEventClass(typeWildCard), AEEventID(typeWildCard), prompt)
    }
    switch Int(result) {
    case Int(noErr): return .allowed
    case errAEEventWouldRequireUserConsent: return .needsConsent
    case errAEEventNotPermitted: return .denied
    default: return .unavailable
    }
  }
}

// Cancel a superseded read before it can enter Rust on the shared serial
// worker. A read already running can finish, but cannot publish stale data.
@MainActor private final class LatestRead {
  private var work: DispatchWorkItem?
  private(set) var sequence: UInt64 = 0
  var isBusy: Bool { work != nil }

  func cancel() {
    work?.cancel()
    work = nil
  }

  func run<Value: Sendable>(
    on worker: DispatchQueue, after delay: Double = 0, read: @escaping @Sendable () -> Value,
    publish: @escaping @MainActor @Sendable (Value) -> Void
  ) {
    cancel()
    sequence &+= 1
    let ticket = sequence
    let item = DispatchWorkItem { @Sendable [weak self] in
      let value = read()
      DispatchQueue.main.async { [weak self] in
        guard let self, self.isBusy, self.sequence == ticket else { return }
        self.work = nil
        publish(value)
      }
    }
    work = item
    if delay > 0 { worker.asyncAfter(deadline: .now() + delay, execute: item) }
    else { worker.async(execute: item) }
  }
}

@MainActor final class Store: NSObject, ObservableObject {
  let renderMetrics = RenderMetrics()
  @Published var showRenderStatus = false {
    didSet { if !showRenderStatus { renderMetrics.update(nil) } }
  }
  @Published var accessSetupPresented = false
  @Published private(set) var accessSetupBusy = false
  @Published var accessScope: ScanAccessScope = .folders
  @Published private(set) var grantedFolders: [URL] = []
  @Published private(set) var pendingScan: URL?
  @Published private(set) var fullDiskAccess: Bool?
  @Published private(set) var finderAccess: FinderAccess = .unchecked
  @Published private(set) var skipFinderAccess = false
  @Published private(set) var accessSetupNotice: String?
  @Published private var folderAccessResults: [String: FolderAccessStatus] = [:]
  private let scanAccessRead = LatestRead()
  @Published private var requestingFolder: URL?
  @Published private var mountedPermissionLocations: [ScanPermissionLocation] = []
  @Published var root: URL?
  let scanProgress = ScanProgress()
  var status: ScanStatus {
    get { scanProgress.status }
    set {
      let old = scanProgress.status
      guard old != newValue else { return }
      // Controls throughout the window depend on isScanning. Ordinary
      // counter changes and live revisions need only the local observers.
      if old.done != newValue.done { objectWillChange.send() }
      scanProgress.status = newValue
    }
  }
  @Published var generation: UInt32 = 0 {
    didSet { if oldValue != generation { renderMetrics.update(nil) } }
  }
  @Published var view: UInt32 = 0
  let browser: BrowserPreferences
  @Published private(set) var logical = false {
    didSet { browser.logical = logical }
  }
  @Published private(set) var colorByAge = false {
    didSet { browser.colorByAge = colorByAge }
  }
  @Published private(set) var listSort: ListSort = .sizeDescending {
    didSet { browser.listSort = listSort }
  }
  @Published private(set) var searchText = ""
  @Published private(set) var searchID: UInt32 = 0
  @Published private(set) var searchBytes: UInt64?
  @Published private(set) var searchError: String?
  @Published var focusSearch: UInt = 0
  private let searchRead = LatestRead()
  private var searchRevision: UInt32?
  var isSearching: Bool { !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
  var showFileList: Bool { listVisible || isSearching }
  @Published var selection = Set<UInt32>() {
    didSet {
      if selection != oldValue { selectionVersion &+= 1 }
      updateLoadedSelectionCount()
      updateMapSelectionCount()
    }
  }
  @Published var selected: Entry?
  let list = ListPresentation()
  var entries: [ListEntry] {
    get { list.entries }
    set {
      list.entries = newValue
      updateLoadedSelectionCount()
    }
  }
  private var loadedSelectionCount = 0
  private var mapSelectionHiddenCount = 0
  private let selectionRead = LatestRead()
  private var selectionPending = false
  var selectionRequest: UInt64 { selectionRead.sequence }
  private var listRevision: UInt32?
  // A live refresh keeps a pending append. Hiding or changing size mode
  // cancels it and restores only the rows that were actually published.
  private var listWindow = 100
  private var requestedRows = 0
  private(set) var listLoading: Bool {
    get { list.loading }
    set { if list.loading != newValue { list.loading = newValue } }
  }
  var listHasMore: Bool { list.hasMore }
  var listTotal: Int? { list.total }
  var listLoadFailed: Bool { list.failed }
  private let listRead = LatestRead()
  var readListPage: @Sendable (CoreHandle, UInt32, UInt32, UInt32, Bool) -> ListPage? = {
    core, id, offset, limit, logical in
    try? decode(ListPage.self, ts_list_page(core.pointer, id, offset, limit, logical))
  }
  @Published var listVisible = false {
    didSet {
      guard listVisible != oldValue else { return }
      browser.listVisible = listVisible
      if !isSearching { listVisibilityChanged() }
    }
  }
  @Published var inspectorVisible = true {
    didSet { browser.inspectorVisible = inspectorVisible }
  }
  @Published var volumes = [Volume]()
  let legend = MapLegend()
  var categories: [CategoryTotal] { legend.totals }
  var categoryFilter: Int? { legend.filter }
  @Published var crumbs = [Nav.Crumb]()
  @Published var up: UInt32?
  @Published var notice: String?
  @Published var operation = false
  @Published var active = true
  @Published var handle: CoreHandle?
  let worker = DispatchQueue(
    label: "io.github.haikuotiankong114514.tessera.core", qos: .userInitiated)
  var render: (() -> Void)?
  var exportDiagnostics: (() -> Void)?
  var webReady = false
  var monitor: ChangeMonitor?
  var timer: Timer?
  var dirty = Set<URL>()
  var dirtyWork: DispatchWorkItem?
  var history: [UInt32] = []
  var forward: [UInt32] = []
  // A level changes the treemap only. Keep one sorted array for the current
  // layout and only the newly hidden IDs at each step of the trail.
  struct MapLayer {
    fileprivate let added: [UInt32]
    fileprivate var count: Int
    fileprivate var holds: Int

    var title: String {
      let n = count.formatted()
      switch holds {
      case 2: return tr(count == 1 ? "1 small file" : "\(n) small files", "\(n) 个小文件")
      case 4: return tr(count == 1 ? "1 small folder" : "\(n) small folders", "\(n) 个小文件夹")
      default: return tr(count == 1 ? "1 small item" : "\(n) small items", "\(n) 个小项目")
      }
    }
  }
  @Published private(set) var mapLevel: UInt32 = 0
  private(set) var mapLayers = [MapLayer]()
  private var mapForward = [MapLayer]()
  private(set) var mapHiddenIDs = [UInt32]()
  var inMapLevel: Bool { !mapLayers.isEmpty }
  var canGoBack: Bool { inMapLevel || !history.isEmpty }
  var canGoForward: Bool { !mapForward.isEmpty || !forward.isEmpty }
  var canGoUp: Bool { inMapLevel || up != nil }
  var undoBatches = [[TrashMove]]()
  var lastProgress: UInt64 = 0
  var scanFrames: UInt32 = 0
  private struct CachedScan {
    let root: URL
    let core: CoreHandle
    let status: ScanStatus
    let monitor: ChangeMonitor
    let watchID: UInt32
    let expires: TimeInterval
    var dirty: Set<URL>
  }

  private static let cacheLifetime: TimeInterval = 30
  private static let maxCachedTreeBytes: UInt64 = 160 * 1024 * 1024
  private static let maxCachedChanges = 128
  private var cachedScan: CachedScan?
  private var cacheExpiry: DispatchWorkItem?
  private var watchID: UInt32?
  private var refreshBusy = false
  private var cacheEligible = true
  var pollBusy = false
  var liveUpdatesAvailable: Bool { monitor != nil && watchID != nil }
  var isScanning: Bool { root != nil && !status.done }
  var canDelete: Bool { !selection.isEmpty && !isScanning && !operation }
  var canUndo: Bool { !undoBatches.isEmpty && !operation && !isScanning }
  private let requireAccessSetup: Bool
  private let preferences: UserDefaults
  private var pendingScanForce = false
  private static let accessScopeKey = "tessera.scanAccessScope.v2"
  private static let fullDiskSetupPendingKey = "tessera.fullDiskSetupPending.v2"
  private static let skipFinderAccessKey = "tessera.skipFinderAccess.v2"
  private static let folderBookmarksKey = "tessera.grantedFolders.v1"

  private var savedAccessScope: ScanAccessScope? {
    preferences.string(forKey: Self.accessScopeKey).flatMap(ScanAccessScope.init(rawValue:))
  }

  var canCancelAccessSetup: Bool { savedAccessScope != nil && !accessSetupBusy }
  var scanAccessReady: Bool {
    if let pendingScan {
      guard hasScanAccess(pendingScan, scope: accessScope) else { return false }
      return !folderAccessStatus(pendingScan).failed
    }
    return accessScope == .fullDisk ? fullDiskAccess == true
      : grantedFolders.contains { !folderAccessStatus($0).failed }
  }
  var canFinishAccessSetup: Bool {
    !accessSetupBusy && scanAccessReady && (finderAccess == .allowed || skipFinderAccess)
  }

  private var commonScanPermissionLocations: [ScanPermissionLocation] {
    let fm = FileManager.default
    let standard: [(FileManager.SearchPathDirectory, String)] = [
      (.desktopDirectory, tr("Desktop", "桌面")),
      (.documentDirectory, tr("Documents", "文稿")),
      (.downloadsDirectory, tr("Downloads", "下载")),
      (.picturesDirectory, tr("Pictures", "图片")),
      (.moviesDirectory, tr("Movies", "影片")),
      (.musicDirectory, tr("Music", "音乐")),
    ]
    let folders = standard.compactMap { directory, name in
      fm.urls(for: directory, in: .userDomainMask).first.map {
        ScanPermissionLocation(name: name, url: $0)
      }
    }
    let iCloud = ScanPermissionLocation(name: tr("iCloud Drive", "iCloud 云盘"),
      url: fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs"))
    return folders + [iCloud]
  }

  var scanPermissionLocations: [ScanPermissionLocation] {
    accessScope == .folders
      ? commonScanPermissionLocations + mountedPermissionLocations : mountedPermissionLocations
  }

  var grantedScanLocations: [ScanPermissionLocation] {
    let named = commonScanPermissionLocations + mountedPermissionLocations
    return grantedFolders.map { url in
      let name = named.first { $0.url.standardizedFileURL.path == url.path }?.name
      return ScanPermissionLocation(name: name ?? url.lastPathComponent, url: url)
    }
  }

  func folderAccessStatus(_ url: URL) -> FolderAccessStatus {
    // A bookmark or a selected parent is not evidence that this folder is readable.
    if requestingFolder?.path == url.path { return .requesting }
    return folderAccessResults[url.path] ?? .unchecked
  }

  func requestFolderAccess(_ urls: [URL]) {
    guard !accessSetupBusy, !urls.isEmpty else { return }
    accessSetupBusy = true
    Task { [weak self] in
      guard let self else { return }
      for url in urls {
        if url.path == "/" {
          self.rememberFolderAccess([url])
          continue
        }
        self.requestingFolder = url
        let result = await withCheckedContinuation { continuation in
          self.worker.async {
            // Opening a protected directory asks macOS for consent without scanning it.
            continuation.resume(returning: FolderAccessStatus.request(url))
          }
        }
        self.folderAccessResults[url.path] = result
        if result == .allowed { self.rememberFolderAccess([url], verified: true) }
      }
      self.requestingFolder = nil
      self.accessSetupBusy = false
    }
  }

  init(
    requireAccessSetup: Bool = false, preferences: UserDefaults = .standard,
    volumeReader: @escaping VolumeReader = { Store.readVolumes() },
    browserDefaults: UserDefaults? = nil
  ) {
    self.requireAccessSetup = requireAccessSetup
    self.preferences = preferences
    self.volumeReader = volumeReader
    let settings = BrowserPreferences(browserDefaults)
    browser = settings
    _logical = Published(initialValue: settings.logical)
    _colorByAge = Published(initialValue: settings.colorByAge)
    _listSort = Published(initialValue: settings.listSort)
    _listVisible = Published(initialValue: settings.listVisible)
    _inspectorVisible = Published(initialValue: settings.inspectorVisible)
    super.init()
    if requireAccessSetup {
      restoreFolderAccess()
      let resumingFullDiskSetup = preferences.bool(forKey: Self.fullDiskSetupPendingKey)
      accessScope = resumingFullDiskSetup ? .fullDisk : savedAccessScope ?? .folders
      skipFinderAccess = preferences.bool(forKey: Self.skipFinderAccessKey)
      accessSetupPresented = resumingFullDiskSetup || savedAccessScope == nil
        || (savedAccessScope == .folders && grantedFolders.isEmpty)
    }
    reloadVolumes()
    for name in [NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification] {
      NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) {
        [weak self] _ in
        Task { @MainActor in self?.changed() }
      }
    }
    let center = NSWorkspace.shared.notificationCenter
    center.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: .main) {
      [weak self] _ in Task { @MainActor in self?.reloadVolumes() }
    }
    center.addObserver(forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main) {
      [weak self] _ in
      Task { @MainActor in
        self?.discardCache()
        self?.reloadVolumes()
      }
    }
    center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) {
      [weak self] _ in
      Task { @MainActor in
        self?.discardCache()
        self?.rescan()
      }
    }
    NotificationCenter.default.addObserver(
      forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
    ) { [weak self] _ in
      Task { @MainActor in
        self?.active = true
        self?.changed()
        self?.flushDirty()
        self?.refreshAccessSetup()
      }
    }
    NotificationCenter.default.addObserver(
      forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
    ) { [weak self] _ in
      Task { @MainActor in
        self?.active = false
        self?.changed()
      }
    }
  }
  // A slow mount must not hold the UI or the serial scan/layout worker.
  typealias VolumeReader = @Sendable () -> ([Volume], [ScanPermissionLocation])?
  private let volumeReader: VolumeReader
  private let volumeQueue = DispatchQueue(label: "tessera.volumes", qos: .utility)
  private enum VolumeState { case loading, ready, unavailable }
  @Published private var volumeState = VolumeState.unavailable
  private var reloadVolumesAgain = false

  func reloadVolumes() {
    if volumeState == .loading {
      reloadVolumesAgain = true
      return
    }
    volumeState = .loading
    volumeQueue.async { [weak self, volumeReader] in
      let snapshot = volumeReader()
      DispatchQueue.main.async {
        guard let self else { return }
        if self.reloadVolumesAgain {
          self.reloadVolumesAgain = false
          self.volumeState = .unavailable
          self.reloadVolumes()
          return
        }
        if let (local, mounted) = snapshot {
          self.mountedPermissionLocations = mounted
          self.volumes = local
          self.volumeState = .ready
        } else {
          self.volumeState = .unavailable
        }
        if !self.accessSetupPresented && !self.accessSetupBusy && self.savedAccessScope == .fullDisk {
          self.startPendingScan()
        }
      }
    }
  }

  nonisolated private static func readVolumes() -> ([Volume], [ScanPermissionLocation])? {
    let keys: [URLResourceKey] = [.volumeNameKey, .volumeIsBrowsableKey, .volumeIsLocalKey]
    guard let urls = FileManager.default.mountedVolumeURLs(
      includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes])
    else { return nil }
    var local = [Volume]()
    var mounted = [ScanPermissionLocation]()
    for url in urls {
      guard let v = try? url.resourceValues(forKeys: Set(keys)), v.volumeIsBrowsable != false
      else { continue }
      let name = v.volumeName ?? url.lastPathComponent
      if v.volumeIsLocal == false || url.pathComponents.dropFirst().first == "Volumes" {
        mounted.append(ScanPermissionLocation(name: name, url: url))
      }
      guard v.volumeIsLocal != false else { continue }
      let space = try? url.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityKey])
      local.append(Volume(
        url: url, name: name, capacity: Int64(space?.volumeTotalCapacity ?? 0),
        free: Int64(space?.volumeAvailableCapacity ?? 0)))
    }
    return (local, mounted)
  }
  func choose() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    panel.prompt = tr("Scan", "扫描")
    panel.message = tr("Choose a disk or folder to analyze.", "选择要分析的磁盘或文件夹。")
    panel.begin { [weak self] response in
      guard let self, response == .OK, let url = panel.url else { return }
      if self.requireAccessSetup { self.rememberFolderAccess([url]) }
      self.start(url)
    }
  }
  private func discardCache() {
    cacheExpiry?.cancel()
    cacheExpiry = nil
    cachedScan = nil
  }

  private func takeCache(for url: URL) -> CachedScan? {
    guard let snapshot = cachedScan, snapshot.root == url else { return nil }
    discardCache()
    return snapshot.expires > ProcessInfo.processInfo.systemUptime ? snapshot : nil
  }

  private func cacheCurrentScan() -> Bool {
    guard let root, let core = handle, let monitor, let watchID,
      status.done, status.error == nil, status.treeBytes <= Self.maxCachedTreeBytes,
      cacheEligible, !refreshBusy, dirty.count <= Self.maxCachedChanges
    else { return false }

    discardCache()
    let expires = ProcessInfo.processInfo.systemUptime + Self.cacheLifetime
    cachedScan = CachedScan(
      root: root, core: core, status: status, monitor: monitor, watchID: watchID,
      expires: expires, dirty: dirty)
    let expiry = DispatchWorkItem { [weak self] in
      guard let self, self.cachedScan?.expires == expires else { return }
      self.discardCache()
    }
    cacheExpiry = expiry
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.cacheLifetime, execute: expiry)
    return true
  }

  private func receiveChanges(_ urls: [URL], lost: Bool, from id: UInt32) {
    if watchID == id {
      dirty.formUnion(urls)
      if lost || dirty.count > 4096 {
        // A stream gap disqualifies this snapshot even if a file operation
        // is currently preventing an immediate rescan.
        watchID = nil
        monitor?.stop()
        monitor = nil
        if operation {
          notice = tr("Changes were missed. Rescan to update this view.", "部分文件变更已丢失，请重新扫描。")
        } else {
          rescan()
          notice = tr("Changes were missed. Rescanning this location.", "部分文件变更已丢失，正在重新扫描。")
        }
      } else {
        scheduleDirty()
      }
    } else if cachedScan?.watchID == id {
      cachedScan?.dirty.formUnion(urls)
      if lost || (cachedScan?.dirty.count ?? 0) > Self.maxCachedChanges {
        discardCache()
      }
    }
  }

  func start(_ url: URL, force: Bool = false) {
    guard !operation else { return }
    scanAccessRead.cancel()
    let location = url.standardizedFileURL.resolvingSymlinksInPath()
    if requireAccessSetup {
      if savedAccessScope == .fullDisk && volumeState == .loading && !accessSetupPresented {
        pendingScan = location
        pendingScanForce = force
        return
      }
      if savedAccessScope == .fullDisk && fullDiskAccess == nil && !accessSetupPresented {
        pendingScan = location
        pendingScanForce = force
        guard !accessSetupBusy else { return }
        accessSetupBusy = true
        worker.async { [weak self] in
          let access = Self.checkFullDiskAccess()
          DispatchQueue.main.async {
            guard let self else { return }
            self.accessSetupBusy = false
            self.fullDiskAccess = access
            self.startPendingScan()
          }
        }
        return
      }
      if accessSetupPresented || savedAccessScope.map({ hasScanAccess(location, scope: $0) }) != true {
        pendingScan = location
        pendingScanForce = force
        if location.path == "/" { accessScope = .fullDisk }
        openAccessSetup()
        return
      }
      // Probe only the requested scan root, never every restored bookmark.
      // A slow or denied open must not block the UI or displace the current scan.
      if hasScanAccess(location, scope: .folders) {
        guard force || location != root else { return }
        scanAccessRead.run(on: .global(qos: .userInitiated)) {
          FolderAccessStatus.request(location)
        } publish: { [weak self] result in
          guard let self, !self.operation else { return }
          self.folderAccessResults[location.path] = result
          guard result == .allowed else {
            self.pendingScan = location
            self.pendingScanForce = force
            self.accessSetupNotice = result == .denied
              ? tr("Access denied. Select the folder again.", "访问被拒绝，请重新选择文件夹。")
              : tr("Folder unavailable. Check the location and try again.", "文件夹不可用，请检查位置后重试。")
            self.openAccessSetup()
            return
          }
          self.beginScan(location, force: force)
        }
        return
      }
    }
    beginScan(location, force: force)
  }

  private func beginScan(_ location: URL, force: Bool) {
    guard force || location != root else { return }
    let restored = force ? nil : takeCache(for: location)
    cancelListRead()
    resetSearch()
    if force && cachedScan?.root == location { discardCache() }

    timer?.invalidate()
    timer = nil
    dirtyWork?.cancel()
    dirtyWork = nil
    if force || !cacheCurrentScan() {
      monitor?.stop()
      handle?.cancel()
    }
    monitor = nil
    handle = nil
    watchID = nil
    pollBusy = false
    refreshBusy = false
    cacheEligible = true
    generation &+= 1
    let gen = generation
    root = location
    view = 0
    clearListContext()
    legend.totals = []
    legend.filter = nil
    crumbs = []
    up = nil
    history = []
    forward = []
    undoBatches = []
    status = restored?.status ?? ScanStatus()
    dirty = restored?.dirty ?? []
    notice = nil
    lastProgress = status.scanned
    scanFrames = 0

    if let restored {
      handle = restored.core
      monitor = restored.monitor
      watchID = restored.watchID
      changed()
      // The retained watcher recorded changes while this location was away.
      // Reconcile those directories without replacing the scan.
      flushDirty()
      poll(restored.core, generation: gen)
      return
    }

    watchID = gen
    // FSEvents opens the root's parent directories while installing the
    // watcher. The system can block those opens on privacy checks.
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let watcher = Result {
        try ChangeMonitor(url: location) { [weak self] urls, lost in
          self?.receiveChanges(urls, lost: lost, from: gen)
        }
      }
      DispatchQueue.main.async {
        guard let self, self.generation == gen else { return }
        switch watcher {
        case .success(let monitor):
          self.monitor = monitor
        case .failure(let error):
          self.watchID = nil
          self.notice = tr("Live updates unavailable: ", "实时更新不可用：") + error.localizedDescription
        }
        let core = CoreHandle(url: location)
        self.handle = core
        self.timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
          Task { @MainActor in self?.poll(core, generation: gen) }
        }
        self.changed()
      }
    }
    changed()
  }
  func poll(_ core: CoreHandle, generation gen: UInt32) {
    guard generation == gen, !pollBusy else { return }
    pollBusy = true
    worker.async { [weak self] in
      let result = try? decode(ScanStatus.self, ts_status(core.pointer))
      DispatchQueue.main.async {
        guard let self, self.generation == gen else { return }
        self.pollBusy = false
        guard let result else { return }
        self.status = result
        if let error = result.error { self.notice = reasonText(error) }
        if result.scanned != self.lastProgress || result.done {
          self.lastProgress = result.scanned
          self.scanFrames &+= 1
          self.changed()
        }
        if result.done {
          self.timer?.invalidate()
          self.timer = nil
          self.refreshNav()
          if self.isSearching && self.searchRevision != result.rev {
            self.runSearch(delayed: false)
          } else {
            self.loadList(reset: true, minimumRows: self.requestedRows)
          }
          self.refreshSelection()
          self.scheduleDirty()
        }
      }
    }
  }
  func stop() {
    scanAccessRead.cancel()
    if let handle {
      handle.cancel()
    } else if isScanning {
      generation &+= 1
      watchID = nil
      status.done = true
      status.error = "cancelled"
      notice = reasonText("cancelled")
      changed()
    }
  }
  func rescan() { if let root { start(root, force: true) } }
  func close() {
    dismissQuickLook()
    cancelListRead()
    resetSearch()
    cancelPendingScan()
    generation &+= 1
    discardCache()
    timer?.invalidate()
    timer = nil
    dirtyWork?.cancel()
    dirtyWork = nil
    monitor?.stop()
    monitor = nil
    watchID = nil
    handle?.cancel()
    handle = nil
    clearListContext()
    root = nil
    webReady = false
  }
  func changed() {
    render?()
    NotificationCenter.default.post(name: .tesseraState, object: self)
  }
  func setLogical(_ value: Bool) {
    guard value != logical else { return }
    resetMapLevels()
    logical = value
    if isSearching { runSearch(delayed: false) }
    else { loadList(reset: true) }
    changed()
    refreshNav()
  }
  func setColorByAge(_ value: Bool) {
    guard value != colorByAge else { return }
    legend.filter = nil
    legend.totals = []
    colorByAge = value
    changed()
    refreshNav()
  }
  func setListSort(_ value: ListSort) {
    guard value != listSort else { return }
    listSort = value
    loadList(reset: true)
  }
  func resetBrowserPreferences() {
    browser.reset()
    setListSort(browser.listSort)
    setLogical(browser.logical)
    setColorByAge(browser.colorByAge)
    listVisible = browser.listVisible
    inspectorVisible = browser.inspectorVisible
  }

  // This query always addresses the whole scan. Browsing within the map
  // leaves the hits in place. Starting a different scan drops the query.
  private func cancelSearch() {
    let busy = searchRead.isBusy
    searchRead.cancel()
    if let core = handle, searchID != 0 || busy {
      ts_search_clear(core.pointer)
      // A cancelled work item may have started without entering Rust yet.
      // Drain its state before the next search or layout on this queue.
      if busy { worker.async { ts_search_clear(core.pointer) } }
    }
    searchID = 0
    searchBytes = nil
    searchError = nil
    searchRevision = nil
  }

  private func resetSearch() {
    cancelSearch()
    searchText = ""
  }

  func setSearchText(_ text: String, immediately: Bool = false) {
    guard searchText != text || immediately else { return }
    if searchText == text, searchID != 0, !listLoadFailed { return }
    let wasSearching = isSearching
    searchText = text
    guard wasSearching || isSearching else { return }
    // A selection from a different query must not become a cleanup target.
    clearSelection()
    listWindow = 100
    requestedRows = 0
    runSearch(delayed: !immediately)
  }

  private func runSearch(delayed: Bool) {
    cancelSearch()
    cancelListRead()
    listLoading = false
    clearListRows()
    changed()
    guard isSearching else {
      loadList(reset: true)
      return
    }
    guard let core = handle, !isScanning else { return }
    let query = searchText, logical = logical, gen = generation
    searchRead.run(on: worker, after: delayed ? 0.18 : 0) {
      Array(query.utf8).withUnsafeBufferPointer {
        try? decode(SearchReply.self, ts_search(core.pointer, $0.baseAddress, $0.count, logical))
      }
    } publish: { [weak self] reply in
      guard let self, self.generation == gen, self.searchText == query, self.logical == logical
      else { return }
      guard let reply, reply.error == nil, let id = reply.id, id != 0 else {
        if reply?.error == "badSize" {
          let word = String((reply?.word ?? "").prefix(40))
          self.searchError = tr("Invalid size or age “\(word)”", "大小或时间条件无效 “\(word)”")
        } else {
          self.searchError = tr("Check the query and try again.", "请检查搜索条件后重试。")
        }
        return
      }
      self.searchID = id
      self.searchBytes = reply.bytes
      self.searchRevision = reply.rev
      self.changed()
      self.loadList(reset: true, minimumRows: self.requestedRows)
    }
  }

  func openListItem(_ id: UInt32) {
    guard let row = entries.first(where: { $0.id == id }) else { return }
    guard isSearching else {
      if row.dir { navigate(id) }
      return
    }
    guard let destination = row.dir ? row.id : row.parent else { return }
    // Keep the global list and highlight visible while locating a match.
    if destination == view {
      destinationRead.cancel()
      pendingSteps = 0
      if inMapLevel { leaveMapLayers(to: 0) }
      select(row.dir ? [] : [id])
    } else {
      resolveNavigation([destination], steps: 0, search: searchID, selecting: row.dir ? nil : id)
    }
  }
  // Commit history only after the destination is known to be a live folder.
  // Repeated Back/Forward commands count from the last committed view.
  private let destinationRead = LatestRead()
  private let navigationRead = LatestRead()
  private var pendingSteps = 0

  func openMapLevel(ids: [UInt32], count: Int, holds: Int) {
    guard handle != nil, count > 0, [0, 2, 4, 6].contains(holds) else { return }
    guard ids.count <= 401 else {
      notice = tr("Too many tiles to open this level.", "当前图块过多，无法打开这一层。")
      return
    }
    guard ids.allSatisfy({ $0 > 0 && $0 < 0x8000_0000 && $0 != view }) else { return }
    let added = Set(ids).subtracting(mapHiddenIDs)
    guard !inMapLevel || !added.isEmpty else { return }
    guard mapHiddenIDs.count + added.count <= 100_000 else {
      notice = tr("Map limit reached. Go up a level first.", "树图已达到隐藏项目上限，请先返回上一层。")
      return
    }
    forward.removeAll()
    mapForward.removeAll()
    enterMapLayer(MapLayer(added: Array(added), count: count, holds: holds))
  }

  func updateMapLevel(count: Int, holds: Int) {
    guard var layer = mapLayers.last else { return }
    if count == 0 {
      // This branch no longer exists. Preserve an outstanding folder click
      // while discarding the empty level and all of its forward history.
      leaveMapLayers(to: mapLayers.count - 1, empty: true)
      return
    }
    guard count > 0, [0, 2, 4, 6].contains(holds),
      layer.count != count || layer.holds != holds else { return }
    objectWillChange.send()
    layer.count = count
    layer.holds = holds
    mapLayers[mapLayers.count - 1] = layer
  }

  private func enterMapLayer(_ layer: MapLayer) {
    mapLayers.append(layer)
    mapHiddenIDs.append(contentsOf: layer.added)
    mapHiddenIDs.sort()
    mapLayerChanged()
  }

  func mapLevelUp() { leaveMapLayers(to: mapLayers.count - 1) }

  func leaveMapLayers(to depth: Int, empty: Bool = false) {
    guard mapLayers.indices.contains(depth) else { return }
    if empty {
      mapForward.removeAll()
    } else {
      mapForward.append(contentsOf: mapLayers[depth...].reversed())
    }
    let removed = Set(mapLayers[depth...].flatMap(\.added))
    mapHiddenIDs.removeAll { removed.contains($0) }
    mapLayers.removeLast(mapLayers.count - depth)
    mapLayerChanged(automatic: empty)
  }

  private func mapLayerChanged(automatic: Bool = false) {
    if !automatic {
      destinationRead.cancel()
      pendingSteps = 0
    }
    clearSelection()
    mapLevel &+= 1
    changed()
  }

  private func resetMapLevels() {
    guard inMapLevel || !mapForward.isEmpty else { return }
    if inMapLevel { clearSelection() }
    mapLayers = []
    mapForward = []
    mapHiddenIDs = []
    mapLevel &+= 1
  }

  func navigate(_ id: UInt32) {
    if id == view && inMapLevel { leaveMapLayers(to: 0) }
    else { resolveNavigation([id], steps: 0) }
  }
  func goUp() {
    if inMapLevel { mapLevelUp() }
    else if let up { navigate(up) }
  }
  func goBack() {
    if inMapLevel { mapLevelUp() }
    else { travel(-1) }
  }
  func goForward() {
    if pendingSteps == 0, let layer = mapForward.popLast() { enterMapLayer(layer) }
    else { travel(1) }
  }

  private func travel(_ delta: Int) {
    let steps = pendingSteps + delta
    if steps == 0 {
      destinationRead.cancel()
      pendingSteps = 0
      return
    }
    resolveNavigation(steps < 0 ? history : forward, steps: steps)
  }

  private func resolveNavigation(
    _ route: [UInt32], steps: Int, search: UInt32? = nil, selecting match: UInt32? = nil
  ) {
    let count = max(1, abs(steps))
    guard let core = handle, count <= route.count else { return }
    pendingSteps = steps
    // Date ranking can be in the middle of many metadata probes. Give a
    // new folder priority over finishing the old folder's order.
    if !isSearching && listRead.isBusy { ts_cancel_items(core.pointer) }
    let gen = generation, origin = view
    destinationRead.run(on: worker) {
      var target = origin
      var visited = [UInt32]()
      var consumed = 0
      for id in route.reversed() {
        consumed += 1
        guard id != target,
          (try? decode(Entry.self, ts_details(core.pointer, id)))?.dir == true else { continue }
        visited.append(target)
        target = id
        if visited.count == count { break }
      }
      return (target, visited, consumed)
    } publish: { [weak self] result in
      guard let self, self.generation == gen, self.view == origin else { return }
      let (target, visited, consumed) = result
      self.pendingSteps = 0
      if let search, self.searchID != search { return }
      if steps < 0 {
        self.history.removeLast(consumed)
        self.forward.append(contentsOf: visited)
      } else if steps > 0 {
        self.forward.removeLast(consumed)
        self.history.append(contentsOf: visited)
      } else if target != origin {
        self.history.append(origin)
        self.forward = []
      }
      guard target != origin else {
        if steps != 0 { self.objectWillChange.send(); self.changed() }
        return
      }
      self.switchView(to: target)
      self.refreshNav()
      if let match { self.select([match]) }
    }
  }

  private func clearSelection() {
    selectionRead.cancel()
    selectionPending = false
    if !selection.isEmpty { selection = [] }
    if selected != nil { selected = nil }
  }

  private func cancelListRead() {
    guard listRead.isBusy else { return }
    listRead.cancel()
    if let core = handle { ts_cancel_items(core.pointer) }
  }

  private func clearListContext(keepingResults: Bool = false) {
    resetMapLevels()
    clearSelection()
    destinationRead.cancel()
    navigationRead.cancel()
    pendingSteps = 0
    guard !keepingResults else { return }
    cancelListRead()
    listWindow = 100
    requestedRows = 0
    listRevision = nil
    listLoading = false
    clearListRows()
  }

  private func switchView(to id: UInt32) {
    // A global result on a later page stays visible after opening its folder.
    clearListContext(keepingResults: isSearching)
    crumbs = []
    up = nil
    legend.totals = []
    view = id
    changed()
    if !isSearching { loadList(reset: true) }
  }

  func select(_ ids: [UInt32]) {
    let next = Set(ids.filter { $0 < 0x8000_0000 })
    guard next != selection else { return }
    selection = next
    if selected?.id != next.min() { selected = nil }
    changed()
    refreshSelection()
  }

  private func refreshSelection() {
    // The published selection is the latest pending snapshot. A tree refresh
    // must repeat validation even if the set of IDs has not changed.
    if selectionRead.isBusy {
      selectionPending = true
      return
    }
    guard !selection.isEmpty, let core = handle else { return }
    let gen = generation
    let snapshot = selection
    selectionRead.run(on: worker) {
      // A re-sort can move a selected file beyond the loaded prefix. Only
      // drop deleted IDs, without stat-ing every file in a multi-selection.
      var ids = Array(snapshot)
      let count = ids.withUnsafeMutableBufferPointer {
        ts_live_ids(core.pointer, $0.baseAddress, $0.count)
      }
      let live = count == ids.count ? snapshot : Set(ids.prefix(count))
      let result = live.min().flatMap { try? decode(Entry.self, ts_details(core.pointer, $0)) }
      return (live, result)
    } publish: { [weak self] response in
      guard let self, self.generation == gen else { return }
      if self.selectionPending {
        self.selectionPending = false
        self.refreshSelection()
        return
      }
      guard self.selection == snapshot else { return }
      let (live, result) = response
      if live != snapshot {
        self.selection = live
        self.changed()
      }
      if self.selected != result { self.selected = result }
    }
  }
  func refreshNav() {
    guard let core = handle else { return }
    let gen = generation
    let id = view
    let logical = logical, age = colorByAge
    navigationRead.run(on: worker) { () -> (Nav, UInt32, [CategoryTotal])? in
      let nav = try? decode(Nav.self, ts_nav(core.pointer, id, logical))
      guard let nav, let live = nav.crumbs.last?.id else { return nil }
      let categories: [CategoryTotal]
      if age {
        let bands = (try? decode([UInt64].self, ts_age_bands(core.pointer, live, logical))) ?? []
        // The core reserves slot zero for an unknown date. The renderer
        // uses -1 for it. Keep empty ranges so the scale stays readable.
        categories = bands.enumerated().compactMap { i, bytes in
          i == 0 && bytes == 0 ? nil : CategoryTotal(id: i - 1, bytes: bytes)
        }
      } else {
        categories = (try? decode([CategoryTotal].self, ts_categories(core.pointer, live, logical))) ?? []
      }
      return (nav, live, categories)
    } publish: { [weak self] response in
      guard let self, self.generation == gen, self.view == id, self.logical == logical,
        self.colorByAge == age, let (nav, live, categories) = response else { return }
      if live != id {
        // A watcher update removed the current folder or one of its parents.
        self.history = []
        self.forward = []
        self.switchView(to: live)
      }
      if self.up != nav.up { self.up = nav.up }
      if self.crumbs != nav.crumbs { self.crumbs = nav.crumbs }
      if self.categories != categories { self.legend.totals = categories }
      if let filter = self.categoryFilter, !categories.contains(where: { $0.id == filter }) {
        self.legend.filter = nil
        self.render?()
      }
    }
  }

  private func listVisibilityChanged() {
    updateMapSelectionCount()
    loadList(reset: true)
  }

  var listProgress: String {
    if let searchError { return searchError }
    if isSearching && searchID == 0 {
      return isScanning ? tr("Waiting for scan…", "正在等待扫描结束…") : tr("Searching…", "搜索中…")
    }
    if listLoadFailed { return tr("Couldn’t load files", "文件列表加载失败") }
    guard let total = listTotal else {
      return listLoading ? tr("Loading…", "正在加载…") : ""
    }
    let count = entries.count
    if isSearching && total == 0 { return tr("No matches", "无匹配项目") }
    if count < total {
      return tr("\(count.formatted()) of \(total.formatted()) loaded",
                "已加载 \(count.formatted()) / \(total.formatted()) 项")
    }
    if let searchBytes {
      return tr(total == 1 ? "1 match" : "\(total.formatted()) matches", "匹配 \(total.formatted()) 项")
        + " · " + sizeText(searchBytes)
    }
    return tr(total == 1 ? "1 item" : "\(total.formatted()) items", "共 \(total.formatted()) 项")
  }

  func retryList() {
    guard listLoadFailed && showFileList && !listLoading else { return }
    if isSearching { runSearch(delayed: false); return }
    loadList(reset: entries.isEmpty)
  }

  private func clearListRows() {
    if listLoadFailed { list.failed = false }
    if !entries.isEmpty { entries = [] }
    if listHasMore { list.hasMore = false }
    if listTotal != nil { list.total = nil }
  }

  func loadList(reset: Bool, minimumRows: Int = 100) {
    if reset {
      cancelListRead()
      listRevision = nil
      requestedRows = 0
      if !showFileList || handle == nil || (isSearching && searchID == 0) {
        listLoading = false
        clearListRows()
        return
      }
    } else if listLoading || !listHasMore || isScanning {
      return
    }
    guard showFileList, let core = handle else { return }
    if listLoadFailed { list.failed = false }
    listLoading = true
    let gen = generation
    let id = view
    let logical = logical, search = searchID, sort = listSort
    let offset = reset ? 0 : entries.count
    let limit = reset ? max(listWindow, minimumRows) : 100
    requestedRows = offset + limit
    listRead.run(on: worker) { [readListPage] () -> ListPage? in
      if search == 0 && sort == .sizeDescending {
        return readListPage(core, id, UInt32(offset), UInt32(limit), logical)
      }
      return try? decode(ListPage.self, ts_items_page(
        core.pointer, id, search, UInt32(offset), UInt32(limit),
        sort.key(logical: logical), sort.ascending))
    } publish: { [weak self] page in
      guard let self, self.generation == gen else { return }
      self.requestedRows = 0
      self.listLoading = false
      guard self.showFileList, search != 0 || self.view == id, self.logical == logical,
        self.listSort == sort, self.searchID == search else { return }
      if page?.error == "cancelled" {
        // Navigation may resolve to the origin. Requeue behind its lookup.
        // A committed move invalidates this retry through clearListContext.
        self.loadList(reset: true, minimumRows: offset + limit)
        return
      }
      guard let page, page.error == nil, (page.search ?? 0) == search else {
        if reset { self.clearListRows() }
        self.list.failed = true
        return
      }
      if reset {
        if self.entries != page.entries { self.entries = page.entries }
      } else if self.listRevision == page.rev {
        self.entries += page.entries
      } else {
        // Re-rank the prefix including the requested page in one snapshot.
        self.loadList(reset: true, minimumRows: offset + limit)
        return
      }
      self.listWindow = max(100, self.entries.count)
      self.listRevision = page.rev
      if self.listTotal != page.total { self.list.total = page.total }
      if self.listHasMore != page.hasMore { self.list.hasMore = page.hasMore }
    }
  }
  func scheduleDirty() {
    guard !isScanning, !refreshBusy, dirtyWork == nil, !dirty.isEmpty else { return }
    let work = DispatchWorkItem { [weak self] in self?.flushDirty() }
    dirtyWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + (active ? 0.5 : 2), execute: work)
  }
  func flushDirty() {
    dirtyWork?.cancel()
    dirtyWork = nil
    guard !isScanning, !refreshBusy, !dirty.isEmpty, let core = handle else { return }
    refreshBusy = true
    let urls = dirty
    dirty = []
    let gen = generation
    worker.async { [weak self] in
      var changed = false
      var failure: String?
      for url in urls {
        let path = url.withUnsafeFileSystemRepresentation { p in
          Array(
            UnsafeBufferPointer(
              start: UnsafeRawPointer(p!).assumingMemoryBound(to: UInt8.self), count: strlen(p!)))
        }
        let data = path.withUnsafeBufferPointer {
          unpack(ts_refresh(core.pointer, $0.baseAddress, $0.count))
        }
        if let result = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
          changed = changed || (result["changed"] as? Bool ?? false)
          if let error = result["error"] as? String { failure = error }
        }
      }
      DispatchQueue.main.async {
        guard let self, self.generation == gen else { return }
        self.refreshBusy = false
        if changed { self.poll(core, generation: gen) }
        if let failure {
          self.cacheEligible = false
          self.notice = tr("Some changes could not be read: ", "部分变更暂时无法读取：") + failure
        }
        self.scheduleDirty()
      }
    }
  }
  func setCategory(_ id: Int) {
    legend.filter = categoryFilter == id ? nil : id
    render?()
  }
  func reveal() {
    if let entry = selected {
      NSWorkspace.shared.activateFileViewerSelecting([entry.url])
      return
    }
    guard let core = handle, let id = selection.first else { return }
    let gen = generation
    worker.async { [weak self] in
      let entry = try? decode(Entry.self, ts_details(core.pointer, id))
      DispatchQueue.main.async {
        guard let self, self.generation == gen, let entry else { return }
        NSWorkspace.shared.activateFileViewerSelecting([entry.url])
      }
    }
  }
  func copyPaths() {
    guard let core = handle else { return }
    let ids = Array(selection)
    worker.async {
      let paths = ids.compactMap { try? decode(Entry.self, ts_details(core.pointer, $0)).path }
      DispatchQueue.main.async {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(paths.joined(separator: "\n"), forType: .string)
      }
    }
  }
  func openAccessSetup() {
    scanAccessRead.cancel()
    accessSetupPresented = true
    refreshAccessSetup()
  }

  func cancelAccessSetup() {
    guard canCancelAccessSetup else { return }
    cancelPendingScan()
    accessScope = savedAccessScope ?? .folders
    skipFinderAccess = preferences.bool(forKey: Self.skipFinderAccessKey)
    preferences.removeObject(forKey: Self.fullDiskSetupPendingKey)
    accessSetupNotice = nil
    accessSetupPresented = false
  }

  func cancelPendingScan() {
    scanAccessRead.cancel()
    pendingScan = nil
    pendingScanForce = false
  }

  func finishAccessSetup() {
    guard canFinishAccessSetup else { return }
    preferences.set(accessScope.rawValue, forKey: Self.accessScopeKey)
    preferences.set(skipFinderAccess, forKey: Self.skipFinderAccessKey)
    preferences.removeObject(forKey: Self.fullDiskSetupPendingKey)
    accessSetupNotice = nil
    accessSetupPresented = false
    startPendingScan()
  }

  private func startPendingScan() {
    guard let pending = pendingScan else { return }
    let force = pendingScanForce
    pendingScan = nil
    pendingScanForce = false
    start(pending, force: force)
  }

  private func hasScanAccess(_ url: URL, scope: ScanAccessScope) -> Bool {
    let components = url.pathComponents
    if scope == .fullDisk {
      guard fullDiskAccess == true, volumeState == .ready else { return false }
      if components.dropFirst().first != "Volumes",
        !mountedPermissionLocations.contains(where: { components.starts(with: $0.url.pathComponents) })
      { return true }
    }
    return grantedFolders.contains { components.starts(with: $0.pathComponents) }
  }

  nonisolated private static func checkFullDiskAccess() -> Bool {
    let home = FileManager.default.homeDirectoryForCurrentUser
    let probes = [
      "Library/Application Support/com.apple.TCC/TCC.db",
      "Library/Mail", "Library/Messages", "Library/Safari",
    ]
    var openedProtectedPath = false
    for path in probes {
      // Opening the descriptor checks access without reading protected data.
      let fd = open(home.appendingPathComponent(path).path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
      if fd >= 0 {
        Darwin.close(fd)
        openedProtectedPath = true
      } else if errno != ENOENT {
        return false
      }
    }
    return openedProtectedPath
  }

  func refreshAccessSetup() {
    guard accessSetupPresented, !accessSetupBusy else { return }
    let checkDisk = accessScope == .fullDisk
    accessSetupBusy = true
    worker.async { [weak self] in
      let disk = checkDisk ? Self.checkFullDiskAccess() : nil
      let finder = FinderAccess.check(prompt: false)
      DispatchQueue.main.async {
        guard let self else { return }
        self.accessSetupBusy = false
        if let disk { self.fullDiskAccess = disk }
        self.finderAccess = finder
      }
    }
  }

  func requestFinderAccess() {
    guard !accessSetupBusy else { return }
    skipFinderAccess = false
    accessSetupBusy = true
    worker.async { [weak self] in
      let finder = FinderAccess.check(prompt: true)
      DispatchQueue.main.async {
        guard let self else { return }
        self.accessSetupBusy = false
        self.finderAccess = finder
      }
    }
  }

  func omitFinderAccess() {
    skipFinderAccess = true
  }

  func selectAccessibleFolders() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = true
    panel.directoryURL = pendingScan ?? FileManager.default.homeDirectoryForCurrentUser
    panel.prompt = tr("Allow Selected Folders", "允许所选文件夹")
    panel.message = tr(
      "Select the folders or external volumes you want to scan.",
      "选择要扫描的文件夹或外置卷，可多选。")
    accessSetupBusy = true
    panel.begin { [weak self] response in
      guard let self else { return }
      self.accessSetupBusy = false
      guard response == .OK else { return }
      self.requestFolderAccess(panel.urls)
    }
  }

  func rememberFolderAccess(_ urls: [URL], verified: Bool = false) {
    accessSetupNotice = nil
    var bookmarks = preferences.array(forKey: Self.folderBookmarksKey) as? [Data] ?? []
    for url in urls {
      let location = url.standardizedFileURL.resolvingSymlinksInPath()
      if location.path == "/" {
        accessSetupNotice = tr(
          "Choose Full Disk Access to scan the startup disk.", "扫描启动磁盘请选择完全磁盘访问权限。")
        continue
      }
      if verified { folderAccessResults[location.path] = .allowed }
      guard !hasScanAccess(location, scope: .folders) else { continue }
      _ = url.startAccessingSecurityScopedResource()
      grantedFolders.append(location)
      do {
        bookmarks.append(
          try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil))
      } catch {
        accessSetupNotice = tr(
          "This folder is available for this session. Select it again after reopening Tessera.",
          "该文件夹在当前会话可用，重开 Tessera 后请再次选择。")
      }
    }
    preferences.set(bookmarks, forKey: Self.folderBookmarksKey)
  }

  private func restoreFolderAccess() {
    for bookmark in preferences.array(forKey: Self.folderBookmarksKey) as? [Data] ?? [] {
      var stale = false
      let scoped = try? URL(
        resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI, .withoutMounting],
        relativeTo: nil, bookmarkDataIsStale: &stale)
      let url = scoped ?? (try? URL(
        resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
        relativeTo: nil, bookmarkDataIsStale: &stale))
      guard let url, !stale else { continue }
      let location = url.standardizedFileURL.resolvingSymlinksInPath()
      guard location.path != "/", !grantedFolders.contains(location) else { continue }
      _ = url.startAccessingSecurityScopedResource()
      grantedFolders.append(location)
    }
  }

  func openFullDiskAccessSettings() {
    // System Settings may ask the user to restart Tessera after enabling access.
    if fullDiskAccess != true { preferences.set(true, forKey: Self.fullDiskSetupPendingKey) }
    let location = Bundle.main.bundleURL.deletingLastPathComponent().path
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(location, forType: .string)
    openPrivacySettings("Privacy_AllFiles")
  }

  func openPrivacySettings(_ section: String) {
    let url = URL(
      string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?\(section)")!
    if !NSWorkspace.shared.open(url) {
      NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/System Settings.app"))
    }
  }

  func showPermissionHelp() {
    openAccessSetup()
  }
  func confirm(title: String, body: String, button: String, action: @escaping () -> Void) {
    let alert = NSAlert()
    alert.messageText = title
    alert.informativeText = body
    alert.alertStyle = .warning
    alert.addButton(withTitle: button)
    alert.addButton(withTitle: tr("Cancel", "取消"))
    guard let window = NSApp.keyWindow else { return }
    alert.beginSheetModal(for: window) { response in
      if response == .alertFirstButtonReturn { action() }
    }
  }
  // Count loaded rows, including those scrolled out of view. Recompute only
  // when one of the two published inputs changes, never on a render tick.
  private func updateLoadedSelectionCount() {
    let ids = selection
    var loaded = 0
    if !ids.isEmpty {
      for entry in entries where ids.contains(entry.id) {
        loaded += 1
        if loaded == ids.count { break }
      }
    }
    loadedSelectionCount = loaded
  }

  // A list selection can outlive the list. While the list is open only
  // unloaded rows need a warning, even when the same IDs are off the map.
  private func updateMapSelectionCount() {
    mapSelectionHiddenCount = 0
    let ids = selection
    guard !showFileList, inMapLevel, !ids.isEmpty else { return }
    for id in mapHiddenIDs where ids.contains(id) {
      mapSelectionHiddenCount += 1
      if mapSelectionHiddenCount == ids.count { break }
    }
  }

  struct SelectionSnapshot: Equatable {
    let generation: UInt32
    let view: UInt32
    let mapLevel: UInt32
    let ids: Set<UInt32>
    let outsideList: Int?  // No pagination boundary when browsing the map alone.
    let hiddenOnMap: Int

    var summary: String {
      if hiddenOnMap > 0 {
        return tr(
          "\(ids.count) selected · \(hiddenOnMap) hidden on map",
          "已选 \(ids.count) 项 · 树图隐藏 \(hiddenOnMap) 项")
      }
      guard let outsideList, outsideList > 0 else { return tr("\(ids.count) selected", "已选 \(ids.count) 项") }
      return tr(
        "\(ids.count) selected · \(outsideList) outside loaded rows",
        "已选 \(ids.count) 项 · \(outsideList) 项未加载")
    }

    func needsConfirmation(permanent: Bool, alwaysConfirm: Bool = false) -> Bool {
      permanent || alwaysConfirm || hiddenOnMap > 0 || (outsideList ?? 0) > 0
    }
  }

  var selectionSnapshot: SelectionSnapshot {
    SelectionSnapshot(
      generation: generation, view: view, mapLevel: mapLevel, ids: selection,
      outsideList: showFileList ? selection.count - loadedSelectionCount : nil,
      hiddenOnMap: mapSelectionHiddenCount)
  }

  func remove(permanent: Bool, alwaysConfirm: Bool = false) {
    guard canDelete else { return }
    let request = selectionSnapshot
    let version = selectionVersion
    guard request.needsConfirmation(permanent: permanent, alwaysConfirm: alwaysConfirm) else {
      performRemove(request, version: version, permanent: permanent)
      return
    }
    let warning = permanent
      ? tr("All selected items will be permanently deleted. This cannot be undone.",
           "所有选中项将立即永久删除。此操作无法撤销。")
      : tr("All selected items will move to Trash. You can undo this during the current scan.",
           "所有选中项将移入废纸篓。可在当前扫描会话中撤销。")
    confirm(
      title: permanent ? tr("Delete permanently?", "永久删除？")
        : tr("Move selected items to Trash?", "将所选项目移入废纸篓？"),
      body: request.summary + "\n\n" + warning,
      button: permanent ? tr("Delete Permanently", "永久删除") : tr("Move to Trash", "移入废纸篓")
    ) { [weak self] in self?.performRemove(request, version: version, permanent: permanent) }
  }
  private var selectionVersion: UInt64 = 0
  var moveToTrash: @Sendable (URL) throws -> URL? = { url in
    var result: NSURL?
    try FileManager.default.trashItem(at: url, resultingItemURL: &result)
    return result as URL?
  }

  private struct RemovalFailures {
    var ids = Set<UInt32>()
    var examples = [String]()

    mutating func record(_ id: UInt32, name: String, reason: String) {
      guard ids.insert(id).inserted, examples.count < 3 else { return }
      func compact(_ text: String, limit: Int) -> String {
        let line = text.prefix(limit + 1).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return String(line.prefix(limit)) + (text.count > limit ? "…" : "")
      }
      let label = compact(name, limit: 48)
      examples.append((label.isEmpty ? "#\(id)" : label) + " — " + compact(reason, limit: 96))
    }

    func summary(reselected: Bool) -> String {
      let count = ids.count
      let title = reselected
        ? tr("\(count) failed. Review the selected items before retrying.",
             "\(count) 项失败。已选中失败项，请核对后重试。")
        : tr("\(count) failed. Your new selection was kept.", "\(count) 项失败。已保留新的选择。")
      let more = count - examples.count
      let tail = more > 0 ? [tr("And \(more) more.", "另有 \(more) 项。")] : []
      return ([title] + examples + tail).joined(separator: "\n")
    }
  }

  // Sort the raw directory prefix including '/'. Otherwise a sibling like
  // "a.txt" sorts between "a" and "a/b". All descendants are now adjacent
  // and one pass suffices, even when display names have lost byte distinctions.
  private nonisolated static func removalRoots(_ entries: [Entry], failures: inout RemovalFailures)
    -> [Entry]
  {
    let ordered = entries.map { entry in
      let path = entry.pathBytes
      return (entry, entry.dir && path.last != 47 ? path + [47] : path)
    }.sorted { $0.1.lexicographicallyPrecedes($1.1) }
    var folder: (Entry, [UInt8])?
    var roots = [Entry]()
    for (entry, path) in ordered {
      if let (parent, prefix) = folder, path.starts(with: prefix) {
        // A rejected selected descendant must not be removed indirectly.
        if failures.ids.contains(entry.id) {
          failures.record(parent.id, name: parent.name, reason: tr(
            "A selected item inside this folder failed validation.", "文件夹中的选中项未通过验证。"))
        }
        continue
      }
      folder = entry.dir ? (entry, path) : nil
      roots.append(entry)
    }
    return roots.filter { !failures.ids.contains($0.id) }
  }

  private func performRemove(_ request: SelectionSnapshot, version: UInt64, permanent: Bool) {
    guard selectionVersion == version, selectionSnapshot == request else {
      notice = tr("Selection changed. Review it and try again.", "选择范围已变化，请核对后重试。")
      return
    }
    guard canDelete, let core = handle else { return }
    operation = true
    changed()
    let trash = moveToTrash
    worker.async { [weak self] in
      var failures = RemovalFailures()
      var entries = [Entry]()
      var undo = [TrashMove]()
      var untracked = 0
      let decoder = JSONDecoder()
      for id in request.ids {
        let data = unpack(ts_validate(core.pointer, id))
        if let entry = try? decoder.decode(Entry.self, from: data), entry.id == id,
          entry.identity != nil, entry.lockReason == nil
        {
          entries.append(entry)
        } else {
          let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
          // The scanned path is only for reporting and blocking unsafe
          // ancestors. Failed IDs are never eligible for removal.
          let scanned = try? decode(Entry.self, ts_details(core.pointer, id))
          failures.record(id, name: scanned?.name ?? "",
                          reason: reasonText(object?["error"] as? String ?? "staleTarget"))
          if let scanned, scanned.id == id { entries.append(scanned) }
        }
      }
      let targets = Store.removalRoots(entries, failures: &failures)
      var parents = Set<URL>()
      for entry in targets {
        parents.insert(entry.url.deletingLastPathComponent())
        do {
          let data = unpack(ts_validate(core.pointer, entry.id))
          guard let checked = try? decoder.decode(Entry.self, from: data),
            let identity = entry.identity, checked.identity == identity, checked.id == entry.id,
            checked.pathBytes == entry.pathBytes, checked.dir == entry.dir, checked.lockReason == nil
          else {
            let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            throw NSError(
              domain: "Tessera", code: 1,
              userInfo: [NSLocalizedDescriptionKey: reasonText(object?["error"] as? String ?? "staleTarget")])
          }
          if permanent {
            try SecureRemoval.remove(entry)
          } else {
            let parent = try TrashMove.parentIdentity(of: entry.url)
            if let result = try trash(entry.url) {
              undo.append(TrashMove(original: entry.url, trash: result, identity: identity, parent: parent))
            } else {
              // The move succeeded. Retrying could trash a new item at that path.
              untracked += 1
            }
          }
        } catch { failures.record(entry.id, name: entry.name, reason: error.localizedDescription) }
      }
      DispatchQueue.main.async { [weak self, failures, undo, parents, untracked] in
        guard let self, self.generation == request.generation else { return }
        let unchanged = self.view == request.view && self.mapLevel == request.mapLevel
          && self.selectionVersion == version && self.selection == request.ids
        self.operation = false
        if unchanged {
          if failures.ids.isEmpty { self.clearSelection() }
          else { self.select(Array(failures.ids)) }
        }
        if !undo.isEmpty { self.undoBatches.append(undo) }
        var messages = [String]()
        if !failures.ids.isEmpty { messages.append(failures.summary(reselected: unchanged)) }
        if untracked > 0 {
          messages.append(tr(
            "\(untracked) moved to Trash without a restore path. Use Finder to put them back.",
            "\(untracked) 项已移入废纸篓，但系统未返回恢复路径，请用访达放回。"))
        }
        if messages.isEmpty {
          self.notice = permanent
            ? tr("Deleted selected items.", "已删除所选项目。")
            : tr("Moved to Trash. Undo is available for this scan session.", "已移入废纸篓，可在当前扫描会话中撤销。")
        } else {
          self.notice = messages.joined(separator: "\n")
        }
        self.dirty.formUnion(parents)
        self.flushDirty()
        self.changed()
      }
    }
  }
  func undo() {
    guard canUndo, let batch = undoBatches.popLast() else { return }
    operation = true
    changed()
    let gen = generation
    worker.async { [weak self] in
      var failures = [String]()
      var remaining = [TrashMove]()
      var restored = Set<URL>()
      for item in batch {
        do {
          try item.restore()
          restored.insert(item.original.deletingLastPathComponent())
        } catch {
          failures.append(item.original.lastPathComponent + ": " + error.localizedDescription)
          remaining.append(item)
        }
      }
      DispatchQueue.main.async { [weak self, remaining, failures, restored] in
        guard let self, self.generation == gen else { return }
        self.operation = false
        if !remaining.isEmpty { self.undoBatches.append(remaining) }
        self.notice =
          failures.isEmpty
          ? tr("Restored from Trash.", "已从废纸篓恢复。") : failures.joined(separator: "\n")
        self.dirty.formUnion(restored)
        self.flushDirty()
        self.changed()
      }
    }
  }
  func emptyTrash() {
    guard !operation else { return }
    if requireAccessSetup && (savedAccessScope == nil || skipFinderAccess) {
      openAccessSetup()
      return
    }
    confirm(
      title: tr("Empty the entire Trash?", "清空整个废纸篓？"),
      body: tr(
        "Finder will permanently delete all items in your Trash, including items outside this scan. This cannot be undone.",
        "Finder 将永久删除当前用户整个废纸篓中的项目，包括本次扫描之外的文件。此操作无法撤销。"),
      button: tr("Empty Trash", "清空废纸篓")
    ) { [weak self] in
      guard let self else { return }
      self.operation = true
      self.changed()
      self.worker.async {
        let access = FinderAccess.check(prompt: false)
        guard access == .allowed else {
          DispatchQueue.main.async {
            self.operation = false
            self.finderAccess = access
            self.openAccessSetup()
            self.changed()
          }
          return
        }
        var error: NSDictionary?
        let script = NSAppleScript(source: "tell application \"Finder\" to empty trash")
        let result = script?.executeAndReturnError(&error)
        let failure = error?[NSAppleScript.errorMessage] as? String
          ?? (result == nil ? tr("Finder did not complete the request.", "Finder 未完成此操作。") : nil)
        DispatchQueue.main.async {
          self.operation = false
          if let failure {
            self.notice = failure
            NSWorkspace.shared.open(
              URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".Trash"))
          } else {
            self.undoBatches = []
            self.notice = tr("Trash emptied by Finder.", "Finder 已清空废纸篓。")
            self.rescan()
          }
          self.changed()
        }
      }
    }
  }
}
extension Notification.Name { static let tesseraState = Notification.Name("TesseraState") }

struct TrashMove {
  let original, trash: URL
  let identity, parent: FileIdentity

  private static func openParent(of file: URL) throws -> Int32 {
    // Foundation can shorten /private/var to /var. Do not resolve arbitrary links.
    let path = file.deletingLastPathComponent().path
    let alias = ["/var", "/tmp", "/etc"].contains { path == $0 || path.hasPrefix($0 + "/") }
    let fd = open(alias ? "/private" + path : path, O_SEARCH | O_NOFOLLOW_ANY | O_CLOEXEC)
    guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    return fd
  }

  static func parentIdentity(of file: URL) throws -> FileIdentity {
    let fd = try openParent(of: file)
    defer { Darwin.close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    return FileIdentity(device: info.st_dev, inode: info.st_ino)
  }

  func restore() throws {
    // Pin both directories across validation and rename. A new folder at
    // the old pathname must not receive the user's files.
    let destination = try Self.openParent(of: original)
    defer { Darwin.close(destination) }
    let source = try Self.openParent(of: trash)
    defer { Darwin.close(source) }
    var info = stat()
    guard fstat(destination, &info) == 0, info.st_dev == parent.device, info.st_ino == parent.inode,
      fstatat(source, trash.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0,
      info.st_dev == identity.device, info.st_ino == identity.inode
    else {
      throw NSError(domain: "Tessera", code: 2,
                    userInfo: [NSLocalizedDescriptionKey: reasonText("staleTarget")])
    }
    // Enforce non-replacement in the rename itself, even for dangling links.
    if renameatx_np(source, trash.lastPathComponent, destination, original.lastPathComponent,
                    UInt32(RENAME_EXCL)) != 0 {
      let code = errno
      guard code == EEXIST else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
      throw NSError(domain: "Tessera", code: 1, userInfo: [NSLocalizedDescriptionKey: tr(
        "An item already exists at the original location.", "原位置已有同名项目。")])
    }
  }
}

/// Descriptor-relative recursive deletion: never traverses symlink targets and
/// rechecks the scanned root identity after opening its parent and directory.
enum SecureRemoval {
  static func fail() throws { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
  static func remove(_ entry: Entry) throws {
    guard let identity = entry.identity else { throw NSError(domain: "Tessera", code: 1) }
    let parent = open(
      entry.url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard parent >= 0 else {
      try fail()
      return
    }
    defer { close(parent) }
    try unlink(
      parent: parent, name: entry.url.lastPathComponent, device: identity.device, expected: identity
    )
  }
  static func unlink(parent: Int32, name: String, device: Int32, expected: FileIdentity? = nil)
    throws
  {
    var meta = stat()
    guard fstatat(parent, name, &meta, AT_SYMLINK_NOFOLLOW) == 0 else {
      try fail()
      return
    }
    guard meta.st_dev == device else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EXDEV)) }
    if let expected, meta.st_dev != expected.device || meta.st_ino != expected.inode {
      throw NSError(
        domain: "Tessera", code: 1, userInfo: [NSLocalizedDescriptionKey: reasonText("staleTarget")]
      )
    }
    if meta.st_mode & S_IFMT == S_IFDIR {
      let child = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      guard child >= 0 else {
        try fail()
        return
      }
      defer { close(child) }
      var opened = stat()
      guard fstat(child, &opened) == 0, opened.st_ino == meta.st_ino, opened.st_dev == meta.st_dev
      else { throw NSError(domain: "Tessera", code: 1) }
      guard let directory = fdopendir(dup(child)) else {
        try fail()
        return
      }
      defer { closedir(directory) }
      while let item = readdir(directory) {
        let name = withUnsafePointer(to: &item.pointee.d_name) {
          $0.withMemoryRebound(to: CChar.self, capacity: Int(item.pointee.d_namlen) + 1) {
            String(cString: $0)
          }
        }
        if name != "." && name != ".." { try unlink(parent: child, name: name, device: device) }
      }
      guard unlinkat(parent, name, AT_REMOVEDIR) == 0 else {
        try fail()
        return
      }
    } else {
      guard unlinkat(parent, name, 0) == 0 else {
        try fail()
        return
      }
    }
  }
}
