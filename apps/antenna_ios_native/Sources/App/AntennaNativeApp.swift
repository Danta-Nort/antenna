// SPDX-License-Identifier: AGPL-3.0-only
// The native iPhone app (D-237): the real core in this process by default (`EmbeddedCore`, its gate, its park), or the
// fake one over Fixtures/ with `-core fake` (screenshots, UI tests of single screens). The system tab bar (Liquid Glass
// on iOS 26) with Chats, Agents, Calls and Settings; navigation stacks with large titles. Launch arguments:
//   -core fake|real          the core (default real)
//   -screen chats|chat|agents|calls|settings|profile|security|media   open a screen directly (screenshots; `media`:
//                            every media bubble over the fake core's fixtures, MediaLab)
//   -UITestsMuted YES        accepted (the app plays no sound yet)
//   -gate <name>             with `-core fake`, debug builds: the start and the gate over Fixtures/gate-<name>.json
//   -resetSettings YES       debug builds: Settings' choices on this phone start from none (UI tests)
// Links the system opens go to LinkRouter.

import SwiftUI
import UserNotifications

@main
struct AntennaNativeApp: App {
    @State private var launch = Launch.fromArguments()
    /// The device token and pushes handed to the app (AppDelegate.swift)
    @UIApplicationDelegateAdaptor(NativeAppDelegate.self) private var appDelegate

    init() {
        StartTiming.mark("app_init")
        #if DEBUG || LIVE_HOOKS
        LiveLogFile.start()
        #endif
        // Before the launch finishes, so a tap that launched the app reaches it (NotificationOpen.swift)
        UNUserNotificationCenter.current().delegate = NotificationDelegate.shared
        // The system's reports of this app's crashes and hangs, kept for Support (CrashReports.swift)
        MainActor.assumeIsolated { CrashReports.shared.start() }
        #if DEBUG || LIVE_HOOKS
        // The live test's stand-in for a tapped notification at a cold start (`-live-open-first`): the first person
        // chat, by the same path as a real tap (it cannot know the link's thread)
        if ProcessInfo.processInfo.arguments.contains("-live-open-first") {
            MainActor.assumeIsolated { NotificationOpen.shared.pendingThread = NotificationOpen.liveFirstChat }
        }
        #endif
        // The real core starts now, not after the first frame: its folders, keys and state are ready by the time the
        // gate draws (the first screen waited half a second for a view's task otherwise)
        if !Launch.fromArguments().fake, AgentsHarness.fromArguments() == nil {
            MainActor.assumeIsolated { CoreHost.startShared() }
        }
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if let harness = AgentsHarness.fromArguments() {
                    harness
                } else if launch.fake, let chats = ChatsHarness.fromArguments() {
                    chats
                } else if launch.fake, let screen = ContactsScreens.fromArguments() {
                    // `-chatFixture <cmd>=<fixture>` answers a command from another fixture here too
                    screen.environment(\.core, FixtureOverrideCore.overrides.map {
                        FixtureOverrideCore(base: FakeCore(), files: $0) as any CoreCalling
                    } ?? FakeCore())
                } else if launch.fake {
                    FakeRoot(start: launch.screen)
                } else {
                    RealRoot(start: launch.screen)
                }
            }
            .onOpenURL { _ = LinkRouter.shared.handle($0) }
            // Outside the roots no view has a core: one put here by mistake fails loudly, never reads demo data
            // (the profile sheet once sat here and showed the fake core's contacts on a phone, NoCore.swift)
            .environment(\.core, NoCore())
            .appPreferences()
        }
    }
}

/// What the launch arguments ask for.
struct Launch {
    var fake = false
    var screen: LaunchScreen = .chats

    static func value(_ name: String) -> String? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    static func fromArguments() -> Launch {
        Launch(fake: value("-core") == "fake", screen: value("-screen").flatMap(LaunchScreen.init(rawValue:)) ?? .chats)
    }
}

enum LaunchScreen: String {
    case chats, chat, agents, calls, settings, profile, security, media
}

