import AppKit
import SwiftUI
import UniformTypeIdentifiers

#if !TESSERA_TEST
@main
#endif
struct TesseraApp: App {
  @StateObject private var store = Store(requireAccessSetup: true, browserDefaults: .standard)
  @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
  var body: some Scene {
    Window("Tessera for Mac", id: "main") {
      Content(store: store)
        .frame(minWidth: 900, minHeight: 560)
        .background(TouchBarAnchor(store: store, progress: store.scanProgress).frame(width: 0, height: 0))
        .background(QuickLookAnchor(store: store).frame(width: 0, height: 0))
        .onAppear {
          delegate.store = store
          NSApp.isAutomaticCustomizeTouchBarMenuItemEnabled = true
          if store.root == nil, let index = CommandLine.arguments.firstIndex(of: "--scan"),
            CommandLine.arguments.count > index + 1
          {
            store.start(URL(fileURLWithPath: CommandLine.arguments[index + 1]))
          }
        }
        .sheet(isPresented: $store.accessSetupPresented) {
          AccessSetup(store: store)
        }
        .onDisappear { store.close() }
    }.defaultSize(width: 1160, height: 730)
      .commands {
        CommandGroup(replacing: .newItem) {
          Button(tr("Scan Folder…", "扫描文件夹…")) { store.choose() }.keyboardShortcut("o")
        }
        CommandGroup(after: .newItem) {
          Button(tr("Rescan", "重新扫描")) { store.rescan() }.keyboardShortcut("r").disabled(
            store.root == nil || store.operation)
          Button(tr("Stop Scan", "停止扫描")) { store.stop() }.disabled(!store.isScanning)
        }
        CommandGroup(replacing: .undoRedo) {
          Button(tr("Undo Move to Trash", "撤销移入废纸篓")) { store.undo() }.keyboardShortcut("z")
            .disabled(!store.canUndo)
        }
        CommandGroup(after: .pasteboard) {
          Button(tr("Copy Paths", "复制路径")) { store.copyPaths() }
            .keyboardShortcut("c", modifiers: [.command, .option]).disabled(store.selection.isEmpty)
          Button(tr("Search Entire Scan", "搜索全部扫描结果")) { store.focusSearch &+= 1 }
            .keyboardShortcut("f").disabled(store.root == nil)
        }
        CommandMenu(tr("Navigate", "前往")) {
          Button(tr("Back", "返回")) { store.goBack() }.keyboardShortcut("[").disabled(
            !store.canGoBack)
          Button(tr("Forward", "前进")) { store.goForward() }.keyboardShortcut("]").disabled(
            !store.canGoForward)
          Button(tr("Up One Level", "上一级")) { store.goUp() }
            .keyboardShortcut(.upArrow).disabled(!store.canGoUp)
          Divider()
          Button(tr("Quick Look", "快速查看")) { store.toggleQuickLook() }.disabled(!store.canQuickLook)
          Button(tr("Show in Finder", "在 Finder 中显示")) { store.reveal() }.keyboardShortcut(
            "r", modifiers: [.command, .shift]
          ).disabled(store.selected == nil)
        }
        CommandMenu(tr("Clean Up", "清理")) {
          Button(tr("Move to Trash", "移入废纸篓")) { store.remove(permanent: false) }.keyboardShortcut(
            .delete
          ).disabled(!store.canDelete)
          Button(tr("Delete Permanently…", "永久删除…")) { store.remove(permanent: true) }
            .keyboardShortcut(.delete, modifiers: [.command, .option]).disabled(!store.canDelete)
          Divider()
          Button(tr("Empty Trash…", "清空废纸篓…")) { store.emptyTrash() }.keyboardShortcut(
            .delete, modifiers: [.command, .shift]
          ).disabled(store.operation)
        }
        CommandGroup(after: .toolbar) {
          Toggle(tr("Show File List", "显示文件列表"), isOn: $store.listVisible).keyboardShortcut(
            "l", modifiers: [.command, .option]).disabled(store.isSearching)
          Toggle(tr("Show Inspector", "显示检查器"), isOn: $store.inspectorVisible).keyboardShortcut("i")
          Toggle(tr("Color by File Age", "按修改时间着色"), isOn: Binding(
            get: { store.colorByAge }, set: store.setColorByAge))
        }
        CommandGroup(replacing: .help) {
          Toggle(tr("Show Rendering Diagnostics", "显示渲染诊断"), isOn: $store.showRenderStatus)
          Button(tr("Export Rendering Diagnostics…", "导出渲染诊断…")) {
            store.exportDiagnostics?()
          }.disabled(!store.showRenderStatus || store.root == nil || store.handle == nil)
          Button(tr("Scan and Cleanup Permissions…", "扫描与清理权限…")) { store.openAccessSetup() }
          Button(tr("Project on GitHub", "GitHub 项目")) {
            NSWorkspace.shared.open(
              URL(string: "https://github.com/haikuotiankong114514/tessera/tree/macos")!)
          }
        }
      }
    Settings {
      VStack(alignment: .leading, spacing: 16) {
        Text("Tessera for Mac").font(.title2)
        Text(
          tr(
            "Performance-first disk analysis. Files and scan results stay on your Mac.",
            "性能优先的磁盘分析工具。文件与扫描结果保留在本机。"))
        Form {
          Picker(tr("Size", "大小"), selection: Binding(get: { store.logical }, set: store.setLogical)) {
            Text(tr("Allocated", "已分配空间")).tag(false)
            Text(tr("Logical", "逻辑大小")).tag(true)
          }
          ColorModePicker(store: store)
          Picker(tr("Sort by", "排序"), selection: Binding(get: { store.listSort }, set: store.setListSort)) {
            ForEach(ListSort.allCases, id: \.self) { Text($0.label).tag($0) }
          }
          Toggle(tr("Show File List", "显示文件列表"), isOn: $store.listVisible)
          Toggle(tr("Show Inspector", "显示检查器"), isOn: $store.inspectorVisible)
        }
        Text(tr("View settings are saved automatically. Search text and selections are never saved.",
                "自动记住视图设置，不保存搜索词和选区。")).font(.caption).foregroundStyle(.secondary)
        Button(tr("Restore View Defaults", "恢复默认视图设置")) { store.resetBrowserPreferences() }
        Button(tr("Check for Updates…", "检查更新…")) {
          NSWorkspace.shared.open(
            URL(string: "https://github.com/haikuotiankong114514/tessera/releases")!)
        }
      }.padding(24).frame(width: 420)
    }
  }
}
@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
  weak var store: Store?
  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
  func application(_ sender: NSApplication, openFiles filenames: [String]) {
    if let path = filenames.first { store?.start(URL(fileURLWithPath: path)) }
    sender.reply(toOpenOrPrint: .success)
  }
  func applicationWillTerminate(_ notification: Notification) { store?.close() }
}
// Capture the path used to build a menu. Live updates can change the
// directory or the open group while its entries are still on screen.
@MainActor private struct MapBreadcrumbs: View {
  let store: Store
  let folders: [Nav.Crumb]
  let layers: [Store.MapLayer]
  let generation: UInt32
  let view: UInt32
  let token: UInt32
  let rootName: String

