// SPDX-License-Identifier: AGPL-3.0-only
// The group call screen (lib/ui/groups/group_call_screen.dart): up to four tiles (this device and the others in the
// call, each its video or its name), the 1:1 call's controls row, and why the call ended. The ring of a member's start
// (`GroupCallRing`) and the chat's bar (`GroupCallBar`) are here too.

import SwiftUI
import UIKit

/// The group call media's pictures, by SFU identity.
@MainActor
protocol GroupCallVideoViews: AnyObject {
    var localVideoView: UIView? { get }
    func videoView(for identity: String) -> UIView?
}

struct GroupCallScreen: View {
    let session: GroupCallSession
    @Environment(CallManager.self) private var calls

    private var name: String { calls.group.groupNames[session.groupId] ?? "" }

    var body: some View {
        VStack(spacing: 12) {
            Text(name).font(.title2.weight(.semibold)).lineLimit(1)
            Text(status).font(.headline).foregroundStyle(.secondary)
                .accessibilityIdentifier("group-call-status")
            tiles
            Spacer(minLength: 0)
            if session.stage == .ended {
                Button(tr("callReportClose")) { calls.group.dismiss() }
                    .buttonStyle(.glass)
                    .accessibilityIdentifier("group-call-close")
            } else {
                controls
            }
        }
        .padding(16)
        .foregroundStyle(.white)
        .background(LinearGradient(colors: [Color(white: 0.16), Color(white: 0.04)], startPoint: .top,
                                   endPoint: .bottom).ignoresSafeArea())
        .preferredColorScheme(.dark)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("group-call-screen")
    }

    private var status: String {
        switch session.stage {
        case .connecting: return tr("callConnecting")
        case .live: return session.others.isEmpty ? tr("groupCallWaiting") : tr("groupCallRunning")
        case .ended:
            switch session.end {
            case .noServer?: return tr("groupCallEndNoServer")
            case .full?: return tr("groupCallEndFull")
            case .notSecured?: return tr("groupCallEndNotSecured")
            case .failed?: return tr("groupCallEndFailed")
            default: return tr("callEnded")
            }
        }
    }

    private var tiles: some View {
        let people = session.info.participants
        let cols = [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]
        let views = session.media as? GroupCallVideoViews
        return LazyVGrid(columns: cols, spacing: 8) {
            ForEach(people, id: \.sid) { p in
                let label = p.you ? tr("callQualityYou") : (p.contact ?? String(p.memberId.prefix(8)))
                ZStack(alignment: .bottomLeading) {
                    RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Color(white: 0.2))
                    if p.you, session.cameraOn, let v = views?.localVideoView {
                        CallVideo(view: v, mirrored: true)
                    } else if !p.you, session.remote[p.sid] == true, let v = views?.videoView(for: p.sid) {
                        CallVideo(view: v)
                    } else {
                        CallPicture(linkId: p.linkId ?? "", name: label, size: 64)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    Text(label).font(.caption.weight(.semibold)).padding(8)
                }
                .aspectRatio(3 / 4, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            }
        }
    }

    private var controls: some View {
        GlassEffectContainer(spacing: 12) {
            HStack(spacing: 12) {
                RoundButton(symbol: "mic.slash.fill", title: tr("callMute"), on: session.muted, toggle: true,
                            id: "group-call-mute") { Task { await calls.group.toggleMute() } }
                RoundButton(symbol: "speaker.wave.2.fill", title: tr("callSpeaker"), on: session.speakerOn, toggle: true,
                            id: "group-call-speaker") { Task { await calls.group.toggleSpeaker() } }
                RoundButton(symbol: "video.fill", title: tr("composerCamera"), on: session.cameraOn, toggle: true,
                            id: "group-call-camera") { Task { await calls.group.toggleCamera() } }
                if session.cameraOn {
                    RoundButton(symbol: "arrow.triangle.2.circlepath.camera.fill", title: tr("callFlip"),
                                id: "group-call-flip") { Task { await calls.group.flipCamera() } }
                }
                RoundButton(symbol: "phone.down.fill", title: tr("callEnd"), tint: .red, id: "group-call-end") {
                    Task { await calls.group.leave() }
                }
            }
        }
    }
}

/// A member started a call of the group: Join or not now (the ring stops on this device only).
struct GroupCallRing: View {
    let call: GroupCallView
    @Environment(CallManager.self) private var calls

    var body: some View {
        let starter = call.participants.first { $0.memberId == call.startedBy }?.contact ?? ""
        VStack(spacing: 12) {
            Text(tr("groupCallRinging", ["name": starter])).font(.headline).multilineTextAlignment(.center)
            HStack(spacing: 48) {
                RoundButton(symbol: "phone.down.fill", title: tr("callDecline"), tint: .red, id: "group-ring-decline") {
                    calls.group.decline()
                }
                RoundButton(symbol: "phone.fill", title: tr("commonJoin"), tint: .green, id: "group-ring-join") {
                    Task { await calls.group.join(call.groupId, callId: call.callId, video: call.video) }
                }
            }
        }
        .padding(24)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 32, style: .continuous))
    }
}

/// The bar in a group chat while its call runs: Join.
struct GroupCallBar: View {
    let groupId: String
    @Environment(CallManager.self) private var calls

    var body: some View {
        if calls.group.available, let c = calls.group.running[groupId], !calls.group.inCall {
            Button {
                Task { await calls.group.join(groupId, callId: c.callId) }
            } label: {
                HStack {
                    Image(systemName: c.video ? "video.fill" : "phone.fill")
                    Text(tr("groupCallRunning"))
                    Spacer()
                    Text(tr("commonJoin")).bold()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.tint(.green).interactive(), in: Capsule())
            .accessibilityIdentifier("group-call-bar")
        }
    }
}
