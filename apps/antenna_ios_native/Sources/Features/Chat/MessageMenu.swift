// SPDX-License-Identifier: AGPL-3.0-only
// The long-press menu of a message, as iMessage and Telegram show it: the chat blurs behind, the bubble lifts in
// place, a row of reactions floats above it and the actions on Liquid Glass below it; the whole group moves up or
// down only as much as it needs to fit the screen. A tap outside closes it.

import SwiftUI

struct MenuState: Identifiable {
    let id = UUID()
    let message: ChatMessage
    let position: GroupPosition
    let showAuthor: Bool
    /// The bubble's frame in global coordinates.
    let frame: CGRect
}

enum MenuAction: Hashable {
    case reply, copy, forward, edit, select, deleteMessage
}

struct MessageMenu: View {
    let state: MenuState
    let canEdit: Bool
    let canReact: Bool
    var onReact: (String) -> Void
    var onAction: (MenuAction) -> Void
    var onDismiss: () -> Void

    static let quickReactions = ["❤️", "👍", "😂", "😮", "😢", "🙏"]
    static let moreReactions = ["🔥", "👏", "🎉", "🤔", "👎", "😍", "🙌", "💯", "😅", "👀", "✅", "🤝"]

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown = false
    @State private var more = false
    @State private var origin: CGPoint = .zero

    private var m: ChatMessage { state.message }

    private var actions: [MenuAction] {
        var a: [MenuAction] = []
        if !m.deleted { a.append(.reply) }
        if m.isText && !m.deleted { a.append(.copy) }
        if !m.deleted && !m.id.hasPrefix("local-") { a.append(.forward) }
        if canEdit { a.append(.edit) }
        a.append(.select)
        a.append(.deleteMessage)
        return a
    }

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let safe = geo.safeAreaInsets
            let bubble = state.frame.offsetBy(dx: -origin.x, dy: -origin.y)
            let menuHeight = CGFloat(actions.count) * 46 + (m.isText && !m.deleted ? 46 : 0)
            let reactHeight: CGFloat = canReact ? 58 : 0
            let topLimit = safe.top + 8, bottomLimit = size.height - safe.bottom - 8
            let shift = Self.shift(top: bubble.minY - reactHeight, bottom: bubble.maxY + 10 + menuHeight,
                                   topLimit: topLimit, bottomLimit: bottomLimit)
            let side: HorizontalAlignment = m.outgoing ? .trailing : .leading
            let x = m.outgoing ? max(12, bubble.maxX - 250) : max(12, bubble.minX)

            ZStack(alignment: .topLeading) {
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .overlay(Color.black.opacity(0.08))
                    .ignoresSafeArea()
                    .opacity(shown ? 1 : 0)
                    .onTapGesture { close() }
                    .accessibilityAddTraits(.isButton)
                    .accessibilityLabel(tr("commonClose"))
                    .accessibilityIdentifier("menu.backdrop")

                BubbleContent(message: m, position: state.position, showAuthor: state.showAuthor)
                    .frame(width: bubble.width, height: bubble.height)
                    .scaleEffect(shown && !reduceMotion ? 1.03 : 1, anchor: m.outgoing ? .trailing : .leading)
                    .shadow(color: .black.opacity(shown ? 0.12 : 0), radius: 12, y: 4)
                    .offset(x: bubble.minX, y: bubble.minY + (shown ? shift : 0))
                    .allowsHitTesting(false)

                if canReact {
                    reactions
                        .fixedSize()
                        .frame(width: max(0, size.width - 24), alignment: Alignment(horizontal: side, vertical: .top))
                        .offset(x: 12, y: bubble.minY + shift - reactHeight)
                        .scaleEffect(shown || reduceMotion ? 1 : 0.6, anchor: m.outgoing ? .bottomTrailing : .bottomLeading)
                        .opacity(shown ? 1 : 0)
                }

                list
                    .frame(width: 250)
                    .offset(x: x, y: bubble.maxY + shift + 10)
                    .scaleEffect(shown || reduceMotion ? 1 : 0.6, anchor: m.outgoing ? .topTrailing : .topLeading)
                    .opacity(shown ? 1 : 0)
            }
        }
        .onGeometryChange(for: CGPoint.self, of: { $0.frame(in: .global).origin }) { origin = $0 }
        .onAppear {
            withAnimation(reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.32, dampingFraction: 0.8)) {
                shown = true
            }
        }
    }

    /// How far to move the bubble so the reactions and the actions both fit between the limits.
    static func shift(top: CGFloat, bottom: CGFloat, topLimit: CGFloat, bottomLimit: CGFloat) -> CGFloat {
        if bottom > bottomLimit { return max(bottomLimit - bottom, topLimit - top) }
        if top < topLimit { return topLimit - top }
        return 0
    }

    private var reactions: some View {
        HStack(spacing: 2) {
            ForEach(more ? Self.moreReactions : Self.quickReactions, id: \.self) { e in
                Button {
                    onReact(e)
                    close()
                } label: {
                    Text(e)
                        .font(.title2)
                        .frame(width: 42, height: 42)
                        .background(m.reactions.first(where: \.mine)?.emoji == e ? Color.accentColor.opacity(0.25) : .clear,
                                    in: .circle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tr("reactionAddLabel", ["emoji": e]))
            }
            if !more {
                Button {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { more = true }
                } label: {
                    Image(systemName: "plus")
                        .font(.title3.weight(.medium))
                        .frame(width: 42, height: 42)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tr("reactionMore"))
            }
        }
        .padding(5)
        .glassEffect(.regular.interactive(), in: .capsule)
        .accessibilityIdentifier("menu.reactions")
    }

    private var list: some View {
        VStack(spacing: 0) {
            ForEach(Array(actions.enumerated()), id: \.element) { i, a in
                if i > 0 { Divider().padding(.leading, 16) }
                row(a)
            }
            if m.isText && !m.deleted {
                Divider().padding(.leading, 16)
                ShareLink(item: m.text) {
                    rowLabel(tr("filesShare"), "square.and.arrow.up", destructive: false)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("menu.share")
            }
        }
        .glassEffect(.regular, in: .rect(cornerRadius: 22))
    }

    private func row(_ a: MenuAction) -> some View {
        let (title, icon, destructive, id): (String, String, Bool, String) = switch a {
        case .reply: (tr("msgActionReply"), "arrowshape.turn.up.left", false, "reply")
        case .copy: (tr("msgActionCopy"), "doc.on.doc", false, "copy")
        case .forward: (tr("msgActionForward"), "arrowshape.turn.up.right", false, "forward")
        case .edit: (tr("msgActionEdit"), "pencil", false, "edit")
        case .select: (tr("msgActionSelect"), "checkmark.circle", false, "select")
        case .deleteMessage: (tr("msgActionDelete"), "trash", true, "delete")
        }
        return Button {
            onAction(a)
        } label: {
            rowLabel(title, icon, destructive: destructive)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("menu.\(id)")
    }

    private func rowLabel(_ title: String, _ icon: String, destructive: Bool) -> some View {
        HStack {
            Text(title)
            Spacer()
            Image(systemName: icon)
        }
        .font(.body)
        .foregroundStyle(destructive ? Color.red : Color.primary)
        .padding(.horizontal, 16)
        .frame(height: 46)
        .contentShape(.rect)
    }

    private func close() {
        withAnimation(reduceMotion ? .easeIn(duration: 0.12) : .spring(response: 0.26, dampingFraction: 0.9)) {
            shown = false
        }
        onDismiss()
    }
}
