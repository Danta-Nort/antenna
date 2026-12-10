// SPDX-License-Identifier: AGPL-3.0-only
// The call screen (lib/ui/calls/call_screen.dart, call_controls.dart), in the system's own look: the contact's picture
// or video full screen, the name and the state at the top, the call's 4 emoji and both sides' bars under it, and one
// glass bar of round controls at the bottom (Liquid Glass on iOS 26): Mute, Speaker, Camera, Flip, End; an incoming
// call shows Decline and Accept; an ended call says how it ended and, after a failure, offers Send call report.
// `.callLayer()` puts it, the group call and the ring over the whole app.

import SwiftUI
import UIKit

/// A peer that has pictures to show (the WebRTC engine's `RTCMTLVideoView`s).
@MainActor
protocol CallVideoViews: AnyObject {
    var localVideoView: UIView? { get }
    var remoteVideoView: UIView? { get }
}

/// A UIKit video view in SwiftUI.
struct CallVideo: UIViewRepresentable {
    let view: UIView
    var mirrored = false

    func makeUIView(context: Context) -> UIView {
        let box = UIView()
        box.clipsToBounds = true
        box.backgroundColor = .black
        return box
    }

    func updateUIView(_ box: UIView, context: Context) {
        if view.superview !== box {
            view.removeFromSuperview()
            view.frame = box.bounds
            view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            box.addSubview(view)
        }
        view.transform = mirrored ? CGAffineTransform(scaleX: -1, y: 1) : .identity
    }
}

extension View {
    /// The 1:1 call, the group call and the ring over everything, while there is one.
    func callLayer() -> some View { modifier(CallLayer()) }
}

struct CallLayer: ViewModifier {
    @Environment(CallManager.self) private var calls

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                if let r = calls.group.ringing, calls.activeCall == nil {
                    GroupCallRing(call: r).padding(.horizontal, 16).transition(.move(edge: .top))
                }
            }
            // One presentation for all three (two covers on one view: only one of them ever shows)
            .fullScreenCover(isPresented: Binding(get: { layer != nil }, set: { if !$0 { dismiss() } })) {
                Group {
                    switch layer {
                    case .call?: if let c = calls.activeCall { CallScreen(call: c) }
                    case .group?: if let s = calls.group.session { GroupCallScreen(session: s) }
                    case .ring?: if let r = calls.rings.onScreen { RingScreen(ring: r) }
                    case nil: EmptyView()
                    }
                }
                .environment(calls)
            }
            // The choice after a recorded call, once nothing covers the app
            .recordChoiceSheet(calls, shown: layer == nil)
    }

    private enum Layer { case call, group, ring }

    /// What covers the app now: a 1:1 call first, then a group call, then a family member's ring.
    private var layer: Layer? {
        if shows { return .call }
        if calls.activeCall == nil, calls.group.session != nil { return .group }
        if calls.activeCall == nil, calls.rings.onScreen != nil { return .ring }
        return nil
    }

    private func dismiss() {
        if calls.activeCall != nil { calls.dismiss() } else { calls.group.dismiss() }
    }

    /// The system's own screen rings an incoming call it took: the app's stays hidden meanwhile.
    private var shows: Bool {
        guard let c = calls.activeCall else { return false }
        return !(c.stage == .incoming && c.systemRings)
    }
}

struct CallScreen: View {
    let call: ActiveCall
    @Environment(CallManager.self) private var calls
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var controlsHidden = false
    @State private var report: String?
    @State private var emojiHint = false

