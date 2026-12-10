// SPDX-License-Identifier: AGPL-3.0-only
// A family member's wake or SOS that rang here (CONTROL §42, docs/proposals/CIRCLES.md §5, D-174; experimental),
// Flutter-free: shared by the Flutter app (AntennaRing.swift, the `antenna/ring` channel adapter of
// lib/host/ring_alerts.dart) and the native iPhone app (RingManager.swift). The ring screen is the app's; this file
// makes it loud:
//
// - App in front: the system's alarm sound and a vibration, again every two seconds, until the ring is answered.
// - App in the background while the core still runs (the ring came just before the app left, or during a call): a
//   time-sensitive notification (it breaks Focus unless the person turned that off for Antenna; it needs the
//   entitlement `com.apple.developer.usernotifications.time-sensitive`, which `ANTENNA_TIME_SENSITIVE=1
//   ios/archive.sh` adds) with the ringtone, and on iOS 26 and later an AlarmKit alarm, which rings through silent
//   mode until stopped. Coming back to the front stops the alarm; answering stops everything.
// - With the app closed the notification extension may have scheduled the same wake's alarm (D-178, AntennaAlarm.swift,
//   named by the wake): the ring screen stops it when it comes up, as answering does.
// - AlarmKit asks the person once (`prepare`: when they make someone Family, or on the first ring); without their yes
//   only the notification rings. Info.plist carries `NSAlarmKitUsageDescription`.
//
// `start(id:title:body:stop:sos:)`, `stop(_:)`, `prepare()` → `authorized` / `denied` / `unavailable`.
// Silent under UI tests (`-UITestsMuted YES` or `STILLBYTE_TEST_MUTED=1`): no sound, no vibration, no alarm, and the
// notification has no sound. No Critical Alerts: that entitlement needs Apple's approval (CIRCLES §5).
import AudioToolbox
import UIKit
import UserNotifications

/// The system's alarm sound (`alarm.caf`), with a vibration on a phone that vibrates.
private let antennaAlarmSound: SystemSoundID = 1005

@MainActor
final class AntennaRinger: NSObject {
  static let shared = AntennaRinger()

  private var observing = false

  /// The ring on now: the wake's id (64 hex) and its words.
  private struct Ring {
    let id: String
    let title: String
    let body: String
    let stop: String
    let sos: Bool
  }

  private var current: Ring?
  private var loop: Timer?

  private static var muted: Bool {
    UserDefaults.standard.bool(forKey: "UITestsMuted")
      || ProcessInfo.processInfo.environment["STILLBYTE_TEST_MUTED"] == "1"
  }

  /// Follows the app going to the background and coming back (once).
  func observe() {
    guard !observing else { return }
    observing = true
    let nc = NotificationCenter.default
    nc.addObserver(
      self, selector: #selector(wentBack), name: UIApplication.didEnterBackgroundNotification, object: nil)
    nc.addObserver(
      self, selector: #selector(cameFront), name: UIApplication.didBecomeActiveNotification, object: nil)
  }

  /// A wake rings: `id` is the wake's message ID (64 hex).
  func start(id: String, title: String, body: String, stop: String, sos: Bool) {
    observe()
    start(Ring(id: id, title: title, body: body, stop: stop, sos: sos))
  }

  /// The ring was answered (`nil`: whichever rings).
  func stop(_ id: String?) {
    guard let r = current, id == nil || id == r.id else { return }
    end(r)
    current = nil
  }

  private func start(_ r: Ring) {
    if current?.id == r.id { return }
    if let old = current { end(old) }
    current = r
    if UIApplication.shared.applicationState == .background {
      behind(r)
    } else {
      // The extension may have rung this wake with an alarm while the app was closed: the ring screen takes over
      stopAlarm(r)
      inFront()
    }
  }

  private func end(_ r: Ring) {
    loop?.invalidate()
    loop = nil
    UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.noticeId(r.id)])
    UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [Self.noticeId(r.id)])
    stopAlarm(r)
  }

  @objc private func wentBack() {
    guard let r = current else { return }
    loop?.invalidate()
    loop = nil
    behind(r)
  }

  @objc private func cameFront() {
    guard let r = current else { return }
    stopAlarm(r)
    UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.noticeId(r.id)])
    inFront()
  }

  /// The app is in front: the alarm sound again and again while the ring screen is up.
  private func inFront() {
    guard !Self.muted, loop == nil else { return }
    AudioServicesPlayAlertSound(antennaAlarmSound)
    loop = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
      AudioServicesPlayAlertSound(antennaAlarmSound)
    }
  }

  /// The app is not in front: a time-sensitive notification, and an alarm where AlarmKit is.
  private func behind(_ r: Ring) {
    let c = UNMutableNotificationContent()
    c.title = r.title
    c.body = r.body
    c.threadIdentifier = "antenna-ring"
    c.interruptionLevel = .timeSensitive
    c.sound = Self.muted ? nil : .defaultRingtone
    c.userInfo = ["ring": r.id]
    UNUserNotificationCenter.current().add(
      UNNotificationRequest(identifier: Self.noticeId(r.id), content: c, trigger: nil))
    if !Self.muted { startAlarm(r) }
  }

  private static func noticeId(_ id: String) -> String { "antenna-ring-\(id)" }

  /// The alarm's id: the wake's first 128 bits (the extension names it the same way).
  private static func alarmId(_ id: String) -> UUID? { AntennaAlarmId.uuid(id) }

  private func startAlarm(_ r: Ring) {
    #if canImport(AlarmKit)
      if #available(iOS 26.0, *), let uuid = Self.alarmId(r.id) {
        Task { @MainActor in
          let ok = await AntennaAlarm.ring(id: uuid, title: r.title, stop: r.stop, sos: r.sos)
          // Answered while it was being scheduled: take it back at once
          if ok && self.current?.id != r.id { AntennaAlarm.stop(id: uuid) }
        }
      }
    #endif
  }

  /// Stops the wake's alarm, this app's or the extension's (both name it by the wake).
  private func stopAlarm(_ r: Ring) {
    if let uuid = Self.alarmId(r.id) { AntennaRingStop.stopAlarm(uuid) }
  }

  /// `authorized`, `denied`, or `unavailable` (before iOS 26, or an SDK without AlarmKit).
  static func prepare() async -> String {
    #if canImport(AlarmKit)
      if #available(iOS 26.0, *) { return await AntennaAlarm.authorize() }
    #endif
    return "unavailable"
  }
}
