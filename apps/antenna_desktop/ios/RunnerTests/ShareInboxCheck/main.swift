// SPDX-License-Identifier: AGPL-3.0-only
// The share inbox's pure cases of RunnerTests.swift (ShareInbox.swift, T-35) as a plain program, so a Mac checks the
// types and names against its own type database without a simulator:
//   swiftc -o "$TMPDIR/share-inbox" ios/Runner/ShareInbox.swift ios/Runner/MediaPick.swift \
//     ios/RunnerTests/ShareInboxCheck/main.swift
//   "$TMPDIR/share-inbox"            # prints "ShareInbox: 30 checks passed"
import Foundation
import UniformTypeIdentifiers

var checks = 0
func expect<T: Equatable>(_ got: T, _ want: T, _ what: String) {
  checks += 1
  if got != want {
    print("FAIL \(what): \(got) != \(want)")
    exit(1)
  }
}

expect(ShareInbox.source(registered: ["public.heic", "public.jpeg"]), .data(.heic), "HEIC stays HEIC")
expect(ShareInbox.source(registered: ["com.apple.quicktime-movie"]), .data(.quickTimeMovie), "a video")
expect(ShareInbox.source(registered: ["com.adobe.pdf"]), .data(.pdf), "a document")
expect(ShareInbox.source(registered: ["public.file-url", "public.plain-text"]), .data(.plainText), "a text file")
expect(ShareInbox.source(registered: ["public.file-url"]), .fileURL, "a lent file")
expect(ShareInbox.source(registered: ["public.plain-text"]), nil, "a caption is not a file")
expect(ShareInbox.source(registered: ["public.url"]), nil, "a web link is not a file")
expect(ShareInbox.isFileType("public.png"), true, "a picture is offered")
expect(ShareInbox.isFileType("public.file-url"), true, "a file is offered")
expect(ShareInbox.isFileType("public.utf8-plain-text"), false, "text is not")
expect(ShareInbox.isFileType("public.url"), false, "a link is not")
expect(ShareInbox.fileName(suggested: "IMG_0001", type: .heic, fallback: nil), "IMG_0001.heic", "HEIC name")
expect(ShareInbox.fileName(suggested: "IMG_0002.JPG", type: .jpeg, fallback: nil), "IMG_0002.JPG", "own extension")
expect(ShareInbox.fileName(suggested: "report", type: .pdf, fallback: "x.pdf"), "report.pdf", "suggested name")
expect(ShareInbox.fileName(suggested: nil, type: .pdf, fallback: "Plan 2027.pdf"), "Plan 2027.pdf", "file's name")
expect(ShareInbox.fileName(suggested: "a/b:c", type: .mpeg4Movie, fallback: nil), "a_b_c.mp4", "separators")
expect(ShareInbox.fileName(suggested: "..", type: .heic, fallback: nil), "photo.heic", "dots")
expect(ShareInbox.fileName(suggested: nil, type: nil, fallback: "notes.txt"), "notes.txt", "a lent file's name")
expect(ShareInbox.fileName(suggested: "report.final", type: .pdf, fallback: nil), "report.final.pdf", "a dot in it")
var utc = Calendar(identifier: .gregorian)
utc.timeZone = TimeZone(identifier: "UTC")!
let at = Date(timeIntervalSince1970: 1_796_398_200)
expect(ShareInbox.pastedName(type: .heic, at: at, n: 1, calendar: utc), "image-2026-12-04-153000.heic", "paste name")
expect(ShareInbox.pastedName(type: .png, at: at, n: 2, calendar: utc), "image-2026-12-04-153000-2.png", "second")
expect(ShareInbox.pastedName(type: .quickTimeMovie, at: at, n: 1, calendar: utc), "video-2026-12-04-153000.mov", "mov")
expect(ShareInbox.isHandOff(URL(string: "antenna://share")!), true, "the hand-over link")
expect(ShareInbox.isHandOff(URL(string: "antenna://pair#abc")!), false, "an invite is not")
expect(ShareInbox.shareTime("1796398200000-ab"), 1_796_398_200_000, "a share's time")
expect(ShareInbox.shareTime(".ab.part"), nil, "a share being written")
expect(ShareInbox.shareTime("stray"), nil, "not a share")

let fm = FileManager.default
let inbox = fm.temporaryDirectory.appendingPathComponent("share-inbox-\(UUID().uuidString)", isDirectory: true)
defer { try? fm.removeItem(at: inbox) }
let now = Date()
func share(_ names: [String]) throws -> ShareInbox.Draft {
  let d = try ShareInbox.begin(in: inbox)
  for (n, name) in names.enumerated() { try Data("x".utf8).write(to: try d.slot(n).appendingPathComponent(name)) }
  return d
}
do {
  try share(["b.pdf"]).commit(now: now.addingTimeInterval(-10))
  try share(["IMG_1.heic", "IMG_1.heic"]).commit(now: now.addingTimeInterval(-60))
  let half = try share(["half.png"])
  try share(["old.png"]).commit(now: now.addingTimeInterval(-2 * 24 * 3600))
  let items = ShareInbox.pending(in: inbox, now: now)
  expect(items.map(\.name), ["IMG_1.heic", "IMG_1.heic", "b.pdf"], "oldest first, in order, the old one gone")
  expect(fm.fileExists(atPath: half.folder.path), true, "a share being written is left alone")
  expect(items.allSatisfy { $0.path.hasPrefix($0.share + "/") && $0.share.hasPrefix(inbox.path + "/") }, true, "paths")
} catch {
  print("FAIL inbox: \(error)")
  exit(1)
}
print("ShareInbox: \(checks) checks passed")
