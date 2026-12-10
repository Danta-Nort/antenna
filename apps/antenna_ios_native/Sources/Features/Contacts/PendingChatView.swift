// SPDX-License-Identifier: AGPL-3.0-only
// A pending contact's chat (D-190; pending_chat.dart): someone this node is adding who could not be reached yet. The
// first messages can be written at once (`send {contact: <pending id>}`); they wait (`waiting`) or go with the request
// to the name's server (`in_mailbox`) and are delivered once the contact accepts. The bar says Antenna keeps trying,
// and the menu stops trying (`pending_cancel`, the messages written go). Once the contact pairs it is an ordinary chat:
// the `contact_state` event closes this one and the integrator opens the real chat.

import SwiftUI

private struct PendingItem: Decodable, Identifiable {
    var id: String
    var direction: String
    var text: String
    var status: String
    var ts: Int64
}

private struct PendingHistory: Decodable {
    var messages: [PendingItem]
}

struct PendingChatView: View {
    let pendingID: String
    var name: String
    /// The contact paired: its link ID (the integrator opens its chat).
    var onPaired: ((String) -> Void)?

    @Environment(\.core) private var core
    @Environment(\.dismiss) private var dismiss
    @State private var items: [PendingItem] = []
    @State private var draft = ""
    @State private var error: String?
    @State private var askStop = false

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 8) {
                Label(tr("pendingChatLine", ["name": name]), systemImage: "hourglass")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(12)
                    .glassEffect(.regular, in: .rect(cornerRadius: 16))
                    .padding(.vertical, 8)
                ForEach(items) { m in
                    HStack {
                        Spacer(minLength: 48)
                        VStack(alignment: .trailing, spacing: 2) {
                            Text(m.text)
                                .padding(.horizontal, 14).padding(.vertical, 9)
                                .background(Color.accentColor, in: .rect(cornerRadius: 18))
                                .foregroundStyle(.white)
                            Image(systemName: m.status == "in_mailbox" ? "tray.and.arrow.up" : "clock")
                                .font(.caption2).foregroundStyle(.secondary)
                                .accessibilityLabel(m.status == "in_mailbox"
                                    ? tr("pendingRequestSent", ["name": name]) : tr("chatAwaitingReach"))
                        }
                    }
                }
                if let error { Text(error).font(.footnote).foregroundStyle(.red) }
            }
            .padding(.horizontal, 16)
        }
        .defaultScrollAnchor(.bottom)
        .safeAreaInset(edge: .bottom) {
            HStack(spacing: 8) {
                TextField(tr("pendingComposerHint"), text: $draft, axis: .vertical)
                    .lineLimit(1...5)
                    .padding(.horizontal, 14).padding(.vertical, 9)
                    .glassEffect(.regular, in: .rect(cornerRadius: 20))
                    .accessibilityIdentifier("pending-composer")
                Button { Task { await send() } } label: {
                    Image(systemName: "arrow.up").font(.body.weight(.semibold)).frame(width: 36, height: 36)
                }
                .buttonStyle(.glassProminent)
                .buttonBorderShape(.circle)
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityLabel(tr("composerSend"))
                .accessibilityIdentifier("pending-send")
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
        }
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button(tr("pendingStop"), systemImage: "xmark.circle", role: .destructive) { askStop = true }
                        .accessibilityIdentifier("pending-stop")
                } label: {
                    Image(systemName: "ellipsis")
                }
                .accessibilityLabel(tr("chatMenuTooltip"))
                .accessibilityIdentifier("pending-menu")
            }
        }
        .confirmationDialog(tr("pendingStopTitle", ["name": name]), isPresented: $askStop, titleVisibility: .visible) {
            Button(tr("pendingStop"), role: .destructive) { Task { await stop() } }
                .accessibilityIdentifier("pending-stop-confirm")
        } message: {
            Text(tr("pendingStopBody"))
        }
        .task { await load() }
        .task {
            for await line in core.events() where line.kind == "contact_state" {
                if line.body["contact"]?.string == name, let link = line.body["link_id"]?.string,
                   line.body["state"]?.string != "pending"
                {
                    onPaired?(link)
                }
                await load()
            }
        }
    }

    private func load() async {
        if let h = try? await core.call("history", ["contact": .string(pendingID)], as: PendingHistory.self) {
            items = h.messages.filter { $0.direction == "out" }
        }
    }

    private func send() async {
        let t = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        draft = ""
        do {
            _ = try await core.call("send", ["contact": .string(pendingID), "text": .string(t), "wait_ms": 0])
            error = nil
        } catch {
            self.error = contactsErrorText(error)
            draft = t
        }
        await load()
    }

    private func stop() async {
        do {
            try await core.pendingCancel(pendingID)
            dismiss()
        } catch {
            self.error = contactsErrorText(error)
        }
    }
}
