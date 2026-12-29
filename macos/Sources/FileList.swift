import AppKit
import SwiftUI

// Observe input, not bounds changes. Restoring a page, relayout and
// scrollRowToVisible must never start another request on their own.
private final class FileScrollView: NSScrollView {
  override func scrollWheel(with event: NSEvent) {
    super.scrollWheel(with: event)
    guard let table = documentView as? NSTableView else { return }
    (table.delegate as? FileList.Coordinator)?.scrolled(
      table, deltaY: event.scrollingDeltaY, phase: event.phase, momentum: event.momentumPhase)
  }
}

private final class FileTable: NSTableView {
  override func keyDown(with event: NSEvent) {
    let oldTop = visibleRect.minY
    let oldRow = selectedRow
    super.keyDown(with: event)
    // Down Arrow, Page Down and End. Leave system shortcuts to AppKit.
    guard [125, 121, 119].contains(event.keyCode),
      event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
      visibleRect.minY > oldTop || selectedRow > oldRow else { return }
    (delegate as? FileList.Coordinator)?.approachedEnd(self)
  }
}

/// AppKit asks for visible rows only. Keep the ID snapshot used to render
/// those rows until the next update, including during a live reorder.
struct FileList: NSViewRepresentable {
  @ObservedObject var store: Store

  func makeCoordinator() -> Coordinator { Coordinator(store) }

  func makeNSView(context: Context) -> NSScrollView {
    let scroll = FileScrollView()
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    let table = FileTable(frame: scroll.contentView.bounds)
    table.headerView = nil
    table.rowHeight = 24
    table.allowsMultipleSelection = true
    table.allowsColumnReordering = false
    table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
    let column = NSTableColumn(identifier: .init("files"))
    column.title = tr("Files", "文件")
    table.addTableColumn(column)
    table.delegate = context.coordinator
    table.dataSource = context.coordinator
    table.target = context.coordinator
    table.doubleAction = #selector(Coordinator.openFolder(_:))
    table.setAccessibilityLabel(tr("File List", "文件列表"))
    scroll.documentView = table
    return scroll
  }

  func updateNSView(_ scroll: NSScrollView, context: Context) {
    guard let table = scroll.documentView as? NSTableView else { return }
    context.coordinator.update(table)
  }

  static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
    guard let table = scroll.documentView as? NSTableView else { return }
    table.delegate = nil
    table.dataSource = nil
    table.target = nil
    coordinator.detach()
  }

  @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let store: Store
    private var rows = [ListEntry]()
    private var logical = false
    private var more = false
    private var updating = false
    private var wheelMayAppend = false
    private var selection = Set<UInt32>()
    private weak var moreButton: NSButton?
    private var view: UInt32?
    private var generation: UInt32?

    init(_ store: Store) { self.store = store }

    func detach() {
      wheelMayAppend = false
      moreButton?.target = nil
      moreButton = nil
      generation = nil
    }

    private var current: Bool {
      store.listVisible && view == store.view && generation == store.generation
    }

    func update(_ table: NSTableView) {
      updating = true
      defer { updating = false }
      let hasMore = store.listHasMore && !store.isScanning
      let moved = view != store.view || generation != store.generation
      if moved || logical != store.logical || !store.listVisible { wheelMayAppend = false }
      let changed = moved || logical != store.logical || more != hasMore || rows != store.entries
      if changed {
        let oldCount = rows.count
        let appended = !moved && logical == store.logical && more
          && store.entries.count > oldCount && store.entries.starts(with: rows)
        moreButton?.target = nil
        moreButton = nil
        rows = store.entries
        logical = store.logical
        more = hasMore
        view = store.view
        generation = store.generation
        if appended {
          // Only the former Load More row changed in the existing range.
          table.noteNumberOfRowsChanged()
          table.reloadData(forRowIndexes: IndexSet(integer: oldCount), columnIndexes: [0])
        } else {
          table.reloadData()
        }
        if moved || rows.count < oldCount, let scroll = table.enclosingScrollView {
          // Finish resizing before scrolling. AppKit can otherwise preserve
          // the old bottom offset as a negative origin in a shorter folder.
          scroll.layoutSubtreeIfNeeded()
          let clip = scroll.contentView
          let origin = moved ? NSPoint.zero : clip.constrainBoundsRect(clip.bounds).origin
          clip.scroll(to: origin)
          scroll.reflectScrolledClipView(clip)
        }
      }
      moreButton?.isEnabled = !store.listLoading
      if changed || selection != store.selection {
        syncSelection(table)
      }
    }

    private func syncSelection(_ table: NSTableView) {
      selection = store.selection
      let indices = selection.isEmpty ? IndexSet() :
        IndexSet(rows.indices.filter { selection.contains(rows[$0].id) })
      if table.selectedRowIndexes != indices {
        table.selectRowIndexes(indices, byExtendingSelection: false)
      }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count + (more ? 1 : 0) }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
      rows.indices.contains(row)
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
      guard !updating, current, let table = notification.object as? NSTableView else { return }
      let indices = table.selectedRowIndexes
      if let last = indices.last, !rows.indices.contains(last) {
        // Programmatic selection can bypass shouldSelectRow.
        updating = true
        syncSelection(table)
        updating = false
        return
      }
      store.select(indices.map { rows[$0].id })
      // Share storage so an unrelated update need not compare every ID.
      selection = store.selection
    }

    @objc func openFolder(_ table: NSTableView) {
      let row = table.clickedRow
      guard current, rows.indices.contains(row), rows[row].dir else { return }
      store.navigate(rows[row].id)
    }

    // A touch gesture may end before its momentum starts. Keep its allowance
    // through that transition, but never rearm it on an inertial event.
    func scrolled(_ table: NSTableView, deltaY: CGFloat, phase: NSEvent.Phase, momentum: NSEvent.Phase) {
      let discrete = phase.isEmpty && momentum.isEmpty
      if phase.contains(.cancelled) || momentum.contains(.cancelled) || momentum.contains(.ended) {
        wheelMayAppend = false
        return
      }
      if discrete || phase.contains(.began) { wheelMayAppend = true }
      defer { if discrete { wheelMayAppend = false } }
      guard wheelMayAppend, deltaY < 0,
        discrete || phase.contains(.began) || phase.contains(.changed)
          || momentum.contains(.began) || momentum.contains(.changed) else { return }
      approachedEnd(table)
    }

    func approachedEnd(_ table: NSTableView) {
      guard current, more, !updating, !rows.isEmpty else { return }
      let visible = table.rows(in: table.visibleRect.intersection(table.bounds))
      guard visible.length > 0, NSMaxRange(visible) >= rows.count - 8 else { return }
      appendPage()
    }

    @objc private func loadMore(_ sender: NSButton) {
      guard sender === moreButton else { return }
      appendPage()
    }

    private func appendPage() {
      wheelMayAppend = false
      guard current, more, !updating, !store.listLoading, !store.isScanning,
        logical == store.logical, rows == store.entries else { return }
      store.loadList(reset: false)
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
      guard rows.indices.contains(row) else {
        guard more, row == rows.count else { return nil }
        let button = NSButton(
          title: tr("Load More", "加载更多"), target: self, action: #selector(loadMore(_:)))
        button.isBordered = false
        button.isEnabled = !store.listLoading
        moreButton = button
        return button
      }
      let cell = tableView.makeView(withIdentifier: FileCell.reuseID, owner: nil) as? FileCell
        ?? FileCell()
      cell.configure(rows[row], logical: logical)
      return cell
    }
  }
}

