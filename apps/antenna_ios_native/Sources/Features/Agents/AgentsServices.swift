// SPDX-License-Identifier: AGPL-3.0-only
// The agents area's three shared models (folders, approvals, live status) made once for the whole app and handed down
// through the environment, plus the glue to the real core: the owner proof over the exact request text (Face ID) and the
// fake core the harness uses.

import SwiftUI

extension CoreCalling {
    /// A request with an owner proof beside it. The real core takes the proof next to the request text it was signed over
    /// (`{"req":…,"proof":…}`, CONTROL §22.2); the fake core takes it as a `proof` argument.
    func callWithProof(_ cmd: String, _ args: [String: CoreValue], proof: CoreValue) async throws -> CoreValue {
        if let e = self as? EmbeddedCore {
            return try await e.call(requestText: requestText(cmd, args), cmd: cmd, proof: proof)
        }
        return try await call(cmd, args.merging(["proof": proof]) { $1 })
    }
}

/// Face ID over `action`'s exact request text: the core's challenge, the signature of the enrolled key, as the `proof`
/// object. nil when Face ID is not enrolled or the owner cancelled.
@MainActor
func faceIDOwnerConfirm(host: CoreHost, core: any CoreCalling) -> OwnerConfirm {
    { action in
        guard let key = await MainActor.run(body: { host.ownerKey }) else { return nil }
        let dir = await MainActor.run { host.touchIdDir }
        do {
            let ch = try await core.call("owner_challenge", [:])
            guard let nonce = ch["nonce"]?.string else { return nil }
            let sig = try await FaceIDKeys.sign(dir, nonce: nonce, request: requestText(action.cmd, action.args), reason: action.reason)
            return .object(["key_id": .string(key.keyId), "nonce": .string(nonce), "sig": .string(sig)])
        } catch {
            return nil
        }
    }
}

/// Wraps the app: makes `Folders`, `ApprovalsStore` and `AgentLive` once, loads them, and puts them (and the owner
/// confirmation) in the environment of everything inside.
struct AgentsServices<Content: View>: View {
    @State private var folders: Folders
    @State private var approvals: ApprovalsStore
    @State private var live: AgentLive
    private let core: any CoreCalling
    private let content: Content
    @Environment(CoreHost.self) private var host: CoreHost?

    init(core: any CoreCalling, @ViewBuilder content: () -> Content) {
        self.core = core
        self.content = content()
        _folders = State(initialValue: Folders(core: core))
        _approvals = State(initialValue: ApprovalsStore(core: core))
        _live = State(initialValue: AgentLive(core: core))
    }

    private var confirm: OwnerConfirm {
        let stub: OwnerConfirm = { _ in .object(["stub": .bool(true)]) }
        if let host { return faceIDOwnerConfirm(host: host, core: core) }
        return stub
    }

    var body: some View {
        content
            .environment(folders)
            .environment(approvals)
            .environment(live)
            .environment(\.agentsConfirmOwner, confirm)
            .task {
                approvals.confirm = confirm
                live.start()
                await folders.load()
                await approvals.load()
            }
    }
}

/// The fake core of the harness: answers from `Fixtures/agents/<cmd>.json` first (the agents screens' own people and
/// folders), then from the shared fixtures. It keeps the one piece of state the approvers screen shows changing (a revoked
/// approver leaves `approvers`) and lists the requests that change something in `AgentsCallLog`, so a UI test reads
/// exactly what went to the core.
final class AgentsFakeCore: CoreCalling, @unchecked Sendable {
    private let base = FakeCore()
    /// Which fixture answers `folders` (a full set of 20 folders for the limit screen).
    private let foldersFixture: String
    private let lock = NSLock()
    private var revoked: Set<String> = []

    /// Requests that only read; every other one is logged.
    private static let reads: Set<String> = [
        "approvals", "escalations", "approvers", "contacts", "agent_catalog", "folders", "group_list", "agent_list",
        "streams", "chats", "history", "pictures", "status", "wake_list", "owner_challenge",
    ]

    init(foldersFixture: String = "folders") { self.foldersFixture = foldersFixture }
    private let folder = Bundle.main.url(forResource: "Fixtures", withExtension: nil)?.appendingPathComponent("agents")

    func call(_ cmd: String, _ args: [String: CoreValue]) async throws -> CoreValue {
        if !Self.reads.contains(cmd) {
            let line = Self.describe(cmd, args)
            await MainActor.run { AgentsCallLog.shared.add(line) }
        }
        if cmd == "approver_remove", let name = args["name"]?.string {
            lock.withLock { _ = revoked.insert(name) }
        }
        let file = cmd == "folders" ? foldersFixture : cmd
        var v: CoreValue
        if let url = folder?.appendingPathComponent("\(file).json"), let data = try? Data(contentsOf: url),
           let fixture = try? JSONDecoder().decode(CoreValue.self, from: data) {
            v = fixture
        } else {
            v = try await base.call(cmd, args)
        }
        if cmd == "approvers" || cmd.hasPrefix("approver_"), case .object(var o) = v, case .array(let list)? = o["approvers"] {
            let gone = lock.withLock { revoked }
            o["approvers"] = .array(list.filter { !gone.contains($0["agent"]?.string ?? "") })
            v = .object(o)
        }
        return v
    }

    func events() -> AsyncStream<CoreEventLine> { base.events() }

    /// `cmd {"key":value,…}` with sorted keys: what a test compares.
    static func describe(_ cmd: String, _ args: [String: CoreValue]) -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let json = (try? enc.encode(CoreValue.object(args))).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        return "\(cmd) \(json)"
    }
}

/// The requests the harness's fake core was asked to carry out, newest last (UI tests read them as `core-calls`).
@MainActor @Observable
final class AgentsCallLog {
    static let shared = AgentsCallLog()
    private(set) var lines: [String] = []

    func add(_ line: String) {
        lines = Array((lines + [line]).suffix(6))
    }
}