    var body: some View {
        ZStack {
            background
            // A scrim under the name, the time and the emoji over the picture, as FaceTime has it
            if call.remoteVideo {
                VStack {
                    // Strong enough under the time and the emoji over a bright picture (a light wall read as white)
                    LinearGradient(stops: [.init(color: .black.opacity(0.7), location: 0),
                                           .init(color: .black.opacity(0.55), location: 0.5),
                                           .init(color: .black.opacity(0.3), location: 0.75),
                                           .init(color: .clear, location: 1)],
                                   startPoint: .top, endPoint: .bottom)
                        .frame(height: 360)
                    Spacer()
                }
                .ignoresSafeArea()
                .allowsHitTesting(false)
                .opacity(controlsHidden ? 0 : 1)
            }
            VStack(spacing: 8) {
                header
                Spacer()
                notes
                bottom
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
            if let own = ownPicture {
                own
            }
        }
        .preferredColorScheme(.dark)
        .animation(reduceMotion ? nil : .smooth, value: call.stage)
        .sensoryFeedback(.impact, trigger: call.stage == .connected)
        .sheet(item: Binding(get: { report.map { ReportText(text: $0) } }, set: { report = $0?.text })) { r in
            CallReportSheet(text: r.text)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("call-screen")
    }

    // MARK: parts

    @ViewBuilder private var background: some View {
        if call.remoteVideo, let v = (call.peer as? CallVideoViews)?.remoteVideoView {
            CallVideo(view: v)
                .ignoresSafeArea()
                .onTapGesture { withAnimation { controlsHidden.toggle() } }
                .accessibilityIdentifier("call-remote-video")
        } else {
            LinearGradient(colors: [Color(white: 0.16), Color(white: 0.04)], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
        }
    }

    private var ownPicture: AnyView? {
        guard call.video, call.hasCamera, call.cameraOn, !call.over,
              let v = (call.peer as? CallVideoViews)?.localVideoView else { return nil }
        return AnyView(
            VStack {
                HStack {
                    Spacer()
                    ZStack {
                        CallVideo(view: v, mirrored: call.frontCamera)
                        if call.flipping { Rectangle().fill(.black) }
                    }
                    .frame(width: 110, height: 160)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .shadow(radius: 6)
                    .accessibilityIdentifier("call-local-video")
                }
                Spacer()
            }
            .padding(.top, 60)
            .padding(.trailing, 16))
    }

    private var header: some View {
        VStack(spacing: 6) {
            if !call.remoteVideo {
                CallPicture(linkId: call.linkId, name: call.contact, size: 96)
                    .padding(.top, 48)
            }
            Text(call.contact)
                .font(.title.weight(.semibold))
                .lineLimit(1)
                .accessibilityIdentifier("call-name")
            StatusLine(call: call)
                .font(.headline)
                .foregroundStyle(call.remoteVideo ? .primary : .secondary)
                .modifier(StatusPlate(on: call.remoteVideo))
            if call.emoji.count == 4 {
                Button { emojiHint.toggle() } label: {
                    Text(call.emoji.joined(separator: " ")).font(.title2)
                }
                .accessibilityLabel(tr("callEmojiLabel", ["emoji": call.emoji.joined(separator: " ")]))
                .popover(isPresented: $emojiHint) {
                    Text(tr("callEmojiHint")).padding().presentationCompactAdaptation(.popover)
                }
                .accessibilityIdentifier("call-emoji")
            }
            if call.stage == .connected || call.stage == .reconnecting {
                QualityLine(call: call)
            }
        }
        .foregroundStyle(.white)
        // Over the contact's picture the lines keep a soft shadow, as FaceTime's do
        .shadow(color: .black.opacity(call.remoteVideo ? 0.6 : 0), radius: 3)
        .opacity(controlsHidden ? 0 : 1)
    }

    @ViewBuilder private var notes: some View {
        VStack(spacing: 6) {
            if let r = call.remote, !r.mic { Note(text: tr("callRemoteMicOff", ["name": call.contact])) }
            if let r = call.remote, r.paused { Note(text: tr("callRemotePaused", ["name": call.contact])) }
            else if let r = call.remote, call.video, !r.camera { Note(text: tr("callRemoteCameraOff", ["name": call.contact])) }
            if call.videoRefused { Note(text: tr("callVideoUnsupported", ["name": call.contact])) }
            if let b = call.bars, b <= 1 { Note(text: tr(call.video ? "callWeakVideo" : "callWeakVoice")) }
            if call.contactCapturesScreen { Note(text: tr("recordContactScreen", ["name": call.contact])) }
            RecordingBar(call: call)
        }
        .opacity(controlsHidden ? 0 : 1)
    }

    @ViewBuilder private var bottom: some View {
        if call.over {
            EndedPanel(call: call, report: $report)
        } else if call.stage == .incoming {
            HStack(spacing: 64) {
                RoundButton(symbol: "phone.down.fill", title: tr("callDecline"), tint: .red, id: "call-decline") {
                    Task { await calls.decline() }
                }
                RoundButton(symbol: call.video ? "video.fill" : "phone.fill", title: tr("callAccept"), tint: .green,
                            id: "call-accept") {
                    Task { await calls.accept() }
                }
            }
            .padding(.bottom, 24)
        } else {
            CallControls(call: call)
                .opacity(controlsHidden ? 0 : 1)
        }
    }
}

private struct ReportText: Identifiable {
    var text: String
    var id: String { text }
}

/// Over the contact's picture the time sits on a glass plate: a gradient alone leaves it faint on a white wall.
private struct StatusPlate: ViewModifier {
    let on: Bool

    func body(content: Content) -> some View {
        if on {
            content.padding(.horizontal, 10).padding(.vertical, 3).glassEffect(.regular, in: .capsule)
        } else {
            content
        }
    }
}

/// Calling…, Ringing…, Connecting…, the time, Reconnecting…, or how it ended.
struct StatusLine: View {
    let call: ActiveCall

    var body: some View {
        switch call.stage {
        case .preparing, .calling: Text(tr("callCalling"))
        case .ringing: Text(tr("callRinging"))
        case .incoming: Text(tr(call.video ? "callIncomingVideo" : "callIncomingVoice"))
        case .connecting: Text(tr("callConnecting"))
        case .reconnecting: Text(tr("callReconnecting"))
        case .connected:
            if let at = call.connectedAt {
                Text(at, style: .timer).monospacedDigit().accessibilityIdentifier("call-timer")
            }
        case .ended: Text(Self.endText(call)).accessibilityIdentifier("call-ended")
        }
    }

    static func endText(_ c: ActiveCall) -> String {
        switch c.endReason {
        case "declined": return tr("callEndDeclined")
        case "busy": return tr("callEndBusy")
        case "no_answer": return tr("callEndNoAnswer")
        case "failed": return tr("callEndFailed")
        case "media_denied": return tr(c.video ? "callEndCameraDenied" : "callEndMicDenied")
        case "unsupported": return tr("callEndUnsupported", ["name": c.contact])
        case "no_relay": return tr("callEndNoRelay")
        case "error": return tr("callEndError")
        default: return tr("callEnded")
        }
    }
}

/// Both sides' bars: "You ▮▮▮▮" and the contact's, from what each receives.
struct QualityLine: View {
    let call: ActiveCall

    var body: some View {
        HStack(spacing: 16) {
            bars(tr("callQualityYou"), call.bars)
            bars(call.contact, call.remote?.quality)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .accessibilityIdentifier("call-quality")
    }

    @ViewBuilder private func bars(_ who: String, _ n: Int?) -> some View {
        if let n {
            HStack(spacing: 4) {
                Text(who).lineLimit(1)
                Image(systemName: "cellularbars", variableValue: Double(n) / 4)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(tr("callQualityLabel", ["who": who, "bars": n]))
        }
    }
}

struct Note: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.subheadline)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .glassEffect(.regular, in: Capsule())
    }
}

/// A round control with its name under it, on glass.
struct RoundButton: View {
    let symbol: String
    /// The control's name; it never changes with the state (the iOS 26 call screen's rule).
    let title: String
    var on = false
    /// A switch (Mute, Speaker, Camera): VoiceOver says on or off, and "on" is the solid white circle.
    var toggle = false
    var tint: Color?
    let id: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.title2)
                    .frame(width: 64, height: 64)
                    .foregroundStyle(on ? Color.black : Color.white)
                    .background(Circle().fill(tint ?? (on ? Color.white : Color.clear)))
                    .modifier(GlassCircle(on: tint == nil && !on))
                Text(title).font(.caption).foregroundStyle(.white).lineLimit(1)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(toggle ? (on ? [.isToggle, .isSelected] : .isToggle) : [])
        .accessibilityIdentifier(id)
    }
}

