// SPDX-License-Identifier: AGPL-3.0-only
// The one copy of what the person picked in the system's photo picker, for every way the iPhone app picks: one photo
// (`pickMedia`), several (`pickMediaMany`) and the recent photos in "+" (PhotoStrip.swift, D-219). Each item is the
// original as the camera wrote it (D-159: the type MediaPick chooses, byte for byte), copied into the app's temporary
// folder, and then loses where it was taken (MediaPrivacy, D-170 item 9). A copy whose place could not be removed is
// deleted and left out: the person's location never goes with a photo, whichever picker it came from.
// `test/widget/photo_privacy_guard_test.dart` fails when another file of the app loads a picked item itself.
import Foundation
import UniformTypeIdentifiers

enum MediaCopy {
  /// Where the copies wait until the send takes them.
  static var folder: URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("antenna-photos", isDirectory: true)
  }

  /// The copy of one picked item: its path, or nil when it is neither a photo nor a video, could not be read or
  /// copied, or its place could not be removed.
  static func original(_ provider: NSItemProvider) async -> String? {
    guard let type = MediaPick.originalType(registered: provider.registeredTypeIdentifiers) else { return nil }
    let name = MediaPick.fileName(suggested: provider.suggestedName, type: type)
    let copied: String? = await withCheckedContinuation { done in
      _ = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, _ in
        // The system deletes `url` when this returns: copy it first, byte for byte.
        guard let url = url else {
          done.resume(returning: nil)
          return
        }
        let dest = folder.appendingPathComponent(UUID().uuidString, isDirectory: true).appendingPathComponent(name)
        do {
          try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(),
                                                  withIntermediateDirectories: true)
          try FileManager.default.copyItem(at: url, to: dest)
          done.resume(returning: dest.path)
        } catch {
          done.resume(returning: nil)
        }
      }
    }
    guard let path = copied else { return nil }
    do {
      try await MediaPrivacy.removeLocation(at: URL(fileURLWithPath: path), type: type)
      return path
    } catch {
      NSLog("antenna: the picked file's location could not be removed: \(error)")
      try? FileManager.default.removeItem(atPath: path)
      return nil
    }
  }

  /// The copies of several picked items, in the order given (all copied at once); an item that could not be copied
  /// is left out.
  static func originals(_ providers: [NSItemProvider]) async -> [String] {
    await withTaskGroup(of: (Int, String?).self) { group in
      for (i, provider) in providers.enumerated() {
        group.addTask { (i, await original(provider)) }
      }
      var paths = [String?](repeating: nil, count: providers.count)
      for await (i, path) in group {
        paths[i] = path
      }
      return paths.compactMap { $0 }
    }
  }

  /// Copies of earlier picks (a video can be large) go after a day: by then each was sent or dropped. The smaller
  /// copies made for a send (MediaSmaller) too.
  static func sweepOld() {
    for name in ["antenna-photos", "antenna-smaller"] {
      sweep(FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true))
    }
  }

  /// Removes what in [dir] is older than a day.
  static func sweep(_ dir: URL) {
    let fm = FileManager.default
    let old = Date().addingTimeInterval(-24 * 3600)
    guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])
    else { return }
    for item in items {
      let changed = (try? item.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
      if let changed = changed, changed < old {
        try? fm.removeItem(at: item)
      }
    }
  }
}
