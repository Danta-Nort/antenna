// SPDX-License-Identifier: AGPL-3.0-only
// Settings → Username: claim an `@name`, change it, hide it from search (it stays yours, nobody can find you by it) or
// remove it (held for you 14 days). The rules are checked while typing; the directory's refusals are said in words.

import SwiftUI

struct UsernameView: View {
    var model: SettingsModel
    @Environment(\.core) private var core
    @State private var typed = ""
    @State private var editing = false
    @State private var busy = false
    @State private var confirmRemove = false
    @FocusState private var focused: Bool

    private var info: UsernameInfo? { model.username }
    private var hasName: Bool { info?.name != nil && info?.state != "none" }
    private var problem: (key: String, args: [String: Int])? { typed.isEmpty ? nil : UsernameRules.problem(typed) }

    var body: some View {
        Form {
            if hasName && !editing {
                Section {
                    LabeledContent(tr("usernameTitle")) {
                        Text("@\(info?.name ?? "")").foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    .accessibilityIdentifier("username-current")
                    Button(tr("usernameChange")) {
                        typed = info?.name ?? ""
                        editing = true
                        focused = true
                    }
                } footer: {
                    if info?.isHidden == true {
                        Text(tr("usernameHiddenHint"))
                    } else if info?.pending == true {
                        Text(tr("usernameNotPublished"))
                    } else {
                        Text(tr("usernameHideHint"))
                    }
                }

                Section {
                    if info?.isHidden == true {
                        Button(tr("usernameShow")) { run { await model.show(core: core) } }
                            .accessibilityIdentifier("username-show")
                    } else {
                        Button(tr("usernameHide")) { run { await model.hide(core: core) } }
                            .accessibilityIdentifier("username-hide")
                    }
                    Button(tr("usernameRemove"), role: .destructive) { confirmRemove = true }
                        .accessibilityIdentifier("username-remove")
                }

                if let shared = info?.profileShared {
                    Section {
                        Toggle(tr("usernameProfileShare"), isOn: Binding(
                            get: { shared },
                            set: { on in run { await model.shareProfile(on, core: core) } }))
                    } footer: {
                        Text(tr("usernameProfileShareHint"))
                    }
                }
            } else {
                Section {
                    HStack(spacing: 2) {
                        Text("@").foregroundStyle(.secondary)
                        TextField(tr("usernameHint"), text: $typed)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .focused($focused)
                            .submitLabel(.done)
                            .onSubmit(claim)
                            .accessibilityIdentifier("username-field")
                    }
                } footer: {
                    if let f = model.failure {
                        Text(f).foregroundStyle(.red)
                    } else if let p = problem {
                        Text(tr(p.key, p.args.mapValues { $0 as CustomStringConvertible })).foregroundStyle(.red)
                    } else {
                        Text(tr("usernameRules"))
                    }
                }
                Section {
                    Button(tr("usernameChoose"), action: claim)
                        .disabled(typed.isEmpty || problem != nil || busy)
                        .accessibilityIdentifier("username-claim")
                    if editing {
                        Button(tr("commonCancel"), role: .cancel) { editing = false }
                    }
                } footer: {
                    Text(tr("usernameExplain"))
                }
            }

            if hasName, let f = model.failure, !editing {
                Section { Text(f).foregroundStyle(.red) }
            }
        }
        .navigationTitle(tr("usernameTitle"))
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(tr("usernameRemoveTitle"), isPresented: $confirmRemove, titleVisibility: .visible) {
            Button(tr("usernameRemove"), role: .destructive) { run { await model.remove(core: core) } }
                .accessibilityIdentifier("username-remove-confirm")
        } message: {
            Text(tr("usernameRemoveBody"))
        }
        .task {
            model.failure = nil
            if model.username == nil, let u = try? await core.usernameGet() { model.username = u }
        }
    }

    private func claim() {
        guard problem == nil, !typed.isEmpty else { return }
        run {
            await model.claim(typed, core: core)
            if model.failure == nil { editing = false }
        }
    }

    private func run(_ work: @escaping () async -> Void) {
        busy = true
        Task {
            await work()
            busy = false
        }
    }
}
