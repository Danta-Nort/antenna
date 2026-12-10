// SPDX-License-Identifier: AGPL-3.0-only
// The pictures of the chat's media, thumbnail first: what is cached shows at once, a small picture next (the daemon's
// rebuilt poster, or a small decode of the owner's own file), the full picture within a few hundred milliseconds. What
// may be decoded follows the out-of-process rule of lib/host/media_show.dart (D-165, D-226):
// - the owner's own file (sent, or about to be): ImageIO and AVFoundation in the app (MediaShow.photo / .video);
// - a contact's still picture (PNG, JPEG, …): only the daemon's safe preview (`file_preview`, a PNG it assembled from
//   the pixels), never the original;
// - a contact's camera photo or video: the original only through Quick Look's thumbnail service, which decodes it in
//   a system process of its own (MediaShow.thumbnail), and only past the gate (saved here, a trusted sender, checked
//   clean and parsed whole); before that only the poster the daemon's check rebuilt (`file_poster`).
// Nothing else of a contact's file is ever decoded here.

import SwiftUI
import UIKit

enum MediaPaths {
    /// The fixtures folder of the fake core: its files' `saved_path` are relative to it.
    static let fixtures: URL? = Bundle.main.url(forResource: "Fixtures", withExtension: nil)

    /// The file on this device for [f]: its saved original, or what this side kept of a sent one (SentMedia: a
    /// document's copy, a video's or voice message's take). A relative path is a fixture's, read only under the fake
    /// core.
    static func local(_ f: MediaFile, core: any CoreCalling, sent: SentMedia = .shared) -> URL? {
        if let p = f.savedPath, !p.isEmpty {
            if p.hasPrefix("/") {
                if FileManager.default.fileExists(atPath: p) { return URL(fileURLWithPath: p) }
            } else if core is FakeCore, let base = fixtures {
                let u = base.appendingPathComponent(p)
                if FileManager.default.fileExists(atPath: u.path) { return u }
            }
        }
        guard f.outgoing else { return nil }
        let keys = [f.messageId, f.id].compactMap { $0 }
        switch f.mediaClass {
        case .picture, .cameraPhoto: return nil
        case .video, .audio: return sent.take(keys) ?? sent.document(f.id)
        default: return sent.document(f.id) ?? sent.take(keys)
        }
    }

    /// A sent photo's preview PNG (SentMedia), when its original is not on this device.
    static func sentPreview(_ f: MediaFile, sent: SentMedia = .shared) -> URL? {
        guard f.outgoing, f.isPhoto else { return nil }
        return sent.preview(linkId: f.linkId, ids: [f.id, f.messageId].compactMap { $0 })
    }
}

/// The picture of one file at one size.
actor MediaLoader {
    static let shared = MediaLoader()

    /// Pictures by `<id>@<pixels>` and `<id>@small` (NSCache is thread-safe).
    private static let cacheRef: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.totalCostLimit = 96 << 20
        return c
    }()

    private func key(_ id: String, _ side: Int) -> NSString { "\(id)@\(side)" as NSString }

    /// The best picture of [id] already in memory, at [side] or the small one.
    nonisolated func cached(_ id: String, side: Int) -> UIImage? {
        Self.cacheRef.object(forKey: "\(id)@\(side)" as NSString) ?? Self.cacheRef.object(forKey: "\(id)@small" as NSString)
    }

    private func store(_ image: UIImage, _ key: NSString) {
        let cost = Int(image.size.width * image.size.height * image.scale * image.scale * 4)
        Self.cacheRef.setObject(image, forKey: key, cost: cost)
    }

    /// A small picture first: the daemon's rebuilt poster of a contact's file, or a small decode of the owner's own.
    func small(_ f: MediaFile, core: any CoreCalling) async -> UIImage? {
        let k = "\(f.id)@small" as NSString
        if let hit = Self.cacheRef.object(forKey: k) { return hit }
        var image: UIImage?
        if !f.isVoice, let url = MediaPaths.local(f, core: core) ?? MediaPaths.sentPreview(f) {
            if f.outgoing {
                image = await Self.decodeOwn(url, max: 160, video: f.mediaClass == .video)
            } else if f.mediaClass == .cameraPhoto || f.mediaClass == .video, f.mayDecodeOriginal {
                image = await Self.outOfProcess(url, max: 160)
            }
        }
        if image == nil, !f.outgoing, f.hasPoster, let data = try? await core.filePoster(id: f.id) {
            image = UIImage(data: data)
        }
        if let image { store(image, k) }
        return image
    }

    /// The full picture, at most [side] pixels on its longer side.
    func full(_ f: MediaFile, side: Int, core: any CoreCalling) async -> UIImage? {
        let k = key(f.id, side)
        if let hit = Self.cacheRef.object(forKey: k) { return hit }
        var image: UIImage?
        let local = MediaPaths.local(f, core: core) ?? MediaPaths.sentPreview(f)
        let video = f.mediaClass == .video
        if f.outgoing, let url = local {
            image = await Self.decodeOwn(url, max: side, video: video)
        } else if !f.outgoing {
            if f.mediaClass == .cameraPhoto || video {
                if f.mayDecodeOriginal, let url = local {
                    image = await Self.outOfProcess(url, max: side)
                }
            } else if f.mediaClass == .picture, ["checked", "accepted"].contains(f.state) {
                if let reply = try? await core.filePreview(id: f.id), reply.preview?.kind == "image",
                    let b64 = reply.preview?.imagesPngBase64?.first, let data = Data(base64Encoded: b64)
                {
                    image = UIImage(data: data)
                }
            }
        }
        if let image { store(image, k) }
        return image
    }

    /// The owner's own photo or video, decoded in the app (MediaShow, ImageIO and AVFoundation).
    static func decodeOwn(_ url: URL, max: Int, video: Bool) async -> UIImage? {
        await Task.detached(priority: .userInitiated) {
            await MediaLoader.ownRender(url, max: max, video: video).flatMap { UIImage(data: $0.jpeg) }
        }.value
    }

    /// The owner's own photo or video as MediaShow draws it: its pixels, shown size and length.
    static func ownRender(_ url: URL, max: Int, video: Bool) async -> MediaShow.Render? {
        if video { return try? await MediaShow.video(url, max: max) }
        return try? MediaShow.photo(url, max: max)
    }

    /// A contact's camera photo or video, decoded by Quick Look's thumbnail service in its own process (D-226).
    private static func outOfProcess(_ url: URL, max: Int) async -> UIImage? {
        guard let r = try? await MediaShow.thumbnail(url, max: max) else { return nil }
        return UIImage(data: r.jpeg)
    }
}

/// A file's picture filling its frame: the reserved size first (a quiet fill), then the small picture, then the full
/// one, cross-faded. The frame is the caller's: it never changes when the picture comes.
struct MediaPicture: View {
    let file: MediaFile
    /// The longer side in points the picture is drawn at.
    var points: CGFloat = 260
    var contentMode: ContentMode = .fill
    @Environment(\.core) private var core
    @Environment(\.displayScale) private var scale
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            Rectangle().fill(.quaternary)
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
                    .transition(.opacity)
            }
        }
        .clipped()
        .task(id: file) {
            let side = Int(points * scale)
            if image == nil { image = MediaLoader.shared.cached(file.id, side: side) }
            if image == nil, let small = await MediaLoader.shared.small(file, core: core) {
                withAnimation(.easeOut(duration: 0.15)) { image = small }
            }
            if let full = await MediaLoader.shared.full(file, side: side, core: core) {
                withAnimation(.easeOut(duration: 0.15)) { image = full }
            }
        }
    }
}
