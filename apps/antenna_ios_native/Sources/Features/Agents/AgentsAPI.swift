// SPDX-License-Identifier: AGPL-3.0-only
// The typed requests of the agents area, in the shapes of crates/antenna-proto (control.rs, control/approvers.rs,
// control/escalations.rs, control/stop.rs, catalog.rs). Owner commands that take the password also take an owner proof
// (a Face ID signature over the exact request, CONTROL §22.2); here the proof is a JSON object the core agent's
// `confirmOwner` makes, sent as `proof` with the password fields empty.

import Foundation
import SwiftUI

// MARK: - Owner proof seam

/// What the owner is about to confirm: the command and its arguments exactly as they will be sent, and the reason Face ID
/// shows ("approve sending a message to Emily").
struct OwnerAction: Sendable {
    var cmd: String
    var args: [String: CoreValue]
    var reason: String
}

/// Asks the owner (Face ID) and returns the `proof` object for the request, or nil when the owner cancelled. The core
/// agent provides the real one; the default here answers with a stub proof so `-core fake` runs end to end.
typealias OwnerConfirm = @Sendable (OwnerAction) async -> CoreValue?

extension EnvironmentValues {
    @Entry var agentsConfirmOwner: OwnerConfirm = { _ in .object(["stub": .bool(true)]) }
}

// MARK: - Catalog

typealias LocalizedText = [String: String]

/// The text in the person's language: the exact tag, its base language, English, any.
func catalogText(_ text: LocalizedText, lang: String = Locale.current.identifier(.bcp47)) -> String {
    let base = lang.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? lang
    return text[lang] ?? text[base] ?? text["en"] ?? text.values.sorted().first ?? ""
}

struct CatalogCategory: Decodable, Hashable, Sendable {
    var id: String
    var title: LocalizedText = [:]
}

struct CatalogAgent: Decodable, Hashable, Sendable, Identifiable {
    var at: String
    var category: String
    var kind: String = "agent"
    var name: LocalizedText = [:]
    var line: LocalizedText = [:]
    var icon: String?
    var listed: Bool = true

    var id: String { at }
    var isAssistant: Bool { kind == "assistant" }

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: Keys.self)
        at = (try c.decodeIfPresent(String.self, forKey: .at) ?? "").lowercased()
        category = try c.decodeIfPresent(String.self, forKey: .category) ?? ""
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "agent"
        name = try c.decodeIfPresent(LocalizedText.self, forKey: .name) ?? [:]
        line = try c.decodeIfPresent(LocalizedText.self, forKey: .line) ?? [:]
        icon = try c.decodeIfPresent(String.self, forKey: .icon)
        listed = try c.decodeIfPresent(Bool.self, forKey: .listed) ?? true
    }

    private enum Keys: String, CodingKey { case at, category, kind, name, line, icon, listed }
}

struct AgentCatalog: Decodable, Hashable, Sendable {
    var categories: [CatalogCategory] = []
    var agents: [CatalogAgent] = []
    var assistantFactory: String?
    var assistantPrefix: String?

    static let empty = AgentCatalog()

    init() {}

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: Keys.self)
        categories = try c.decodeIfPresent([CatalogCategory].self, forKey: .categories) ?? []
        agents = try c.decodeIfPresent([CatalogAgent].self, forKey: .agents) ?? []
        if let f = try c.decodeIfPresent(String.self, forKey: .assistantFactory), !f.isEmpty {
            assistantFactory = f.lowercased()
            if let p = try c.decodeIfPresent(String.self, forKey: .assistantPrefix),
               p.range(of: "^[a-z][a-z0-9_]{1,15}$", options: .regularExpression) != nil {
                assistantPrefix = p
            }
        }
    }

    private enum Keys: String, CodingKey { case categories, agents, assistantFactory, assistantPrefix }

    private static func bare(_ name: String) -> String {
        (name.hasPrefix("@") ? String(name.dropFirst()) : name).lowercased()
    }

    func agent(_ name: String?) -> CatalogAgent? {
        guard let name else { return nil }
        let n = Self.bare(name)
        return agents.first { $0.at == n }
    }

    func isFactoryAssistant(_ name: String?) -> Bool {
        guard let p = assistantPrefix, let name else { return false }
        let n = Self.bare(name)
        return n.count > p.count && n.hasPrefix(p)
    }

    func listed(in category: String) -> [CatalogAgent] {
        agents.filter { $0.listed && $0.category == category }
    }
}

