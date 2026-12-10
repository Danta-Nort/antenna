// SPDX-License-Identifier: AGPL-3.0-only
// The prototype shell's entry into a chat (`ChatView(chat:focusOnAppear:)`, opened by the chat list and by
// `-screen chat`): the conversation screen for that chat's contact. The shell can open `ConversationView` directly.
// UI tests over the fake core: `-chatGroup <group ID>` opens that group's conversation instead (its name from
// `group_list`), and `-chatHistoryFixture <name>` / `-chatFixture <cmd>=<name>` answer a command from another fixture.

import SwiftUI

struct ChatView: View {
    let chat: Chat
    var focusOnAppear = false
    @Environment(\.core) private var core

    var body: some View {
        if let overrides = FixtureOverrideCore.overrides {
            content.environment(\.core, FixtureOverrideCore(base: core, files: overrides))
        } else {
            content
        }
    }

    @ViewBuilder
    private var content: some View {
        if let group = FixtureOverrideCore.groupArgument {
            GroupConversationLoader(groupID: group, focusOnAppear: focusOnAppear)
        } else {
            // A chat with one of the contact's agents is its own chat (only its messages, sent to the agent)
            ConversationView(conversation: .contact(id: chat.contact.id, name: chat.title, picture: chat.contact.picture),
                             agent: chat.agent, focusOnAppear: focusOnAppear)
                .id(chat.id)
        }
    }
}

/// A group's conversation once its name is known (`group_list`).
struct GroupConversationLoader: View {
    let groupID: String
    var focusOnAppear = false
    @Environment(\.core) private var core
    @State private var conversation: Conversation?

    var body: some View {
        Group {
            if let conversation {
                ConversationView(conversation: conversation, focusOnAppear: focusOnAppear)
                    .id(conversation.id)
            } else {
                ProgressView()
            }
        }
        .task {
            let name = (try? await core.chatGroups())?.groups.first(where: { $0.groupId == groupID })?.name ?? groupID
            conversation = .group(id: groupID, name: name, picture: Picture(drawn: nil, initials: Picture.initials(of: name)))
        }
    }
}

/// UI tests of one shape of the core's answers (`-core fake`): `history` from `-chatHistoryFixture <name>`, any command
/// from `-chatFixture <cmd>=<name>` (`Fixtures/<name>.json`); every other request and the events from the core
/// underneath.
final class FixtureOverrideCore: CoreCalling, @unchecked Sendable {
    private static var fake: Bool {
        let a = ProcessInfo.processInfo.arguments
        guard let c = a.firstIndex(of: "-core"), c + 1 < a.count else { return false }
        return a[c + 1] == "fake"
    }

    /// The commands answered from another fixture: command → fixture name. Nil without any.
    static let overrides: [String: String]? = {
        guard fake else { return nil }
        let a = ProcessInfo.processInfo.arguments
        var out: [String: String] = [:]
        for (i, arg) in a.enumerated() where i + 1 < a.count {
            if arg == "-chatHistoryFixture" { out["history"] = a[i + 1] }
            if arg == "-chatFixture" {
                let parts = a[i + 1].split(separator: "=", maxSplits: 1).map(String.init)
                if parts.count == 2 { out[parts[0]] = parts[1] }
            }
        }
        return out.isEmpty ? nil : out
    }()

    /// `-chatGroup <id>`: the group whose conversation `-screen chat` opens.
    static let groupArgument: String? = {
        guard fake else { return nil }
        let a = ProcessInfo.processInfo.arguments
        guard let i = a.firstIndex(of: "-chatGroup"), i + 1 < a.count else { return nil }
        return a[i + 1]
    }()

    /// Kept for the callers of the first version (`-chatHistoryFixture` alone).
    static var historyFixture: String? { overrides?["history"] }

    let base: any CoreCalling
    let files: [String: String]

    init(base: any CoreCalling, files: [String: String]) {
        self.base = base
        self.files = files
    }

    convenience init(base: any CoreCalling, historyFile: String) {
        self.init(base: base, files: ["history": historyFile])
    }

    func call(_ cmd: String, _ args: [String: CoreValue]) async throws -> CoreValue {
        if let name = files[cmd],
           let url = Bundle.main.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"),
           let data = try? Data(contentsOf: url) {
            return try JSONDecoder().decode(CoreValue.self, from: data)
        }
        return try await base.call(cmd, args)
    }

    func events() -> AsyncStream<CoreEventLine> { base.events() }
}

#Preview {
    NavigationStack {
        ConversationView(conversation: .contact(id: "0b3f9a1c5d7e2f4a6b8c0d1e2f3a4b5c", name: "Emily Carter",
                                                picture: Picture(drawn: "rabbit", initials: "EC")))
    }
}
