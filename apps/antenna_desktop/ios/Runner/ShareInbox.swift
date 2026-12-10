// SPDX-License-Identifier: AGPL-3.0-only
// The share inbox (T-35): where the share extension (ios/AntennaShare) leaves what another app shared, for the app to
// take over (AntennaShareInbox.swift, lib/phone/ios_share.dart), and the names and types the extension and the
// pasteboard reader (AntennaPaste.swift) give what they copy. Compiled into the app and the extension: Foundation
// only, no core and no Flutter (the extension never opens the node).
//
// Layout, in the app group's container: `Antenna/share-inbox/<share>/<n>/<name>`. A share is written under a hidden
// name (`.<uuid>.part`) and renamed to `<ms since 1970>-<uuid>` once every file is in, so the app never sees half of
// one; `<n>` keeps the order the items were shared in and lets two items have the same name. The app moves each file
// out into its outgoing folder and deletes the share; what nobody took is deleted after a day, a share left half
// written after an hour.
//
// The pure parts (types, names, the inbox's order) are checked by RunnerTests and, without a simulator, by
// `swiftc` on a Mac (RunnerTests/ShareInboxCheck/main.swift).
import Foundation
import UniformTypeIdentifiers

enum ShareInbox {
  /// The link the extension opens the app with; the app's link handler never sees it as an invite.
  static let handOffURL = URL(string: "antenna://share")!

  /// At most one album (lib/state/media.dart `albumMax`); the extension's activation rule says the same.
  static let maxItems = 100

  /// A share nobody took is deleted after this long; one left half written (the extension was stopped) sooner.
  static let keep: TimeInterval = 24 * 3600
  static let keepUnfinished: TimeInterval = 3600

  static func isHandOff(_ url: URL) -> Bool {
    url.scheme?.lowercased() == "antenna" && url.host?.lowercased() == "share"
  }

  /// The app group (Info.plist `AntennaAppGroup`, from the build setting ANTENNA_APP_GROUP).
  static var appGroup: String? {
    guard let g = Bundle.main.object(forInfoDictionaryKey: "AntennaAppGroup") as? String, !g.isEmpty else { return nil }
    return g
  }

