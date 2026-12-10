// SPDX-License-Identifier: AGPL-3.0-only
// The contacts, groups and first-launch screens opened directly, for screenshots and UI tests over `-core fake`:
// `-screen contacts-add | contacts-myqr | contacts-requests | contact-page | contact-page-request |
// contact-page-stranger | contacts-verify | contacts-join | contacts-pending | group-new | group-info | group-delivery |
// group-join-ask | first-run-profile | profile-picture | username`. Each sits in its own navigation stack, as the app
// shows it. The app shell routes these names here (`ContactsScreens.fromArguments()`); anything else is not ours.
//
// The fake core answers from Fixtures/ and keeps nothing, so a test cannot see a request in the screen's state alone:
// these screens talk to it through `RecordingCore`, which lists every request it passed on (command and its plain
// arguments; never a password or a PIN) in a window of its own above the app, one tiny element per request with the
// identifier `sent-<cmd>`, which UI tests read. The window takes no touches and shows only on these screens.

import SwiftUI
import UIKit

enum ContactsScreens {
    /// The fixtures' people and group (Fixtures/contacts.json, group_list.json).
    static let jordan = "17aa22bb33cc44dd55ee66ff77008899"
    static let group = "9a"

    /// The screen a `-screen` launch argument names, when it is one of these.
    @MainActor static func fromArguments() -> AnyView? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-screen"), i + 1 < args.count else { return nil }
        return view(args[i + 1]).map { AnyView($0.recordingCore()) }
    }

    @MainActor static func view(_ name: String) -> AnyView? {
        switch name {
        case "contacts-add": AnyView(NavigationStack { AddContactView() })
        case "contacts-myqr": AnyView(NavigationStack { MyQRView() })
        case "contacts-requests": AnyView(NavigationStack { RequestsView() })
        case "contact-page": AnyView(NavigationStack { ContactPage(contactID: jordan) })
        // A message request's card (with `-chatFixture contacts=contacts-request`: the core lists the request as a
        // contact in state `request`, as v9 does), by the request's ID
        case "contact-page-request": AnyView(NavigationStack { ContactPage(contactID: "c84a09757ebaad3d") })
        // A group member with no link here: what the group shows of them
        case "contact-page-stranger":
            AnyView(NavigationStack {
                ContactPage(contactID: String(repeating: "5e", count: 32),
                            known: ProfileKnown(name: tr("groupSomeone"), groups: ["Contract team"]))
            })
        case "contacts-verify": AnyView(NavigationStack { VerifyView(contactID: jordan, name: "Jordan Lee") })
        case "contacts-join":
            AnyView(SheetPreview {
                JoinContactView(link: "antenna://pair#GE3TCMZWHAZTENBR.k3Jd9fQmZp2Lr8Xw.relay.antennachat.com",
                                scanned: true)
            })
        case "contacts-pending": AnyView(PendingPreview())
        case "group-new":
            AnyView(SheetPreview { NewGroupView() })
        case "group-info": AnyView(NavigationStack { GroupInfoView(groupID: group) })
        case "group-delivery": AnyView(NavigationStack { GroupDeliveryView(groupID: group) })
        case "group-join-ask": AnyView(JoinAskPreview())
        case "first-run-profile": AnyView(FirstRunPreview())
        case "profile-picture": AnyView(SettingsPreview(username: false))
        case "username": AnyView(SettingsPreview(username: true))
        default: nil
        }
    }
}

/// "Join group X?" over an empty screen, for the fixtures' pending invitation.
private struct JoinAskPreview: View {
    @Environment(\.core) private var core
    @State private var group: GroupRecord?

    var body: some View {
        Color(.systemGroupedBackground).ignoresSafeArea()
            .sheet(item: $group) { g in
                JoinGroupAskView(group: g) { _ in group = nil }.presentationDetents([.medium])
            }
            .task { group = try? await core.groupList().first { $0.status == "invited" } }
    }
}

/// A pending contact's chat: the first pending contact of the fixtures.
private struct PendingPreview: View {
    @Environment(\.core) private var core
    @State private var pending: PeerPending?

    var body: some View {
        NavigationStack {
            if let pending {
                PendingChatView(pendingID: pending.id, name: pending.contact)
            } else {
                ProgressView()
            }
        }
        .task { pending = try? await core.contactsList().pending?.first }
    }
}

/// The first launch's profile page over the app, as a new node shows it; once Done, the screen says so.
private struct FirstRunPreview: View {
    @State private var shown = true

    var body: some View {
        Color(.systemGroupedBackground).ignoresSafeArea()
            .overlay { if !shown { Image(systemName: "checkmark.circle").accessibilityIdentifier("sheet-closed") } }
            .fullScreenCover(isPresented: $shown) { ProfileSetupView { shown = false } }
    }
}

