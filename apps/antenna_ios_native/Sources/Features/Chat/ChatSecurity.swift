// SPDX-License-Identifier: AGPL-3.0-only
// The conversation's security, as the Flutter phone shows it (lib/ui/chat/phone_chat_header.dart,
// secure_indicator.dart, lib/state/facts.dart): the header says nothing while all is well; when the two copies of the
// history differ or the link needs a rekey, the line under the name says so in its warning colour, and a tap opens the
// details: end-to-end, post-quantum, the transport and the history verification, every one of them a fact the core
// reported (`contacts`), never a claim of this screen. The technical facts stay behind "Technical details".
//
// Also here: the blocked contact's line in place of the composer (lib/ui/chat/blocked_line.dart, CONTROL §42), with
// Unblock (Normal, one tap, no password: closeness is the owner's own setting).

import SwiftUI

/// The one word of the conversation's security, from the core's facts (`SecureState.of` in facts.dart).
enum SecureState: Equatable, Sendable {
    /// End-to-end and post-quantum (the hybrid TLS group and a v4 session), the history not in doubt.
    case secure
    /// An end-to-end session, post-quantum not confirmed.
    case encrypted
    /// No session facts yet: nothing is claimed.
    case unconfirmed
    /// The two copies of the history differ.
    case mismatch
    /// A rollback on either side: a rekey is needed.
    case rekey

    static let hybridGroup = "X25519MLKEM768"

    init(_ c: WireContactInfo) {
        switch c.history?.state {
        case "mismatch": self = .mismatch
        case "rolled_back", "peer_rolled_back": self = .rekey
        default:
            guard c.e2e?.sessionVersion != nil else { self = .unconfirmed; return }
            self = Self.pq(c) ? .secure : .encrypted
        }
    }

    /// Post-quantum protection is confirmed by facts in both the transport and the session.
    static func pq(_ c: WireContactInfo) -> Bool {
        let pairing = c.transport?.pairingKxGroup ?? ""
        let last = c.transport?.lastKxGroup ?? hybridGroup
        return pairing == hybridGroup && last == hybridGroup && c.e2e?.sessionVersion == 4
    }

    /// Only these are said in the header: they block sending and need the owner.
    var isWarning: Bool { self == .mismatch || self == .rekey }

    var word: String {
        switch self {
        case .secure: tr("secureChip")
        case .encrypted: tr("secureChipEncrypted")
        case .unconfirmed: tr("secureChipUnconfirmed")
        case .mismatch: tr("secureChipMismatch")
        case .rekey: tr("secureChipRekey")
        }
    }

    var icon: String {
        switch self {
        case .secure: "checkmark.shield.fill"
        case .encrypted: "lock"
        case .unconfirmed: "shield"
        case .mismatch: "exclamationmark.shield.fill"
        case .rekey: "arrow.triangle.2.circlepath"
        }
    }

    var color: Color {
        switch self {
        case .secure: .green
        case .encrypted, .unconfirmed: .secondary
        case .mismatch: .red
        case .rekey: .orange
        }
    }
}

/// The details behind the word: one row per fact, in plain words; the raw facts on request.
struct SecureDetailsSheet: View {
    let contact: WireContactInfo
    var onContactCard: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var technical = false

