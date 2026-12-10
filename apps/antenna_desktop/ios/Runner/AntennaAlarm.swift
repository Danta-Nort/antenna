// SPDX-License-Identifier: AGPL-3.0-only
// AlarmKit (iOS 26 and later) for a ring that must sound through silent mode: a family member's wake or SOS (CONTROL
// §42, D-174) and a call from family to a phone that slept (PROTOCOL §26.9, D-178). Compiled into both the app and its
// Notification Service Extension: the app rings while it runs (AntennaRing.swift); the extension rings when the push
// woke the phone with the app closed (NotificationService.swift).
//
// An alarm is named by the ring it is for: a wake's message ID or a call's ID, first 128 bits, as a UUID (a call's ID
// is exactly CallKit's UUID). So whichever side scheduled it, the other can stop it: the app when it shows the ring or
// reports the call to CallKit, the extension when the caller's `end` arrives.
//
// Apple's documentation does not say whether an app extension may schedule an alarm; it names no restriction either
// (AlarmManager's availability lists iOS, iPadOS and Mac Catalyst 26.0, without an extension exclusion), and projects
// outside Apple report that it works from a Notification Service Extension. So the extension only schedules when the
// person already allowed alarms in the app (`authorizationState == .authorized`; it never asks), and any refusal is
// normal: the time-sensitive notification with the ringtone still rings, unless the silent switch is on. Critical
// Alerts would ring through silent on every iOS version, but need Apple's entitlement, not requested (CIRCLES §5).
import Foundation

#if canImport(AlarmKit)
  import ActivityKit
  import AlarmKit
  import SwiftUI
#endif

/// The alarm's id for a ring's hex id (32 or 64 hex digits): its first 128 bits.
enum AntennaAlarmId {
  static func uuid(_ hex: String) -> UUID? {
    let h = Array(hex.prefix(32))
    guard h.count == 32 else { return nil }
    let s = String(h)
    let parts = [
      s.prefix(8), s.dropFirst(8).prefix(4), s.dropFirst(12).prefix(4), s.dropFirst(16).prefix(4), s.dropFirst(20),
    ]
    return UUID(uuidString: parts.joined(separator: "-"))
  }
}

/// Stops a ring's alarm wherever it was scheduled (the app or its extension).
enum AntennaRingStop {
  static func stopAlarm(_ uuid: UUID) {
    #if canImport(AlarmKit)
      if #available(iOS 26.0, *) { AntennaAlarm.stop(id: uuid) }
    #endif
  }
}

#if canImport(AlarmKit)
  /// No data travels with the alarm: the app knows the ring by the alarm's id.
  @available(iOS 26.0, *)
  struct AntennaRingMetadata: AlarmMetadata {}

  @available(iOS 26.0, *)
  enum AntennaAlarm {
    /// `authorized`, `denied`; asks the person when they have not been asked yet and `ask` is true (the app only: an
    /// extension cannot show the question).
    static func authorize(ask: Bool = true) async -> String {
      let m = AlarmManager.shared
      switch m.authorizationState {
      case .authorized:
        return "authorized"
      case .denied:
        return "denied"
      case .notDetermined:
        guard ask else { return "denied" }
        do {
          return try await m.requestAuthorization() == .authorized ? "authorized" : "denied"
        } catch {
          return "denied"
        }
      @unknown default:
        return "denied"
      }
    }

    /// An alarm that goes off at once (a fixed time a second from now) and rings until stopped. `false` when the
    /// person did not allow alarms or the system refused it.
    static func ring(id: UUID, title: String, stop: String, sos: Bool, ask: Bool = true) async -> Bool {
      guard await authorize(ask: ask) == "authorized" else { return false }
      let alert = AlarmPresentation.Alert(
        title: LocalizedStringResource(stringLiteral: title),
        stopButton: AlarmButton(
          text: LocalizedStringResource(stringLiteral: stop), textColor: .white, systemImageName: "stop.circle"))
      let attributes = AlarmAttributes<AntennaRingMetadata>(
        presentation: AlarmPresentation(alert: alert), metadata: AntennaRingMetadata(), tintColor: sos ? .red : .blue)
      let configuration = AlarmManager.AlarmConfiguration<AntennaRingMetadata>(
        countdownDuration: nil, schedule: .fixed(Date().addingTimeInterval(1)), attributes: attributes,
        stopIntent: nil, secondaryIntent: nil, sound: .default)
      do {
        _ = try await AlarmManager.shared.schedule(id: id, configuration: configuration)
        return true
      } catch {
        NSLog("antenna: no alarm: %@", (error as NSError).domain)
        return false
      }
    }

    static func stop(id: UUID) {
      try? AlarmManager.shared.stop(id: id)
      try? AlarmManager.shared.cancel(id: id)
    }
  }
#endif