// MARK: - Contacts as the agents area needs them

/// The few fields of a `contacts` entry the agents area reads.
struct AgentContact: Decodable, Hashable, Sendable, Identifiable {
    var label: String
    var linkId: String
    var username: String?
    var peerName: String?
    var peerService: Bool = false
    var closeness: String?
    var state: String?
    var unread: Int = 0
    var trust: Int = 0

    var id: String { linkId }
    var displayName: String { peerName?.isEmpty == false ? peerName! : label }
    var blocked: Bool { closeness == "blocked" }
    var row: String { "link:\(linkId)" }
    /// Antenna Support: the one contact the app itself names (state/support_contact.dart).
    var isSupport: Bool { username?.lowercased() == "antenna_support" }

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: Keys.self)
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? ""
        linkId = try c.decodeIfPresent(String.self, forKey: .linkId) ?? ""
        username = try c.decodeIfPresent(String.self, forKey: .username)
        peerName = try c.decodeIfPresent(String.self, forKey: .peerName)
        peerService = try c.decodeIfPresent(Bool.self, forKey: .peerService) ?? false
        closeness = try c.decodeIfPresent(String.self, forKey: .closeness)
        state = try c.decodeIfPresent(String.self, forKey: .state)
        unread = try c.decodeIfPresent(Int.self, forKey: .unread) ?? 0
        trust = try c.decodeIfPresent(Int.self, forKey: .trust) ?? 0
    }

    init(label: String, linkId: String, username: String? = nil) {
        self.label = label
        self.linkId = linkId
        self.username = username
    }

    private enum Keys: String, CodingKey { case label, linkId, username, peerName, peerService, closeness, state, unread, trust }
}

// MARK: - Approvals and questions

struct Grants: Decodable, Hashable, Sendable {
    var read: String = ""
    var write: String = ""
    var commands: String = ""
    var send: String = ""

    init() {}

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: Keys.self)
        read = try c.decodeIfPresent(String.self, forKey: .read) ?? ""
        write = try c.decodeIfPresent(String.self, forKey: .write) ?? ""
        commands = try c.decodeIfPresent(String.self, forKey: .commands) ?? ""
        send = try c.decodeIfPresent(String.self, forKey: .send) ?? ""
    }

    private enum Keys: String, CodingKey { case read, write, commands, send }
}

struct DecidedBy: Decodable, Hashable, Sendable {
    var agent: String
    var device: String?
    var reason: String = ""
    var atMs: Int64 = 0
}

/// An approver's answer that did not count (`delegate_refused`, control/approvers.rs): the request waits for the owner.
struct DelegateNote: Decodable, Hashable, Sendable {
    var agent: String
    var device: String?
    var why: String = ""
    var message: String = ""
    var atMs: Int64 = 0
}

struct ApprovalInfo: Decodable, Hashable, Sendable, Identifiable {
    var id: String
    var state: String = "pending"
    var quiet: Bool = false
    var requester: String = ""
    var contact: String = ""
    var contactTrust: Int = 0
    var action: String = ""
    var target: String?
    var reasons: [String] = []
    var grants: Grants = Grants()
    var quote: String = ""
    var fingerprint: String = ""
    var createdMs: Int64 = 0
    var expiresMs: Int64 = 0
    var linkId: String?
    var completes: Bool = false
    var decidedBy: DecidedBy?
    var delegateRefused: DelegateNote?
    /// Approver labels (`volna`, `volna@Mac mini`) that may answer it in the owner's place.
    var answerableBy: [String] = []

