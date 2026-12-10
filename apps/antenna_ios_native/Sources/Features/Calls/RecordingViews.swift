// SPDX-License-Identifier: AGPL-3.0-only
// What a consented call recording shows (lib/ui/calls/record_widgets.dart): on the call screen Record, the contact's
// question with what would be recorded, "Asking …" with Cancel, the red dot with the time and Stop, and a short note;
// after the call the one choice (send my recording or not); in a chat the recordings with that contact, each with the
// one thing to do now (Decide, Make the video, Share) and the rest in its menu.

import AVKit
import SwiftUI

/// A recording's length as the call screen shows it: m:ss, or h:mm:ss.
func recordClock(_ seconds: Int) -> String {
    let s = max(0, seconds)
    return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
}

/// The call screen's recording line: Record, the question, the ask, the red dot, the note.
struct RecordingBar: View {
    let call: ActiveCall
    @Environment(CallManager.self) private var calls

    var body: some View {
        VStack(spacing: 8) {
            if let r = calls.liveRecording, r.call == call.id {
                state(r)
            } else if calls.canAskRecording {
                record
            }
            if let n = calls.recordings.notice, calls.recordings.noticeCall == call.id {
                Note(text: n.text(name: call.contact)).accessibilityIdentifier("record-note")
            }
        }
    }

    private var record: some View {
        Button {
            Task { await calls.askToRecord() }
        } label: {
            Label(tr("recordStart"), systemImage: "record.circle")
        }
        .buttonStyle(.glass)
        .accessibilityIdentifier("record-start")
    }

    @ViewBuilder private func state(_ r: RecordingInfo) -> some View {
        if r.phase == "declined", calls.canAskRecording {
            record
        } else if r.phase == "asking", !r.byMe, r.answered == nil {
            RecordQuestion(r: r, name: call.contact)
        } else if r.phase == "asking", r.byMe {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(tr("recordAskingName", ["name": call.contact]))
                Button(tr("commonCancel")) { Task { await calls.stopRecording() } }
                    .buttonStyle(.glass)
                    .accessibilityIdentifier("record-cancel")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .glassEffect(.regular, in: Capsule())
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("record-asking")
        } else if r.phase == "asking", r.answered == true {
            Note(text: tr("recordAsking")).accessibilityIdentifier("record-asking")
        } else if r.phase == "recording" {
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                let since = r.startedMs.map { Int((ctx.date.timeIntervalSince1970 * 1000 - Double($0)) / 1000) } ?? 0
                HStack(spacing: 10) {
                    Image(systemName: "circle.fill").foregroundStyle(.red).font(.caption)
                        .accessibilityHidden(true)
                    if let left = calls.recordings.minutesLeft, left < 30 {
                        Text(tr("recordOnLeft", ["minutes": left]))
                    } else {
                        Text(tr("recordOn"))
                    }
                    Text(recordClock(since)).monospacedDigit().foregroundStyle(.secondary)
                    Button(tr("recordStop")) { Task { await calls.stopRecording() } }
                        .buttonStyle(.glass)
                        .accessibilityIdentifier("record-stop")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .glassEffect(.regular, in: Capsule())
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("record-on")
        }
    }
}

/// The contact asks to record: what would be recorded, where, the rule after the call, Allow or Don't allow.
struct RecordQuestion: View {
    let r: RecordingInfo
    let name: String
    @Environment(CallManager.self) private var calls

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(tr("recordAskTitle", ["name": name])).font(.headline)
            Label(tr("recordKindVoice"), systemImage: "mic.fill").accessibilityIdentifier("record-kind-voice")
            if r.video {
                Label(tr("recordKindCamera"), systemImage: "video.fill").accessibilityIdentifier("record-kind-video")
            }
            Text(tr("recordAskHere", ["device": "phone"])).font(.footnote).foregroundStyle(.secondary)
            Text(tr("recordAskAfter")).font(.footnote).foregroundStyle(.secondary)
            HStack {
                Button(tr("recordDeny")) { Task { await calls.answerRecording(allow: false) } }
                    .buttonStyle(.glass)
                    .frame(maxWidth: .infinity)
                    .accessibilityIdentifier("record-deny")
                Button(tr("recordAllow")) { Task { await calls.answerRecording(allow: true) } }
                    .buttonStyle(.glassProminent)
                    .frame(maxWidth: .infinity)
                    .accessibilityIdentifier("record-allow")
            }
        }
        .padding()
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .padding(.horizontal, 16)
    }
}

