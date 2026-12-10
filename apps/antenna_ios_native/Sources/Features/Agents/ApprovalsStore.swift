// SPDX-License-Identifier: AGPL-3.0-only
// Approval requests and the agents' questions (CONTROL §8, §29, D-84, D-118): what waits for the owner, kept current by the
// `approval`, `approval_resolved` and `escalation` events. Approving anything an agent asked for is an owner command: it
// goes with a Face ID proof made over the exact request (`confirmOwner`), never with a password typed here. Denying needs
// neither (D-84). A batch approves each request on its own; each succeeds or fails alone.

import Foundation
import SwiftUI

struct BatchOutcome: Equatable {
    var approved: Bool
    var ok: Int
    var failed: [BatchResult]
    var shown: [String: ApprovalInfo]

    static func == (l: BatchOutcome, r: BatchOutcome) -> Bool { l.approved == r.approved && l.ok == r.ok && l.failed == r.failed }
}

@MainActor @Observable
final class ApprovalsStore {
    private(set) var approvals: [ApprovalInfo] = []
    private(set) var hiddenQuiet = 0
    private(set) var questions: [EscalationInfo] = []
    /// Requests an approver agent answered in the owner's place, newest first.
    private(set) var decided: [ApprovalInfo] = []
    var outcome: BatchOutcome?
    var error: String?
    private(set) var busy = false

    /// Face ID over the exact request; nil when the owner cancelled. The core agent's, set by the shell.
    var confirm: OwnerConfirm = { _ in .object(["stub": .bool(true)]) }

    private let core: any CoreCalling
    private var listener: Task<Void, Never>?

    init(core: any CoreCalling) {
        self.core = core
    }

    /// Items that need the owner now: pending, not already answered by an approver.
    var count: Int { approvals.count + questions.count }

    func load() async {
        if let r = try? await core.approvalsList() {
            approvals = r.approvals.filter(\.pending).sorted { $0.createdMs < $1.createdMs }
            hiddenQuiet = r.hiddenQuiet
        }
        if let q = try? await core.escalationsList() { questions = q.filter { $0.state == "open" } }
        listen()
    }

