// SPDX-License-Identifier: AGPL-3.0-only
// Who has my message in a group (D-191) and who read it (D-198) (group_delivery.dart), as Messages' and WhatsApp's
// "Message info": the line under one of my own messages ("Read by 2 of 4", "Delivered 3 of 4", "Delivered to
// everyone", "Sent"), and the page a tap on it opens, one row per member it went to: read and when, delivered and
// when, sent through the admin (a member this phone has no link with: the admin passes it on), or not delivered yet.
// The core keeps the marks (`group_message_status`); the page reads them again on each `group` delivery event.

import SwiftUI

/// The delivery line under one of my own group messages (the chat area shows it; a tap opens `GroupDeliveryView`).
enum GroupDeliveryLine {
    static func text(deliveredTo: Int, recipients: Int, readBy: Int) -> String {
        if recipients > 0 && readBy >= recipients { return tr("groupReadAll") }
        if readBy > 0 { return tr("groupReadOf", ["count": readBy, "total": recipients]) }
        if deliveredTo == 0 { return tr("groupDeliverySent") }
        if deliveredTo >= recipients { return tr("groupDeliveredAll") }
        return tr("groupDeliveredOf", ["count": deliveredTo, "total": recipients])
    }
}

struct GroupDeliveryView: View {
    let groupID: String
    /// One of this node's own messages; `nil`: the latest.
    var messageID: String?

    @Environment(\.core) private var core
    @State private var status: GroupStatusRecord?
    @State private var failed = false
    @State private var book = ContactsBook()
    @State private var admin: String?

    var body: some View {
        List {
            if let s = status {
                Section {
                    Text(GroupDeliveryLine.text(deliveredTo: s.deliveredTo, recipients: s.recipients,
                                                readBy: s.readBy ?? 0))
                        .font(.headline)
                        .accessibilityIdentifier("group-delivery-summary")
                } footer: {
                    Text(tr("groupMessageInfoNote"))
                }
                Section {
                    ForEach(s.members) { m in
                        let who = name(m)
                        HStack(spacing: 12) {
                            if let l = m.linkId, let c = book.contact(l) {
                                ContactPicture(picture: book.picture(c), photo: book.photo(l), size: 36)
                            } else {
                                Avatar(picture: .contactsPicture(drawn: nil, name: who), size: 36)
                            }
                            VStack(alignment: .leading, spacing: 1) {
                                Text(who)
                                Text(mark(m)).font(.footnote).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: symbol(m.state))
                                .foregroundStyle(m.state == "read" ? Color.accentColor : Color.secondary)
                                .accessibilityHidden(true)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("group-delivery-\(m.memberId.prefix(8))")
                    }
                }
            } else if failed {
                Text(tr("groupMessageInfoFailed")).foregroundStyle(.secondary)
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .navigationTitle(tr("groupMessageInfoTitle"))
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task {
            await load()
            await book.load(core)
            admin = (try? await core.groupList())?.first { $0.groupId == groupID }?.creator.map { c in
                c.linkId.flatMap { book.contact($0)?.displayName } ?? c.contact ?? tr("groupSomeone")
            }
        }
        .task {
            for await line in core.events() where line.kind == "group" {
                if line.body["group_id"]?.string == groupID { await load() }
            }
        }
    }

    private func load() async {
        do {
            status = try await core.groupMessageStatus(groupID, id: messageID)
            failed = false
        } catch {
            failed = status == nil
        }
    }

    private func name(_ m: GroupRecipientRecord) -> String {
        if let l = m.linkId, let c = book.contact(l) { return c.displayName }
        return m.contact ?? tr("groupSomeone")
    }

    private func time(_ ms: Int64?) -> String? {
        ms.map { Date(timeIntervalSince1970: Double($0) / 1000).formatted(date: .omitted, time: .shortened) }
    }

    private func mark(_ m: GroupRecipientRecord) -> String {
        switch m.state {
        case "read": time(m.readAt).map { tr("groupMarkReadAt", ["time": $0]) } ?? tr("groupMarkRead")
        case "delivered": time(m.at).map { tr("groupMarkDeliveredAt", ["time": $0]) } ?? tr("groupMarkDelivered")
        case "with_admin": tr("groupMarkWithAdmin", ["name": admin ?? tr("groupSomeone")])
        default: tr("groupMarkSending")
        }
    }

    private func symbol(_ state: String) -> String {
        switch state {
        case "read": "checkmark.circle.fill"
        case "delivered": "checkmark.circle"
        case "with_admin": "arrow.triangle.branch"
        default: "clock"
        }
    }
}
