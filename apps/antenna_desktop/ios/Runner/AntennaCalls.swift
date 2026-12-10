// SPDX-License-Identifier: AGPL-3.0-only
// The Flutter app's `antenna/calls` channel (lib/host/callkit.dart) over the shared, Flutter-free CallKit part
// (AntennaCallKit.swift, also compiled into the native iPhone app). This adapter maps the channel's methods onto
// AntennaCallKit, tells Dart what the person did on the system's screen, and is the CallKit host of the Flutter app:
// booting in the background for a VoIP push (AppDelegate), the push token and the pushed call (AntennaPush), the
// core's read of the mailboxes and its notifications (AntennaNotices, AntennaShared.swift).
//
// From Dart: `incoming {id, name, video}`, `outgoing {id, name, video}`, `connected {id}`, `answer {id}`, `end {id}`,
// `ended {id, reason}`, `muted {id, muted}`, `ringback {id, on}`, `facts`, `screen {keepOn, proximity}`. To Dart:
// `answer {id}`, `end {id}`, `mute {id, muted}`, `reset`.
import Flutter
import UIKit
import UserNotifications

@MainActor
final class AntennaCalls: NSObject, AntennaCallKitListener, AntennaCallKitHost {
  static let shared = AntennaCalls()

  private var channel: FlutterMethodChannel?
  private var kit: AntennaCallKit { AntennaCallKit.shared }

  /// CallKit's audio session for a call is active (AntennaPlatform keeps the core open meanwhile, T-14).
  var audioActive: Bool { kit.audioActive }

  func attach(to messenger: FlutterBinaryMessenger) {
    kit.listener = self
    kit.host = self
    kit.start()
    let ch = FlutterMethodChannel(name: "antenna/calls", binaryMessenger: messenger)
    ch.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(FlutterMethodNotImplemented)
        return
      }
      self.handle(call, result)
    }
    channel = ch
  }

  private func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    if call.method == "facts" {
      result(kit.facts())
      return
    }
    let args = call.arguments as? [String: Any] ?? [:]
    if call.method == "screen" {
      kit.screen(keepOn: args["keepOn"] as? Bool ?? false, proximity: args["proximity"] as? Bool ?? false)
      result(nil)
      return
    }
    guard let id = args["id"] as? String, AntennaCallKit.uuid(id) != nil else {
      result(FlutterError(code: "bad_request", message: "a call id of 32 hex digits", details: nil))
      return
    }
    let name = args["name"] as? String ?? ""
    let video = args["video"] as? Bool ?? false
    NSLog("antenna calls: %@%@", call.method, video ? " (video)" : "")
    func reply(_ error: Error?) {
      if let error = error {
        result(FlutterError(code: "refused", message: (error as NSError).localizedDescription, details: nil))
      } else {
        result(nil)
      }
    }
    switch call.method {
    case "incoming":
      Task { reply(await self.kit.incoming(id, name: name, video: video)) }
    case "outgoing":
      Task { reply(await self.kit.outgoing(id, name: name, video: video)) }
    case "connected":
      kit.connected(id)
      result(nil)
    case "answer":
      Task { reply(await self.kit.answer(id)) }
    case "end":
      Task { reply(await self.kit.end(id)) }
    case "ringback":
      kit.ringback(id, on: args["on"] as? Bool ?? false)
      result(nil)
    case "ended":
      kit.ended(id, reason: args["reason"] as? String)
      result(nil)
    case "muted":
      Task { reply(await self.kit.muted(id, muted: args["muted"] as? Bool ?? false)) }
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// Registers for VoIP pushes at launch, so a push that launched the app is handed over (AppDelegate).
  func startVoip() {
    kit.host = self
    kit.listener = self
    kit.startVoip()
  }

  /// A VoIP push, or the debug hook of a development build (AppDelegate).
  func voipPush(_ completion: @escaping () -> Void) {
    kit.host = self
    kit.listener = self
    kit.voipPush(completion)
  }

  // MARK: AntennaCallKitListener

  func callKitAnswer(_ id: String) { channel?.invokeMethod("answer", arguments: ["id": id]) }
  func callKitEnd(_ id: String) { channel?.invokeMethod("end", arguments: ["id": id]) }
  func callKitMute(_ id: String, muted: Bool) {
    channel?.invokeMethod("mute", arguments: ["id": id, "muted": muted])
  }
  func callKitReset() { channel?.invokeMethod("reset", arguments: nil) }

  // MARK: AntennaCallKitHost

  var appListening: Bool { channel != nil }
  func bootInBackground() { AppDelegate.bootInBackground() }
  func voipToken(_ hex: String) { AntennaPush.shared.voipToken(hex) }
  func callPushed(_ id: String?) { AntennaPush.shared.callPushed(id) }
  func callsGone() { AntennaPush.shared.callsGone() }
  func audioDeactivated() { AntennaPlatform.shared.guardInBackground() }

  nonisolated func readForPush(deadlineMs: Int64) -> AntennaPushRead {
    let run = AntennaNotices.run(deadlineMs: deadlineMs)
    let isRing: (AntennaNotices.Notice) -> Bool = { $0.kind == "call" && ($0.id?.count ?? 0) == 32 }
    let rings = run.notices.filter(isRing).compactMap { n in
      n.id.map { AntennaPushRead.Ring(id: $0, title: n.title, video: n.video) }
    }
    let notices = run.notices
    return AntennaPushRead(
      outcome: run.outcome, ringing: rings, missed: notices.contains { $0.kind == "missed_call" },
      post: { withRings in
        Self.post(withRings ? notices : notices.filter { !isRing($0) })
      },
      postOpenApp: {
        Self.post([
          AntennaNotices.Notice(
            title: nil, kind: "call", text: nil, thread: nil, level: "time_sensitive", id: nil, video: false)
        ])
      })
  }

  /// The notifications the core's read describes, as the notification extension posts them; a missed call takes
  /// that call's ringing notification and alarm away.
  nonisolated private static func post(_ notices: [AntennaNotices.Notice]) {
    let center = UNUserNotificationCenter.current()
    for n in notices {
      if n.kind == "missed_call", let id = n.id, let u = AntennaCallKit.uuid(id) { AntennaCallKit.takeAwayRinging(u) }
      let c = AntennaNotices.content(for: n, base: UNMutableNotificationContent())
      center.add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }
  }
}
