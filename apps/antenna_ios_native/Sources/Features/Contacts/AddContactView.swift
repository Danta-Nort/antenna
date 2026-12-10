// SPDX-License-Identifier: AGPL-3.0-only
// "Add contact" (D-171, CONTACTS §1, §8; add_contact.dart), as one inset grouped page in the system's look. On top the
// `@name` field with the rules checked while typing (only the exact name finds anyone, CONTACTS §7.3); a moment after a
// valid name is typed it is looked up (`username_lookup`, D-204) and the person shows under the field with their own
// name and picture when their directory profile has them (D-207). Message opens their chat when they are here already
// (D-193), otherwise adds them at level 2 after the PIN (`contact_add`), and the request goes with the first message.
// Below, the other ways, most personal first: scan the QR code on the other person's screen (verified at once; only
// where the camera can scan), show your own, share a link that works once for 7 days, paste a link someone sent.

import SwiftUI
import UIKit

struct AddContactView: View {
    /// An `@name` to start with (a tapped mention).
    var username: String?
    /// Presented as a sheet: its own navigation bar with ✕.
    var asSheet = false
    /// Opens the chat of a contact (its link ID, or a pending contact's ID); the integrator wires it.
    var onOpenChat: ((String) -> Void)?

    var body: some View {
        if asSheet {
            NavigationStack { AddContactForm(username: username, asSheet: true, onOpenChat: onOpenChat) }
                .presentationDragIndicator(.visible)
        } else {
            AddContactForm(username: username, asSheet: false, onOpenChat: onOpenChat)
        }
    }
}

private enum FindState: Equatable { case searching, found, own, missing, failed(String) }

private struct AddContactForm: View {
    var username: String?
    var asSheet: Bool
    var onOpenChat: ((String) -> Void)?

    @Environment(\.core) private var core
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var find: FindState?
    @State private var hit: PeerLookup?
    @State private var busy = false
    @State private var error: String?
    @State private var ask: OwnerAsk?
    @State private var toast: String?
    @State private var success = 0
    @State private var scanning = false
    @State private var showMyQR = false
    @State private var join: PendingJoin?
    @State private var share: ContactsSharedText?
    @State private var started = false
    @FocusState private var focused: Bool

