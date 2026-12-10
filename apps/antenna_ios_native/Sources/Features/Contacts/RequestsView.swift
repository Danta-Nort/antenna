// SPDX-License-Identifier: AGPL-3.0-only
// Message requests (D-171, CONTACTS §6; requests.dart), as Signal's: people who found this node's `@name` or used a
// link it shared can write at once, and their first messages wait here instead of in the chats. A list with swipe
// actions (Block and Decline trailing, Accept leading), and one page per request with only what helps decide: the
// name they gave ("Not your contact Mom" when it is a contact's name), their `@name` only when it was proven, how they
// came, the waiting messages only after a tap (a stranger's text is not shown unasked), and Accept (level 2 on a phone,
// D-25; the level changes later on the contact page) / Decline / Block. Decline and Block tell the sender nothing, and
// the page says so. The list follows the `contact_request` events. [groupID]: only the requests through that group's
// link ("Requests to join").

import SwiftUI

@MainActor
@Observable
final class RequestsModel {
    private(set) var requests: [PeerRequest] = []
    private(set) var held = 0
    private(set) var loaded = false
    var error: String?

    func load(_ core: any CoreCalling) async {
        do {
            let r = try await core.requestsList()
            requests = r.requests.filter { !answered.contains($0.id) }.sorted { $0.createdMs > $1.createdMs }
            held = r.held ?? 0
            error = nil
        } catch {
            self.error = contactsErrorText(error)
        }
        loaded = true
    }

    func follow(_ core: any CoreCalling) async {
        for await line in core.events() where line.kind == "contact_request" || line.kind == "lagged" {
            await load(core)
        }
    }

    /// Requests answered on this screen: a list read again while the core is still finishing the answer (or a reply
    /// from before it) never brings one back.
    private var answered: Set<String> = []

    /// The list once, when the screen first shows (coming back from a request does not read it again).
    func loadOnce(_ core: any CoreCalling) async {
        if !loaded { await load(core) }
    }

    func dropped(_ id: String, reply: PeerRequestsReply?) {
        answered.insert(id)
        if let reply {
            requests = reply.requests.filter { $0.id != id }.sorted { $0.createdMs > $1.createdMs }
            held = reply.held ?? 0
        } else {
            requests.removeAll { $0.id == id }
        }
    }

    func accepted(_ id: String) {
        answered.insert(id)
        requests.removeAll { $0.id == id }
    }
}

struct RequestsView: View {
    var groupID: String?
    /// After Accept: opens the new contact's chat (its link ID); the integrator wires it.
    var onOpenChat: ((String) -> Void)?

    @Environment(\.core) private var core
    @State private var model = RequestsModel()
    @State private var ask: OwnerAsk?
    @State private var confirm: DropAsk?
    @State private var success = 0
    @State private var toast: String?

    private var list: [PeerRequest] {
        model.requests.filter { groupID == nil || $0.group?.groupId == groupID }
    }

