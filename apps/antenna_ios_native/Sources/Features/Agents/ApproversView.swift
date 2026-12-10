// SPDX-License-Identifier: AGPL-3.0-only
// Approvers (approvers_panel.dart, approver_dialog.dart; CONTROL §31, PG-57): agents that answer other agents' approval
// requests in the owner's place, within a scope (which agents' requests, which kinds). Narrowing or revoking needs no
// password (it only takes away); naming one or widening a scope is an owner command and asks Face ID. Tool checks and
// changes to agents' connections always stay with the person.

import SwiftUI

@MainActor @Observable
final class ApproversModel {
    private(set) var approvers: [ApproverInfo] = []
    private(set) var answers: [DelegatedAnswer] = []
    var error: String?
    private let core: any CoreCalling

    init(core: any CoreCalling) { self.core = core }

    func load() async {
        if let r = try? await core.approversList() {
            approvers = r.approvers
            answers = r.answers
        }
    }

    func revoke(_ a: ApproverInfo) async {
        await run { try await self.core.approverRemove(name: a.agent, contact: a.contact) }
    }

    /// Save a scope: narrower than before needs no proof, anything wider asks the owner.
    func save(_ old: ApproverInfo?, name: String, contact: String?, agents: [String]?, kinds: [String],
              confirm: OwnerConfirm) async -> Bool {
        let narrower = old.map { Self.within(agents: agents, kinds: kinds, of: $0) } ?? false
        if narrower {
            return await run { try await self.core.approverNarrow(name: name, contact: contact, agents: agents, kinds: kinds) }
        }
        let args = core.approverSetArgs(name: name, contact: contact, agents: agents, kinds: kinds)
        guard let proof = await confirm(OwnerAction(cmd: "approver_set", args: args, reason: tr("touchIdReasonApprover", ["agent": name]))) else { return false }
        return await run { try await self.core.approverSet(name: name, contact: contact, agents: agents, kinds: kinds, proof: proof) }
    }

    @discardableResult
    private func run(_ f: () async throws -> Void) async -> Bool {
        do {
            try await f()
            error = nil
            await load()
            return true
        } catch let e as CoreError {
            error = e.message
        } catch {
            self.error = error.localizedDescription
        }
        return false
    }

    /// The new scope takes nothing the old one did not already allow.
    static func within(agents: [String]?, kinds: [String], of old: ApproverInfo) -> Bool {
        let kindsOK = Set(kinds).isSubset(of: Set(old.kinds ?? delegableKinds))
        let agentsOK: Bool
        switch (agents, old.agents) {
        case (_, nil): agentsOK = true
        case (nil, _): agentsOK = false
        case (let n?, let o?): agentsOK = Set(n).isSubset(of: Set(o))
        }
        return kindsOK && agentsOK
    }
}

func kindTitle(_ kind: String) -> String {
    switch kind {
    case "send_message": tr("approverKindSend")
    case "share_file": tr("approverKindShare")
    case "request_file": tr("approverKindRequest")
    default: tr("approverKindAccept")
    }
}

private func kindShort(_ kind: String) -> String {
    switch kind {
    case "send_message": tr("approverKindSendShort")
    case "share_file": tr("approverKindShareShort")
    case "request_file": tr("approverKindRequestShort")
    default: tr("approverKindAcceptShort")
    }
}

struct ApproversView: View {
    @Environment(\.core) private var core
    @State private var model: ApproversModel?
    @State private var editing: ApproverInfo?

    var body: some View {
        List {
            if let model {
                Section { Text(tr("approversAbout")).font(.footnote).foregroundStyle(.secondary) }
                if model.approvers.isEmpty {
                    Section { Text(tr("approversNone")).foregroundStyle(.secondary).accessibilityIdentifier("approvers-none") }
                }
                ForEach(model.approvers) { a in
                    Section {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(a.contact.map { tr("approverOnDevice", ["agent": a.agent, "device": $0]) } ?? a.agent)
                                .font(.headline)
                            Text(tr("approverRow", ["scope": tr("approverScope", [
                                "agents": a.agents.map { $0.joined(separator: ", ") } ?? tr("approverAgentsAll"),
                                "kinds": a.kinds.map { $0.map(kindShort).joined(separator: ", ") } ?? tr("approverKindsAll"),
                            ])])).font(.subheadline).foregroundStyle(.secondary)
                            if a.stale { Text(tr("approverStale", ["device": a.contact ?? ""])).font(.caption).foregroundStyle(.orange) }
                        }
                        Button(tr("approversChange")) { editing = a }.accessibilityIdentifier("approver-change-\(a.agent)")
                        Button(tr("approversRevoke"), role: .destructive) { Task { await model.revoke(a) } }
                            .accessibilityIdentifier("approver-revoke-\(a.agent)")
                    }
                }
                Section(tr("approversAnswersTitle")) {
                    if model.answers.isEmpty { Text(tr("approversAnswersNone")).foregroundStyle(.secondary) }
                    ForEach(model.answers.prefix(10)) { a in
                        Text(tr(a.decision == "approved" ? "approversAnswerApproved" : a.decision == "denied" ? "approversAnswerDenied" : "approversAnswerRefused",
                                ["who": a.approver, "requester": a.requester, "what": a.summary]))
                            .font(.footnote)
                    }
                }
                if let e = model.error { Section { Text(e).foregroundStyle(.red) } }
            }
        }
        .navigationTitle(tr("approversTitle"))
        .task {
            let m = ApproversModel(core: core)
            model = m
            await m.load()
        }
        .sheet(item: $editing) { a in
            if let model { ApproverScopeSheet(model: model, approver: a) }
        }
    }
}

/// "Can <agent> approve for you?": whose requests and which kinds.
struct ApproverScopeSheet: View {
    let model: ApproversModel
    let approver: ApproverInfo
    @Environment(\.agentsConfirmOwner) private var confirm
    @Environment(\.dismiss) private var dismiss
    @State private var allAgents = true
    @State private var kinds: Set<String> = []

    var body: some View {
        NavigationStack {
            Form {
                Section(tr("approverWhich")) {
                    ForEach(delegableKinds, id: \.self) { k in
                        Toggle(kindTitle(k), isOn: Binding(get: { kinds.contains(k) }, set: { on in
                            if on { kinds.insert(k) } else { kinds.remove(k) }
                        }))
                        .accessibilityIdentifier("approver-kind-\(k)")
                    }
                }
                Section(tr("approverWhose")) {
                    Toggle(tr("approverAllAgents"), isOn: $allAgents).disabled(approver.agents != nil)
                        .accessibilityIdentifier("approver-all-agents")
                }
                Section { Text(tr("approverStaysWithYou")).font(.footnote).foregroundStyle(.secondary) }
                if kinds.isEmpty { Section { Text(tr("approverNoKinds")).foregroundStyle(.orange) } }
            }
            .navigationTitle(tr("approverTitle", ["who": approver.agent]))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(role: .close) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(tr("approverSave"), role: .confirm) {
                        Task {
                            let ok = await model.save(approver, name: approver.agent, contact: approver.contact,
                                                      agents: allAgents ? nil : approver.agents,
                                                      kinds: delegableKinds.filter(kinds.contains), confirm: confirm)
                            if ok { dismiss() }
                        }
                    }
                    .disabled(kinds.isEmpty)
                    .accessibilityIdentifier("approver-save")
                }
            }
        }
        .presentationDetents([.medium, .large])
        .onAppear {
            kinds = Set(approver.kinds ?? delegableKinds)
            allAgents = approver.agents == nil
        }
    }
}
