// SPDX-License-Identifier: AGPL-3.0-only
// A photo, video, voice, circle or file message in the conversation: the media area's `MediaBubbleContent` over the
// chat's `MediaStore` (the core's record of the file: its state, its description, where it is saved). Until the record
// is known the bubble is drawn from the message itself (its history line and the group file's width and height), at the
// size the record will have, so nothing in the list moves when the picture arrives.

import SwiftUI

struct MediaBubble: View {
    let message: ChatMessage
    @Environment(\.mediaStore) private var store

    var body: some View {
        MediaBubbleContent(item: item, gallery: store?.gallery)
            .environment(\.mediaBare, true)
    }

    private var item: MediaItem {
        if !message.album.isEmpty { return MediaAlbums.item([message] + message.album, store: store) }
        if let f = store?.file(forMessage: message.id) ?? message.file?.id.flatMap({ store?.files[$0] }) {
            return MediaItem.of(f)
        }
        return MediaItem.of(MediaFile(message: message, trusted: store?.trusted ?? false))
    }
}

extension MediaFile {
    /// A file message the store has no record of (yet): from the history line or the group message's file.
    init(message m: ChatMessage, trusted: Bool) {
        let meta = m.file ?? ChatMessage.parseFileLine(m.text)
        let info = FileInfo(
            id: meta.id ?? m.id, contact: "", linkId: "", direction: m.outgoing ? "out" : "in", name: meta.name,
            size: Int64(meta.size), senderMime: meta.mime, senderVerdict: "", state: m.outgoing ? "sent" : "offered",
            blake3: "", messageId: m.id, createdMs: Int64(m.at.timeIntervalSince1970 * 1000))
        self.init(info, trusted: trusted)
        if let w = meta.width, let h = meta.height, w > 0, h > 0 {
            width = w
            height = h
        }
        durationMs = meta.durationMs.map { Int64($0) }
    }
}