  init(_ store: Store) {
    self.store = store
    folders = store.crumbs
    layers = store.mapLayers
    generation = store.generation
    view = store.view
    token = store.mapLevel
    let name = store.root?.lastPathComponent ?? ""
    rootName = name.isEmpty ? "/" : name
  }

  private func step(_ index: Int) -> some View {
    let folder = index < folders.count ? folders[index] : nil
    let depth = index - folders.count + 1
    let name = folder.map { $0.id == 0 ? rootName : $0.name } ?? layers[depth - 1].title
    return Button {
      guard store.generation == generation, store.view == view, store.mapLevel == token else { return }
      if let folder { store.navigate(folder.id) }
      else { store.leaveMapLayers(to: depth) }
    } label: {
      if folder == nil {
        Label(name, systemImage: "square.grid.2x2")
      } else {
        Text(name)
      }
    }.lineLimit(1).help(name)
  }

  var body: some View {
    let count = folders.count + layers.count
    let start = max(0, count - 3)
    HStack(spacing: 6) {
      if start > 0 {
        Menu {
          ForEach((0..<start).reversed(), id: \.self) { step($0) }
        } label: {
          Image(systemName: "ellipsis")
        }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
          .accessibilityLabel(tr("Earlier folders and levels", "上级文件夹和树图层级"))
      }
      ForEach(start..<count, id: \.self) { i in
        if i > 0 {
          Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
        }
        step(i).buttonStyle(.plain).layoutPriority(i == count - 1 ? 1 : 0)
      }
    }
  }
}

private struct ColorModePicker: View {
  @ObservedObject var store: Store
  var body: some View {
    Picker(tr("Color by", "着色方式"),
           selection: Binding(get: { store.colorByAge }, set: store.setColorByAge)) {
      Text(tr("File Type", "文件类型")).tag(false)
      Text(tr("File Age", "修改时间")).tag(true)
    }
  }
}

