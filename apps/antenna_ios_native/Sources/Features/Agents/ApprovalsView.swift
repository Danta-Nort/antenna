// SPDX-License-Identifier: AGPL-3.0-only
// The approval requests and questions from agents (approvals_view.dart, approval_card.dart, question_card.dart): a card per
// request with who asks, what for, which contact triggered it, the permissions, the request text as a quote (never an
// instruction), its fingerprint and the time left; Approve (Face ID) and Deny. With several waiting, select and approve or
// deny a batch. Questions are answered in place or set aside. `ApprovalsBanner` is the line the chat list shows.

import SwiftUI

/// The banner over the chat list: "Approval requests" or "Questions from your agents" with the count; opens the list.
struct ApprovalsBanner: View {
    @Environment(ApprovalsStore.self) private var store
    @State private var open = false

    var body: some View {
        if store.count > 0 {
            Button { open = true } label: {
                HStack(spacing: 10) {
                    Image(systemName: store.approvals.isEmpty ? "questionmark.bubble" : "exclamationmark.shield")
                    Text(store.approvals.isEmpty ? tr("questionsTitle") : tr("approvalsTitle")).font(.headline)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    Spacer()
                    Text("\(store.count)").font(.subheadline.weight(.bold)).monospacedDigit()
                        .padding(.horizontal, 8).padding(.vertical, 2)
                        .background(Color.orange, in: .capsule).foregroundStyle(.white)
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, 16).padding(.vertical, 10)
                .glassEffect(.regular.tint(.orange.opacity(0.25)).interactive(), in: .capsule)
                .padding(.horizontal, 16)
                // A bar over the list: past the first accessibility size it would break its words into syllables
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("approvals-banner")
            .sheet(isPresented: $open) { NavigationStack { ApprovalsView() } }
        }
    }
}

struct ApprovalsView: View {
    @Environment(ApprovalsStore.self) private var store
    @Environment(\.agentsConfirmOwner) private var confirmOwner
    @Environment(\.dismiss) private var dismiss
    @State private var selected: Set<String> = []

    var body: some View {
        let several = store.approvals.count > 1
        let picked = store.approvals.filter { selected.contains($0.id) }
        List {
            if let o = store.outcome { Section { OutcomeRow(o: o) } }
            if let e = store.error { Section { Text(e).foregroundStyle(.red).accessibilityIdentifier("approvals-error") } }
            if !store.questions.isEmpty {
                Section(tr("questionsTitle")) {
                    ForEach(store.questions) { q in QuestionCard(q: q) }
                }
            }
            if !store.decided.isEmpty {
                Section(tr("decidedSectionTitle")) {
                    ForEach(store.decided) { a in DecidedRow(a: a) }
                }
            }
            if store.approvals.isEmpty && store.questions.isEmpty && store.decided.isEmpty {
                Section {
                    Text(store.hiddenQuiet > 0 ? tr("approvalsNoneButQuiet", ["count": store.hiddenQuiet]) : tr("approvalsNone"))
                        .foregroundStyle(.secondary).accessibilityIdentifier("approvals-none")
                }
            }
            ForEach(store.approvals) { a in
                Section {
                    ApprovalCard(a: a, selectable: several, picked: selected.contains(a.id)) {
                        if selected.contains(a.id) { selected.remove(a.id) } else { selected.insert(a.id) }
                    }
                }
            }
            if store.hiddenQuiet > 0 && !store.approvals.isEmpty {
                Section { Text(tr("approvalsMoreQuiet", ["count": store.hiddenQuiet])).font(.caption.monospaced()) }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(tr("approvalsTitle"))
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("approvals-list")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button(role: .close) { dismiss() } }
            if several {
                ToolbarItem(placement: .primaryAction) {
                    Button(selected.count < store.approvals.count ? tr("approvalsSelectAll") : tr("approvalsSelectedCount", ["count": 0])) {
                        selected = selected.count < store.approvals.count ? Set(store.approvals.map(\.id)) : []
                    }
                    .accessibilityIdentifier("approvals-select-all")
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if !picked.isEmpty {
                GlassEffectContainer(spacing: 12) {
                    HStack(spacing: 12) {
                        Button(tr("approvalsDenySelected")) {
                            Task { await store.denyMany(picked); selected.subtract(picked.map(\.id)) }
                        }
                        .buttonStyle(.glass)
                        .accessibilityIdentifier("deny-selected")
                        Button {
                            Task { await store.approveMany(picked); selected = selected.intersection(store.approvals.map(\.id)) }
                        } label: { Label(tr("approvalsApproveSelected"), systemImage: "faceid") }
                            .buttonStyle(.glassProminent)
                            .disabled(store.busy)
                            .accessibilityIdentifier("approve-selected")
                    }
                    .controlSize(.large)
                }
                .padding(.bottom, 8)
            }
        }
        .task {
            store.confirm = confirmOwner
        }
    }
}

private struct OutcomeRow: View {
    let o: BatchOutcome

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(([o.approved ? tr("approvalsBatchApproved", ["count": o.ok]) : tr("approvalsBatchDenied", ["count": o.ok])]
                + (o.failed.isEmpty ? [] : [tr("approvalsBatchFailed", ["count": o.failed.count])])).joined(separator: " · "))
                .font(.subheadline.weight(.semibold))
            ForEach(o.failed, id: \.id) { r in
                Text(tr("approvalsItemFailed", [
                    "who": o.shown[r.id]?.requester ?? "—",
                    "what": o.shown[r.id].map(ApprovalsStore.what) ?? "—",
                    "id": r.id, "reason": r.errorMessage ?? "—",
                ])).font(.caption.monospaced()).foregroundStyle(.red)
            }
        }
        .accessibilityIdentifier("approvals-outcome")
    }
}

struct ApprovalCard: View {
    let a: ApprovalInfo
    var selectable = false
    var picked = false
    var toggle: () -> Void = {}

