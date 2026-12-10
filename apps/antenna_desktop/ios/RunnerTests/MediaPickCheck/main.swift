// SPDX-License-Identifier: AGPL-3.0-only
// The cases of RunnerTests.swift for MediaPick.swift, as a plain program: a Mac checks the picker's type choice against
// its own type database without a simulator (TROUBLESHOOTING "The photo picker transcodes HEIC to JPEG"):
//   swiftc -o "$TMPDIR/media-pick" ios/Runner/MediaPick.swift ios/RunnerTests/MediaPickCheck/main.swift
//   "$TMPDIR/media-pick"            # prints "MediaPick: 15 checks passed"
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

expect(MediaPick.originalType(registered: ["public.heic", "public.jpeg"]), .heic, "HEIC first")
expect(MediaPick.originalType(registered: ["com.apple.live-photo-bundle", "public.heic"]), .heic, "Live Photo's still")
expect(MediaPick.originalType(registered: ["com.apple.quicktime-movie"]), .quickTimeMovie, "MOV")
expect(MediaPick.originalType(registered: ["public.mpeg-4"]), .mpeg4Movie, "MP4")
expect(MediaPick.originalType(registered: ["public.jpeg"]), .jpeg, "JPEG")
expect(MediaPick.originalType(registered: ["public.plain-text", "com.adobe.pdf"]), nil, "no photo or video")
expect(MediaPick.originalType(registered: []), nil, "nothing")
expect(MediaPick.fileName(suggested: "IMG_0001", type: .heic), "IMG_0001.heic", "HEIC name")
expect(MediaPick.fileName(suggested: "IMG_0002", type: .quickTimeMovie), "IMG_0002.mov", "MOV name")
expect(MediaPick.fileName(suggested: "IMG_0003.HEIC", type: .heic), "IMG_0003.HEIC", "name with its extension")
expect(MediaPick.fileName(suggested: "a/b:c", type: .mpeg4Movie), "a_b_c.mp4", "separators")
expect(MediaPick.fileName(suggested: nil, type: .heic), "photo.heic", "no name")
expect(MediaPick.fileName(suggested: "..", type: .quickTimeMovie), "video.mov", "dots")
expect(MediaPick.isVideo(.quickTimeMovie), true, "a movie is a video")
expect(MediaPick.isVideo(.heic), false, "a photo is not")
print("MediaPick: \(checks) checks passed")
