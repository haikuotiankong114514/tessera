import Foundation

extension NativeTests {
  static func testMapState() throws {
    let state = MapState(
      generation: 7, view: 19, logical: false, scanning: false, ready: true, rev: 1,
      scheme: "light", accent: "#0066ff", selection: [13, 2], reduced: false, lang: "en",
      active: true, showStats: false, filter: nil)
    let expected: [String: Any] = [
      "generation": 7, "view": 19, "logical": false, "scanning": false, "ready": true, "rev": 1,
      "scheme": "light", "accent": "#0066ff", "selection": [2, 13], "reduced": false,
      "lang": "en", "active": true, "showStats": false,
    ]
    func canonical(_ props: [String: Any]) throws -> Data {
      try JSONSerialization.data(withJSONObject: props, options: [.sortedKeys])
    }
    var updates = MapUpdates()
    let bytes = try canonical(updates.message(for: state)!)
    let reference = try canonical(expected)
    assert(bytes == reference)
    var same = state
    same.selection = [2, 13]
    assert(same == state && updates.message(for: same) == nil)
    let mutations: [(inout MapState) -> Void] = [
      { $0.generation += 1 }, { $0.view = 20 }, { $0.logical.toggle() }, { $0.scanning.toggle() },
      { $0.ready.toggle() }, { $0.rev += 1 }, { $0.scheme = "dark" }, { $0.accent = "#ff00ff" },
      { $0.selection = [4, 5] }, { $0.reduced.toggle() }, { $0.lang = "zh-CN" },
      { $0.active.toggle() }, { $0.showStats.toggle() }, { $0.filter = 0 },
    ]
    for mutate in mutations {
      var changed = state
      mutate(&changed)
      let updated = try canonical(updates.message(for: changed)!)
      let restored = try canonical(updates.message(for: state)!)
      assert(restored == bytes)
      assert(changed != state && updated != bytes)
    }
    var body = try JSONSerialization.jsonObject(with: bytes) as! [String: Any]
    assert(MapState.matches(body, generation: 7, view: 19, logical: false))
    assert(!MapState.matches(body, generation: 8, view: 19, logical: false))
    assert(!MapState.matches(body, generation: 7, view: 20, logical: false))
    assert(!MapState.matches(body, generation: 7, view: 19, logical: true))
    body["logical"] = nil
    assert(!MapState.matches(body, generation: 7, view: 19, logical: false))
  }
}
