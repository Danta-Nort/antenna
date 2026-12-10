// SPDX-License-Identifier: AGPL-3.0-only
// Voice messages (PARITY 66, 67, 68): the bubble and the recorder, over VoiceEngine (shared with the Flutter Runner).
// - `VoiceBubble`: play and pause, the waveform with what has played filled in (the contact's described loudness, else
//   the calm neutral shape, D-218), the length or the position, the speed (1× → 1.5× → 2×), and the words when the
//   sender's device heard them (D-223), folded when long. One voice message plays at a time.
// - `VoiceRecorderButton`: the composer's microphone. Hold to record; slide left to cancel; slide up to lock, then the
//   take goes on hands-free with Stop, Delete and Send. A stopped take can be played before it is sent (the draft).
//   Released, it is sent. While recording: the time, the live loudness and, when the experimental "Voice message text"
//   is on, the words as they are heard (on the device, never a server). Haptics at the start, at the lock and at a
//   cancel.
// Under UI tests (`-UITestsMuted YES`) every player is at volume 0 (VoiceEngine).

import AntennaEar
import AVFoundation
import SwiftUI

/// The one voice player of the app, for every bubble.
@MainActor @Observable
final class VoicePlayer {
    static let shared = VoicePlayer()

    private(set) var currentId: String?
    private(set) var positionMs = 0
    private(set) var durationMs = 0
    private(set) var playing = false
    private(set) var rate: Double = 1
    private(set) var failedId: String?

    private init() {
        VoiceEngine.shared.observeSystem()
        VoiceEngine.shared.onPlayback = { [weak self] p in self?.apply(p) }
    }

    private func apply(_ p: VoiceEngine.Playback) {
        currentId = p.ended ? nil : p.id
        positionMs = p.ended ? 0 : p.positionMs
        durationMs = p.durationMs
        playing = p.playing && !p.ended
    }

    /// Play or pause [id] from [url].
    func toggle(_ id: String, url: URL) {
        failedId = nil
        if currentId == id {
            if playing {
                VoiceEngine.shared.pause()
            } else {
                try? VoiceEngine.shared.resume()
            }
            return
        }
        do {
            try VoiceEngine.shared.play(url, id: id, rate: rate)
            currentId = id
            playing = true
        } catch {
            failedId = id
        }
    }

    func seek(_ id: String, fraction: Double) {
        guard currentId == id, durationMs > 0 else { return }
        VoiceEngine.shared.seek(ms: Int(Double(durationMs) * min(1, max(0, fraction))))
    }

    func nextRate() {
        let rates: [Double] = [1, 1.5, 2]
        rate = rates[((rates.firstIndex(of: rate) ?? 0) + 1) % rates.count]
        VoiceEngine.shared.setRate(rate)
    }

    func stop() { VoiceEngine.shared.stopPlaying() }
}

/// The experimental "Voice message text" (D-223, off by default; Settings › Experimental).
enum VoiceTextSetting {
    static let key = "antenna.voice-text"
    static var isOn: Bool { UserDefaults.standard.bool(forKey: key) }
}

struct VoiceBubble: View {
    let file: MediaFile
    @Environment(\.core) private var core
    @Environment(\.mediaBare) private var bare
    @State private var unfolded = false
    private var player: VoicePlayer { VoicePlayer.shared }

    private var url: URL? {
        guard file.outgoing || file.mayDecodeOriginal || (!file.outgoing && file.trusted && file.state == "accepted")
        else { return nil }
        return MediaPaths.local(file, core: core)
    }

