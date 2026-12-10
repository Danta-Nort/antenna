// SPDX-License-Identifier: AGPL-3.0-only
// Video circles (PARITY 69, D-213): round video messages of at most 60 s, recorded with the phone's own camera stack
// (VideoNoteEngine, shared with the Flutter Runner) and shown as a circle that plays by itself without sound; a tap
// plays it from the start with sound (taking the audio session as a voice message does), another tap pauses. A
// contact's circle plays only past the same gate as a photo (saved here, a trusted sender, checked clean); before that
// its poster shows.
// `CircleRecorder`: the camera's live picture in a circle (mirrored for the front camera, as a mirror; the file is
// what the camera saw), a ring that fills over 60 s, flip, and Send or Delete once stopped. The take stops by itself
// at 60 s or when the system takes the camera.

import AVFoundation
import SwiftUI
import UIKit

struct CircleBubble: View {
    let file: MediaFile
    var side: CGFloat = 220
    @Environment(\.core) private var core
    @State private var withSound = false
    @State private var progress: Double = 0

    private var url: URL? {
        guard file.outgoing || file.mayDecodeOriginal else { return nil }
        return MediaPaths.local(file, core: core)
    }

    var body: some View {
        ZStack {
            if let url {
                LoopingVideo(url: url, withSound: withSound, progress: $progress)
            } else {
                MediaPicture(file: file, points: side)
            }
        }
        .frame(width: side, height: side)
        .clipShape(.circle)
        .overlay {
            Circle()
                .trim(from: 0, to: withSound ? progress : 0)
                .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .padding(2)
        }
        .overlay(alignment: .bottom) {
            if let ms = file.durationMs, !withSound {
                Text(MediaRules.durationText(ms: ms))
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(.black.opacity(0.4), in: .capsule)
                    .padding(.bottom, 10)
            }
        }
        .contentShape(.circle)
        .onTapGesture {
            guard url != nil else { return }
            withSound.toggle()
            if withSound { try? VoiceEngine.shared.takeAudio() } else { VoiceEngine.shared.releaseAudio() }
        }
        .accessibilityElement()
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(tr("circleLabel", ["length": MediaRules.durationText(ms: file.durationMs ?? 0)]))
        .accessibilityIdentifier("circle-bubble-\(file.id)")
    }
}

/// A video that loops without sound, or plays once with sound from the start (`withSound`).
struct LoopingVideo: UIViewRepresentable {
    let url: URL
    var withSound: Bool
    @Binding var progress: Double

    func makeUIView(context: Context) -> PlayerView {
        let v = PlayerView()
        v.setUp(url)
        v.onProgress = { p in progress = p }
        let coordinator = context.coordinator
        v.onEnded = { coordinator.ended() }
        return v
    }

    func updateUIView(_ v: PlayerView, context: Context) {
        context.coordinator.view = v
        v.onProgress = { p in progress = p }
        v.sound(withSound)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor final class Coordinator {
        weak var view: PlayerView?
        func ended() { view?.sound(false) }
    }

    static func dismantleUIView(_ v: PlayerView, coordinator: Coordinator) { v.tearDown() }

    final class PlayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        private var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
        private let player = AVQueuePlayer()
        private var looper: AVPlayerLooper?
        private var item: AVPlayerItem?
        private var timeObserver: Any?
        private var loud = false
        var onProgress: ((Double) -> Void)?
        var onEnded: (() -> Void)?

        func setUp(_ url: URL) {
            playerLayer.videoGravity = .resizeAspectFill
            playerLayer.player = player
            let item = AVPlayerItem(url: url)
            self.item = item
            looper = AVPlayerLooper(player: player, templateItem: item)
            player.isMuted = true
            player.preventsDisplaySleepDuringVideoPlayback = false
            player.play()
            timeObserver = player.addPeriodicTimeObserver(
                forInterval: CMTime(value: 1, timescale: 20), queue: .main
            ) { [weak self] t in
                MainActor.assumeIsolated {
                    guard let self, let d = self.player.currentItem?.duration, d.isNumeric, d.seconds > 0 else { return }
                    let p = t.seconds / d.seconds
                    self.onProgress?(p)
                    if self.loud && p >= 0.995 { self.onEnded?() }
                }
            }
        }

        func sound(_ on: Bool) {
            guard on != loud else { return }
            loud = on
            // Silent under UI tests: no test plays sound through the Mac
            player.isMuted = !on || VideoNoteEngine.muted
            if on { player.seek(to: .zero) }
            player.play()
        }

        func tearDown() {
            if let o = timeObserver { player.removeTimeObserver(o) }
            player.pause()
            looper?.disableLooping()
        }
    }
}

// MARK: - Recording

struct CircleRecorder: View {
    let chat: MediaChat
    @Environment(\.dismiss) private var dismiss
    @Environment(\.core) private var core
    @State private var front = true
    @State private var recording = false
    @State private var startedAt = Date()
    @State private var elapsed: Double = 0
    @State private var take: URL?
    @State private var takeMs = 0
    @State private var failed: String?
    @State private var sending = false

    private let side: CGFloat = 300

