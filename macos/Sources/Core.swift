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
struct ScanStatus: Codable {
  var files: UInt64 = 0, dirs: UInt64 = 0, scanned: UInt64 = 0, logical: UInt64 = 0
  var errors: UInt64 = 0, nodes: UInt64 = 0, treeBytes: UInt64 = 0, elapsedMs: UInt64 = 0
  var done = false
  var rev: UInt32 = 0
  var error: String?
  var capacity: UInt64 = 0, free: UInt64 = 0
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
}

struct ListPage: Decodable {
  let entries: [ListEntry]
  let hasMore: Bool
  let total: Int
  let rev: UInt32
}

struct Nav: Decodable {
  struct Crumb: Decodable {
    let id: UInt32
    let name: String
  }
  let up: UInt32?
  let crumbs: [Crumb]
}
struct CategoryTotal: Decodable, Identifiable {
  let id: Int
  let bytes: UInt64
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

struct RenderStatus: Decodable {
  let gpu: Bool
  let frameMs: Double
  let fps: Int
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
    on worker: DispatchQueue, read: @escaping @Sendable () -> Value,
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
    worker.async(execute: item)
  }
}

@MainActor final class Store: NSObject, ObservableObject {
  @Published var showRenderStatus = false
  @Published var renderStatus: RenderStatus?
  @Published var accessSetupPresented = false
  @Published private(set) var accessSetupBusy = false
  @Published var accessScope: ScanAccessScope = .folders
  @Published private(set) var grantedFolders: [URL] = []
  @Published private(set) var pendingScan: URL?
  @Published private(set) var fullDiskAccess: Bool?
  @Published private(set) var finderAccess: FinderAccess = .unchecked
  @Published private(set) var skipFinderAccess = false
  @Published private(set) var accessSetupNotice: String?
  @Published private var folderAccessResults: [URL: FolderAccessStatus] = [:]
  @Published private var requestingFolder: URL?
  @Published private var mountedPermissionLocations: [ScanPermissionLocation] = []
  @Published var root: URL?
  @Published var status = ScanStatus()
  @Published var generation: UInt32 = 0
  @Published var view: UInt32 = 0
  @Published var logical = false
  @Published var selection = Set<UInt32>() {
    didSet {
      updateLoadedSelectionCount()
      updateMapSelectionCount()
    }
  }
  @Published var selected: Entry?
  @Published var entries = [ListEntry]() {
    didSet { updateLoadedSelectionCount() }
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
  @Published private(set) var listLoading = false
  @Published private(set) var listHasMore = false
  @Published private(set) var listTotal: Int?
  @Published private(set) var listLoadFailed = false
  private let listRead = LatestRead()
  var readListPage: @Sendable (CoreHandle, UInt32, UInt32, UInt32, Bool) -> ListPage? = {
    core, id, offset, limit, logical in
    try? decode(ListPage.self, ts_list_page(core.pointer, id, offset, limit, logical))
  }
  @Published var listVisible = false {
    didSet { if listVisible != oldValue { listVisibilityChanged() } }
  }
  @Published var inspectorVisible = true
  @Published var volumes = [Volume]()
  @Published var categories = [CategoryTotal]()
  @Published var categoryFilter: Int?
  @Published var crumbs = [Nav.Crumb]()
  @Published var up: UInt32?
  @Published var notice: String?
  @Published var operation = false
  @Published var active = true
  var handle: CoreHandle?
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
  var undoBatches = [[(original: URL, trash: URL, identity: FileIdentity)]]()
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
    if let pendingScan { return hasScanAccess(pendingScan, scope: accessScope) }
    return accessScope == .fullDisk ? fullDiskAccess == true : !grantedFolders.isEmpty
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
    if requestingFolder == url { return .requesting }
    if hasScanAccess(url.standardizedFileURL, scope: .folders) { return .allowed }
    return folderAccessResults[url] ?? .unchecked
  }

  func requestFolderAccess(_ urls: [URL]) {
    guard !accessSetupBusy else { return }
    let remaining = urls.filter { folderAccessStatus($0) != .allowed }
    guard !remaining.isEmpty else { return }
    accessSetupBusy = true
    Task { [weak self] in
      guard let self else { return }
      for url in remaining {
        self.requestingFolder = url
        let result = await withCheckedContinuation { continuation in
          self.worker.async {
            // Opening a protected directory asks macOS for consent without scanning it.
            continuation.resume(returning: FolderAccessStatus.request(url))
          }
        }
        self.folderAccessResults[url] = result
        if result == .allowed { self.rememberFolderAccess([url]) }
      }
      self.requestingFolder = nil
      self.accessSetupBusy = false
    }
  }