/// Settings → Profile (with its picture picker) or Settings → Username, over the fake core's owner.
private struct SettingsPreview: View {
    let username: Bool
    @Environment(\.core) private var core
    @State private var model = SettingsModel()
    @State private var sheet = false

    var body: some View {
        NavigationStack {
            Group {
                if !model.loaded {
                    ProgressView()
                } else if username {
                    UsernameView(model: model)
                } else {
                    Color(.systemGroupedBackground).ignoresSafeArea()
                        .overlay {
                            Button(tr("settingsSectionProfile")) { sheet = true }
                                .accessibilityIdentifier("open-profile")
                        }
                        .sheet(isPresented: $sheet) { ProfileSheet(model: model) }
                }
            }
        }
        .task {
            await model.load(core)
            if !username { sheet = true }
        }
    }
}

/// A sheet over an empty screen, as it is presented in the app; once it closes the screen says so (for the tests).
private struct SheetPreview<Sheet: View>: View {
    @ViewBuilder var sheet: () -> Sheet
    @State private var shown = true

    var body: some View {
        Color(.systemGroupedBackground).ignoresSafeArea()
            .overlay { if !shown { Image(systemName: "checkmark.circle").accessibilityIdentifier("sheet-closed") } }
            .sheet(isPresented: $shown) { sheet() }
    }
}

// MARK: The requests the screens made

/// The fake core, with every request it passed on listed in `SentLog` (for UI tests).
final class RecordingCore: CoreCalling, @unchecked Sendable {
    private let inner: any CoreCalling

    init(_ inner: any CoreCalling) { self.inner = inner }

    func call(_ cmd: String, _ args: [String: CoreValue]) async throws -> CoreValue {
        let line = RecordingCore.describe(cmd, args)
        await MainActor.run { SentLog.shared.add(cmd: cmd, line: line) }
        return try await inner.call(cmd, args)
    }

    func events() -> AsyncStream<CoreEventLine> { inner.events() }

    /// `cmd key=value …` with the plain arguments in key order; secrets and long values are left out.
    static func describe(_ cmd: String, _ args: [String: CoreValue]) -> String {
        let secret: Set<String> = ["password", "pin", "secret", "auth"]
        let parts = args.keys.sorted().compactMap { k -> String? in
            guard !secret.contains(k), let v = args[k] else { return nil }
            switch v {
            case .string(let s): return "\(k)=\(s.count > 400 ? "…" : s)"
            case .bool(let b): return "\(k)=\(b)"
            case .int(let i): return "\(k)=\(i)"
            default: return nil
            }
        }
        return ([cmd] + parts).joined(separator: " ")
    }
}

@MainActor
@Observable
final class SentLog {
    static let shared = SentLog()

    struct Entry: Identifiable {
        let id: Int
        let cmd: String
        let line: String
    }

    private(set) var entries: [Entry] = []

    func add(cmd: String, line: String) {
        entries.append(Entry(id: entries.count, cmd: cmd, line: line))
        SentLogWindow.show()
    }
}

extension View {
    /// The screen's core, wrapped so its requests show in `SentLog`.
    func recordingCore() -> some View { modifier(RecordingCoreModifier()) }
}

private struct RecordingCoreModifier: ViewModifier {
    @Environment(\.core) private var core
    @State private var recorder: RecordingCore?

    func body(content: Content) -> some View {
        Group {
            if let recorder {
                content.environment(\.core, recorder)
            } else {
                Color.clear.onAppear { recorder = RecordingCore(core) }
            }
        }
    }
}

/// The log's own window, above the app's (alerts and full-screen covers included), taking no touches.
@MainActor
private enum SentLogWindow {
    static var window: UIWindow?

    static func show() {
        guard window == nil,
              let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first
        else { return }
        let w = PassThroughWindow(windowScene: scene)
        w.windowLevel = .alert + 1
        w.backgroundColor = .clear
        let host = UIHostingController(rootView: SentLogView())
        host.view.backgroundColor = .clear
        w.rootViewController = host
        w.isHidden = false
        window = w
    }
}

private final class PassThroughWindow: UIWindow {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }
}

/// One tiny, nearly invisible element per request in the top corner, where no control sits.
private struct SentLogView: View {
    @State private var log = SentLog.shared

    var body: some View {
        HStack(spacing: 0) {
            ForEach(log.entries.suffix(24)) { e in
                Text(e.line)
                    .font(.system(size: 3))
                    .lineLimit(1)
                    .frame(width: 4, height: 3)
                    .opacity(0.05)
                    .accessibilityIdentifier("sent-\(e.cmd)")
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}
