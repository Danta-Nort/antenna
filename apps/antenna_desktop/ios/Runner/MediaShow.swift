// SPDX-License-Identifier: AGPL-3.0-only
// The OS's own decoders for camera photos and videos (D-165), shared by the iPhone's and the Mac's Runner (the Mac's
// project compiles this very file: macos/Runner.xcodeproj names it by path). No UI and no Flutter here: the channel
// glue is MediaShowChannel.swift in each Runner, so this file is type-checked and run on a Mac with plain `swiftc`
// (tools/media-show-check.sh).
//
// - `photo`: a display copy of a HEIC, HEIF or AVIF photo (or any image ImageIO opens): ImageIO's thumbnail at most
//   `max` pixels on the longer side, the orientation applied, redrawn into sRGB 8-bit and encoded as JPEG without
//   metadata. Its shown size and whether the original carries an HDR gain map come back with it.
// - `video`: a QuickTime or MP4 video's first frame as its poster (AVAssetImageGenerator, the track's transform
//   applied), the same JPEG, with the shown size, the length and whether the video track is HDR.
// - `thumbnail` (D-226): a contact's photo or video as a picture made by Quick Look's thumbnail service
//   (QLThumbnailGenerator). The system decodes the file in its own thumbnail extension (ImageThumbnailExtension and
//   AudiovisualThumbnailExtension, the `com.apple.quicklook.thumbnail.secure` extension point, a process of its own
//   with the `quicklook-thumbnail-secure` sandbox profile), and only the pixels reach the app. Only the camera types
//   are asked for (HEIC, HEIF, AVIF, QuickTime, MP4), so a file of another type never reaches another of the
//   service's renderers. The pixels are redrawn into sRGB; a colour space that is not one of the system's named ones is
//   dropped (the pixels taken as sRGB), so no profile from the file is interpreted here. The size is the thumbnail's.
// - `compatible`: JPEG at full size with the original's metadata (the orientation applied to the pixels), or MP4 with
//   H.264 and AAC (AVAssetExportPresetHighestQuality) whose video composition asks for BT.709 colour, which makes
//   AVFoundation tone-map HDR to SDR. The original is only read.
//
// - `StreamLoader` (D-166): a player's asset over a contact's video that is still arriving. Its URL has the scheme
//   `antenna-stream`, so AVFoundation asks the loader for every byte; the loader answers only with what its `read`
//   gives (the daemon's `file_range` through the app: verified, decrypted ranges after the video's index passed the
//   daemon's check), in pieces of at most 512 KiB, and fails a request whose bytes did not come.
//
// Limits: a photo over `maxPhotoPixels` is not decoded (a decompression bomb gets no picture); the thumbnail API decodes
// at the asked size, not at the original's.
import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import QuickLookThumbnailing
import UniformTypeIdentifiers

enum MediaShow {
  enum Failure: Error, CustomStringConvertible {
    case unreadable(String)
    case unsupported(String)
    case convert(String)

    /// The channel's error code (lib/host/media_show.dart).
    var code: String {
      switch self {
      case .unreadable: return "unreadable"
      case .unsupported: return "unsupported"
      case .convert: return "convert"
      }
    }

    var description: String {
      switch self {
      case .unreadable(let s), .unsupported(let s), .convert(let s): return s
      }
    }
  }

  /// Pixels for the screen and what the OS knows about the original.
  struct Render {
    let jpeg: Data
    let width: Int
    let height: Int
    let durationMs: Int?
    let hdr: Bool

    var channelValue: [String: Any] {
      var out: [String: Any] = ["bytes": jpeg, "width": width, "height": height, "hdr": hdr]
      if let d = durationMs { out["durationMs"] = d }
      return out
    }
  }

  /// The most pixels a photo may have to be decoded at all (200 megapixels: more than any phone's camera).
  static let maxPhotoPixels = 200_000_000

  /// The largest display copy anyone asks for.
  static let maxSide = 8192

  // MARK: Photos

