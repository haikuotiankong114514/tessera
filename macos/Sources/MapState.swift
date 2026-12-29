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

  // A click delivered by WebKit may predate a native navigation or size-mode toggle.
  static func matches(_ body: [String: Any], generation: UInt32, view: UInt32, logical: Bool)
    -> Bool
  {
    body["generation"] as? UInt32 == generation && body["view"] as? UInt32 == view
      && body["logical"] as? Bool == logical
  }

  var payload: [String: Any] {
    var props: [String: Any] = [
      "generation": generation, "view": view, "logical": logical, "scanning": scanning,
      "ready": ready, "rev": rev, "scheme": scheme, "accent": accent,
      "selection": selection.sorted(), "reduced": reduced, "lang": lang,
      "active": active, "showStats": showStats,
    ]
    if let filter { props["filter"] = filter }
    return props
  }
}
