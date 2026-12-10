// SPDX-License-Identifier: AGPL-3.0-only
// Share → Antenna (T-35): the share extension. It copies what was shared (photos and videos as their originals, files
// as they are) into the app group's share inbox (ShareInbox.swift) and opens the app with `antenna://share`; the app
// then shows the chat list as "Send to…", that chat's send review and its one Send (T-29, lib/phone/ios_share.dart).
//
// Signal, Telegram and WhatsApp pick the chat and send inside their extensions, which run their whole database and
// network stack there. This one does not: the node's store, its lock and the core stay in the app. An extension has a
// small memory limit, iOS kills an extension that holds a lock of a shared folder when it suspends it (0xdead10cc,
// T-14, T-32), and a store opened here would race the app and the notification extension for the same folder. Copying
// is all it does, with the files streamed to disk (`loadFileRepresentation`), so even a long video stays small here.
//
// An extension has no public way to open its app. The app's UIApplication is reached through the responder chain
// and asked to open the link; where that is refused, the extension says to open Antenna, and the app takes the inbox
// over the next time it comes to the front.
import UIKit
import UniformTypeIdentifiers

final class ShareViewController: UIViewController {
  private let spinner = UIActivityIndicatorView(style: .large)
  private let label = UILabel()
  private let done = UIButton(type: .system)
  private var started = false

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .systemBackground
    label.text = NSLocalizedString("SHARE_PREPARING", comment: "")
    label.font = .preferredFont(forTextStyle: .headline)
    label.adjustsFontForContentSizeCategory = true
    label.textAlignment = .center
    label.numberOfLines = 0
    var button = UIButton.Configuration.filled()
    button.title = NSLocalizedString("SHARE_DONE", comment: "")
    button.buttonSize = .large
    button.cornerStyle = .capsule
    done.configuration = button
    done.isHidden = true
    done.addAction(UIAction { [weak self] _ in self?.close() }, for: .primaryActionTriggered)
    spinner.startAnimating()
    let stack = UIStackView(arrangedSubviews: [spinner, label, done])
    stack.axis = .vertical
    stack.alignment = .center
    stack.spacing = 20
    stack.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor),
      stack.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
      stack.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
      done.widthAnchor.constraint(greaterThanOrEqualToConstant: 160),
    ])
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    guard !started else { return }
    started = true
    Task { @MainActor in await self.handOver() }
  }

  private func handOver() async {
    let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
    guard let inbox = ShareInbox.folder(), let draft = try? ShareInbox.begin(in: inbox) else {
      return say("SHARE_FAILED")
    }
    var copied = 0
    for p in providers.prefix(ShareInbox.maxItems) {
      guard let slot = try? draft.slot(copied) else { continue }
      if await Self.copy(p, into: slot) {
        copied += 1
      } else {
        try? FileManager.default.removeItem(at: slot)
      }
    }
    guard copied > 0, (try? draft.commit()) != nil else {
      draft.discard()
      return say("SHARE_FAILED")
    }
    if openApp(ShareInbox.handOffURL) {
      close()
    } else {
      say("SHARE_OPEN_APP")
    }
  }

  private func say(_ key: String) {
    spinner.stopAnimating()
    spinner.isHidden = true
    label.text = NSLocalizedString(key, comment: "")
    done.isHidden = false
  }

  private func close() {
    extensionContext?.completeRequest(returningItems: nil)
  }

  /// One shared item into [slot]: `true` when its file is there.
  private static func copy(_ p: NSItemProvider, into slot: URL) async -> Bool {
    switch ShareInbox.source(registered: p.registeredTypeIdentifiers) {
    case .data(let type):
      if await copyFile(p, type, into: slot) { return true }
      return await copyData(p, type, into: slot)
    case .fileURL:
      return await copyLent(p, into: slot)
    case nil:
      return false
    }
  }

  /// The provider's file, streamed to a temporary file it deletes when the handler returns: copied in the handler.
  private static func copyFile(_ p: NSItemProvider, _ type: UTType, into slot: URL) async -> Bool {
    let suggested = p.suggestedName
    return await withCheckedContinuation { done in
      _ = p.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, _ in
        guard let url = url else { return done.resume(returning: false) }
        let name = ShareInbox.fileName(suggested: suggested, type: type, fallback: url.lastPathComponent)
        let copied = (try? FileManager.default.copyItem(at: url, to: slot.appendingPathComponent(name))) != nil
        done.resume(returning: copied)
      }
    }
  }

  /// An item that only has bytes in memory (an edited screenshot, a picture an app made): written as they are.
  private static func copyData(_ p: NSItemProvider, _ type: UTType, into slot: URL) async -> Bool {
    let suggested = p.suggestedName
    return await withCheckedContinuation { done in
      _ = p.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, _ in
        guard let data = data, !data.isEmpty else { return done.resume(returning: false) }
        let name = ShareInbox.fileName(suggested: suggested, type: type, fallback: nil)
        done.resume(returning: (try? data.write(to: slot.appendingPathComponent(name))) != nil)
      }
    }
  }

  /// A file another app only lends by its location.
  private static func copyLent(_ p: NSItemProvider, into slot: URL) async -> Bool {
    let suggested = p.suggestedName
    return await withCheckedContinuation { done in
      p.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
        let url = (item as? URL) ?? (item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
        guard let file = url, file.isFileURL else { return done.resume(returning: false) }
        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }
        let name = ShareInbox.fileName(suggested: suggested, type: nil, fallback: file.lastPathComponent)
        let copied = (try? FileManager.default.copyItem(at: file, to: slot.appendingPathComponent(name))) != nil
        done.resume(returning: copied)
      }
    }
  }

  /// Asks the app's UIApplication, found through the responder chain, to open [url]. `false` when there is none that
  /// answers (the extension then says to open the app).
  private func openApp(_ url: URL) -> Bool {
    let sel = NSSelectorFromString("openURL:options:completionHandler:")
    var responder: UIResponder? = self
    while let r = responder {
      if let app = r as? UIApplication, app.responds(to: sel) {
        typealias Open = @convention(c) (AnyObject, Selector, NSURL, NSDictionary, AnyObject?) -> Void
        unsafeBitCast(app.method(for: sel), to: Open.self)(app, sel, url as NSURL, NSDictionary(), nil)
        return true
      }
      responder = r.next
    }
    return false
  }
}
