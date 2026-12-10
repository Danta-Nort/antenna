// SPDX-License-Identifier: AGPL-3.0-only
// Wakes (D-163, MAILBOX §6.5), the Flutter-free part: what the Flutter app's `antenna/push` channel (AntennaPush.swift)
// and the native iPhone app (apps/antenna_ios_native, D-237) both do with iOS's notifications, so the device token, its
// APNs environment, the verification code, a tapped notification's contact and a posted notice are the same in both.
//
// - The device token as the core's `push_register` takes it: hex, with this build's APNs environment (`apns` for
//   TestFlight and App Store builds, `apns-sandbox` for development builds: the entitlement `aps-environment` and the
//   Info.plist key `AntennaApsEnvironment` come from the same build setting) and the bundle id.
// - Asking for notifications (once; iOS remembers the answer) and, when allowed, Apple for the device token.
// - A push the app was handed: the verification push carries a code (`c`); any other push, or a tap, is "opened",
//   with the tapped notification's contact as the extension grouped it (`thread`).
// - A notice posted by the app as the extension would have (a call's session on a locked phone read it).
import CryptoKit
import Foundation
import UIKit
import UserNotifications

enum AntennaPushCore {
  /// The device token event: `{kind: token, token: <hex>, platform: apns|apns-sandbox, app: <bundle id>}`.
  static func tokenEvent(_ data: Data) -> [String: String] {
    let hex = data.map { String(format: "%02x", $0) }.joined()
    return ["kind": "token", "token": hex, "platform": platform(), "app": Bundle.main.bundleIdentifier ?? ""]
  }

  /// `apns` for a production-signed build, `apns-sandbox` otherwise.
  static func platform() -> String {
    let env = Bundle.main.object(forInfoDictionaryKey: "AntennaApsEnvironment") as? String
    return env == "production" ? "apns" : "apns-sandbox"
  }

  /// Asks for alerts and sounds; when granted, asks Apple for the device token (it arrives in the app delegate's
  /// `didRegisterForRemoteNotificationsWithDeviceToken`). `done` on the main actor with the answer.
  @MainActor
  static func requestToken(_ done: @escaping @MainActor (Bool) -> Void) {
    // Sound: a family member's wake rings (D-174), and a message may play the default sound; an answer given before
    // this asked for sound keeps it off until the person turns Sounds on in Settings
    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
      Task { @MainActor in
        // Declined: no token is asked for; the app reads its mailboxes while it is open.
        if granted { UIApplication.shared.registerForRemoteNotifications() }
        done(granted)
      }
    }
  }

  /// A push the app was handed, as an event: `{kind: code, code}` for the verification push, otherwise
  /// `{kind: opened, thread?}`.
  static func receivedEvent(_ userInfo: [AnyHashable: Any], thread: String? = nil) -> [String: String] {
    if let code = userInfo["c"] as? String { return ["kind": "code", "code": code] }
    var event = ["kind": "opened"]
    if let t = thread, t.count == 16 { event["thread"] = t }
    return event
  }

  /// The extension's grouping of a contact's notifications (crates/antenna-core/src/extension.rs `thread_of`): the
  /// first 8 bytes of SHA-256 over the label `x/notify/v1/thread` and the link's 32-byte ID, in lowercase hex. A
  /// lookup only, never a key: the link's ID stays out of the notification.
  static func thread(ofLink hex: String) -> String? {
    guard hex.count == 64 else { return nil }
    var bytes = Data(capacity: 32)
    var i = hex.startIndex
    while i < hex.endIndex {
      let j = hex.index(i, offsetBy: 2)
      guard let b = UInt8(hex[i..<j], radix: 16) else { return nil }
      bytes.append(b)
      i = j
    }
    var input = Data("x/notify/v1/thread".utf8)
    input.append(bytes)
    return SHA256.hash(data: input).prefix(8).map { String(format: "%02x", $0) }.joined()
  }

  /// A notice the app shows as the extension would have (D-164 as amended 2026-12-07).
  static func post(_ notice: [String: Any]) {
    let n = AntennaNotices.notice(from: notice)
    let c = AntennaNotices.content(for: n, base: UNMutableNotificationContent())
    UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
  }
}
