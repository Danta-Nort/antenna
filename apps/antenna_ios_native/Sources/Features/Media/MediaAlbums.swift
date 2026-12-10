// SPDX-License-Identifier: AGPL-3.0-only
// Photos sent together are one album in the conversation (PARITY 52), as the Flutter app's chat draws them
// (lib/ui/chat/chat_view.dart `AlbumRow`, lib/state/media.dart `joinsAlbum`): every photo of a pick is a message of its
// own on the wire (an album is adjacency, no wire field), and the chat folds a run of them into one row. A run is photo
// messages one after another, from the same sender, on the same day, each within two minutes of the one before, at
// most one picker's worth (`MediaRules.albumMax`); anything else between them (a text, a file, a reply, a forwarded
// photo, a deleted one) ends it. The row keeps the first photo's ID (its place in the list does not move as the rest
// arrive) and takes the last one's time and delivery, which the bubble shows over its corner.
//
// A text right after an album is its caption (lib/state/media.dart `captionFollows`, ui/chat/album_caption.dart): the
// same sender, the same day, within two minutes of the last photo. It stays a message of its own (its delivery mark,
// reactions and menu) in the album's group, and its bubble is at least as wide as the photos, so a short caption does
// not hang as a stub under a wide album (`ChatMessage.albumCaption`).
//
// The conversation calls `fold` on the messages it shows and keeps each run's other photos with the first
// (`ChatMessage.album`); its media bubble draws such a row with `item`. Both are pure.

import Foundation

enum MediaAlbums {
    /// A message that can sit in an album: a photo file, as it is, with nothing drawn above it.
    static func isAlbumPhoto(_ m: ChatMessage) -> Bool {
        guard m.isMedia, !m.deleted, m.reply == nil, !m.forwarded, let f = m.file else { return false }
        let mime = f.mime.lowercased()
        if mime.hasPrefix("image/svg") { return false }
        if mime.hasPrefix("image/") { return true }
        // A history line without a type of its own: its name says it
        if mime.isEmpty || mime == "application/octet-stream" { return MediaRules.classOf(name: f.name).isPhoto }
        return false
    }

    /// [next] continues the album [prev] ends: both photos, the same sender, the same day, within two minutes.
    static func joins(_ prev: ChatMessage, _ next: ChatMessage, calendar: Calendar = .current) -> Bool {
        isAlbumPhoto(prev) && isAlbumPhoto(next) && prev.outgoing == next.outgoing && prev.authorID == next.authorID
            && calendar.isDate(prev.at, inSameDayAs: next.at)
            && abs(next.at.timeIntervalSince(prev.at)) * 1000 <= Double(MediaRules.albumGapMs)
    }

    /// [caption] is the caption of the album that [last] ends: a plain text of the same sender, the same day, within
    /// two minutes of the last photo.
    static func captionFollows(_ last: ChatMessage, _ caption: ChatMessage, calendar: Calendar = .current) -> Bool {
        caption.isText && !caption.deleted && caption.reply == nil && !caption.forwarded
            && caption.outgoing == last.outgoing && caption.authorID == last.authorID
            && calendar.isDate(last.at, inSameDayAs: caption.at)
            && abs(caption.at.timeIntervalSince(last.at)) * 1000 <= Double(MediaRules.albumGapMs)
    }

    /// [messages] (oldest first) with every run of photos folded into its first: the others are handed to [keep]
    /// with it (the conversation stores them as `album`) and left out of the list. The first takes the last one's
    /// time, delivery and read mark; a caption right after the run is marked `albumCaption`.
    static func fold(
        _ messages: [ChatMessage], calendar: Calendar = .current,
        keep: (_ lead: inout ChatMessage, _ rest: [ChatMessage]) -> Void
    ) -> [ChatMessage] {
        var out: [ChatMessage] = []
        out.reserveCapacity(messages.count)
        var i = 0
        var captionAfter: ChatMessage?
        while i < messages.count {
            var lead = messages[i]
            if let last = captionAfter { lead.albumCaption = captionFollows(last, lead, calendar: calendar) }
            captionAfter = nil
            var rest: [ChatMessage] = []
            var j = i + 1
            if isAlbumPhoto(lead) {
                var last = lead
                while j < messages.count, rest.count + 1 < MediaRules.albumMax, joins(last, messages[j], calendar: calendar) {
                    last = messages[j]
                    rest.append(last)
                    j += 1
                }
                if !rest.isEmpty {
                    lead.at = last.at
                    lead.delivery = last.delivery
                    lead.readAt = last.readAt
                    keep(&lead, rest)
                    captionAfter = last
                }
            }
            out.append(lead)
            i = j
        }
        return out
    }

    /// The bubble of a folded album: [messages] (the first and the rest, in order), each by the chat's record of its
    /// file when there is one, else from the message itself, at the size the record will have.
    @MainActor
    static func item(_ messages: [ChatMessage], store: MediaStore?) -> MediaItem {
        let files = messages.map { m -> MediaFile in
            if let f = store?.file(forMessage: m.id) ?? m.file?.id.flatMap({ store?.files[$0] }) { return f }
            return MediaFile(message: m, trusted: store?.trusted ?? false)
        }
        return files.count == 1 ? MediaItem.of(files[0]) : .album(files)
    }
}
