// SPDX-License-Identifier: AGPL-3.0-only
// Video messages (round ones, D-213; the Dart side is lib/host/video_notes.dart) over the `antenna/videonote` channel.
// The recorder is VideoNoteRecorder.swift (VideoNoteEngine, shared with the native iPhone app); this file is the channel
// and the Flutter texture that shows the camera's live picture. The window draws everything (the circle, the ring, the
// bar).
//
// - `permission`, `requestPermission`, `openSettings`: the camera and the microphone together.
// - `start {path, front}` → `{texture, front}`; `flip` → `{front}`; `stop` → `{durationMs}`; `cancel`.
// - `ended {durationMs}` (to Dart): the take reached 60 s, or the system interrupted the camera, and the file was
//   finished by itself.
// - `muted` → bool: the app runs under UI tests: the window's players stay at volume 0.
import AVFoundation
import Flutter
import UIKit

@MainActor
final class AntennaVideoNote: NSObject {
  static let shared = AntennaVideoNote()

  private var channel: FlutterMethodChannel?
  private var textures: FlutterTextureRegistry?
  private var texture: (Int64, VideoNoteTexture)?

  /// A take is being recorded: the audio session is the recorder's.
  var isRecording: Bool { VideoNoteEngine.shared.isRecording }

  static var muted: Bool { VideoNoteEngine.muted }

  func attach(to messenger: FlutterBinaryMessenger, textures: FlutterTextureRegistry) {
    self.textures = textures
    let ch = FlutterMethodChannel(name: "antenna/videonote", binaryMessenger: messenger)
    ch.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(FlutterMethodNotImplemented)
        return
      }
      self.handle(call, result)
    }
    channel = ch
    VideoNoteEngine.shared.onEnded = { [weak self] ms in
      self?.dropTexture()
      self?.channel?.invokeMethod("ended", arguments: ["durationMs": ms])
    }
    VideoNoteEngine.shared.onFrame = { [weak self] in
      guard let self, let t = self.texture else { return }
      self.textures?.textureFrameAvailable(t.0)
    }
  }

  private func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    let engine = VideoNoteEngine.shared
    switch call.method {
    case "permission":
      result(VideoNoteEngine.permission())
    case "requestPermission":
      VideoNoteEngine.requestPermission { ok in
        Task { @MainActor in result(ok) }
      }
    case "openSettings":
      VideoNoteEngine.openSettings()
      result(nil)
    case "start":
      guard let path = args["path"] as? String, !path.isEmpty else {
        return result(FlutterError(code: "bad_args", message: "no path", details: nil))
      }
      guard let textures = textures else {
        return result(FlutterError(code: "not_recording", message: "no texture registry", details: nil))
      }
      dropTexture()
      let t = VideoNoteTexture()
      let id = textures.register(t)
      texture = (id, t)
      engine.start(URL(fileURLWithPath: path), front: args["front"] as? Bool ?? true) { [weak self] outcome in
        switch outcome {
        case .success(let front):
          result(["texture": id, "front": front])
        case .failure(let f):
          self?.dropTexture()
          result(FlutterError(code: f.code, message: f.message, details: nil))
        }
      }
      // The recorder exists as soon as `start` returns; its first frames come later
      t.show(engine.recorder)
    case "flip":
      engine.flip { front in result(["front": front]) }
    case "stop":
      engine.stop { [weak self] ms in
        self?.dropTexture()
        result(["durationMs": ms])
      }
    case "cancel":
      engine.cancel { [weak self] in
        self?.dropTexture()
        result(nil)
      }
    case "muted":
      result(Self.muted)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func dropTexture() {
    guard let t = texture else { return }
    textures?.unregisterTexture(t.0)
    texture = nil
  }
}

/// The camera's live picture for Flutter: the recorder's latest square frame, read on the raster thread.
final class VideoNoteTexture: NSObject, FlutterTexture, @unchecked Sendable {
  private let lock = NSLock()
  private weak var source: VideoNoteRecorder?

  /// The take whose frames this shows.
  func show(_ recorder: VideoNoteRecorder?) {
    lock.withLock { source = recorder }
  }

  func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    guard let b = lock.withLock({ source })?.latestFrame() else { return nil }
    return Unmanaged.passRetained(b)
  }
}