    var pending: Bool { state == "pending" }

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: Keys.self)
        id = try c.decode(String.self, forKey: .id)
        state = try c.decodeIfPresent(String.self, forKey: .state) ?? "pending"
        quiet = try c.decodeIfPresent(Bool.self, forKey: .quiet) ?? false
        requester = try c.decodeIfPresent(String.self, forKey: .requester) ?? ""
        contact = try c.decodeIfPresent(String.self, forKey: .contact) ?? ""
        contactTrust = try c.decodeIfPresent(Int.self, forKey: .contactTrust) ?? 0
        action = try c.decodeIfPresent(String.self, forKey: .action) ?? ""
        target = try c.decodeIfPresent(String.self, forKey: .target)
        reasons = try c.decodeIfPresent([String].self, forKey: .reasons) ?? []
        grants = try c.decodeIfPresent(Grants.self, forKey: .grants) ?? Grants()
        quote = try c.decodeIfPresent(String.self, forKey: .quote) ?? ""
        fingerprint = try c.decodeIfPresent(String.self, forKey: .fingerprint) ?? ""
        createdMs = try c.decodeIfPresent(Int64.self, forKey: .createdMs) ?? 0
        expiresMs = try c.decodeIfPresent(Int64.self, forKey: .expiresMs) ?? 0
        linkId = try c.decodeIfPresent(String.self, forKey: .linkId)
        completes = try c.decodeIfPresent(Bool.self, forKey: .completes) ?? false
        decidedBy = try c.decodeIfPresent(DecidedBy.self, forKey: .decidedBy)
        delegateRefused = try c.decodeIfPresent(DelegateNote.self, forKey: .delegateRefused)
        answerableBy = try c.decodeIfPresent([String].self, forKey: .answerableBy) ?? []
    }

    private enum Keys: String, CodingKey {
        case id, state, quiet, requester, contact, contactTrust, action, target, reasons, grants, quote, fingerprint
        case createdMs, expiresMs, linkId, completes, decidedBy, delegateRefused, answerableBy
    }
}

struct TaintInfo: Decodable, Hashable, Sendable {
    var contact: String
    var level: Int = 0
}

struct EscalationInfo: Decodable, Hashable, Sendable, Identifiable {
    var id: String
    var agent: String
    var to: String = "owner"
    var question: String
    var state: String = "open"
    var answer: String?
    var createdMs: Int64 = 0
    var team: String?
    var readFrom: [TaintInfo] = []

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: Keys.self)
        id = try c.decode(String.self, forKey: .id)
        agent = try c.decodeIfPresent(String.self, forKey: .agent) ?? ""
        to = try c.decodeIfPresent(String.self, forKey: .to) ?? "owner"
        question = try c.decodeIfPresent(String.self, forKey: .question) ?? ""
        state = try c.decodeIfPresent(String.self, forKey: .state) ?? "open"
        answer = try c.decodeIfPresent(String.self, forKey: .answer)
        createdMs = try c.decodeIfPresent(Int64.self, forKey: .createdMs) ?? 0
        team = try c.decodeIfPresent(String.self, forKey: .team)
        readFrom = try c.decodeIfPresent([TaintInfo].self, forKey: .readFrom) ?? []
    }

    private enum Keys: String, CodingKey { case id, agent, to, question, state, answer, createdMs, team, readFrom }
}

struct ApprovalsReply: Decodable, Sendable {
    var approvals: [ApprovalInfo] = []
    var hiddenQuiet: Int = 0

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: Keys.self)
        approvals = try c.decodeIfPresent([ApprovalInfo].self, forKey: .approvals) ?? []
        hiddenQuiet = try c.decodeIfPresent(Int.self, forKey: .hiddenQuiet) ?? 0
    }

    private enum Keys: String, CodingKey { case approvals, hiddenQuiet }
}

