// SPDX-License-Identifier: AGPL-3.0-only
// The agents area on its own, for UI tests and screenshots: `-screen agents-tab | agents-folders | agents-approvals |
// agents-approvers` opens one screen over a fake core (the agents' own Fixtures/agents first), composed the way the shell
// composes them, with the requests the core was asked to carry out as `core-calls`. The shell's WindowGroup asks
// `AgentsHarness.fromArguments()` first.

import SwiftUI

struct AgentsHarness: View {
    enum Screen: String { case tab = "agents-tab", folders = "agents-folders", approvals = "agents-approvals", approvers = "agents-approvers"
        case live = "agents-live", foldersFull = "agents-folders-full"
    }

    let screen: Screen
    @State private var core: AgentsFakeCore
    @State private var opened: String?

    init(screen: Screen) {
        self.screen = screen
        _core = State(initialValue: AgentsFakeCore(foldersFixture: screen == .foldersFull ? "folders_full" : "folders"))
    }

    @MainActor static func fromArguments() -> AgentsHarness? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-screen"), i + 1 < args.count, let s = Screen(rawValue: args[i + 1]) else { return nil }
        return AgentsHarness(screen: s)
    }

    var body: some View {
        AgentsServices(core: core) {
            NavigationStack {
                switch screen {
                case .tab: AgentsTab(onOpen: { opened = $0 }, onPending: { opened = "pending:\($0)" })
                case .folders, .foldersFull: FolderDemoList()
                case .live: LiveDemo()
                case .approvals: ApprovalsView()
                case .approvers: ApproversView()
                }
            }
            .overlay(alignment: .bottomLeading) {
                // What the fake core was asked to do (UI tests compare it); taps go through it
                let calls = AgentsCallLog.shared.lines
                if !calls.isEmpty {
                    Text(verbatim: calls.joined(separator: "\n")).font(.caption2.monospaced()).foregroundStyle(.tertiary)
                        .lineLimit(2).padding(.horizontal, 12).padding(.bottom, 2)
                        .allowsHitTesting(false)
                        .accessibilityLabel(Text(verbatim: calls.joined(separator: "\n")))
                        .accessibilityIdentifier("core-calls")
                }
            }
            .overlay(alignment: .bottom) {
                if let opened {
                    Text("opened \(opened)").font(.caption).padding(8).glassEffect(.regular, in: .capsule)
                        .accessibilityIdentifier("opened-chat")
                }
            }
        }
        .environment(\.core, core)
    }
}

/// What `AgentLive` holds for the agent's chat: the text as it grows, then nothing once the final message is in the history.
private struct LiveDemo: View {
    @Environment(AgentLive.self) private var live

    var body: some View {
        let streams = live.streams(of: "c4")
        VStack(spacing: 16) {
            if let s = streams.last {
                Text(s.text).font(.title3).accessibilityIdentifier("live-text")
                Text(s.state == .streaming ? "streaming" : "awaiting").accessibilityIdentifier("live-state")
            } else {
                Text("no live stream").accessibilityIdentifier("live-empty")
            }
            AgentStatusLine(contactID: "c4")
        }
        .padding()
    }
}

/// A chat list as the shell shows it: the folder bar floats over it and filters the rows, the approvals banner sits on top.
private struct FolderDemoList: View {
    @Environment(Folders.self) private var folders
    @State private var selection = FolderID.all

    var body: some View {
        let rows = folders.filter(folders.chats, in: selection) { $0.row }
        List(rows) { chat in
            HStack {
                AgentAvatar(name: chat.title, size: 44)
                Text(chat.title).font(.headline)
                Spacer()
                if chat.unread > 0 { Text("\(chat.unread)").font(.caption.bold()).foregroundStyle(.secondary) }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("chat-\(chat.row)")
        }
        .listStyle(.plain)
        .accessibilityIdentifier("chat-list")
        .safeAreaInset(edge: .top) {
            VStack(spacing: 6) {
                FoldersBar(selection: $selection)
                ApprovalsBanner()
            }
        }
        .navigationTitle("Chats")
        .navigationBarTitleDisplayMode(.inline)
    }
}
