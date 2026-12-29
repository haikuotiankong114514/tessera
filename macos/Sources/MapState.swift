import Foundation

/// Compare the exact renderer inputs before building a WebKit message. In
/// particular, unrelated list or inspector changes can share the selection's
/// copy-on-write storage without sorting or serializing it again.
struct MapState: Equatable {
  var generation: UInt32
  var view: UInt32
  var logical: Bool
  var scanning: Bool
  var ready: Bool
  var rev: UInt32
  var scheme: String
  var accent: String
  var selection: Set<UInt32>
  var reduced: Bool
  var lang: String
  var active: Bool
  var showStats: Bool
  var filter: Int?
  // A group and its parent have the same folder ID. Use a navigation
  // serial, not the depth, to distinguish siblings and revisited levels.
  var level: UInt32 = 0
  var inLevel = false
  var colorByAge = false
  // Matches the UInt32 search ID in the binary layout header. The query
  // itself and matching paths stay in the native process.
  var searchID: UInt32 = 0

  static func matches(
    _ body: [String: Any], generation: UInt32, view: UInt32, logical: Bool, level: UInt32 = 0,
    searchID: UInt32 = 0
  )
    -> Bool
  {
    body["generation"] as? UInt32 == generation && body["view"] as? UInt32 == view
      && body["logical"] as? Bool == logical
      && (body["level"] == nil ? level == 0 : body["level"] as? UInt32 == level)
      && (body["searchID"] == nil ? searchID == 0 : body["searchID"] as? UInt32 == searchID)
  }

  fileprivate func payload(orderedSelection: [UInt32]) -> [String: Any] {
    var props: [String: Any] = [
      "generation": generation, "view": view, "logical": logical, "scanning": scanning,
      "ready": ready, "rev": rev, "scheme": scheme, "accent": accent,
      "selection": orderedSelection, "reduced": reduced, "lang": lang,
      "active": active, "showStats": showStats,
    ]
    if let filter { props["filter"] = filter }
    if level != 0 { props["level"] = level }
    if inLevel { props["inLevel"] = true }
    if colorByAge { props["colorByAge"] = true }
    if searchID != 0 { props["searchID"] = searchID }
    return props
  }
}

/// Only the visible real children of this folder cross the bridge on entry.
/// The accumulated set stays in the native store, including during resizes.
struct MapGroup {
  let ids: [UInt32]
  let count: Int
  let holds: Int

  init?(_ body: [String: Any], info: Bool) {
    guard let count = body["count"] as? Int, count >= (info ? 0 : 1), count <= Int(UInt32.max),
      let holds = body["holds"] as? Int, [0, 2, 4, 6].contains(holds)
    else { return nil }
    if info {
      ids = []
    } else {
      // At most 400 siblings plus a possible single ungrouped remainder.
      guard let raw = body["ids"] as? [NSNumber], raw.count <= 401,
        let children = raw as? [UInt32], children.allSatisfy({ $0 > 0 && $0 < 0x8000_0000 }),
        Set(children).count == children.count
      else { return nil }
      ids = children
    }
    self.count = count
    self.holds = holds
  }
}

// CSS pixels: widest digit, punctuation, space, five units, inset and height.
// The fixed width is part of the ts_layout_map C contract.
func mapSizeFit(_ value: String) -> [Float]? {
  guard value.utf8.count <= 256 else { return nil }
  let fields = value.split(separator: ",", omittingEmptySubsequences: false)
  guard fields.count == 10 else { return nil }
  let metrics = fields.compactMap { Float($0) }
  guard metrics.count == 10, metrics.allSatisfy({ $0.isFinite && (0...512).contains($0) }),
    metrics[0] > 0, metrics[9] > 0
  else { return nil }
  return metrics
}

/// The renderer still receives a full snapshot on every actual change. A scan
/// revision or theme change can reuse the previously sorted selection.
struct MapUpdates {
  private(set) var last: MapState?
  private var orderedSelection: [UInt32] = []

  mutating func message(for next: MapState) -> [String: Any]? {
    guard next != last else { return nil }
    if next.selection != last?.selection { orderedSelection = next.selection.sorted() }
    last = next
    return next.payload(orderedSelection: orderedSelection)
  }
}
