import AppKit
import SwiftUI

/// Keep the native map pane alive while adding and removing its neighbors.
struct NativePanels<Map: View>: NSViewControllerRepresentable {
  let store: Store
  let listVisible: Bool
  let inspectorVisible: Bool
  let map: Map

  @MainActor final class Coordinator {
    var files: NSSplitViewItem?
    var details: NSSplitViewItem?
    var filesWidth: CGFloat = 210
    var detailsWidth: CGFloat = 210
  }

  func makeCoordinator() -> Coordinator { Coordinator() }

  func makeNSViewController(context: Context) -> NSSplitViewController {
    let split = NSSplitViewController()
    split.splitView.isVertical = true
    split.splitView.dividerStyle = .thin
    let host = NSHostingController(rootView: map)
    host.sizingOptions = []
    let center = NSSplitViewItem(viewController: host)
    center.minimumThickness = 280
    split.addSplitViewItem(center)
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
    if !listVisible, let item = c.files {
      c.filesWidth = item.viewController.view.bounds.width
      split.removeSplitViewItem(item)
      c.files = nil
    }
    if !inspectorVisible, let item = c.details {
      c.detailsWidth = item.viewController.view.bounds.width
      split.removeSplitViewItem(item)
      c.details = nil
    }
    if listVisible, c.files == nil {
      let item = panel(FileList(store: store), width: c.filesWidth, maximum: 380)
      split.insertSplitViewItem(item, at: 0)
      c.files = item
    }
    if inspectorVisible, c.details == nil {
      let item = panel(Inspector(store: store), width: c.detailsWidth, maximum: 300)
      split.addSplitViewItem(item)
      c.details = item
    }
  }
}
