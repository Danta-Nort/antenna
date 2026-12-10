// SPDX-License-Identifier: AGPL-3.0-only
// Settings → Privacy's security part (lib/ui/phone/phone_security.dart): Face ID (the owner key in the Secure Enclave,
// enrolled with the PIN and its own proof, CONTROL §22.3; off removes it from the core) with when the password is
// asked next (`owner_key_list`'s `password_due_ms`, as the Flutter phone says it under the switch), Change PIN
// (`pin_set`), and Lock now.

import SwiftUI

struct SecurityView<Leading: View>: View {
    @Environment(CoreHost.self) private var host
    @Environment(\.core) private var core
    /// Sections shown above the security ones (Settings puts Read receipts first: iOS has one "Privacy & Security").
    private let leading: Leading

    init(@ViewBuilder leading: () -> Leading) { self.leading = leading() }
    @State private var passwordDueMs: Int64?
    @State private var askPin = false
    @State private var enrollPin = ""
    @State private var changing = false
    @State private var note: String?

    var body: some View {
        Form {
            leading
            Section {
                Toggle(isOn: Binding(get: { host.faceIDOn }, set: { on in
                    if on { askPin = true } else { Task { await off() } }
                })) {
                    Label(tr("faceIdSetting"), systemImage: "faceid")
                }
                .disabled(host.busy || !(host.faceIDStatus.available || host.faceIDOn))
                .accessibilityIdentifier("security-faceid")
                if host.faceIDOn {
                    // When the password is asked next, and when Face ID cannot open the app (phone_security.dart)
                    Text(dueLine).font(.footnote).foregroundStyle(.secondary)
                        .accessibilityIdentifier("security-password-due")
                    if !(host.ownerKey?.unlock ?? false) {
                        Text(tr("faceIdNoUnlock")).font(.footnote).foregroundStyle(.orange)
                    }
                }
                // "Sign in with Face ID" (D-235): on by default; off takes one look and opens the app with no prompt
                if host.faceIDOn {
                    Toggle(isOn: Binding(get: { host.signInWithFaceID }, set: { on in
                        Task { note = await host.setSignInWithFaceID(on, reason: tr("faceIdReasonSignInOff")).flatMap(cancelIsNothing) }
                    })) {
                        Label(tr("faceIdSignIn"), systemImage: "faceid")
                    }
                    .disabled(host.busy || (host.signInWithFaceID && !host.canTurnOffSignIn))
                    .accessibilityIdentifier("security-signin-faceid")
                }
                NavigationLink { ChangePinView() } label: {
                    Label(tr("pinSettingsChange"), systemImage: "lock.rectangle")
                }
                .accessibilityIdentifier("security-change-pin")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    if host.faceIDStatus.domainChanged { Text(tr("faceIdChanged")) }
                    else if host.faceIDOn, !host.faceIDStatus.available { Text(tr("faceIdUnavailableNow")) }
                    if let note { Text(note).foregroundStyle(.red) }
                    if host.faceIDOn, !host.signInWithFaceID { Text(tr("faceIdSignInOffHint")) }
                    Text(tr("faceIdSettingHint"))
                }
            }
            Section {
                Button(role: .destructive) { Task { await host.lock() } } label: {
                    Label(tr("phoneLock"), systemImage: "lock")
                }
                .accessibilityIdentifier("security-lock")
            } footer: {
                Text(tr("phoneLockHint"))
            }
        }
        .navigationTitle(tr("settingsCatPrivacySecurity"))
        .task { await reload() }
        .alert(tr("faceIdEnrollTitle"), isPresented: $askPin) {
            SecureField(tr("pinField"), text: $enrollPin).keyboardType(.numberPad)
                .accessibilityIdentifier("faceid-enroll-pin")
            Button(tr("commonCancel"), role: .cancel) { enrollPin = "" }
            Button(tr("pinFaceIdOn")) { Task { await on() } }
        } message: {
            Text(tr("faceIdEnrollPassword"))
        }
    }

    private func reload() async {
        await host.refreshFaceID()
        if let r = try? await core.ownerKeys() { passwordDueMs = r.passwordDueMs }
    }

    /// "Antenna asks for your password next on …", or "the next time" once that day has come.
    private var dueLine: String {
        guard let due = passwordDueMs, due > Int64(Date().timeIntervalSince1970 * 1000) else {
            return tr("touchIdPasswordDueNow")
        }
        let date = Date(timeIntervalSince1970: Double(due) / 1000)
        return tr("touchIdPasswordDue", ["date": date.formatted(.dateTime.day().month(.wide).year()
            .locale(AppLanguage.current.locale))])
    }

    private func on() async {
        let secret = enrollPin
        enrollPin = ""
        note = await host.enrollFaceID(secret: secret, reason: tr("faceIdReasonEnroll")).map { describe($0) }
        await reload()
    }

    private func off() async {
        note = await host.disableFaceID().map { describe($0) }
        await reload()
    }

    /// A cancelled Face ID sheet changes nothing and says nothing.
    private func cancelIsNothing(_ e: Error) -> String? {
        (e as? FaceIDError)?.code == "cancelled" ? nil : describe(e)
    }
}

/// Change PIN (`pin_set {password: <current PIN>, pin: <new>}`): the current PIN, the new one twice.
struct ChangePinView: View {
    @Environment(CoreHost.self) private var host
    @Environment(\.dismiss) private var dismiss
    @State private var current = ""
    @State private var new = ""
    @State private var again = ""
    @State private var error: String?
    @State private var done = false

    private static func ok(_ s: String) -> Bool { (4...6).contains(s.count) && s.allSatisfy { ("0"..."9").contains($0) } }

    var body: some View {
        Form {
            Section {
                SecureField(tr("pinCurrentLabel"), text: $current).keyboardType(.numberPad)
                    .accessibilityIdentifier("pin-current")
            }
            Section {
                SecureField(tr("pinNewLabel"), text: $new).keyboardType(.numberPad)
                    .accessibilityIdentifier("pin-new")
                SecureField(tr("pinRepeatTitle"), text: $again).keyboardType(.numberPad)
                    .accessibilityIdentifier("pin-again")
            } footer: {
                if let error { Text(error).foregroundStyle(.red) } else { Text(tr("pinFieldHelper")) }
            }
        }
        .navigationTitle(tr("pinSettingsChange"))
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(tr("commonSave")) { Task { await save() } }
                    .disabled(current.isEmpty || !Self.ok(new) || host.busy)
                    .accessibilityIdentifier("pin-save")
            }
        }
        .sensoryFeedback(.success, trigger: done)
    }

    private func save() async {
        guard new == again else {
            error = tr("pinMismatch")
            return
        }
        if let e = await host.changePin(current: current, new: new) {
            error = describe(e)
        } else {
            done = true
            dismiss()
        }
    }
}

extension SecurityView where Leading == EmptyView {
    init() { self.init { EmptyView() } }
}
