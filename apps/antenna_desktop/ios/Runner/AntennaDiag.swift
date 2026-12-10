// SPDX-License-Identifier: AGPL-3.0-only
// Error reports to Antenna Support (D-183): the facts a report may carry and the crashes of earlier runs, nothing else.
// The model identifier (`iPhone17,2`, never the device's name), the system's version and the kind of network; crashes
// come from Apple's own MetricKit, which hands the app its earlier runs' crash diagnostics on a later launch: only the
// exception type, signal, termination reason's code and the crashed thread's top frames as binary name + offset are
// kept, in the app's own folder, until the Dart side takes them (`crashes`). No third-party service, no upload here:
// the Dart side sends them over the Support link.
import Flutter
import Foundation
import MetricKit
import Network

final class AntennaDiag: NSObject, MXMetricManagerSubscriber {
  static let shared = AntennaDiag()

  private let monitor = NWPathMonitor()
  private var path: NWPath?
  private let queue = DispatchQueue(label: "antenna.diag")
  private var file: URL? {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
      .appendingPathComponent("diag-crashes.json")
  }

  func attach(to messenger: FlutterBinaryMessenger) {
    monitor.pathUpdateHandler = { [weak self] p in self?.path = p }
    monitor.start(queue: queue)
    MXMetricManager.shared.add(self)
    let ch = FlutterMethodChannel(name: "antenna/diag", binaryMessenger: messenger)
    ch.setMethodCallHandler { [weak self] call, result in
      guard let self else { return result(nil) }
      switch call.method {
      case "facts": result(self.facts())
      case "crashes": result(self.takeCrashes())
      default: result(FlutterMethodNotImplemented)
      }
    }
  }

  private func facts() -> [String: String] {
    var sys = utsname()
    uname(&sys)
    let model = withUnsafeBytes(of: &sys.machine) { raw in
      String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
    }
    let v = ProcessInfo.processInfo.operatingSystemVersion
    var net = "unknown"
    if let p = path {
      if p.status != .satisfied {
        net = "none"
      } else if p.usesInterfaceType(.wifi) {
        net = "wifi"
      } else if p.usesInterfaceType(.cellular) {
        net = "cellular"
      } else if p.usesInterfaceType(.wiredEthernet) {
        net = "ethernet"
      }
    }
    let info = Bundle.main.infoDictionary
    let version = (info?["CFBundleShortVersionString"] as? String) ?? "?"
    let number = (info?["CFBundleVersion"] as? String) ?? "?"
    return [
      "device": model, "os": "iOS \(v.majorVersion).\(v.minorVersion)", "net": net,
      "build": "\(version) (\(number))",
    ]
  }

  // MetricKit: crash diagnostics of earlier runs, delivered on a later launch
  func didReceive(_ payloads: [MXDiagnosticPayload]) {
    var out: [[String: Any]] = []
    for p in payloads {
      for c in p.crashDiagnostics ?? [] {
        out.append([
          "code": [
            c.exceptionType.map { "exc\($0)" }, c.signal.map { "sig\($0)" },
            AntennaDiag.termination(c.terminationReason),
          ]
          .compactMap { $0 }.joined(separator: ":"),
          // The version and the build number (`0.1.3 (263810000)`): which build crashed
          "build": "\(c.applicationVersion) (\(c.metaData.applicationBuildVersion))",
          "frames": AntennaDiag.topFrames(c.callStackTree.jsonRepresentation()),
        ])
      }
    }
    guard !out.isEmpty else { return }
    queue.async { self.append(out) }
  }

  /// Why the system ended the app, as `NAMESPACE:0xcode` (`RUNNINGBOARD:0xdead10cc`: a file lock held at suspension;
  /// `FRONTBOARD:0x8badf00d`: the watchdog): only the namespace and the hex code, never the reason's free text.
  static func termination(_ reason: String?) -> String? {
    guard let reason else { return nil }
    let ns = reason.range(of: "Namespace ([A-Z_]+)", options: .regularExpression)
      .map { String(reason[$0].dropFirst("Namespace ".count)) }
    let code = reason.range(of: "0x[0-9a-fA-F]+", options: .regularExpression).map { String(reason[$0]).lowercased() }
    switch (ns, code) {
    case let (n?, c?): return "\(n):\(c)"
    case let (nil, c?): return c
    case let (n?, nil): return n
    default: return nil
    }
  }

  /// The crashed thread's first frames as `binary+offset`: no symbols of the person, no addresses of their data.
  static func topFrames(_ json: Data) -> [String] {
    guard let tree = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
      let stacks = tree["callStacks"] as? [[String: Any]]
    else { return [] }
    let crashed = stacks.first { ($0["threadAttributed"] as? Bool) == true } ?? stacks.first
    var frames: [String] = []
    var level = (crashed?["callStackRootFrames"] as? [[String: Any]])?.first
    while let f = level, frames.count < 16 {
      let name = (f["binaryName"] as? String) ?? "?"
      let offset = (f["offsetIntoBinaryTextSegment"] as? Int) ?? 0
      frames.append("\(name)+0x\(String(offset, radix: 16))")
      level = (f["subFrames"] as? [[String: Any]])?.first
    }
    return frames
  }

  private func append(_ items: [[String: Any]]) {
    guard let url = file else { return }
    var all = (try? JSONSerialization.jsonObject(with: Data(contentsOf: url))) as? [[String: Any]] ?? []
    all.append(contentsOf: items)
    if let data = try? JSONSerialization.data(withJSONObject: Array(all.suffix(20))) {
      try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
  }

  private func takeCrashes() -> [[String: Any]] {
    queue.sync {
      guard let url = file,
        let all = (try? JSONSerialization.jsonObject(with: Data(contentsOf: url))) as? [[String: Any]]
      else { return [] }
      try? FileManager.default.removeItem(at: url)
      return all
    }
  }
}
