// SPDX-License-Identifier: AGPL-3.0-only
// The iOS screens around MediaShow (D-165) without Flutter: the system's full-screen player, the photo library's add-only
// save, the share sheet and Quick Look with Markup on a copy (D-220). Shared by the Flutter Runner's channel
// (MediaShowChannel.swift, `antenna/media`) and the native iPhone app (apps/antenna_ios_native, whose project.yml names
// this file by path). Every result comes back once, on the main actor.
//
// - `play`: AVPlayerViewController over the app: HDR on an HDR screen, the system's controls, picture in picture as the
//   system offers it. Muted when the app runs under UI tests (`-UITestsMuted YES` or `STILLBYTE_TEST_MUTED=1`): no test
//   plays sound through a Mac's speakers.
// - `playStream` (D-166): the same player over a contact's video that is still arriving. Its asset reads through
//   MediaShow.StreamLoader, which asks the caller for every range (answered from the daemon's `file_range` only); the
//   next stream ends the one before: one full-screen player at a time.
// - `saveToPhotos`: the original into the photo library with add-only access (PHAssetCreationRequest keeps the HEIC
//   and its gain map, the HEVC HDR video as it is); `photos_denied` when the person did not allow it.
// - `share`: UIActivityViewController with the file; true when the person shared it.
// - `preview`: Quick Look (QLPreviewController) over a saved file, the system's own sandboxed viewer, so the app never
//   parses it. `cannot` when Quick Look cannot show this type; `shown` when the viewer closes; with `edit` on a PDF or a
//   picture, `edited` with the copy the person marked up and saved with Markup: Quick Look edits a copy (`.createCopy`),
//   never the file, and hands it over in `previewController(_:didSaveEditedCopyOf:at:)`; it is moved at once into
//   `tmp/antenna-edited/<random>/<the file's name>` (MarkupCopy; the caller takes it over or deletes that folder), and
//   the viewer closes so the copy goes on into the chat's send review, as iMessage puts a marked-up photo into its field.
import AVFoundation
import AVKit
import Photos
import QuickLook
import UIKit

@MainActor
final class MediaShowUI {
  static let shared = MediaShowUI()

  /// A refusal: `unreadable`, `unsupported` or `photos_denied`, with what happened.
  struct Failure: Error {
    let code: String
    let message: String
  }

  /// How a Quick Look preview ended.
  enum PreviewAnswer {
    /// Quick Look cannot show this type (offer the share sheet instead).
    case cannot
    /// Shown and closed.
    case shown
    /// The copy the person marked up and saved (MarkupCopy's folder).
    case edited(URL)
  }

  /// The loader of the streamed player on screen and its name (the resource loader holds its delegate weakly).
  private var loader: (String, MediaShow.StreamLoader)?
  /// The data source and delegate of the Quick Look viewer on screen (the controller holds both weakly).
  private var previewSource: PreviewSource?

  /// UI tests run silent (the owner's rule: no test plays sound through the Mac).
  static var muted: Bool {
    UserDefaults.standard.bool(forKey: "UITestsMuted") || ProcessInfo.processInfo.environment["STILLBYTE_TEST_MUTED"] == "1"
  }

  func play(_ url: URL, _ done: @escaping (Failure?) -> Void) {
    present(AVPlayer(url: url), done)
  }

  /// A contact's video that is still arriving (D-166): every byte the player asks for comes from [read]. Returns the
  /// name of the stream this one ended, if any.
  @discardableResult
  func playStream(
    _ stream: String, size: Int64, mime: String, read: @escaping MediaShow.StreamLoader.Read,
    _ done: @escaping (Failure?) -> Void
  ) -> String? {
    guard size > 0, let type = MediaShow.streamType(mime) else {
      done(Failure(code: "unsupported", message: "not a stream of a QuickTime or MP4 video"))
      return nil
    }
    let closed = loader?.0
    let l = MediaShow.StreamLoader(size: size, type: type, read: read)
    loader = (stream, l)
    present(AVPlayer(playerItem: AVPlayerItem(asset: l.asset(name: stream))), done)
    return closed
  }

  /// The system's full-screen player over the app.
  private func present(_ player: AVPlayer, _ done: @escaping (Failure?) -> Void) {
    guard let top = Self.topController() else {
      done(Failure(code: "unreadable", message: "no screen"))
      return
    }
    player.isMuted = Self.muted
    let controller = AVPlayerViewController()
    controller.player = player
    // Over the app, not instead of it: a `.fullScreen` presentation takes Flutter's view off the screen, Flutter then
    // says the app is paused, and the app parks its node and asks for the PIN after every video (found 2026-12-04)
    controller.modalPresentationStyle = .overFullScreen
    top.present(controller, animated: true) {
      player.play()
      done(nil)
    }
  }

