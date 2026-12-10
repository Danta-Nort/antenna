// SPDX-License-Identifier: AGPL-3.0-only
// The files of one chat, kept current: the received ones (`files_pending {contact, all}`), the sent ones from the
// core's own record (`files_sent`, D-222), a group's from `group_messages`, then every `file` event of the
// subscription. The conversation asks it for the file behind a history message (`item(forMessage:)`) and the media
// page lists it. A history message whose file the core keeps no record of any more is drawn from its history line
// (`MediaFile(historyLine:)`), never as that line.
// Whose camera photos and videos may be shown from the original (D-165, lib/state/camera_media.dart): a contact at trust
// level 3 or above, or a person the owner keeps Normal, Close or Family from level 2. Read from `contacts` for every
// file by the link it came over (a group's file by its author's link), so a group shows each member's by their own.

import Foundation
import Observation
import SwiftUI

@MainActor @Observable
final class MediaStore {
    let chat: MediaChat
    /// Every file's sender may be shown inline (the fixtures' lab); otherwise each by its link's trust.
    var trusted: Bool
    /// The links (and their labels) whose camera media may be shown from the original, from `contacts`.
    private(set) var trustedLinks: Set<String> = []
    private(set) var files: [String: MediaFile] = [:]
    private(set) var loaded = false
    private var byMessage: [String: String] = [:]
    private var listening: Task<Void, Never>?

    init(chat: MediaChat, trusted: Bool = false) {
        self.chat = chat
        self.trusted = trusted
    }

    /// Every file, newest first.
    var newestFirst: [MediaFile] { files.values.sorted { $0.createdMs > $1.createdMs } }

    func file(forMessage id: String) -> MediaFile? {
        if let fid = byMessage[id] { return files[fid] }
        return files[id]
    }

    /// The bubble of history message [id], or `nil` when it is not a file.
    func item(forMessage id: String) -> MediaItem? {
        file(forMessage: id).map(MediaItem.of)
    }

    /// D-165: trust level 3 and above, or a person kept Normal, Close or Family from level 2.
    nonisolated static func mediaTrusted(level: Int, closeness: String?) -> Bool {
        level >= 3 || (level >= 2 && ["normal", "close", "family"].contains(closeness ?? ""))
    }

    private func readTrust(core: any CoreCalling) async {
        guard let reply = try? await core.contactsList() else { return }
        var links: Set<String> = []
        for c in reply.contacts where Self.mediaTrusted(level: c.trust, closeness: c.closeness) {
            links.insert(c.linkId)
            links.insert(c.label)
        }
        trustedLinks = links
        for (id, f) in files { files[id]?.trusted = trusts(f) }
    }

    private func trusts(_ f: MediaFile) -> Bool {
        trusted || (!f.linkId.isEmpty && trustedLinks.contains(f.linkId))
            || (!f.contact.isEmpty && trustedLinks.contains(f.contact))
    }

    func load(core: any CoreCalling) async {
        await readTrust(core: core)
        var all: [FileInfo] = []
        switch chat {
        case .contact(let c):
            let received = (try? await core.filesPending(contact: c, all: true)) ?? []
            let sent = (try? await core.filesSent(contact: c)) ?? []
            all = received + sent
            for f in all { put(MediaFile(f, trusted: trusted)) }
        case .group(let g):
            let reply = try? await core.groupMessages(group: g)
            let records = (try? await core.filesPending(all: true)) ?? []
            let byId = Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            for m in reply?.messages ?? [] {
                guard let gf = m.file else { continue }
                var f = MediaFile(group: m, file: gf, record: byId[gf.id])
                f.trusted = trusted
                put(f)
            }
        }
        loaded = true
    }

    /// Follows the `file` events until [stop] (or the view goes away).
    func listen(core: any CoreCalling) {
        listening?.cancel()
        listening = Task { [weak self] in
            for await e in core.fileEvents() {
                guard let self else { return }
                // Only this chat's files: a contact's by its link ID (never a name, which the contact may choose);
                // a group's file event carries the member's link, not the group, so a group takes updates only of
                // files it already lists as its own (its viewer never pages into another chat's photos)
                switch self.chat {
                case .contact(let c):
                    guard e.linkId == c || e.file.linkId == c else { continue }
                case .group:
                    guard self.files[e.file.id] != nil else { continue }
                }
                self.put(MediaFile(e.file, trusted: self.trusted))
            }
        }
    }

    func stop() { listening?.cancel() }

    /// The chat's photos and videos, oldest first: what the viewer pages over.
    var gallery: [MediaFile] {
        files.values.filter {
            switch MediaItem.of($0) {
            case .photo, .video: return true
            default: return false
            }
        }
        .sorted { $0.createdMs < $1.createdMs }
    }

    /// A file the chat learnt of otherwise (a send's reply).
    func put(_ f: MediaFile) {
        var f = f
        // A voice message or circle this side sent: its length, waveform and words as it kept them (SentMedia)
        if f.outgoing, f.isVoice || f.isCircle, f.durationMs == nil || (f.isVoice && f.waveform == nil),
            let info = SentMedia.shared.takeInfo([f.messageId, f.id].compactMap { $0 })
        {
            if f.durationMs == nil { f.durationMs = info.durationMs }
            if f.waveform == nil, !info.waveform.isEmpty { f.waveform = info.waveform }
            if f.transcript == nil { f.transcript = info.transcript }
        }
        if let old = files[f.id] {
            // A record without the description keeps the one known before
            if f.width == nil { f.width = old.width; f.height = old.height }
            if f.durationMs == nil { f.durationMs = old.durationMs }
            if f.waveform == nil { f.waveform = old.waveform }
            if f.messageId == nil { f.messageId = old.messageId }
        }
        f.trusted = trusts(f)
        files[f.id] = f
        if let m = f.messageId { byMessage[m] = f.id }
    }
}

extension EnvironmentValues {
    /// The open chat's files, for its media bubbles (the conversation sets it).
    @Entry var mediaStore: MediaStore? = nil
    /// The media is drawn inside the conversation's own bubble: voice and file cards drop their own background.
    @Entry var mediaBare = false
}