    var body: some View {
        VStack(spacing: 28) {
            Spacer()
            ZStack {
                if let take {
                    LoopingVideo(url: take, withSound: false, progress: .constant(0))
                } else {
                    CameraPreview(mirrored: front)
                        .background(.black)
                }
                if let failed {
                    Text(failed)
                        .font(.subheadline)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.white)
                        .padding(32)
                        .accessibilityIdentifier("circle-failed")
                }
            }
            .frame(width: side, height: side)
            .clipShape(.circle)
            .overlay {
                Circle()
                    .trim(from: 0, to: elapsed / (Double(MediaRules.circleMaxMs) / 1000))
                    .stroke(Color.red, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            Text(MediaRules.durationText(ms: Int64(take != nil ? takeMs : Int(elapsed * 1000))))
                .font(.title3.monospacedDigit())
                .foregroundStyle(.white)
            Spacer()
            controls
        }
        .padding(.bottom, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("circle-recorder")
        .task { await begin() }
        .task(id: recording) {
            while recording && !Task.isCancelled {
                elapsed = Date().timeIntervalSince(startedAt)
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        .onDisappear {
            if recording { VideoNoteEngine.shared.cancel {} }
        }
    }

    private var controls: some View {
        HStack(spacing: 40) {
            Button {
                cancel()
            } label: {
                Image(systemName: take == nil ? "xmark" : "trash").font(.title2).frame(width: 56, height: 56)
            }
            .glassEffect(.regular.interactive(), in: .circle)
            .accessibilityLabel(tr(take == nil ? "commonCancel" : "voiceDelete"))
            .accessibilityIdentifier("circle-cancel")
            if take == nil {
                Button {
                    stop()
                } label: {
                    RoundedRectangle(cornerRadius: 8).fill(.red).frame(width: 30, height: 30)
                        .frame(width: 72, height: 72)
                }
                .glassEffect(.regular.interactive(), in: .circle)
                .disabled(!recording)
                .accessibilityLabel(tr("voiceStop"))
                .accessibilityIdentifier("circle-stop")
                Button {
                    VideoNoteEngine.shared.flip { front = $0 }
                } label: {
                    Image(systemName: "arrow.triangle.2.circlepath.camera").font(.title2).frame(width: 56, height: 56)
                }
                .glassEffect(.regular.interactive(), in: .circle)
                .disabled(!recording)
                .accessibilityLabel(tr("circleFlip"))
            } else {
                Button {
                    send()
                } label: {
                    Image(systemName: "arrow.up").font(.title2.weight(.bold)).foregroundStyle(.white)
                        .frame(width: 72, height: 72)
                        .background(Color.accentColor, in: .circle)
                }
                .disabled(sending)
                .accessibilityLabel(tr("circleSend"))
                .accessibilityIdentifier("circle-send")
            }
        }
        .foregroundStyle(.white)
    }

    private func begin() async {
        if VideoNoteEngine.permission() != "granted" {
            let ok = await withCheckedContinuation { c in VideoNoteEngine.requestPermission { c.resume(returning: $0) } }
            guard ok else {
                failed = tr("cameraDenied")
                return
            }
        }
        VoicePlayer.shared.stop()
        guard let dir = try? OutgoingStaging.folder() else { return }
        let url = dir.appendingPathComponent(MediaRules.circleFileName())
        VideoNoteEngine.shared.onEnded = { ms in finished(url, ms: ms) }
        VideoNoteEngine.shared.start(url, front: true) { outcome in
            switch outcome {
            case .success(let f):
                front = f
                startedAt = Date()
                recording = true
            case .failure:
                failed = tr("circleNotStarted")
                OutgoingStaging.drop(url)
            }
        }
        pendingURL = url
    }

    @State private var pendingURL: URL?

    private func stop() {
        guard let url = pendingURL else { return }
        VideoNoteEngine.shared.stop { ms in finished(url, ms: ms) }
    }

    private func finished(_ url: URL, ms: Int) {
        recording = false
        guard ms > 0 else {
            OutgoingStaging.drop(url)
            dismiss()
            return
        }
        take = url
        takeMs = ms
    }

    private func cancel() {
        if recording {
            VideoNoteEngine.shared.cancel {}
        }
        if let url = take ?? pendingURL { OutgoingStaging.drop(url) }
        dismiss()
    }

    private func send() {
        guard let take else { return }
        sending = true
        Task {
            try? await MediaSender.sendCircle(take, to: chat, core: core)
            dismiss()
        }
    }
}

/// The camera's live picture while a circle is recorded: the recorder's latest square frame in a layer.
struct CameraPreview: UIViewRepresentable {
    var mirrored: Bool

    func makeUIView(context: Context) -> FrameView {
        let v = FrameView()
        VideoNoteEngine.shared.onFrame = { [weak v] in v?.show(VideoNoteEngine.shared.recorder?.latestFrame()) }
        return v
    }

    func updateUIView(_ v: FrameView, context: Context) {
        v.transform = mirrored ? CGAffineTransform(scaleX: -1, y: 1) : .identity
    }

    static func dismantleUIView(_ v: FrameView, coordinator: ()) {
        VideoNoteEngine.shared.onFrame = nil
    }

    final class FrameView: UIView {
        override init(frame: CGRect) {
            super.init(frame: frame)
            layer.contentsGravity = .resizeAspectFill
            backgroundColor = .black
        }

        required init?(coder: NSCoder) { nil }

        func show(_ buffer: CVPixelBuffer?) {
            guard let buffer, let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue() else { return }
            layer.contents = surface
        }
    }
}
