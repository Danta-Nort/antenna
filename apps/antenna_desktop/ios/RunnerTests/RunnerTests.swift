// SPDX-License-Identifier: AGPL-3.0-only
// What the phone app's own Swift decides without a screen: which file of a picked photo or video is the original,
// and its name (MediaPick.swift, D-159). The same cases run with `swiftc` on a Mac without a simulator
// (TROUBLESHOOTING "The photo picker transcodes HEIC to JPEG"). Share → Antenna and paste (T-35): the share inbox's
// types, names and order (ShareInbox.swift, also RunnerTests/ShareInboxCheck), the pasteboard reader and the edit
// menu's hook (AntennaPaste.swift). A circle's camera turn (VideoNoteOrientation.swift, T-42, also
// RunnerTests/VideoNoteOrientationCheck). Markup on a copy in Quick Look (MarkupCopy.swift, D-220, also
// RunnerTests/MarkupCopyCheck).
import UIKit
import UniformTypeIdentifiers
import XCTest

@testable import Runner

class RunnerTests: XCTestCase {
  // Markup on a copy in Quick Look (D-220, MarkupCopy.swift; also RunnerTests/MarkupCopyCheck)
  func testMarkupEditsPdfsAndPicturesOnACopyNamedAsTheOriginal() throws {
    XCTAssertTrue(MarkupCopy.takes(URL(fileURLWithPath: "/x/contract.pdf")))
    XCTAssertTrue(MarkupCopy.takes(URL(fileURLWithPath: "/x/scan.png")))
    XCTAssertFalse(MarkupCopy.takes(URL(fileURLWithPath: "/x/letter.docx")))
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    let original = tmp.appendingPathComponent("contract.pdf")
    let saved = tmp.appendingPathComponent("Untitled.pdf")
    try Data("original".utf8).write(to: original)
    try Data("signed".utf8).write(to: saved)
    let copy = try MarkupCopy.keep(saved, as: original, tmp: tmp)
    XCTAssertEqual(copy.lastPathComponent, "contract.pdf")
    XCTAssertEqual(try String(contentsOf: copy, encoding: .utf8), "signed")
    XCTAssertEqual(try String(contentsOf: original, encoding: .utf8), "original")
    MarkupCopy.drop(copy)
    XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
    try? FileManager.default.removeItem(at: tmp)
  }

  func testTheOriginalIsTheFirstPhotoOrVideoTypeTheProviderLists() {
    // A HEIC photo as the picker lists it with `.current`; a Live Photo's bundle comes first and is skipped.
    XCTAssertEqual(MediaPick.originalType(registered: ["public.heic", "public.jpeg"]), .heic)
    XCTAssertEqual(MediaPick.originalType(registered: ["com.apple.live-photo-bundle", "public.heic"]), .heic)
    XCTAssertEqual(MediaPick.originalType(registered: ["com.apple.quicktime-movie"]), .quickTimeMovie)
    XCTAssertEqual(MediaPick.originalType(registered: ["public.mpeg-4"]), .mpeg4Movie)
    XCTAssertEqual(MediaPick.originalType(registered: ["public.jpeg"]), .jpeg)
    XCTAssertNil(MediaPick.originalType(registered: ["public.plain-text", "com.adobe.pdf"]))
    XCTAssertNil(MediaPick.originalType(registered: []))
  }

  func testTheNameKeepsThePickersNameWithTheTypesExtension() {
    XCTAssertEqual(MediaPick.fileName(suggested: "IMG_0001", type: .heic), "IMG_0001.heic")
    XCTAssertEqual(MediaPick.fileName(suggested: "IMG_0002", type: .quickTimeMovie), "IMG_0002.mov")
    XCTAssertEqual(MediaPick.fileName(suggested: "IMG_0003.HEIC", type: .heic), "IMG_0003.HEIC")
    XCTAssertEqual(MediaPick.fileName(suggested: "a/b:c", type: .mpeg4Movie), "a_b_c.mp4")
    XCTAssertEqual(MediaPick.fileName(suggested: nil, type: .heic), "photo.heic")
    XCTAssertEqual(MediaPick.fileName(suggested: "..", type: .quickTimeMovie), "video.mov")
    XCTAssertTrue(MediaPick.isVideo(.quickTimeMovie))
    XCTAssertFalse(MediaPick.isVideo(.heic))
  }

