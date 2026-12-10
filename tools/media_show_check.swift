// SPDX-License-Identifier: AGPL-3.0-only
// The checks of MediaShow.swift (D-165, its stream loader of D-166, its out-of-process thumbnails of D-226) on a Mac, with the camera fixtures (crates/antenna-files/tests/corpus/media):
// compiled together with it by tools/media-show-check.sh, no window, no sound. Each line is PASS or FAIL; the exit code
// is the number of failures.
import AVFoundation
import Foundation
import ImageIO

var failures = 0
func check(_ ok: Bool, _ what: String) {
  print("\(ok ? "PASS" : "FAIL") \(what)")
  if !ok { failures += 1 }
}

func jpegSize(_ data: Data) -> (Int, Int)? {
  guard let src = CGImageSourceCreateWithData(data as CFData, nil),
    let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
    let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int
  else { return nil }
  return (w, h)
}

let args = CommandLine.arguments
guard args.count == 3 else {
  print("usage: media_show_check <fixtures folder> <scratch folder>")
  exit(2)
}
let fixtures = URL(fileURLWithPath: args[1])
let scratch = URL(fileURLWithPath: args[2])
let photo = fixtures.appendingPathComponent("photo.heic")
let video = fixtures.appendingPathComponent("video-hdr.mov")
let readme = fixtures.appendingPathComponent("README.md")

/// The names of the running processes (`ps -axco command`): who decoded a thumbnail.
func processNames() -> [String] {
  let ps = Process()
  ps.executableURL = URL(fileURLWithPath: "/bin/ps")
  ps.arguments = ["-axco", "command"]
  let pipe = Pipe()
  ps.standardOutput = pipe
  guard (try? ps.run()) != nil else { return [] }
  let out = pipe.fileHandleForReading.readDataToEndOfFile()
  ps.waitUntilExit()
  return String(decoding: out, as: UTF8.self).split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
}

