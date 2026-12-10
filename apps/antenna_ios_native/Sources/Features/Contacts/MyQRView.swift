// SPDX-License-Identifier: AGPL-3.0-only
// "My QR code" (D-171, CONTACTS §8; my_qr.dart): a `qr` invite (10 minutes, one use) drawn as a QR card with the
// owner's picture in the middle and the `@name` under it, Share (a link that works once for 7 days) and Scan (someone
// else's code). Someone next to them scans it with Antenna and both are added at once, verified: the code travelled
// over a screen a man in the middle does not see. It renews itself 20 seconds before it expires while the screen stays
// open: the PIN is asked once per opening and kept in this screen's memory only until it closes. The code is the short
// form (PROTOCOL §29.9) when the directory took its record, else the whole link; an older core that does not know
// `short` is asked again without it.

import SwiftUI

struct MyQRView: View {
    /// Presented as a sheet: its own navigation bar with ✕.
    var asSheet = false

    var body: some View {
        if asSheet {
            NavigationStack { MyQRContent(asSheet: true) }
                .presentationDragIndicator(.visible)
        } else {
            MyQRContent(asSheet: false)
        }
    }
}

private struct MyQRContent: View {
    var asSheet: Bool

    @Environment(\.core) private var core
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var invite: PeerInvite?
    @State private var username: String?
    @State private var picture = Picture(drawn: nil, initials: "")
    @State private var stale = false
    @State private var busy = false
    @State private var error: String?
    @State private var ask: OwnerAsk?
    /// The PIN typed for this opening; renewals reuse it. Dropped when the screen closes or the core refuses it.
    @State private var kept: String?
    @State private var share: ContactsSharedText?
    @State private var scanning = false
    @State private var join: PendingJoin?
    @State private var toast: String?
    @State private var started = false

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                card
                    .padding(.top, 8)
                if let username {
                    Text("@\(username)")
                        .font(.title2.weight(.semibold))
                        .accessibilityIdentifier("my-qr-username")
                } else {
                    Text(tr("myQrChooseUsername"))
                        .font(.body.weight(.medium))
                        .foregroundStyle(.tint)
                }
                Text(tr("myQrHint"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Text(tr("myQrRenews"))
                    .font(.footnote)
                    .foregroundStyle(.tertiary)
                if let error, !stale {
                    Text(error).font(.footnote).foregroundStyle(.red).multilineTextAlignment(.center)
                        .accessibilityIdentifier("my-qr-error")
                }
                VStack(spacing: 12) {
                    Button { shareLink() } label: {
                        Label(tr("myQrShare"), systemImage: "square.and.arrow.up").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.large)
                    .accessibilityIdentifier("my-qr-share")
                    if QRScan.available {
                        Button { scanning = true } label: {
                            Label(tr("phoneScanQr"), systemImage: "qrcode.viewfinder").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glass)
                        .controlSize(.large)
                        .accessibilityIdentifier("my-qr-scan")
                    }
                }
                .padding(.top, 8)
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 24)
            .frame(maxWidth: 440)
            .frame(maxWidth: .infinity)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle(tr("myQrTitle"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if asSheet {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .cancel) { dismiss() }
                }
            }
        }
        .ownerPrompt($ask, error: $error)
        .task {
            guard !started else { return }
            started = true
            username = try? await core.contactsUsernameGet().name
            if let pics = try? await core.picturesList(),
               let own = pics.pictures.first(where: { $0.linkId == nil && $0.agent == nil && $0.contact == nil })
            {
                picture = .contactsPicture(drawn: own.drawn, name: username ?? "")
            } else {
                picture = .contactsPicture(drawn: nil, name: username ?? "")
            }
            renew(asked: true)
        }
        .task(id: invite?.id) { await renewWhenDue() }
        .onDisappear { kept = nil }
        .sheet(item: $share) { s in ContactsShareSheet(text: s.text).presentationDetents([.medium, .large]) }
        .qrScanner(isPresented: $scanning, prompt: tr("addContactScanHint")) { text in
            guard let text else { return }
            if LinkRouter.looksLikeVerifyCode(text) { toast = tr("addContactScannedVerify") }
            else if let link = LinkRouter.normalize(text) { join = PendingJoin(link: link, scanned: true) }
            else { toast = tr("phoneScanNotInvite") }
        }
        .sheet(item: $join) { j in JoinContactView(link: j.link, scanned: j.scanned) }
        .overlay(alignment: .bottom) { ContactsToast(text: $toast) }
    }

    @ViewBuilder private var card: some View {
        let side: CGFloat = 280
        ZStack {
            if let invite {
                QRCodeImage(text: invite.qrPayload, side: side,
                            center: AnyView(Avatar(picture: picture, size: side * 0.18)))
                    .opacity(stale ? 0.12 : 1)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: stale)
                    .accessibilityElement()
                    .accessibilityLabel(tr("myQrTitle"))
                    .accessibilityIdentifier("my-qr-code")
                if stale {
                    Button { renew(asked: true) } label: {
                        Label(tr("myQrRefresh"), systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(busy)
                    .accessibilityIdentifier("my-qr-refresh")
                }
            } else {
                RoundedRectangle(cornerRadius: 28, style: .continuous)
                    .fill(Color(.secondarySystemGroupedBackground))
                    .frame(width: side, height: side)
                    .overlay {
                        if busy {
                            ProgressView()
                        } else {
                            Button(tr("myQrShow")) { renew(asked: true) }
                                .buttonStyle(.glassProminent)
                                .accessibilityIdentifier("my-qr-show")
                        }
                    }
            }
        }
    }

    /// A new code: with the kept PIN, or after asking for it when the person opened the screen or tapped.
    private func renew(asked: Bool) {
        if let kept {
            Task { _ = await make(kept) }
        } else if asked {
            ask = OwnerAsk(action: tr("myQrAction")) { pw in await make(pw) }
        } else {
            stale = true
        }
    }

    private func make(_ pw: String) async -> String? {
        busy = true
        defer { busy = false }
        do {
            let i: PeerInvite
            do {
                i = try await core.inviteCreate(kind: "qr", short: true, password: pw)
            } catch let e as CoreError where e.code == "bad_request" && e.message.contains("unknown field") {
                i = try await core.inviteCreate(kind: "qr", password: pw)
            }
            invite = i
            stale = false
            kept = pw
            error = nil
            return nil
        } catch {
            kept = nil
            stale = invite != nil
            return contactsErrorText(error)
        }
    }

    /// Renew 20 seconds before the code expires (at least 10 seconds from now).
    private func renewWhenDue() async {
        guard let invite else { return }
        let left = Double(invite.expiresMs) / 1000 - Date().timeIntervalSince1970 - 20
        try? await Task.sleep(for: .seconds(max(10, left)))
        if Task.isCancelled { return }
        stale = true
        renew(asked: false)
    }

    private func shareLink() {
        let run: @MainActor (String) async -> String? = { pw in
            do {
                let link = try await core.inviteCreate(kind: "link", password: pw).link
                share = ContactsSharedText(text: tr("addContactShareText", ["link": link]))
                return nil
            } catch {
                return contactsErrorText(error)
            }
        }
        if let kept {
            Task { error = await run(kept) }
        } else {
            ask = OwnerAsk(action: tr("addContactShareLinkAction"), run: run)
        }
    }
}