private struct SearchBar: View {
  @ObservedObject var store: Store
  @FocusState private var focused: Bool

  var body: some View {
    HStack(spacing: 10) {
      HStack(spacing: 5) {
        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
        TextField(tr("Search entire scan", "搜索全部扫描结果"), text: Binding(
          get: { store.searchText }, set: { store.setSearchText($0) }))
          .textFieldStyle(.plain).focused($focused)
          .onSubmit { store.setSearchText(store.searchText, immediately: true) }
          .onExitCommand {
            if store.searchText.isEmpty { focused = false }
            else { store.setSearchText("") }
          }
          .onChange(of: store.focusSearch) { _, _ in focused = true }
        if !store.searchText.isEmpty {
          Button { store.setSearchText("") } label: {
            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
          }.buttonStyle(.plain).accessibilityLabel(tr("Clear search", "清空搜索"))
        } else {
          Text("⌘F").foregroundStyle(.tertiary).font(.caption)
        }
      }.padding(.horizontal, 8).padding(.vertical, 5)
        .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).stroke(focused ? Color.accentColor : .clear))
      Menu {
        Text(tr("Search examples", "点击试用搜索条件"))
        ForEach([">1GB", ".zip >500MB", ">6mo", ".mov >1GB >1y", ".pdf <7d"], id: \.self) { query in
          Button(query) { store.setSearchText(query, immediately: true); focused = true }
        }
        Divider()
        Text(tr("Use quotes for phrases. 1GB = 1,024 MB. 1mo = 30 days.",
                "短语可加双引号。1GB = 1,024 MB，1mo = 30 天。"))
      } label: {
        Image(systemName: "questionmark.circle")
      }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel(tr("Search examples", "搜索示例"))
      Divider().frame(height: 16)
      ColorModePicker(store: store).pickerStyle(.segmented).labelsHidden().fixedSize()
        .help(tr("Color tiles by file type or time since modification", "按文件类型或距上次修改的时间着色"))
    }.padding(.horizontal, 14).padding(.vertical, 7)
  }
}

private struct RenderReadout: View {
  @ObservedObject var metrics: RenderMetrics

  var body: some View {
    if let stats = metrics.status {
      if let fps = stats.lastWindowFps, fps > 0 {
        Text("\(fps, specifier: "%.1f") FPS").monospacedDigit()
          .help(tr("Most recent full second of continuous animation",
                   "最近一个完整的连续动画秒内测得的帧率"))
      }
      Text(
        "\(stats.gpu ? "WebGL2 · GPU" : "Canvas 2D") · \(stats.frameMs, specifier: "%.1f") ms · \(stats.rects) tiles"
      )
      .monospacedDigit()
    }
  }
}

private struct ListReadout: View {
  @ObservedObject var store: Store
  @ObservedObject var list: ListPresentation

  var body: some View {
    HStack(spacing: 8) {
      if list.failed {
        Button(tr("Retry", "重试")) { store.retryList() }
          .help(store.listProgress)
          .accessibilityLabel(tr("Retry loading files", "重新加载文件列表"))
      }
      if store.selection.isEmpty {
        Text(store.listProgress).foregroundStyle(store.searchError == nil ? Color.secondary : Color.orange)
          .help(store.listProgress)
      } else {
        ViewThatFits(in: .horizontal) {
          HStack(spacing: 8) {
            Text(store.listProgress).foregroundStyle(.secondary)
            Text(store.selectionSnapshot.summary)
          }.fixedSize()
          Text(store.selectionSnapshot.summary)
        }
      }
    }.font(.caption).monospacedDigit().lineLimit(1).layoutPriority(1)
  }
}

private struct ScanReadout: View {
  @ObservedObject var store: Store
  @ObservedObject var progress: ScanProgress

