// SPDX-License-Identifier: AGPL-3.0-only
// The one-time notice about contacts already at level 5 (lib/ui/home/self_notice.dart): since level 5 means "my own
// computer", such contacts get files, messages and secrets without asking. On the first start with this meaning the
// owner sees them listed and keeps each at 5 (nothing is sent) or lowers it to 4 (`trust` with the PIN). That it was
// shown is kept as the Flutter build keeps it (`self_notice_shown` in `window.json` next to the core's folder), so an
// upgrade does not show it again; with no level-5 contact it is marked as shown without showing. Without a settings
// file (the fake core) it is never shown, unless a test asks for it (`-self-notice-due`).

import SwiftUI

@MainActor
enum SelfNoticeStore {
    private static var file: URL? {
        guard !Launch.fromArguments().fake,
              let core = CoreHost.shared.paths["core"] ?? AntennaShared.coreFolder()?.path else { return nil }
        return URL(fileURLWithPath: core).deletingLastPathComponent().appendingPathComponent("window.json")
    }

    private static var shownHere = false

    static var due: Bool {
        if shownHere { return false }
        if ProcessInfo.processInfo.arguments.contains("-self-notice-due") { return true }
        guard let file else { return false }
        let j = (try? Data(contentsOf: file)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        return j?["self_notice_shown"] as? Bool != true
    }

    /// Kept with every other key of the file as it is.
    static func markShown() {
        shownHere = true
        guard let file else { return }
        var j = (try? Data(contentsOf: file)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        j["self_notice_shown"] = true
        guard let data = try? JSONSerialization.data(withJSONObject: j, options: [.sortedKeys]) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }

    /// The level-5 contacts to show, once; nil when nothing is to be shown (and it is settled).
    static func check(core: any CoreCalling) async -> [ChatsAPI.ContactInfo]? {
        guard due, let contacts = try? await core.contacts() else { return nil }
        let level5 = contacts.filter { $0.trust == 5 && $0.state != "request" }
        markShown()
        return level5.isEmpty ? nil : level5
    }
}

struct SelfNoticeSheet: View {
    let contacts: [ChatsAPI.ContactInfo]
    @Environment(\.core) private var core
    @Environment(\.dismiss) private var dismiss
    @State private var decided: [String: Bool] = [:]
    @State private var ask: OwnerAsk?
    @State private var error: String?
    @State private var busy: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(tr("selfNoticeBody")).font(.subheadline).foregroundStyle(.secondary)
                }
                Section {
                    ForEach(contacts, id: \.linkId) { c in row(c) }
                }
                if let error {
                    Text(error).foregroundStyle(.red).accessibilityIdentifier("self-notice-error")
                }
            }
            .navigationTitle(tr("selfNoticeTitle"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(tr("commonDone")) { dismiss() }
                        .disabled(busy != nil)
                        .accessibilityIdentifier("self-notice-done")
                }
            }
            .ownerPrompt($ask, error: $error)
        }
        .interactiveDismissDisabled()
        .accessibilityIdentifier("self-notice")
    }

    private func name(_ c: ChatsAPI.ContactInfo) -> String { ChatsAPI.shownName(c) ?? tr("pairNewContact") }

    @ViewBuilder private func row(_ c: ChatsAPI.ContactInfo) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(name(c)).font(.body.weight(.semibold))
            switch decided[c.linkId] {
            case true?:
                Text(tr("selfNoticeLowered")).font(.subheadline).foregroundStyle(.green)
                    .accessibilityIdentifier("self-lowered-\(c.linkId.prefix(8))")
            case false?:
                Text(tr("selfNoticeKept")).font(.subheadline).foregroundStyle(.secondary)
                    .accessibilityIdentifier("self-kept-\(c.linkId.prefix(8))")
            case nil:
                HStack {
                    Button(tr("selfNoticeKeep")) { decided[c.linkId] = false }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("self-keep-\(c.linkId.prefix(8))")
                    Button(tr("selfNoticeLower")) { lower(c) }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("self-lower-\(c.linkId.prefix(8))")
                }
                .disabled(busy != nil)
            }
        }
        .padding(.vertical, 4)
    }

    private func lower(_ c: ChatsAPI.ContactInfo) {
        ask = OwnerAsk(action: tr("trustChangeAction", ["name": name(c), "before": 5, "after": 4])) { pw in
            busy = c.linkId
            defer { busy = nil }
            do {
                try await core.contactTrust(c.linkId, level: 4, password: pw)
                decided[c.linkId] = true
                return nil
            } catch {
                return contactsErrorText(error)
            }
        }
    }
}