    @Environment(ApprovalsStore.self) private var store

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                if selectable {
                    Button(action: toggle) {
                        Image(systemName: picked ? "checkmark.circle.fill" : "circle").font(.title2)
                            .foregroundStyle(picked ? Color.accentColor : .secondary)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(ApprovalsStore.what(a))
                    .accessibilityAddTraits(picked ? .isSelected : [])
                    .accessibilityIdentifier("select-\(a.id)")
                }
                AgentAvatar(name: a.requester, size: 44)
                VStack(alignment: .leading, spacing: 2) {
                    (Text(a.requester == "owner" ? tr("approvalsYou") : a.requester).fontWeight(.semibold)
                        + Text(" \(a.requester == "owner" ? tr("approvalsYouAsk") : tr("approvalsAsks")) ").foregroundStyle(.secondary)
                        + Text(ApprovalsStore.actionLabel(a.action)).fontWeight(.semibold).foregroundStyle(.orange)
                        + Text(a.target.map { "  →  \($0)" } ?? "").fontWeight(.semibold))
                        .font(.headline)
                    TimeLeft(expiresMs: a.expiresMs)
                }
            }
            FlowLine(a: a)
            AnswerableByLine(a: a)
            DelegateRefusedNote(a: a)
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 2) {
                GridRow {
                    GrantCell(title: tr("approvalsGrantRead"), value: a.grants.read)
                    GrantCell(title: tr("approvalsGrantWrite"), value: a.grants.write)
                    GrantCell(title: tr("cardRightsCommands"), value: a.grants.commands)
                    GrantCell(title: tr("approvalsGrantSend"), value: a.grants.send)
                }
            }
            if !a.quote.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(tr("approvalsQuoteLabel")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Text(a.quote).font(.callout).lineLimit(6)
                        .padding(.leading, 10)
                        .overlay(alignment: .leading) { Rectangle().fill(.tertiary).frame(width: 3) }
                }
            }
            Text(tr("approvalsFingerprintLine", ["fingerprint": a.fingerprint, "id": a.id]))
                .font(.caption2.monospaced()).foregroundStyle(.secondary)
            if a.pending {
                HStack(spacing: 10) {
                    Button { Task { await store.deny(a) } } label: { Text(tr("approvalsDeny")).frame(maxWidth: .infinity) }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("deny-\(a.id)")
                    Button { Task { await store.approve(a) } } label: {
                        Label(tr("faceIdApprove"), systemImage: "faceid").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.busy)
                    .accessibilityIdentifier("approve-\(a.id)")
                }
                .controlSize(.large)
                Button(role: .destructive) { Task { await store.deny(a, hour: true) } } label: {
                    Text(tr("approvalsDenyHour")).font(.footnote)
                }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("deny-hour-\(a.id)")
                if a.completes { Text(tr("approvalFinishing")).font(.caption).foregroundStyle(.secondary) }
            }
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("approval-\(a.id)")
    }
}

