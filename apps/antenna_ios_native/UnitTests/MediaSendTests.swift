// SPDX-License-Identifier: AGPL-3.0-only
// Sending media as the Flutter app does (PARITY 51, 58, 59, 65): the send review's Send hands its items to MediaSender,
// which stages each in a folder of its own (protected while the phone is locked), strips the place a photo was taken,
// makes the smaller copy when asked, hands the path to the core (`share_file` / `group_send_file`), describes it
// (`file_media`) and sends the caption as the next message; the staged copies are gone afterwards. What the core was
// handed is looked at the moment it was handed. Picked media keep the camera's type and get the picker's name
// (MediaPick, MediaCopy), and a received camera file gets a compatible copy (MediaShow.compatible).

import AVFoundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import AntennaNative

final class MediaSendTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = try MediaFixtures.scratch()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    /// What `share_file` found at the path it was handed.
    private struct Handed {
        var name: String
        var path: String
        var exists: Bool
        var inStaging: Bool
        var hasLocation: Bool
        var size: (Int, Int)?
    }

    private func recordingCore(_ handed: @escaping @Sendable (Handed) -> Void) -> MediaTestCore {
        let count = MediaLocked(0)
        return MediaTestCore { cmd, args in
            switch cmd {
            case "share_file", "group_send_file":
                let path = args["path"]?.string ?? ""
                let url = URL(fileURLWithPath: path)
                handed(Handed(
                    name: args["name"]?.string ?? "", path: path,
                    exists: FileManager.default.fileExists(atPath: path),
                    inStaging: url.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL
                        == OutgoingStaging.root.standardizedFileURL,
                    hasLocation: MediaPrivacy.photoHasLocation(at: url), size: MediaFixtures.pixelSize(url)))
                count.mutate { $0 += 1 }
                let i = count.value
                if cmd == "group_send_file" { return ["file_id": .string(String(format: "b0b0%028x", i))] }
                return MediaFixtures.sharedFile(url.lastPathComponent, n: i)
            case "file_media": return ["sent": true]
            case "send": return ["id": "5e00000000000099"]
            default: return nil
            }
        }
    }

    // MARK: 51: the send itself

    /// Three photos and a caption: three files in the order picked, each described, then the caption; nothing of
    /// the staged copies is left.
    func testSendPhotosThenCaption() async throws {
        let names = ["beach.jpg", "forest.jpg", "gps.jpg"]
        let items = try names.map { OutgoingItem(url: try OutgoingStaging.stage(try MediaFixtures.url($0))) }
        let handed = MediaLocked<[Handed]>([])
        let core = recordingCore { h in handed.mutate { $0.append(h) } }

        let r = await MediaSender.send(items, caption: "  Our trip  ", original: true, to: .contact("anna"), core: core)

        XCTAssertTrue(r.failed.isEmpty, "\(r.failed)")
        XCTAssertEqual(r.sent.count, 3)
        XCTAssertEqual(core.commands, ["share_file", "file_media", "share_file", "file_media", "share_file", "file_media",
                                       "send"])
        let h = handed.value
        XCTAssertEqual(h.map(\.name), names, "in the order picked, under their names")
        XCTAssertTrue(h.allSatisfy { $0.exists && $0.inStaging }, "each from a folder of its own in the outgoing folder")
        XCTAssertFalse(h[2].hasLocation, "the place the photo was taken never reaches the core")
        XCTAssertEqual(h[0].size?.0, 1024, "Original: the photo as it is")
        let media = core.requests.filter { $0.cmd == "file_media" }
        XCTAssertEqual(media.first?.args["width"], .int(1024))
        XCTAssertEqual(media.first?.args["height"], .int(768))
        let poster = try XCTUnwrap(media.first?.args["poster_base64"]?.string.flatMap { Data(base64Encoded: $0) })
        XCTAssertLessThanOrEqual(poster.count, 32 * 1024, "a poster of at most 32 KiB")
        XCTAssertEqual(core.requests.last?.args["text"], .string("Our trip"), "the caption, trimmed, after the album")
        XCTAssertEqual(core.requests.last?.args["contact"], .string("anna"))
        for copy in h {
            XCTAssertFalse(FileManager.default.fileExists(atPath: (copy.path as NSString).deletingLastPathComponent),
                           "the copy the core was handed is deleted with its folder")
        }
        for it in items { OutgoingStaging.drop(it.url) }
    }

    /// Smaller: the core gets a JPEG of at most 2,048 px made from the staged copy, never the picked file.
    func testSmallerSendsTheSmallerCopy() async throws {
        let big = try makeImage(3000, 2000, .jpeg, in: dir, name: "big.jpg")
        let item = OutgoingItem(url: try OutgoingStaging.stage(big))
        let handed = MediaLocked<[Handed]>([])
        let core = recordingCore { h in handed.mutate { $0.append(h) } }
        let r = await MediaSender.send([item], caption: nil, original: false, to: .contact("anna"), core: core)
        XCTAssertTrue(r.failed.isEmpty, "\(r.failed)")
        let h = try XCTUnwrap(handed.value.first)
        XCTAssertNotEqual(h.path, item.url.path)
        XCTAssertTrue(h.inStaging)
        XCTAssertEqual(h.size.map { max($0.0, $0.1) }, MediaSmaller.photoSide)
        XCTAssertFalse(core.commands.contains("send"), "no caption, no message")
    }

    /// A group: `group_send_file` with the photo's size and poster, Original as chosen.
    func testGroupSendCarriesTheLook() async throws {
        let item = OutgoingItem(url: try OutgoingStaging.stage(try MediaFixtures.url("forest.jpg")))
        let core = recordingCore { _ in }
        let r = await MediaSender.send([item], caption: "Pines", original: true, to: .group("9a"), core: core)
        XCTAssertTrue(r.failed.isEmpty, "\(r.failed)")
        let send = try XCTUnwrap(core.requests.first { $0.cmd == "group_send_file" })
        XCTAssertEqual(send.args["group"], .string("9a"))
        XCTAssertEqual(send.args["original"], .bool(true))
        XCTAssertEqual(send.args["width"], .int(768))
        XCTAssertEqual(send.args["height"], .int(1024))
        XCTAssertNotNil(send.args["poster_base64"]?.string)
        XCTAssertEqual(core.commands.last, "group_send")
    }

    /// A file that cannot be read fails alone: the others still go.
    func testOneFailureDoesNotStopTheRest() async throws {
        let good = OutgoingItem(url: try OutgoingStaging.stage(try MediaFixtures.url("beach.jpg")))
        let gone = OutgoingItem(url: dir.appendingPathComponent("missing.jpg"))
        let core = recordingCore { _ in }
        let r = await MediaSender.send([gone, good], caption: nil, original: true, to: .contact("anna"), core: core)
        XCTAssertEqual(r.sent.count, 1)
        XCTAssertEqual(r.failed.count, 1)
    }

    // MARK: 58: location stripped

    func testLocationIsRemovedFromAPhoto() async throws {
        let photo = try MediaFixtures.copy("gps.jpg", into: dir)
        XCTAssertTrue(MediaPrivacy.photoHasLocation(at: photo), "the fixture carries a place (EXIF GPS)")
        try await MediaPrivacy.removeLocation(at: photo, type: .jpeg)
        XCTAssertFalse(MediaPrivacy.photoHasLocation(at: photo))
        XCTAssertEqual(MediaFixtures.pixelSize(photo)?.0, 1024, "the picture itself is unchanged")
        let props = CGImageSourceCreateWithURL(photo as CFURL, nil)
            .flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] }
        let tiff = props?[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        XCTAssertEqual(tiff?[kCGImagePropertyTIFFMake] as? String, "Antenna fixture", "the rest of the metadata stays")
        // A photo without a place is left as it is
        let clean = try MediaFixtures.copy("beach.jpg", into: dir)
        let before = try Data(contentsOf: clean)
        try await MediaPrivacy.removeLocation(at: clean, type: .jpeg)
        XCTAssertEqual(try Data(contentsOf: clean), before)
    }

    /// A pick from the photo picker loses the place before anything else sees it (MediaCopy).
    func testAPickLosesItsPlace() async throws {
        let photo = try MediaFixtures.copy("gps.jpg", into: dir)
        let provider = try XCTUnwrap(NSItemProvider(contentsOf: photo))
        provider.suggestedName = "IMG_0007"
        let picked = await MediaCopy.original(provider)
        let path = try XCTUnwrap(picked)
        defer { try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent) }
        XCTAssertEqual((path as NSString).lastPathComponent, "IMG_0007.jpeg")
        XCTAssertFalse(MediaPrivacy.photoHasLocation(at: URL(fileURLWithPath: path)))
        XCTAssertTrue(path.hasPrefix(MediaCopy.folder.path))
    }

    // MARK: 59: naming and transcoding

    func testThePickersTypeAndName() {
        XCTAssertEqual(MediaPick.originalType(registered: ["com.apple.live-photo-bundle", "public.heic", "public.jpeg"]),
                       .heic, "a Live Photo sends its still, the camera's HEIC")
        XCTAssertEqual(MediaPick.originalType(registered: ["com.apple.quicktime-movie", "public.mpeg-4"]),
                       .quickTimeMovie)
        XCTAssertNil(MediaPick.originalType(registered: ["public.plain-text"]))
        XCTAssertTrue(MediaPick.isVideo(.quickTimeMovie))
        XCTAssertFalse(MediaPick.isVideo(.heic))
        XCTAssertEqual(MediaPick.fileName(suggested: "IMG_0001", type: .heic), "IMG_0001.heic")
        XCTAssertEqual(MediaPick.fileName(suggested: "IMG_0002", type: .quickTimeMovie), "IMG_0002.mov")
        XCTAssertEqual(MediaPick.fileName(suggested: "IMG_3.HEIC", type: .heic), "IMG_3.HEIC")
        XCTAssertEqual(MediaPick.fileName(suggested: nil, type: .jpeg), "photo.jpeg")
        XCTAssertEqual(MediaPick.fileName(suggested: "  ", type: .mpeg4Movie), "video.mp4")
        XCTAssertEqual(MediaPick.fileName(suggested: "a/b:c", type: .png), "a_b_c.png")
        // What the send calls them
        XCTAssertEqual(OutgoingItem(url: URL(fileURLWithPath: "/x/IMG_1.HEIC")).kind, .photo)
        XCTAssertEqual(OutgoingItem(url: URL(fileURLWithPath: "/x/IMG_2.mov")).kind, .video)
        XCTAssertEqual(OutgoingItem(url: URL(fileURLWithPath: "/x/plan.pdf")).kind, .file)
        XCTAssertTrue(MediaRules.voiceFileName(Date(timeIntervalSince1970: 1_796_817_600)).hasPrefix("voice-202612"))
        XCTAssertTrue(MediaRules.isCircleName(MediaRules.circleFileName()))
    }

    /// A camera photo (HEIC) gets a JPEG copy any app opens, the same size; a video an MP4 with its picture.
    func testCompatibleCopies() async throws {
        let heic = try MediaFixtures.url("photo.heic")
        let jpg = try await MediaShow.compatible(of: heic, into: dir)
        XCTAssertEqual(jpg.pathExtension, "jpg")
        XCTAssertEqual(jpg.deletingPathExtension().lastPathComponent, "photo")
        let src = try XCTUnwrap(CGImageSourceCreateWithURL(jpg as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetType(src) as String?, UTType.jpeg.identifier)
        let a = try XCTUnwrap(MediaFixtures.pixelSize(heic)), b = try XCTUnwrap(MediaFixtures.pixelSize(jpg))
        XCTAssertEqual(max(a.0, a.1), max(b.0, b.1))

        let smaller = try await MediaSmaller.copy(of: heic, into: dir)
        XCTAssertEqual(smaller.pathExtension, "jpg")
        XCTAssertLessThanOrEqual(MediaFixtures.pixelSize(smaller).map { max($0.0, $0.1) } ?? .max, MediaSmaller.photoSide)

        let mp4 = try await MediaShow.compatible(of: try MediaFixtures.url("clip.mp4"), into: dir)
        XCTAssertEqual(mp4.pathExtension, "mp4")
        let tracks = try await AVURLAsset(url: mp4).loadTracks(withMediaType: .video)
        XCTAssertEqual(tracks.count, 1)
    }

    // MARK: 65: outgoing staging

    func testStagingIsItsOwnAndProtected() throws {
        let staged = try OutgoingStaging.stage(try MediaFixtures.url("beach.jpg"), name: "Beach day.jpg")
        let folder = staged.deletingLastPathComponent()
        XCTAssertEqual(staged.lastPathComponent, "Beach day.jpg")
        XCTAssertEqual(folder.deletingLastPathComponent().standardizedFileURL, OutgoingStaging.root.standardizedFileURL,
                       "a folder of its own in the outgoing folder")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["Beach day.jpg"])
        let protection = try FileManager.default.attributesOfItem(atPath: staged.path)[.protectionKey] as? FileProtectionType
        let folderProtection = try FileManager.default.attributesOfItem(atPath: folder.path)[.protectionKey] as? FileProtectionType
        print("media-staging protection file=\(String(describing: protection)) folder=\(String(describing: folderProtection))")
        if protection != nil || folderProtection != nil {
            XCTAssertEqual(protection, .completeUnlessOpen, "readable while open, so a send started before the lock ends")
        }

        // Dropping deletes the copy's folder and nothing outside the outgoing folder
        let outside = try MediaFixtures.copy("lake.jpg", into: dir)
        OutgoingStaging.drop(outside)
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))
        OutgoingStaging.drop(staged)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))

        // A copy left over from a day ago is swept; today's stays
        let old = try OutgoingStaging.stage(try MediaFixtures.url("lake.jpg"))
        let fresh = try OutgoingStaging.stage(try MediaFixtures.url("city.jpg"))
        let yesterday = Date().addingTimeInterval(-25 * 3600)
        try FileManager.default.setAttributes([.modificationDate: yesterday], ofItemAtPath: old.deletingLastPathComponent().path)
        OutgoingStaging.sweep()
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path))
        OutgoingStaging.drop(fresh)
    }

    // MARK: helpers

    private func makeImage(_ w: Int, _ h: Int, _ type: UTType, in dir: URL, name: String) throws -> URL {
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let url = dir.appendingPathComponent(name)
        let out = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(out, try XCTUnwrap(ctx.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(out))
        return url
    }
}

/// A value several tasks write to.
final class MediaLocked<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var v: T
    init(_ v: T) { self.v = v }
    var value: T { lock.withLock { v } }
    func mutate(_ f: (inout T) -> Void) { lock.withLock { f(&v) } }
}