    private var mine: Bool { player.currentId == file.id }
    private var progress: Double {
        guard mine, player.durationMs > 0 else { return 0 }
        return Double(player.positionMs) / Double(player.durationMs)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Button {
                    if let url { player.toggle(file.id, url: url) }
                } label: {
                    Image(systemName: mine && player.playing ? "pause.fill" : "play.fill")
                        .font(.title3)
                        .frame(width: 40, height: 40)
                        .foregroundStyle(file.outgoing ? Color.accentColor : .white)
                        .background(file.outgoing ? AnyShapeStyle(.white) : AnyShapeStyle(Color.accentColor), in: .circle)
                }
                .buttonStyle(.plain)
                .disabled(url == nil)
                .accessibilityLabel(tr(mine && player.playing ? "voicePause" : "voicePlay"))
                .accessibilityIdentifier("voice-play-\(file.id)")
                VStack(alignment: .leading, spacing: 3) {
                    Waveform(samples: shape, progress: progress, outgoing: file.outgoing)
                        .frame(height: 26)
                        .contentShape(.rect)
                        .gesture(
                            SpatialTapGesture().onEnded { v in
                                player.seek(file.id, fraction: v.location.x / 150)
                            }
                        )
                        .accessibilityHidden(true)
                    HStack(spacing: 6) {
                        Text(timeText)
                            .font(.caption2.monospacedDigit())
                            .accessibilityIdentifier("voice-time-\(file.id)")
                        if url == nil {
                            Text(file.outgoing ? "" : tr(file.state == "offered" ? "filesRowDownloading" : "voiceNotOnPhone"))
                                .font(.caption2)
                        }
                    }
                    .foregroundStyle(file.outgoing ? AnyShapeStyle(.white.opacity(0.85)) : AnyShapeStyle(.secondary))
                }
                .frame(width: 150, alignment: .leading)
                if mine {
                    Button {
                        player.nextRate()
                    } label: {
                        Text(rateText)
                            .font(.caption.weight(.bold).monospacedDigit())
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(.ultraThinMaterial, in: .capsule)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(tr("voiceSpeed"))
                    .accessibilityIdentifier("voice-speed")
                }
            }
            if let words = file.transcript?.text, !words.isEmpty {
                Text(words)
                    .font(.subheadline)
                    .lineLimit(unfolded ? nil : 3)
                    .foregroundStyle(file.outgoing ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                    .accessibilityLabel(tr("voiceTranscript") + ": " + words)
                if words.count > 140 {
                    Button(tr(unfolded ? "voiceTranscriptLess" : "voiceTranscriptMore")) { unfolded.toggle() }
                        .font(.caption.weight(.semibold))
                }
            }
        }
        .padding(.horizontal, bare ? 0 : 10)
        .padding(.vertical, bare ? 0 : 8)
        .background(
            bare ? AnyShapeStyle(.clear) : file.outgoing ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.fill.tertiary),
            in: .rect(cornerRadius: MediaLayout.corner)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("voice-bubble-\(file.id)")
    }

    private var shape: [Int] {
        if let w = file.waveform, w.contains(where: { $0 > 0 }) { return w }
        return MediaRules.neutralWaveform(file.id)
    }

    private var timeText: String {
        if mine, player.durationMs > 0 {
            return MediaRules.durationText(ms: Int64(player.positionMs))
        }
        guard let d = file.durationMs else { return tr("voiceLengthUnknown") }
        return MediaRules.durationText(ms: d)
    }

    private var rateText: String {
        let r = player.rate
        return r == r.rounded() ? "\(Int(r))×" : "\(r)×"
    }
}

/// Bars of loudness; the played part filled.
struct Waveform: View {
    let samples: [Int]
    var progress: Double
    var outgoing: Bool
    var bars = 32

    var body: some View {
        Canvas { ctx, size in
            let values = MediaRules.bars(samples, count: bars)
            let step = size.width / CGFloat(bars)
            let w = max(1.5, step * 0.55)
            for (i, v) in values.enumerated() {
                let h = max(3, CGFloat(v) * size.height)
                let rect = CGRect(x: CGFloat(i) * step, y: (size.height - h) / 2, width: w, height: h)
                let played = Double(i) / Double(bars) < progress
                let color: Color = outgoing ? .white.opacity(played ? 1 : 0.5) : (played ? .accentColor : .secondary.opacity(0.5))
                ctx.fill(Path(roundedRect: rect, cornerRadius: w / 2), with: .color(color))
            }
        }
    }
}

// MARK: - Recording

