// SPDX-License-Identifier: AGPL-3.0-only
// Which file of a picked photo or video the app copies, and under what name (D-159). Pure: types in, a type and a
// name out, so `RunnerTests` (and a plain `swiftc` run on a Mac, see TROUBLESHOOTING "The photo picker transcodes
// HEIC to JPEG") check it against the system's own type database.
//
// The photo picker lists an item's representations most faithful first (`registeredTypeIdentifiers`). With the
// configuration's `preferredAssetRepresentationMode = .current` that list holds the file the camera wrote: public.heic
// for a photo, com.apple.quicktime-movie for a video, public.jpeg or public.png for what was saved that way. The first
// one that is a photo or a video is the original. A Live Photo lists its bundle (com.apple.live-photo-bundle, neither
// an image nor a movie) before its still: the still is sent.
import Foundation
import UniformTypeIdentifiers

enum MediaPick {
  /// The original's type among the identifiers the item provider registered, in its order; `nil` when none is a
  /// photo or a video.
  static func originalType(registered: [String]) -> UTType? {
    for id in registered {
      guard let type = UTType(id) else { continue }
      if type.conforms(to: .image) || type.conforms(to: .movie) {
        return type
      }
    }
    return nil
  }

  /// A video (handled by AVFoundation when made smaller), as opposed to a photo (ImageIO).
  static func isVideo(_ type: UTType) -> Bool {
    type.conforms(to: .movie)
  }

  /// The name the contact sees: the picker's suggested name (`IMG_0001`), path separators replaced, with the
  /// extension the type implies (`IMG_0001.heic`, `IMG_0002.mov`); "photo" or "video" when there is no name.
  static func fileName(suggested: String?, type: UTType) -> String {
    var base = (suggested ?? "")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: ":", with: "_")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if base.isEmpty || base.allSatisfy({ $0 == "." }) {
      base = isVideo(type) ? "video" : "photo"
    }
    guard let ext = type.preferredFilenameExtension else { return base }
    if (base as NSString).pathExtension.lowercased() == ext.lowercased() {
      return base
    }
    return "\(base).\(ext)"
  }
}