  var body: some View {
    let status = progress.status
    HStack(spacing: 12) {
      if store.isScanning {
        ProgressView().controlSize(.small)
        Text(tr("Scanning", "正在扫描"))
      } else {
        let live = status.error == nil && store.liveUpdatesAvailable
        Image(systemName: live ? "checkmark.circle" : "exclamationmark.circle")
          .foregroundStyle(.secondary)
        if status.error != nil {
          Text(tr("Partial results", "部分结果"))
        } else if live {
          Text(tr("Live", "实时更新"))
        } else {
          Text(tr("Manual refresh", "需手动刷新"))
            .help(tr("Rescan to see file changes.", "请重新扫描以查看文件变更。"))
        }
      }
      if store.showRenderStatus { RenderReadout(metrics: store.renderMetrics) }
      Text(
        "\(status.files.formatted()) \(tr("files","个文件")) · \(status.dirs.formatted()) \(tr("folders","个文件夹"))"
      ).monospacedDigit()
      Spacer()
      Text(sizeText(status.scanned)).monospacedDigit()
      if status.errors > 0 {
        Button("\(status.errors) \(tr("unreadable","项无法读取"))") {
          store.showPermissionHelp()
        }.buttonStyle(.borderless)
      }
    }.font(.caption).padding(.horizontal, 14).padding(.vertical, 8).foregroundStyle(
      .secondary)
  }
}

struct Content: View {
  @ObservedObject var store: Store
  var body: some View {
    NavigationSplitView {
      List {
        Section(tr("Locations", "位置")) {
          Button {
            store.choose()
          } label: {
            Label(tr("Choose Folder…", "选择文件夹…"), systemImage: "folder.badge.plus")
          }.buttonStyle(.plain)
          Button {
            store.start(FileManager.default.homeDirectoryForCurrentUser)
          } label: {
            Label(tr("Home", "个人文件夹"), systemImage: "house")
          }.buttonStyle(.plain)
          if !store.grantedFolders.isEmpty {
            DisclosureGroup {
              ForEach(store.grantedScanLocations) { folder in
                Button { store.start(folder.url) } label: {
                  Label(folder.name, systemImage: "folder")
                }.buttonStyle(.plain).help(folder.url.path)
              }
            } label: {
              Label(tr("Saved Folders", "已保存的文件夹"), systemImage: "folder")
            }
          }
        }
        Section(tr("Disks", "磁盘")) {
          ForEach(store.volumes) { volume in
            Button {
              store.start(volume.url)
            } label: {
              VStack(alignment: .leading, spacing: 5) {
                Label(
                  volume.name,
                  systemImage: volume.url.path == "/" ? "internaldrive" : "externaldrive")
                Text("\(sizeText(UInt64(max(0,volume.free)))) \(tr("available","可用"))").font(
                  .caption
                ).foregroundStyle(.secondary)
              }
            }.buttonStyle(.plain).padding(.vertical, 4)
          }
        }
        if store.root != nil {
          Section(tr("Current Scan", "当前扫描")) {
            Label(
              store.root?.lastPathComponent.isEmpty == false
                ? store.root!.lastPathComponent : tr("Startup Disk", "启动磁盘"),
              systemImage: "chart.pie")
            Text(store.root!.path).font(.caption).foregroundStyle(.secondary).textSelection(
              .enabled)
          }
        }
      }.listStyle(.sidebar).navigationSplitViewColumnWidth(min: 160, ideal: 185, max: 240)
    } detail: {
      VStack(spacing: 0) {
        if store.root == nil {
          VStack(spacing: 18) {
            Image(systemName: "square.grid.3x3.fill").font(.system(size: 58, weight: .light))
              .foregroundStyle(.tint)
            Text(tr("See what fills your Mac.", "看清 Mac 的空间去向。")).font(
              .largeTitle.weight(.semibold))
            Text(
              tr(
                "Scan a disk or folder. Explore its space, then clean up with confidence.",
                "扫描磁盘或文件夹，直观查看占用并整理文件。")
            ).foregroundStyle(.secondary)
            Button(tr("Choose a Folder…", "选择文件夹…")) { store.choose() }.buttonStyle(
              .borderedProminent
            ).controlSize(.large)
            Text(tr("No administrator password required.", "无需管理员密码。")).font(.caption)
              .foregroundStyle(.secondary)
          }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
          SearchBar(store: store)
          Divider()
          HStack(spacing: 6) {
            MapBreadcrumbs(store)
            Spacer()
            if store.showFileList {
              ListReadout(store: store, list: store.list)
            } else if store.selectionSnapshot.hiddenOnMap > 0 {
              Text(store.selectionSnapshot.summary)
                .font(.caption).monospacedDigit().lineLimit(1).layoutPriority(1)
            }
          }.font(.callout).padding(.horizontal, 14).padding(.vertical, 9)
          Divider()
          NativePanels(
            store: store, listVisible: store.showFileList, inspectorVisible: store.inspectorVisible,
            map: Treemap(store: store).accessibilityLabel(
              tr(
                "Disk usage treemap. Use Show File List for accessible navigation.",
                "磁盘占用树图，可打开文件列表进行辅助功能导航。"))
          ).frame(maxWidth: .infinity, maxHeight: .infinity)
          Divider()
          ScanReadout(store: store, progress: store.scanProgress)
        }
        if let notice = store.notice {
          Divider()
          HStack(alignment: .top) {
            Image(systemName: "info.circle")
            Text(notice).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            Button {
              store.notice = nil
            } label: {
              Image(systemName: "xmark")
            }.buttonStyle(.plain)
          }.font(.caption).padding(10).background(.quaternary.opacity(0.4))
        }
      }.navigationTitle("Tessera for Mac")
    }
    .toolbar {
      ToolbarItemGroup(placement: .navigation) {
        Button {
          store.goBack()
        } label: {
          Image(systemName: "chevron.left")
        }.help(tr("Back", "返回")).disabled(!store.canGoBack)
        Button {
          store.goForward()
        } label: {
          Image(systemName: "chevron.right")
        }.help(tr("Forward", "前进")).disabled(!store.canGoForward)
        Button {
          store.goUp()
        } label: {
          Image(systemName: "arrow.up")
        }.help(tr("Up One Level", "上一级")).disabled(!store.canGoUp)
      }
      ToolbarItemGroup {
        Button {
          store.choose()
        } label: {
          Label(tr("Scan Folder", "扫描文件夹"), systemImage: "folder.badge.plus")
        }
        Button {
          store.isScanning ? store.stop() : store.rescan()
        } label: {
          Label(
            store.isScanning ? tr("Stop", "停止") : tr("Rescan", "重新扫描"),
            systemImage: store.isScanning ? "stop.circle" : "arrow.clockwise")
        }.disabled(store.root == nil || store.operation)
      }
      ToolbarItem {
        Picker(
          tr("Size", "大小"),
          selection: Binding(get: { store.logical }, set: { store.setLogical($0) })
        ) {
          Text(tr("Allocated", "已分配空间")).tag(false)
          Text(tr("Logical", "逻辑大小")).tag(true)
        }.pickerStyle(.segmented).frame(width: 190).disabled(store.root == nil)
      }
      ToolbarItemGroup {
        Button {
          store.listVisible.toggle()
        } label: {
          Image(systemName: "list.bullet")
        }.disabled(store.isSearching).help(store.isSearching
          ? tr("Clear search to hide results", "清空搜索后可以隐藏列表") : tr("Toggle File List", "切换文件列表"))
        Button {
          store.inspectorVisible.toggle()
        } label: {
          Image(systemName: "sidebar.right")
        }.help(tr("Toggle Inspector", "切换检查器"))
      }
    }
    .onDrop(of: [UTType.fileURL], isTargeted: nil) { providers in
      guard let provider = providers.first else { return false }
      _ = provider.loadObject(ofClass: URL.self) { url, _ in
        guard let url else { return }
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &directory),
          directory.boolValue
        else { return }
        DispatchQueue.main.async { store.start(url) }
      }
      return true
    }
  }
}
private struct InspectorLegend: View {
  @ObservedObject var legend: MapLegend
  let colorByAge: Bool
  let select: (Int) -> Void
  @Environment(\.colorScheme) private var scheme

