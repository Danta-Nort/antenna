// SPDX-License-Identifier: AGPL-3.0-only
// Markup on a copy in Quick Look (D-220): which files Apple's Markup edits, and where the copy Quick Look saves goes.
// Pure Foundation, no UIKit, so the same cases run with `swiftc` on a Mac without a simulator
// (RunnerTests/MarkupCopyCheck); MediaShowChannel.swift is the viewer around it.
import Foundation
import UniformTypeIdentifiers

enum MarkupCopy {
  /// Markup edits PDFs and pictures; anything else is shown without it.
  static func takes(_ url: URL) -> Bool {
    guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
    return type.conforms(to: .pdf) || type.conforms(to: .image)
  }

  /// Quick Look's edited copy at [saved] (which it may delete once its delegate returns), copied now into a folder of
  /// its own, `<tmp>/antenna-edited/<random>/<name>`, named as the original [original]. The original is never touched.
  static func keep(_ saved: URL, as original: URL, tmp: URL = FileManager.default.temporaryDirectory) throws -> URL {
    let fm = FileManager.default
    let dir = tmp.appendingPathComponent("antenna-edited", isDirectory: true)
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    let to = dir.appendingPathComponent(original.lastPathComponent)
    do {
      try fm.createDirectory(at: dir, withIntermediateDirectories: true)
      try fm.copyItem(at: saved, to: to)
    } catch {
      try? fm.removeItem(at: dir)
      throw error
    }
    return to
  }

  /// Deletes a copy [keep] made, with its folder; nothing outside an `antenna-edited/<random>/` folder.
  static func drop(_ copy: URL) {
    let dir = copy.deletingLastPathComponent()
    guard dir.deletingLastPathComponent().lastPathComponent == "antenna-edited" else { return }
    try? FileManager.default.removeItem(at: dir)
  }
}
