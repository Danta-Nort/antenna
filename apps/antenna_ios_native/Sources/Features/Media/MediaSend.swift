// SPDX-License-Identifier: AGPL-3.0-only
// Sending photos, videos, files, voice messages and video circles, as the Flutter app does it (lib/host/
// outgoing_staging.dart, smaller_media.dart, voice_notes.dart, video_notes.dart, sent_files.dart):
// 1. The item is copied into the app's outgoing folder (`OutgoingStaging`: a folder of its own per copy, protected
//    `completeUnlessOpen`, so a send started before the phone locks still finishes; nothing else reads it).
// 2. A photo or video loses where it was taken (MediaPrivacy, D-170 item 9) — the copy, never the person's file; a pick
//    or a camera take has lost it already (MediaCopy, CameraCapture), a file from Files loses it here. "Smaller"
//    makes the smaller copy (MediaSmaller, D-159); "Original" sends the bytes as they are.
// 3. `share_file` (a contact) or `group_send_file` (a group) hands the path to the core, which checks and encrypts it.
// 4. `file_media` tells the contact what it looks like (D-165): a photo's or video's shown size, a video's length and a
//    poster of at most 32 KiB; a voice message's length, its 64-sample waveform and, when the experimental setting is
//    on, its words (D-223). A group's file carries its size and poster in `group_send_file` itself.
// 5. What the chat shows of it later is kept where the Flutter app keeps it (SentMedia: a photo's preview PNG, a video's
//    or voice message's take with its length and waveform, a document's copy), so it is there after a restart, after
//    the upgrade from the Flutter build and after a downgrade; the staged copy is deleted. A caption follows the album as the next text message (T-29).

import Foundation
import UIKit
import UniformTypeIdentifiers

/// The app's outgoing folder: copies about to be sent.
enum OutgoingStaging {
    /// Set by the app at start to the data folder's `outgoing` (the Flutter build: next to the core's folder).
    nonisolated(unsafe) static var root: URL = SentMedia.shared.app.appendingPathComponent("outgoing", isDirectory: true)

    /// A new folder of its own for one copy, protected while the phone is locked.
    static func folder() throws -> URL {
        let dir = root.appendingPathComponent(UUID().uuidString.lowercased(), isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUnlessOpen])
        return dir
    }

    /// A copy of [source] in a folder of its own, under [name] (its own name by default).
    static func stage(_ source: URL, name: String? = nil) throws -> URL {
        let dest = try folder().appendingPathComponent(name ?? source.lastPathComponent)
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        try FileManager.default.copyItem(at: source, to: dest)
        try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUnlessOpen], ofItemAtPath: dest.path)
        return dest
    }

    /// Deletes a staged copy with its folder; nothing outside the outgoing folder.
    static func drop(_ url: URL) {
        let dir = url.deletingLastPathComponent()
        guard dir.deletingLastPathComponent().standardizedFileURL == root.standardizedFileURL else { return }
        try? FileManager.default.removeItem(at: dir)
    }

    /// Copies older than a day: by then each was sent or dropped.
    static func sweep() { MediaCopy.sweep(root) }
}

/// One item the person picked, took or attached, about to be sent.
struct OutgoingItem: Identifiable, Hashable, Sendable {
    var id = UUID()
    /// The file (a copy of the app's own: a pick, a camera take, a staged file).
    var url: URL
    /// The name the contact sees.
    var name: String
    var kind: Kind

    enum Kind: Hashable, Sendable { case photo, video, file }

    init(url: URL, name: String? = nil) {
        self.url = url
        self.name = name ?? url.lastPathComponent
        let type = UTType(filenameExtension: url.pathExtension) ?? .data
        kind = type.conforms(to: .movie) ? .video : type.conforms(to: .image) ? .photo : .file
    }
}

/// What a photo or video looks like for its placeholder at the contact's (`file_media`).
struct MediaLook: Sendable {
    var width: Int
    var height: Int
    var durationMs: Int64?
    var posterBase64: String?

    /// The shown size, length and a poster of at most 32 KiB (the longest side 320 px), from the owner's own file.
    static func of(_ url: URL, video: Bool) async -> MediaLook? {
        guard let r = await MediaLoader.ownRender(url, max: 320, video: video) else { return nil }
        var poster = r.jpeg
        if poster.count > 32 * 1024, let img = UIImage(data: poster)?.jpegData(compressionQuality: 0.5) { poster = img }
        return MediaLook(
            width: r.width, height: r.height, durationMs: r.durationMs.map(Int64.init),
            posterBase64: poster.count <= 32 * 1024 ? poster.base64EncodedString() : nil)
    }
}

/// Sends what the media screens made.
@MainActor
enum MediaSender {
    /// The owner's choice in Settings: photos and videos go as they are (`true`, the default) or as smaller copies.
    static var originalByDefault: Bool {
        UserDefaults.standard.object(forKey: "antenna.media.original") as? Bool ?? true
    }

    /// Sends [items] in order (photos together are one album at the contact's), then [caption] as the next message.
    /// Returns the files the core recorded, in order; an item that failed is left out and its error returned.
    @discardableResult
    static func send(
        _ items: [OutgoingItem], caption: String?, original: Bool, to chat: MediaChat, core: any CoreCalling
    ) async -> (sent: [FileInfo], failed: [CoreError]) {
        var sent: [FileInfo] = []
        var failed: [CoreError] = []
        for item in items {
            do {
                if let f = try await sendOne(item, original: original, to: chat, core: core) { sent.append(f) }
            } catch let e as CoreError {
                failed.append(e)
            } catch {
                failed.append(CoreError(code: "internal", message: "\(error)"))
            }
        }
        let text = caption?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !text.isEmpty {
            do { try await core.sendCaption(text, to: chat) } catch let e as CoreError { failed.append(e) } catch {}
        }
        return (sent, failed)
    }

