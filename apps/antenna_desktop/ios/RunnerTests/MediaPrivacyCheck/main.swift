// SPDX-License-Identifier: AGPL-3.0-only
// MediaPrivacy.swift as a plain program: a Mac makes a JPEG, a HEIC and a QuickTime movie with a place in them, and
// checks that the place goes while everything else stays (the pixels, the other metadata, the video's samples), and
// that a file with no place is left byte for byte:
//   swiftc -parse-as-library -o "$TMPDIR/media-privacy" ios/Runner/MediaPrivacy.swift \
//     ios/RunnerTests/MediaPrivacyCheck/main.swift
//   "$TMPDIR/media-privacy"         # prints "MediaPrivacy: N checks passed"
import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

var checks = 0
func expect(_ ok: Bool, _ what: String) {
  checks += 1
  if !ok {
    print("FAIL \(what)")
    exit(1)
  }
}

let dir = FileManager.default.temporaryDirectory.appendingPathComponent("media-privacy-\(UUID().uuidString)")

func image() -> CGImage {
  let w = 64, h = 48
  let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
  for y in 0..<h {
    for x in 0..<w {
      ctx.setFillColor(red: CGFloat(x) / CGFloat(w), green: CGFloat(y) / CGFloat(h), blue: 0.4, alpha: 1)
      ctx.fill(CGRect(x: x, y: y, width: 1, height: 1))
    }
  }
  return ctx.makeImage()!
}

func writePhoto(_ url: URL, type: UTType, gps: Bool) {
  let out = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil)!
  var props: [CFString: Any] = [
    kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2026:11:30 10:00:00"],
    kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Example Camera"],
    kCGImageDestinationLossyCompressionQuality: 0.9,
  ]
  if gps {
    props[kCGImagePropertyGPSDictionary] = [
      kCGImagePropertyGPSLatitude: 25.2, kCGImagePropertyGPSLatitudeRef: "N",
      kCGImagePropertyGPSLongitude: 55.27, kCGImagePropertyGPSLongitudeRef: "E",
    ]
  }
  CGImageDestinationAddImage(out, image(), props as CFDictionary)
  precondition(CGImageDestinationFinalize(out))
}

func props(_ url: URL) -> [CFString: Any] {
  let src = CGImageSourceCreateWithURL(url as CFURL, nil)!
  return CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as! [CFString: Any]
}

func pixels(_ url: URL) -> Data {
  let src = CGImageSourceCreateWithURL(url as CFURL, nil)!
  let img = CGImageSourceCreateImageAtIndex(src, 0, nil)!
  return img.dataProvider!.data! as Data
}

func checkPhoto(_ type: UTType, _ ext: String) async throws {
  let url = dir.appendingPathComponent("photo.\(ext)")
  writePhoto(url, type: type, gps: true)
  expect(MediaPrivacy.photoHasLocation(at: url), "\(ext): the place is there before")
  let before = pixels(url)
  try await MediaPrivacy.removeLocation(at: url, type: type)
  expect(!MediaPrivacy.photoHasLocation(at: url), "\(ext): the place is gone")
  let p = props(url)
  let exif = p[kCGImagePropertyExifDictionary] as? [CFString: Any]
  let tiff = p[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
  expect(exif?[kCGImagePropertyExifDateTimeOriginal] as? String == "2026:11:30 10:00:00", "\(ext): the date stays")
  expect(tiff?[kCGImagePropertyTIFFMake] as? String == "Example Camera", "\(ext): the camera stays")
  let same = pixels(url) == before
  print("\(ext): pixels \(same ? "unchanged" : "written again at full quality")")
  if type == .jpeg { expect(same, "jpeg: the image data copied, not re-encoded") }

  let plain = dir.appendingPathComponent("plain.\(ext)")
  writePhoto(plain, type: type, gps: false)
  let bytes = try Data(contentsOf: plain)
  try await MediaPrivacy.removeLocation(at: plain, type: type)
  expect(try Data(contentsOf: plain) == bytes, "\(ext): no place, byte for byte")
}

func writeMovie(_ url: URL, location: Bool) async throws {
  let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
  let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
    AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 48,
  ])
  let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
  writer.add(input)
  var meta: [AVMetadataItem] = []
  let title = AVMutableMetadataItem()
  title.identifier = .quickTimeMetadataTitle
  title.value = "Example title" as NSString
  meta.append(title)
  if location {
    let place = AVMutableMetadataItem()
    place.identifier = .quickTimeMetadataLocationISO6709
    place.value = "+25.2000+055.2700/" as NSString
    meta.append(place)
  }
  writer.metadata = meta
  precondition(writer.startWriting())
  writer.startSession(atSourceTime: .zero)
  for i in 0..<10 {
    while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 1_000_000) }
    var buffer: CVPixelBuffer?
    CVPixelBufferCreate(nil, 64, 48, kCVPixelFormatType_32BGRA, nil, &buffer)
    adaptor.append(buffer!, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: 10))
  }
  input.markAsFinished()
  await writer.finishWriting()
  precondition(writer.status == .completed, "\(String(describing: writer.error))")
}

func samples(_ url: URL) async throws -> (Int, FourCharCode) {
  let asset = AVURLAsset(url: url)
  let track = try await asset.loadTracks(withMediaType: .video).first!
  let format = try await track.load(.formatDescriptions).first!
  let reader = try AVAssetReader(asset: asset)
  let out = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
  reader.add(out)
  reader.startReading()
  var n = 0
  while out.copyNextSampleBuffer() != nil { n += 1 }
  return (n, CMFormatDescriptionGetMediaSubType(format))
}

func checkMovie() async throws {
  let url = dir.appendingPathComponent("video.mov")
  try await writeMovie(url, location: true)
  expect(try await MediaPrivacy.videoHasLocation(at: url), "mov: the place is there before")
  let before = try await samples(url)
  try await MediaPrivacy.removeLocation(at: url, type: .quickTimeMovie)
  expect(!(try await MediaPrivacy.videoHasLocation(at: url)), "mov: the place is gone")
  let after = try await samples(url)
  expect(after.0 == before.0 && after.1 == before.1, "mov: the same samples in the same format (passthrough)")

  let plain = dir.appendingPathComponent("plain.mov")
  try await writeMovie(plain, location: false)
  let bytes = try Data(contentsOf: plain)
  try await MediaPrivacy.removeLocation(at: plain, type: .quickTimeMovie)
  expect(try Data(contentsOf: plain) == bytes, "mov: no place, byte for byte")
}

@main
struct Check {
  static func main() async throws {
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try await checkPhoto(.jpeg, "jpg")
    try await checkPhoto(.heic, "heic")
    try await checkMovie()
    print("MediaPrivacy: \(checks) checks passed")
  }
}