  func testASharedItemIsCopiedAsItsOriginalOrAsAFile() {
    XCTAssertEqual(ShareInbox.source(registered: ["public.heic", "public.jpeg"]), .data(.heic))
    XCTAssertEqual(ShareInbox.source(registered: ["com.apple.quicktime-movie"]), .data(.quickTimeMovie))
    XCTAssertEqual(ShareInbox.source(registered: ["com.adobe.pdf"]), .data(.pdf))
    XCTAssertEqual(ShareInbox.source(registered: ["public.file-url", "public.plain-text"]), .data(.plainText))
    XCTAssertEqual(ShareInbox.source(registered: ["public.file-url"]), .fileURL)
    // A caption or a web link next to the photos is not a file
    XCTAssertNil(ShareInbox.source(registered: ["public.plain-text"]))
    XCTAssertNil(ShareInbox.source(registered: ["public.url"]))
    XCTAssertTrue(ShareInbox.isFileType("public.png"))
    XCTAssertTrue(ShareInbox.isFileType("public.file-url"))
    XCTAssertFalse(ShareInbox.isFileType("public.utf8-plain-text"))
    XCTAssertFalse(ShareInbox.isFileType("public.url"))
  }

  func testSharedAndPastedNames() {
    XCTAssertEqual(ShareInbox.fileName(suggested: "IMG_0001", type: .heic, fallback: nil), "IMG_0001.heic")
    XCTAssertEqual(ShareInbox.fileName(suggested: "IMG_0002.JPG", type: .jpeg, fallback: nil), "IMG_0002.JPG")
    XCTAssertEqual(ShareInbox.fileName(suggested: "report", type: .pdf, fallback: "x.pdf"), "report.pdf")
    XCTAssertEqual(ShareInbox.fileName(suggested: nil, type: .pdf, fallback: "Plan 2027.pdf"), "Plan 2027.pdf")
    XCTAssertEqual(ShareInbox.fileName(suggested: "a/b:c", type: .mpeg4Movie, fallback: nil), "a_b_c.mp4")
    XCTAssertEqual(ShareInbox.fileName(suggested: "..", type: .heic, fallback: nil), "photo.heic")
    XCTAssertEqual(ShareInbox.fileName(suggested: nil, type: nil, fallback: "notes.txt"), "notes.txt")
    var utc = Calendar(identifier: .gregorian)
    utc.timeZone = TimeZone(identifier: "UTC")!
    let at = Date(timeIntervalSince1970: 1_796_398_200)  // 2026-12-04 15:30:00 UTC
    XCTAssertEqual(ShareInbox.pastedName(type: .heic, at: at, n: 1, calendar: utc), "image-2026-12-04-153000.heic")
    XCTAssertEqual(ShareInbox.pastedName(type: .png, at: at, n: 2, calendar: utc), "image-2026-12-04-153000-2.png")
    XCTAssertEqual(
      ShareInbox.pastedName(type: .quickTimeMovie, at: at, n: 1, calendar: utc), "video-2026-12-04-153000.mov")
    XCTAssertTrue(ShareInbox.isHandOff(URL(string: "antenna://share")!))
    XCTAssertFalse(ShareInbox.isHandOff(URL(string: "antenna://pair#abc")!))
  }

