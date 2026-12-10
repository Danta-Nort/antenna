// SPDX-License-Identifier: AGPL-3.0-only
// What the app and its Notification Service Extension (ios/AntennaNotify) share (D-164), compiled into both:
//
// - The app group's container: the core's data folder lives in `<group>/Antenna/core`, so the extension can open the
//   node while the app sleeps. One process at a time works in it (the data folder's lock); the app gives the lock up
//   in the background (AntennaPlatform `park`).
// - The device key and the unlock key (AntennaKeychain.swift), shared with the extension through the app group's
//   access group. The device key is readable after the phone's first unlock since it started: the core seals under it
//   only what receiving needs (the device slot). The unlock key is readable only while the phone is unlocked: the core
//   seals the root key under it (the unlock slot), which opens the history (D-164 as amended 2026-12-06). Lock in
//   Settings removes both slots.
// - The owner's choice of what a notification shows (Settings), in the group's defaults.
// - The core's run over the mailboxes (`antenna_nse_run`, D-164) and the notifications it describes
//   ([AntennaNotices]): the extension runs it for every "New message" push, and the app for a call's VoIP push while
//   its own node is parked or not running (D-209, AntennaCalls.swift).
import Foundation
import Security
import UserNotifications

enum AntennaShared {
  /// The app group (Info.plist `AntennaAppGroup`, from the build setting ANTENNA_APP_GROUP).
  static var group: String? {
    guard let g = Bundle.main.object(forInfoDictionaryKey: "AntennaAppGroup") as? String, !g.isEmpty else { return nil }
    return g
  }

  /// `<group container>/Antenna`, or nil when this build has no app group (its entitlement or profile is missing).
  static func folder() -> URL? {
    guard let g = group,
      let c = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: g)
    else { return nil }
    return c.appendingPathComponent("Antenna", isDirectory: true)
  }

  /// The core's data folder in the group's container.
  static func coreFolder() -> URL? {
    folder()?.appendingPathComponent("core", isDirectory: true)
  }

  /// What a notification shows: 0 name and message (default), 1 name only, 2 nothing.
  static let previewKey = "notificationPreview"

  static func preview() -> Int32 {
    guard let g = group, let d = UserDefaults(suiteName: g) else { return 0 }
    let v = d.integer(forKey: previewKey)
    return (0...2).contains(v) ? Int32(v) : 0
  }

  static func setPreview(_ v: Int) {
    guard let g = group, let d = UserDefaults(suiteName: g), (0...2).contains(v) else { return }
    d.set(v, forKey: previewKey)
  }

  /// The device key; with `create`, made when there is none (the app, never the extension). nil when the keychain
  /// cannot be read (before the first unlock since the phone started) or this build has no app group.
  static func deviceKey(create: Bool) -> Data? {
    guard let g = group else { return nil }
    return AntennaKeychain.key(.device, group: g, create: create)
  }

  /// The unlock key; with `create`, made when there is none (the app, never the extension). nil while the phone is
  /// locked, or in a build without the app group.
  static func unlockKey(create: Bool) -> Data? {
    guard let g = group else { return nil }
    return AntennaKeychain.key(.unlock, group: g, create: create)
  }
}

/// One run of the core over the phone's mailboxes and the notifications it describes (D-164, D-209).
enum AntennaNotices {
  /// One message as the core described it.
  struct Notice: Sendable {
    let title: String?
    let kind: String?
    let text: String?
    let thread: String?
    /// `passive`, `active`, `time_sensitive` or `ring` (CONTROL §42); `active` from an older core.
    let level: String
    /// A call's ID (32 hex) or a wake's message ID (64 hex); none from an older core.
    let id: String?
    /// A video call.
    let video: Bool
    /// The contact's photo, by its id in the run's `pictures`, on a notice that names them; none from an older core.
    var picture: String? = nil
    /// The contact's drawn picture (`set1/fox`) when they have no photo; none from an older core.
    var drawn: String? = nil
    /// The group the message was written in: the title is "<title> in <group>", or the group alone.
    var group: String? = nil
    /// The contact's agent that wrote it: the title is "<title> · <agent>", as the agent's chat is called.
    var agent: String? = nil
    /// A file's name (`file`).
    var name: String? = nil
    /// A voice message's length (`voice`), or a video message's (`video` with [videoNote]), when known.
    var durationMs: Int? = nil
    /// A `video` that is a video message (D-213, the core's `video_note` mark): "Video message", not "Video".
    var videoNote: Bool = false
  }