  // The five default age bands and file categories use the renderer's
  // tones in app/src/lib/theme.ts for both appearances.
  private func swatch(_ index: Int) -> Color {
    let colors: [Int]
    switch (colorByAge, scheme) {
    case (true, .dark): colors = [0x872c2e, 0x7a2d57, 0x633571, 0x463e7a, 0x0d4774]
    case (true, _): colors = [0xe99e9f, 0xde9fc1, 0xcca6d7, 0xb3addf, 0x85b4da]
    case (false, .dark):
      colors = [0x605f8b, 0x5c4778, 0x0d667a, 0x910d5f, 0x833c17, 0x3b4c97,
                0x0f595c, 0x385910, 0x78640d, 0x432862, 0x545151, 0x4a5457]
    default:
      colors = [0xc9c8ec, 0xc5b5dd, 0x85cedf, 0xf285c8, 0xe6ab8c, 0xabb8f6,
                0x86c3c5, 0xa8c387, 0xddcc85, 0xb19bca, 0xbfbdbc, 0xb7bfc1]
    }
    guard colors.indices.contains(index) else { return .secondary }
    let rgb = colors[index]
    return Color(red: Double(rgb >> 16) / 255, green: Double((rgb >> 8) & 255) / 255,
                 blue: Double(rgb & 255) / 255)
  }
  var body: some View {
    if !legend.totals.isEmpty {
      Divider()
      Text(colorByAge ? tr("Time Since Modified", "距上次修改") : tr("File Types", "文件类型"))
        .font(.headline)
      ForEach(legend.totals) { category in
        Button {
          select(category.id)
        } label: {
          HStack {
            Circle().fill(swatch(category.id)).frame(width: 12, height: 12)
              .overlay(Circle().stroke(.secondary.opacity(0.5)))
            Text(colorByAge ? category.ageLabel : category.label)
            if legend.filter == category.id { Image(systemName: "checkmark") }
            Spacer()
            Text(sizeText(category.bytes)).monospacedDigit().foregroundStyle(.secondary)
          }
        }.buttonStyle(.plain).font(.caption)
          .accessibilityAddTraits(legend.filter == category.id ? .isSelected : [])
      }
      if colorByAge {
        Text(tr("Approximate ages. Folder colors use a size-weighted average.",
                "时间为估算值。文件夹颜色按文件大小加权平均。"))
          .font(.caption).foregroundStyle(.secondary)
      }
    }
  }
}

