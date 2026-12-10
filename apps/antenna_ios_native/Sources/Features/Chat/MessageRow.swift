// SPDX-License-Identifier: AGPL-3.0-only
// One message in the list: the bubble on its side, its reactions, a failed or queued line under it, and its
// gestures: a long press opens the menu, a swipe right replies (a tick at the threshold), a swipe left pulls the
// whole list aside to show every message's time. Rows are `Equatable`, so a change elsewhere in the chat does not
// redraw them.

import SwiftUI

/// The bubble's last known frame on screen; a plain box, so writing it while the list scrolls redraws nothing.
final class FrameBox {
    var rect: CGRect = .zero
}

/// What a row can ask of the screen. A plain object in the environment: changing it never redraws rows.
final class ChatActions: @unchecked Sendable {
    var openMenu: @MainActor (ChatMessage, GroupPosition, Bool, CGRect) -> Void = { _, _, _, _ in }
    var reply: @MainActor (ChatMessage) -> Void = { _ in }
    var react: @MainActor (ChatMessage, String) -> Void = { _, _ in }
    var retry: @MainActor (ChatMessage) -> Void = { _ in }
    var jump: @MainActor (String) -> Void = { _ in }

    /// The default when no conversation provides its own (previews of a lone row).
    static let inert = ChatActions()
}

extension EnvironmentValues {
    @Entry var chatActions: ChatActions = .inert
    @Entry var bubbleMaxWidth: CGFloat = 300
}

struct MessageRow: View, Equatable {
    let message: ChatMessage
    let position: GroupPosition
    let showAuthor: Bool
    /// Hidden while the menu shows its copy, or while it dissolves.
    let hidden: Bool

    nonisolated static func == (a: MessageRow, b: MessageRow) -> Bool {
        a.message == b.message && a.position == b.position && a.showAuthor == b.showAuthor && a.hidden == b.hidden
    }

    @Environment(\.chatActions) private var actions
    @Environment(\.bubbleMaxWidth) private var maxWidth
    @Environment(TimeReveal.self) private var reveal
    @State private var box = FrameBox()
    @State private var dx: CGFloat = 0
    @State private var armed = false
    @State private var expanded = false

    private static let replyThreshold: CGFloat = 56
    private var out: Bool { message.outgoing }

    /// In a group, another member's messages carry their picture beside the last bubble of each run.
    private var groupAuthor: Bool { !out && message.authorID != nil }

    var body: some View {
        if groupAuthor {
            HStack(alignment: .bottom, spacing: 6) {
                Group {
                    if position.last {
                        AuthorPicture(linkId: message.authorLink, name: message.authorName ?? "")
                    } else {
                        Color.clear.frame(width: 28, height: 1)
                    }
                }
                .padding(.bottom, message.reactions.isEmpty ? 0 : 22)
                row
            }
        } else {
            row
        }
    }

    private var row: some View {
        VStack(alignment: out ? .trailing : .leading, spacing: 0) {
            BubbleContent(message: message, position: position, showAuthor: showAuthor, expanded: expanded,
                          onReadMore: { withAnimation(.spring(response: 0.35, dampingFraction: 0.9)) { expanded = true } },
                          onQuote: { actions.jump($0) })
                .frame(maxWidth: maxWidth, alignment: out ? .trailing : .leading)
                .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { box.rect = $0 }
                .contentShape(.rect)
                .onLongPressGesture(minimumDuration: 0.3) {
                    actions.openMenu(message, position, showAuthor, box.rect)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("bubble.\(message.id)")
                .accessibilityAction(named: tr("msgActionReply")) { actions.reply(message) }
                .accessibilityAction(named: tr("chatMenuTooltip")) {
                    actions.openMenu(message, position, showAuthor, box.rect)
                }
            if !message.reactions.isEmpty {
                ReactionPills(reactions: message.reactions, outgoing: out) { actions.react(message, $0) }
                    .offset(y: -4)
                    .padding(.bottom, -4)
            }
            if message.delivery == .failed {
                Button { actions.retry(message) } label: {
                    Label("\(tr("bubbleRejectedByContact")) · \(tr("bubbleRetry"))", systemImage: "exclamationmark.circle")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                .buttonStyle(.plain)
                .padding(.top, 3)
                .padding(.trailing, 8)
            } else if out && position.last && (message.delivery == .queued || message.delivery == .waiting) {
                Text(message.delivery == .queued ? tr("deliveryQueued") : tr("deliveryWaiting"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
                    .padding(.top, 3)
                    .padding(.trailing, 8)
                    .frame(maxWidth: maxWidth, alignment: .trailing)
            }
            if let agent = message.viaAgent, position.last, !out {
                Label(agent, systemImage: "sparkles")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 14)
                    .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity, alignment: out ? .trailing : .leading)
        .opacity(hidden ? 0 : 1)
        .offset(x: dx)
        .background(alignment: .leading) {
            Image(systemName: "arrowshape.turn.up.left.circle.fill")
                .font(.title2)
                .foregroundStyle(.secondary)
                .opacity(Double(min(1, dx / Self.replyThreshold)))
                .scaleEffect(armed ? 1.15 : 0.85)
                .offset(x: dx - 34)
        }
        .overlay(alignment: .trailing) {
            // In a strip of the reveal's width just past the screen's edge (the list's 8-pt margin): a wide time
            // ("10:00 PM") no longer peeks in at the edge before the pull (run 18, group screenshot).
            Text(message.at.formatted(date: .omitted, time: .shortened))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(width: TimeReveal.width - 6, alignment: .leading)
                .offset(x: TimeReveal.width + 8)
                .accessibilityHidden(true)
        }
        .padding(.top, position.first ? 6 : 1.5)
        .gesture(SidewaysPan(onChange: pan, onEnd: endPan))
        .sensoryFeedback(.impact(weight: .light), trigger: armed) { _, now in now }
    }

    private func pan(_ t: CGFloat) {
        if t > 0 {
            // Rubber band past the threshold.
            dx = t < Self.replyThreshold ? t : Self.replyThreshold + (t - Self.replyThreshold) * 0.3
            let now = dx >= Self.replyThreshold
            if now != armed { withAnimation(.spring(response: 0.2, dampingFraction: 0.6)) { armed = now } }
            if reveal.offset != 0 { reveal.offset = 0 }
        } else {
            dx = 0
            reveal.offset = min(-t, TimeReveal.width + (-t - TimeReveal.width) * 0.2)
        }
    }

    private func endPan(_ t: CGFloat, _ v: CGFloat) {
        if armed { actions.reply(message) }
        withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
            dx = 0
            armed = false
            reveal.offset = 0
        }
    }
}
