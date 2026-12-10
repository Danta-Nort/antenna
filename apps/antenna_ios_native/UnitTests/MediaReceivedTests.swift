// SPDX-License-Identifier: AGPL-3.0-only
// Received media (PARITY 64, 68). What the app may decode of a contact's file follows the Flutter app's out-of-process
// rule (lib/host/media_show.dart, D-165, D-226): a contact's camera photo or video only through Quick Look's thumbnail
// service, which decodes it in a system process of its own, and only past the gate (saved here, a trusted sender,
// checked clean and parsed whole); before that only the poster the core's check rebuilt; a contact's still picture only
// as the core's safe preview; never the original in the app. And a contact's video plays before all of it has arrived
// (D-166): `file_play`, then the system's player reads verified ranges (`file_range`) through MediaShow.StreamLoader.

import AVFoundation
import UIKit
import XCTest
@testable import AntennaNative

final class MediaReceivedTests: XCTestCase {
    /// A received file saved at the fixture [saved] (Fixtures/media).
    private func received(_ id: String, name: String, mime: String, saved fixture: String?, state: String = "accepted",
                          verdict: String = "clean", labels: [String]? = nil, poster: Bool = true,
                          trusted: Bool) -> MediaFile {
        let saved = fixture.flatMap { try? MediaFixtures.url($0).path }
        let info = FileInfo(
            id: id, contact: "anna", linkId: "9f2c4e7a1b3d5f60", direction: "in", name: name, size: 1000,
            senderMime: mime, senderVerdict: "clean", state: state, verdict: verdict, mime: mime,
            savedPath: saved, blake3: String(repeating: "0", count: 64), createdMs: 1_796_818_800_000, labels: labels,
            media: FileMedia(width: 2016, height: 1512, poster: poster))
        return MediaFile(info, trusted: trusted)
    }

    /// A core over the fixtures that says which of a file's pictures it was asked for.
    private func core(_ extra: MediaTestCore.Handler? = nil) -> (any CoreCalling, MediaTestCore) {
        let c = MediaTestCore(extra)
        return (c, c)
    }

    private func unique(_ n: Int) -> String { String(format: "c0de%04x%024x", Int.random(in: 0..<0xffff), n) }

    // MARK: 64

    func testTheGate() {
        let ok = received("1", name: "IMG.heic", mime: "image/heic", saved: "photo.heic", trusted: true)
        XCTAssertTrue(ok.mayDecodeOriginal)
        XCTAssertFalse(received("2", name: "IMG.heic", mime: "image/heic", saved: "photo.heic", trusted: false)
            .mayDecodeOriginal, "not a trusted sender")
        XCTAssertFalse(received("3", name: "IMG.heic", mime: "image/heic", saved: nil, state: "checked", trusted: true)
            .mayDecodeOriginal, "not saved here")
        XCTAssertFalse(received("4", name: "IMG.heic", mime: "image/heic", saved: "photo.heic",
                                labels: ["malformed_media"], trusted: true).mayDecodeOriginal, "not parsed whole")
        XCTAssertFalse(received("5", name: "IMG.heic", mime: "image/heic", saved: "photo.heic", verdict: "failed",
                                trusted: true).mayDecodeOriginal, "the check did not finish")
    }

    /// Past the gate: the original, decoded out of the app's process (Quick Look's thumbnail service).
    func testATrustedCameraPhotoIsDecodedOutOfProcess() async throws {
        let (c, rec) = core()
        let f = received(unique(1), name: "IMG_4821.heic", mime: "image/heic", saved: "photo.heic", trusted: true)
        let thumb = try await MediaShow.thumbnail(try MediaFixtures.url("photo.heic"), max: 400)
        XCTAssertGreaterThan(thumb.jpeg.count, 0, "Quick Look's thumbnail service draws the camera photo")
        let image = await MediaLoader.shared.full(f, side: 400, core: c)
        XCTAssertNotNil(image)
        XCTAssertFalse(rec.commands.contains("file_preview"))
    }