  /// `<group container>/Antenna/share-inbox`, or nil when this build has no app group.
  static func folder() -> URL? {
    guard let g = appGroup, let c = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: g) else {
      return nil
    }
    return c.appendingPathComponent("Antenna", isDirectory: true)
      .appendingPathComponent("share-inbox", isDirectory: true)
  }

  // MARK: Writing (the extension)

  /// A share being written; nothing in it is seen until [commit].
  struct Draft {
    let inbox: URL
    let folder: URL
    let id: String

    /// The folder for item [n] (created).
    func slot(_ n: Int) throws -> URL {
      let d = folder.appendingPathComponent(String(n), isDirectory: true)
      try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
      return d
    }

    /// Every file is in: the share appears, under a name that sorts it after the ones before it.
    @discardableResult
    func commit(now: Date = Date()) throws -> URL {
      let ms = Int64((now.timeIntervalSince1970 * 1000).rounded(.down))
      let dest = inbox.appendingPathComponent("\(ms)-\(id)", isDirectory: true)
      try FileManager.default.moveItem(at: folder, to: dest)
      return dest
    }

    func discard() {
      try? FileManager.default.removeItem(at: folder)
    }
  }

  static func begin(in inbox: URL) throws -> Draft {
    try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
    let id = UUID().uuidString.lowercased()
    let folder = inbox.appendingPathComponent(".\(id).part", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    return Draft(inbox: inbox, folder: folder, id: id)
  }

  // MARK: Reading (the app)

  /// One shared file: where it is, the name the contact sees, and the share it belongs to (deleted as a whole).
  struct Item: Equatable {
    let path: String
    let name: String
    let share: String
  }

  /// The finished shares, oldest first, each one's files in the order they were shared. Deletes what is too old and
  /// anything that is not a share. Paths are built from [inbox] and the names found, never resolved, so they start
  /// with [inbox]'s own path (the app checks that before it deletes anything).
  static func pending(in inbox: URL, now: Date = Date()) -> [Item] {
    let fm = FileManager.default
    guard let names = try? fm.contentsOfDirectory(atPath: inbox.path) else { return [] }
    var shares: [(ms: Int64, name: String)] = []
    for name in names {
      let entry = inbox.appendingPathComponent(name)
      if name.hasPrefix(".") {
        let modified = (try? fm.attributesOfItem(atPath: entry.path)[.modificationDate] as? Date) ?? now
        if now.timeIntervalSince(modified) > keepUnfinished { try? fm.removeItem(at: entry) }
        continue
      }
      guard let ms = shareTime(name) else {
        try? fm.removeItem(at: entry)
        continue
      }
      if now.timeIntervalSince1970 * 1000 - Double(ms) > keep * 1000 {
        try? fm.removeItem(at: entry)
        continue
      }
      shares.append((ms, name))
    }
    shares.sort { ($0.ms, $0.name) < ($1.ms, $1.name) }
    var out: [Item] = []
    for s in shares {
      let share = inbox.appendingPathComponent(s.name, isDirectory: true)
      let slots = ((try? fm.contentsOfDirectory(atPath: share.path)) ?? []).compactMap { n in Int(n).map { ($0, n) } }
      for (_, slot) in slots.sorted(by: { $0.0 < $1.0 }) {
        let dir = share.appendingPathComponent(slot, isDirectory: true)
        let files = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
        guard let file = files.first else { continue }
        out.append(Item(path: dir.appendingPathComponent(file).path, name: file, share: share.path))
      }
    }
    return out
  }

  /// A finished share's time from its name `<ms>-<uuid>`; nil for anything else.
  static func shareTime(_ name: String) -> Int64? {
    guard let dash = name.firstIndex(of: "-"), let ms = Int64(name[..<dash]), ms > 0,
      !name[name.index(after: dash)...].isEmpty
    else { return nil }
    return ms
  }

  // MARK: Types and names

  /// What an item is copied as.
  enum Source: Equatable {
    /// The bytes of this type (a photo's or video's original, a document).
    case data(UTType)
    /// Only a file's location (a file another app lends): the file itself is copied.
    case fileURL
  }

  /// Among the types an item offers ([registered], in the provider's or the pasteboard's order): a photo or video's
  /// original (MediaPick's rule: HEIC stays HEIC), else the first file type. Text and web links are not files: a shared
  /// caption or link is left out, unless the item is a file (it has a file URL). Nil when the item is none of these.
  static func source(registered: [String]) -> Source? {
    if let media = MediaPick.originalType(registered: registered) { return .data(media) }
    let isFile = registered.contains(UTType.fileURL.identifier)
    for id in registered {
      guard let t = UTType(id), !t.isDynamic, t.conforms(to: .data), !t.conforms(to: .url) else { continue }
      if !isFile && t.conforms(to: .text) { continue }
      return .data(t)
    }
    return isFile ? .fileURL : nil
  }

  /// Whether a pasteboard type is something [source] copies (the pasteboard reader offers Paste for it).
  static func isFileType(_ id: String) -> Bool {
    if id == UTType.fileURL.identifier { return true }
    guard let t = UTType(id), !t.isDynamic else { return false }
    if t.conforms(to: .image) || t.conforms(to: .movie) { return true }
    return t.conforms(to: .data) && !t.conforms(to: .text) && !t.conforms(to: .url)
  }

  /// The name the contact sees: the suggested one (`IMG_0001`, `report`), else [fallback] (the file's own name), path
  /// separators replaced, at most 100 characters before the extension, with the type's extension unless the name
  /// already has one of that type (`IMG_0001.JPG` stays). "photo", "video" or "file" when there is no name.
  static func fileName(suggested: String?, type: UTType?, fallback: String?) -> String {
    let clean: (String?) -> String = { s in
      (s ?? "").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        .replacingOccurrences(of: "\u{0}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
    var base = clean(suggested)
    if base.isEmpty || base.allSatisfy({ $0 == "." }) { base = clean(fallback) }
    if base.isEmpty || base.allSatisfy({ $0 == "." }) {
      base = type.map { $0.conforms(to: .movie) ? "video" : $0.conforms(to: .image) ? "photo" : "file" } ?? "file"
    }
    var ext = (base as NSString).pathExtension
    var stem = ext.isEmpty ? base : (base as NSString).deletingPathExtension
    if let type, !ext.isEmpty, let t = UTType(filenameExtension: ext), !(t.conforms(to: type) || type.conforms(to: t)) {
      // `report.final` shared as a PDF: the dot is part of the name
      stem = base
      ext = ""
    }
    if ext.isEmpty, let preferred = type?.preferredFilenameExtension { ext = preferred }
    if stem.count > 100 { stem = String(stem.prefix(100)) }
    return ext.isEmpty ? stem : "\(stem).\(ext)"
  }

  /// A pasted picture's or video's name, as the computer names a paste (lib/host/outgoing_staging.dart
  /// `stagedImageName`): `image-2026-12-04-153000.heic`, the [n]th of one paste with `-n` (n > 1).
  static func pastedName(type: UTType, at: Date, n: Int, calendar: Calendar = .current) -> String {
    let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: at)
    let two: (Int?) -> String = { String(format: "%02d", $0 ?? 0) }
    let kind = type.conforms(to: .movie) ? "video" : type.conforms(to: .image) ? "image" : "file"
    let stamp = "\(c.year ?? 0)-\(two(c.month))-\(two(c.day))-\(two(c.hour))\(two(c.minute))\(two(c.second))"
    let ext = type.preferredFilenameExtension.map { ".\($0)" } ?? ""
    return "\(kind)-\(stamp)\(n > 1 ? "-\(n)" : "")\(ext)"
  }
}