/// Draw a shared symbol directly to avoid initializing NSImageView on the
/// first row. Preserve its separate image role and localized description.
private final class FileIcon: NSView {
  var image: NSImage? {
    didSet {
      setAccessibilityLabel(image?.accessibilityDescription)
      needsDisplay = true
    }
  }

  override init(frame: NSRect) {
    super.init(frame: frame)
    setAccessibilityElement(true)
    setAccessibilityRole(.image)
  }

  required init?(coder: NSCoder) { fatalError("FileIcon is created programmatically") }

  override func draw(_ dirtyRect: NSRect) {
    guard let image, image.size.width > 0, image.size.height > 0 else { return }
    let factor = min(bounds.width / image.size.width, bounds.height / image.size.height)
    let w = image.size.width * factor, h = image.size.height * factor
    let rect = NSRect(x: bounds.midX - w / 2, y: bounds.midY - h / 2, width: w, height: h)
    image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1,
               respectFlipped: true, hints: nil)
  }
}

private final class FileCell: NSTableCellView {
  static let reuseID = NSUserInterfaceItemIdentifier("file")
  private static let folderImage = NSImage(
    systemSymbolName: "folder", accessibilityDescription: tr("Folder", "文件夹"))?
    .withSymbolConfiguration(.init(paletteColors: [.controlAccentColor]))
  private static let fileImage = NSImage(
    systemSymbolName: "doc", accessibilityDescription: tr("File", "文件"))?
    .withSymbolConfiguration(.init(paletteColors: [.secondaryLabelColor]))
  private static let formatter = ByteCountFormatter()
  private let icon = FileIcon(frame: .zero)
  private let name = NSTextField(labelWithString: "")
  private let size = NSTextField(labelWithString: "")

  init() {
    super.init(frame: .zero)
    identifier = Self.reuseID
    textField = name
    name.lineBreakMode = .byTruncatingTail
    size.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
    size.textColor = .secondaryLabelColor
    for view in [icon, name, size] { addSubview(view) }
  }

  required init?(coder: NSCoder) { fatalError("FileCell is created programmatically") }

  func configure(_ entry: ListEntry, logical: Bool) {
    icon.image = entry.dir ? Self.folderImage : Self.fileImage
    name.stringValue = entry.name
    size.stringValue = Self.formatter.string(
      fromByteCount: Int64(clamping: logical ? entry.logical : entry.disk))
    needsLayout = true
  }

  override func layout() {
    super.layout()
    let width = size.intrinsicContentSize.width
    icon.frame = NSRect(x: 4, y: bounds.midY - 8, width: 16, height: 16)
    size.frame = NSRect(x: bounds.width - width - 4, y: bounds.midY - 8, width: width, height: 16)
    name.frame = NSRect(x: 25, y: bounds.midY - 9, width: max(0, size.frame.minX - 30), height: 18)
  }
}
