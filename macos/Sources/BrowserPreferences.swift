import Foundation

enum ListSort: UInt32, CaseIterable {
  case sizeDescending = 0, sizeAscending, nameAscending, nameDescending
  case modifiedDescending, modifiedAscending

  var label: String {
    switch self {
    case .sizeDescending: return tr("Size · Largest First", "大小 · 从大到小")
    case .sizeAscending: return tr("Size · Smallest First", "大小 · 从小到大")
    case .nameAscending: return tr("Name · A to Z", "名称 · 升序")
    case .nameDescending: return tr("Name · Z to A", "名称 · 降序")
    case .modifiedDescending: return tr("Modified · Newest First", "修改时间 · 最新在前")
    case .modifiedAscending: return tr("Modified · Oldest First", "修改时间 · 最早在前")
    }
  }

  var ascending: Bool {
    self == .sizeAscending || self == .nameAscending || self == .modifiedAscending
  }

  func key(logical: Bool) -> UInt32 {
    switch self {
    case .sizeDescending, .sizeAscending: return logical ? 1 : 0
    case .nameAscending, .nameDescending: return 2
    case .modifiedDescending, .modifiedAscending: return 3
    }
  }
}

// Explicit opt-in. Standalone stores and probes keep changes in memory.
// Nothing about paths, scan contents, access or selections is persisted here.
@MainActor final class BrowserPreferences {
  private let defaults: UserDefaults?
  private enum Key: String, CaseIterable {
    case logical, colorByAge, listVisible, inspectorVisible, listSort, filesWidth, detailsWidth
    var name: String { "tessera.browser.v1." + rawValue }
  }
  var logical: Bool { didSet { save(.logical, logical) } }
  var colorByAge: Bool { didSet { save(.colorByAge, colorByAge) } }
  var listVisible: Bool { didSet { save(.listVisible, listVisible) } }
  var inspectorVisible: Bool { didSet { save(.inspectorVisible, inspectorVisible) } }
  var listSort: ListSort { didSet { save(.listSort, listSort.rawValue) } }
  var filesWidth: CGFloat {
    didSet {
      filesWidth = Self.width(filesWidth, max: 380)
      if oldValue != filesWidth { save(.filesWidth, Double(filesWidth)) }
    }
  }
  var detailsWidth: CGFloat {
    didSet {
      detailsWidth = Self.width(detailsWidth, max: 300)
      if oldValue != detailsWidth { save(.detailsWidth, Double(detailsWidth)) }
    }
  }

  init(_ defaults: UserDefaults?) {
    self.defaults = defaults
    func value(_ key: Key) -> Any? { defaults?.object(forKey: key.name) }
    logical = value(.logical) as? Bool ?? false
    colorByAge = value(.colorByAge) as? Bool ?? false
    listVisible = value(.listVisible) as? Bool ?? false
    inspectorVisible = value(.inspectorVisible) as? Bool ?? true
    listSort = (value(.listSort) as? UInt32).flatMap(ListSort.init(rawValue:)) ?? .sizeDescending
    filesWidth = Self.width(value(.filesWidth) as? Double ?? 210, max: 380)
    detailsWidth = Self.width(value(.detailsWidth) as? Double ?? 210, max: 300)
  }

  private static func width(_ value: CGFloat, max upper: CGFloat) -> CGFloat {
    value.isFinite ? min(upper, max(210, value)) : 210
  }

  private func save(_ key: Key, _ value: Any) { defaults?.set(value, forKey: key.name) }

  func reset() {
    logical = false
    colorByAge = false
    listVisible = false
    inspectorVisible = true
    listSort = .sizeDescending
    filesWidth = 210
    detailsWidth = 210
    for key in Key.allCases { defaults?.removeObject(forKey: key.name) }
  }
}
