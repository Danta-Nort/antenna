// SPDX-License-Identifier: AGPL-3.0-only
// The in-app camera (#513, Signal's input bar) over the `antenna/camera` channel (lib/host/camera_capture.dart). The
// camera itself is CameraCapture.swift (shared with the native iPhone app); this file is the channel:
// - `capture` → the path of the taken photo or video, or nil when the person cancelled; errors `unavailable`, `denied`,
//   `busy`, `failed` (CameraCapture says when).
// - `openSettings`: the app's page in Settings, to allow the camera after a no.
import Flutter
import UIKit

@MainActor
final class AntennaCamera {
  static let shared = AntennaCamera()

  private var channel: FlutterMethodChannel?

  func attach(to messenger: FlutterBinaryMessenger) {
    let ch = FlutterMethodChannel(name: "antenna/camera", binaryMessenger: messenger)
    ch.setMethodCallHandler { call, result in
      switch call.method {
      case "capture":
        CameraCapture.shared.capture { outcome in
          switch outcome {
          case .path(let p): result(p)
          case .cancelled: result(nil)
          case .failure(let code, let message): result(FlutterError(code: code, message: message, details: nil))
          }
        }
      case "openSettings":
        CameraCapture.openSettings()
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    channel = ch
  }
}
