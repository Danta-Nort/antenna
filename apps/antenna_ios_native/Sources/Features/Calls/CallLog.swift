// SPDX-License-Identifier: AGPL-3.0-only
// The call history (lib/state/call_log.dart): the app's own, the core keeps none. The same file and shape as the
// Flutter app (`<app folder>/call-history/call_log.json`, a JSON array, newest first, at most 200), so an upgrade over
// the Flutter build keeps it. A call already in the history merges: answered once stays answered, the first reason and
// duration stay.

import Foundation

struct CallLogEntry: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var linkId: String
    var outgoing: Bool
    var video: Bool
    /// When the call started, Unix ms.
    var atMs: Int64
    var answered: Bool
    /// `ended`, `declined`, `busy`, `no_answer`, `canceled`, `failed` or the app's own.
    var reason: String?
    var durationMs: Int64?

    var missed: Bool { !outgoing && !answered }

    private enum CodingKeys: String, CodingKey {
        case id, outgoing, video, answered, reason
        case linkId = "link_id", atMs = "at_ms", durationMs = "duration_ms"
    }

    init(id: String, linkId: String, outgoing: Bool, video: Bool, atMs: Int64, answered: Bool, reason: String? = nil,
         durationMs: Int64? = nil) {
        self.id = id
        self.linkId = linkId
        self.outgoing = outgoing
        self.video = video
        self.atMs = atMs
        self.answered = answered
        self.reason = reason
        self.durationMs = durationMs
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        linkId = try c.decode(String.self, forKey: .linkId)
        outgoing = try c.decodeIfPresent(Bool.self, forKey: .outgoing) ?? false
        video = try c.decodeIfPresent(Bool.self, forKey: .video) ?? false
        atMs = try c.decode(Int64.self, forKey: .atMs)
        answered = try c.decodeIfPresent(Bool.self, forKey: .answered) ?? false
        reason = try c.decodeIfPresent(String.self, forKey: .reason)
        durationMs = try c.decodeIfPresent(Int64.self, forKey: .durationMs)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(linkId, forKey: .linkId)
        try c.encode(outgoing, forKey: .outgoing)
        try c.encode(video, forKey: .video)
        try c.encode(atMs, forKey: .atMs)
        try c.encode(answered, forKey: .answered)
        try c.encodeIfPresent(reason, forKey: .reason)
        try c.encodeIfPresent(durationMs, forKey: .durationMs)
    }
}

/// The history in memory, saved to `file` on every change (none: memory only, tests and previews).
@MainActor
@Observable
final class CallLog {
    static let max = 200
    static let folder = "call-history"

    private(set) var entries: [CallLogEntry] = []
    @ObservationIgnored private let file: URL?

    init(file: URL?) {
        self.file = file
        if let file, let data = try? Data(contentsOf: file),
           let list = try? JSONDecoder().decode([CallLogEntry].self, from: data) {
            for e in list { merge(e) }
        }
    }

    /// The history file in the app's data folder (`<folder>/call-history/call_log.json`, as the Flutter app).
    static func file(in appFolder: URL) -> URL {
        appFolder.appendingPathComponent(folder, isDirectory: true).appendingPathComponent("call_log.json")
    }

    func record(_ e: CallLogEntry) {
        merge(e)
        save()
    }

    func forget(_ id: String) {
        entries.removeAll { $0.id == id }
        save()
    }

    /// The calls with one contact, oldest first (the chat's call lines).
    func with(_ linkId: String) -> [CallLogEntry] { entries.reversed().filter { $0.linkId == linkId } }

    private func merge(_ e: CallLogEntry) {
        if let i = entries.firstIndex(where: { $0.id == e.id }) {
            let old = entries[i]
            entries[i] = CallLogEntry(id: e.id, linkId: old.linkId, outgoing: old.outgoing, video: old.video,
                                      atMs: old.atMs, answered: old.answered || e.answered,
                                      reason: old.reason ?? e.reason, durationMs: old.durationMs ?? e.durationMs)
        } else {
            entries.insert(e, at: 0)
            entries.sort { $0.atMs > $1.atMs }
            if entries.count > Self.max { entries.removeLast(entries.count - Self.max) }
        }
    }

    private func save() {
        guard let file else { return }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(entries)
            try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            NSLog("antenna calls: the call history was not saved: %@", (error as NSError).domain)
        }
    }
}
