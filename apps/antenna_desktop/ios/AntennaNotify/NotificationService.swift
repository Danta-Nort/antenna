// SPDX-License-Identifier: AGPL-3.0-only
// The Notification Service Extension (D-164, MAILBOX §6.5): iOS runs it for every "New message" push (D-163) before it
// shows the notification, for at most about 30 s and with about 24 MB of memory. It hands the work to the core
// (`antenna_nse_run`, crates/antenna-core/src/extension.rs): under the data folder's lock, one read of the phone's
// mailboxes, every blob spooled and `fsync`ed before the server deletes it, then the texts decrypted and committed to
// the history; a file or anything else that needs the app waits in the spool for it. Nothing here touches the network
// or the database itself.
//
// What the notification then says is decided by the core: the contact's name and the text (or "Photo", "Video",
// "File", a request) only for contacts at trust level 2 and above (D-184), and only as much as the owner's choice in
// Settings allows (name and message / name only / nothing). Otherwise it stays "New message", as the push said. One
// push may bring several messages: the push's own notification shows the last, the others are added before it, each
// grouped by contact (`threadIdentifier`).
//
// How loud each one is follows how close the owner keeps the contact (CONTROL §42, D-174), as the core says in each
// notice's `level`: `passive` for a Limited contact (no sound, no banner: it waits in the Notification Center),
// `active` as before (every message, Close and Family included: D-174, amended 2026-12-09), `time_sensitive` for a
// Close or Family wake that did not ring (it breaks Focus unless the person turned that off), and
// `ring` for a Family member's wake or SOS that rang (time-sensitive with the ringtone; "Anna is calling you" / "Anna
// needs help"). The app's entitlement `com.apple.developer.usernotifications.time-sensitive` makes the
// time-sensitive levels count (`ANTENNA_TIME_SENSITIVE=1 ios/archive.sh`); without it iOS treats them as active.
// A call to the phone while the app was closed (PROTOCOL §26.9, D-178) comes as a `call` notice ("Anna is calling",
// the ringtone; `ring` from family, `time_sensitive` from close, `active` from normal) or a `missed_call` (passive, no
// sound: the caller gave up, or the call is over a minute old, or the level never rings). A missed call takes away
// the same call's ringing notification (both carry the call's ID under `antenna_call`). Tapping the notification
// opens the app, whose node connects to the caller and gets the call, which then rings through CallKit.
//
// A group's message says who wrote it in which group ("Anna in Family", or the group's name for a member who is not a
// contact) and what, read by the core without keeping anything (D-212); grouped by the group.
//
// Messages of a Blocked contact are not notices, nor are group items nobody reads (a read mark, a rename, a muted
// group's message): when a push brought only those (`hidden`, `quiet`), the notification is empty, and iOS shows
// nothing. A core older than these keys sends none of them: every notice is `active`.
//
// Silent mode (D-178 with D-174): the silent switch mutes even a time-sensitive notification with the ringtone, so a
// `ring` notice (family's wake or SOS, a call from family) also schedules an AlarmKit alarm (iOS 26 and later), which
// rings through silent mode until stopped, when the person allowed alarms in the app (the extension never asks).
// Apple does not document AlarmKit in app extensions either way (AntennaAlarm.swift); a refusal leaves the
// notification as it was. A missed call stops its alarm.
//
// From the contact (iOS communication notifications, as iMessage, Signal and WhatsApp show theirs): a notice that names
// the contact is handed back as a message from them (`INSendMessageIntent`, AntennaSender below), so iOS shows their
// picture large with the app's icon in its corner, and their name as the title. The picture is what the app shows: a
// photo the core checked (its JPEG comes once per run in the report's `pictures`), or a drawn one from the app's own
// assets; none gives the initials. A notice without the name (the owner's choice, D-184) stays as it was, and so does
// every notification when the app lacks the entitlement `com.apple.developer.usernotifications.communication`
// (`ANTENNA_COMMUNICATION=1 ios/archive.sh`): iOS then refuses the update, and the plain content is handed back.
//
// When the core cannot run (the app is in the front and holds the folder, Antenna is locked, the phone has not been
// unlocked since it started) or the time runs out, the notification is the push's own "New message".
import Foundation
import Intents
import UIKit
import UserNotifications