let done = DispatchSemaphore(value: 0)
Task {
  defer { done.signal() }
  // D-226: a contact's photo and video as Quick Look's thumbnail service draws them in its own extension process.
  do {
    let r = try await MediaShow.thumbnail(photo, max: 512)
    check(r.jpeg.prefix(2) == Data([0xFF, 0xD8]), "thumbnail photo: a JPEG")
    let s = jpegSize(r.jpeg)
    check(s != nil && max(s!.0, s!.1) <= 512, "thumbnail photo: at most 512 px (got \(String(describing: s)))")
    check(r.width * 3 == r.height * 4 || abs(Double(r.width) / Double(r.height) - 4.0 / 3.0) < 0.02,
      "thumbnail photo: the photo's 4:3 shape (got \(r.width)×\(r.height))")
    check(processNames().contains("ImageThumbnailExtension"),
      "thumbnail photo: decoded by ImageThumbnailExtension, a process of its own")
    let big = try await MediaShow.thumbnail(photo, max: 4096)
    print("thumbnail photo at 4096: \(big.width)×\(big.height)")
    check(big.width >= 2016 || big.height >= 1512, "thumbnail photo: the viewer's size reaches the photo's own")
  } catch {
    check(false, "thumbnail photo: \(error)")
  }
  do {
    let r = try await MediaShow.thumbnail(video, max: 640)
    check(r.jpeg.prefix(2) == Data([0xFF, 0xD8]), "thumbnail video: a JPEG")
    let s = jpegSize(r.jpeg)
    check(s != nil && max(s!.0, s!.1) <= 640, "thumbnail video: at most 640 px (got \(String(describing: s)))")
    check(abs(Double(r.width) / Double(r.height) - 16.0 / 9.0) < 0.02, "thumbnail video: 16:9 (got \(r.width)×\(r.height))")
    check(processNames().contains("AudiovisualThumbnailExtension"),
      "thumbnail video: decoded by AudiovisualThumbnailExtension, a process of its own")
  } catch {
    check(false, "thumbnail video: \(error)")
  }
  // Only the camera types are asked for: a text file is never handed to the service's text renderer
  do {
    _ = try await MediaShow.thumbnail(readme, max: 512)
    check(false, "thumbnail: a text file was drawn")
  } catch let e as MediaShow.Failure {
    check(e.code == "unsupported", "thumbnail: a text file is unsupported (\(e.code))")
  } catch {
    check(false, "thumbnail: a text file: \(error)")
  }
  // A photo's display copy: JPEG, sRGB, at most the asked side, the original's shown size.
  do {
    let r = try MediaShow.photo(photo, max: 512)
    check(r.jpeg.prefix(2) == Data([0xFF, 0xD8]), "photo: the display copy is a JPEG")
    check(r.width == 2016 && r.height == 1512, "photo: shown size 2016×1512 (got \(r.width)×\(r.height))")
    let s = jpegSize(r.jpeg)
    check(s != nil && max(s!.0, s!.1) <= 512, "photo: the copy is at most 512 px (got \(String(describing: s)))")
    check(!r.hdr, "photo: an SDR photo is not HDR")
  } catch {
    check(false, "photo: \(error)")
  }
  // A video's poster: JPEG, the shown size, the length, HDR.
  do {
    let r = try await MediaShow.video(video, max: 640)
    check(r.jpeg.prefix(2) == Data([0xFF, 0xD8]), "video: the poster is a JPEG")
    check(r.width == 1280 && r.height == 720, "video: shown size 1280×720 (got \(r.width)×\(r.height))")
    check((1900...2100).contains(r.durationMs ?? 0), "video: about 2 s (got \(String(describing: r.durationMs)) ms)")
    check(r.hdr, "video: the HLG video is HDR")
    let s = jpegSize(r.jpeg)
    check(s != nil && max(s!.0, s!.1) <= 640, "video: the poster is at most 640 px (got \(String(describing: s)))")
  } catch {
    check(false, "video: \(error)")
  }
  // Negative: what is not a photo or a video is refused, never shown.
  do {
    _ = try MediaShow.photo(readme, max: 512)
    check(false, "photo: a text file was decoded")
  } catch let e as MediaShow.Failure {
    check(e.code == "unsupported", "photo: a text file is unsupported (\(e.code))")
  } catch {
    check(false, "photo: a text file: \(error)")
  }
  do {
    _ = try await MediaShow.video(readme, max: 512)
    check(false, "video: a text file was opened")
  } catch {
    check(true, "video: a text file is refused (\(error))")
  }
  // The compatible photo: a JPEG at full size, with the original's metadata.
  do {
    let out = try await MediaShow.compatible(of: photo, into: scratch)
    check(out.pathExtension == "jpg" && out.lastPathComponent == "photo.jpg", "compatible photo: named photo.jpg")
    let src = CGImageSourceCreateWithURL(out as CFURL, nil)
    check(src.flatMap { CGImageSourceGetType($0) as String? } == "public.jpeg", "compatible photo: a JPEG")
    let props = src.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] } ?? [:]
    check(
      props[kCGImagePropertyPixelWidth] as? Int == 2016 && props[kCGImagePropertyPixelHeight] as? Int == 1512,
      "compatible photo: full size")
    check(props[kCGImagePropertyGPSDictionary] != nil, "compatible photo: the location is kept")
    let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
    check(exif?[kCGImagePropertyExifDateTimeOriginal] != nil, "compatible photo: the date taken is kept")
    let before = try Data(contentsOf: photo)
    check(before.count == 76_301, "compatible photo: the original is untouched")
  } catch {
    check(false, "compatible photo: \(error)")
  }
  // The compatible video: MP4, H.264 and AAC, BT.709 (SDR).
  do {
    let out = try await MediaShow.compatible(of: video, into: scratch)
    check(out.lastPathComponent == "video-hdr.mp4", "compatible video: named video-hdr.mp4")
    let asset = AVURLAsset(url: out)
    let v = try await asset.loadTracks(withMediaType: .video).first
    let a = try await asset.loadTracks(withMediaType: .audio).first
    let vf = try await v?.load(.formatDescriptions).first
    let af = try await a?.load(.formatDescriptions).first
    check(vf.map { CMFormatDescriptionGetMediaSubType($0) } == kCMVideoCodecType_H264, "compatible video: H.264")
    check(af.map { CMFormatDescriptionGetMediaSubType($0) } == kAudioFormatMPEG4AAC, "compatible video: AAC")
    let ext = vf.flatMap { CMFormatDescriptionGetExtensions($0) as? [CFString: Any] } ?? [:]
    let tf = ext[kCMFormatDescriptionExtension_TransferFunction] as? String
    check(tf == (kCMFormatDescriptionTransferFunction_ITU_R_709_2 as String), "compatible video: BT.709 transfer (\(tf ?? "none"))")
    let traits = try await v?.load(.mediaCharacteristics) ?? []
    check(!traits.contains(.containsHDRVideo), "compatible video: SDR")
    let kind = try? out.resourceValues(forKeys: [.typeIdentifierKey]).typeIdentifier
    check(kind == "public.mpeg-4", "compatible video: an MP4 file (\(kind ?? "?"))")
    let before = try Data(contentsOf: video)
    check(before.count == 457_031, "compatible video: the original is untouched")
  } catch {
    check(false, "compatible video: \(error)")
  }
  // Early play (D-166): AVFoundation reads the video through StreamLoader only, range by range, as from the daemon.
  do {
    let bytes = try Data(contentsOf: video)
    let size = Int64(bytes.count)
    let reads = DispatchQueue(label: "check.reads")
    let loader = MediaShow.StreamLoader(size: size, type: MediaShow.streamType("video/quicktime") ?? "") {
      offset, len, done in
      // As over the control channel: later, on another queue
      reads.asyncAfter(deadline: .now() + .milliseconds(2)) {
        let a = Int(offset), b = min(Int(offset) + len, bytes.count)
        done(a < b ? bytes.subdata(in: a..<b) : nil)
      }
    }
    let asset = loader.asset(name: "check")
    let d = try await asset.load(.duration)
    check(abs(d.seconds - 2.0) < 0.1, "stream: the length through the loader (\(d.seconds) s)")
    let gen = AVAssetImageGenerator(asset: asset)
    gen.appliesPreferredTrackTransform = true
    let (frame, _) = try await gen.image(at: .zero)
    check(frame.width > 0 && frame.height > 0, "stream: the first frame decodes (\(frame.width)×\(frame.height))")
    let asked = loader.queue.sync { loader.asked }
    let moovAt: Int64 = 453_729
    check(!asked.isEmpty && asked.allSatisfy { $0.0 >= 0 && $0.0 + Int64($0.1) <= size }, "stream: every range inside the file (\(asked.count) ranges)")
    check(asked.contains { $0.0 + Int64($0.1) > moovAt }, "stream: the index at the end was asked for")
    check(asked.allSatisfy { $0.1 <= MediaShow.StreamLoader.piece }, "stream: pieces of at most 512 KiB")
    print("stream ranges: \(asked.prefix(8).map { "\($0.0)+\($0.1)" }.joined(separator: " "))")
  } catch {
    check(false, "stream: \(error)")
  }
  // A stream whose bytes do not come: the asset fails, nothing plays
  do {
    let loader = MediaShow.StreamLoader(size: 457_031, type: MediaShow.streamType("video/quicktime") ?? "") { _, _, done in
      done(nil)
    }
    let asset = loader.asset(name: "refused")
    let playable = try await asset.load(.isPlayable)
    let tracks = try await asset.loadTracks(withMediaType: .video)
    check(!playable || tracks.isEmpty, "stream: no bytes, nothing plays")
  } catch {
    check(true, "stream: no bytes, the asset fails (\(error.localizedDescription))")
  }
  check(MediaShow.streamType("image/heic") == nil && MediaShow.streamType("text/html") == nil, "stream: only QuickTime and MP4")
}
done.wait()
print(failures == 0 ? "ALL PASS" : "\(failures) FAILED")
exit(Int32(failures))
