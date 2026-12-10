// SPDX-License-Identifier: AGPL-3.0-only
// The composer's "+" (PARITY 50, 56, 59): a sheet with the recent photos in one line (the system's picker embedded,
// PhotoStripHost, D-219: the app sees only what the person taps, with no photo library permission), then Camera, Photos
// and File. Every pick is a copy of the original as the camera wrote it, without where it was taken (MediaCopy, shared
// with the Flutter app); the camera's take likewise (CameraCapture); a file from Files is staged and loses its place
// when it is a photo or video (MediaSender). `onPick` gets the items; `mediaAttach(isPresented:chat:)` chains the sheet,
// the send review and the send for the conversation's "+".

import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct AttachSheet: View {
    let onPick: ([OutgoingItem]) -> Void
    /// "Video message": the circle recorder (the flow opens it once this sheet is gone).
    var onCircle: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var library = false
    @State private var files = false
    @State private var busy = false
    @State private var notice: String?
    /// The strip's photos and videos selected so far (several, as in Signal and iMessage); Next takes them.
    @State private var stripCount = 0
    @State private var strip = PhotoStripControl()

    var body: some View {
        VStack(spacing: 16) {
            Group {
                if FixtureStrip.enabled {
                    FixtureStrip(control: strip, onSelection: { stripCount = $0 }) { paths in
                        finish(paths.map { OutgoingItem(url: URL(fileURLWithPath: $0)) })
                    }
                } else {
                    PhotoStrip(control: strip, onSelection: { stripCount = $0 }) { paths in
                        finish(paths.map { OutgoingItem(url: URL(fileURLWithPath: $0)) })
                    } onPicking: {
                        busy = true
                    }
                }
            }
            .frame(height: 116)
            .clipShape(.rect(cornerRadius: 16))
            .accessibilityIdentifier("attach-strip")
            if stripCount > 0 {
                Button {
                    strip.take()
                } label: {
                    Text(tr("attachNextCount", ["count": String(stripCount)]))
                        .font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.glassProminent)
                .disabled(busy)
                .accessibilityIdentifier("attach-next")
                .transition(.opacity)
            }
            HStack(spacing: 12) {
                choice(tr("composerCamera"), "camera.fill", id: "attach-camera") { camera() }
                choice(tr("composerPhotos"), "photo.on.rectangle", id: "attach-photos") { library = true }
                choice(tr("composerFile"), "doc.fill", id: "attach-file") { files = true }
                if let onCircle {
                    choice(tr("composerVideoNote"), "video.circle", id: "attach-circle") {
                        onCircle()
                        dismiss()
                    }
                }
            }
            if let notice {
                Text(notice).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .accessibilityIdentifier("attach-notice")
            }
            if busy { ProgressView() }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.top, 20)
        .presentationDetents([.height(300), .medium])
        .presentationDragIndicator(.visible)
        .sheet(isPresented: $library) {
            LibraryPicker { paths in
                library = false
                finish(paths.map { OutgoingItem(url: URL(fileURLWithPath: $0)) })
            }
            .ignoresSafeArea()
        }
        .fileImporter(isPresented: $files, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            let staged = urls.compactMap { try? OutgoingStaging.stage($0) }
            finish(staged.map { OutgoingItem(url: $0) })
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("attach-sheet")
    }

    private func choice(_ title: String, _ symbol: String, id: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: symbol).font(.title2)
                Text(title).font(.footnote.weight(.medium)).lineLimit(1).minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, minHeight: 72)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 18))
        .accessibilityIdentifier(id)
    }

    private func camera() {
        CameraCapture.shared.capture { outcome in
            switch outcome {
            case .path(let p): finish([OutgoingItem(url: URL(fileURLWithPath: p))])
            case .cancelled: break
            case .failure(let code, _):
                notice = tr(code == "unavailable" ? "cameraUnavailable" : code == "denied" ? "cameraDenied" : "cameraFailed")
            }
        }
    }

    private func finish(_ items: [OutgoingItem]) {
        busy = false
        guard !items.isEmpty else {
            notice = tr("composerPhotoNotAdded")
            return
        }
        onPick(items)
        dismiss()
    }
}

/// The sheet's handle on its strip: Next takes what is selected.
@MainActor
final class PhotoStripControl {
    weak var host: PhotoStripHost?
    var fixtureTake: (() -> Void)?
    func take() {
        if let fixtureTake { fixtureTake() } else { host?.take() }
    }
}

/// `-test-strip-fixtures`: the strip as the UI tests see it (the system's picker draws in a process of its own, out of
/// a test's reach): the fixtures' three photos and a video, tapped to select in order (a number on each), taken by
/// Next as the system's strip does, staged copies as a pick makes.
struct FixtureStrip: View {
    static var enabled: Bool { ProcessInfo.processInfo.arguments.contains("-test-strip-fixtures") }
    static let names = ["beach.jpg", "forest.jpg", "lake.jpg", "clip.mp4"]

    let control: PhotoStripControl
    let onSelection: (Int) -> Void
    let onPicked: ([String]) -> Void
    @State private var order: [String] = []

