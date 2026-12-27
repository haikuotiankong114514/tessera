import Combine
import Foundation
import os

extension NativeTests {
  @MainActor static func testSlowVolumeRefresh() throws {
    // Hold the initial read until both the UI and the scan worker have run.
    // No physical volume, system notification, or fixed sleep is needed.
    let reads = OSAllocatedUnfairLock(initialState: 0)
    let started = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    let workerRan = DispatchSemaphore(value: 0)
    let store = Store(volumeReader: {
      precondition(!Thread.isMainThread)
      let first = reads.withLock { count in
        count += 1
        return count == 1
      }
      if first {
        started.signal()
        precondition(release.wait(timeout: .now() + 10) == .success)
      }
      let volume = Volume(
        url: URL(fileURLWithPath: "/"), name: first ? "stale" : "current", capacity: 10, free: 5)
      return ([volume], [])
    })
    defer {
      release.signal()
      store.close()
    }
    var published = [String]()
    let subscription = store.$volumes.dropFirst().sink { published += $0.map(\.name) }
    defer { subscription.cancel() }
    try wait { started.wait(timeout: .now()) == .success }
    store.worker.async { workerRan.signal() }
    try wait { workerRan.wait(timeout: .now()) == .success }
    for _ in 0..<20 { store.reloadVolumes() }
    assert(store.volumes.isEmpty)
    release.signal()
    try wait { store.volumes.first?.name == "current" }
    assert(reads.withLock { $0 } == 2, "the burst should trigger just one follow-up read")
    assert(published == ["current"], "publish only the result of the coalesced refresh")
  }
}
