// SPDX-License-Identifier: AGPL-3.0-only
// Drafts per chat and where the person was reading each chat (the Flutter app's lib/state/drafts.dart).
//
// A chat keeps what its composer holds: leaving the chat and coming back finds the text as it was, and so does the
// next start of the app (as Signal and Messages keep drafts). Nothing carries over to another chat. The Flutter app
// keeps drafts only in the window's memory; this app keeps them in one small file beside the core's data with the
// strongest file protection (readable only while the iPhone is unlocked), and `clearAll()` is there for the lock and
// sign-out. The chat list reads `line(for:)` to say "Draft: …" on a chat that has one.
//
// The reading position lives in memory: coming back to a chat that was left in the middle of its history finds the
// same message at the bottom of the screen; a chat left at the end opens at the end.

import Foundation
import Observation

@MainActor
@Observable
final class ChatDrafts {
    static let shared = ChatDrafts()

    /// The text of each chat's composer, by `key(_:)`; only chats with a draft are here.
    private(set) var texts: [String: String] = [:]
    @ObservationIgnored private var saving: Task<Void, Never>?
    @ObservationIgnored private let file: URL?

    init(file: URL? = ChatDrafts.defaultFile) {
        self.file = file
        if ProcessInfo.processInfo.arguments.contains("-chatDraftsReset"), let file {
            try? FileManager.default.removeItem(at: file)
        }
        if let file, let data = try? Data(contentsOf: file),
           let saved = try? JSONDecoder().decode([String: String].self, from: data) {
            texts = saved
        }
    }

    /// `<Application Support>/Antenna/chat-drafts.json`.
    nonisolated static var defaultFile: URL? {
        guard let support = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                         appropriateFor: nil, create: true) else { return nil }
        let dir = support.appendingPathComponent("Antenna", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("chat-drafts.json")
    }

    /// One chat's key: a contact by its link ID, a group by its ID.
    nonisolated static func key(_ c: Conversation) -> String {
        switch c {
        case .contact(let id, _, _): "contact:\(id)"
        case .group(let id, _, _): "group:\(id)"
        }
    }

    // MARK: Read (the chat screen and the chat list)

    func text(for c: Conversation) -> String { texts[Self.key(c)] ?? "" }

    /// A contact's chat by its link ID (the chat list's rows know the link).
    func text(contact linkID: String) -> String { texts["contact:\(linkID)"] ?? "" }
    func text(group id: String) -> String { texts["group:\(id)"] ?? "" }

    func hasDraft(_ c: Conversation) -> Bool { !text(for: c).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// The chat list's preview of a chat with a draft: "Draft: <text in one line>"; nil without one.
    func line(for c: Conversation) -> String? { Self.line(text(for: c)) }
    func line(contact linkID: String) -> String? { Self.line(text(contact: linkID)) }

    nonisolated static func line(_ text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        return tr("listPreviewDraft", ["text": t.replacingOccurrences(of: "\n", with: " ")])
    }

    // MARK: Write (the composer)

    func set(_ text: String, for c: Conversation) {
        let k = Self.key(c)
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
        guard texts[k] != value else { return }
        texts[k] = value
        scheduleSave()
    }

    /// The lock or sign-out: no chat keeps a draft.
    func clearAll() {
        texts = [:]
        saving?.cancel()
        if let file { try? FileManager.default.removeItem(at: file) }
    }

    /// Written now (leaving the chat, the app going to the background).
    func flush() {
        saving?.cancel()
        saving = nil
        write()
    }

    private func scheduleSave() {
        saving?.cancel()
        saving = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            self?.write()
        }
    }

    private func write() {
        guard let file else { return }
        if texts.isEmpty {
            try? FileManager.default.removeItem(at: file)
            return
        }
        guard let data = try? JSONEncoder().encode(texts) else { return }
        try? data.write(to: file, options: [.atomic, .completeFileProtection])
    }
}

/// Where the person was reading a chat when they left it.
struct ReadingPosition: Equatable, Sendable {
    /// The list rested at the newest message.
    var atEnd: Bool
    /// The row at the bottom of the screen (the scroll position's anchor).
    var anchorID: String?
}

@MainActor
enum ChatReading {
    static var positions: [String: ReadingPosition] = [:]
}