    private var state: SecureState { SecureState(contact) }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Label {
                        Text(state == .secure ? tr("secureTitle") : tr("secureTitleOther")).font(.headline)
                    } icon: {
                        Image(systemName: state.icon).foregroundStyle(state.color)
                    }
                    .accessibilityIdentifier("secure.title")
                }
                Section {
                    fact(ok: contact.e2e?.sessionVersion != nil,
                         contact.e2e?.sessionVersion != nil ? tr("secureE2e") : tr("secureE2eNone"), id: "e2e")
                    let pq = SecureState.pq(contact)
                    let spqr = contact.e2e?.pqRatchet?.hasPrefix("NegotiationComplete") ?? false
                    fact(ok: pq && spqr, pq ? (spqr ? tr("securePq") : tr("securePqNegotiating")) : tr("securePqNo"),
                         id: "pq")
                    let relay = contact.netMode == "relay_only"
                    VStack(alignment: .leading, spacing: 2) {
                        Label(relay ? tr("netRelayOnly") : tr("netDirect"),
                              systemImage: relay ? "antenna.radiowaves.left.and.right" : "arrow.left.arrow.right")
                        Text(relay ? tr("netRelayOnlyHint") : tr("netDirectHint"))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("secure.transport")
                    history
                }
                Section {
                    DisclosureGroup(tr("secureTechnical"), isExpanded: $technical) {
                        LabeledContent(tr("factsTlsPairing"), value: nonEmpty(contact.transport?.pairingKxGroup) ?? "—")
                        LabeledContent(tr("factsTlsConnection"), value: contact.transport?.lastKxGroup ?? tr("factsNotYet"))
                        LabeledContent(tr("factsSession"), value: contact.e2e?.sessionVersion.map { "v\($0)" } ?? "—")
                        LabeledContent("SPQR", value: contact.e2e?.pqRatchet ?? "—")
                    }
                    .font(.subheadline)
                    Button(tr("secureOpenCard")) {
                        dismiss()
                        onContactCard()
                    }
                }
            }
            .navigationTitle(tr("secureDetailsLabel"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(tr("commonDone")) { dismiss() }
                }
            }
        }
        .accessibilityIdentifier("secure.details")
    }

    private func nonEmpty(_ s: String?) -> String? { (s ?? "").isEmpty ? nil : s }

    private func fact(ok: Bool, _ title: String, id: String) -> some View {
        Label {
            Text(title)
        } icon: {
            Image(systemName: ok ? "checkmark.circle.fill" : "minus.circle")
                .foregroundStyle(ok ? Color.green : Color.secondary)
        }
        .accessibilityIdentifier("secure.\(id)")
    }

    private var history: some View {
        let h = contact.history
        let (title, note, color): (String, String?, Color) = switch h?.state {
        case "verified": (tr("historyVerified"), tr("historyVerifiedTooltip"), .green)
        case "syncing": (tr("secureHistorySyncing"), tr("historySyncingTooltip"), .secondary)
        case "mismatch": (tr("secureChipMismatch"), tr("historyMismatchTooltip"), .red)
        case "rolled_back": (tr("secureChipRekey"), tr("historyRolledBackTooltip"), .red)
        case "peer_rolled_back": (tr("secureHistoryPeerRolledBack"), tr("historyPeerRolledBackTooltip"), .orange)
        case nil: (tr("secureHistoryNone"), nil, .secondary)
        default: (tr("secureHistoryUnchecked"), tr("historyUncheckedTooltip"), .secondary)
        }
        return VStack(alignment: .leading, spacing: 2) {
            HStack {
                Label(title, systemImage: h?.state == "verified" ? "checkmark.circle.fill" : "clock.arrow.circlepath")
                    .foregroundStyle(color)
                Spacer()
                if h?.state == "verified", let digits = h?.fingerprintDigits {
                    Text(digits).font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            if let note {
                Text(note).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("secure.history")
    }
}

/// A contact's device asks to restore the history it lost (restore_card.dart, CONTROL §12): one card under the header,
/// in plain words, with Allow and Decline; the advice says when to allow (a stolen phone's keys can ask the same).
struct RestoreCard: View {
    let name: String
    let request: WireRestoreRequest
    var busy: Bool
    var onAnswer: (_ allow: Bool) -> Void

    private func day(_ ms: UInt64) -> String {
        Date(timeIntervalSince1970: Double(ms) / 1000).formatted(date: .abbreviated, time: .omitted)
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.title3)
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 4) {
                Text(tr("restoreAsks", ["name": name, "count": Int(request.count)]))
                    .font(.subheadline.weight(.semibold))
                if request.fromMs > 0 && request.toMs > 0 {
                    Text(tr("restoreSpan", ["from": day(request.fromMs), "to": day(request.toMs)]))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Text(tr("restoreAdvice", ["name": name]))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button(tr("restoreDecline")) { onAnswer(false) }
                        .accessibilityIdentifier("restore.decline")
                    Button(tr("restoreAllow")) { onAnswer(true) }
                        .buttonStyle(.glassProminent)
                        .accessibilityIdentifier("restore.allow")
                }
                .disabled(busy)
                .padding(.top, 4)
            }
        }
        .padding(14)
        .background { Color.clear.glassEffect(.regular, in: .rect(cornerRadius: 22)) }
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.restore")
    }
}

/// In place of the composer in a blocked contact's chat: one quiet line and Unblock.
struct BlockedLine: View {
    var busy: Bool
    var onUnblock: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "nosign").foregroundStyle(.secondary)
            Text(tr("chatBlockedLine"))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(tr("chatUnblock"), action: onUnblock)
                .buttonStyle(.glass)
                .disabled(busy)
                .accessibilityIdentifier("chat.unblock")
        }
        .padding(.leading, 18)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
        .background { Color.clear.glassEffect(.regular, in: .capsule) }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.blocked")
    }
}