/// One item of `approve_many` / `deny_many`: ok, or the error the core gave.
struct BatchResult: Hashable, Sendable {
    var id: String
    var ok: Bool
    var errorCode: String?
    var errorMessage: String?

    init(_ v: CoreValue) {
        id = v["id"]?.string ?? ""
        let err = v["error"]
        errorCode = err?["code"]?.string
        errorMessage = err?["message"]?.string
        ok = err == nil || err == CoreValue.null
    }
}

// MARK: - Approvers

struct ApproverInfo: Decodable, Hashable, Sendable, Identifiable {
    var agent: String
    var contact: String?
    var linkId: String?
    var agents: [String]?
    var kinds: [String]?
    var stale: Bool = false
    var createdMs: Int64 = 0

    var id: String { "\(agent)@\(contact ?? "")" }

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: Keys.self)
        agent = try c.decode(String.self, forKey: .agent)
        contact = try c.decodeIfPresent(String.self, forKey: .contact)
        linkId = try c.decodeIfPresent(String.self, forKey: .linkId)
        agents = try c.decodeIfPresent([String].self, forKey: .agents)
        kinds = try c.decodeIfPresent([String].self, forKey: .kinds)
        stale = try c.decodeIfPresent(Bool.self, forKey: .stale) ?? false
        createdMs = try c.decodeIfPresent(Int64.self, forKey: .createdMs) ?? 0
    }

    private enum Keys: String, CodingKey { case agent, contact, linkId, agents, kinds, stale, createdMs }
}

struct DelegatedAnswer: Decodable, Hashable, Sendable, Identifiable {
    var approvalId: String
    var requester: String = ""
    var approver: String
    var decision: String
    var summary: String = ""
    var atMs: Int64 = 0

    var id: String { approvalId }

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: Keys.self)
        approvalId = try c.decode(String.self, forKey: .approvalId)
        requester = try c.decodeIfPresent(String.self, forKey: .requester) ?? ""
        approver = try c.decodeIfPresent(String.self, forKey: .approver) ?? ""
        decision = try c.decodeIfPresent(String.self, forKey: .decision) ?? ""
        summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        atMs = try c.decodeIfPresent(Int64.self, forKey: .atMs) ?? 0
    }

    private enum Keys: String, CodingKey { case approvalId, requester, approver, decision, summary, atMs }
}

struct ApproversReply: Decodable, Sendable {
    var approvers: [ApproverInfo] = []
    var answers: [DelegatedAnswer] = []

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: Keys.self)
        approvers = try c.decodeIfPresent([ApproverInfo].self, forKey: .approvers) ?? []
        answers = try c.decodeIfPresent([DelegatedAnswer].self, forKey: .answers) ?? []
    }

    private enum Keys: String, CodingKey { case approvers, answers }
}

/// The kinds of request an approver may answer (control/approvers.rs `DELEGABLE_KINDS`).
let delegableKinds = ["send_message", "share_file", "request_file", "accept_file"]

// MARK: - Agents (tokens, escalation, stop)

struct AgentSummary: Decodable, Hashable, Sendable, Identifiable {
    var name: String
    var createdMs: Int64 = 0
    var everyone: Bool = false
    var boundComm: String?
    var boundAlive: Bool?
    var lastSeenMs: Int64?
    var mcpProcesses: Int?

    var id: String { name }

    private enum Keys: String, CodingKey { case name, createdMs, everyone, session }
    private enum SessionKeys: String, CodingKey { case boundComm, boundAlive, lastSeenMs, mcpProcesses }

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: Keys.self)
        name = try c.decode(String.self, forKey: .name)
        createdMs = try c.decodeIfPresent(Int64.self, forKey: .createdMs) ?? 0
        everyone = try c.decodeIfPresent(Bool.self, forKey: .everyone) ?? false
        if let s = try? c.nestedContainer(keyedBy: SessionKeys.self, forKey: .session) {
            boundComm = try s.decodeIfPresent(String.self, forKey: .boundComm)
            boundAlive = try s.decodeIfPresent(Bool.self, forKey: .boundAlive)
            lastSeenMs = try s.decodeIfPresent(Int64.self, forKey: .lastSeenMs)
            mcpProcesses = try s.decodeIfPresent(Int.self, forKey: .mcpProcesses)
        }
    }
}

