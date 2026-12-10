// SPDX-License-Identifier: AGPL-3.0-only
// The `antenna/media` channel on the iPhone (D-165; the Dart side is lib/host/media_show.dart): photos and videos
// shown, played, converted and handed on with iOS's own decoders, player and sheets. The decoding and converting is
// MediaShow.swift (shared with the Mac); the player, the save, the share sheet and Quick Look are MediaShowUI.swift
// (shared with the native iPhone app); this file is the channel around them.
//
// - `photo` / `video {path, max}`: a display copy (MediaShow), off the main thread.
// - `thumbnail {path, max}` (D-226): a contact's camera photo or video as Quick Look's thumbnail service draws it in a
//   process of its own (MediaShow.thumbnail); only its pixels come back.
// - `play {path, title}`: the system's full-screen player over the app, muted under UI tests (MediaShowUI).
// - `compatible {path}`: a JPEG or MP4 copy in `tmp/antenna-compatible/<random>/`, which the Dart side deletes.
// - `saveToPhotos {path}`: the original into the photo library with add-only access; `photos_denied` when the person
//   did not allow it.
// - `share {path}`: the share sheet with the file; true when the person shared it.
// - `preview {path, edit}`: Quick Look over a saved file; `false` when Quick Look cannot show this type (the Dart side
//   then offers the share sheet). Answered when the viewer closes: `true`, or, with `edit` on a PDF or a picture, the
//   path of the copy the person marked up and saved with Markup (D-220, MediaShowUI).
// - `playStream {stream, size, mime, title}` (D-166): the same full-screen player over a contact's video that is still
//   arriving; every range comes from the Dart side (`readRange {stream, offset, len}`, answered from the daemon's
//   `file_range` only); the next stream ends the one before (`streamClosed`).
// Paths come from the Dart side, which passes only the daemon's saved file or the owner's own (`cameraOriginalOf`).
import Flutter
import UIKit

@MainActor
final class MediaShowChannel {
  static let shared = MediaShowChannel()

  private var channel: FlutterMethodChannel?

  func attach(to messenger: FlutterBinaryMessenger) {
    let ch = FlutterMethodChannel(name: "antenna/media", binaryMessenger: messenger)
    ch.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(FlutterMethodNotImplemented)
        return
      }
      let args = call.arguments as? [String: Any] ?? [:]
      if call.method == "playStream" {
        self.playStream(args, result)
        return
      }
      guard let path = args["path"] as? String, !path.isEmpty else {
        result(FlutterError(code: "bad_args", message: "no path", details: nil))
        return
      }
      let url = URL(fileURLWithPath: path)
      let max = args["max"] as? Int ?? 1280
      let ui = MediaShowUI.shared
      switch call.method {
      case "photo":
        Self.answer(result) { try MediaShow.photo(url, max: max).channelValue }
      case "video":
        Self.answer(result) { try await MediaShow.video(url, max: max).channelValue }
      case "thumbnail":
        Self.answer(result) { try await MediaShow.thumbnail(url, max: max).channelValue }
      case "compatible":
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("antenna-compatible", isDirectory: true)
        Self.answer(result) { try await MediaShow.compatible(of: url, into: dir).path }
      case "play":
        ui.play(url) { result(Self.flutterError($0)) }
      case "saveToPhotos":
        ui.saveToPhotos(url) { result(Self.flutterError($0)) }
      case "share":
        if let failure = ui.share(url, { result($0) }) { result(Self.flutterError(failure)) }
      case "preview":
        ui.preview(url, edit: args["edit"] as? Bool ?? false) { answer in
          switch answer {
          case .success(.cannot): result(false)
          case .success(.shown): result(true)
          case .success(.edited(let copy)): result(copy.path)
          case .failure(let failure): result(Self.flutterError(failure))
          }
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    channel = ch
  }

  /// Runs [work] off the main thread and answers on it; a failure becomes its channel code.
  private static func answer(_ result: @escaping FlutterResult, _ work: @escaping @Sendable () async throws -> Any) {
    Task.detached(priority: .userInitiated) {
      do {
        let value = try await work()
        await MainActor.run { result(value) }
      } catch let e as MediaShow.Failure {
        await MainActor.run { result(FlutterError(code: e.code, message: e.description, details: nil)) }
      } catch {
        await MainActor.run { result(FlutterError(code: "unreadable", message: "\(error)", details: nil)) }
      }
    }
  }

  private static func flutterError(_ failure: MediaShowUI.Failure?) -> FlutterError? {
    failure.map { FlutterError(code: $0.code, message: $0.message, details: nil) }
  }

  /// UI tests run silent (the owner's rule: no test plays sound through the Mac).
  static var muted: Bool { MediaShowUI.muted }

  /// A contact's video that is still arriving (D-166): every byte the player asks for comes from the Dart side.
  private func playStream(_ args: [String: Any], _ result: @escaping FlutterResult) {
    guard let stream = args["stream"] as? String, let size = args["size"] as? Int else {
      result(FlutterError(code: "unsupported", message: "not a stream of a QuickTime or MP4 video", details: nil))
      return
    }
    let closed = MediaShowUI.shared.playStream(
      stream, size: Int64(size), mime: args["mime"] as? String ?? "",
      read: { [weak self] offset, len, done in
        DispatchQueue.main.async {
          guard let channel = self?.channel else { return done(nil) }
          channel.invokeMethod("readRange", arguments: ["stream": stream, "offset": offset, "len": len]) { r in
            done((r as? FlutterStandardTypedData)?.data)
          }
        }
      }
    ) { result(Self.flutterError($0)) }
    if let closed { channel?.invokeMethod("streamClosed", arguments: ["stream": closed]) }
  }
}
