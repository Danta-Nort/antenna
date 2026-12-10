// SPDX-License-Identifier: AGPL-3.0-only
// The cases of RunnerTests.swift for VideoNoteOrientation.swift, as a plain program (TROUBLESHOOTING "A circle records
// sideways"):
//   swiftc -o "$TMPDIR/circle-turn" ios/Runner/VideoNoteOrientation.swift ios/RunnerTests/VideoNoteOrientationCheck/main.swift
//   "$TMPDIR/circle-turn"            # prints "VideoNoteOrientation: 8 checks passed"
import CoreGraphics
import Foundation

var checks = 0
func expect<T: Equatable>(_ got: T, _ want: T, _ what: String) {
  checks += 1
  if got != want {
    print("FAIL \(what): \(got) != \(want)")
    exit(1)
  }
}

expect(VideoNoteOrientation.portrait(startAngle: 0), 90, "a landscape sensor (back cameras, front up to iPhone 16)")
expect(VideoNoteOrientation.portrait(startAngle: 270), 0, "the iPhone 17 Center Stage front camera")
expect(VideoNoteOrientation.portrait(startAngle: 90), 180, "a sensor mounted the other way")
expect(VideoNoteOrientation.portrait(startAngle: 180), 270, "upside down")
expect(VideoNoteOrientation.portrait(startAngle: -90), 0, "a negative start")
expect(VideoNoteOrientation.upright(width: 720, height: 1280), true, "portrait frames")
expect(VideoNoteOrientation.upright(width: 1280, height: 720), false, "sideways frames")
expect(VideoNoteOrientation.upright(width: 720, height: 720), true, "a square sensor's frames")
print("VideoNoteOrientation: \(checks) checks passed")
