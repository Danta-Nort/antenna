// SPDX-License-Identifier: AGPL-3.0-only
// What a media message is in the chat (PARITY 52, 55, 60, 66, 69): the conversation renders every non-text message
// through `MediaBubbleContent(item:)`, a switch over one photo, an album of any count, a video, a file card, a voice
// message and a video circle. A picture is the picture: it fills its bubble at its own aspect ratio with rounded
// corners, bounded in size, its size reserved from the metadata before any pixel arrives (no jump when it loads).
// Photos sent together are one grid (the first row wider when the count does not divide; more than nine show "+N" on
// the last tile). Any tile opens the viewer over every photo and video of the bubble (or of `gallery`, when the chat
// passes the whole conversation's), with the system's zoom transition from the tile.

import SwiftUI

struct MediaBubbleContent: View {
    let item: MediaItem
    /// What the viewer pages over: the chat's photos and videos in order; the bubble's own when `nil`.
    var gallery: [MediaFile]? = nil
    /// The message time, drawn over a picture's corner.
    var time: String? = nil

    var body: some View {
        switch item {
        case .photo(let f): PhotoBubble(files: [f], gallery: gallery, time: time)
        case .album(let fs): PhotoBubble(files: fs, gallery: gallery, time: time)
        case .video(let f): PhotoBubble(files: [f], gallery: gallery, time: time)
        case .file(let f): FileCard(file: f)
        case .voice(let f): VoiceBubble(file: f)
        case .circle(let f): CircleBubble(file: f)
        }
    }
}

enum MediaLayout {
    /// The widest a picture bubble is.
    static let maxWidth: CGFloat = 264
    /// The tallest a single picture is.
    static let maxHeight: CGFloat = 340
    static let spacing: CGFloat = 2
    static let corner: CGFloat = 18

    /// One picture's size: its own aspect ratio, bounded (very wide and very tall ones are cropped a little).
    static func single(aspect: CGFloat) -> CGSize {
        let a = min(max(aspect, 0.56), 2.4)
        var w = maxWidth
        var h = w / a
        if h > maxHeight {
            h = maxHeight
            w = h * a
        }
        return CGSize(width: w.rounded(), height: h.rounded())
    }
}

/// One photo, a video's poster or an album grid.
struct PhotoBubble: View {
    let files: [MediaFile]
    var gallery: [MediaFile]?
    var time: String?
    @Namespace private var zoom
    @State private var opened: MediaFile?
    @Environment(\.core) private var core

    private var shown: [MediaFile] { Array(files.prefix(MediaRules.albumShown)) }
    private var more: Int { files.count - shown.count }

    var body: some View {
        Group {
            if files.count == 1, let f = files.first {
                let size = MediaLayout.single(aspect: f.aspect)
                tile(f, width: size.width, height: size.height)
            } else {
                grid
            }
        }
        .clipShape(.rect(cornerRadius: MediaLayout.corner))
        .overlay(alignment: .bottomTrailing) {
            if let time {
                Text(time)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(.black.opacity(0.35), in: .capsule)
                    .padding(6)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(files.count > 1 ? "media-album" : "media-photo")
        .fullScreenCover(item: $opened) { f in
            let pages = gallery ?? files
            PhotoViewer(files: pages, start: f.id)
                .navigationTransition(.zoom(sourceID: f.id, in: zoom))
        }
    }

    private var grid: some View {
        let rows = MediaRules.albumRows(shown.count)
        let width = MediaLayout.maxWidth
        var at = 0
        let rowFiles: [[MediaFile]] = rows.map { n in
            defer { at += n }
            return Array(shown[at..<at + n])
        }
        return VStack(spacing: MediaLayout.spacing) {
            ForEach(Array(rowFiles.enumerated()), id: \.offset) { _, row in
                let w = (width - MediaLayout.spacing * CGFloat(row.count - 1)) / CGFloat(row.count)
                let h = row.count == 1 ? (width / min(max(row[0].aspect, 1.2), 2)).rounded() : w.rounded()
                HStack(spacing: MediaLayout.spacing) {
                    ForEach(row) { f in
                        tile(f, width: w, height: h)
                            .overlay {
                                if more > 0, f.id == shown.last?.id {
                                    ZStack {
                                        Color.black.opacity(0.45)
                                        Text("+\(more)").font(.title2.weight(.semibold)).foregroundStyle(.white)
                                    }
                                    .allowsHitTesting(false)
                                    .accessibilityLabel(tr("chatAlbumMore", ["count": more]))
                                }
                            }
                    }
                }
            }
        }
        .frame(width: width)
    }

    private func tile(_ f: MediaFile, width: CGFloat, height: CGFloat) -> some View {
        Button {
            if f.fetchOnTap && !f.outgoing {
                // A limited contact's file waits for the owner's tap (D-174): this tap downloads it
                Task { _ = try? await core.fileFetch(id: f.id) }
            } else {
                opened = f
            }
        } label: {
            MediaPicture(file: f, points: max(width, height))
                .frame(width: width, height: height)
                .overlay { if f.mediaClass == .video { VideoBadge(file: f) } }
                .overlay(alignment: .topTrailing) { StateBadge(file: f) }
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .matchedTransitionSource(id: f.id, in: zoom)
        .accessibilityLabel(tr(f.mediaClass == .video ? "notifyVideo" : "notifyPhoto"))
        .accessibilityIdentifier("media-tile-\(f.id)")
    }
}

/// A video's play button and length over its poster.
struct VideoBadge: View {
    let file: MediaFile

    var body: some View {
        ZStack {
            Image(systemName: "play.fill")
                .font(.title2)
                .foregroundStyle(.white)
                .frame(width: 52, height: 52)
                .glassEffect(.regular, in: .circle)
            if let ms = file.durationMs {
                Text(MediaRules.durationText(ms: ms))
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.black.opacity(0.4), in: .capsule)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(6)
            }
        }
        // A mark over the tile, not a control: the tile's tap opens the video (an interactive glass here took the
        // tap, and a tap on the play mark did nothing)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// A small mark in a picture's corner while it is not here yet: on its way, waiting for a tap, sending.
struct StateBadge: View {
    let file: MediaFile

    var body: some View {
        if let symbol {
            Image(systemName: symbol)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .padding(6)
                .background(.black.opacity(0.4), in: .circle)
                .padding(6)
                .accessibilityLabel(label)
        }
    }

    private var symbol: String? {
        if file.fetchOnTap { return "arrow.down" }
        switch file.state {
        case "offered", "downloaded": return file.outgoing ? nil : "arrow.down.circle.dotted"
        case "checked" where !file.outgoing: return nil
        case "sent": return nil
        default: return nil
        }
    }

    private var label: String {
        file.fetchOnTap ? tr("filesRowNotDownloaded") : tr("filesRowDownloading")
    }
}
