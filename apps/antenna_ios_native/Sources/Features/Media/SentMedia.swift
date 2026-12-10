// SPDX-License-Identifier: AGPL-3.0-only
// What this side keeps of the media it sent, in the Flutter app's own folders, names and formats (UPGRADE.md, "Copies
// of sent files, their previews" and "This side's voice and video messages"), so every photo, video, voice message and
// document sent before the upgrade still shows, and what the native app sends shows after a downgrade too:
// - `<app>/sent-previews/<link id>/<id>.png` — a sent photo's preview: a PNG of at most 1,600 px on its longer side,
//   pixels only, under its file ID and under its offer's message ID (lib/host/sent_previews.dart, files.dart
//   `_keepPreview`). A group's photo under each member's link it is served over, by its file ID (groups.dart
//   `noteGroupFileSent`); an earlier native build put it under the group's ID, which is read too (any link folder).
// - `<app>/sent-files/<file id>/<name>` — a sent document (not a photo or video), for Quick Look (sent_files.dart).
// - `<voice>/sent/<key>.<ext>` — a voice message (`m4a`), a video circle (`mp4`) or a video sent from the gallery or the
//   files (`mov`, `mp4`, `m4v`), and `<voice>/meta/<key>.json` (`{duration_ms, waveform, transcript?}`; an earlier
//   build's `<voice>/sent/<key>.json` is read too): `key` is the offer's message ID, else the file ID
//   (lib/host/voice_notes.dart `VoiceFolder`). A group's file by its file ID.
// `<app>` is the folder beside the core's data (`<group>/Antenna`, or `Application Support/Antenna` without the app
// group); `<voice>` is `Application Support/Antenna/voice` (AntennaPaths.prepare protects both). IDs are the daemon's
// hex; anything else never becomes a path.

import Foundation
import ImageIO
import UniformTypeIdentifiers

struct SentMedia: Sendable {
    /// `<group>/Antenna` (sent-previews, sent-files, outgoing).
    let app: URL
    /// `Application Support/Antenna/voice`.
    let voice: URL

    /// The app's folders, as the Flutter build has them.
    static let shared: SentMedia = {
        let support = (try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        let mine = support.appendingPathComponent("Antenna", isDirectory: true)
        return SentMedia(app: AntennaShared.folder() ?? mine, voice: mine.appendingPathComponent("voice", isDirectory: true))
    }()

    /// The largest side of a preview (sent_previews.dart `maxSide`).
    static let previewSide = 1600
    static let videoExts = ["mov", "mp4", "m4v"]

    static func fileID(_ s: String) -> Bool { hex(s, 16...128) }
    static func key(_ s: String) -> Bool { hex(s, 8...128) }
    private static func hex(_ s: String, _ n: ClosedRange<Int>) -> Bool {
        n.contains(s.count) && s.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }

    private var fm: FileManager { .default }
    private func exists(_ u: URL) -> Bool { fm.fileExists(atPath: u.path) }

    // MARK: Reading

    /// A sent document's copy: the one file in `sent-files/<file id>/`.
    func document(_ fileId: String) -> URL? {
        guard Self.fileID(fileId) else { return nil }
        let dir = app.appendingPathComponent("sent-files/\(fileId)", isDirectory: true)
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path).filter({ !$0.hasPrefix(".") }), names.count == 1
        else { return nil }
        return dir.appendingPathComponent(names[0])
    }

    /// A sent photo's preview PNG, under any of [ids] (file ID, message ID); in [linkId]'s folder, or in any link's
    /// when the link is not known (a file the core keeps no record of).
    func preview(linkId: String, ids: [String]) -> URL? {
        let ids = ids.filter(Self.fileID)
        guard !ids.isEmpty else { return nil }
        let root = app.appendingPathComponent("sent-previews", isDirectory: true)
        var links = [linkId].filter(Self.fileID)
        if links.isEmpty {
            links = ((try? fm.contentsOfDirectory(atPath: root.path)) ?? []).filter(Self.fileID)
        }
        for l in links {
            for id in ids {
                let u = root.appendingPathComponent("\(l)/\(id).png")
                if exists(u) { return u }
            }
        }
        return nil
    }

    /// A sent voice message, video circle or video, under any of [keys] (message ID, file ID).
    func take(_ keys: [String]) -> URL? {
        for k in keys where Self.key(k) {
            for ext in ["m4a"] + Self.videoExts {
                let u = voice.appendingPathComponent("sent/\(k).\(ext)")
                if exists(u) { return u }
            }
        }
        return nil
    }

    /// A sent voice message's length, waveform and words, under any of [keys].
    struct TakeInfo: Equatable, Sendable {
        var durationMs: Int64
        var waveform: [Int]
        var transcript: FileTranscript?
    }

