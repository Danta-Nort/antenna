// SPDX-License-Identifier: AGPL-3.0-only
// What an agent (or any contact) is doing right now, from the event stream: "typing…" (D-231, `typing` events; off by
// itself after 15 s like the Flutter app's own timer, so a lost event cannot leave it on) and live replies while they are
// written (D-232, `message_stream` events: a bubble per stream until the final message arrives; a gap or a length mismatch
// reloads `streams`). `AgentStatusLine(contactID:)` is the one-line status for a header or a list row; the chat's own
// bubble reads `streams(of:)`.

import Foundation
import SwiftUI

enum AgentStreamState: Sendable { case streaming, interrupted, awaitingMessage }

struct AgentStream: Identifiable, Hashable, Sendable {
    var streamID: String
    var linkID: String
    var outgoing: Bool
    var startedAt: Date
    var viaAgent: String?
    var text = ""
    var seq: Int64 = -1
    var activity: String?
    var live = true
    var state: AgentStreamState = .streaming
    var reason: String?
    var messageID: String?
    var endedInterrupted = false

    var id: String { streamID }
    /// The sender's check held it: the owner's approval is needed before the final message goes.
    var awaitingApproval: Bool { outgoing && state == .interrupted && reason == "cut" }
    var byteLength: Int { text.utf8.count }
}

/// The `message_stream` event, as much of it as the bubbles need.
private struct StreamEvent: Decodable {
    var linkId: String
    var streamId: String
    var direction: String
    var state: String
    var seq: Int64
    var delta: String?
    var textLen: Int
    var activity: String?
    var live: Bool
    var messageId: String?
    var end: String?
    var reason: String?
    var text: String?
    var viaAgent: String?
}

private struct TypingEvent: Decodable {
    var linkId: String
    var on: Bool
}

let agentTypingOffAfter: Duration = .seconds(15)

@MainActor @Observable
final class AgentLive {
    private(set) var streamsByID: [String: AgentStream] = [:]
    private var typing: [String: Task<Void, Never>] = [:]
    private(set) var typingNow: Set<String> = []
    private(set) var interruptedFinals: Set<String> = []

    private let core: any CoreCalling
    private var listener: Task<Void, Never>?
    private var resyncing = false
    /// Whether the history already holds a message (the chat's model answers); a final message with one is dropped.
    var hasMessage: (_ linkID: String, _ messageID: String) -> Bool = { _, _ in false }

    init(core: any CoreCalling) {
        self.core = core
    }