    var body: some View {
        List {
            if !list.isEmpty {
                Section {
                    ForEach(list) { r in
                        NavigationLink(value: r) { RequestRow(r: r) }
                            .accessibilityIdentifier("request-\(r.id)")
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(tr("requestBlock"), role: .destructive) { confirm = DropAsk(r: r, block: true) }
                                    .tint(.red)
                                Button(tr("requestDecline")) { confirm = DropAsk(r: r, block: false) }
                                    .tint(.gray)
                            }
                            .swipeActions(edge: .leading) {
                                Button(tr("requestAccept")) { accept(r) }.tint(.accentColor)
                            }
                    }
                } footer: {
                    if groupID == nil && model.held > 0 {
                        Text(tr("requestsHeld", ["count": model.held])).accessibilityIdentifier("requests-held")
                    }
                }
            }
        }
        .overlay {
            if model.loaded && list.isEmpty {
                ContentUnavailableView(tr("requestsNone"), systemImage: "tray",
                                       description: groupID == nil && model.held > 0
                                           ? Text(tr("requestsHeld", ["count": model.held])) : nil)
                    .accessibilityIdentifier("requests-empty")
            }
        }
        .safeAreaInset(edge: .top) {
            if !list.isEmpty {
                Text(tr("requestsExplain"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.top, 4)
            }
        }
        .navigationTitle(groupID == nil ? tr("requestsTitle") : tr("groupJoinRequests"))
        .navigationDestination(for: PeerRequest.self) { r in
            RequestPage(id: r.id, model: model, onOpenChat: onOpenChat)
        }
        .refreshable { await model.load(core) }
        .task { await model.loadOnce(core) }
        .task { await model.follow(core) }
        .ownerPrompt($ask, error: $model.error)
        .confirmationDialog(confirm.map { $0.block ? tr("requestBlockTitle", ["name": $0.r.shownName])
                                                 : tr("requestDeclineTitle", ["name": $0.r.shownName]) } ?? "",
                            isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }),
                            titleVisibility: .visible, presenting: confirm)
        { c in
            Button(c.block ? tr("requestBlock") : tr("requestDecline"), role: .destructive) {
                Task { await drop(c.r, block: c.block) }
            }
            .accessibilityIdentifier(c.block ? "request-block-ok" : "request-decline-ok")
        } message: { c in
            Text(c.block ? tr("requestBlockBody") : tr("requestDeclineBody"))
        }
        .sensoryFeedback(.success, trigger: success)
        .overlay(alignment: .bottom) { ContactsToast(text: $toast) }
    }

    private func accept(_ r: PeerRequest) {
        ask = OwnerAsk(action: tr("requestAcceptAction", ["name": r.shownName])) { pw in
            do {
                let linked = try await core.requestAccept(r.id, trust: 2, password: pw)
                model.accepted(r.id)
                success += 1
                onOpenChat?(linked.linkId)
                return nil
            } catch {
                return contactsErrorText(error)
            }
        }
    }

    private func drop(_ r: PeerRequest, block: Bool) async {
        do {
            let reply = block ? try await core.requestBlock(r.id) : try await core.requestDecline(r.id)
            model.dropped(r.id, reply: reply)
        } catch {
            model.error = contactsErrorText(error)
            toast = model.error
        }
    }
}

/// Decline or Block, asked first.
struct DropAsk: Identifiable {
    let r: PeerRequest
    let block: Bool
    var id: String { r.id + (block ? "-block" : "-decline") }
}

private struct RequestRow: View {
    let r: PeerRequest

    var body: some View {
        HStack(spacing: 12) {
            Avatar(picture: .contactsPicture(drawn: nil, name: r.shownName), size: 44)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(r.shownName).font(.body.weight(.semibold)).lineLimit(1).layoutPriority(1)
                    Spacer(minLength: 4)
                    Text(Date(timeIntervalSince1970: Double(r.createdMs) / 1000),
                         format: .relative(presentation: .numeric, unitsStyle: .abbreviated))
                        .font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                }
                if r.nameLikeContact == true { NotYourContactLine(name: r.shownName) }
                Text(([r.username.map { "@\($0)" }, r.howLine, tr("requestMessageCount", ["count": r.messages])]
                    .compactMap { $0 }).joined(separator: " · "))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

/// "Not your contact Mom": the sender took the name of one of the owner's contacts (the core compares).
struct NotYourContactLine: View {
    let name: String

    var body: some View {
        Label(tr("requestNotYourContact", ["name": name]), systemImage: "exclamationmark.circle")
            .font(.footnote)
            .foregroundStyle(.red)
            .lineLimit(2)
    }
}

/// One request: who, how, the messages after a tap, and the three answers.
struct RequestPage: View {
    let id: String
    let model: RequestsModel
    var onOpenChat: ((String) -> Void)?

    @Environment(\.core) private var core
    @Environment(\.dismiss) private var dismiss
    @State private var messages: [PeerRequestMessage]?
    @State private var busy = false
    @State private var error: String?
    @State private var ask: OwnerAsk?
    @State private var confirm: DropAsk?
    @State private var kept: PeerRequest?
    @State private var success = 0

    var body: some View {
        let r = model.requests.first { $0.id == id } ?? kept
        Group {
            if let r {
                page(r)
            } else {
                ProgressView()
            }
        }
        .onAppear { if kept == nil { kept = model.requests.first { $0.id == id } } }
        .navigationTitle(tr("requestTitle"))
        .navigationBarTitleDisplayMode(.inline)
        .ownerPrompt($ask, error: $error)
        .confirmationDialog(confirm.map { $0.block ? tr("requestBlockTitle", ["name": $0.r.shownName])
                                                 : tr("requestDeclineTitle", ["name": $0.r.shownName]) } ?? "",
                            isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }),
                            titleVisibility: .visible, presenting: confirm)
        { c in
            Button(c.block ? tr("requestBlock") : tr("requestDecline"), role: .destructive) {
                Task { await drop(c.r, block: c.block) }
            }
            .accessibilityIdentifier(c.block ? "request-block-ok" : "request-decline-ok")
        } message: { c in
            Text(c.block ? tr("requestBlockBody") : tr("requestDeclineBody"))
        }
        .sensoryFeedback(.success, trigger: success)
    }

