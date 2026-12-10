// SPDX-License-Identifier: AGPL-3.0-only
// What this side sent, read from and written to the Flutter app's folders (SentMedia, UPGRADE.md "Copies of sent files,
// their previews" and "This side's voice and video messages"): a folder shaped like the Flutter build's — a photo's
// preview under its message ID, a document's copy, a voice message with its meta, a video from the gallery, an earlier
// build's voice meta — is found by the native app; what the native app keeps lands under the same names and formats.

import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import AntennaNative

final class MediaSentFoldersTests: XCTestCase {
    private var root: URL!
    private var sent: SentMedia!

    private let link = "9f2c4e7a1b3d5f60"
    private let fileId = "a11ce00000000000000000000000000a"
    private let messageId = "5a0e0000000000a1"
    private let voiceKey = "5a0e0000000000b2"
    private let videoKey = "5a0e0000000000c3"
    private let oldKey = "a11ce00000000000000000000000000d"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("sent-media-\(UUID().uuidString)")
        sent = SentMedia(app: root.appendingPathComponent("group/Antenna"), voice: root.appendingPathComponent("support/Antenna/voice"))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func write(_ data: Data, _ path: URL) throws {
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: path)
    }

    /// An image of [w] × [h] encoded as [type].
    private func image(_ w: Int, _ h: Int, _ type: UTType) throws -> Data {
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let img = try XCTUnwrap(ctx.makeImage())
        let out = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, img, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return out as Data
    }

    /// The Flutter build's folders after it sent a photo, a PDF, a voice message and a video.
    private func flutterFolders() throws {
        let app = sent.app, voice = sent.voice
        try write(try image(1600, 1200, .png), app.appendingPathComponent("sent-previews/\(link)/\(messageId).png"))
        try write(Data("%PDF-1.7".utf8), app.appendingPathComponent("sent-files/\(fileId)/Trip plan.pdf"))
        try write(Data([0, 0, 0, 24]), voice.appendingPathComponent("sent/\(voiceKey).m4a"))
        try write(
            Data(#"{"duration_ms":4200,"waveform":[0,12,255],"transcript":{"text":"Landed","lang":"en-US"}}"#.utf8),
            voice.appendingPathComponent("meta/\(voiceKey).json"))
        try write(Data([0, 0, 0, 20]), voice.appendingPathComponent("sent/\(videoKey).mov"))
        // An earlier build kept the meta beside the sound, under the file ID
        try write(Data(#"{"duration_ms":1500,"waveform":[9,9]}"#.utf8), voice.appendingPathComponent("sent/\(oldKey).json"))
    }

    func testReadsWhatTheFlutterAppKept() throws {
        try flutterFolders()
        // The photo: under its message ID, found with the link and without it (a history line knows no link)
        let png = sent.app.appendingPathComponent("sent-previews/\(link)/\(messageId).png")
        XCTAssertEqual(sent.preview(linkId: link, ids: [fileId, messageId]), png)
        XCTAssertEqual(sent.preview(linkId: "", ids: [messageId]), png)
        XCTAssertNil(sent.preview(linkId: link, ids: [fileId]))
        // The document, the voice message and the video
        XCTAssertEqual(sent.document(fileId)?.lastPathComponent, "Trip plan.pdf")
        XCTAssertEqual(sent.take([voiceKey, fileId])?.lastPathComponent, "\(voiceKey).m4a")
        XCTAssertEqual(sent.take([videoKey])?.lastPathComponent, "\(videoKey).mov")
        XCTAssertEqual(
            sent.takeInfo([voiceKey]),
            SentMedia.TakeInfo(durationMs: 4200, waveform: [0, 12, 255], transcript: FileTranscript(text: "Landed", lang: "en-US")))
        XCTAssertEqual(sent.takeInfo([oldKey])?.durationMs, 1500)
    }

    func testTheChatFindsThemForItsFiles() throws {
        try flutterFolders()
        let core = FakeCore()
        // A sent photo the core still lists: its preview; a history line's photo: by its message ID
        var photo = FileInfo(
            id: fileId, contact: "anna", linkId: link, direction: "out", name: "IMG_1.heic", size: 1, senderMime: "image/heic",
            senderVerdict: "clean", state: "accepted", blake3: "", messageId: messageId, createdMs: 1)
        XCTAssertNotNil(MediaPaths.sentPreview(MediaFile(photo), sent: sent))
        photo.linkId = ""
        XCTAssertNotNil(MediaPaths.sentPreview(MediaFile(photo), sent: sent))
        // A sent document and a sent voice message: their own files
        let doc = FileInfo(
            id: fileId, contact: "anna", linkId: link, direction: "out", name: "Trip plan.pdf", size: 8,
            senderMime: "application/pdf", senderVerdict: "clean", state: "sent", blake3: "", createdMs: 1)
        XCTAssertEqual(MediaPaths.local(MediaFile(doc), core: core, sent: sent)?.lastPathComponent, "Trip plan.pdf")
        let voice = FileInfo(
            id: "a11ce00000000000000000000000000f", contact: "anna", linkId: link, direction: "out",
            name: "voice-20261209-093100.m4a", size: 4, senderMime: "audio/mp4", senderVerdict: "clean", state: "accepted",
            blake3: "", messageId: voiceKey, createdMs: 1, mediaKind: "voice")
        XCTAssertEqual(MediaPaths.local(MediaFile(voice), core: core, sent: sent)?.pathExtension, "m4a")
        // A received file is never looked for there
        var received = doc
        received.direction = "in"
        XCTAssertNil(MediaPaths.local(MediaFile(received), core: core, sent: sent))
    }

    func testWritesTheSameLayout() throws {
        let src = root.appendingPathComponent("pick/IMG_2.jpg")
        try write(try image(4032, 3024, .jpeg), src)
        XCTAssertTrue(sent.keepPreview(src, linkId: link, ids: [fileId, messageId]))
        for id in [fileId, messageId] {
            let p = sent.app.appendingPathComponent("sent-previews/\(link)/\(id).png")
            let s = try XCTUnwrap(CGImageSourceCreateWithURL(p as CFURL, nil))
            XCTAssertEqual(CGImageSourceGetType(s) as String?, UTType.png.identifier)
            let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as? [CFString: Any])
            XCTAssertEqual(props[kCGImagePropertyPixelWidth] as? Int, 1600, "at most 1,600 px on the longer side")
            XCTAssertNil(props[kCGImagePropertyGPSDictionary])
        }
        let take = root.appendingPathComponent("rec/voice-20261209-100000.m4a")
        try write(Data([1, 2, 3]), take)
        let kept = sent.keepTake(
            take, key: voiceKey,
            info: SentMedia.TakeInfo(durationMs: 2000, waveform: [1, 2], transcript: FileTranscript(text: "Hi", lang: "en")))
        XCTAssertEqual(kept, sent.voice.appendingPathComponent("sent/\(voiceKey).m4a"))
        let meta = try JSONSerialization.jsonObject(
            with: Data(contentsOf: sent.voice.appendingPathComponent("meta/\(voiceKey).json"))) as? [String: Any]
        XCTAssertEqual((meta?["duration_ms"] as? NSNumber)?.intValue, 2000)
        XCTAssertEqual(meta?["waveform"] as? [Int], [1, 2])
        XCTAssertEqual((meta?["transcript"] as? [String: String])?["lang"], "en")
        let doc = root.appendingPathComponent("pick/Notes.txt")
        try write(Data("hello".utf8), doc)
        XCTAssertEqual(sent.keepDocument(doc, fileId: fileId), sent.app.appendingPathComponent("sent-files/\(fileId)/Notes.txt"))
        // What was written reads back the way the Flutter build reads it
        XCTAssertEqual(sent.document(fileId)?.lastPathComponent, "Notes.txt")
        XCTAssertEqual(sent.takeInfo([voiceKey])?.waveform, [1, 2])
    }

    func testAGroupPhotoUnderEveryMembersLink() throws {
        let src = root.appendingPathComponent("pick/IMG_3.jpg")
        try write(try image(800, 600, .jpeg), src)
        let members = ["1111aaaa2222bbbb", "3333cccc4444dddd", "5555eeee6666ffff"]
        // Duplicates and a member without a hex link are skipped
        XCTAssertTrue(sent.keepPreview(src, linkIds: members + [members[0], "not-a-link"], ids: [fileId]))
        for l in members {
            XCTAssertTrue(FileManager.default.fileExists(
                atPath: sent.app.appendingPathComponent("sent-previews/\(l)/\(fileId).png").path), l)
        }
        let dirs = try FileManager.default.contentsOfDirectory(atPath: sent.app.appendingPathComponent("sent-previews").path)
        XCTAssertEqual(Set(dirs), Set(members))
        // The group's own file has no link of its own: found in any member's folder
        XCTAssertNotNil(sent.preview(linkId: "", ids: [fileId]))
        // What an earlier native build kept under the group's ID is still found
        let group = "abcdef0123456789abcdef0123456789"
        let older = "a11ce0000000000000000000000000aa"
        try write(try image(10, 10, .png), sent.app.appendingPathComponent("sent-previews/\(group)/\(older).png"))
        XCTAssertEqual(
            sent.preview(linkId: "", ids: [older]), sent.app.appendingPathComponent("sent-previews/\(group)/\(older).png"))
    }

    func testOnlyHexIdsBecomePaths() throws {
        let src = root.appendingPathComponent("pick/x.txt")
        try write(Data("x".utf8), src)
        XCTAssertNil(sent.keepDocument(src, fileId: "../../etc"))
        XCTAssertNil(sent.keepTake(src, key: "ABC/../x", info: nil))
        XCTAssertFalse(sent.keepPreview(src, linkId: "..", ids: [fileId]))
        XCTAssertNil(sent.document("../\(fileId)"))
        XCTAssertNil(sent.take(["../x"]))
    }
}