/// The take being recorded and its words.
@MainActor @Observable
final class VoiceRecording {
    enum Phase: Equatable { case idle, holding, locked, stopped }

    var phase: Phase = .idle
    var elapsedMs = 0
    var levels: [Double] = []
    var words = ""
    var url: URL?
    var take: VoiceEngine.Take?
    var failed: String?
    private var started = Date()
    private var clock: Timer?

    func start(chat: String?) async -> Bool {
        failed = nil
        if VoiceEngine.permission() != "granted" {
            let ok = await withCheckedContinuation { c in VoiceEngine.requestPermission { c.resume(returning: $0) } }
            if !ok {
                failed = tr("voiceMicDeniedBody")
                return false
            }
        }
        VoicePlayer.shared.stop()
        guard let dir = try? OutgoingStaging.folder() else { return false }
        let u = dir.appendingPathComponent(MediaRules.voiceFileName())
        let engine = VoiceEngine.shared
        engine.onLevel = { [weak self] v in self?.levels.append(v) }
        engine.onTranscript = { [weak self] w in self?.words = w.text }
        do {
            try engine.start(u, listen: VoiceTextSetting.isOn ? (Locale.preferredLanguages.first ?? "en") : nil, chat: chat)
        } catch {
            failed = tr("voiceNotStarted")
            return false
        }
        url = u
        levels = []
        words = ""
        take = nil
        started = Date()
        elapsedMs = 0
        phase = .holding
        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.phase == .holding || self.phase == .locked else { return }
                self.elapsedMs = Int(Date().timeIntervalSince(self.started) * 1000)
            }
        }
        RunLoop.main.add(t, forMode: .common)
        clock = t
        return true
    }

    func stop() async {
        clock?.invalidate()
        clock = nil
        let t = await VoiceEngine.shared.stop()
        take = t
        elapsedMs = t.durationMs
        phase = .stopped
    }

    func cancel() {
        clock?.invalidate()
        clock = nil
        VoiceEngine.shared.cancel()
        if VoicePlayer.shared.currentId == "voice-draft" { VoicePlayer.shared.stop() }
        if let url { OutgoingStaging.drop(url) }
        url = nil
        take = nil
        phase = .idle
    }

    /// Sends the take (stopping it first) to [chat].
    func send(to chat: MediaChat, core: any CoreCalling) async {
        if phase == .holding || phase == .locked { await stop() }
        if VoicePlayer.shared.currentId == "voice-draft" { VoicePlayer.shared.stop() }
        guard let url, let take, take.durationMs >= 500 else {
            cancel()
            return
        }
        phase = .idle
        self.url = nil
        let transcript = take.transcript.map { FileTranscript(text: $0.text, lang: $0.lang) }
        try? await MediaSender.sendVoice(
            url, durationMs: take.durationMs, levels: take.levels, transcript: transcript, to: chat, core: core)
    }
}

struct VoiceRecorderButton: View {
    let chat: MediaChat
    @Environment(\.core) private var core
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var rec = VoiceRecording()
    @State private var drag: CGSize = .zero
    @State private var pressed = false

    private let cancelAt: CGFloat = -110
    private let lockAt: CGFloat = -80

    var body: some View {
        Image(systemName: "mic.fill")
            .font(.title3)
            .frame(width: 40, height: 40)
            .foregroundStyle(rec.phase == .holding ? .white : .primary)
            .background(rec.phase == .holding ? AnyShapeStyle(Color.red) : AnyShapeStyle(.clear), in: .circle)
            .scaleEffect(rec.phase == .holding && !reduceMotion ? 1.35 : 1)
            .offset(x: rec.phase == .holding ? min(0, drag.width) : 0, y: rec.phase == .holding ? min(0, drag.height) : 0)
            .contentShape(.circle)
            .gesture(hold)
            .accessibilityLabel(tr("composerVoice"))
            .accessibilityHint(tr("voiceHoldToRecord"))
            .accessibilityIdentifier("voice-record")
            .accessibilityAddTraits(.isButton)
            .sensoryFeedback(.impact(weight: .medium), trigger: rec.phase == .holding)
            .sensoryFeedback(.selection, trigger: rec.phase == .locked)
            .overlay(alignment: .bottomTrailing) {
                if rec.phase != .idle {
                    panel
                        .containerRelativeFrame(.horizontal) { w, _ in w - 24 }
                        .transition(.opacity)
                }
            }
            .animation(.spring(duration: 0.25), value: rec.phase)
    }

