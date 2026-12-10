// SPDX-License-Identifier: AGPL-3.0-only
// The in-app camera (#513, Signal's input bar) without Flutter: a photo or a video taken right from a chat with the
// system's own camera screen (UIImagePickerController, full screen, photo and video). The app gets only what the person
// took, nothing is saved to their library, and no camera code of ours runs. Shared by the Flutter Runner's channel
// (AntennaCamera.swift, `antenna/camera`) and the native iPhone app (apps/antenna_ios_native, whose project.yml names
// this file by path).
//
// `capture` ends exactly once per capture with the path of the taken photo or video in the app's temporary folder
// (`antenna-camera/<random>/<name>`), `cancelled`, or a failure: `unavailable` (no camera: a simulator, a device without
// one, the camera restricted by Screen Time), `denied` (the person said no to the camera), `busy` (a capture is on
// screen), `failed` (no screen to show it on, or the file could not be written). A photo is written once by ImageIO as
// HEIC (JPEG where the device has no HEIC encoder) at high quality with the camera's metadata (orientation, exposure;
// the picker hands out a decoded image, not the camera's file); a video is the camera's own movie file, moved, not
// re-encoded (`.typeHigh`). Where it was taken stays on the phone (MediaPrivacy, D-170 item 9). A take, Cancel, and a
// camera screen that went away by itself (the app sent to the background and the screen dismissed) each end it. Copies
// of earlier captures go after a day.
import AVFoundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

@MainActor
final class CameraCapture {
  static let shared = CameraCapture()

  /// What one capture gave.
  enum Result {
    case path(String)
    case cancelled
    /// `unavailable`, `denied`, `busy` or `failed`, with what happened.
    case failure(code: String, message: String)
  }

  private var current: CameraTake?

  /// The folder of this app's captures inside its temporary folder.
  nonisolated static var folder: URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("antenna-camera", isDirectory: true)
  }

  func capture(_ done: @escaping (Result) -> Void) {
    // A capture still pending whose screen is gone would hold every later one: it ends as cancelled
    if let old = current {
      if old.onScreen {
        done(.failure(code: "busy", message: "the camera is already open"))
        return
      }
      old.cancel()
      current = nil
    }
    guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
      done(.failure(code: "unavailable", message: "no camera on this device"))
      return
    }
    switch AVCaptureDevice.authorizationStatus(for: .video) {
    case .authorized:
      present(done)
    case .notDetermined:
      // The system asks once, with the Info.plist line; the answer comes on another queue
      AVCaptureDevice.requestAccess(for: .video) { ok in
        Task { @MainActor in
          if ok {
            CameraCapture.shared.present(done)
          } else {
            done(.failure(code: "denied", message: "the camera is not allowed"))
          }
        }
      }
    case .restricted:
      // Screen Time or a profile turned the camera off: the person cannot allow it in the app's settings
      done(.failure(code: "unavailable", message: "the camera is restricted"))
    default:
      done(.failure(code: "denied", message: "the camera is not allowed"))
    }
  }

  /// The app's page in Settings, to allow the camera after a no.
  static func openSettings() {
    if let url = URL(string: UIApplication.openSettingsURLString) {
      UIApplication.shared.open(url)
    }
  }

  private func present(_ done: @escaping (Result) -> Void) {
    guard let top = Self.topController() else {
      done(.failure(code: "failed", message: "no screen to show the camera on"))
      return
    }
    Self.sweep()
    let picker = UIImagePickerController()
    picker.sourceType = .camera
    let offered = UIImagePickerController.availableMediaTypes(for: .camera) ?? []
    let wanted = [UTType.image.identifier, UTType.movie.identifier].filter { offered.contains($0) }
    picker.mediaTypes = wanted.isEmpty ? [UTType.image.identifier] : wanted
    // The best the camera records here: a video is sent as it was taken (D-165, originals)
    picker.videoQuality = .typeHigh
    picker.allowsEditing = false
    // Over the app, not instead of it: a `.fullScreen` presentation pauses Flutter, which parks the node (the PIN after
    // every photo); see MediaShowUI's player
    picker.modalPresentationStyle = .overFullScreen
    let take = CameraTake { [weak self] outcome in
      self?.current = nil
      switch outcome {
      case .path(let p): done(.path(p))
      case .cancelled: done(.cancelled)
      case .failed(let why): done(.failure(code: "failed", message: why))
      }
    }
    current = take
    picker.delegate = take
    take.picker = picker
    picker.presentationController?.delegate = take
    top.present(picker, animated: true)
  }

  /// Removes captures older than a day: by then each was sent or dropped.
  private static func sweep() {
    let fm = FileManager.default
    guard let items = try? fm.contentsOfDirectory(
      at: folder, includingPropertiesForKeys: [.contentModificationDateKey], options: [])
    else { return }
    let old = Date().addingTimeInterval(-24 * 3600)
    for item in items {
      let changed = (try? item.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
      if let changed = changed, changed < old {
        try? fm.removeItem(at: item)
      }
    }
  }

  /// The controller on top of the app's key window: where the system's screens are presented.
  static func topController() -> UIViewController? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
    var top = (scene?.windows.first(where: { $0.isKeyWindow }) ?? scene?.windows.first)?.rootViewController
    while let presented = top?.presentedViewController, !presented.isBeingDismissed { top = presented }
    return top
  }
}

/// How one capture ended.
enum CameraOutcome {
  case path(String)
  case cancelled
  case failed(String)
}

