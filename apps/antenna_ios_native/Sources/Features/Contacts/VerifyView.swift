// SPDX-License-Identifier: AGPL-3.0-only
// "Verify security code" (D-171, CONTACTS §5; verify_page.dart, sas_view.dart), as Signal's safety number: the six
// digits both sides see, or the same six animals (one per digit, `antenna_proto::sas::EMOJI`, with their names for
// reading aloud), the QR code of the link's verify value, "Scan their code", and "Codes match" / "Codes differ". Each
// side keeps its own mark: comparing marks this side (`verify_mark code`), scanning the other's code marks the side
// that scanned (`verify_mark qr` with the value; the core compares it in constant time, the screen never decides).
// "Codes differ" says what to do. A link made with the code (pairing v1) was verified then and has nothing to compare.

import SwiftUI

struct VerifyView: View {
    let contactID: String
    var name: String
    /// The contact's mark changed (the page reads the contact again).
    var onChanged: (() -> Void)?
    /// "Codes differ" → Delete contact: the contact page's own delete flow.
    var onDelete: (() -> Void)?

    @Environment(\.core) private var core
    @State private var code: PeerVerifyCode?
    @State private var error: String?
    @State private var emoji = true
    @State private var scanning = false
    @State private var outcome: String?
    @State private var differ = false
    @State private var success = 0

    var body: some View {
        List {
            if let code {
                if let sas = code.sas, let glyphs = SasCode.glyphs(sas) {
                    Section {
                        VStack(spacing: 14) {
                            Picker("", selection: $emoji) {
                                Text(tr("sasEmoji")).tag(true)
                                Text(tr("sasDigits")).tag(false)
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            SasGlyphsView(glyphs: glyphs, emoji: emoji)
                            Text(tr("verifyHowTo", ["name": name]))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .padding(.vertical, 8)
                    } header: {
                        ContactVerifiedMark(verified: code.verified)
                            .textCase(nil)
                            .accessibilityIdentifier("verify-state")
                    }

                    if let qr = code.qr {
                        Section {
                            VStack(spacing: 10) {
                                QRCodeImage(text: qr, side: 200)
                                    .accessibilityLabel(tr("verifyQrHint", ["name": name]))
                                Text(tr("verifyQrHint", ["name": name]))
                                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                        }
                    }

                    Section {
                        if QRScan.available {
                            Button(tr("verifyScanTheirs"), systemImage: "qrcode.viewfinder") { scanning = true }
                                .accessibilityIdentifier("verify-scan")
                        }
                        Button(tr("verifyCodesMatch"), systemImage: "checkmark.seal") {
                            Task { await mark(how: "code", value: nil) }
                        }
                        .disabled(code.verified)
                        .accessibilityIdentifier("verify-match")
                        Button(tr("verifyCodesDiffer"), systemImage: "xmark.octagon", role: .destructive) { differ = true }
                            .accessibilityIdentifier("verify-differ")
                    } footer: {
                        if let outcome { Text(outcome).accessibilityIdentifier("verify-outcome") }
                        if let error { Text(error).foregroundStyle(.red) }
                    }
                } else {
                    Section {
                        Label(tr("verifyV1"), systemImage: "checkmark.seal.fill").foregroundStyle(.green)
                    } footer: {
                        Text(tr("verifyV1Hint"))
                    }
                }
            } else if let error {
                Text(error).foregroundStyle(.red)
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .navigationTitle(tr("verifyTitle"))
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .qrScanner(isPresented: $scanning, prompt: tr("verifyScanPrompt")) { text in
            guard let text else { return }
            guard LinkRouter.looksLikeVerifyCode(text) else {
                error = tr("verifyScanNotCode")
                return
            }
            Task { await mark(how: "qr", value: text.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }
        .alert(tr("verifyDifferTitle"), isPresented: $differ) {
            Button(tr("commonCancel"), role: .cancel) {}
            if let onDelete {
                Button(tr("verifyDifferRemove"), role: .destructive) { onDelete() }
            }
        } message: {
            Text(tr("verifyDifferBody", ["name": name]))
        }
        .sensoryFeedback(.success, trigger: success)
    }

    private func load() async {
        do { code = try await core.verifyCode(contactID) } catch { self.error = contactsErrorText(error) }
    }

    private func mark(how: String, value: String?) async {
        do {
            try await core.verifyMark(contactID, how: how, value: value)
            error = nil
            outcome = how == "qr" ? tr("verifyScannedOk", ["name": name]) : tr("verifyVerifiedWith", ["name": name])
            success += 1
            code?.verified = true
            onChanged?()
        } catch let e as CoreError where e.code == "sas_mismatch" {
            differ = true
        } catch {
            self.error = contactsErrorText(error)
        }
    }
}

/// The six digits, or the same six animals with their names under them for reading aloud.
struct SasGlyphsView: View {
    let glyphs: [(digit: Int, emoji: String)]
    var emoji = true

    var body: some View {
        HStack(spacing: emoji ? 6 : 10) {
            ForEach(Array(glyphs.enumerated()), id: \.offset) { _, g in
                if emoji {
                    VStack(spacing: 2) {
                        Text(g.emoji).font(.largeTitle)
                        Text(SasCode.animalName(g.digit)).font(.caption2).foregroundStyle(.secondary)
                            .lineLimit(1).minimumScaleFactor(0.6)
                    }
                    .frame(maxWidth: .infinity)
                } else {
                    Text("\(g.digit)").font(.system(.largeTitle, design: .rounded).weight(.semibold).monospacedDigit())
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(glyphs.map { emoji ? SasCode.animalName($0.digit) : "\($0.digit)" }.joined(separator: ", "))
        .accessibilityIdentifier("verify-code")
    }
}
