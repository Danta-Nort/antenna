// SPDX-License-Identifier: AGPL-3.0-only
// Pictures, videos and files on the pasteboard (T-35), without Flutter: whether the pasteboard offers them (asked by
// their types alone, which never makes iOS ask "Allow Paste?") and the copies of them in a folder of their own. Shared
// by the Flutter Runner's channel (AntennaPaste.swift) and the native iPhone app's composer (apps/antenna_ios_native,
// whose project.yml names this file by path). Pictures keep their own format (HEIC, PNG, JPEG as copied) and get the
// computer's paste names (`image-2026-12-04-153000.heic`); a file keeps its name.
import UIKit
import UniformTypeIdentifiers

enum PasteFiles {
  /// Pictures, videos or files and no text, judged by the types alone (no "Allow Paste?").
  static func offersFiles(_ pb: UIPasteboard) -> Bool {
    if pb.hasStrings { return false }
    if pb.hasImages { return true }
    return pb.types.contains(where: ShareInbox.isFileType)
  }

  /// Copies every picture, video and file on [pb] into `<root>/<random>/<name>`, at most one album; the copies' URLs in
  /// the pasteboard's order. An item that cannot be read is left out.
  static func write(_ pb: UIPasteboard, into root: URL, now: Date = Date()) -> [URL] {
    var out: [URL] = []
    var pictures = 0
    for i in 0..<pb.numberOfItems where out.count < ShareInbox.maxItems {
      let set = IndexSet(integer: i)
      guard let types = pb.types(forItemSet: set)?.first, let source = ShareInbox.source(registered: types) else {
        continue
      }
      switch source {
      case .data(let type):
        guard let data = pb.data(forPasteboardType: type.identifier, inItemSet: set)?.first, !data.isEmpty else {
          continue
        }
        pictures += 1
        if let url = save(root, ShareInbox.pastedName(type: type, at: now, n: pictures), { try data.write(to: $0) }) {
          out.append(url)
        }
      case .fileURL:
        guard let raw = pb.data(forPasteboardType: UTType.fileURL.identifier, inItemSet: set)?.first,
          let file = URL(dataRepresentation: raw, relativeTo: nil), file.isFileURL
        else { continue }
        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }
        let name = ShareInbox.fileName(suggested: file.lastPathComponent, type: nil, fallback: nil)
        if let url = save(root, name, { try FileManager.default.copyItem(at: file, to: $0) }) { out.append(url) }
      }
    }
    return out
  }

  /// One copy in a folder of its own (the outgoing folder's layout: `<root>/<folder>/<name>`).
  static func save(_ root: URL, _ name: String, _ write: (URL) throws -> Void) -> URL? {
    let dir = root.appendingPathComponent(UUID().uuidString.lowercased(), isDirectory: true)
    do {
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      let dest = dir.appendingPathComponent(name)
      try write(dest)
      return dest
    } catch {
      NSLog("antenna: pasted item not copied: %@", (error as NSError).domain)
      try? FileManager.default.removeItem(at: dir)
      return nil
    }
  }
}