    private func page(_ r: PeerRequest) -> some View {
        List {
            Section {
                VStack(spacing: 8) {
                    Avatar(picture: .contactsPicture(drawn: nil, name: r.shownName), size: 88)
                    Text(r.shownName)
                        .font(.title2.weight(.bold))
                        .multilineTextAlignment(.center)
                        .accessibilityIdentifier("request-name")
                    if r.nameLikeContact == true { NotYourContactLine(name: r.shownName) }
                    if let u = r.username {
                        Text("@\(u)").foregroundStyle(.secondary).accessibilityIdentifier("request-username")
                    }
                    ContactVerifiedMark(verified: r.via == "qr", scanned: r.via == "qr")
                    Text(r.whoLine)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.top, 4)
                }
                .frame(maxWidth: .infinity)
                .listRowBackground(Color.clear)
            }

            Section {
                if let messages {
                    ForEach(messages) { m in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(m.text)
                            if m.tsMs > 0 {
                                Text(Date(timeIntervalSince1970: Double(m.tsMs) / 1000),
                                     format: .dateTime.hour().minute())
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityIdentifier("request-message")
                    }
                } else {
                    Button {
                        Task { await show() }
                    } label: {
                        Label(r.messages == 0 ? tr("requestNoMessages")
                                              : tr("requestShowMessages", ["count": r.messages]),
                              systemImage: "eye")
                    }
                    .disabled(busy || r.messages == 0)
                    .accessibilityIdentifier("request-show-messages")
                }
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    if let error { Text(error).foregroundStyle(.red).accessibilityIdentifier("request-error") }
                    Text(tr("requestSilent"))
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            HStack(spacing: 10) {
                Button(tr("requestBlock"), role: .destructive) { confirm = DropAsk(r: r, block: true) }
                    .buttonStyle(.glass)
                    .accessibilityIdentifier("request-block")
                Button(tr("requestDecline")) { confirm = DropAsk(r: r, block: false) }
                    .buttonStyle(.glass)
                    .accessibilityIdentifier("request-decline")
                Button(tr("requestAccept")) { accept(r) }
                    .buttonStyle(.glassProminent)
                    .accessibilityIdentifier("request-accept")
            }
            .controlSize(.large)
            .disabled(busy)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
    }

    private func show() async {
        busy = true
        defer { busy = false }
        do { messages = try await core.requestOpen(id) } catch { self.error = contactsErrorText(error) }
    }

    private func accept(_ r: PeerRequest) {
        ask = OwnerAsk(action: tr("requestAcceptAction", ["name": r.shownName])) { pw in
            busy = true
            defer { busy = false }
            do {
                let linked = try await core.requestAccept(r.id, trust: 2, password: pw)
                model.accepted(r.id)
                success += 1
                onOpenChat?(linked.linkId)
                dismiss()
                return nil
            } catch {
                return contactsErrorText(error)
            }
        }
    }

    private func drop(_ r: PeerRequest, block: Bool) async {
        busy = true
        defer { busy = false }
        do {
            let reply = block ? try await core.requestBlock(r.id) : try await core.requestDecline(r.id)
            model.dropped(r.id, reply: reply)
            dismiss()
        } catch {
            self.error = contactsErrorText(error)
        }
    }
}

/// The quiet entry at the top of the chats list ("Message requests · 2"); nothing when no request waits. The chats
/// area puts it in its list and pushes `RequestsView` on a tap.
struct RequestsEntryRow: View {
    @Environment(\.core) private var core
    @State private var model = RequestsModel()

    var body: some View {
        Group {
            if !model.requests.isEmpty {
                Label {
                    Text(tr("requestsEntry", ["count": model.requests.count]))
                } icon: {
                    Image(systemName: "bubble.left.and.exclamationmark.bubble.right")
                }
                .accessibilityIdentifier("requests-entry")
            }
        }
        .task { await model.load(core) }
        .task { await model.follow(core) }
    }
}
