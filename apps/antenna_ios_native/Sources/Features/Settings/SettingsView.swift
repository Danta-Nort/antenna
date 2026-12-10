// SPDX-License-Identifier: AGPL-3.0-only
// Settings as iOS Settings draws them: inset grouped sections, the owner's card first (picture, name, @name), then the
// categories of the Flutter app's settings tree (lib/ui/settings/settings_tree.dart, phone): Username; Appearance,
// Chats, Notifications, Privacy, Network; Help and Invite friends (which opens Add contact, as the Flutter app does).
// Every category is a page of system rows; the core is `@Environment(\.core)`, so the same screens run on the real
// core and on FakeCore.

import SwiftUI

extension Notification.Name {
    /// Posted by Help → "Show the tour again"; the tour (Features/Onboarding/Tour.swift) listens.
    static let antennaShowTour = Notification.Name("antennaShowTour")
}

struct SettingsView: View {
    /// Open the profile sheet at once (screenshots, `-screen profile`).
    var showProfileOnAppear = false
    @Environment(\.core) private var core
    @State private var model = SettingsModel()
    @State private var showProfile = false

    var body: some View {
        Form {
            Section {
                Button { showProfile = true } label: {
                    HStack(spacing: 14) {
                        OwnerAvatar(model: model, size: 62)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(model.name.isEmpty ? tr("profileName") : model.name)
                                .font(.title3.weight(.semibold)).foregroundStyle(.primary)
                            Text(model.atName.isEmpty ? tr("usernameAtNotSet") : model.atName)
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("settings-profile")

                NavigationLink {
                    UsernameView(model: model)
                } label: {
                    LabeledContent {
                        Text(model.atName.isEmpty ? tr("usernameNotSet") : model.atName)
                    } label: {
                        Label(tr("usernameTitle"), systemImage: "at")
                    }
                }
                .accessibilityIdentifier("settings-username")
            }

            Section {
                NavigationLink { AppearancePage() } label: { Label(tr("settingsAppearance"), systemImage: "paintpalette") }
                    .accessibilityIdentifier("settings-appearance")
                NavigationLink { ChatsSettingsPage(model: model) } label: { Label(tr("navChats"), systemImage: "bubble.left") }
                    .accessibilityIdentifier("settings-chats")
                NavigationLink { NotificationsPage() } label: { Label(tr("settingsCatNotifications"), systemImage: "bell") }
                    .accessibilityIdentifier("settings-notifications")
                NavigationLink { PrivacyPage(model: model) } label: { Label(tr("settingsCatPrivacySecurity"), systemImage: "lock") }
                    .accessibilityIdentifier("settings-privacy")
                NavigationLink { NetworkPage(model: model) } label: { Label(tr("settingsSectionNetwork"), systemImage: "wifi") }
                    .accessibilityIdentifier("settings-network")
            }

            Section {
                NavigationLink { HelpPage() } label: { Label(tr("settingsSectionHelp"), systemImage: "questionmark.circle") }
                    .accessibilityIdentifier("settings-help")
                NavigationLink {
                    AddContactView(onOpenChat: { NotificationCenter.default.post(name: .antennaOpenChat, object: $0) })
                } label: {
                    Label(tr("settingsCatInvite"), systemImage: "person.badge.plus")
                }
                .accessibilityIdentifier("settings-invite")
            }
        }
        .navigationTitle(tr("navSettings"))
        .sheet(isPresented: $showProfile) { ProfileSheet(model: model, focusNameOnAppear: showProfileOnAppear) }
        .task {
            await model.load(core)
            if showProfileOnAppear {
                try? await Task.sleep(for: .milliseconds(400))
                showProfile = true
            }
        }
    }
}

// MARK: Appearance

struct AppearancePage: View {
    @State private var prefs = AppPreferences.shared

    var body: some View {
        Form {
            Section {
                Picker(tr("settingsTheme"), selection: $prefs.theme) {
                    Text(tr("settingsSystem")).tag(ThemeChoice.system)
                    Text(tr("settingsThemeLight")).tag(ThemeChoice.light)
                    Text(tr("settingsThemeDark")).tag(ThemeChoice.dark)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("theme-picker")
            }
            Section {
                NavigationLink { LanguagePage() } label: {
                    LabeledContent(tr("settingsLanguage"),
                                   value: prefs.language.map(AppLanguage.nativeName) ?? tr("settingsSystem"))
                }
                .accessibilityIdentifier("settings-language")
                NavigationLink { TextSizePage() } label: {
                    LabeledContent(tr("phoneTextSize"), value: prefs.textStep.map {
                        tr("phoneTextSizePercent", ["percent": AppPreferences.textSizePercents[$0]])
                    } ?? tr("phoneTextSizeSystem"))
                }
                .accessibilityIdentifier("settings-textsize")
            }
        }
        .navigationTitle(tr("settingsAppearance"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// "System" first, then every language by its own name; a tap chooses it.
struct LanguagePage: View {
    @State private var prefs = AppPreferences.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            row(nil, tr("settingsSystem"))
            ForEach(AppLanguage.codes, id: \.self) { row($0, AppLanguage.nativeName($0)) }
        }
        .navigationTitle(tr("settingsLanguage"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private func row(_ code: String?, _ label: String) -> some View {
        Button {
            prefs.language = code
        } label: {
            HStack {
                Text(label).foregroundStyle(.primary)
                Spacer()
                if prefs.language == code { Image(systemName: "checkmark").foregroundStyle(.tint) }
            }
        }
        .accessibilityAddTraits(prefs.language == code ? .isSelected : [])
        .accessibilityIdentifier("lang-\(code ?? "system")")
    }
}

/// Text follows the system's size (Dynamic Type, one step larger: `AppPreferences.defaultSize`) until the person moves
/// the slider: the seven steps the Flutter app offers, under a preview of two bubbles. "Use system size" goes back.
struct TextSizePage: View {
    @State private var prefs = AppPreferences.shared
    /// The size the app shows now (the slider starts there, so turning "Use system size" off changes nothing at once).
    @Environment(\.dynamicTypeSize) private var shown

    var body: some View {
        let step = prefs.textStep
        Form {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text(tr("phoneTextSizePreviewIn")).padding(10)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 16))
                    Text(tr("phoneTextSizePreviewOut")).padding(10).foregroundStyle(.white)
                        .background(.tint, in: RoundedRectangle(cornerRadius: 16))
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                .dynamicTypeSize(step.map { AppPreferences.textSizes[$0] } ?? shown)
                .listRowBackground(Color.clear)
            }
            Section {
                Toggle(tr("phoneTextSizeUseSystem"), isOn: Binding(
                    get: { prefs.textStep == nil },
                    set: { prefs.textStep = $0 ? nil : AppPreferences.step(for: shown) }))
                    .accessibilityIdentifier("textsize-system")
                if let step {
                    HStack {
                        Image(systemName: "textformat.size.smaller")
                        Slider(value: Binding(get: { Double(step) }, set: { prefs.textStep = Int($0.rounded()) }),
                               in: 0...6, step: 1)
                            .accessibilityLabel(tr("phoneTextSize"))
                            .accessibilityValue(tr("phoneTextSizePercent", ["percent": AppPreferences.textSizePercents[step]]))
                        Image(systemName: "textformat.size.larger")
                    }
                    .sensoryFeedback(.selection, trigger: step)
                }
            } footer: {
                Text(tr("phoneTextSizeUseSystemHint"))
            }
        }
        .navigationTitle(tr("phoneTextSize"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: Chats

struct ChatsSettingsPage: View {
    var model: SettingsModel
    @Environment(\.core) private var core
    @State private var prefs = AppPreferences.shared

    private func title(_ f: FolderView) -> String {
        switch f.id {
        case "all": return tr("folderAll")
        case "people": return tr("folderPeople")
        case "agents": return tr("folderAgents")
        default: return f.name ?? f.id
        }
    }

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $prefs.sendMediaOriginal) {
                    Label(tr("phoneMediaOriginalSwitch"), systemImage: "photo.on.rectangle")
                }
                .accessibilityIdentifier("media-original")
            } footer: {
                Text(tr("phoneMediaOriginalSwitchHint"))
            }

            if let folders = model.folders {
                Section {
                    Picker(selection: Binding(get: { folders.main ?? "" },
                                              set: { v in Task { await model.setMainFolder(v.isEmpty ? nil : v, core: core) } })) {
                        Text(tr("folderShowFirstNothing")).tag("")
                        ForEach(folders.folders.filter { $0.id != "all" }) { Text(title($0)).tag($0.id) }
                    } label: {
                        Label(tr("folderShowFirst"), systemImage: "arrow.up.to.line")
                    }
                    .accessibilityIdentifier("folders-main")
                } footer: {
                    Text(tr("folderShowFirstHint"))
                }
            }
        }
        .navigationTitle(tr("navChats"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: Notifications

struct NotificationsPage: View {
    @State private var prefs = AppPreferences.shared

    var body: some View {
        Form {
            Section {
                Picker(selection: $prefs.notificationPreview) {
                    Text(tr("phoneNotifyContent")).tag(NotificationPreview.content)
                    Text(tr("phoneNotifyName")).tag(NotificationPreview.name)
                    Text(tr("phoneNotifyNothing")).tag(NotificationPreview.nothing)
                } label: {
                    Text(tr("phoneNotifyPreview"))
                }
                .pickerStyle(.inline)
                .accessibilityIdentifier("notify-preview")
            } header: {
                Text(tr("phoneNotifyPreview"))
            } footer: {
                Text(tr("phoneNotifyPreviewHint"))
            }
        }
        .navigationTitle(tr("settingsCatNotifications"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: Privacy

/// Privacy & Security, one row as iOS has it: Read receipts first, then the core area's Security sections.
struct PrivacyPage: View {
    var model: SettingsModel

    var body: some View {
        SecurityRoute { ReadReceiptsSection(model: model) }
    }
}

/// The Read receipts switch, as a section for the top of the Privacy & Security page.
struct ReadReceiptsSection: View {
    var model: SettingsModel
    @Environment(\.core) private var core

    var body: some View {
        if let on = model.readReceipts {
            Section {
                Toggle(isOn: Binding(get: { on }, set: { v in Task { await model.setReadReceipts(v, core: core) } })) {
                    Label(tr("settingsReadReceipts"), systemImage: "checkmark.message")
                }
                .accessibilityIdentifier("read-receipts")
            } footer: {
                if let f = model.failure { Text(f).foregroundStyle(.red) } else { Text(tr("settingsReadReceiptsHint")) }
            }
        }
    }
}

/// Stands in for `SecurityView` over the fake core: the leading sections, then a Security row.
struct SecurityViewPlaceholder<Leading: View>: View {
    private let leading: Leading

    init(@ViewBuilder leading: () -> Leading) { self.leading = leading() }

    var body: some View {
        Form {
            leading
            Section { Label(tr("settingsCatSecurity"), systemImage: "faceid") }
        }
        .navigationTitle(tr("settingsCatPrivacySecurity"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: Network

struct NetworkPage: View {
    var model: SettingsModel
    @Environment(\.core) private var core

    var body: some View {
        Form {
            if let mailbox = model.mailbox {
                Section {
                    Toggle(isOn: Binding(get: { mailbox.enabled }, set: { v in Task { await model.setMailbox(v, core: core) } })) {
                        Label(tr("mailboxTitle"), systemImage: "tray.and.arrow.down")
                    }
                    .accessibilityIdentifier("mailbox-switch")
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(tr("phoneMailboxHint"))
                        if mailbox.enabled && mailbox.push?.state != "on" { Text(tr("phoneMailboxNoWake")) }
                        if let f = model.failure { Text(f).foregroundStyle(.red) }
                    }
                }
            }
        }
        .navigationTitle(tr("settingsSectionNetwork"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: Help

/// Help as the Flutter phone has it (settings_tree.dart): the tour again, the Support chat (D-180) and About. The error
/// reports switch comes with the reports themselves (D-183): a switch that sends nothing is not shown.
struct HelpPage: View {
    @Environment(\.core) private var core
    @State private var support: String?
    @State private var busy = false

    private var version: String {
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let b = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        return "\(v) (\(b))"
    }

    var body: some View {
        Form {
            Section {
                Button { NotificationCenter.default.post(name: .antennaShowTour, object: nil) } label: {
                    Label(tr("settingsTourShow"), systemImage: "map")
                }
                .accessibilityIdentifier("help-tour")
                Button { Task { await openSupport() } } label: {
                    Label(tr("settingsSupportChat"), systemImage: "lifepreserver")
                }
                .disabled(busy)
                .accessibilityIdentifier("help-support")
            }
            Section {
                LabeledContent(tr("phoneAbout"), value: version)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("help-about")
            }
        }
        .navigationTitle(tr("settingsSectionHelp"))
        .navigationBarTitleDisplayMode(.inline)
        .task { support = await SupportContact.linkID(core: core) }
    }

    /// Support's chat; Support is added first when it is not there yet (a fresh install offline at its first start).
    private func openSupport() async {
        busy = true
        defer { busy = false }
        var id = support
        if id == nil { id = await SupportContact.ensure(core: core) }
        NotificationCenter.default.post(name: .antennaOpenChat, object: id)
    }
}
