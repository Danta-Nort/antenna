// SPDX-License-Identifier: AGPL-3.0-only
// The smaller copy of a photo or video, made only when the owner chose "Smaller" in Settings or turned "Original" off
// for one send (D-159). The original is never changed; the copy goes into the app's temporary folder and keeps the
// picked file's metadata (when it was taken; where, the picker removed already: MediaPrivacy).
// - Photos: ImageIO re-encodes to JPEG, longest side 2,048 px, the orientation applied to the pixels.
// - Videos: AVAssetExportSession to HEVC at 1080p (smaller sources are not enlarged), the movie box at the front.
import AVFoundation
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum MediaSmaller {
  enum Failure: Error {
    case unreadable
    case encode
    case export(String)
  }

  /// The longest side of a smaller photo.
  static let photoSide = 2048

  /// A smaller copy of the photo or video at `source` in a new folder under `dir`.
  static func copy(of source: URL, into dir: URL) async throws -> URL {
    let folder = dir.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let base = source.deletingPathExtension().lastPathComponent
    let type = UTType(filenameExtension: source.pathExtension) ?? .data
    if MediaPick.isVideo(type) {
      return try await video(source, to: folder.appendingPathComponent("\(base).mov"))
    }
    return try photo(source, to: folder.appendingPathComponent("\(base).jpg"))
  }

  static func photo(_ source: URL, to dest: URL) throws -> URL {
    guard let src = CGImageSourceCreateWithURL(source as CFURL, nil) else { throw Failure.unreadable }
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: photoSide,
    ]
    guard let image = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary) else {
      throw Failure.unreadable
    }
    // The picked file's metadata (EXIF, TIFF, IPTC; no GPS, MediaPrivacy) stays; the orientation is now in the pixels.
    var props = (CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]) ?? [:]
    props[kCGImagePropertyOrientation] = 1
    if var tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
      tiff[kCGImagePropertyTIFFOrientation] = 1
      props[kCGImagePropertyTIFFDictionary] = tiff
    }
    props[kCGImagePropertyPixelWidth] = nil
    props[kCGImagePropertyPixelHeight] = nil
    props[kCGImageDestinationLossyCompressionQuality] = 0.85
    guard let out = CGImageDestinationCreateWithURL(dest as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
      throw Failure.encode
    }
    CGImageDestinationAddImage(out, image, props as CFDictionary)
    guard CGImageDestinationFinalize(out) else { throw Failure.encode }
    return dest
  }

  static func video(_ source: URL, to dest: URL) async throws -> URL {
    let asset = AVURLAsset(url: source)
    guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHEVC1920x1080) else {
      throw Failure.export("no HEVC 1080p export for this video")
    }
    session.shouldOptimizeForNetworkUse = true
    if #available(iOS 18.0, *) {
      try await session.export(to: dest, as: .mov)
    } else {
      session.outputURL = dest
      session.outputFileType = .mov
      await session.export()
      guard session.status == .completed else {
        throw Failure.export(session.error?.localizedDescription ?? "export stopped")
      }
    }
    return dest
  }
}