private struct FlowLine: View {
    let a: ApprovalInfo

    var body: some View {
        HStack(spacing: 8) {
            Text(tr("approvalsFromContact")).font(.caption.monospaced()).foregroundStyle(.secondary)
            Text(a.contact).font(.footnote.weight(.semibold)).foregroundStyle(Color.accentColor)
            if a.contactTrust > 0 { Text("L\(a.contactTrust)").font(.caption2.weight(.bold)).padding(.horizontal, 5).background(.quaternary, in: .capsule) }
            ForEach(a.reasons, id: \.self) { r in
                Text(reasonLabel(r)).font(.caption2).padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Color.orange.opacity(0.18), in: .capsule)
            }
        }
    }

    private func reasonLabel(_ r: String) -> String {
        if r.hasPrefix("secret:") { return tr("reasonSecret", ["kind": String(r.dropFirst(7))]) }
        if r.hasPrefix("cross_link:") { return tr("reasonCrossLink", ["contact": String(r.dropFirst(11))]) }
        if r == "agent_connect" { return tr("reasonAgentConnect") }
        return r
    }
}

private struct GrantCell: View {
    let title: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            Text(value.isEmpty ? tr("approvalsGrantNone") : value).font(.caption.weight(.medium)).lineLimit(1)
        }
    }
}

private struct TimeLeft: View {
    let expiresMs: Int64

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            let left = Int(Double(expiresMs) / 1000 - ctx.date.timeIntervalSince1970)
            // In words (ExpiresWords), never `m:ss`, which reads as a time of day and breaks for far-off deadlines
            Text(ExpiresWords.expiresIn(seconds: left))
                .font(.caption).monospacedDigit().foregroundStyle(left < 60 ? .red : .secondary)
        }
    }
}

/// "volna" or "volna on Mac mini" (approver_dialog.dart `approverName`).
func approverName(_ agent: String, _ device: String?) -> String {
    device.map { tr("approverOnDevice", ["agent": agent, "device": $0]) } ?? agent
}

/// An `answerable_by` label (`volna`, `volna@Mac mini`) in words.
func approverLabelName(_ label: String) -> String {
    guard let at = label.firstIndex(of: "@"), at > label.startIndex else { return label }
    return approverName(String(label[..<at]), String(label[label.index(after: at)...]))
}

/// Why an approver's answer did not count, in words; an unknown reason in the core's words (approver_notes.dart).
func delegateWhyText(_ a: ApprovalInfo, _ n: DelegateNote) -> String {
    let who = approverName(n.agent, n.device)
    switch n.why {
    case "scope": return tr("delegateWhyScope", ["who": who])
    case "self": return tr("delegateWhySelf", ["who": who])
    case "chain": return tr("delegateWhyChain", ["requester": a.requester])
    case "tainted": return tr("delegateWhyTainted", ["who": who])
    case "outside": return tr("delegateWhyOutside")
    case "level_changed": return tr("delegateWhyLevelChanged")
    case "unverified": return tr("delegateWhyUnverified", ["device": n.device ?? who])
    default: return n.message.isEmpty ? n.why : n.message
    }
}

/// "volna may answer this for you" on a pending request.
private struct AnswerableByLine: View {
    let a: ApprovalInfo

    var body: some View {
        if a.pending && !a.answerableBy.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "person.badge.shield.checkmark").accessibilityHidden(true)
                Text(tr("approvalAnswerableBy", ["names": a.answerableBy.map(approverLabelName).joined(separator: ", ")]))
                    .accessibilityIdentifier("approval-answerable-\(a.id)")
            }
            .font(.footnote).foregroundStyle(Color.accentColor)
        }
    }
}

/// An approver answered, but the answer did not count: why, and that the owner answers.
private struct DelegateRefusedNote: View {
    let a: ApprovalInfo

    var body: some View {
        if a.pending, let n = a.delegateRefused {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "minus.circle").foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text(tr("approvalRefusedTitle", ["who": approverName(n.agent, n.device)])).font(.subheadline.weight(.semibold))
                    Text(delegateWhyText(a, n)).font(.footnote).foregroundStyle(.secondary)
                        .accessibilityIdentifier("approval-refused-why-\(a.id)")
                    Text(tr("approvalRefusedYours")).font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(10)
            .background(Color.orange.opacity(0.1), in: .rect(cornerRadius: 12))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("approval-refused-\(a.id)")
        }
    }
}

