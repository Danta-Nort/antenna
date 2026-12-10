// SPDX-License-Identifier: AGPL-3.0-only
// The Flutter app's `antenna/ring` channel (lib/host/ring_alerts.dart) over the shared, Flutter-free ring
// (AntennaRinger.swift, also compiled into the native iPhone app): a family member's wake or SOS made loud (CONTROL
// §42, D-174). From Dart: `start {id, title, body, stop, sos}`, `stop {id}`, `prepare` → `authorized` / `denied` /
// `unavailable`.
import Flutter
import UIKit

@MainActor
final class AntennaRing: NSObject {
  static let shared = AntennaRing()

  private var channel: FlutterMethodChannel?

  func attach(to messenger: FlutterBinaryMessenger) {
    let ring = AntennaRinger.shared
    ring.observe()
    let ch = FlutterMethodChannel(name: "antenna/ring", binaryMessenger: messenger)
    ch.setMethodCallHandler { call, result in
      let args = call.arguments as? [String: Any] ?? [:]
      switch call.method {
      case "start":
        guard let id = args["id"] as? String, !id.isEmpty else {
          result(FlutterError(code: "bad_request", message: "a wake id", details: nil))
          return
        }
        ring.start(
          id: id, title: args["title"] as? String ?? "", body: args["body"] as? String ?? "",
          stop: args["stop"] as? String ?? "", sos: args["sos"] as? Bool ?? false)
        result(nil)
      case "stop":
        ring.stop(args["id"] as? String)
        result(nil)
      case "prepare":
        Task { @MainActor in result(await AntennaRinger.prepare()) }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    channel = ch
  }
}