/// Liquid Glass behind a plain round control; a filled one (on, End, Accept) is its own colour.
private struct GlassCircle: ViewModifier {
    let on: Bool

    func body(content: Content) -> some View {
        if on {
            content.glassEffect(.regular.interactive(), in: Circle())
        } else {
            content
        }
    }
}

struct CallControls: View {
    let call: ActiveCall
    @Environment(CallManager.self) private var calls

    var body: some View {
        GlassEffectContainer(spacing: 12) {
            HStack(spacing: 12) {
                RoundButton(symbol: "mic.slash.fill", title: tr("callMute"), on: call.muted, toggle: true,
                            id: "call-mute") {
                    Task { await calls.toggleMute() }
                }
                RoundButton(symbol: "speaker.wave.2.fill", title: tr("callSpeaker"), on: call.speakerOn, toggle: true,
                            id: "call-speaker") {
                    Task { await calls.toggleSpeaker() }
                }
                RoundButton(symbol: "video.fill", title: tr("composerCamera"), on: call.hasCamera && call.cameraOn,
                            toggle: true, id: "call-camera") {
                    Task { await calls.toggleCamera() }
                }
                if call.hasCamera {
                    RoundButton(symbol: "arrow.triangle.2.circlepath.camera.fill", title: tr("callFlip"), id: "call-flip") {
                        Task { await calls.flipCamera() }
                    }
                }
                RoundButton(symbol: "phone.down.fill", title: tr("callEnd"), tint: .red, id: "call-end") {
                    Task { await calls.hangUp() }
                }
            }
        }
        .padding(.bottom, 12)
        .sensoryFeedback(.selection, trigger: call.muted)
    }
}

/// How the call ended; Send call report after a failure, a small Call report after a good call, Close.
struct EndedPanel: View {
    let call: ActiveCall
    @Binding var report: String?
    @Environment(CallManager.self) private var calls

    var body: some View {
        VStack(spacing: 12) {
            if call.reportable {
                Text(tr("callReportHint")).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button(tr("callReportSend")) { openReport() }
                    .buttonStyle(.glassProminent)
                    .accessibilityIdentifier("call-report-send")
            } else if call.hasQualityReport {
                Button(tr("callReportShow")) { openReport() }
                    .buttonStyle(.glass)
                    .accessibilityIdentifier("call-report-show")
            }
            Button(tr("callReportClose")) { calls.dismiss() }
                .buttonStyle(.glass)
                .accessibilityIdentifier("call-close")
        }
        .padding(.bottom, 24)
    }

    private func openReport() {
        calls.keepEnded()
        Task { report = await calls.reportText() }
    }
}

struct CallReportSheet: View {
    let text: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(text).font(.footnote.monospaced()).textSelection(.enabled).padding()
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .navigationTitle(tr("callReportTitle"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    ShareLink(item: text) { Image(systemName: "square.and.arrow.up") }
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button(tr("commonClose")) { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