/// A request an approver decided in the owner's place, until the owner dismisses it: who, what, its reason quoted as the
/// agent's own words (never acted on), Change (the approvers) and Dismiss (approver_notes.dart `DecidedCard`).
private struct DecidedRow: View {
    let a: ApprovalInfo
    @Environment(ApprovalsStore.self) private var store
    @State private var approvers = false

    var body: some View {
        if let d = a.decidedBy {
            let denied = a.state == "denied"
            let who = approverName(d.agent, d.device)
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 12) {
                    AgentAvatar(name: d.agent, size: 44)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: denied ? "nosign" : "checkmark.circle").foregroundStyle(denied ? Color.red : Color.green)
                            Text(denied
                                 ? (d.device.map { tr("decidedDeniedByOn", ["agent": d.agent, "device": $0]) } ?? tr("decidedDeniedBy", ["agent": d.agent]))
                                 : (d.device.map { tr("decidedApprovedByOn", ["agent": d.agent, "device": $0]) } ?? tr("decidedApprovedBy", ["agent": d.agent])))
                                .accessibilityIdentifier("decided-title-\(a.id)")
                        }
                        .font(.headline)
                        Text(tr("decidedWhat", ["requester": a.requester, "what": ApprovalsStore.what(a)])).font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                if !d.reason.isEmpty {
                    Text(tr("decidedReasonLabel", ["who": who])).font(.caption).foregroundStyle(.secondary)
                    // The approver's words: a quote, plain text, never a link or markup
                    Text(verbatim: d.reason).font(.callout).lineLimit(4)
                        .padding(.leading, 10)
                        .overlay(alignment: .leading) { Rectangle().fill(.tertiary).frame(width: 3) }
                        .accessibilityIdentifier("decided-reason-\(a.id)")
                }
                Text(tr("approvalsFingerprintLine", ["fingerprint": a.fingerprint, "id": a.id]))
                    .font(.caption2.monospaced()).foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button(tr("decidedChange")) { approvers = true }
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("decided-change-\(a.id)")
                    Button(tr("approvalDismiss")) { withAnimation { store.dismissDecided(a.id) } }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("decided-dismiss-\(a.id)")
                }
            }
            .padding(.vertical, 6)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("decided-\(a.id)")
            .sheet(isPresented: $approvers) {
                NavigationStack {
                    ApproversView()
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button(role: .close) { approvers = false }.accessibilityIdentifier("approvers-close")
                            }
                        }
                }
            }
        }
    }
}

struct QuestionCard: View {
    let q: EscalationInfo
    @Environment(ApprovalsStore.self) private var store
    @State private var answer = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                AgentAvatar(name: q.agent, size: 44)
                Text(q.team.map { tr("questionAsksTeam", ["agent": q.agent, "team": $0]) } ?? tr("questionAsks", ["agent": q.agent]))
                    .font(.headline)
            }
            Text(q.question).font(.body)
                .padding(.leading, 10)
                .overlay(alignment: .leading) { Rectangle().fill(.tertiary).frame(width: 3) }
                .accessibilityIdentifier("question-text-\(q.id)")
            Text(tr("questionQuoted")).font(.caption).foregroundStyle(.secondary)
            if !q.readFrom.isEmpty {
                Text(tr("questionReadFrom", [
                    "agent": q.agent,
                    "contacts": q.readFrom.map { tr("questionReadContact", ["contact": $0.contact, "level": $0.level]) }.joined(separator: ", "),
                ]))
                .font(.caption).foregroundStyle(.orange)
            }
            TextField(tr("questionAnswerHint"), text: $answer, axis: .vertical)
                .lineLimit(1...5)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("question-answer-\(q.id)")
            HStack {
                Spacer()
                Button(tr("questionDismiss")) { Task { await store.dismiss(q) } }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("question-dismiss-\(q.id)")
                Button(tr("questionAnswer")) { Task { await store.answer(q, text: answer) } }
                    .buttonStyle(.borderedProminent)
                    .disabled(answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("question-send-\(q.id)")
            }
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("question-\(q.id)")
    }
}
