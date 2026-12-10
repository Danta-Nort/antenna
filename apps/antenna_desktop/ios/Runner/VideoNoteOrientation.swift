// SPDX-License-Identifier: AGPL-3.0-only
// Which way a circle's camera frames are turned (D-213, T-42). Pure: angles in, an angle out, so `RunnerTests` (and a
// plain `swiftc` run on a Mac, see TROUBLESHOOTING "A circle records sideways") check it without a camera.
//
// A capture connection turns its frames by `videoRotationAngle` (degrees, clockwise). Every iPhone front camera up to
// the iPhone 16 and every back camera have their sensor mounted landscape: the connection starts at 0 and portrait
// is 90. The Center Stage front camera of the iPhone 17, iPhone Air and iPhone 17 Pro is mounted portrait; to keep
// older apps working, its video data output's connection starts at a non-zero angle that still hands out the old
// landscape frames, and portrait is 0 there (Apple's rotation coordinator says 0 for portrait on that camera). A
// fixed 90 turned that camera's frames a quarter too far: sideways circles. Portrait is therefore always a quarter
// turn on from where the connection starts, read from each new connection (a flip makes a new one).
import CoreGraphics

enum VideoNoteOrientation {
  /// The connection's angle for upright portrait frames, given the angle it started at.
  static func portrait(startAngle: CGFloat) -> CGFloat {
    let a = (startAngle + 90).truncatingRemainder(dividingBy: 360)
    return a < 0 ? a + 360 : a
  }

  /// A frame of a phone held upright is at least as tall as it is wide before its centre square is cut.
  static func upright(width: Int, height: Int) -> Bool {
    height >= width
  }
}