struct Inspector: View {
  @ObservedObject var store: Store
  @ObservedObject var progress: ScanProgress
  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 16) {
        if let entry = store.selected {
          Image(systemName: entry.dir ? "folder.fill" : "doc.fill").font(.system(size: 34))
            .foregroundStyle(.tint)
          Text(
            store.selection.count > 1
              ? "\(store.selection.count) \(tr("items selected","项已选择"))" : entry.name
          ).font(.headline).textSelection(.enabled)
          Text(entry.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
          Divider()
          row(tr("Allocated", "已分配空间"), sizeText(entry.disk))
          row(tr("Logical", "逻辑大小"), sizeText(entry.logical))
          if entry.dir {
            row(tr("Files", "文件"), entry.files.formatted())
            row(tr("Folders", "文件夹"), entry.dirs.formatted())
          }
          if let modified = entry.modified {
            row(
              tr("Modified", "修改时间"),
              Date(timeIntervalSince1970: Double(modified) / 1000).formatted(
                date: .abbreviated, time: .shortened))
          }
          if entry.flags & 32 != 0 {
            Label(tr("Cloud placeholder", "云端占位文件"), systemImage: "icloud").font(.caption)
          }
          if entry.flags & 8 != 0 {
            Label(tr("Hard link, counted elsewhere", "硬链接，已在其他位置计入"), systemImage: "link").font(
              .caption)
          }
          if let lock = entry.lockReason {
            Text(reasonText(lock)).font(.caption).foregroundStyle(.secondary)
          }
          Button(tr("Show in Finder", "在 Finder 中显示")) { store.reveal() }
          Button(tr("Quick Look", "快速查看")) { store.toggleQuickLook() }
            .disabled(!store.canQuickLook).help(tr("Press Space to preview", "按空格键预览"))
          Button(tr("Move to Trash", "移入废纸篓")) { store.remove(permanent: false) }.disabled(
            !store.canDelete || entry.lockReason != nil)
        } else {
          Text(tr("Disk Overview", "磁盘概览")).font(.headline)
          if store.root != nil {
            row(tr("Scanned files", "已统计文件"), sizeText(progress.status.scanned))
            row(tr("Volume capacity", "卷容量"), sizeText(progress.status.capacity))
            row(tr("Volume available", "卷可用空间"), sizeText(progress.status.free))
            Divider()
            Text(
              tr(
                "APFS clones, shared space, snapshots and unreadable folders can make file totals differ from volume usage. Moving items to Trash does not reclaim their space immediately.",
                "APFS 克隆、共享空间、快照与无权限目录会使文件统计不同于卷占用。移入废纸篓不会立即释放对应空间。")
            ).font(.caption).foregroundStyle(.secondary)
          }
          Text(tr("Select a tile to inspect its size and location.", "选择图块可查看大小和文件位置。")).font(
            .callout
          ).foregroundStyle(.secondary)
        }
        InspectorLegend(legend: store.legend, colorByAge: store.colorByAge, select: store.setCategory)
      }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
    }.background(.background)
  }
  func row(_ title: String, _ value: String) -> some View {
    VStack(alignment: .leading, spacing: 3) {
      Text(title).font(.caption).foregroundStyle(.secondary)
      Text(value).font(.callout.monospacedDigit()).textSelection(.enabled)
    }
  }
}

struct AccessSetup: View {
  @ObservedObject var store: Store