    /// Before the gate: only the poster the core rebuilt, never the original.
    func testAnUntrustedCameraPhotoShowsOnlyThePoster() async throws {
        let (c, rec) = core()
        let f = received(unique(2), name: "IMG_4821.heic", mime: "image/heic", saved: "photo.heic", trusted: false)
        let full = await MediaLoader.shared.full(f, side: 800, core: c)
        XCTAssertNil(full, "the original is not decoded")
        let small = await MediaLoader.shared.small(f, core: c)
        XCTAssertNotNil(small, "the poster")
        XCTAssertEqual(rec.commands, ["file_poster"])
        let poster = try await FakeCore().filePoster(id: f.id)
        XCTAssertEqual(small.map { Int($0.size.width * $0.scale) }, UIImage(data: poster).map { Int($0.size.width * $0.scale) })
    }

    /// A contact's still picture: the core's safe preview (a PNG it assembled from the pixels), not the file.
    func testAStillPictureIsTheCoresPreview() async throws {
        let (c, rec) = core()
        let f = received(unique(3), name: "sunset.jpg", mime: "image/jpeg", saved: "sunset.jpg", poster: false,
                         trusted: true)
        let full = await MediaLoader.shared.full(f, side: 600, core: c)
        XCTAssertEqual(rec.commands, ["file_preview"])
        let preview = try await FakeCore().filePreview(id: f.id)
        let png = try XCTUnwrap(preview.preview?.imagesPngBase64?.first.flatMap { Data(base64Encoded: $0) })
        XCTAssertNotNil(full)
        XCTAssertEqual(full.map { Int($0.size.width * $0.scale) }, UIImage(data: png).map { Int($0.size.width * $0.scale) },
                       "the preview's pixels, not the original's")
    }

    // MARK: 68: play before it has arrived

    func testAVideoPlaysFromVerifiedRanges() async throws {
        let clip = try Data(contentsOf: try MediaFixtures.url("clip.mp4"))
        let id = "a11ce000000000000000000000000020"
        let (c, rec) = core { cmd, args in
            switch cmd {
            case "file_play":
                return ["type": "file_play", "id": .string(id), "size": .int(Int64(clip.count)), "mime": "video/mp4"]
            case "file_range":
                guard case .int(let off)? = args["offset"], case .int(let len)? = args["len"] else { return nil }
                let from = Int(off), to = min(clip.count, from + Int(len))
                XCTAssertLessThanOrEqual(Int(len), 1 << 20, "at most 1 MiB a range")
                return ["id": .string(id), "offset": .int(off),
                        "data_base64": .string(clip.subdata(in: from..<to).base64EncodedString())]
            default: return nil
            }
        }
        let play = try await c.filePlay(id: id)
        let type = try XCTUnwrap(MediaShow.streamType(play.mime))
        let loader = MediaShow.StreamLoader(size: play.size, type: type) { offset, len, done in
            Task { done(try? await c.fileRange(id: id, offset: offset, len: len)) }
        }
        let asset = loader.asset(name: id)
        let duration = try await asset.load(.duration)
        XCTAssertEqual(duration.seconds, 1, accuracy: 0.2)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        XCTAssertEqual(tracks.count, 1)
        // A frame of it, from the ranges alone
        let generator = AVAssetImageGenerator(asset: asset)
        let frame = try await generator.image(at: CMTime(seconds: 0.5, preferredTimescale: 600)).image
        XCTAssertGreaterThan(frame.width, 0)
        let ranges = rec.requests.filter { $0.cmd == "file_range" }
        XCTAssertFalse(ranges.isEmpty)
        XCTAssertEqual(rec.commands.first, "file_play")
        withExtendedLifetime(loader) {}
    }

    /// Anything that is not a QuickTime or MP4 video never reaches the player.
    func testOnlyVideosStream() {
        XCTAssertEqual(MediaShow.streamType("video/mp4"), AVFileType.mp4.rawValue)
        XCTAssertEqual(MediaShow.streamType("video/quicktime"), AVFileType.mov.rawValue)
        XCTAssertNil(MediaShow.streamType("application/zip"))
        XCTAssertNil(MediaShow.streamType("image/heic"))
    }
}
