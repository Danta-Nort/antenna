// SPDX-License-Identifier: AGPL-3.0-only
// The photo viewer (PARITY 53): full screen over black, a pager over the chat's photos and videos, pinch and double tap
// to zoom, drag to look around a zoomed photo, swipe down to close (the background fades with the drag), a tap hides
// and shows the bars. Glass bars: close and "n of total" at the top; share and Save to Photos at the bottom. A video's
// page is its poster with a play button: the system's full-screen player (MediaShowUI), or, for a contact's video
// still on its way, the same player fed with verified ranges (`file_play` / `file_range`, D-166).
// Save to Photos is the add-only permission (the app never reads the library). What is shown is what MediaLoader may
// show: a contact's original is never decoded in the app.

import SwiftUI

struct PhotoViewer: View {
    let files: [MediaFile]
    let start: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.core) private var core
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var current: String = ""
    @State private var chrome = true
    @State private var drag: CGSize = .zero
    @State private var zoomed = false
    @State private var notice: String?

    private var index: Int { files.firstIndex { $0.id == current } ?? 0 }
    private var fade: Double { 1 - min(0.8, abs(drag.height) / 400) }

    var body: some View {
        ZStack {
            Color.black.opacity(fade).ignoresSafeArea()
            TabView(selection: $current) {
                ForEach(files) { f in
                    ViewerPage(file: f, zoomed: $zoomed, onTap: { withAnimation(.easeOut(duration: 0.2)) { chrome.toggle() } })
                        .tag(f.id)
                        // A container: the page's own controls (a video's play button) keep their identifiers
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("viewer-page-\(f.id)")
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .ignoresSafeArea()
            .offset(y: drag.height)
            .scaleEffect(reduceMotion ? 1 : 1 - min(0.15, abs(drag.height) / 2000))
            .simultaneousGesture(dismissDrag)
        }
        .overlay(alignment: .top) { if chrome { topBar.transition(.opacity) } }
        .overlay(alignment: .bottom) { if chrome { bottomBar.transition(.opacity) } }
        .overlay {
            if let notice {
                Text(notice)
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .glassEffect(.regular, in: .capsule)
                    .transition(.opacity)
                    .accessibilityIdentifier("viewer-notice")
            }
        }
        .statusBarHidden(!chrome)
        .preferredColorScheme(.dark)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("photo-viewer")
        .onAppear { current = start }
    }

    /// Down (or up) past a threshold closes; less springs back. Not while zoomed: then a drag looks around.
    private var dismissDrag: some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { v in
                guard !zoomed, abs(v.translation.height) > abs(v.translation.width) else { return }
                drag = CGSize(width: 0, height: v.translation.height)
            }
            .onEnded { v in
                guard !zoomed else { return }
                if abs(v.translation.height) > 120 || abs(v.predictedEndTranslation.height) > 300 {
                    dismiss()
                } else {
                    withAnimation(.spring(duration: 0.3)) { drag = .zero }
                }
            }
    }

    private var topBar: some View {
        HStack {
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark").font(.body.weight(.semibold)).frame(width: 44, height: 44)
            }
            .glassEffect(.regular.interactive(), in: .circle)
            .accessibilityLabel(tr("commonCancel"))
            .accessibilityIdentifier("viewer-close")
            Spacer()
            if files.count > 1 {
                Text(tr("filesImageOf", ["n": index + 1, "total": files.count]))
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .padding(.horizontal, 14)
                    .frame(height: 44)
                    .glassEffect(.regular, in: .capsule)
                    .accessibilityIdentifier("viewer-counter")
            }
            Spacer()
            Color.clear.frame(width: 44, height: 44)
        }
        .padding(.horizontal, 16)
    }

    private var bottomBar: some View {
        HStack(spacing: 12) {
            Button {
                share()
            } label: {
                Image(systemName: "square.and.arrow.up").frame(width: 44, height: 44)
            }
            .glassEffect(.regular.interactive(), in: .circle)
            .accessibilityLabel(tr("filesShare"))
            .accessibilityIdentifier("viewer-share")
            Spacer()
            Button {
                save()
            } label: {
                Image(systemName: "square.and.arrow.down").frame(width: 44, height: 44)
            }
            .glassEffect(.regular.interactive(), in: .circle)
            .accessibilityLabel(tr("filesSaveToPhotos"))
            .accessibilityIdentifier("viewer-save")
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    private var file: MediaFile? { files.indices.contains(index) ? files[index] : nil }

    /// The original when it is here and may be handed on; otherwise the picture on screen, as a JPEG copy.
    private func handOff() async -> URL? {
        guard let f = file else { return nil }
        if f.outgoing || f.mayDecodeOriginal, let url = MediaPaths.local(f, core: core) { return url }
        var image = MediaLoader.shared.cached(f.id, side: 0)
        if image == nil { image = await MediaLoader.shared.small(f, core: core) }
        guard let data = image?.jpegData(compressionQuality: 0.92) else { return nil }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("antenna-viewer", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let name = ((f.name as NSString).deletingPathExtension.isEmpty ? "photo" : (f.name as NSString).deletingPathExtension)
        let url = dir.appendingPathComponent("\(name).jpg")
        return (try? data.write(to: url)) != nil ? url : nil
    }

    private func share() {
        Task {
            guard let url = await handOff() else { return }
            _ = MediaShowUI.shared.share(url) { _ in }
        }
    }

    private func save() {
        Task {
            guard let url = await handOff() else { return }
            MediaShowUI.shared.saveToPhotos(url) { failure in
                if failure?.code == "photos_denied" {
                    say(tr("filesPhotosDenied"))
                } else if failure == nil {
                    say(tr("filesSavedToPhotos"))
                }
            }
        }
    }

    private func say(_ text: String) {
        withAnimation { notice = text }
        Task {
            try? await Task.sleep(for: .seconds(2))
            withAnimation { notice = nil }
        }
    }
}

/// One page: the picture fitted to the screen, zoomable; a video's poster with its play button.
private struct ViewerPage: View {
    let file: MediaFile
    @Binding var zoomed: Bool
    let onTap: () -> Void
    @Environment(\.core) private var core
    @State private var scale: CGFloat = 1
    @State private var base: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero
    @State private var playFailed = false

    var body: some View {
        GeometryReader { geo in
            let fit = fitted(in: geo.size)
            MediaPicture(file: file, points: max(geo.size.width, geo.size.height) * 1.5, contentMode: .fit)
                .frame(width: fit.width, height: fit.height)
                .scaleEffect(scale)
                .offset(offset)
                .frame(width: geo.size.width, height: geo.size.height)
                .contentShape(.rect)
                .gesture(magnify)
                .simultaneousGesture(scale > 1 ? pan : nil)
                .onTapGesture(count: 2) { toggleZoom() }
                .onTapGesture { onTap() }
                .overlay {
                    if file.mediaClass == .video {
                        Button {
                            play()
                        } label: {
                            Image(systemName: playFailed ? "exclamationmark.triangle.fill" : "play.fill")
                                .font(.largeTitle)
                                .frame(width: 76, height: 76)
                        }
                        .glassEffect(.regular.interactive(), in: .circle)
                        .accessibilityLabel(tr(playFailed ? "mediaVideoFailed" : "mediaPlayVideo"))
                        .accessibilityIdentifier("viewer-play")
                    }
                }
        }
        .onChange(of: scale) { _, s in zoomed = s > 1.01 }
    }

    private func fitted(in box: CGSize) -> CGSize {
        let a = file.aspect
        if box.width / box.height > a { return CGSize(width: box.height * a, height: box.height) }
        return CGSize(width: box.width, height: box.width / a)
    }

    private var magnify: some Gesture {
        MagnifyGesture()
            .onChanged { v in scale = min(6, max(1, base * v.magnification)) }
            .onEnded { _ in
                base = scale
                if scale <= 1.01 { reset() }
            }
    }

    private var pan: some Gesture {
        DragGesture()
            .onChanged { v in
                offset = CGSize(
                    width: lastOffset.width + v.translation.width, height: lastOffset.height + v.translation.height)
            }
            .onEnded { _ in lastOffset = offset }
    }

    private func toggleZoom() {
        withAnimation(.spring(duration: 0.3)) {
            if scale > 1.01 {
                reset()
            } else {
                scale = 2.5
                base = 2.5
            }
        }
    }

    private func reset() {
        scale = 1
        base = 1
        offset = .zero
        lastOffset = .zero
    }

    private func play() {
        if let url = MediaPaths.local(file, core: core), file.outgoing || file.mayDecodeOriginal {
            MediaShowUI.shared.play(url) { playFailed = $0 != nil }
            return
        }
        guard !file.outgoing, file.trusted else {
            playFailed = true
            return
        }
        // A contact's video still on its way: the player reads verified ranges only (D-166)
        let core = self.core
        let id = file.id
        Task {
            do {
                let p = try await core.filePlay(id: id)
                MediaShowUI.shared.playStream(
                    id, size: p.size, mime: p.mime,
                    read: { @Sendable offset, len, done in
                        Task { done(try? await core.fileRange(id: id, offset: offset, len: len)) }
                    }
                ) { playFailed = $0 != nil }
            } catch {
                playFailed = true
            }
        }
    }
}
