// SPDX-License-Identifier: AGPL-3.0-only
// Wakes (D-163, MAILBOX §6.5) over the `antenna/push` channel (lib/host/push_host.dart). The core asks a push gateway
// to wake this phone when a message waits in one of its mailboxes; Apple delivers a notification whose text is only
// "New message" (the key NEW_MESSAGE of Localizable.strings, in the phone's language): no sender, no content.
//
// - `register`: asks the person for notifications (once; iOS remembers the answer) and, when allowed, Apple for the
//   device token. The token arrives in AppDelegate and is queued for the Dart side with the APNs environment this
//   build was signed for (`apns` for TestFlight and App Store builds, `apns-sandbox` for development builds: the
//   entitlement `aps-environment` and the Info.plist key `AntennaApsEnvironment` come from the same build setting).
// - Pushes the app is handed: the verification push carries a code (`c`), which goes to the core; a "New message"
//   push, or a tap on one, asks the app to read its mailboxes at once. In the foreground nothing is shown: the app is
//   already reading. A tap also says which contact it was (`thread`, the extension's grouping); `linkOfThread` finds
//   that contact among the app's links, and the app opens its chat.
// - Events wait in [pending] until the Dart side takes them (`takePending`, nudged by `pushAvailable`), so a code or a
//   tap that launched the app is not lost while the engine starts.
// - Calls (D-209): the PushKit VoIP token (`voip`, from AntennaCalls.swift) goes to the core with the device token; a
//   call's VoIP push asks the Dart side to open its node in the background (`call`, with the call's ID when the
//   Runner's own read found it).
// - `preview` / `setPreview`: what a notification may show (0 name and message, 1 name only, 2 nothing), the owner's
//   choice in Settings, kept in the app group's defaults where the Notification Service Extension reads it (D-164,
//   ios/AntennaNotify). The extension reads and decrypts while the app sleeps and replaces "New message" by the
//   contact's name and message when it may.
// The token, the environment, the code, the tapped contact and a posted notice are AntennaPushCore.swift's,
// Flutter-free and shared with the native iPhone app (D-237); this file is the channel and the delegate.
import Flutter
import UIKit
import UserNotifications

@MainActor
final class AntennaPush: NSObject, UNUserNotificationCenterDelegate {
  static let shared = AntennaPush()

  private var channel: FlutterMethodChannel?
  private var pending: [[String: String]] = []

  func attach(to messenger: FlutterBinaryMessenger) {
    let ch = FlutterMethodChannel(name: "antenna/push", binaryMessenger: messenger)
    ch.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(FlutterMethodNotImplemented)
        return
      }
      switch call.method {
      case "register":
        self.register(result)
      case "takePending":
        let events = self.pending
        self.pending = []
        result(events)
      case "preview":
        // nil: this build has no app group, so no extension reads anything and the choice cannot apply
        result(AntennaShared.group == nil ? nil : Int(AntennaShared.preview()))
      case "setPreview":
        if let v = call.arguments as? Int { AntennaShared.setPreview(v) }
        result(nil)
      case "post":
        // A message the session of a call on a locked phone read (D-164 as amended 2026-12-07): the extension could
        // not run for it (the app holds the data folder), so the app shows it as the extension would have
        if let d = call.arguments as? [String: Any] { AntennaPushCore.post(d) }
        result(nil)
      case "linkOfThread":
        let a = call.arguments as? [String: Any]
        guard let thread = a?["thread"] as? String, let links = a?["links"] as? [String] else {
          result(nil)
          return
        }
        result(links.first { Self.thread(ofLink: $0) == thread })
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    channel = ch
  }

  private func register(_ result: @escaping FlutterResult) {
    AntennaPushCore.requestToken { granted in result(granted) }
  }

  /// The device token from AppDelegate, as hex, with this build's APNs environment and bundle id.
  func token(_ data: Data) {
    add(AntennaPushCore.tokenEvent(data))
  }

  /// The PushKit VoIP token as hex (D-209); empty when iOS took it back.
  func voipToken(_ hex: String) {
    add(["kind": "voip", "token": hex])
  }

  /// A call's VoIP push rings CallKit (D-209): the node opens now to read the call's offer.
  func callPushed(_ call: String?) {
    var event = ["kind": "call"]
    if let c = call { event["call"] = c }
    add(event)
  }

  /// CallKit has no call from this app any more (T-32): a VoIP push's hold on the node ends, and the app parks it now.
  func callsGone() {
    add(["kind": "callGone"])
  }

  /// A push the app was handed. Returns whether it was the verification push (its code, `c`, goes to the core).
  /// [thread]: the tapped notification's contact as the extension grouped it, so the app opens that chat.
  @discardableResult
  func received(_ userInfo: [AnyHashable: Any], thread: String? = nil) -> Bool {
    let event = AntennaPushCore.receivedEvent(userInfo, thread: thread)
    add(event)
    return event["kind"] == "code"
  }

  /// The extension's grouping of a contact's notifications (crates/antenna-core/src/extension.rs `thread_of`): the
  /// first 8 bytes of SHA-256 over the label `x/notify/v1/thread` and the link's 32-byte ID, in lowercase hex. A
  /// lookup only, never a key: the link's ID stays out of the notification.
  static func thread(ofLink hex: String) -> String? {
    AntennaPushCore.thread(ofLink: hex)
  }

  private func add(_ event: [String: String]) {
    pending.append(event)
    channel?.invokeMethod("pushAvailable", arguments: nil)
  }

  // A push while the app is in the foreground: handed to the app, nothing shown.
  nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    let info = notification.request.content.userInfo
    Task { @MainActor in
      AntennaPush.shared.received(info)
      completionHandler([])
    }
  }

  // The person tapped a notification: the app opens and reads its mailboxes.
  nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    let info = response.notification.request.content.userInfo
    let thread = response.notification.request.content.threadIdentifier
    Task { @MainActor in
      AntennaPush.shared.received(info, thread: thread)
      completionHandler()
    }
  }
}