/// The fake core: the screens over Fixtures/, no gate.
private struct FakeRoot: View {
    let start: LaunchScreen
    @State private var state = AppState(core: FakeCore())

    var body: some View {
        #if DEBUG
        // `-gate <name>`: the start, the gate and Security over a scripted core (Features/Security/GateFake.swift)
        if let gate = GateScenario.fromArguments() {
            GateFakeRoot(scenario: gate, start: start)
        } else {
            screens
        }
        #else
        screens
        #endif
    }

    private var screens: some View {
        Group {
            if start == .media {
                MediaLab()
            } else {
                RootView(start: start)
            }
        }
            .environment(state)
            .environment(\.core, state.core)
            .environment(CallManager.shared)
            .task {
                CallManager.shared.configureForApp(core: state.core)
                await state.start()
            }
    }
}

/// The real core: starting, the gate, then the app.
private struct RealRoot: View {
    let start: LaunchScreen
    @State private var host = CoreHost.shared
    @State private var state = AppState(core: EmbeddedCore.shared)

    var body: some View {
        Group {
            switch host.phase {
            case .starting, .failed: StartView()
            case .uninitialized, .locked, .loginRequired: GateView()
            case .unlocked:
                RootView(start: start)
                    .task {
                        await state.start()
                        #if DEBUG || LIVE_HOOKS
                        await LiveHooks.run(state: state)
                        #endif
                    }
            }
        }
        // A new node's profile page, once, after its PIN (Features/Onboarding/ProfileSetupView.swift); inside the
        // environment below, so the page talks to this core
        .firstRunProfile(host.phase)
        .environment(host)
        .environment(state)
        .environment(\.core, state.core)
        .environment(CallManager.shared)
        .task {
            CallManager.shared.configureForApp(core: state.core)
            await host.start()
        }
    }
}

enum RootTab: Hashable { case chats, agents, calls, settings }

struct RootView: View {
    let start: LaunchScreen
    @Environment(AppState.self) private var state
    @State private var tab: RootTab = .chats
    @State private var chatsPath: [Chat] = []
    /// A group conversation pushed on the Chats stack (the chat list's `Chat` path is for contacts).
    @State private var groupChat: Conversation?
    @State private var showProfile = false
    @State private var started = false
    @State private var sheet: RootSheet?

    var body: some View {
        AgentsServices(core: state.core) { tabs }
            // Inside the root's environment, so the contact page, a group's info and "Add this contact?" talk to the
            // same core as the chat they were opened from (a link opened at the gate waits for the unlock)
            .contactLinkSheets()
    }

