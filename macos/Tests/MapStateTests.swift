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
      { $0.level = 1 }, { $0.inLevel = true },
      { $0.colorByAge = true }, { $0.searchID = UInt32.max },
    ]
    for mutate in mutations {
      var changed = state
      mutate(&changed)
      let updated = try canonical(updates.message(for: changed)!)
      let restored = try canonical(updates.message(for: state)!)
      assert(restored == bytes)
      assert(changed != state && updated != bytes)
    }
    var search = state
    search.colorByAge = true
    search.searchID = UInt32.max
    search.filter = -1  // unknown age
    let props = updates.message(for: search)!
    assert(props["colorByAge"] as? Bool == true && props["filter"] as? Int == -1)
    assert(props["searchID"] as? UInt32 == UInt32.max)
    assert(updates.message(for: search) == nil)
    search.searchID = 0
    let cleared = updates.message(for: search)!
    assert(cleared["searchID"] == nil && cleared["colorByAge"] as? Bool == true)
    assert(cleared["selection"] as? [UInt32] == [2, 13])
    var body = try JSONSerialization.jsonObject(with: bytes) as! [String: Any]
    assert(MapState.matches(body, generation: 7, view: 19, logical: false))
    assert(!MapState.matches(body, generation: 7, view: 19, logical: false, searchID: 3))
    body["searchID"] = UInt32(3)
    assert(MapState.matches(body, generation: 7, view: 19, logical: false, searchID: 3))
    assert(!MapState.matches(body, generation: 7, view: 19, logical: false))
    body.removeValue(forKey: "searchID")
    assert(!MapState.matches(body, generation: 8, view: 19, logical: false))
    assert(!MapState.matches(body, generation: 7, view: 20, logical: false))
    assert(!MapState.matches(body, generation: 7, view: 19, logical: true))
    assert(!MapState.matches(body, generation: 7, view: 19, logical: false, level: 1))
    body["level"] = NSNumber(value: 1.0)
    assert(MapState.matches(body, generation: 7, view: 19, logical: false, level: 1))
    assert(!MapState.matches(body, generation: 7, view: 19, logical: false, level: 2))
    body["level"] = "1"
    assert(!MapState.matches(body, generation: 7, view: 19, logical: false, level: 1))
    body["level"] = NSNumber(value: 0)
    body["logical"] = nil
    assert(!MapState.matches(body, generation: 7, view: 19, logical: false))

    let good = "7.25,4,3,29,16,19,18,17,16,42"
    assert(mapSizeFit(good)?.count == 10)
    for bad in ["", good + ",2", "0,4,3,29,16,19,18,17,16,42", "7,4,3,29,16,19,18,17,16,nan",
                "7,4,3,29,16,19,18,17,,42", "7,4,3,29,-1,19,18,17,16,42"] {
      assert(mapSizeFit(bad) == nil)
    }
    var group: [String: Any] = ["count": 4, "holds": 2, "ids": [NSNumber(value: 3.0)]]
    assert(MapGroup(group, info: false)?.ids == [3])
    for ids in [[0], [-1], [4, 4], [2147483648], Array(1...402)] {
      group["ids"] = ids
      assert(MapGroup(group, info: false) == nil)
    }
    group["ids"] = [NSNumber(value: 2.5)]
    assert(MapGroup(group, info: false) == nil)
    group["ids"] = [NSNumber]()
    assert(MapGroup(group, info: false)?.ids.isEmpty == true)
    group["count"] = 0
    assert(MapGroup(group, info: false) == nil && MapGroup(group, info: true)?.count == 0)
    group["holds"] = 1
    assert(MapGroup(group, info: true) == nil)
  }
}