  func testTheInboxHandsOverFinishedSharesInOrderAndForgetsTheRest() throws {
    let fm = FileManager.default
    let inbox = fm.temporaryDirectory.appendingPathComponent("share-inbox-\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: inbox) }
    let now = Date()
    func share(_ names: [String]) throws -> ShareInbox.Draft {
      let d = try ShareInbox.begin(in: inbox)
      for (n, name) in names.enumerated() {
        try Data("x".utf8).write(to: try d.slot(n).appendingPathComponent(name))
      }
      return d
    }
    try share(["b.pdf"]).commit(now: now.addingTimeInterval(-10))
    try share(["IMG_1.heic", "IMG_1.heic"]).commit(now: now.addingTimeInterval(-60))
    let half = try share(["half.png"])  // never committed
    try share(["old.png"]).commit(now: now.addingTimeInterval(-2 * 24 * 3600))
    try Data().write(to: inbox.appendingPathComponent("stray"))
    var items = ShareInbox.pending(in: inbox, now: now)
    XCTAssertEqual(items.map(\.name), ["IMG_1.heic", "IMG_1.heic", "b.pdf"], "oldest share first, its order kept")
    XCTAssertTrue(items.allSatisfy { $0.path.hasPrefix($0.share + "/") && $0.share.hasPrefix(inbox.path + "/") })
    XCTAssertTrue(fm.fileExists(atPath: half.folder.path), "a share being written is left alone")
    XCTAssertFalse(fm.fileExists(atPath: inbox.appendingPathComponent("stray").path), "not a share: deleted")
    // An hour later the half-written one is gone too
    try fm.setAttributes([.modificationDate: now.addingTimeInterval(-2 * 3600)], ofItemAtPath: half.folder.path)
    items = ShareInbox.pending(in: inbox, now: now)
    XCTAssertFalse(fm.fileExists(atPath: half.folder.path))
    XCTAssertEqual(try fm.contentsOfDirectory(atPath: inbox.path).count, 2, "the two finished, recent shares")
  }

  func testPastedPicturesAreCopiedAsTheyAreIntoFoldersOfTheirOwn() throws {
    let pb = UIPasteboard.withUniqueName()
    defer { UIPasteboard.remove(withName: pb.name) }
    let image = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 3)).image { c in
      UIColor.systemBlue.setFill()
      c.fill(CGRect(x: 0, y: 0, width: 4, height: 3))
    }
    let png = try XCTUnwrap(image.pngData()), jpeg = try XCTUnwrap(image.jpegData(compressionQuality: 0.8))
    pb.setItems([["public.png": png], ["public.jpeg": jpeg]])
    XCTAssertTrue(AntennaPaste.offersFiles(pb))
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("outgoing-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let copies = AntennaPaste.write(pb, into: root)
    XCTAssertEqual(copies.map(\.pathExtension), ["png", "jpeg"])
    XCTAssertEqual(try Data(contentsOf: copies[0]), png, "the bytes as copied, not re-encoded")
    XCTAssertTrue(copies[1].lastPathComponent.hasSuffix("-2.jpeg"))
    XCTAssertEqual(Set(copies.map { $0.deletingLastPathComponent().deletingLastPathComponent().path }), [root.path])
    XCTAssertEqual(Set(copies.map { $0.deletingLastPathComponent() }).count, 2, "one folder each")
    // Text on the pasteboard: the field pastes the text, nothing is offered
    pb.setItems([["public.utf8-plain-text": "hello", "public.png": png]])
    XCTAssertFalse(AntennaPaste.offersFiles(pb))
  }

  func testTheEditMenuHookIsInPlace() {
    // The engine's text input view and its own Paste methods (an engine update that renames them fails here)
    let view: AnyClass? = NSClassFromString("FlutterTextInputView")
    XCTAssertNotNil(view)
    if let view = view {
      XCTAssertNotNil(AntennaPaste.ownMethod(view, #selector(UIResponderStandardEditActions.paste(_:))))
      XCTAssertNotNil(AntennaPaste.ownMethod(view, #selector(UIResponder.canPerformAction(_:withSender:))))
    }
    XCTAssertTrue(AntennaPaste.installMenu())
  }

  func testACirclesFramesTurnAQuarterOnFromWhereTheCameraStarts() {
    // T-42: a fixed 90 turned the iPhone 17's front camera (it starts at 270, portrait is 0) sideways
    XCTAssertEqual(VideoNoteOrientation.portrait(startAngle: 0), 90)
    XCTAssertEqual(VideoNoteOrientation.portrait(startAngle: 270), 0)
    XCTAssertEqual(VideoNoteOrientation.portrait(startAngle: 90), 180)
    XCTAssertEqual(VideoNoteOrientation.portrait(startAngle: 180), 270)
    XCTAssertEqual(VideoNoteOrientation.portrait(startAngle: -90), 0)
    XCTAssertTrue(VideoNoteOrientation.upright(width: 720, height: 1280))
    XCTAssertFalse(VideoNoteOrientation.upright(width: 1280, height: 720))
    XCTAssertTrue(VideoNoteOrientation.upright(width: 720, height: 720))
  }
}
