// SPDX-License-Identifier: AGPL-3.0-only
// The Calls tab, as Signal's and the Phone app's (lib/ui/phone/phone_calls.dart): the history, newest first. Each row:
// the contact's picture and name (missed calls in red), incoming, outgoing or missed with the time, and the kind on the
// right; a tap calls back with the same kind; a long press opens the person's card; a swipe removes the row. The
// history is the app's own (CallLog.swift).

import SwiftUI

struct CallsTab: View {
    @Environment(CallManager.self) private var calls

    var body: some View {
        NavigationStack {
            Group {
                if calls.log.entries.isEmpty {
                    ContentUnavailableView {
                        Label(tr("navCalls"), systemImage: "phone")
                    } description: {
                        Text(tr("callsEmpty"))
                    }
                    .accessibilityIdentifier("calls-empty")
                } else {
                    List {
                        ForEach(calls.log.entries) { e in
                            CallRow(entry: e)
                                // The person's card, as the Phone app's ⓘ (LinkRouter's profile sheet)
                                .contextMenu {
                                    Button {
                                        let name = calls.name(e.linkId)
                                        let picture = calls.book.contact(e.linkId).map { calls.book.picture($0) }
                                            ?? Picture(drawn: nil, initials: callInitials(name))
                                        NotificationCenter.default.post(
                                            name: .chatOpenProfile,
                                            object: Conversation.contact(id: e.linkId, name: name, picture: picture))
                                    } label: {
                                        Label(tr("settingsSectionProfile"), systemImage: "person.crop.circle")
                                    }
                                    .accessibilityIdentifier("call-row-profile")
                                }
                                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                    Button(role: .destructive) {
                                        calls.log.forget(e.id)
                                    } label: {
                                        Label(tr("chatActionDelete"), systemImage: "trash")
                                    }
                                }
                        }
                    }
                    .listStyle(.plain)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("calls-list")
                }
            }
            .navigationTitle(tr("navCalls"))
        }
    }
}

/// A contact's picture on the call screens: the core's photo or the drawn animal the chat shows, else initials.
struct CallPicture: View {
    let linkId: String
    let name: String
    var size: CGFloat = 52
    @Environment(CallManager.self) private var calls

    var body: some View {
        if let c = calls.book.contact(linkId) {
            ContactPicture(picture: calls.book.picture(c), photo: calls.book.photo(linkId), size: size)
        } else {
            Avatar(picture: Picture(drawn: nil, initials: callInitials(name)), size: size)
        }
    }
}

/// Initials for a name, as the system's monograms.
func callInitials(_ name: String) -> String {
    let words = name.split(separator: " ").prefix(2)
    let s = words.compactMap { $0.first.map(String.init) }.joined()
    return s.isEmpty ? "?" : s.uppercased()
}

struct CallRow: View {
    let entry: CallLogEntry
    @Environment(CallManager.self) private var calls

    var body: some View {
        let name = calls.name(entry.linkId)
        let dir = entry.missed ? tr("callMissed") : (entry.outgoing ? tr("callOutgoing") : tr("callIncoming"))
        let icon = entry.missed ? "phone.arrow.down.left" : (entry.outgoing ? "phone.arrow.up.right" : "phone.arrow.down.left")
        let at = Date(timeIntervalSince1970: Double(entry.atMs) / 1000)
        Button {
            Task { await calls.start(contactID: entry.linkId, video: entry.video) }
        } label: {
            HStack(spacing: 12) {
                CallPicture(linkId: entry.linkId, name: name, size: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name)
                        .font(.headline)
                        .foregroundStyle(entry.missed ? Color.red : Color.primary)
                        .lineLimit(1)
                    HStack(spacing: 4) {
                        Image(systemName: icon).imageScale(.small)
                        Text("\(dir) · \(at.formatted(Self.style(at)))")
                    }
                    .font(.subheadline)
                    .foregroundStyle(entry.missed ? Color.red : Color.secondary)
                    .lineLimit(1)
                }
                Spacer()
                Image(systemName: entry.video ? "video" : "phone")
                    .foregroundStyle(.tint)
                    .accessibilityLabel(entry.video ? tr("callVideo") : tr("callVoice"))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!calls.available)
        .accessibilityIdentifier("call-row-\(entry.id)")
    }

    private static func style(_ d: Date) -> Date.FormatStyle {
        Calendar.current.isDateInToday(d) ? .dateTime.hour().minute() : .dateTime.day().month(.abbreviated)
    }
}
