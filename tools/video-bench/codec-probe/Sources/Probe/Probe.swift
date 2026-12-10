// SPDX-License-Identifier: AGPL-3.0-only
// The codec probe: encodes the clip with VideoToolbox as the WebRTC SDK (150.7871.04) sets up its encoders, decodes it, and scores
// every frame against the source: PSNR of luma and the blockiness index of tools/video-bench (the mean luma step
// across 8-pixel block edges over the step elsewhere; 1.0 = no grid). The same frames, timestamps and bitrates go to
// each encoder, so the difference is the encoder's rate control only (no network, no resolution changes):
//   H.264: High profile, low-latency rate control, data rate limits as the SDK sets them (10 × the target over 1 s,
//          the target over 5 s);
//   HEVC:  Main, no low-latency rate control (the SDK does not ask for it), average bitrate only.
// Phases: 2.5 Mbit/s at 1080p, 0.8 Mbit/s at 1080p (a dip before libwebrtc steps the size down), 0.8 Mbit/s at 540p
// (after it has). Results go to the log as lines starting with "PROBE".
import AVFoundation
import CoreImage
import Foundation
import VideoToolbox

struct ProbeError: Error, CustomStringConvertible {
  let description: String
}

func unwrap<T>(_ value: T?, _ what: String) throws -> T {
  guard let value else { throw ProbeError(description: "missing: \(what)") }
  return value
}

/// The codec probe's work, shared by the Mac's test and the iPhone app (App/main.swift). Each result line is passed to
/// [log] and starts with "PROBE".
public final class CodecProbe {
  public init(log: @escaping (String) -> Void) { self.log = log }
  let log: (String) -> Void
  struct Phase {
    let name: String
    let bitrate: Int
    let width: Int
    let height: Int
  }

  let phases = [
    Phase(name: "2.5M-1080p", bitrate: 2_500_000, width: 1920, height: 1080),
    Phase(name: "0.8M-1080p", bitrate: 800_000, width: 1920, height: 1080),
    Phase(name: "0.8M-540p", bitrate: 800_000, width: 960, height: 540),
  ]

  /// The codecs over the phases; [clip] is an MP4 of the source.
  public func runCodecs(clip: URL) async throws {
    let frames = try await loadClip(clip)
    guard frames.count > 60 else { throw ProbeError(description: "clip too short") }
    var summary: [String: Double] = [:]
    // H.264 also with a QP cap of 37 (kVTCompressionPropertyKey_MaxAllowedFrameQP): where the encoder keeps it, it
    // drops frames at the low bitrate instead, and the worst frame's PSNR rises.
    let encoders: [(String, CMVideoCodecType, Int)] = [
      ("h264-lowlatency", kCMVideoCodecType_H264, 0), ("h264-cap37", kCMVideoCodecType_H264, 37),
      ("hevc-sdk", kCMVideoCodecType_HEVC, 0),
    ]
    for (name, codec, cap) in encoders {
      for phase in phases {
        let source = frames.map { scaled($0, phase.width, phase.height) }
        let r = try run(codec: codec, phase: phase, frames: source, maxQp: cap)
        let line = String(
          format: "PROBE %@ %@ frames %d dropped %d kbit/s %.0f PSNR avg %.2f min %.2f blockiness %.4f hw %@",
          name, phase.name, r.frames, r.dropped, r.kbps, r.psnrAvg, r.psnrMin, r.blockiness, r.hardware ? "yes" : "no")
        log(line)
        summary["\(name) \(phase.name)"] = r.psnrAvg
      }
    }
    for phase in phases {
      let h = summary["h264-lowlatency \(phase.name)"] ?? 0
      let v = summary["hevc-sdk \(phase.name)"] ?? 0
      log(String(format: "PROBE %@ PSNR h264-lowlatency minus hevc-sdk: %+.2f dB", phase.name, h - v))
    }
  }

  // MARK: - The clip