    private var tabs: some View {
        TabView(selection: $tab) {
            Tab(tr("navChats"), systemImage: "bubble.left.and.bubble.right.fill", value: RootTab.chats) {
                NavigationStack(path: $chatsPath) {
                    ChatsView()
                        .tourTarget(.chatList)
                        .toolbar {
                            ToolbarItem(placement: .topBarTrailing) {
                                Menu {
                                    Button { sheet = .addContact } label: {
                                        Label(tr("addContactTitle"), systemImage: "person.badge.plus")
                                    }
                                    Button { sheet = .newGroup } label: {
                                        Label(tr("groupNew"), systemImage: "person.3")
                                    }
                                    Button { sheet = .myQR } label: {
                                        Label(tr("myQrTitle"), systemImage: "qrcode")
                                    }
                                    Button { sheet = .requests } label: {
                                        Label(tr("requestsTitle"), systemImage: "tray")
                                    }
                                } label: {
                                    Image(systemName: "square.and.pencil")
                                        .tourTarget(.newContact)
                                }
                                .accessibilityIdentifier("compose-menu")
                            }
                        }
                        // Each conversation is its own screen (.id): a path replaced in place (a tapped notification,
                        // Message on a profile card) must never keep the previous chat's model under the new header
                        .navigationDestination(item: $groupChat) { ConversationView(conversation: $0).id($0.id) }
                        .navigationDestination(for: Chat.self) { chat in
                            ChatView(chat: chat, focusOnAppear: start == .chat)
                                .task(id: chat.id) { await state.open(chat) }
                                .onDisappear { state.close(chat) }
                                .id(chat.id)
                        }
                }
            }
            .badge(state.chats.reduce(0) { $0 + ($1.muted ? 0 : $1.unread) })
            Tab(tr("navAgents"), systemImage: "sparkles", value: RootTab.agents) {
                NavigationStack {
                    AgentsTab(onOpen: openChat)
                }
            }
            Tab(tr("navCalls"), systemImage: "phone.fill", value: RootTab.calls) {
                NavigationStack {
                    CallsTab()
                }
            }
            Tab(tr("navSettings"), systemImage: "gear", value: RootTab.settings) {
                NavigationStack {
                    SettingsView(showProfileOnAppear: showProfile)
                }
            }
        }
        .callLayer()
        // The tour from Settings → Help (Features/Onboarding/Tour.swift)
        .tourLayer(tab: $tab)
        .sheet(item: $sheet) { which in
            NavigationStack {
                switch which {
                case .addContact: AddContactView(asSheet: true, onOpenChat: openChat)
                case .newGroup: NewGroupView(onCreated: openGroup)
                case .myQR: MyQRView()
                case .requests: RequestsView(onOpenChat: openChat)
                }
            }
        }
        .task(id: "\(state.loaded) \(NotificationOpen.shared.pendingThread ?? "")") {
            await openNotified()
        }
        // Settings → Help's Support chat and Invite friends' Add contact open a chat here (SupportContact.swift)
        .onReceive(NotificationCenter.default.publisher(for: .antennaOpenChat)) { n in
            if let id = n.object as? String { openChat(id) } else { tab = .chats }
        }
        // The built-in Support chat (D-180), after every unlock
        .task { await SupportContact.ensure(core: state.core) }
        .task(id: state.loaded) {
            guard state.loaded, !started else { return }
            started = true
            switch start {
            case .chats, .media: break
            case .chat: if let first = state.chats.first { chatsPath = [first] }
            case .agents: tab = .agents
            case .calls: tab = .calls
            case .settings: tab = .settings
            case .security, .profile:
                if start == .profile { showProfile = true }
                tab = .settings
            }
        }
    }
}

/// The sheets the chat list's compose menu opens.
enum RootSheet: String, Identifiable {
    case addContact, newGroup, myQR, requests
    var id: String { rawValue }
}

extension RootView {
    /// Opens a group's conversation (after New group): its name from `group_list`.
    func openGroup(_ groupID: String) {
        sheet = nil
        tab = .chats
        Task {
            let name = (try? await state.core.groupList())?.first { $0.groupId == groupID }?.name ?? ""
            chatsPath = []
            groupChat = .group(id: groupID, name: name, picture: Picture(drawn: nil, initials: Picture.initials(of: name)))
        }
    }

    /// A tapped notification's chat: its history read first (at most 250 ms), then pushed, so the first frame has the
    /// notified messages (NotificationOpen.swift).
    func openNotified() async {
        guard state.loaded, let thread = NotificationOpen.shared.pendingThread else { return }
        guard let chat = state.chats.first(where: {
            $0.agent == nil && (NotificationOpen.thread(of: $0.contact.id) == thread || thread == NotificationOpen.liveFirstChat
                || thread == NotificationOpen.testChat + $0.contact.id)
        }) else { return }
        NotificationOpen.shared.pendingThread = nil
        StartTiming.mark("notified_chat_found")
        await ConversationView.prepare(
            core: state.core,
            conversation: .contact(id: chat.contact.id, name: chat.title, picture: chat.contact.picture))
        StartTiming.mark("notified_history_ready")
        sheet = nil
        tab = .chats
        chatsPath = [chat]
    }

    /// Opens the chat of a contact by its link ID once the chat list has it (after Add or Accept).
    func openChat(_ linkID: String) {
        sheet = nil
        tab = .chats
        Task {
            await state.reload()
            if let chat = state.chats.first(where: { $0.contact.id == linkID }) { chatsPath = [chat] }
        }
    }
}