    private func listen() {
        guard listener == nil else { return }
        let stream = core.events()
        listener = Task { [weak self] in
            for await line in stream {
                guard let self else { return }
                switch line.kind {
                case "approval":
                    if let a = line.body["approval"].flatMap({ try? JSONDecoder.core.decode(ApprovalInfo.self, from: JSONEncoder().encode($0)) }) {
                        self.apply(a)
                    }
                case "approval_resolved":
                    if let id = line.body["id"]?.string { self.approvals.removeAll { $0.id == id } }
                case "escalation":
                    if let q = try? line.decode(EscalationInfo.self) { self.apply(q) }
                default: break
                }
            }
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    func apply(_ a: ApprovalInfo) {
        if a.pending {
            if let i = approvals.firstIndex(where: { $0.id == a.id }) { approvals[i] = a } else if !a.quiet {
                approvals.append(a)
                approvals.sort { $0.createdMs < $1.createdMs }
            } else {
                hiddenQuiet += 1
            }
        } else {
            approvals.removeAll { $0.id == a.id }
            // The decision itself; a later `used` of the same request changes nothing the owner reads (approvers.dart)
            if a.decidedBy != nil, a.state == "approved" || a.state == "denied" || !decided.contains(where: { $0.id == a.id }) {
                var list = decided.filter { $0.id != a.id }
                list.insert(a, at: 0)
                decided = Array(list.prefix(Self.keepDecided))
            }
        }
    }

    /// How many decisions by approvers stay on screen until the owner dismisses them.
    static let keepDecided = 50

    /// The owner read a decision an approver made.
    func dismissDecided(_ id: String) {
        decided.removeAll { $0.id == id }
    }

    func apply(_ q: EscalationInfo) {
        if q.state == "open" {
            if let i = questions.firstIndex(where: { $0.id == q.id }) { questions[i] = q } else { questions.insert(q, at: 0) }
        } else {
            questions.removeAll { $0.id == q.id }
        }
    }

    // MARK: Face ID reasons (the arb keys of the Flutter app's Touch ID text)

    static func actionLabel(_ action: String) -> String {
        switch action {
        case "send_message": tr("actionSendMessage")
        case "check:exec": tr("actionExec")
        case "check:write": tr("actionWrite")
        case "check:read": tr("actionRead")
        case "share_file": tr("actionShareFile")
        case "request_file": tr("actionRequestFile")
        case "accept_file": tr("actionAcceptFile")
        case "connect_agent": tr("actionConnectAgent")
        case "disconnect_agent": tr("actionDisconnectAgent")
        default: action
        }
    }

    static func what(_ a: ApprovalInfo) -> String {
        a.target.map { "\(actionLabel(a.action)) → \($0)" } ?? actionLabel(a.action)
    }

    static func reason(_ a: ApprovalInfo) -> String {
        let target = a.target ?? a.contact
        switch a.action {
        case "send_message": return tr("touchIdReasonSend", ["target": target])
        case "share_file": return tr("touchIdReasonShareFile", ["target": target])
        case "request_file": return tr("touchIdReasonRequestFile", ["target": target])
        case "accept_file": return tr("touchIdReasonAcceptFile", ["contact": a.contact])
        default: return tr("touchIdReasonOther", ["action": actionLabel(a.action), "agent": a.requester])
        }
    }

    static func reason(_ items: [ApprovalInfo]) -> String {
        if items.count == 1 { return reason(items[0]) }
        let agents = Array(Set(items.map(\.requester))).sorted().joined(separator: ", ")
        return tr("touchIdReasonMany", ["count": items.count, "agents": agents])
    }

    // MARK: Decisions

    func approve(_ a: ApprovalInfo) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        error = nil
        guard let proof = await confirm(OwnerAction(cmd: "approve", args: core.approveArgs(a), reason: Self.reason(a))) else { return }
        do {
            try await core.approve(a, proof: proof)
            approvals.removeAll { $0.id == a.id }
        } catch let e as CoreError {
            error = e.message
        } catch {
            self.error = error.localizedDescription
        }
    }

    func approveMany(_ items: [ApprovalInfo]) async {
        guard !busy, !items.isEmpty else { return }
        busy = true
        defer { busy = false }
        error = nil
        guard let proof = await confirm(OwnerAction(cmd: "approve_many", args: core.approveManyArgs(items), reason: Self.reason(items))) else { return }
        do {
            finish(try await core.approveMany(items, proof: proof), items, approved: true)
        } catch let e as CoreError {
            error = e.message
        } catch {
            self.error = error.localizedDescription
        }
    }

    func deny(_ a: ApprovalInfo, hour: Bool = false) async {
        error = nil
        do {
            try await core.deny(a.id, hour: hour)
            approvals.removeAll { $0.id == a.id }
        } catch let e as CoreError {
            error = e.message
        } catch {
            self.error = error.localizedDescription
        }
    }

    func denyMany(_ items: [ApprovalInfo]) async {
        guard !items.isEmpty else { return }
        error = nil
        do {
            finish(try await core.denyMany(items.map(\.id)), items, approved: false)
        } catch let e as CoreError {
            error = e.message
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func finish(_ results: [BatchResult], _ items: [ApprovalInfo], approved: Bool) {
        let done = Set(results.filter(\.ok).map(\.id))
        approvals.removeAll { done.contains($0.id) }
        outcome = BatchOutcome(approved: approved, ok: done.count, failed: results.filter { !$0.ok },
                               shown: Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { $1 }))
    }

    // MARK: Questions

    func answer(_ q: EscalationInfo, text: String) async {
        error = nil
        do {
            try await core.answerEscalation(q.id, answer: text)
            questions.removeAll { $0.id == q.id }
        } catch let e as CoreError {
            error = e.message
        } catch {
            self.error = error.localizedDescription
        }
    }

    func dismiss(_ q: EscalationInfo) async {
        error = nil
        do {
            try await core.dismissEscalation(q.id)
            questions.removeAll { $0.id == q.id }
        } catch let e as CoreError {
            error = e.message
        } catch {
            self.error = error.localizedDescription
        }
    }
}