    private var problem: AtNameProblem? { AtName.problem(name) }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 2) {
                    Text("@").foregroundStyle(.secondary).accessibilityHidden(true)
                    TextField(tr("usernameHint"), text: $name)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.asciiCapable)
                        .textContentType(.username)
                        .submitLabel(.go)
                        .focused($focused)
                        .onSubmit { Task { await go() } }
                        .accessibilityLabel(tr("addContactByName"))
                        .accessibilityIdentifier("add-username-field")
                    if find == .searching || busy { ProgressView().controlSize(.small) }
                }
                if find == .found, let hit {
                    FoundRow(hit: hit, busy: busy) { Task { await message(hit) } }
                }
            } header: {
                Text(tr("addContactByName"))
            } footer: {
                footer
            }

            Section {
                if QRScan.available {
                    OptionRow(icon: "qrcode.viewfinder", title: tr("addContactScan"), text: tr("addContactScanHint"),
                              id: "add-scan") { scanning = true }
                }
                OptionRow(icon: "qrcode", title: tr("myQrTitle"), text: tr("addContactMyQrHint"), id: "add-my-qr") {
                    showMyQR = true
                }
                OptionRow(icon: "square.and.arrow.up", title: tr("addContactShareLink"),
                          text: tr("addContactShareLinkHint"), id: "add-share-link") { shareLink() }
                OptionRow(icon: "doc.on.clipboard", title: tr("phonePasteLink"), text: tr("addContactPasteLinkHint"),
                          id: "add-paste-link") { paste() }
            }
        }
        .navigationTitle(tr("addContactTitle"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if asSheet {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .cancel) { dismiss() }
                }
            }
        }
        .onChange(of: name) {
            // `@` typed first is not part of the name: the field shows it already
            if name.hasPrefix("@") { name = String(name.drop(while: { $0 == "@" })) }
            error = nil
        }
        .task(id: AtName.normalize(name)) { await lookupAfterPause() }
        .onAppear {
            guard !started else { return }
            started = true
            if let username { name = AtName.asTyped(username) } else { focused = true }
        }
        .ownerPrompt($ask, error: $error)
        .qrScanner(isPresented: $scanning, prompt: tr("addContactScanHint")) { text in scanned(text) }
        .sheet(isPresented: $showMyQR) { MyQRView(asSheet: true) }
        .sheet(item: $join) { j in
            JoinContactView(link: j.link, scanned: j.scanned) { id in
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(1000))
                    onOpenChat?(id)
                }
            }
        }
        .sheet(item: $share) { s in ContactsShareSheet(text: s.text).presentationDetents([.medium, .large]) }
        .sensoryFeedback(.success, trigger: success)
        .overlay(alignment: .bottom) { ContactsToast(text: $toast) }
    }

    @ViewBuilder private var footer: some View {
        let typed = !name.trimmingCharacters(in: .whitespaces).isEmpty
        if let error {
            Text(error).foregroundStyle(.red).accessibilityIdentifier("add-username-error")
        } else if typed, let problem {
            Text(problem.text).foregroundStyle(.red).accessibilityIdentifier("add-username-problem")
        } else {
            switch find {
            case .missing:
                Text(tr("addContactNoSuchName", ["name": "@\(AtName.asTyped(name).lowercased())"]))
                    .accessibilityIdentifier("add-found-missing")
            case .own: Text(tr("foundOwn")).accessibilityIdentifier("add-found-own")
            case .failed(let why): Text(why).foregroundStyle(.red)
            case .found, .searching: EmptyView()
            case nil: Text(tr("addContactByNameHint"))
            }
        }
    }

    /// About one keystroke gap after a valid name: one lookup per name typed in one go, not one per letter.
    private func lookupAfterPause() async {
        guard let n = AtName.normalize(name) else {
            find = nil
            hit = nil
            return
        }
        try? await Task.sleep(for: .milliseconds(400))
        if Task.isCancelled { return }
        await lookup(n)
    }

    private func lookup(_ n: String) async {
        find = .searching
        hit = nil
        do {
            let r = try await core.usernameLookup(n)
            guard AtName.normalize(name) == n else { return }
            hit = r
            find = !r.found ? .missing : (r.own == true ? .own : .found)
        } catch let e as CoreError where e.code == "bad_name" {
            find = nil
        } catch let e as CoreError where e.code == "bad_request" || e.code == "unknown_command" {
            // An older core: no result, Add adds as before
            find = nil
        } catch {
            guard AtName.normalize(name) == n else { return }
            find = .failed(contactsErrorText(error))
        }
    }

    /// The keyboard's Go: the person's row, looked up first if needed; then Message.
    private func go() async {
        guard let n = AtName.normalize(name), !busy else { return }
        if !(find == .found && hit?.username == n) { await lookup(n) }
        if find == .found, let hit { await message(hit) }
    }

    /// Their chat when they are here (or pending); otherwise add them at level 2 after the PIN.
    private func message(_ hit: PeerLookup) async {
        if let id = hit.linkId ?? hit.pending {
            onOpenChat?(id)
            if asSheet { dismiss() }
            return
        }
        let at = "@\(hit.username)"
        ask = OwnerAsk(action: tr("addContactAction", ["name": at])) { pw in
            busy = true
            defer { busy = false }
            do {
                let me = try? await core.contactsUsernameGet()
                let ok = try await core.contactAdd(username: hit.username, name: me?.name, password: pw)
                success += 1
                switch try AddOutcome(ok) {
                case .linked(let r):
                    toast = tr("addContactSent", ["name": at])
                    onOpenChat?(r.linkId)
                case .pending(let p):
                    toast = tr("addContactPending", ["name": at])
                    onOpenChat?(p.id)
                }
                return nil
            } catch {
                return contactsErrorText(error, name: at)
            }
        }
    }

    private func scanned(_ text: String?) {
        guard let text else { return }
        if LinkRouter.looksLikeVerifyCode(text) {
            toast = tr("addContactScannedVerify")
        } else if let link = LinkRouter.normalize(text) {
            join = PendingJoin(link: link, scanned: true)
        } else {
            toast = tr("phoneScanNotInvite")
        }
    }

    /// "Add this contact?" with a field for the link and the system's Paste button: the clipboard is read only by
    /// that button, so iOS never asks "Allow Paste" (reading it here would, on every tap).
    private func paste() {
        join = PendingJoin(link: "", scanned: false)
    }

    /// A 7-day link (one use) into the system's share sheet.
    private func shareLink() {
        ask = OwnerAsk(action: tr("addContactShareLinkAction")) { pw in
            do {
                let invite = try await core.inviteCreate(kind: "link", password: pw)
                share = ContactsSharedText(text: tr("addContactShareText", ["link": invite.link]))
                return nil
            } catch {
                return contactsErrorText(error)
            }
        }
    }
}