  /// The clip's frames as NV12 (video range) pixel buffers at their own size, played forward then back.
  public func loadClip(_ url: URL) async throws -> [CVPixelBuffer] {
    let asset = AVURLAsset(url: url)
    let track = try unwrap(try await asset.loadTracks(withMediaType: .video).first, "video track")
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(
      track: track,
      outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
    reader.add(output)
    reader.startReading()
    var frames: [CVPixelBuffer] = []
    while let sample = output.copyNextSampleBuffer(), let buffer = CMSampleBufferGetImageBuffer(sample) {
      frames.append(buffer)
    }
    return frames + frames.reversed().dropFirst()
  }

  let ci = CIContext(options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull()])

  func scaled(_ buffer: CVPixelBuffer, _ width: Int, _ height: Int) -> CVPixelBuffer {
    if CVPixelBufferGetWidth(buffer) == width && CVPixelBufferGetHeight(buffer) == height { return buffer }
    var out: CVPixelBuffer?
    CVPixelBufferCreate(
      nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
      [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &out)
    let image = CIImage(cvPixelBuffer: buffer)
    let s = CGFloat(width) / image.extent.width
    ci.render(image.transformed(by: CGAffineTransform(scaleX: s, y: s)), to: out!)
    return out!
  }

  // MARK: - One encoder over one phase

  struct Result {
    var frames = 0
    var dropped = 0
    var kbps = 0.0
    var psnrAvg = 0.0
    var psnrMin = 99.0
    var blockiness = 0.0
    var hardware = false
  }

  func run(codec: CMVideoCodecType, phase: Phase, frames: [CVPixelBuffer], maxQp: Int) throws -> Result {
    var spec: [CFString: Any] = [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true]
    if codec == kCMVideoCodecType_H264 { spec[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true }
    var session: VTCompressionSession?
    try check(
      VTCompressionSessionCreate(
        allocator: nil, width: Int32(phase.width), height: Int32(phase.height), codecType: codec,
        encoderSpecification: spec as CFDictionary, imageBufferAttributes: nil, compressedDataAllocator: nil,
        outputCallback: nil, refcon: nil, compressionSessionOut: &session), "compression session")
    let s = try unwrap(session, "compression session")
    defer { VTCompressionSessionInvalidate(s) }
    VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
    VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
    VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 7200 as CFNumber)
    VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: 30 as CFNumber)
    VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: phase.bitrate as CFNumber)
    if codec == kCMVideoCodecType_H264 {
      VTSessionSetProperty(
        s, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, value: kCFBooleanTrue)
      VTSessionSetProperty(
        s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_ConstrainedHigh_AutoLevel)
      let limits = [phase.bitrate / 8 * 10, 1, phase.bitrate / 8 * 5, 5] as CFArray
      VTSessionSetProperty(s, key: kVTCompressionPropertyKey_DataRateLimits, value: limits)
    }
    if maxQp > 0 {
      let status = VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxAllowedFrameQP, value: maxQp as CFNumber)
      log("PROBE cap \(maxQp) set: status \(status)")
    }
    var hw: CFTypeRef?
    withUnsafeMutablePointer(to: &hw) {
      _ = VTSessionCopyProperty(
        s, key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder, allocator: nil, valueOut: $0)
    }
    VTCompressionSessionPrepareToEncodeFrames(s)

    var encoded: [Int: CMSampleBuffer] = [:]
    var bytes = 0
    var dropped = 0
    let lock = NSLock()
    for (i, frame) in frames.enumerated() {
      let pts = CMTime(value: CMTimeValue(i), timescale: 30)
      VTCompressionSessionEncodeFrame(
        s, imageBuffer: frame, presentationTimeStamp: pts, duration: CMTime(value: 1, timescale: 30),
        frameProperties: nil, infoFlagsOut: nil
      ) { status, flags, sample in
        lock.lock()
        defer { lock.unlock() }
        if flags.contains(.frameDropped) || sample == nil || status != noErr {
          dropped += 1
          return
        }
        bytes += CMSampleBufferGetTotalSampleSize(sample!)
        encoded[i] = sample!
      }
    }
    VTCompressionSessionCompleteFrames(s, untilPresentationTimeStamp: .invalid)

    var result = Result()
    result.frames = frames.count
    result.dropped = dropped
    result.kbps = Double(bytes) * 8 / (Double(frames.count) / 30) / 1000
    result.hardware = (hw as? Bool) == true
    var psnrSum = 0.0
    var blockSum = 0.0
    var count = 0
    // Scored as each frame is decoded, so no more than one decoded picture is held at a time.
    try decode(encoded.sorted { $0.key < $1.key }) { i, picture in
      let p = self.psnr(frames[i], picture)
      psnrSum += p
      result.psnrMin = min(result.psnrMin, p)
      blockSum += self.blockiness(picture)
      count += 1
    }
    result.psnrAvg = psnrSum / Double(max(1, count))
    result.blockiness = blockSum / Double(max(1, count))
    return result
  }

  func decode(_ samples: [(key: Int, value: CMSampleBuffer)], each: (Int, CVPixelBuffer) -> Void) throws {
    guard let first = samples.first, let format = CMSampleBufferGetFormatDescription(first.value) else { return }
    var session: VTDecompressionSession?
    let attrs = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange] as CFDictionary
    try check(
      VTDecompressionSessionCreate(
        allocator: nil, formatDescription: format, decoderSpecification: nil, imageBufferAttributes: attrs,
        outputCallback: nil, decompressionSessionOut: &session), "decompression session")
    let d = try unwrap(session, "decompression session")
    defer { VTDecompressionSessionInvalidate(d) }
    for (i, sample) in samples {
      var picture: CVPixelBuffer?
      // Without the asynchronous flag the handler runs before the call returns.
      VTDecompressionSessionDecodeFrame(d, sampleBuffer: sample, flags: [], infoFlagsOut: nil) {
        status, _, image, _, _ in
        if status == noErr { picture = image }
      }
      if let picture { each(i, picture) }
    }
  }

  func check(_ status: OSStatus, _ what: String) throws {
    if status != noErr { throw ProbeError(description: "\(what): \(status)") }
  }

  // MARK: - Scores

  func psnr(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Double {
    CVPixelBufferLockBaseAddress(a, .readOnly)
    CVPixelBufferLockBaseAddress(b, .readOnly)
    defer {
      CVPixelBufferUnlockBaseAddress(a, .readOnly)
      CVPixelBufferUnlockBaseAddress(b, .readOnly)
    }
    let w = CVPixelBufferGetWidth(a), h = CVPixelBufferGetHeight(a)
    let pa = CVPixelBufferGetBaseAddressOfPlane(a, 0)!.assumingMemoryBound(to: UInt8.self)
    let pb = CVPixelBufferGetBaseAddressOfPlane(b, 0)!.assumingMemoryBound(to: UInt8.self)
    let sa = CVPixelBufferGetBytesPerRowOfPlane(a, 0), sb = CVPixelBufferGetBytesPerRowOfPlane(b, 0)
    var se = 0.0
    for r in 0..<h {
      for c in 0..<w {
        let d = Double(pa[r * sa + c]) - Double(pb[r * sb + c])
        se += d * d
      }
    }
    let mse = se / Double(w * h)
    return mse == 0 ? 99 : 10 * log10(255 * 255 / mse)
  }

  func blockiness(_ b: CVPixelBuffer) -> Double {
    CVPixelBufferLockBaseAddress(b, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
    let w = CVPixelBufferGetWidth(b), h = CVPixelBufferGetHeight(b)
    let p = CVPixelBufferGetBaseAddressOfPlane(b, 0)!.assumingMemoryBound(to: UInt8.self)
    let s = CVPixelBufferGetBytesPerRowOfPlane(b, 0)
    var edge = 0.0, inner = 0.0, ne = 0.0, ni = 0.0
    for r in stride(from: 0, to: h, by: 2) {
      for x in 1..<w {
        let d = abs(Int(p[r * s + x]) - Int(p[r * s + x - 1]))
        if x % 8 == 0 { edge += Double(d); ne += 1 } else { inner += Double(d); ni += 1 }
      }
    }
    for r in 1..<h {
      for x in stride(from: 0, to: w, by: 2) {
        let d = abs(Int(p[r * s + x]) - Int(p[(r - 1) * s + x]))
        if r % 8 == 0 { edge += Double(d); ne += 1 } else { inner += Double(d); ni += 1 }
      }
    }
    return inner > 0 ? (edge / ne) / (inner / ni) : 0
  }
}