    private var hold: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { v in
                if !pressed {
                    pressed = true
                    Task { _ = await rec.start(chat: chatKey) }
                }
                guard rec.phase == .holding else { return }
                drag = v.translation
                if v.translation.width < cancelAt {
                    rec.cancel()
                } else if v.translation.height < lockAt {
                    rec.phase = .locked
                    drag = .zero
                }
            }
            .onEnded { _ in
                pressed = false
                drag = .zero
                if rec.phase == .holding {
                    Task { await rec.send(to: chat, core: core) }
                }
            }
    }

    private var chatKey: String {
        switch chat {
        case .contact(let c): return c
        case .group(let g): return "group:\(g)"
        }
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 8) {
            if VoiceTextSetting.isOn, !rec.words.isEmpty {
                Text(rec.words)
                    .font(.subheadline)
                    .lineLimit(4)
                    .accessibilityIdentifier("voice-words")
            }
            HStack(spacing: 10) {
                Circle().fill(.red).frame(width: 10, height: 10).opacity(rec.phase == .stopped ? 0 : 1)
                Text(MediaRules.durationText(ms: Int64(rec.elapsedMs)))
                    .font(.body.monospacedDigit())
                    .accessibilityIdentifier("voice-elapsed")
                if rec.phase == .holding {
                    Spacer()
                    Label(tr("voiceSlideToCancel"), systemImage: "chevron.left")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .opacity(1 + Double(drag.width) / 200)
                    Spacer()
                    Image(systemName: "lock").foregroundStyle(.secondary).accessibilityLabel(tr("voiceLockHint"))
                    Spacer().frame(width: 44)
                } else {
                    Waveform(samples: MediaRules.waveform(rec.levels), progress: draftProgress, outgoing: false)
                        .frame(height: 24)
                    lockedControls
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("voice-panel")
    }

    private var draftProgress: Double {
        let p = VoicePlayer.shared
        guard p.currentId == "voice-draft", p.durationMs > 0 else { return 0 }
        return Double(p.positionMs) / Double(p.durationMs)
    }

    @ViewBuilder private var lockedControls: some View {
        Button(role: .destructive) {
            rec.cancel()
        } label: {
            Image(systemName: "trash").frame(width: 36, height: 36)
        }
        .accessibilityLabel(tr("voiceDelete"))
        .accessibilityIdentifier("voice-delete")
        if rec.phase == .locked {
            Button {
                Task { await rec.stop() }
            } label: {
                Image(systemName: "stop.fill").frame(width: 36, height: 36)
            }
            .accessibilityLabel(tr("voiceStop"))
            .accessibilityIdentifier("voice-stop")
        } else if let url = rec.url {
            // The stopped take, played before it is sent (early play of the draft)
            Button {
                VoicePlayer.shared.toggle("voice-draft", url: url)
            } label: {
                Image(systemName: VoicePlayer.shared.currentId == "voice-draft" && VoicePlayer.shared.playing
                    ? "pause.fill" : "play.fill")
                    .frame(width: 36, height: 36)
            }
            .accessibilityLabel(tr("voicePlay"))
            .accessibilityIdentifier("voice-draft-play")
        }
        Button {
            Task { await rec.send(to: chat, core: core) }
        } label: {
            Image(systemName: "arrow.up").font(.body.weight(.bold)).foregroundStyle(.white)
                .frame(width: 36, height: 36)
                .background(Color.accentColor, in: .circle)
        }
        .accessibilityLabel(tr("voiceSend"))
        .accessibilityIdentifier("voice-send")
    }
}