  private var finderStatus: String {
    if store.skipFinderAccess { return tr("Skipped", "已跳过") }
    switch store.finderAccess {
    case .unchecked: return tr("Pending", "待检查")
    case .needsConsent: return tr("Not authorized", "未授权")
    case .allowed: return tr("Authorized", "已授权")
    case .denied: return tr("Denied", "已拒绝")
    case .unavailable: return tr("Unavailable", "暂不可用")
    }
  }

  private func folderStatus(_ status: FolderAccessStatus) -> String {
    switch status {
    case .unchecked: return tr("Not checked", "未检查")
    case .requesting: return tr("Waiting for macOS", "等待系统确认")
    case .allowed: return tr("Authorized", "已允许")
    case .denied: return tr("Denied", "已拒绝")
    case .unavailable: return tr("Unavailable", "暂不可用")
    }
  }

  private func folderRequests(_ locations: [ScanPermissionLocation]) -> some View {
    let pending = locations.filter { store.folderAccessStatus($0.url) != .allowed }
    let approved = store.accessScope == .fullDisk
      ? locations.count - pending.count
      : store.grantedFolders.filter { store.folderAccessStatus($0) == .allowed }.count
    return VStack(alignment: .leading, spacing: 10) {
      if let current = pending.first(where: { store.folderAccessStatus($0.url) == .requesting }) {
        Text(tr("Waiting for macOS to confirm \(current.name).",
          "等待 macOS 确认「\(current.name)」的访问权限。"))
          .font(.callout).foregroundStyle(.secondary)
          .accessibilityAddTraits(.updatesFrequently)
      }
      HStack(spacing: 12) {
        if !pending.isEmpty {
          Button(tr("Request Access in Order…", "依次请求访问…")) {
            store.requestFolderAccess(pending.map(\.url))
          }
        }
        Button(tr("Add Other Folders…", "添加其他文件夹…")) { store.selectAccessibleFolders() }
          .buttonStyle(.link)
      }
      if !locations.isEmpty {
        DisclosureGroup {
          ScrollView {
            VStack(spacing: 0) {
              ForEach(locations) { location in
                let status = store.folderAccessStatus(location.url)
                HStack(spacing: 10) {
                  Label(location.name, systemImage: "folder")
                    .lineLimit(1).labelStyle(.titleAndIcon)
                  Spacer()
                  Text(folderStatus(status)).foregroundStyle(.secondary)
                  if status != .allowed {
                    Button(tr("Request", "请求")) { store.requestFolderAccess([location.url]) }
                      .buttonStyle(.link)
                      .accessibilityLabel(tr("Request access to \(location.name)", "请求访问\(location.name)"))
                  }
                }
                .frame(minHeight: 28)
                Divider()
              }
            }.padding(.trailing, 8)
          }.frame(height: min(CGFloat(locations.count) * 29, 180)).padding(.top, 5)
          if pending.contains(where: { store.folderAccessStatus($0.url) == .denied }) {
            Button(tr("Open Files and Folders Settings", "打开文件与文件夹设置")) {
              store.openPrivacySettings("Privacy_FilesAndFolders")
            }.buttonStyle(.link).padding(.top, 6)
          }
        } label: {
          HStack {
            Text(store.accessScope == .fullDisk
              ? tr("Mounted Volumes", "已挂载的卷") : tr("Folder Permissions", "文件夹权限明细"))
            Spacer()
            Text(approved > 0 ? tr("\(approved) locations allowed", "已允许 \(approved) 个位置")
              : tr("\(locations.count) locations", "\(locations.count) 个位置"))
              .font(.caption).monospacedDigit().foregroundStyle(.secondary)
          }
        }.font(.callout).id(store.accessScope)
      }
    }
  }

