// SPDX-License-Identifier: AGPL-3.0-only
// The Agents tab's model (state/agent_catalog.dart): the catalog the node's directory serves, the contacts that are
// agents ("Mine"), opening an agent's chat (adding it first when needed, no password: the core checks the name against its
// own directory's catalog) and the assistant factory ("Create an assistant"). Agent chats are ordinary chats: they show in
// Chats too.

import Foundation
import SwiftUI

enum CatalogLoad: Sendable { case idle, loading, ready, failed }

/// One of the person's own agents: a contact and its catalog entry, when it has one.
struct MyAgent: Identifiable, Hashable, Sendable {
    var contact: AgentContact
    var entry: CatalogAgent?
    var madeByFactory = false
    var serviceNode = false

    var id: String { contact.linkId }
    var support: Bool { contact.isSupport }
    var assistant: Bool { madeByFactory || serviceNode || (entry?.isAssistant ?? false) }
}

/// The person's own agents, in the order of the list: assistants, then the other agents, then Support. A contact is one when
/// the catalog lists it, it is a factory assistant, its node says it is a service node, or the owner said so (`kinds`).
func myAgents(_ contacts: [AgentContact], catalog: AgentCatalog, kinds: [String: String] = [:]) -> [MyAgent] {
    var assistants: [MyAgent] = []
    var agents: [MyAgent] = []
    var support: MyAgent?
    for c in contacts where !c.blocked {
        if c.isSupport { support = MyAgent(contact: c); continue }
        if let e = catalog.agent(c.username) {
            if e.isAssistant { assistants.append(MyAgent(contact: c, entry: e)) } else { agents.append(MyAgent(contact: c, entry: e)) }
            continue
        }
        let word = kinds[c.row]
        if catalog.isFactoryAssistant(c.username) {
            assistants.append(MyAgent(contact: c, madeByFactory: true))
        } else if c.peerService && word != "person" {
            assistants.append(MyAgent(contact: c, serviceNode: true))
        } else if word == "agent" {
            agents.append(MyAgent(contact: c))
        }
    }
    return assistants + agents + (support.map { [$0] } ?? [])
}

/// The first `@name` in a text (the factory's answer names the new assistant).
func firstMention(_ text: String) -> String? {
    guard let r = text.range(of: "(?<![A-Za-z0-9_])@([A-Za-z][A-Za-z0-9_]{2,31})(?![A-Za-z0-9_])", options: .regularExpression)
    else { return nil }
    return String(text[r].dropFirst()).lowercased()
}

enum AgentChatOutcome: Equatable, Sendable {
    case opened(linkID: String)
    /// The agent was added and waits for the other side: its pending id.
    case pending(id: String)
    case failed
}

@MainActor @Observable
final class AgentsModel {
    private(set) var catalog = AgentCatalog.empty
    private(set) var contacts: [AgentContact] = []
    private(set) var load: CatalogLoad = .idle
    private(set) var creating = false
    /// The owner's own name, sent when adding an agent (`contact_add` `name`).
    var profileName: String?

    private let core: any CoreCalling

    init(core: any CoreCalling) {
        self.core = core
    }

    func ensureLoaded() async {
        if load == .idle { await refresh() }
    }

    func refresh() async {
        if load != .ready { load = .loading }
        do {
            catalog = try await core.agentCatalog()
            load = .ready
        } catch let e as CoreError where e.code == "unknown_cmd" || e.code == "unknown_command" {
            catalog = .empty
            load = .ready
        } catch {
            if load != .ready { load = .failed }
        }
        if let c = try? await core.agentContacts() { contacts = c }
    }

    func mine(kinds: [String: String] = [:]) -> [MyAgent] {
        myAgents(contacts, catalog: catalog, kinds: kinds)
    }

    func contact(ofAgent at: String) -> AgentContact? {
        contacts.first { $0.username?.lowercased() == at }
    }

    /// Open the chat with the catalog agent `at`, adding it first when needed.
    func openAgent(_ at: String) async -> AgentChatOutcome {
        do {
            var c = contact(ofAgent: at)
            if c == nil {
                let r = try await core.addAgentContact(at, name: profileName)
                await refresh()
                if let id = r.pendingId { return .pending(id: id) }
                if let link = r.linkId { c = contacts.first { $0.linkId == link } }
                c = c ?? contact(ofAgent: at)
            }
            guard let c else { return .failed }
            return .opened(linkID: c.linkId)
        } catch {
            return .failed
        }
    }

    /// "Create an assistant": a message to the factory with the name; its answer names the new assistant, whose chat opens.
    func createAssistant(name: String, icon: String?, lang: String?, wait: Duration = .seconds(45), poll: Duration = .seconds(1)) async -> AgentChatOutcome {
        guard let factory = catalog.assistantFactory else { return .failed }
        creating = true
        defer { creating = false }
        var create: [String: CoreValue] = ["name": .string(name.trimmingCharacters(in: .whitespacesAndNewlines))]
        if let icon { create["icon"] = .string(icon) }
        if let lang { create["lang"] = .string(lang) }
        guard let data = try? JSONEncoder().encode(CoreValue.object(["create_assistant": .object(create)])),
              let text = String(data: data, encoding: .utf8) else { return .failed }
        do {
            var c = contact(ofAgent: factory)
            if c == nil {
                let r = try await core.addAgentContact(factory, name: profileName)
                await refresh()
                if let id = r.pendingId {
                    // Added, but not reachable yet: the request goes once it is
                    return .pending(id: id)
                }
                c = contacts.first { $0.linkId == r.linkId } ?? contact(ofAgent: factory)
            }
            guard let c else { return .failed }
            let before = try await core.recentMessages(c.linkId, limit: 1).last?.seq ?? -1
            try await core.sendText(c.linkId, text)
            var waited = Duration.zero
            while waited < wait {
                try? await Task.sleep(for: poll)
                waited += poll
                let answer = try await core.recentMessages(c.linkId, limit: 5).first { $0.seq > before && $0.incoming }
                if let at = answer.flatMap({ firstMention($0.text) }) {
                    let r = await openAgent(at)
                    if r != .failed { return r }
                    break
                }
                if answer != nil { break }
            }
            return .opened(linkID: c.linkId)
        } catch {
            return .failed
        }
    }
}