struct AgentStopped: Decodable, Hashable, Sendable {
    var agent: String
    var how: String = "none"
    var processes: Int = 0
    var left: Int = 0
}

// MARK: - Requests

extension CoreCalling {
    func agentCatalog() async throws -> AgentCatalog {
        let ok = try await call("agent_catalog", [:])
        guard let c = ok["catalog"] else { return .empty }
        return try JSONDecoder.core.decode(AgentCatalog.self, from: JSONEncoder().encode(c))
    }

    func agentContacts() async throws -> [AgentContact] {
        let ok = try await call("contacts", [:])
        guard case .array(let a)? = ok["contacts"] else { return [] }
        return a.compactMap { try? JSONDecoder.core.decode(AgentContact.self, from: JSONEncoder().encode($0)) }
    }

    /// `contact_add` for a catalog agent by its `@name`, no password: trust 2, as the Flutter app adds one. The reply is
    /// a linked contact (`link_id`) or a pending one (`id`).
    func addAgentContact(_ at: String, name: String?) async throws -> (linkId: String?, pendingId: String?) {
        var args: [String: CoreValue] = ["username": .string(at), "trust": .int(2), "password": .string("")]
        if let name, !name.isEmpty { args["name"] = .string(name) }
        let ok = try await call("contact_add", args)
        if ok["type"]?.string == "pending" { return (nil, ok["id"]?.string) }
        return (ok["link_id"]?.string, nil)
    }

    /// `send` without waiting for the delivery.
    func sendText(_ contact: String, _ text: String) async throws {
        _ = try await call("send", ["contact": .string(contact), "text": .string(text), "wait_ms": .int(0)])
    }

    /// The newest messages of a chat as (seq, incoming, text), oldest first.
    func recentMessages(_ contact: String, limit: Int = 5) async throws -> [(seq: Int64, incoming: Bool, text: String)] {
        let ok = try await call("history", ["contact": .string(contact), "limit": .int(Int64(limit))])
        guard case .array(let a)? = ok["messages"] else { return [] }
        return a.compactMap { m in
            guard case .int(let seq)? = m["seq"] else { return nil }
            return (seq, m["direction"]?.string == "in", m["text"]?.string ?? "")
        }.sorted { $0.seq < $1.seq }
    }

    func approvalsList(all: Bool = false) async throws -> ApprovalsReply {
        try await call("approvals", ["all": .bool(all)], as: ApprovalsReply.self)
    }

    /// The arguments the owner's proof is made over (the password field empty); the proof is added when the request goes.
    func approveArgs(_ a: ApprovalInfo) -> [String: CoreValue] {
        ["id": .string(a.id), "password": .string(""), "fingerprint": .string(a.fingerprint)]
    }

    func approveManyArgs(_ items: [ApprovalInfo]) -> [String: CoreValue] {
        [
            "items": .array(items.map { .object(["id": .string($0.id), "fingerprint": .string($0.fingerprint)]) }),
            "password": .string(""),
        ]
    }

    /// Approve one request; the owner proof replaces the password.
    func approve(_ a: ApprovalInfo, proof: CoreValue) async throws {
        _ = try await callWithProof("approve", approveArgs(a), proof: proof)
    }

    func approveMany(_ items: [ApprovalInfo], proof: CoreValue) async throws -> [BatchResult] {
        batchResults(try await callWithProof("approve_many", approveManyArgs(items), proof: proof))
    }