  /// What a run found: `done`, `busy` (the app's node or another run holds the data folder), `locked` (no device
  /// slot: Antenna is locked, or the phone was not unlocked since it started), or `none` (no app group or key here).
  struct Run: Sendable {
    let outcome: String
    let notices: [Notice]
    let hidden: Int
    /// Group items nobody reads (a read mark, a membership change, a muted group's message): with no notices and
    /// these, nothing is shown, as for `hidden`.
    var quiet: Int = 0
    /// The photos the notices show, by id: each a JPEG the core made from a contact's checked picture (a few tens of
    /// KB, once per contact).
    var pictures: [String: Data] = [:]
  }

  /// The key of a call's notification: the call's ID, so its end can take the ringing notification away.
  static let callKey = "antenna_call"

  /// The core's run, at most `deadlineMs` of work: under the data folder's lock, one read of every mailbox, the texts
  /// committed, the rest spooled for the app.
  static func run(deadlineMs: Int64) -> Run {
    guard let dir = AntennaShared.coreFolder(), let key = AntennaShared.deviceKey(create: false) else {
      return Run(outcome: "none", notices: [], hidden: 0)
    }
    // The phone unlocked: the run opens the history and commits; locked, it reads for the notification only
    if var unlock = AntennaShared.unlockKey(create: false) {
      unlock.withUnsafeBytes { raw in
        if let p = raw.bindMemory(to: UInt8.self).baseAddress {
          _ = antenna_nse_unlock_key(p, Int64(raw.count))
        }
      }
      unlock.resetBytes(in: 0..<unlock.count)
    }
    var out: UnsafeMutablePointer<UInt8>?
    let len: Int64 = key.withUnsafeBytes { raw in
      guard let k = raw.bindMemory(to: UInt8.self).baseAddress else { return -1 }
      return antenna_nse_run(dir.path, k, Int64(raw.count), AntennaShared.preview(), deadlineMs, &out)
    }
    guard len > 0, let bytes = out else { return Run(outcome: "none", notices: [], hidden: 0) }
    let data = Data(bytes: bytes, count: Int(len))
    antenna_mobile_free(bytes, len)
    guard let report = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      return Run(outcome: "none", notices: [], hidden: 0)
    }
    let hidden = (report["hidden"] as? NSNumber)?.intValue ?? 0
    let list = report["notices"] as? [[String: Any]] ?? []
    let notices = list.map(notice(from:))
    let pictures = (report["pictures"] as? [String: String] ?? [:]).compactMapValues { Data(base64Encoded: $0) }
    return Run(
      outcome: report["outcome"] as? String ?? "none", notices: notices, hidden: hidden,
      quiet: (report["quiet"] as? NSNumber)?.intValue ?? 0, pictures: pictures)
  }

  /// One notice of the core's report, or of its `notice` event (CONTROL §50): the same fields.
  static func notice(from d: [String: Any]) -> Notice {
    Notice(
      title: d["title"] as? String, kind: d["kind"] as? String, text: d["text"] as? String,
      thread: d["thread"] as? String, level: d["level"] as? String ?? "active", id: d["id"] as? String,
      video: d["video"] as? Bool ?? false, picture: d["picture"] as? String, drawn: d["drawn"] as? String,
      group: d["group"] as? String, agent: d["agent"] as? String, name: d["name"] as? String,
      durationMs: (d["duration_ms"] as? NSNumber)?.intValue, videoNote: d["video_note"] as? Bool ?? false)
  }

  /// The title: who, in which chat. The contact's name; "<name> · <agent>" for their agent's message (as the agent's
  /// chat is called); "<name> in <group>" for a group's message, or the group alone when the author is not a
  /// contact. Empty: iOS shows the app's name.
  static func title(for n: Notice) -> String {
    let name = n.title ?? ""
    if let g = n.group, !g.isEmpty {
      return name.isEmpty ? g : String(format: NSLocalizedString("NOTIFY_IN_GROUP", comment: ""), name, g)
    }
    if let a = n.agent, !a.isEmpty, !name.isEmpty {
      return String(format: NSLocalizedString("NOTIFY_AGENT", comment: ""), name, a)
    }
    return name
  }

  /// "0:07": a voice message's length, as the chat list says it (`durationLabel` in the app).
  static func length(_ ms: Int) -> String {
    let s = max(0, ms) / 1000
    return s >= 3600
      ? String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
  }

  /// The extension a file's title leaves out (D-220): the same pattern as `fileTitleExtension` in the app
  /// (lib/state/file_title.dart; test/unit/file_title_test.dart keeps them equal).
  static let fileTitleExtension = #"(\.tar)?\.(?=[0-9]*[A-Za-z])[A-Za-z0-9]{1,5}$"#

  /// The most characters of a name shown (`fileNameShownMax` in the app, as the core's `escape_visible(name, 300)`).
  static let fileNameShownMax = 300

  /// Characters nobody sees or that change how the text around them is drawn: shown escaped (`fileNameHidden` in the
  /// app; test/unit/file_title_test.dart keeps them equal).
  static let fileNameHidden = #"[\p{Cc}\p{Cf}\p{Co}\p{Zl}\p{Zp}\u034F\u115F\u1160\u17B4\u17B5\u180B-\u180F\u3164\uFE00-\uFE0F\uFFA0\uFDD0-\uFDEF\uFFF0-\uFFF8\uFFFE\uFFFF]"#

  /// Blanks that are not a space, characters that pass for a dot, escapes: a name with one stays whole
  /// (`fileTitleKeepWhole` in the app).
  static let fileTitleKeepWhole = #"[\u00A0\u1680\u2000-\u200A\u202F\u205F\u3000\u2800\u00B7\u0387\u0589\u06D4\u0660\u06F0\u0701\u0702\u1427\u16EB\u2024\u2027\u2219\u22C5\u2E31\u2E33\u3002\u30FB\uA4F8\uA60E\uFE52\uFF0E\uFF61\uFF65]|\\u\{[0-9a-fA-F]+\}"#

  /// The end of a title that is no letter or digit, looked past for a second extension (`fileTitleTail` in the app).
  static let fileTitleTail = #"[^\p{L}\p{N}]+$"#

  private static let hiddenScalar = try? NSRegularExpression(pattern: fileNameHidden)

  /// A name as it may be drawn: every hidden character as `\u{…}`, at most `fileNameShownMax` characters. Without
  /// the pattern (it always compiles; a test runs it) every character outside printable ASCII is escaped.
  static func fileNameShown(_ name: String) -> String {
    var out = ""
    for (i, s) in name.unicodeScalars.enumerated() {
      if i >= fileNameShownMax { break }
      let one = String(s)
      let hidden =
        hiddenScalar.map { $0.firstMatch(in: one, range: NSRange(location: 0, length: one.utf16.count)) != nil }
        ?? !(0x20...0x7E).contains(s.value)
      if hidden {
        out += "\\u{" + String(s.value, radix: 16) + "}"
      } else {
        out.unicodeScalars.append(s)
      }
    }
    return out
  }

  /// A file's name as people read it: without its extension. Stays whole: a name left empty (`.env`) or without one,
  /// one with a second extension under the first (`invoice.pdf.exe`, `invoice.pdf).exe`) or with a character of
  /// `fileTitleKeepWhole`.
  static func fileTitle(_ name: String) -> String {
    let n = fileNameShown(name).trimmingCharacters(in: .whitespacesAndNewlines)
    if n.range(of: fileTitleKeepWhole, options: .regularExpression) != nil { return n }
    guard let r = n.range(of: fileTitleExtension, options: .regularExpression) else { return n }
    let stem = String(n[..<r.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    let bare = stem.replacingOccurrences(of: fileTitleTail, with: "", options: .regularExpression)
    if stem.isEmpty || bare.range(of: fileTitleExtension, options: .regularExpression) != nil { return n }
    return stem
  }

  static func content(for n: Notice, base: UNMutableNotificationContent) -> UNMutableNotificationContent {
    let generic = NSLocalizedString("NEW_MESSAGE", comment: "")
    let name = n.title ?? ""
    base.title = title(for: n)
    // The same words as the chat list's row for each kind (`fileWords` in the app)
    switch n.kind {
    case "text": base.body = n.text ?? generic
    case "photo": base.body = NSLocalizedString("NOTIFY_PHOTO", comment: "")
    case "video" where n.videoNote:
      let note = NSLocalizedString("NOTIFY_VIDEO_NOTE", comment: "")
      base.body = n.durationMs.map { $0 > 0 ? "\(note) \(length($0))" : note } ?? note
    case "video": base.body = NSLocalizedString("NOTIFY_VIDEO", comment: "")
    case "voice":
      let voice = NSLocalizedString("NOTIFY_VOICE", comment: "")
      base.body = n.durationMs.map { $0 > 0 ? "\(voice) \(length($0))" : voice } ?? voice
    case "file":
      if let file = n.name.map(fileTitle), !file.isEmpty {
        base.body = String(format: NSLocalizedString("NOTIFY_FILE_NAMED", comment: ""), file)
      } else {
        base.body = NSLocalizedString("NOTIFY_FILE", comment: "")
      }
    case "request": base.body = NSLocalizedString("NOTIFY_REQUEST", comment: "")
    case "message_request": base.body = NSLocalizedString("NOTIFY_MESSAGE_REQUEST", comment: "")
    case "ok":
      base.body =
        name.isEmpty
        ? NSLocalizedString("NOTIFY_OK_ANY", comment: "") : String(format: NSLocalizedString("NOTIFY_OK", comment: ""), name)
    // A wake or an SOS (CONTROL §42): who and why, also when the owner's choice hides the name
    case "wake", "sos":
      let sos = n.kind == "sos"
      if name.isEmpty {
        base.body = NSLocalizedString(sos ? "NOTIFY_SOS_ANY" : "NOTIFY_WAKE_ANY", comment: "")
      } else {
        base.body = String(format: NSLocalizedString(sos ? "NOTIFY_SOS" : "NOTIFY_WAKE", comment: ""), name)
      }
    // A call that rang through the history (PROTOCOL §26.9): who calls, or who called
    case "call", "missed_call":
      let missed = n.kind == "missed_call"
      let key = (missed ? "NOTIFY_MISSED_CALL" : "NOTIFY_CALL") + (n.video ? "_VIDEO" : "") + (name.isEmpty ? "_ANY" : "")
      base.body = name.isEmpty ? NSLocalizedString(key, comment: "") : String(format: NSLocalizedString(key, comment: ""), name)
      if let id = n.id { base.userInfo[callKey] = id }
    default: base.body = generic
    }
    base.threadIdentifier = n.thread ?? "antenna"
    switch n.level {
    case "passive":
      base.interruptionLevel = .passive
      base.sound = nil
    case "time_sensitive":
      base.interruptionLevel = .timeSensitive
      base.sound = .default
    case "ring":
      base.interruptionLevel = .timeSensitive
      base.sound = .defaultRingtone
    default:
      base.interruptionLevel = .active
      base.sound = .default
    }
    // A call that rings sounds like one at every level that has a sound
    if n.kind == "call" && base.sound != nil { base.sound = .defaultRingtone }
    return base
  }
}
