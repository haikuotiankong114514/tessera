import Foundation

/// Retain recent timings in memory only while requested. IDs correspond to
/// renderer.layoutTrace within this page and scan generation.
struct LayoutDiagnostics {
  private(set) var session: UInt64 = 0
  private(set) var samples: [[String: Any]] = []

  mutating func reset() {
    session &+= 1
    samples.removeAll()
  }

  mutating func record(
    session: UInt64, id: UInt64, generation: UInt32, view: UInt32, width: Float, height: Float,
    force: Bool, bytes: Int, queued: UInt64, started: UInt64, returned: UInt64, copied: UInt64,
    received: UInt64, finished: UInt64, mainCpuQueued: UInt64 = 0, mainCpuReceived: UInt64 = 0
  ) {
    guard session == self.session else { return }
    if samples.count == 120 { samples.removeFirst() }
    var sample: [String: Any] = [
      "id": id, "generation": generation, "view": view, "width": width, "height": height,
      "force": force, "status": bytes == 0 ? 204 : 200, "bytes": bytes,
      "queueMs": Double(started - queued) / 1e6,
      "rustMs": Double(returned - started) / 1e6,
      "copyMs": Double(copied - returned) / 1e6,
      "mainMs": Double(received - copied) / 1e6,
      "finishMs": Double(finished - received) / 1e6,
    ]
    // Both CPU readings are on the main thread. They span queued to received,
    // including time while the worker ran. Darwin returns zero on failure.
    if mainCpuQueued > 0, mainCpuReceived >= mainCpuQueued {
      sample["mainThreadCpuMs"] = Double(mainCpuReceived - mainCpuQueued) / 1e6
    }
    samples.append(sample)
  }

  func report(generation: UInt32, scan: ScanStatus, renderer: [String: Any], interactive: Bool)
    throws -> Data
  {
    // Export the existing progress snapshot. Never stat a scan root from the UI.
    var status = scan
    var metrics = renderer
    if interactive {
      status.error = nil
      metrics.removeValue(forKey: "errors")
      metrics.removeValue(forKey: "userAgent")
      // These legacy totals span generations. Only layoutTrace is session-local.
      for key in ["requests", "layoutBytes", "decodedMs", "roundTripMs"] {
        metrics.removeValue(forKey: key)
      }
    }
    let result: [String: Any] = [
      "generation": generation, "host": "native", "renderer": metrics,
      "scan": try JSONSerialization.jsonObject(with: JSONEncoder().encode(status)),
      "nativeLayoutTrace": samples,
    ]
    return try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
  }
}
