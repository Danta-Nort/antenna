// SPDX-License-Identifier: AGPL-3.0-only
// Where a photo or a video was taken stays on the phone (D-170 item 9): the picked copy loses its location before
// anything is made of it, so neither "Original" nor "Smaller" sends it, as Signal, WhatsApp and Telegram do. Nothing
// else changes:
// - Photos: ImageIO copies the image data as it is and rewrites only the metadata, without GPS
//   (`CGImageDestinationCopyImageSource` with `kCGImageMetadataShouldExcludeGPS`); a format it cannot copy that way is
//   written again from the decoded image at full quality, its other metadata kept.
// - Videos: a passthrough export (the tracks as they are, no re-encoding) with the sharing filter, which leaves out
//   the location items.
// A file with no location is not touched (byte for byte). A location that could not be removed is an error: the
// caller then attaches nothing rather than the place.
import AVFoundation
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum MediaPrivacy {
  enum Failure: Error {
    case unreadable
    case write
    case stillThere
  }

  /// Removes the location from the photo or video at `url`, in place.
  static func removeLocation(at url: URL, type: UTType) async throws {
    if type.conforms(to: .image) {
      try removeFromPhoto(at: url)
    } else if type.conforms(to: .movie) {
      try await removeFromVideo(at: url, type: type)
    }
  }

  // MARK: Photos

  /// Whether any image in the file carries a GPS dictionary (EXIF GPS; ImageIO lists XMP GPS there too).
  static func photoHasLocation(at url: URL) -> Bool {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return false }
    return hasLocation(src)
  }

  private static func hasLocation(_ src: CGImageSource) -> Bool {
    for i in 0..<CGImageSourceGetCount(src) {
      let props = CGImageSourceCopyPropertiesAtIndex(src, i, nil) as? [CFString: Any]
      if props?[kCGImagePropertyGPSDictionary] != nil { return true }
    }
    return false
  }

  static func removeFromPhoto(at url: URL) throws {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
          let uti = CGImageSourceGetType(src) else { throw Failure.unreadable }
    guard hasLocation(src) else { return }
    let count = CGImageSourceGetCount(src)
    let tmp = sibling(of: url)
    defer { try? FileManager.default.removeItem(at: tmp) }
    if !copyWithoutGPS(src, uti: uti, count: count, to: tmp) {
      try rewriteWithoutGPS(src, uti: uti, count: count, to: tmp)
    }
    guard !photoHasLocation(at: tmp) else { throw Failure.stillThere }
    _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
  }

  /// The lossless way: the image data copied, the metadata without GPS. The source's metadata is passed in and merged:
  /// with the exclusion alone, a JPEG came out with no metadata at all and a HEIC with its GPS still in (checked on
  /// macOS 27, RunnerTests/MediaPrivacyCheck).
  private static func copyWithoutGPS(_ src: CGImageSource, uti: CFString, count: Int, to dest: URL) -> Bool {
    guard let out = CGImageDestinationCreateWithURL(dest as CFURL, uti, count, nil) else { return false }
    var options: [CFString: Any] = [kCGImageMetadataShouldExcludeGPS: true, kCGImageDestinationMergeMetadata: true]
    if let meta = CGImageSourceCopyMetadataAtIndex(src, 0, nil) { options[kCGImageDestinationMetadata] = meta }
    return CGImageDestinationCopyImageSource(out, src, options as CFDictionary, nil)
  }

  /// The fallback: each image written again at full quality, its properties kept but GPS.
  private static func rewriteWithoutGPS(_ src: CGImageSource, uti: CFString, count: Int, to dest: URL) throws {
    guard let out = CGImageDestinationCreateWithURL(dest as CFURL, uti, count, nil) else { throw Failure.write }
    for i in 0..<count {
      var props = (CGImageSourceCopyPropertiesAtIndex(src, i, nil) as? [CFString: Any]) ?? [:]
      props[kCGImagePropertyGPSDictionary] = kCFNull
      props[kCGImageDestinationLossyCompressionQuality] = 1.0
      CGImageDestinationAddImageFromSource(out, src, i, props as CFDictionary)
    }
    guard CGImageDestinationFinalize(out) else { throw Failure.write }
  }

  // MARK: Videos

  static func videoHasLocation(at url: URL) async throws -> Bool {
    let items = try await AVURLAsset(url: url).load(.metadata)
    return items.contains(where: isLocation)
  }

  private static func isLocation(_ item: AVMetadataItem) -> Bool {
    if item.commonKey == .commonKeyLocation { return true }
    return item.identifier?.rawValue.lowercased().contains("location") ?? false
  }

  static func removeFromVideo(at url: URL, type: UTType) async throws {
    let asset = AVURLAsset(url: url)
    guard try await asset.load(.metadata).contains(where: isLocation) else { return }
    guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
      throw Failure.write
    }
    let tmp = sibling(of: url)
    defer { try? FileManager.default.removeItem(at: tmp) }
    let fileType: AVFileType = type.conforms(to: .mpeg4Movie) ? .mp4 : .mov
    export.metadataItemFilter = .forSharing()
    // The movie's own metadata, without its location, goes along (the filter applies to it as well)
    export.metadata = try await asset.load(.metadata).filter { !isLocation($0) }
    if #available(iOS 18, macOS 15, *) {
      try await export.export(to: tmp, as: fileType)
    } else {
      try await exportBefore18(export, to: tmp, as: fileType)
    }
    guard try await !videoHasLocation(at: tmp) else { throw Failure.stillThere }
    _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
  }

  @available(iOS, deprecated: 18)
  @available(macOS, deprecated: 15)
  private static func exportBefore18(_ export: AVAssetExportSession, to url: URL, as type: AVFileType) async throws {
    export.outputURL = url
    export.outputFileType = type
    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
      export.exportAsynchronously { done.resume() }
    }
    guard export.status == .completed else { throw export.error ?? Failure.write }
  }

  /// A temporary file next to `url` with the same extension (the writers pick the format by it).
  private static func sibling(of url: URL) -> URL {
    url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString)-\(url.lastPathComponent)")
  }
}