    func start() {
        guard listener == nil else { return }
        let stream = core.events()
        listener = Task { [weak self] in
            for await line in stream {
                guard let self else { return }
                switch line.kind {
                case "typing":
                    if let t = try? line.decode(TypingEvent.self) { self.onTyping(linkID: t.linkId, on: t.on) }
                case "message_stream":
                    if let e = try? line.decode(StreamEvent.self) { self.onStream(e) }
                case "message":
                    // A contact's message arrived: its typing is over, and so is the bubble that became it.
                    if let link = line.body["link_id"]?.string { self.messageArrived(linkID: link) }
                    if let id = line.body["message"]?["id"]?.string { self.messageArrived(messageID: id) }
                default: break
                }
            }
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    // MARK: Typing

    func isTyping(_ linkID: String) -> Bool { typingNow.contains(linkID) }

    func onTyping(linkID: String, on: Bool, off: Duration = agentTypingOffAfter) {
        guard !linkID.isEmpty else { return }
        typing[linkID]?.cancel()
        typing[linkID] = nil
        if on {
            typingNow.insert(linkID)
            typing[linkID] = Task { [weak self] in
                try? await Task.sleep(for: off)
                if !Task.isCancelled { self?.typingNow.remove(linkID) }
            }
        } else {
            typingNow.remove(linkID)
        }
    }

    func messageArrived(linkID: String) {
        typing[linkID]?.cancel()
        typing[linkID] = nil
        typingNow.remove(linkID)
    }

    // MARK: Streams

    func streams(of linkID: String) -> [AgentStream] {
        streamsByID.values.filter { $0.linkID == linkID }.sorted { $0.startedAt < $1.startedAt }
    }

    func messageArrived(messageID: String) {
        for s in streamsByID.values where s.messageID == messageID { streamsByID[s.streamID] = nil }
    }

    fileprivate func onStream(_ e: StreamEvent) {
        var s = streamsByID[e.streamId]
        if s == nil {
            if e.state == "final" {
                if e.end == "interrupted", let id = e.messageId { interruptedFinals.insert(id) }
                return
            }
            s = AgentStream(streamID: e.streamId, linkID: e.linkId, outgoing: e.direction == "out", startedAt: Date())
        }
        guard var s else { return }
        if let v = e.viaAgent { s.viaAgent = v }
        let gap = s.seq >= 0 && e.seq != s.seq + 1
        s.seq = e.seq
        s.live = e.live
        switch e.state {
        case "streaming":
            s.state = .streaming
            s.reason = nil
            s.activity = e.activity
            if gap {
                Task { await resync() }
            } else {
                s.text += e.delta ?? ""
                if s.byteLength != e.textLen { Task { await resync() } }
            }
        case "interrupted" where e.direction == "in" && e.reason == "cancelled":
            streamsByID[s.streamID] = nil
            return
        case "interrupted":
            s.state = .interrupted
            s.reason = e.reason
            s.activity = nil
            if let t = e.text { s.text = t }
            if e.reason == "blocked" { s.text = "" }
        case "final":
            s.messageID = e.messageId
            s.endedInterrupted = e.end == "interrupted"
            s.activity = nil
            if s.endedInterrupted, let id = e.messageId { interruptedFinals.insert(id) }
            if let id = e.messageId, hasMessage(s.linkID, id) {
                streamsByID[s.streamID] = nil
                return
            }
            s.state = .awaitingMessage
        default: break
        }
        streamsByID[s.streamID] = s
    }

    /// The whole text of every stream in progress, from `streams` (after a gap or a reconnect).
    func resync() async {
        guard !resyncing else { return }
        resyncing = true
        defer { resyncing = false }
        guard let ok = try? await core.call("streams", [:]), case .array(let list)? = ok["streams"] else { return }
        var live: [String: AgentStream] = [:]
        for v in list {
            guard let id = v["stream_id"]?.string, let link = v["link_id"]?.string else { continue }
            var s = streamsByID[id] ?? AgentStream(streamID: id, linkID: link, outgoing: v["direction"]?.string == "out", startedAt: Date())
            s.text = v["text"]?.string ?? s.text
            s.activity = v["activity"]?.string
            if case .int(let n)? = v["seq"] { s.seq = n }
            s.viaAgent = v["via_agent"]?.string ?? s.viaAgent
            live[id] = s
        }
        // Streams that ended while the event was lost keep only their final state
        for (id, s) in streamsByID where live[id] == nil && s.state != .streaming { live[id] = s }
        streamsByID = live
    }

    // MARK: Status

    /// The agent's activity ("tool:Read") while a reply is being written, or nil.
    func activity(of linkID: String) -> String? {
        streams(of: linkID).last(where: { !$0.outgoing && $0.state == .streaming })?.activity
    }

    func writing(_ linkID: String) -> Bool {
        streams(of: linkID).contains { !$0.outgoing && $0.state == .streaming }
    }

    /// The one-line status for `linkID`: "typing…", "using Read…", or nil when there is nothing to say.
    func statusText(_ linkID: String) -> String? {
        if let a = activity(of: linkID) { return activityLabel(a) }
        if isTyping(linkID) || writing(linkID) { return tr("chatTyping") }
        return nil
    }
}

func activityLabel(_ activity: String) -> String {
    activity.hasPrefix("tool:") ? tr("streamActivityTool", ["tool": String(activity.dropFirst(5))]) : activity
}

/// The small reusable status line: what the contact is doing now, in the accent colour; nothing when idle, so a header can
/// show its own line ("online") instead.
struct AgentStatusLine: View {
    let contactID: String
    @Environment(AgentLive.self) private var live

    var body: some View {
        if let text = live.statusText(contactID) {
            Text(text)
                .font(.footnote)
                .foregroundStyle(Color.accentColor)
                .lineLimit(1)
                .accessibilityIdentifier("agent-status-\(contactID)")
                .transition(.opacity)
        }
    }
}