  static func photo(_ url: URL, max: Int) throws -> Render {
    let src = try imageSource(url)
    let (w, h) = try shownSize(src)
    guard w * h <= maxPhotoPixels else { throw Failure.unreadable("\(w)×\(h) is too large") }
    let side = Swift.max(1, Swift.min(max, maxSide, Swift.max(w, h)))
    guard let image = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbnailOptions(side)) else {
      throw Failure.unreadable("no picture")
    }
    return Render(jpeg: try jpeg(srgb(image)), width: w, height: h, durationMs: nil, hdr: hasGainMap(src))
  }

  static func imageSource(_ url: URL) throws -> CGImageSource {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
      CGImageSourceGetCount(src) > 0, CGImageSourceGetType(src) != nil
    else { throw Failure.unsupported("not an image ImageIO opens") }
    return src
  }

  /// The primary image's size as shown: width and height swapped for the EXIF orientations 5–8.
  static func shownSize(_ src: CGImageSource) throws -> (Int, Int) {
    let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] ?? [:]
    guard let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
      let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue, w > 0, h > 0
    else { throw Failure.unreadable("no size") }
    let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
    return orientation >= 5 && orientation <= 8 ? (h, w) : (w, h)
  }

  static func thumbnailOptions(_ side: Int) -> CFDictionary {
    [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: side,
      kCGImageSourceShouldCacheImmediately: true,
    ] as CFDictionary
  }

  /// The photo carries an HDR gain map (an iPhone's HDR photo, or ISO 21496-1).
  static func hasGainMap(_ src: CGImageSource) -> Bool {
    if CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, kCGImageAuxiliaryDataTypeHDRGainMap) != nil { return true }
    if #available(iOS 18.0, macOS 15.0, *) {
      return CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, kCGImageAuxiliaryDataTypeISOGainMap) != nil
    }
    return false
  }

  /// [image] redrawn into sRGB, 8 bits per component: what Flutter's decoder shows the same everywhere (a Display P3
  /// or 10-bit picture is converted, not reinterpreted).
  static func srgb(_ image: CGImage) throws -> CGImage {
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
      let ctx = CGContext(
        data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { throw Failure.unreadable("no drawing context") }
    ctx.interpolationQuality = .high
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    guard let out = ctx.makeImage() else { throw Failure.unreadable("no picture") }
    return out
  }

  /// JPEG of [image] at [quality], with no metadata.
  static func jpeg(_ image: CGImage, quality: Double = 0.85) throws -> Data {
    let data = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil)
    else { throw Failure.unreadable("no JPEG encoder") }
    CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
    guard CGImageDestinationFinalize(dest) else { throw Failure.unreadable("JPEG encoding failed") }
    return data as Data
  }

  // MARK: Videos

  static func video(_ url: URL, max: Int) async throws -> Render {
    let asset = AVURLAsset(url: url)
    guard let track = try await asset.loadTracks(withMediaType: .video).first else {
      throw Failure.unsupported("no video track")
    }
    let (natural, transform, traits) = try await track.load(.naturalSize, .preferredTransform, .mediaCharacteristics)
    let shown = natural.applying(transform)
    let w = Int(abs(shown.width).rounded()), h = Int(abs(shown.height).rounded())
    guard w > 0, h > 0 else { throw Failure.unreadable("no size") }
    let duration = try await asset.load(.duration)
    let side = CGFloat(Swift.max(1, Swift.min(max, maxSide)))
    let generator = AVAssetImageGenerator(asset: asset)
    generator.appliesPreferredTrackTransform = true
    generator.maximumSize = CGSize(width: side, height: side)
    let frame: CGImage
    if #available(iOS 16.0, macOS 13.0, *) {
      frame = try await generator.image(at: .zero).image
    } else {
      frame = try generator.copyCGImage(at: .zero, actualTime: nil)
    }
    let ms = duration.isNumeric ? Int((duration.seconds * 1000).rounded()) : nil
    return Render(
      jpeg: try jpeg(srgb(frame)), width: w, height: h, durationMs: ms, hdr: traits.contains(.containsHDRVideo))
  }

  // MARK: Thumbnails out of the app's process

  /// The types `thumbnail` asks the thumbnail service for: what the file check names a camera photo or video.
  static let thumbnailTypes: [UTType] =
    [.heic, .heif, .quickTimeMovie, .mpeg4Movie] + [UTType("public.avif")].compactMap { $0 }

  /// The file's type by its name (the daemon saved it under the name the check agreed with), when it is a camera type.
  static func thumbnailType(_ url: URL) -> UTType? {
    guard let t = UTType(filenameExtension: url.pathExtension) else { return nil }
    return thumbnailTypes.first { t.conforms(to: $0) }
  }

  static func thumbnail(_ url: URL, max: Int) async throws -> Render {
    guard thumbnailType(url) != nil else { throw Failure.unsupported("not a camera photo or video") }
    let side = CGFloat(Swift.max(1, Swift.min(max, maxSide)))
    let request = QLThumbnailGenerator.Request(
      fileAt: url, size: CGSize(width: side, height: side), scale: 1, representationTypes: .thumbnail)
    request.iconMode = false
    let rep: QLThumbnailRepresentation
    do {
      rep = try await QLThumbnailGenerator.shared.generateBestRepresentation(for: request)
    } catch {
      throw Failure.unreadable("no thumbnail: \(error.localizedDescription)")
    }
    guard rep.type == .thumbnail else { throw Failure.unreadable("no thumbnail") }
    let image = try srgb(try ownColourSpace(rep.cgImage))
    return Render(jpeg: try jpeg(image), width: image.width, height: image.height, durationMs: nil, hdr: false)
  }

  /// [image] as it is when its colour space is one of the system's named ones (sRGB, Display P3, …); otherwise the
  /// same pixels taken as sRGB, so a profile carried over from the file is never interpreted in this process; no
  /// picture when that cannot be done.
  static func ownColourSpace(_ image: CGImage) throws -> CGImage {
    if image.colorSpace?.name != nil { return image }
    guard let srgb = CGColorSpace(name: CGColorSpace.sRGB), image.colorSpace?.model == .rgb,
      let copy = image.copy(colorSpace: srgb)
    else { throw Failure.unreadable("the thumbnail's colour space is not one of the system's") }
    return copy
  }

  // MARK: Compatible copies

  /// A compatible copy of the photo or video at `source` in a new folder under `dir`, named like it with `.jpg` or
  /// `.mp4`.
  static func compatible(of source: URL, into dir: URL) async throws -> URL {
    let folder = dir.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let base = source.deletingPathExtension().lastPathComponent
    do {
      if isVideo(source) {
        return try await compatibleVideo(source, to: folder.appendingPathComponent("\(base).mp4"))
      }
      return try compatiblePhoto(source, to: folder.appendingPathComponent("\(base).jpg"))
    } catch {
      try? FileManager.default.removeItem(at: folder)
      throw error
    }
  }

  /// A movie by its name's type (the daemon saved it under the name the check agreed with).
  static func isVideo(_ url: URL) -> Bool {
    (UTType(filenameExtension: url.pathExtension) ?? .data).conforms(to: .movie)
  }

  static func compatiblePhoto(_ source: URL, to dest: URL) throws -> URL {
    let src = try imageSource(source)
    let (w, h) = try shownSize(src)
    guard w * h <= maxPhotoPixels else { throw Failure.convert("\(w)×\(h) is too large") }
    guard let image = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbnailOptions(Swift.max(w, h))) else {
      throw Failure.convert("no picture")
    }
    // The original's metadata (EXIF, GPS, TIFF, IPTC) stays; the orientation is now in the pixels.
    var props = (CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]) ?? [:]
    props[kCGImagePropertyOrientation] = 1
    if var tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
      tiff[kCGImagePropertyTIFFOrientation] = 1
      props[kCGImagePropertyTIFFDictionary] = tiff
    }
    props[kCGImagePropertyPixelWidth] = nil
    props[kCGImagePropertyPixelHeight] = nil
    props[kCGImageDestinationLossyCompressionQuality] = 0.92
    guard let out = CGImageDestinationCreateWithURL(dest as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
      throw Failure.convert("no JPEG encoder")
    }
    CGImageDestinationAddImage(out, try srgb(image), props as CFDictionary)
    guard CGImageDestinationFinalize(out) else { throw Failure.convert("JPEG encoding failed") }
    return dest
  }

  static func compatibleVideo(_ source: URL, to dest: URL) async throws -> URL {
    let asset = AVURLAsset(url: source)
    guard try await !asset.loadTracks(withMediaType: .video).isEmpty else {
      throw Failure.convert("no video track")
    }
    guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality) else {
      throw Failure.convert("no H.264 export for this video")
    }
    // BT.709 primaries, transfer function and matrix: AVFoundation converts HLG, PQ and wide gamut to SDR.
    let composition: AVMutableVideoComposition
    if #available(iOS 16.0, macOS 13.0, *) {
      composition = try await AVMutableVideoComposition.videoComposition(withPropertiesOf: asset)
    } else {
      composition = AVMutableVideoComposition(propertiesOf: asset)
    }
    composition.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
    composition.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
    composition.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
    session.videoComposition = composition
    session.shouldOptimizeForNetworkUse = true
    if #available(iOS 18.0, macOS 15.0, *) {
      do {
        try await session.export(to: dest, as: .mp4)
      } catch {
        throw Failure.convert(error.localizedDescription)
      }
    } else {
      session.outputURL = dest
      session.outputFileType = .mp4
      await session.export()
      guard session.status == .completed else {
        throw Failure.convert(session.error?.localizedDescription ?? "export stopped")
      }
    }
    return dest
  }

  /// The URL scheme of a video read through a [StreamLoader].
  static let streamScheme = "antenna-stream"

  /// The type AVFoundation needs for a stream of `mime`; `nil` for anything that is not a QuickTime or MP4 video.
  static func streamType(_ mime: String) -> String? {
    switch mime {
    case "video/quicktime": return AVFileType.mov.rawValue
    case "video/mp4": return AVFileType.mp4.rawValue
    default: return nil
    }
  }

  /// A player's asset over a video that is still arriving (D-166): AVFoundation asks for byte ranges in the order it
  /// needs them (the head, the index at the end, then the samples and wherever the person seeks), and gets only what
  /// `read` hands back. Keep the loader alive as long as the player: the resource loader holds it weakly.
  final class StreamLoader: NSObject, AVAssetResourceLoaderDelegate {
    /// Gives `length` bytes from `offset` to `done`, or `nil` when they did not come.
    typealias Read = (_ offset: Int64, _ length: Int, _ done: @escaping (Data?) -> Void) -> Void

    /// The most bytes asked for at once.
    static let piece = 512 * 1024

    let size: Int64
    let type: String
    private let read: Read
    let queue = DispatchQueue(label: "antenna.media.stream")
    /// The ranges asked for, in order (for the check tool and the logs).
    private(set) var asked: [(Int64, Int)] = []

    init(size: Int64, type: String, read: @escaping Read) {
      self.size = size
      self.type = type
      self.read = read
    }

    /// An asset whose every byte comes through this loader.
    func asset(name: String) -> AVURLAsset {
      var c = URLComponents()
      c.scheme = MediaShow.streamScheme
      c.host = "video"
      c.path = "/" + name.filter { $0.isLetter || $0.isNumber || $0 == "-" }
      let asset = AVURLAsset(url: c.url ?? URL(fileURLWithPath: "/dev/null"))
      asset.resourceLoader.setDelegate(self, queue: queue)
      return asset
    }

    func resourceLoader(
      _ resourceLoader: AVAssetResourceLoader,
      shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest
    ) -> Bool {
      guard request.request.url?.scheme == MediaShow.streamScheme else { return false }
      if let info = request.contentInformationRequest {
        info.contentType = type
        info.contentLength = size
        info.isByteRangeAccessSupported = true
      }
      guard let data = request.dataRequest else {
        request.finishLoading()
        return true
      }
      let end =
        data.requestsAllDataToEndOfResource
        ? size : min(size, data.requestedOffset + Int64(data.requestedLength))
      pump(request, from: data.currentOffset, to: end)
      return true
    }

    private func pump(_ request: AVAssetResourceLoadingRequest, from: Int64, to end: Int64) {
      if request.isCancelled || request.isFinished { return }
      if from >= end {
        request.finishLoading()
        return
      }
      let n = Int(min(end - from, Int64(Self.piece)))
      asked.append((from, n))
      read(from, n) { [weak self] data in
        guard let self = self else { return }
        self.queue.async {
          if request.isCancelled || request.isFinished { return }
          guard let data = data, !data.isEmpty, data.count <= n else {
            request.finishLoading(
              with: NSError(
                domain: "antenna.media", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "the range did not arrive"]))
            return
          }
          request.dataRequest?.respond(with: data)
          self.pump(request, from: from + Int64(data.count), to: end)
        }
      }
    }
  }
}