/// One capture: the camera screen's delegate, which writes what was taken and answers once.
@MainActor
final class CameraTake: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate,
  UIAdaptivePresentationControllerDelegate
{
  init(done: @escaping (CameraOutcome) -> Void) {
    self.done = done
  }

  private var done: ((CameraOutcome) -> Void)?

  /// The camera screen this capture showed; gone once dismissed.
  weak var picker: UIImagePickerController?

  /// When the taken file started being written; nil before a take.
  private var savingSince: Date?

  /// The capture is genuinely under way: its screen up, or its file being written for less than two minutes.
  var onScreen: Bool {
    if let since = savingSince { return Date().timeIntervalSince(since) < 120 }
    guard let p = picker else { return false }
    return p.presentingViewController != nil && p.viewIfLoaded?.window != nil && !p.isBeingDismissed
  }

  /// Ends a capture whose screen is gone, as cancelled.
  func cancel() {
    picker?.dismiss(animated: false)
    finish(.cancelled)
  }

  func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
    picker.dismiss(animated: true)
    finish(.cancelled)
  }

  func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
    finish(.cancelled)
  }

  func imagePickerController(
    _ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
  ) {
    picker.dismiss(animated: true)
    guard done != nil else { return }
    savingSince = Date()
    let dir = CameraCapture.folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let stamp = Self.stamp()
    if let movie = info[.mediaURL] as? URL {
      let ext = movie.pathExtension.isEmpty ? "mov" : movie.pathExtension.lowercased()
      let dest = dir.appendingPathComponent("VID_\(stamp).\(ext)")
      let type = UTType(filenameExtension: ext) ?? .quickTimeMovie
      Task.detached {
        let outcome = await Self.keepMovie(movie, at: dest, type: type)
        await MainActor.run { self.finish(outcome) }
      }
      return
    }
    guard let image = info[.originalImage] as? UIImage, let cg = image.cgImage else {
      finish(.failed("the camera gave no photo"))
      return
    }
    let metadata = info[.mediaMetadata] as? [String: Any] ?? [:]
    let orientation = Self.orientation(of: image)
    Task.detached {
      let outcome = Self.writePhoto(cg, metadata: metadata, orientation: orientation, in: dir, stamp: stamp)
      await MainActor.run { self.finish(outcome) }
    }
  }

  private func finish(_ outcome: CameraOutcome) {
    guard let done = done else {
      // The other ending already answered: a file written after it is not wanted
      if case .path(let p) = outcome {
        try? FileManager.default.removeItem(at: URL(fileURLWithPath: p).deletingLastPathComponent())
      }
      return
    }
    self.done = nil
    savingSince = nil
    done(outcome)
  }

  /// `20261201_142233`, as the camera names its files, in local time.
  private static func stamp() -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyyMMdd_HHmmss"
    return f.string(from: Date())
  }

  /// The EXIF orientation of the photo's pixels (the camera's sensor is landscape; the image says how to turn it).
  private static func orientation(of image: UIImage) -> CGImagePropertyOrientation {
    switch image.imageOrientation {
    case .up: return .up
    case .down: return .down
    case .left: return .left
    case .right: return .right
    case .upMirrored: return .upMirrored
    case .downMirrored: return .downMirrored
    case .leftMirrored: return .leftMirrored
    case .rightMirrored: return .rightMirrored
    @unknown default: return .up
    }
  }

  /// The camera's movie, moved into the capture's folder as it is, without its location.
  nonisolated private static func keepMovie(_ movie: URL, at dest: URL, type: UTType) async -> CameraOutcome {
    let fm = FileManager.default
    do {
      try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
      do {
        try fm.moveItem(at: movie, to: dest)
      } catch {
        try fm.copyItem(at: movie, to: dest)
      }
    } catch {
      return .failed("the video could not be kept")
    }
    do {
      try await MediaPrivacy.removeLocation(at: dest, type: type)
    } catch {
      try? fm.removeItem(at: dest.deletingLastPathComponent())
      return .failed("the video's location could not be removed")
    }
    return .path(dest.path)
  }

  /// The photo as HEIC (JPEG without a HEIC encoder) at high quality, with the camera's metadata and no location.
  nonisolated private static func writePhoto(
    _ image: CGImage, metadata: [String: Any], orientation: CGImagePropertyOrientation, in dir: URL, stamp: String
  ) -> CameraOutcome {
    let encoders = (CGImageDestinationCopyTypeIdentifiers() as? [String]) ?? []
    let heic = encoders.contains(UTType.heic.identifier)
    let type: UTType = heic ? .heic : .jpeg
    let dest = dir.appendingPathComponent("IMG_\(stamp).\(heic ? "heic" : "jpg")")
    var props = metadata
    props.removeValue(forKey: kCGImagePropertyGPSDictionary as String)
    props[kCGImagePropertyOrientation as String] = orientation.rawValue
    props[kCGImageDestinationLossyCompressionQuality as String] = 0.9
    // The TIFF dictionary's orientation too, so no reader turns the photo twice
    if var tiff = props[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
      tiff[kCGImagePropertyTIFFOrientation as String] = orientation.rawValue
      props[kCGImagePropertyTIFFDictionary as String] = tiff
    }
    do {
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    } catch {
      return .failed("the photo's folder could not be made")
    }
    guard let out = CGImageDestinationCreateWithURL(dest as CFURL, type.identifier as CFString, 1, nil) else {
      return .failed("the photo could not be written")
    }
    CGImageDestinationAddImage(out, image, props as CFDictionary)
    guard CGImageDestinationFinalize(out) else {
      try? FileManager.default.removeItem(at: dir)
      return .failed("the photo could not be written")
    }
    return .path(dest.path)
  }
}
