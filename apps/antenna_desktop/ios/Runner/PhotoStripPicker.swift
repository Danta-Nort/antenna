// SPDX-License-Identifier: AGPL-3.0-only
// The recent photos at the top of the composer's "+" sheet (D-219), without Flutter: the system's photo picker embedded
// in one line (`PHPickerConfiguration.mode = .compact`, iOS 17). The picker runs in a system process drawn over the
// app: the app cannot read what it shows and gets only the photo or video the person taps, with no photo library
// permission. Shared by the Flutter Runner (PhotoStrip.swift, a platform view) and the native iPhone app's "+" sheet
// (apps/antenna_ios_native, whose project.yml names this file by path).
//
// The view adds the picker as a child of the view controller it sits in while it is in a window, and takes it out when
// it leaves (the sheet closed). With `.continuous` selection the delegate hears each tap: the first item picked is
// announced at once (`onPicking`, the sheet closes) and its copy follows (`onPicked` with the paths), made by the one
// copy of every picker (MediaCopy: the original, without the location). A deselection (an empty selection) is ignored;
// one strip picks once. With a `limit` above one (the native app: as Signal and iMessage, several photos and videos
// from the strip) a tap only selects, in order, and `onSelection` tells how many; `take()` then copies them all, in
// the order they were picked. The Flutter Runner keeps the one-tap pick (the default limit of one).
import PhotosUI
import UIKit

/// The strip's own view: the picker inside it, a child of the screen's controller while it is shown.
@MainActor
final class PhotoStripHost: UIView, PHPickerViewControllerDelegate {
  init(
    frame: CGRect, dark: Bool?, limit: Int = 1, onSelection: ((Int) -> Void)? = nil,
    onPicking: @escaping () -> Void, onPicked: @escaping ([String]) -> Void
  ) {
    self.onPicking = onPicking
    self.onPicked = onPicked
    self.limit = max(1, limit)
    self.onSelection = onSelection
    var config = PHPickerConfiguration()
    config.filter = .any(of: [.images, .videos])
    config.selectionLimit = max(1, limit)
    config.selection = limit > 1 ? .continuousAndOrdered : .continuous
    config.mode = .compact
    // The file as the camera wrote it (HEIC, HEVC), as the full-screen picker gives it (D-159)
    config.preferredAssetRepresentationMode = .current
    // Only the photos: no search, albums, Cancel/Add or "selected" bar, and no margins or bars around them
    config.disabledCapabilities = [.search, .collectionNavigation, .selectionActions, .stagingArea]
    config.edgesWithoutContentMargins = .all
    picker = PHPickerViewController(configuration: config)
    super.init(frame: frame)
    backgroundColor = .clear
    // `nil`: the screen's own appearance (the native app); the Flutter sheet says which it draws
    if let dark { picker.overrideUserInterfaceStyle = dark ? .dark : .light }
    picker.delegate = self
    MediaCopy.sweepOld()
  }

  required init?(coder: NSCoder) { nil }

  private let limit: Int
  private let onSelection: ((Int) -> Void)?
  /// What is selected now (several at a time), in the order it was picked.
  private var selected: [PHPickerResult] = []
  private let onPicking: () -> Void
  private let onPicked: ([String]) -> Void
  private let picker: PHPickerViewController
  /// One pick per strip: the sheet closes on it.
  private var taken = false

  override func didMoveToWindow() {
    super.didMoveToWindow()
    if window != nil {
      show()
    } else {
      hide()
    }
  }

  private func show() {
    guard picker.parent == nil, let parent = owner() else { return }
    parent.addChild(picker)
    picker.view.frame = bounds
    picker.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    addSubview(picker.view)
    picker.didMove(toParent: parent)
  }

  private func hide() {
    guard picker.parent != nil else { return }
    picker.willMove(toParent: nil)
    picker.view.removeFromSuperview()
    picker.removeFromParent()
  }

  /// The view controller this view is shown in.
  private func owner() -> UIViewController? {
    var next: UIResponder? = self.next
    while let r = next {
      if let vc = r as? UIViewController { return vc }
      next = r.next
    }
    return nil
  }

  /// Several at a time: copies what is selected, in the order it was picked, and hands the paths over once.
  func take() {
    guard limit > 1, !taken, !selected.isEmpty else { return }
    taken = true
    onPicking()
    let providers = selected.map(\.itemProvider)
    let done = onPicked
    Task {
      let paths = await MediaCopy.originals(providers)
      done(paths)
    }
  }

  func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
    if limit > 1 {
      guard !taken else { return }
      selected = results
      onSelection?(results.count)
      return
    }
    guard !taken, let provider = results.first?.itemProvider else { return }
    taken = true
    onPicking()
    let done = onPicked
    Task {
      let paths = await MediaCopy.originals([provider])
      done(paths)
    }
  }
}
