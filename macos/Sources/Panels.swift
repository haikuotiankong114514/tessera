import AppKit
import SwiftUI

/// Keep the native map pane alive while adding and removing its neighbors.
struct NativePanels<Map: View>: NSViewControllerRepresentable {
  let store: Store
  let listVisible: Bool
  let inspectorVisible: Bool
  let map: Map

  @MainActor final class Coordinator: NSObject {
    var files: NSSplitViewItem?
    var details: NSSplitViewItem?
    let browser: BrowserPreferences
    var changingPanes = false

    init(_ browser: BrowserPreferences) { self.browser = browser }

    @objc func didResize(_ notification: Notification) {
      guard !changingPanes else { return }
      if let width = files?.viewController.view.bounds.width, width >= 210 {
        browser.filesWidth = width
      }
      if let width = details?.viewController.view.bounds.width, width >= 210 {
        browser.detailsWidth = width
      }
    }
  }

  func makeCoordinator() -> Coordinator { Coordinator(store.browser) }

  func makeNSViewController(context: Context) -> NSSplitViewController {
    let split = NSSplitViewController()
    split.splitView.isVertical = true
    split.splitView.dividerStyle = .thin
    let host = NSHostingController(rootView: map)
    host.sizingOptions = []
    let center = NSSplitViewItem(viewController: host)
    center.minimumThickness = 280
    split.addSplitViewItem(center)
    NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.didResize(_:)),
      name: NSSplitView.didResizeSubviewsNotification, object: split.splitView)
    return split
  }

  private func panel<V: View>(_ view: V, width: CGFloat, maximum: CGFloat) -> NSSplitViewItem {
    let host = NSHostingController(rootView: view)
    host.sizingOptions = []
    host.view.setFrameSize(NSSize(width: width, height: 1))
    let item = NSSplitViewItem(viewController: host)
    item.minimumThickness = 210
    item.maximumThickness = maximum
    // Let the center absorb window resizing without blocking divider drags.
    item.holdingPriority = .init(251)
    return item
  }

  func updateNSViewController(_ split: NSSplitViewController, context: Context) {
    let c = context.coordinator
    c.changingPanes = true
    defer { c.changingPanes = false }
    if !listVisible, let item = c.files {
      split.removeSplitViewItem(item)
      c.files = nil
    }
    if !inspectorVisible, let item = c.details {
      split.removeSplitViewItem(item)
      c.details = nil
    }
    if listVisible, c.files == nil {
      let item = panel(FileList(store: store), width: c.browser.filesWidth, maximum: 380)
      split.insertSplitViewItem(item, at: 0)
      c.files = item
    }
    if inspectorVisible, c.details == nil {
      let item = panel(Inspector(store: store, progress: store.scanProgress), width: c.browser.detailsWidth, maximum: 300)
      split.addSplitViewItem(item)
      c.details = item
    }
  }
}