  init(
    requireAccessSetup: Bool = false, preferences: UserDefaults = .standard,
    volumeReader: @escaping VolumeReader = { Store.readVolumes() }
  ) {
    self.requireAccessSetup = requireAccessSetup
    self.preferences = preferences
    self.volumeReader = volumeReader
    super.init()
    if requireAccessSetup {
      restoreFolderAccess()
      let resumingFullDiskSetup = preferences.bool(forKey: Self.fullDiskSetupPendingKey)
      accessScope = resumingFullDiskSetup ? .fullDisk : savedAccessScope ?? .folders
      skipFinderAccess = preferences.bool(forKey: Self.skipFinderAccessKey)
      accessSetupPresented = resumingFullDiskSetup || savedAccessScope == nil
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
    }
    guard force || location != root else { return }
    let restored = force ? nil : takeCache(for: location)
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
    categories = []
    categoryFilter = nil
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
          self.loadList(reset: true, minimumRows: self.requestedRows)
          self.refreshSelection()
          self.scheduleDirty()
        }
      }
    }
  }
  func stop() {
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
    if value != logical { resetMapLevels() }
    logical = value
    changed()
    loadList(reset: true)
    refreshNav()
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

  private func resolveNavigation(_ route: [UInt32], steps: Int) {
    let count = max(1, abs(steps))
    guard let core = handle, count <= route.count else { return }
    pendingSteps = steps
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
    }
  }

  private func clearSelection() {
    selectionRead.cancel()
    selectionPending = false
    if !selection.isEmpty { selection = [] }
    if selected != nil { selected = nil }
  }

  private func clearListContext() {
    resetMapLevels()
    clearSelection()
    destinationRead.cancel()
    navigationRead.cancel()
    pendingSteps = 0
    listRead.cancel()
    listWindow = 100
    requestedRows = 0
    listRevision = nil
    listLoading = false
    clearListRows()
  }

  private func switchView(to id: UInt32) {
    clearListContext()
    crumbs = []
    up = nil
    categories = []
    view = id
    changed()
    loadList(reset: true)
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
    let logical = logical
    navigationRead.run(on: worker) { () -> (Nav, UInt32, [CategoryTotal])? in
      let nav = try? decode(Nav.self, ts_nav(core.pointer, id, logical))
      guard let nav, let live = nav.crumbs.last?.id else { return nil }
      let categories =
        (try? decode([CategoryTotal].self, ts_categories(core.pointer, live, logical))) ?? []
      return (nav, live, categories)
    } publish: { [weak self] response in
      guard let self, self.generation == gen, self.view == id, self.logical == logical,
        let (nav, live, categories) = response else { return }
      if live != id {
        // A watcher update removed the current folder or one of its parents.
        self.history = []
        self.forward = []
        self.switchView(to: live)
      }
      self.up = nav.up
      self.crumbs = nav.crumbs
      self.categories = categories
    }
  }

  private func listVisibilityChanged() {
    updateMapSelectionCount()
    loadList(reset: true)
  }

  var listProgress: String {
    if listLoadFailed { return tr("Couldn’t load files", "文件列表加载失败") }
    guard let total = listTotal else {
      return listLoading ? tr("Loading…", "正在加载…") : ""
    }
    let count = entries.count
    if count < total {
      return tr("\(count.formatted()) of \(total.formatted()) loaded",
                "已加载 \(count.formatted()) / \(total.formatted()) 项")
    }
    return tr(total == 1 ? "1 item" : "\(total.formatted()) items", "共 \(total.formatted()) 项")
  }

  func retryList() {
    guard listLoadFailed && listVisible && !listLoading else { return }
    loadList(reset: entries.isEmpty)
  }

  private func clearListRows() {
    if listLoadFailed { listLoadFailed = false }
    if !entries.isEmpty { entries = [] }
    if listHasMore { listHasMore = false }
    if listTotal != nil { listTotal = nil }
  }

  func loadList(reset: Bool, minimumRows: Int = 100) {
    if reset {
      listRevision = nil
      requestedRows = 0
      if !listVisible || handle == nil {
        listRead.cancel()
        listLoading = false
        clearListRows()
        return
      }
    } else if listLoading || !listHasMore || isScanning {
      return
    }
    guard listVisible, let core = handle else { return }
    if listLoadFailed { listLoadFailed = false }
    listLoading = true
    let gen = generation
    let id = view
    let logical = logical
    let offset = reset ? 0 : entries.count
    let limit = reset ? max(listWindow, minimumRows) : 100
    requestedRows = offset + limit
    listRead.run(on: worker) { [readListPage] in
      readListPage(core, id, UInt32(offset), UInt32(limit), logical)
    } publish: { [weak self] page in
      guard let self, self.generation == gen else { return }
      self.requestedRows = 0
      self.listLoading = false
      guard self.listVisible, self.view == id, self.logical == logical else { return }
      guard let page else {
        if reset { self.clearListRows() }
        self.listLoadFailed = true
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
      if self.listTotal != page.total { self.listTotal = page.total }
      if self.listHasMore != page.hasMore { self.listHasMore = page.hasMore }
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
    categoryFilter = categoryFilter == id ? nil : id
    changed()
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
      self.rememberFolderAccess(panel.urls)
    }
  }

  func rememberFolderAccess(_ urls: [URL]) {
    accessSetupNotice = nil
    var bookmarks = preferences.array(forKey: Self.folderBookmarksKey) as? [Data] ?? []
    for url in urls {
      let location = url.standardizedFileURL.resolvingSymlinksInPath()
      if location.path == "/" {
        accessSetupNotice = tr(
          "Choose Full Disk Access to scan the startup disk.", "扫描启动磁盘请选择完全磁盘访问权限。")
        continue
      }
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
    guard !listVisible, inMapLevel, !ids.isEmpty else { return }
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
      outsideList: listVisible ? selection.count - loadedSelectionCount : nil,
      hiddenOnMap: mapSelectionHiddenCount)
  }

  func remove(permanent: Bool, alwaysConfirm: Bool = false) {
    guard canDelete else { return }
    let request = selectionSnapshot
    guard request.needsConfirmation(permanent: permanent, alwaysConfirm: alwaysConfirm) else {
      performRemove(request, permanent: permanent)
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
    ) { [weak self] in self?.performRemove(request, permanent: permanent) }
  }
  private func performRemove(_ request: SelectionSnapshot, permanent: Bool) {
    guard selectionSnapshot == request else {
      notice = tr("Selection changed. Review it and try again.", "选择范围已变化，请核对后重试。")
      return
    }
    guard canDelete, let core = handle else { return }
    operation = true
    changed()
    let ids = Array(request.ids)
    let gen = request.generation
    worker.async { [weak self] in
      var failures = [String]()
      var targets = [Entry]()
      var undo = [(original: URL, trash: URL, identity: FileIdentity)]()
      for id in ids {
        let data = unpack(ts_validate(core.pointer, id))
        if let entry = try? JSONDecoder().decode(Entry.self, from: data) {
          targets.append(entry)
        } else {
          let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
          failures.append(reasonText(object?["error"] as? String ?? "staleTarget"))
        }
      }
      targets = targets.filter { candidate in
        !targets.contains { other in
          other.id != candidate.id
            && candidate.url.pathComponents.starts(with: other.url.pathComponents)
        }
      }
      for entry in targets {
        do {
          let data = unpack(ts_validate(core.pointer, entry.id))
          guard let checked = try? JSONDecoder().decode(Entry.self, from: data),
            checked.identity == entry.identity
          else {
            throw NSError(
              domain: "Tessera", code: 1,
              userInfo: [NSLocalizedDescriptionKey: reasonText("staleTarget")])
          }
          if permanent {
            try SecureRemoval.remove(entry)
          } else {
            var result: NSURL?
            try FileManager.default.trashItem(at: entry.url, resultingItemURL: &result)
            if let result, let identity = entry.identity {
              undo.append((entry.url, result as URL, identity))
            }
          }
        } catch { failures.append(entry.name + ": " + error.localizedDescription) }
      }
      DispatchQueue.main.async {
        guard let self, self.generation == gen else { return }
        self.operation = false
        if self.view == request.view && self.mapLevel == request.mapLevel && self.selection == request.ids {
          self.selection = []
          self.selected = nil
        }
        if !undo.isEmpty { self.undoBatches.append(undo) }
        self.notice =
          failures.isEmpty
          ? (permanent
            ? tr("Deleted selected items.", "已删除所选项目。")
            : tr("Moved to Trash. Undo is available for this scan session.", "已移入废纸篓，可在当前扫描会话中撤销。"))
          : failures.joined(separator: "\n")
        for entry in targets { self.dirty.insert(entry.url.deletingLastPathComponent()) }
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
      var remaining = [(original: URL, trash: URL, identity: FileIdentity)]()
      for item in batch {
        do {
          var meta = stat()
          if lstat(item.original.path, &meta) == 0 {
            throw NSError(
              domain: "Tessera", code: 1,
              userInfo: [
                NSLocalizedDescriptionKey: tr(
                  "An item already exists at the original location.", "原位置已有同名项目。")
              ])
          }
          guard lstat(item.trash.path, &meta) == 0, meta.st_ino == item.identity.inode,
            meta.st_dev == item.identity.device
          else {
            throw NSError(
              domain: "Tessera", code: 2,
              userInfo: [NSLocalizedDescriptionKey: reasonText("staleTarget")])
          }
          try FileManager.default.moveItem(at: item.trash, to: item.original)
        } catch {
          failures.append(item.original.lastPathComponent + ": " + error.localizedDescription)
          remaining.append(item)
        }
      }
      DispatchQueue.main.async {
        guard let self, self.generation == gen else { return }
        self.operation = false
        if !remaining.isEmpty { self.undoBatches.append(remaining) }
        self.notice =
          failures.isEmpty
          ? tr("Restored from Trash.", "已从废纸篓恢复。") : failures.joined(separator: "\n")
        for item in batch { self.dirty.insert(item.original.deletingLastPathComponent()) }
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