    var body: some View {
        HStack(spacing: 4) {
            ForEach(Self.names, id: \.self) { name in
                Button {
                    if let i = order.firstIndex(of: name) { order.remove(at: i) } else { order.append(name) }
                    onSelection(order.count)
                } label: {
                    ZStack(alignment: .topTrailing) {
                        Color.gray.opacity(0.3)
                        Text(name).font(.caption2).frame(maxWidth: .infinity, maxHeight: .infinity)
                        if let i = order.firstIndex(of: name) {
                            Text("\(i + 1)").font(.caption.bold()).padding(6).background(.blue, in: .circle)
                                .foregroundStyle(.white)
                        }
                    }
                }
                .accessibilityIdentifier("strip-\(name)")
            }
        }
        .onAppear {
            control.fixtureTake = {
                guard let base = MediaPaths.fixtures else { return }
                let paths = order.compactMap { try? OutgoingStaging.stage(base.appendingPathComponent("media/\($0)")).path }
                onPicked(paths)
            }
        }
    }
}

/// The recent photos: PhotoStripHost (shared with the Flutter app) in SwiftUI.
struct PhotoStrip: UIViewRepresentable {
    var control: PhotoStripControl? = nil
    var onSelection: ((Int) -> Void)? = nil
    let onPicked: ([String]) -> Void
    var onPicking: () -> Void = {}

    func makeUIView(context: Context) -> PhotoStripHost {
        let host = PhotoStripHost(frame: .zero, dark: nil, limit: MediaRules.albumMax, onSelection: onSelection,
                                  onPicking: onPicking, onPicked: onPicked)
        control?.host = host
        return host
    }

    func updateUIView(_ v: PhotoStripHost, context: Context) {}
}

/// The system's full photo picker: up to one album's worth, in the order picked, the originals (D-159, D-228).
struct LibraryPicker: UIViewControllerRepresentable {
    let onPicked: ([String]) -> Void

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration()
        config.filter = .any(of: [.images, .videos])
        config.selectionLimit = MediaRules.albumMax
        config.selection = .ordered
        config.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ vc: PHPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onPicked) }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let done: ([String]) -> Void
        init(_ done: @escaping ([String]) -> Void) { self.done = done }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            let providers = results.map(\.itemProvider)
            let done = self.done
            guard !providers.isEmpty else { return done([]) }
            Task { @MainActor in done(await MediaCopy.originals(providers)) }
        }
    }
}

extension View {
    /// The conversation's "+": the attach sheet, then the send review of what was picked, then the send to [chat].
    /// [camera] opens the camera at once (the composer's camera button), its take going to the same review.
    func mediaAttach(
        isPresented: Binding<Bool>, camera: Binding<Bool> = .constant(false), chat: MediaChat, recipient: String? = nil
    ) -> some View {
        modifier(MediaAttachFlow(isPresented: isPresented, camera: camera, chat: chat, recipient: recipient))
    }
}

private struct MediaAttachFlow: ViewModifier {
    @Binding var isPresented: Bool
    @Binding var camera: Bool
    let chat: MediaChat
    let recipient: String?
    @State private var review: ReviewBatch?
    /// `-test-review-video`: the send review opens once, over the fixtures' video, when the first chat opens (the chat
    /// list harness's test of a send that is still uploading when another chat opens).
    @MainActor private static var testReviewShown = false
    @State private var picked: [OutgoingItem] = []
    @State private var circleNext = false
    @State private var circle = false

    struct ReviewBatch: Identifiable {
        let id = UUID()
        var items: [OutgoingItem]
    }

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $isPresented, onDismiss: {
                // The review opens once the sheet is gone: one presentation at a time
                if !picked.isEmpty { review = ReviewBatch(items: picked) }
                picked = []
                if circleNext { circle = true }
                circleNext = false
            }) {
                AttachSheet(onPick: { items in picked = items }, onCircle: { circleNext = true })
            }
            // Each presentation hangs on a view of its own: several on one view present only one of them
            .background {
                Color.clear.fullScreenCover(item: $review) { batch in
                    SendReviewView(items: batch.items, chat: chat, recipient: recipient)
                }
            }
            .background {
                Color.clear.fullScreenCover(isPresented: $circle) { CircleRecorder(chat: chat) }
            }
            .task {
                guard ProcessInfo.processInfo.arguments.contains("-test-review-video"), !Self.testReviewShown,
                      let base = MediaPaths.fixtures,
                      let staged = try? OutgoingStaging.stage(base.appendingPathComponent("media/clip.mp4")) else { return }
                Self.testReviewShown = true
                // After the chat has shown its history (the test reads whose chat it is before the review covers it)
                try? await Task.sleep(for: .seconds(2))
                review = ReviewBatch(items: [OutgoingItem(url: staged)])
            }
            .onChange(of: camera) { _, open in
                guard open else { return }
                camera = false
                CameraCapture.shared.capture { outcome in
                    if case .path(let p) = outcome { review = ReviewBatch(items: [OutgoingItem(url: URL(fileURLWithPath: p))]) }
                }
            }
    }
}