/// After the call: send this device's recording, or not. Closing it puts the choice aside (the chat keeps Decide).
struct RecordChoiceSheet: View {
    let r: RecordingInfo
    @Environment(CallManager.self) private var calls
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let size = calls.ownRecordingSize(r)
        let days: Int = {
            guard let until = r.untilMs else { return 7 }
            let d = (Double(until) - Date().timeIntervalSince1970 * 1000) / 86_400_000
            return min(7, max(1, Int(d.rounded(.up))))
        }()
        ScrollView {
            VStack(spacing: 16) {
                Image(systemName: r.video ? "video.fill" : "mic.fill")
                    .font(.title)
                    .foregroundStyle(.red)
                    .frame(width: 56, height: 56)
                    .background(.red.opacity(0.12), in: Circle())
                    .accessibilityHidden(true)
                Text(tr("recordChoiceTitle", ["name": calls.name(r.linkId, fallback: r.contact)]))
                    .font(.title3.bold())
                    .multilineTextAlignment(.center)
                Text(tr("recordChoiceYours", ["duration": recordClock(size.seconds),
                                              "size": ByteCountFormatter.string(fromByteCount: size.bytes, countStyle: .file)]))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("record-choice-size")
                VStack(alignment: .leading, spacing: 6) {
                    Label(tr("recordChoiceRule"), systemImage: "person.2").font(.body.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    Text(tr("recordChoiceNoRecall")).font(.footnote).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(tr("recordChoiceDeadline", ["days": days])).font(.footnote).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
                .background(.fill.tertiary, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                Button {
                    Task { await calls.decideRecording(r.call, send: true) }
                } label: {
                    Text(tr("recordSend")).frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .accessibilityIdentifier("record-send")
                Button(role: .destructive) {
                    Task { await calls.decideRecording(r.call, send: false) }
                } label: {
                    Text(tr("recordDontSend")).frame(maxWidth: .infinity)
                }
                .controlSize(.large)
                .accessibilityIdentifier("record-dont-send")
            }
            .padding(24)
        }
        // Tall enough for the whole rule at every text size; it scrolls beyond that
        .presentationDetents([.large])
        // The call's own look, as the call screen that just closed has it (its dark preference can still be in force
        // while this sheet comes up, which left the text light on a light sheet)
        .preferredColorScheme(.dark)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("record-choice")
    }
}

extension View {
    /// The choice after a recorded call, over the app once no call is on screen.
    func recordChoiceSheet(_ calls: CallManager, shown: Bool) -> some View {
        sheet(item: Binding(get: { shown ? calls.recordChoice.map(RecordChoiceItem.init) : nil },
                            set: { if $0 == nil, let r = calls.recordChoice { calls.putRecordChoiceAside(r.call) } })) {
            RecordChoiceSheet(r: $0.r).environment(calls)
        }
    }
}

struct RecordChoiceItem: Identifiable {
    var r: RecordingInfo
    var id: String { r.call }
}

/// The recordings with one contact, for their chat (up to three, newest first).
struct RecordingsStrip: View {
    let linkId: String
    @Environment(CallManager.self) private var calls

    var body: some View {
        let list = Array(calls.recordings.with(linkId).prefix(3))
        if !list.isEmpty {
            VStack(spacing: 0) {
                ForEach(list, id: \.call) { RecordingRow(r: $0) }
            }
        }
    }
}

/// One recording: its mark, the title and where it stands, the one thing to do now, the rest in its menu.
struct RecordingRow: View {
    let r: RecordingInfo
    @Environment(CallManager.self) private var calls
    @State private var playing: URL?

    var body: some View {
        let rec = calls.recordings
        let len = recordClock(calls.ownRecordingSize(r).seconds)
        HStack(spacing: 12) {
            Image(systemName: r.video ? "video.fill" : "mic.fill")
                .frame(width: 40, height: 40)
                .background(.fill.secondary, in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(tr("recordTitle")).font(.body.weight(.semibold)).lineLimit(1)
                Text(line(len)).font(.footnote).foregroundStyle(.secondary).monospacedDigit().lineLimit(2)
                    .accessibilityIdentifier("recording-state")
            }
            Spacer(minLength: 0)
            switch r.phase {
            case "stopped" where r.mine == nil:
                Button(tr("recordChoose")) { calls.bringRecordChoiceBack(r.call) }
                    .accessibilityIdentifier("recording-choose")
            case "sending" where r.complete:
                if let made = rec.composed[r.call] {
                    Button { playing = URL(fileURLWithPath: made) } label: {
                        Image(systemName: "play.fill")
                    }
                    .accessibilityLabel(tr("recordPlay"))
                    .accessibilityIdentifier("recording-play")
                    Button { calls.shareRecordingVideo(r.call) } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .accessibilityLabel(tr("recordShareVideo"))
                    .accessibilityIdentifier("recording-share")
                } else {
                    Button(tr("recordMakeVideo")) { Task { await calls.makeRecordingVideo(r.call) } }
                        .disabled(rec.composing.contains(r.call))
                        .accessibilityIdentifier("recording-make")
                }
            default:
                EmptyView()
            }
            if r.phase == "sending" || r.phase == "discarded" {
                Menu {
                    if r.phase == "sending", r.complete {
                        Button(tr("recordExportTracks"), systemImage: "square.and.arrow.up.on.square") {
                            calls.exportRecordingTracks(r.call)
                        }
                    }
                    Button(tr("recordDelete"), systemImage: "trash", role: .destructive) {
                        Task { await calls.deleteRecording(r.call) }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel(tr("filesMore"))
                .accessibilityIdentifier("recording-more")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .sheet(item: Binding(get: { playing.map(PlayItem.init) }, set: { playing = $0?.url })) {
            VideoPlayer(player: AVPlayer(url: $0.url)).ignoresSafeArea()
        }
    }

    private func line(_ len: String) -> String {
        let rec = calls.recordings
        switch r.phase {
        case "stopped" where r.mine == nil: return len
        case "stopped": return tr("recordWaitingThem", ["name": calls.name(r.linkId, fallback: r.contact)])
        case "sending" where !r.complete: return tr("recordExchanging")
        case "sending":
            if rec.composing.contains(r.call) { return tr("recordMakingVideo") }
            return rec.composeFailed.contains(r.call) ? tr("recordVideoFailed") : len
        case "discarded": return r.reason == "expired" ? tr("recordExpired") : tr("recordDiscarded")
        default: return len
        }
    }

    private struct PlayItem: Identifiable {
        var url: URL
        var id: URL { url }
    }
}
