// SPDX-License-Identifier: AGPL-3.0-only
// The owner's PIN for a request that makes a link or sets a level (Q-12a): "Confirm with your PIN" as a system alert
// with a secure field, naming the action. When the app can give the PIN itself (Face ID over the keychain, the
// `ownerPasswordProvider` the app shell sets), no alert shows. Nothing here keeps the PIN: a screen that renews
// something while it stays open (My QR code) keeps it in its own state until it closes.

import SwiftUI

/// Gives the owner's password for [action] without asking (Face ID over the keychain), or `nil` to ask.
typealias OwnerPasswordProvider = @MainActor (_ action: String) async -> String?

extension EnvironmentValues {
    @Entry var ownerPasswordProvider: OwnerPasswordProvider? = nil
}

/// One question for the PIN: what it confirms, and what runs with it (its error in words, or `nil`).
struct OwnerAsk: Identifiable {
    let id = UUID()
    let action: String
    let run: @MainActor (String) async -> String?
}

extension View {
    /// Asks for the PIN when [ask] is set, runs its action with it, and reports a refusal through [error].
    func ownerPrompt(_ ask: Binding<OwnerAsk?>, error: Binding<String?>) -> some View {
        modifier(OwnerPromptModifier(ask: ask, error: error))
    }
}

private struct OwnerPromptModifier: ViewModifier {
    @Binding var ask: OwnerAsk?
    @Binding var error: String?
    @Environment(\.ownerPasswordProvider) private var provider
    @State private var shown: OwnerAsk?
    @State private var pin = ""

    func body(content: Content) -> some View {
        content
            .onChange(of: ask?.id) {
                guard let a = ask else { return }
                Task {
                    if let provider, let pw = await provider(a.action) {
                        ask = nil
                        error = await a.run(pw)
                    } else {
                        pin = ""
                        shown = a
                    }
                }
            }
            .alert(tr("pinConfirmTitle"), isPresented: Binding(get: { shown != nil }, set: { if !$0 { shown = nil; ask = nil } }),
                   presenting: shown)
            { a in
                SecureField(tr("pinField"), text: $pin)
                    .textContentType(.password)
                    .accessibilityIdentifier("owner-pin")
                Button(tr("commonCancel"), role: .cancel) {
                    shown = nil
                    ask = nil
                }
                Button(tr("commonConfirm")) {
                    let typed = pin
                    pin = ""
                    shown = nil
                    ask = nil
                    Task { error = await a.run(typed) }
                }
                .accessibilityIdentifier("owner-pin-confirm")
            } message: { a in
                Text(a.action)
            }
    }
}