final class NotificationService: UNNotificationServiceExtension {
  private let lock = NSLock()
  private var handler: ((UNNotificationContent) -> Void)?
  private var original: UNNotificationContent?

  override func didReceive(
    _ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
  ) {
    lock.lock()
    handler = contentHandler
    original = request.content
    lock.unlock()
    // The verification push carries a code for the app, not a message
    if request.content.userInfo["c"] != nil {
      finish(request.content)
      return
    }
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let (notices, hidden, pictures) = Self.run()
      guard let self = self else { return }
      // A call that is over: its ringing notification and its alarm go
      let over = notices.filter { $0.kind == "missed_call" }.compactMap { $0.id }
      if !over.isEmpty { Self.takeAway(calls: over) }
      for id in over { if let uuid = AntennaAlarmId.uuid(id) { AntennaRingStop.stopAlarm(uuid) } }
      // Only messages of blocked contacts, or group items nobody reads: an empty notification, which iOS does not show
      if notices.isEmpty && hidden > 0 {
        self.finish(UNMutableNotificationContent())
        return
      }
      let content = self.content(notices, pictures: pictures, original: request.content)
      // Family's ring: an alarm too, through silent mode (iOS 26 and later), before the notification is handed back
      let rings = notices.filter { $0.level == "ring" && $0.id != nil }
      if rings.isEmpty {
        self.finish(content)
        return
      }
      Task {
        for n in rings { await Self.alarm(for: n) }
        self.finish(content)
      }
    }
  }

  // The time is up: the push's own text.
  override func serviceExtensionTimeWillExpire() {
    lock.lock()
    let c = original
    lock.unlock()
    if let c = c { finish(c) }
  }

  private func finish(_ content: UNNotificationContent) {
    lock.lock()
    let h = handler
    handler = nil
    lock.unlock()
    h?(content)
  }

  typealias Notice = AntennaNotices.Notice

  /// The key of a call's notification: the call's ID, so its end can take the ringing notification away.
  static let callKey = AntennaNotices.callKey

  /// The core's run: its notices, how many items it took in silence (messages of blocked contacts, group items nobody
  /// reads), and the photos the notices show; none when it could not run.
  static func run() -> ([Notice], Int, [String: Data]) {
    // 20 s of work at most: iOS gives about 30; the core waits up to 10 of them for the app to give the folder up
    let r = AntennaNotices.run(deadlineMs: 20_000)
    return (r.notices, r.hidden + r.quiet, r.pictures)
  }

  /// The notification for the notices: the last one is the push's own, the earlier ones are added before it. Each
  /// that names its contact comes from them (AntennaSender).
  private func content(_ notices: [Notice], pictures: [String: Data], original: UNNotificationContent)
    -> UNNotificationContent
  {
    guard let last = notices.last else { return original }
    var sender = AntennaSender(photos: pictures)
    for n in notices.dropLast() {
      let c = sender.content(Self.content(for: n, base: UNMutableNotificationContent()), for: n)
      UNUserNotificationCenter.current().add(
        UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }
    let base = (original.mutableCopy() as? UNMutableNotificationContent) ?? UNMutableNotificationContent()
    return sender.content(Self.content(for: last, base: base), for: last)
  }

  static func content(for n: Notice, base: UNMutableNotificationContent) -> UNMutableNotificationContent {
    AntennaNotices.content(for: n, base: base)
  }

  /// An AlarmKit alarm for a `ring` notice, named by its wake or call (AntennaAlarm.swift). Nothing before iOS 26, and
  /// nothing when the person has not allowed alarms in the app.
  static func alarm(for n: Notice) async {
    #if canImport(AlarmKit)
      if #available(iOS 26.0, *), let id = n.id, let uuid = AntennaAlarmId.uuid(id) {
        let c = content(for: n, base: UNMutableNotificationContent())
        _ = await AntennaAlarm.ring(
          id: uuid, title: c.body, stop: NSLocalizedString("ALARM_STOP", comment: ""), sos: n.kind == "sos", ask: false)
      }
    #endif
  }

  /// Takes away the delivered notifications of these calls (their ringing ones).
  static func takeAway(calls: [String]) {
    let center = UNUserNotificationCenter.current()
    let wanted = Set(calls)
    let done = DispatchSemaphore(value: 0)
    center.getDeliveredNotifications { list in
      let ids = list.filter { wanted.contains(($0.request.content.userInfo[callKey] as? String) ?? "") }.map {
        $0.request.identifier
      }
      if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
      done.signal()
    }
    _ = done.wait(timeout: .now() + 2)
  }
}