  private var fullDiskSetup: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Label(tr("Full Disk Access", "完全磁盘访问权限"), systemImage: "internaldrive")
          .font(.headline)
        Spacer()
        Text(store.fullDiskAccess == true ? tr("Verified", "已确认") : tr("Unverified", "待确认"))
          .font(.callout).foregroundStyle(.secondary)
      }
      if store.fullDiskAccess != true {
        Text(tr(
          "In Privacy & Security → Full Disk Access, click +. Press ⇧⌘G, paste the copied folder path, and select Tessera for Mac. Turn on access, then return here.",
          "在「隐私与安全 → 完全磁盘访问权限」中点「＋」。按 ⇧⌘G，粘贴已复制的目录路径，再选择 Tessera for Mac 并打开权限开关。"))
          .font(.callout).foregroundStyle(.secondary)
      }
      HStack(spacing: 12) {
        Button(tr("Open Settings and Copy App Location", "打开设置并复制应用位置")) {
          store.openFullDiskAccessSettings()
        }
        Button(tr("Check Again", "重新检查")) { store.refreshAccessSetup() }
          .buttonStyle(.link)
      }
    }
  }

  private var scanSetup: some View {
    let locations = store.scanPermissionLocations
    return GroupBox {
      VStack(alignment: .leading, spacing: 12) {
        Picker(tr("Scan Scope", "扫描范围"), selection: $store.accessScope) {
          Text(tr("Whole Disk", "扫描整盘")).tag(ScanAccessScope.fullDisk)
          Text(tr("Selected Folders", "所选文件夹")).tag(ScanAccessScope.folders)
        }.pickerStyle(.segmented).labelsHidden()

        if store.accessScope == .fullDisk {
          fullDiskSetup
          if !locations.isEmpty || (store.fullDiskAccess == true && !store.scanAccessReady) {
            Divider()
            folderRequests(locations)
          }
        } else {
          Text(tr("macOS asks for each protected location in turn.", "macOS 会逐项询问受保护位置的访问权限。"))
            .font(.callout).foregroundStyle(.secondary)
          folderRequests(locations)
        }
        if store.pendingScan != nil && !store.scanAccessReady {
          Text(tr("Allow the requested location to start scanning.", "请先允许访问待扫描的位置。"))
            .font(.callout).foregroundStyle(.secondary)
        }
      }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
    }
  }

  private var finderSetup: some View {
    GroupBox {
      VStack(alignment: .leading, spacing: 8) {
        HStack {
          Label(tr("Empty Trash", "清空废纸篓"), systemImage: "trash").font(.headline)
          Spacer()
          Text(finderStatus).font(.callout).foregroundStyle(.secondary)
        }
        Text(tr("Emptying Trash uses Finder automation.", "清空废纸篓需要 Finder 自动化权限。"))
          .font(.callout).foregroundStyle(.secondary)
        HStack(spacing: 12) {
          if store.finderAccess == .denied {
            Button(tr("Open Automation Settings", "打开自动化设置")) {
              store.openPrivacySettings("Privacy_Automation")
            }.buttonStyle(.link)
          }
          if store.finderAccess != .allowed || store.skipFinderAccess {
            Button(tr("Authorize Finder…", "授权 Finder…")) { store.requestFinderAccess() }
          }
          if store.finderAccess != .allowed && !store.skipFinderAccess {
            Button(tr("Skip Empty Trash", "暂不启用")) { store.omitFinderAccess() }
              .buttonStyle(.link)
          }
        }
      }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text(tr("Scan and Cleanup Permissions", "扫描与清理权限"))
        .font(.title2.weight(.semibold))
      if let location = store.pendingScan {
        HStack {
          let name = location.lastPathComponent
          Text(tr("Waiting to scan \(name)", "待扫描：\(name)"))
            .lineLimit(1).foregroundStyle(.secondary).help(location.path)
          Spacer()
          if store.folderAccessStatus(location).failed {
            Button(tr("Retry", "重试")) { store.requestFolderAccess([location]) }
              .disabled(store.accessSetupBusy)
          }
          Button(tr("Cancel This Scan", "取消这次扫描")) { store.cancelPendingScan() }
            .buttonStyle(.link).disabled(store.accessSetupBusy)
        }
      }
      scanSetup.disabled(store.accessSetupBusy)
      finderSetup.disabled(store.accessSetupBusy)
      if let notice = store.accessSetupNotice {
        Text(notice).font(.callout).foregroundStyle(.secondary)
      }
      HStack {
        if store.accessSetupBusy { ProgressView().controlSize(.small) }
        Spacer()
        if store.canCancelAccessSetup {
          Button(tr("Cancel", "取消")) { store.cancelAccessSetup() }.keyboardShortcut(.cancelAction)
        }
        Button(store.pendingScan == nil ? tr("Finish Setup", "完成设置")
          : tr("Finish and Scan", "完成并扫描")) { store.finishAccessSetup() }
          .buttonStyle(.borderedProminent).disabled(!store.canFinishAccessSetup)
      }
    }
    .padding(24)
    .frame(width: 520)
    .interactiveDismissDisabled()
    .onAppear { store.refreshAccessSetup() }
    .onChange(of: store.accessScope) { _, _ in store.refreshAccessSetup() }
  }
}
