// SPDX-License-Identifier: AGPL-3.0-only
// A call in the chat, as every messenger shows it (lib/ui/chat/call_line.dart): one centered line with the direction,
// the outcome and the time ("Call, 12 min", "Missed call", "No answer", "Canceled", "Declined"); a tap calls back with
// the same kind. Each side shows its own view of the call from its own history (`CallLog.with(linkId)`): nothing about
// it is sent to the contact. The chat area places it between messages by time.

import SwiftUI

extension CallLogEntry {
    /// The words of the call's line.
    var lineText: String {
        if answered {
            guard let ms = durationMs else { return tr(video ? "callVideo" : "callVoice") }
            let d = ms >= 60000 ? tr("callDurationMin", ["n": ms / 60000]) : tr("callDurationSec", ["n": ms / 1000])
            return tr(video ? "callLineVideo" : "callLineVoice", ["duration": d])
        }
        if !outgoing {
            return reason == "declined" ? tr("callLineDeclined") : tr(video ? "callLineMissedVideo" : "callLineMissed")
        }
        switch reason {
        case "no_answer": return tr("callEndNoAnswer")
        case "declined": return tr("callLineDeclined")
        case "busy": return tr("callEndBusy")
        case "failed", "error", "no_relay", "media_denied", "unsupported": return tr("callEndFailed")
        default: return tr("callLineCanceled")
        }
    }
}

struct CallLine: View {
    let entry: CallLogEntry
    @Environment(CallManager.self) private var calls

    var body: some View {
        let missed = entry.missed && entry.reason != "declined"
        let at = Date(timeIntervalSince1970: Double(entry.atMs) / 1000)
        Button {
            Task { await calls.start(contactID: entry.linkId, video: entry.video) }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: entry.video ? "video" : (missed ? "phone.arrow.down.left" : "phone"))
                Text(entry.lineText)
                Text(at, style: .time).foregroundStyle(.secondary)
            }
            .font(.footnote)
            .foregroundStyle(missed ? Color.red : Color.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .glassEffect(.regular.interactive(), in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!calls.available)
        .frame(maxWidth: .infinity)
        .accessibilityIdentifier("call-line-\(entry.id)")
    }
}