/// The person a lookup found: picture, name, @name; Message.
private struct FoundRow: View {
    let hit: PeerLookup
    let busy: Bool
    let action: () -> Void

    private var title: String { hit.display ?? "@\(hit.username)" }

    private var photo: UIImage? {
        hit.pictureBase64.flatMap { Data(base64Encoded: $0) }.flatMap(UIImage.init(data:))
    }

    var body: some View {
        HStack(spacing: 12) {
            ContactPicture(picture: .contactsPicture(drawn: hit.drawn, name: title), photo: photo, size: 48)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title).font(.body.weight(.semibold)).lineLimit(1)
                    if hit.kind == "agent" {
                        Text(tr("peerKindAgent")).font(.caption.weight(.medium))
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(Capsule().fill(Color.secondary.opacity(0.15)))
                    }
                }
                Text(hit.linkId != nil ? tr("foundInContacts") : (hit.display != nil ? "@\(hit.username)"
                    : tr("foundNameLater")))
                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 8)
            Button(tr("foundMessage"), action: action)
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .disabled(busy)
                .accessibilityIdentifier("add-found-message")
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("add-found-person")
    }
}

/// One way to add someone: an icon, a title and a line under it, as a Settings row.
private struct OptionRow: View {
    let icon: String
    let title: String
    let text: String
    let id: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: icon)
                    .font(.body.weight(.medium))
                    .foregroundStyle(.tint)
                    .frame(width: 30)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundStyle(Color(.label))
                    Text(text).font(.subheadline).foregroundStyle(Color(.secondaryLabel))
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                    .foregroundStyle(Color(.tertiaryLabel))
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier(id)
    }
}

/// Text for the system's share sheet.
struct ContactsSharedText: Identifiable {
    let id = UUID()
    let text: String
}

/// The system's share sheet (UIActivityViewController) for a piece of text.
struct ContactsShareSheet: UIViewControllerRepresentable {
    let text: String

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [text], applicationActivities: nil)
    }

    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

/// A short line at the bottom, in glass, that goes by itself after a few seconds (the system has no toast; Messages
/// and Contacts show such lines in place).
struct ContactsToast: View {
    @Binding var text: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if let t = text {
                Text(t)
                    .font(.subheadline.weight(.medium))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .glassEffect(.regular, in: .rect(cornerRadius: 20))
                    .padding(.horizontal, 20)
                    .padding(.bottom, 12)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                    .accessibilityIdentifier("toast")
                    .task(id: t) {
                        UIAccessibility.post(notification: .announcement, argument: t)
                        try? await Task.sleep(for: .seconds(4))
                        withAnimation { text = nil }
                    }
            }
        }
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(duration: 0.35), value: text)
    }
}