/// A notification as a message from the contact (iOS communication notifications): their name, their picture large and
/// the app's icon small in its corner, grouped as their conversation. Only for a notice that names them; anything that
/// does not work leaves the notification as the core described it.
struct AntennaSender {
  /// The run's photos by id (JPEG).
  let photos: [String: Data]
  /// Pictures made in this run, by notice key: a contact with several messages is read and drawn once.
  private var made: [String: Data?] = [:]

  init(photos: [String: Data]) {
    self.photos = photos
  }

  /// `content` as from the notice's contact, or `content` itself: no name, or iOS refused (the app lacks the
  /// communication notifications entitlement). The interaction is donated only when iOS took the update, so without
  /// the entitlement nothing more than before leaves the extension.
  mutating func content(_ content: UNMutableNotificationContent, for n: AntennaNotices.Notice)
    -> UNNotificationContent
  {
    guard let name = n.title, !name.isEmpty, let thread = n.thread else { return content }
    let image = picture(for: n).map { INImage(imageData: $0) }
    // The conversation's key is the thread (a hash of the link, never the link itself): stable, and the same as the
    // notification's `threadIdentifier`
    // A contact's agent is named as its chat is ("Anna · Helper"); a group's message names the group too, which iOS
    // shows as the conversation's name
    let shown = n.agent == nil ? name : AntennaNotices.title(for: n)
    let person = INPerson(
      personHandle: INPersonHandle(value: thread, type: .unknown), nameComponents: nil, displayName: shown,
      image: image, contactIdentifier: nil, customIdentifier: thread)
    let group = n.group.flatMap { $0.isEmpty ? nil : INSpeakableString(spokenPhrase: $0) }
    let intent = INSendMessageIntent(
      recipients: nil, outgoingMessageType: .outgoingMessageText, content: content.body, speakableGroupName: group,
      conversationIdentifier: thread, serviceName: nil, sender: person, attachments: nil)
    if let image = image { intent.setImage(image, forParameterNamed: \.sender) }
    let updated: UNNotificationContent
    do {
      updated = try content.updating(from: intent)
    } catch {
      return content
    }
    let interaction = INInteraction(intent: intent, response: nil)
    interaction.direction = .incoming
    interaction.donate(completion: nil)
    return updated
  }

  /// The contact's picture: their checked photo from the run, or their drawn one from the app's assets; nil for none.
  private mutating func picture(for n: AntennaNotices.Notice) -> Data? {
    if let id = n.picture { return photos[id] }
    guard let drawn = n.drawn else { return nil }
    if let known = made[drawn] { return known }
    let png = Self.drawn(drawn)
    made[drawn] = png
    return png
  }

  /// A drawn picture (`set1/fox`) as PNG, from the Flutter assets the app carries
  /// (`assets/avatars/<set>/<animal>-512.webp`, tools/avatars.py); nil when this app does not have it. The id is
  /// checked as the core checks it (letters, digits, `-` and `_`), so it never leaves the avatars folder.
  static func drawn(_ id: String) -> Data? {
    let parts = id.split(separator: "/", omittingEmptySubsequences: false)
    let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-_")
    guard parts.count == 2,
      parts.allSatisfy({ !$0.isEmpty && $0.count <= 32 && $0.unicodeScalars.allSatisfy(allowed.contains) })
    else { return nil }
    // The extension lives in the app's bundle (Runner.app/PlugIns/AntennaNotify.appex), and reads the app's assets
    var app = Bundle.main.bundleURL
    if app.pathExtension == "appex" { app = app.deletingLastPathComponent().deletingLastPathComponent() }
    let file = app.appendingPathComponent(
      "Frameworks/App.framework/flutter_assets/assets/avatars/\(parts[0])/\(parts[1])-512.webp")
    guard let webp = try? Data(contentsOf: file), let image = UIImage(data: webp) else { return nil }
    return image.pngData()
  }
}