    private static func sendOne(
        _ item: OutgoingItem, original: Bool, to chat: MediaChat, core: any CoreCalling
    ) async throws -> FileInfo? {
        var path = try OutgoingStaging.stage(item.url, name: item.name)
        defer { OutgoingStaging.drop(path) }
        let media = item.kind != .file
        if media {
            let type = UTType(filenameExtension: path.pathExtension) ?? .data
            do {
                try await MediaPrivacy.removeLocation(at: path, type: type)
            } catch {
                // The place could not be removed: nothing goes rather than the place
                throw CoreError(code: "location", message: "the location could not be removed")
            }
            if !original {
                do {
                    let smaller = try await MediaSmaller.copy(of: path, into: OutgoingStaging.root)
                    OutgoingStaging.drop(path)
                    path = smaller
                } catch {
                    throw CoreError(code: "smaller", message: tr("filesErrSmaller"))
                }
            }
        }
        let look = media ? await MediaLook.of(path, video: item.kind == .video) : nil
        switch chat {
        case .contact(let contact):
            let f = try await core.shareFile(contact: contact, path: path.path, name: path.lastPathComponent)
            keep(path, kind: item.kind, fileId: f.id, messageId: f.messageId, linkIds: [f.linkId], durationMs: look?.durationMs)
            if let look {
                _ = try? await core.fileMedia(
                    id: f.id, width: look.width, height: look.height, durationMs: look.durationMs,
                    posterBase64: look.posterBase64)
            }
            return f
        case .group(let group):
            let reply = try await core.groupSendFile(
                group: group, path: path.path, name: path.lastPathComponent, original: original, width: look?.width,
                height: look?.height, durationMs: look?.durationMs, posterBase64: look?.posterBase64)
            if let id = reply["file_id"]?.string ?? reply["id"]?.string {
                // A photo's preview under every member's link, as the Flutter app keeps it; the group's ID only when no
                // member's link is known
                let links = await memberLinks(group, core: core)
                keep(path, kind: item.kind, fileId: id, messageId: nil, linkIds: links.isEmpty ? [group] : links,
                     durationMs: look?.durationMs)
            }
            return nil
        }
    }

    /// The links of [group]'s members (`group_list`), as the Flutter app's group send collects them.
    static func memberLinks(_ group: String, core: any CoreCalling) async -> [String] {
        guard let groups = try? await core.groupList(),
            let g = groups.first(where: { $0.groupId == group || $0.groupId.hasPrefix(group) })
        else { return [] }
        return g.members.compactMap(\.linkId)
    }

    /// What the chat shows of a sent file later, in the Flutter app's folders (SentMedia).
    private static func keep(
        _ path: URL, kind: OutgoingItem.Kind, fileId: String, messageId: String?, linkIds: [String], durationMs: Int64?
    ) {
        let sent = SentMedia.shared
        switch kind {
        case .photo:
            sent.keepPreview(path, linkIds: linkIds, ids: [fileId, messageId].compactMap { $0 })
        case .video:
            // A circle keeps its length too (no waveform), as the Flutter app's recorder does
            let circle = MediaRules.isCircleName(path.lastPathComponent)
            let info = circle ? SentMedia.TakeInfo(durationMs: durationMs ?? 0, waveform: [], transcript: nil) : nil
            sent.keepTake(path, key: messageId ?? fileId, info: info)
        case .file:
            sent.keepDocument(path, fileId: fileId)
        }
    }

    /// A voice message: the take at [url] (in the outgoing folder), its length, loudness and words.
    static func sendVoice(
        _ url: URL, durationMs: Int, levels: [Double], transcript: FileTranscript?, to chat: MediaChat,
        core: any CoreCalling
    ) async throws {
        defer { OutgoingStaging.drop(url) }
        let waveform = MediaRules.waveform(levels)
        switch chat {
        case .contact(let contact):
            let f = try await core.shareFile(contact: contact, path: url.path, name: url.lastPathComponent)
            SentMedia.shared.keepTake(
                url, key: f.messageId ?? f.id,
                info: SentMedia.TakeInfo(durationMs: Int64(durationMs), waveform: waveform, transcript: transcript))
            _ = try? await core.fileMedia(
                id: f.id, width: 0, height: 0, durationMs: Int64(durationMs), waveform: waveform,
                transcript: transcript)
        case .group(let group):
            let reply = try await core.groupSendFile(
                group: group, path: url.path, name: url.lastPathComponent, durationMs: Int64(durationMs))
            if let id = reply["file_id"]?.string ?? reply["id"]?.string {
                SentMedia.shared.keepTake(
                    url, key: id,
                    info: SentMedia.TakeInfo(durationMs: Int64(durationMs), waveform: waveform, transcript: transcript))
            }
        }
    }

    /// A video circle: the take at [url] (in the outgoing folder, square, named `circle-….mp4`).
    static func sendCircle(_ url: URL, to chat: MediaChat, core: any CoreCalling) async throws {
        defer { OutgoingStaging.drop(url) }
        let r = await send([OutgoingItem(url: url)], caption: nil, original: true, to: chat, core: core)
        if let e = r.failed.first { throw e }
    }
}