    func takeInfo(_ keys: [String]) -> TakeInfo? {
        for k in keys where Self.key(k) {
            for p in ["meta/\(k).json", "sent/\(k).json"] {
                guard let data = try? Data(contentsOf: voice.appendingPathComponent(p)),
                    let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                    let ms = (j["duration_ms"] as? NSNumber)?.int64Value
                else { continue }
                let wave = (j["waveform"] as? [NSNumber])?.map(\.intValue) ?? []
                var words: FileTranscript?
                if let t = j["transcript"] as? [String: Any], let text = t["text"] as? String, let lang = t["lang"] as? String {
                    words = FileTranscript(text: text, lang: lang)
                }
                return TakeInfo(durationMs: ms, waveform: wave, transcript: words)
            }
        }
        return nil
    }

    // MARK: Writing (the same layout, so a downgrade keeps them too)

    /// Keeps a sent document as `sent-files/<file id>/<name>` (a copy; the staged file goes on its own).
    @discardableResult
    func keepDocument(_ source: URL, fileId: String) -> URL? {
        guard Self.fileID(fileId) else { return nil }
        let dir = app.appendingPathComponent("sent-files/\(fileId)", isDirectory: true)
        return copy(source, to: dir.appendingPathComponent(source.lastPathComponent))
    }

    /// Keeps a sent photo's preview, a PNG of at most 1,600 px made from [source] (pixels only), under every one of
    /// [ids] in [linkId]'s folder.
    @discardableResult
    func keepPreview(_ source: URL, linkId: String, ids: [String]) -> Bool {
        keepPreview(source, linkIds: [linkId], ids: ids)
    }

    /// The same preview in each of [linkIds]' folders (a group's photo: every member's link), made once.
    @discardableResult
    func keepPreview(_ source: URL, linkIds: [String], ids: [String]) -> Bool {
        let links = Array(Set(linkIds.filter(Self.fileID))).sorted()
        guard !links.isEmpty, let png = Self.previewPNG(source) else { return false }
        var kept = false
        for link in links where store(png, linkId: link, ids: ids) { kept = true }
        return kept
    }

    private func store(_ png: Data, linkId: String, ids: [String]) -> Bool {
        let dir = app.appendingPathComponent("sent-previews/\(linkId)", isDirectory: true)
        var kept = false
        for id in Set(ids) where Self.fileID(id) {
            let to = dir.appendingPathComponent("\(id).png")
            let tmp = dir.appendingPathComponent(".\(id).\(UUID().uuidString).tmp")
            do {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                try png.write(to: tmp)
                if exists(to) { try fm.removeItem(at: to) }
                try fm.moveItem(at: tmp, to: to)
                kept = true
            } catch {
                try? fm.removeItem(at: tmp)
            }
        }
        return kept
    }

    /// Keeps a sent voice message, circle or video as `voice/sent/<key>.<ext>`, and a voice message's or circle's
    /// length, waveform and words as `voice/meta/<key>.json`.
    @discardableResult
    func keepTake(_ source: URL, key: String, info: TakeInfo?) -> URL? {
        guard Self.key(key) else { return nil }
        let own = source.pathExtension.lowercased()
        let ext = own == "m4a" ? "m4a" : Self.videoExts.contains(own) ? own : "mov"
        if let info {
            let meta = voice.appendingPathComponent("meta", isDirectory: true)
            var j: [String: Any] = ["duration_ms": info.durationMs, "waveform": info.waveform]
            if let t = info.transcript { j["transcript"] = ["text": t.text, "lang": t.lang] }
            if let data = try? JSONSerialization.data(withJSONObject: j) {
                try? fm.createDirectory(at: meta, withIntermediateDirectories: true)
                try? data.write(to: meta.appendingPathComponent("\(key).json"), options: .atomic)
            }
        }
        return copy(source, to: voice.appendingPathComponent("sent/\(key).\(ext)"))
    }

    /// Forgets what was kept of a sent file (its message was deleted).
    func drop(fileId: String, messageId: String?, linkId: String) {
        let keys = [messageId, fileId].compactMap { $0 }
        if Self.fileID(fileId) { try? fm.removeItem(at: app.appendingPathComponent("sent-files/\(fileId)")) }
        for k in keys where Self.key(k) {
            for ext in ["m4a", "json"] + Self.videoExts { try? fm.removeItem(at: voice.appendingPathComponent("sent/\(k).\(ext)")) }
            try? fm.removeItem(at: voice.appendingPathComponent("meta/\(k).json"))
            if Self.fileID(linkId), Self.fileID(k) {
                try? fm.removeItem(at: app.appendingPathComponent("sent-previews/\(linkId)/\(k).png"))
            }
        }
    }

    private func copy(_ source: URL, to dest: URL) -> URL? {
        do {
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            if exists(dest) { return dest }
            do { try fm.linkItem(at: source, to: dest) } catch { try fm.copyItem(at: source, to: dest) }
            return dest
        } catch {
            return nil
        }
    }

    /// A PNG of at most [previewSide] pixels on its longer side, the orientation applied, no metadata.
    static func previewPNG(_ source: URL) -> Data? {
        guard let src = CGImageSourceCreateWithURL(source as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
            let image = CGImageSourceCreateThumbnailAtIndex(src, 0, MediaShow.thumbnailOptions(previewSide))
        else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, UTType.png.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(dest, image, nil)
        return CGImageDestinationFinalize(dest) ? out as Data : nil
    }
}