  func saveToPhotos(_ url: URL, _ done: @escaping (Failure?) -> Void) {
    PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
      guard status == .authorized || status == .limited else {
        DispatchQueue.main.async {
          done(Failure(code: "photos_denied", message: "add-only access: \(status.rawValue)"))
        }
        return
      }
      let video = MediaShow.isVideo(url)
      PHPhotoLibrary.shared().performChanges({
        let options = PHAssetResourceCreationOptions()
        options.originalFilename = url.lastPathComponent
        PHAssetCreationRequest.forAsset().addResource(with: video ? .video : .photo, fileURL: url, options: options)
      }) { ok, error in
        DispatchQueue.main.async {
          done(ok ? nil : Failure(code: "unreadable", message: error?.localizedDescription ?? "not saved"))
        }
      }
    }
  }

  /// The share sheet with [url]; `true` when the person shared it, a failure when there is no screen to show it on.
  func share(_ url: URL, _ done: @escaping (Bool) -> Void) -> Failure? {
    guard let top = Self.topController() else { return Failure(code: "unreadable", message: "no screen") }
    let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
    // On an iPad the sheet needs an anchor: the middle of the screen.
    if let pop = sheet.popoverPresentationController {
      pop.sourceView = top.view
      pop.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 0, height: 0)
      pop.permittedArrowDirections = []
    }
    sheet.completionWithItemsHandler = { _, completed, _, _ in done(completed) }
    top.present(sheet, animated: true)
    return nil
  }

  func preview(_ url: URL, edit: Bool, _ done: @escaping (Result<PreviewAnswer, Failure>) -> Void) {
    guard QLPreviewController.canPreview(url as NSURL) else {
      done(.success(.cannot))
      return
    }
    guard let top = Self.topController() else {
      done(.failure(Failure(code: "unreadable", message: "no screen")))
      return
    }
    // One viewer at a time: one still waiting for its answer answers now
    previewSource?.finish()
    let viewer = QLPreviewController()
    let source = PreviewSource(url, editable: edit && MarkupCopy.takes(url)) { [weak self] answer in
      done(.success(answer))
      self?.previewSource = nil
    }
    source.viewer = viewer
    previewSource = source
    viewer.dataSource = source
    viewer.delegate = source
    top.present(viewer, animated: true)
  }

  static func topController() -> UIViewController? {
    let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
    var top = scene?.windows.first(where: { $0.isKeyWindow })?.rootViewController
    while let presented = top?.presentedViewController { top = presented }
    return top
  }
}

/// One saved file for Quick Look, and Markup on a copy of it (D-220).
private final class PreviewSource: NSObject, QLPreviewControllerDataSource, QLPreviewControllerDelegate {
  init(_ url: URL, editable: Bool, done: @escaping (MediaShowUI.PreviewAnswer) -> Void) {
    self.url = url
    self.editable = editable
    self.done = done
  }

  private let url: URL
  private let editable: Bool
  private var done: ((MediaShowUI.PreviewAnswer) -> Void)?
  weak var viewer: QLPreviewController?
  /// The copy Markup saved, moved into a folder of ours.
  private var edited: URL?

  /// Answer once: the edited copy, or shown and closed.
  func finish() {
    guard let done = done else { return }
    self.done = nil
    done(edited.map { .edited($0) } ?? .shown)
  }

  func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }

  func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
    url as NSURL
  }

  // A copy, never the file: the received original stays as it arrived
  func previewController(_ controller: QLPreviewController, editingModeFor previewItem: QLPreviewItem)
    -> QLPreviewItemEditingMode
  {
    editable ? .createCopy : .disabled
  }

  /// Markup's Done: Quick Look's copy is copied into `tmp/antenna-edited/<random>/` under the file's own name (Quick
  /// Look may delete its own once this returns, MarkupCopy), then the viewer closes and the copy goes on.
  func previewController(
    _ controller: QLPreviewController, didSaveEditedCopyOf previewItem: QLPreviewItem, at modifiedContentsURL: URL
  ) {
    guard let to = try? MarkupCopy.keep(modifiedContentsURL, as: url) else { return }
    if let old = edited { MarkupCopy.drop(old) }
    edited = to
    if let v = viewer, v.presentingViewController != nil {
      v.dismiss(animated: true) { [weak self] in self?.finish() }
    } else {
      finish()
    }
  }

  // Closed by the person: a save that comes with the close (Done in Markup while closing) lands first
  func previewControllerDidDismiss(_ controller: QLPreviewController) {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.finish() }
  }
}
