// SPDX-License-Identifier: AGPL-3.0-only
// "Add this contact?" for an invite link that was opened, pasted or scanned (join_dialog.dart's phone form): one short
// question instead of the computer's form. What to call them (only you see it), a quiet "This is my computer" for a
// phone that pairs with its owner's own computer (level 5, after the ∞ warning), and Add, which takes the PIN. A
// scanned link says the two are verified; anything else says they are added at once. Level 2 otherwise (D-25). When
// the inviter cannot be reached the core keeps trying (`pending`), and the sheet says so.
//
// A link of a `code` invite (pairing v1) asks for the spoken code mid-join (`need_input`); `CoreCalling.call` has no
// input path yet, so such a join waits for the seam (see the report): link and QR invites need no code.

import SwiftUI

struct JoinContactView: View {
    /// Normalized (`LinkRouter.normalize`); empty: a field to paste it into.
    var link: String
    var scanned = false
    /// After the contact was made: its link ID, or the pending contact's ID.
    var onAdded: ((String) -> Void)?

    @Environment(\.core) private var core
    @Environment(\.dismiss) private var dismiss
    @State private var pasted = ""
    @State private var label = ""
    @State private var mine = false
    @State private var warnSelf = false
    @State private var busy = false
    @State private var error: String?
    @State private var ask: OwnerAsk?
    @State private var done: String?
    @State private var success = 0

    private var theLink: String? { link.isEmpty ? LinkRouter.normalize(pasted) : link }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(spacing: 12) {
                        Image(systemName: scanned ? "qrcode.viewfinder" : "person.badge.plus")
                            .font(.system(.largeTitle))
                            .foregroundStyle(.tint)
                            .accessibilityHidden(true)
                        Text(done ?? (scanned ? tr("pairScannedNote") : tr("phoneJoinNote")))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .accessibilityIdentifier("join-note")
                    }
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                }

                if link.isEmpty {
                    Section {
                        TextField(tr("pairInviteLink"), text: $pasted, axis: .vertical)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .lineLimit(1...3)
                            .accessibilityIdentifier("join-link")
                        // The system's Paste: no "Allow Paste" question, the link goes straight into the field
                        PasteButton(payloadType: String.self) { texts in
                            if let t = texts.first { pasted = t }
                        }
                        .buttonBorderShape(.capsule)
                        .accessibilityIdentifier("join-paste")
                    } footer: {
                        if !pasted.isEmpty && theLink == nil { Text(tr("pairJoinBadLink")) }
                    }
                }

                Section {
                    TextField(tr("pairContactName"), text: $label)
                        .textContentType(.name)
                        .textInputAutocapitalization(.words)
                        .accessibilityIdentifier("join-label")
                    Toggle(tr("phoneJoinOwnComputer"), isOn: Binding(get: { mine }, set: { on in
                        if on { warnSelf = true } else { mine = false }
                    }))
                    .accessibilityIdentifier("join-own-computer")
                } footer: {
                    if let error {
                        Text(error).foregroundStyle(.red).accessibilityIdentifier("join-error")
                    }
                }
            }
            .navigationTitle(tr("phoneJoinTitle"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .cancel) { dismiss() }
                        .accessibilityIdentifier("join-cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    if busy {
                        ProgressView()
                    } else {
                        Button(tr("addContactAdd"), role: .confirm) { start() }
                            .disabled(theLink == nil || done != nil)
                            .accessibilityIdentifier("join-start")
                    }
                }
            }
            .ownerPrompt($ask, error: $error)
            .alert(tr("selfWarnTitle"), isPresented: $warnSelf) {
                Button(tr("commonCancel"), role: .cancel) {}
                Button(tr("selfWarnAccept")) { mine = true }
            } message: {
                Text(tr("selfWarnBody"))
            }
            .sensoryFeedback(.success, trigger: success)
        }
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(busy)
    }

    private func start() {
        guard let l = theLink else { return }
        error = nil
        let trust = mine ? 5 : 2
        let name = label.trimmingCharacters(in: .whitespaces)
        let scannedNow = scanned && !link.isEmpty
        ask = OwnerAsk(action: tr("pairJoinTitle")) { pw in
            busy = true
            defer { busy = false }
            do {
                let me = try? await core.contactsUsernameGet()
                let ok = try await core.join(link: l, trust: trust, label: name.isEmpty ? nil : name,
                                             scanned: scannedNow, name: me?.name, password: pw)
                switch try AddOutcome(ok) {
                case .linked(let r):
                    done = r.verified == true ? tr("verifyScannedInPerson") : tr("addContactSent", ["name": r.contact])
                    success += 1
                    onAdded?(r.linkId)
                case .pending(let p):
                    done = tr("addContactPending", ["name": name.isEmpty ? p.contact : name])
                    success += 1
                    onAdded?(p.id)
                }
                try? await Task.sleep(for: .milliseconds(900))
                dismiss()
                return nil
            } catch {
                return contactsErrorText(error)
            }
        }
    }
}
