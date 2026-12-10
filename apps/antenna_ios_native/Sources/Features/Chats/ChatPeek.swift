// SPDX-License-Identifier: AGPL-3.0-only
// The peek of a long-pressed chat row (lib/ui/home/chat_peek.dart): the context menu's preview shows the chat's last
// messages over the blurred list, as Messages and Signal do. It reads `history` only: nothing is marked read and no
// receipt goes out, so the unread count stays until the chat is opened.

import SwiftUI

struct ChatPeek: View {
    let chat: Chat
    let core: any CoreCalling
    @State private var messages: [Message]?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Avatar(picture: chat.contact.picture, size: 36)
                Text(chat.title).font(.headline).lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            Divider()
            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(messages ?? []) { m in
                        PeekBubble(message: m)
                    }
                }
                .padding(12)
            }
            .defaultScrollAnchor(.bottom)
        }
        .frame(width: 320, height: 420)
        .background(Color(.systemBackground))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-peek")
        .task {
            let reply = try? await core.history(contact: chat.contact.id, agent: chat.agent, limit: 20)
            messages = (reply?.messages ?? [])
                .filter { $0.kind == "text" || $0.kind == "file" }
                .map(AppState.message)
        }
    }
}

private struct PeekBubble: View {
    let message: Message

    var body: some View {
        HStack {
            if message.outgoing { Spacer(minLength: 40) }
            Text(message.kind == "file" ? tr("listPreviewFile", ["name": message.text]) : message.text)
                .font(.subheadline)
                .lineLimit(6)
                .foregroundStyle(message.outgoing ? Color.white : Color.primary)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(message.outgoing ? Color.accentColor : Color(.secondarySystemBackground),
                            in: .rect(cornerRadius: 17))
            if !message.outgoing { Spacer(minLength: 40) }
        }
    }
}