    /// Deny needs neither the password nor a proof (D-84).
    func deny(_ id: String, hour: Bool = false) async throws {
        _ = try await call("deny", ["id": .string(id), "hour": .bool(hour)])
    }

    func denyMany(_ ids: [String], hour: Bool = false) async throws -> [BatchResult] {
        batchResults(try await call("deny_many", ["ids": .array(ids.map { .string($0) }), "hour": .bool(hour)]))
    }

    private func batchResults(_ ok: CoreValue) -> [BatchResult] {
        guard case .array(let a)? = ok["results"] else { return [] }
        return a.map(BatchResult.init)
    }

    func escalationsList(all: Bool = false) async throws -> [EscalationInfo] {
        let ok = try await call("escalations", ["all": .bool(all)])
        guard case .array(let a)? = ok["escalations"] else { return [] }
        return a.compactMap { try? JSONDecoder.core.decode(EscalationInfo.self, from: JSONEncoder().encode($0)) }
    }

    func answerEscalation(_ id: String, answer: String) async throws {
        _ = try await call("escalation_answer", ["id": .string(id), "answer": .string(answer)])
    }

    func dismissEscalation(_ id: String) async throws {
        _ = try await call("escalation_answer", ["id": .string(id), "dismiss": .bool(true)])
    }

    func approversList() async throws -> ApproversReply {
        try await call("approvers", [:], as: ApproversReply.self)
    }

    /// Setting or widening an approver takes the password, or the owner proof in its place.
    func approverSetArgs(name: String, contact: String?, agents: [String]?, kinds: [String]?) -> [String: CoreValue] {
        var a: [String: CoreValue] = ["name": .string(name), "password": .string("")]
        if let contact { a["contact"] = .string(contact) }
        if let agents { a["agents"] = .array(agents.map { .string($0) }) }
        if let kinds { a["kinds"] = .array(kinds.map { .string($0) }) }
        return a
    }

    /// Narrowing and removing need only an owner session.
    func approverNarrow(name: String, contact: String?, agents: [String]?, kinds: [String]?) async throws {
        var a: [String: CoreValue] = ["name": .string(name)]
        if let contact { a["contact"] = .string(contact) }
        if let agents { a["agents"] = .array(agents.map { .string($0) }) }
        if let kinds { a["kinds"] = .array(kinds.map { .string($0) }) }
        _ = try await call("approver_narrow", a)
    }

    func approverRemove(name: String, contact: String?) async throws {
        var a: [String: CoreValue] = ["name": .string(name)]
        if let contact { a["contact"] = .string(contact) }
        _ = try await call("approver_remove", a)
    }

    func agentList() async throws -> [AgentSummary] {
        let ok = try await call("agent_list", [:])
        guard case .array(let a)? = ok["agents"] else { return [] }
        return a.compactMap { try? JSONDecoder.core.decode(AgentSummary.self, from: JSONEncoder().encode($0)) }
    }

    /// Where an agent's questions go: `to` nil is the owner, else a contact. Takes the password or the owner proof.
    func agentEscalateArgs(name: String, to: String?) -> [String: CoreValue] {
        ["name": .string(name), "to": to.map { .string($0) } ?? .null, "password": .string("")]
    }

    /// Where an agent's questions go, confirmed by the owner's proof.
    func agentEscalate(name: String, to: String?, proof: CoreValue) async throws {
        _ = try await callWithProof("agent_escalate", agentEscalateArgs(name: name, to: to), proof: proof)
    }

    /// Set an approver (the password or the owner proof).
    func approverSet(name: String, contact: String?, agents: [String]?, kinds: [String]?, proof: CoreValue) async throws {
        _ = try await callWithProof("approver_set", approverSetArgs(name: name, contact: contact, agents: agents, kinds: kinds), proof: proof)
    }

    func agentStop(_ agent: String) async throws -> AgentStopped {
        try await call("agent_stop", ["agent": .string(agent)], as: AgentStopped.self)
    }
}
