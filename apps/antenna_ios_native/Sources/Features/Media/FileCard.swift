// SPDX-License-Identifier: AGPL-3.0-only
// A file in the chat (PARITY 60, 61): a compact card with its type's icon, name, size and state in one line, as
// Messages and Signal draw documents. Its states follow the core's record (`FileInfo.state`):
// - received: on its way, waiting for a tap (a contact kept at `limited`, D-174: "Download" fetches it), checking,
//   waiting for the owner (Accept, or Reject), held by the check (why, and only the owner decides), saved, rejected,
//   withdrawn by the sender;
// - sent: sent (withdraw while the contact has not answered), saved by the contact, waiting for them, held by their
//   check, declined, withdrawn.
// A saved file opens in Quick Look (QLPreviewController, the system's sandboxed viewer: the app never parses it); a
// PDF or a picture offers Markup on a copy (D-220), and the edited copy goes on to the send review (`onEdited`). When
// the contact's name is taken or not allowed here, Accept asks for another name (`file_name_check`, then
// `file_accept {name}`). A file the check held (a program, an installer, an archive it could not look into) or one it
// found a threat in or could not finish is saved only by the owner: Keep anyway, with the PIN (`file_accept {force,
// password}`, lib/ui/files/file_actions.dart `acceptFileFlow`).

import SwiftUI

struct FileCard: View {
    let file: MediaFile
    /// The copy the owner marked up in Quick Look: the chat puts it into its send review.
    var onEdited: ((URL) -> Void)? = nil
    @Environment(\.core) private var core
    @Environment(\.mediaBare) private var bare
    @State private var shown: MediaFile?
    @State private var busy = false
    @State private var error: String?
    @State private var renaming = false
    @State private var newName = ""
    @State private var nameNote: String?
    @State private var ask: OwnerAsk?

    private var f: MediaFile { shown ?? file }

    var body: some View {
        VStack(spacing: 0) {
            card
            actions
        }
        .background(bare ? AnyShapeStyle(.clear) : AnyShapeStyle(.fill.tertiary), in: .rect(cornerRadius: MediaLayout.corner))
        .contextMenu { menu }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("file-card-\(f.id)")
        .alert(tr("filesRenameTitle"), isPresented: $renaming) {
            TextField(tr("filesRenameLabel"), text: $newName)
                .accessibilityIdentifier("file-rename-field")
            Button(tr("filesRenameAccept")) { Task { await accept(name: newName) } }
            Button(tr("commonCancel"), role: .cancel) {}
        } message: {
            if let nameNote { Text(nameNote) }
        }
        .ownerPrompt($ask, error: $error)
        .onChange(of: file) { shown = nil }
    }

    private var card: some View {
        Button(action: open) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10).fill(tint.opacity(0.16))
                    Image(systemName: icon).font(.title3).foregroundStyle(tint)
                }
                .frame(width: 44, height: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text(f.name)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(stateLine)
                        .font(.caption)
                        .foregroundStyle(stateIsWarning ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                        .lineLimit(2)
                        .accessibilityIdentifier("file-state")
                }
                Spacer(minLength: 0)
                if busy { ProgressView() }
            }
            .padding(10)
            .frame(width: MediaLayout.maxWidth, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    // MARK: what it looks like

    private var icon: String {
        let ext = (f.name as NSString).pathExtension.lowercased()
        if f.withdrawn { return "arrow.uturn.backward" }
        if f.held != nil || f.state == "blocked" { return "exclamationmark.shield" }
        switch ext {
        case "pdf": return "doc.richtext"
        case "zip", "tar", "gz", "tgz", "7z", "rar": return "archivebox"
        case "dmg", "pkg", "exe", "msi", "apk", "ipa": return "shippingbox"
        case "key", "ppt", "pptx": return "rectangle.on.rectangle.angled"
        case "numbers", "xls", "xlsx", "csv": return "tablecells"
        case "pages", "doc", "docx", "rtf": return "doc.text"
        default: break
        }
        switch f.mediaClass {
        case .picture, .cameraPhoto: return "photo"
        case .video: return "film"
        case .audio: return "waveform"
        case .text: return "doc.plaintext"
        case .other: return "doc"
        }
    }

    private var tint: Color {
        if f.held != nil || f.state == "blocked" { return .orange }
        if f.withdrawn || f.state == "rejected" || f.state == "refused" { return .secondary }
        return .accentColor
    }

    private var stateIsWarning: Bool { f.held != nil || f.state == "blocked" || error != nil }

    private var stateLine: String {
        if let error { return error }
        let size = MediaRules.sizeText(f.size)
        let state: String
        if f.outgoing {
            switch f.state {
            case "accepted": state = tr("filesRowDelivered", ["contact": f.contact])
            case "held": state = tr("filesRowOutHeld", ["contact": f.contact])
            case "blocked": state = tr("filesRowOutBlocked", ["contact": f.contact])
            case "rejected": state = tr("filesRowDeclined")
            case "withdrawn": state = tr("filesRowWithdrawn")
            default: state = tr("filesRowSent")
            }
        } else {
            if f.fetchOnTap { return "\(size) · \(tr("filesRowNotDownloaded"))" }
            switch f.state {
            case "offered": state = tr("filesRowDownloading")
            case "downloaded": state = tr("filesRowChecking")
            case "checked": state = f.held != nil ? tr("filesRowHeld") : tr("filesRowWaiting")
            case "accepted": state = tr("filesRowSaved")
            case "rejected", "refused": state = tr("filesRowRejected")
            case "withdrawn": state = tr("filesRowWithdrawn")
            default: state = f.state
            }
        }
        if let held = f.held, !held.message.isEmpty { return "\(size) · \(state)\n\(held.message)" }
        return "\(size) · \(state)"
    }

    // MARK: what it does

    @ViewBuilder private var actions: some View {
        if !f.outgoing && f.fetchOnTap {
            row { Button(tr("filesDownload")) { Task { await fetch() } }.accessibilityIdentifier("file-download") }
        } else if !f.outgoing && f.state == "checked" && needsKeep {
            VStack(alignment: .leading, spacing: 6) {
                Text(tr("filesHeldKeepNote")).font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                HStack {
                    Button(tr("filesReject"), role: .destructive) { Task { await reject() } }
                        .accessibilityIdentifier("file-reject")
                    Spacer()
                    Button(tr("filesKeepAnyway")) { keepAnyway() }
                        .fontWeight(.semibold)
                        .accessibilityIdentifier("file-keep")
                }
            }
            .font(.subheadline)
            .padding(.horizontal, 14)
            .padding(.bottom, 10)
            .frame(width: MediaLayout.maxWidth)
        } else if !f.outgoing && f.state == "checked" {
            row {
                Button(tr("filesReject"), role: .destructive) { Task { await reject() } }
                    .accessibilityIdentifier("file-reject")
                Spacer()
                Button(tr("filesAccept")) { Task { await accept(name: nil) } }
                    .fontWeight(.semibold)
                    .accessibilityIdentifier("file-accept")
            }
        }
    }

    private func row<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack { content() }
            .font(.subheadline)
            .padding(.horizontal, 14)
            .padding(.bottom, 10)
            .frame(width: MediaLayout.maxWidth)
    }

    @ViewBuilder private var menu: some View {
        if canOpen {
            Button(tr("filesOpenFile"), systemImage: "eye", action: open)
            Button(tr("filesShare"), systemImage: "square.and.arrow.up") {
                if let url = MediaPaths.local(f, core: core) { _ = MediaShowUI.shared.share(url) { _ in } }
            }
        }
        if f.outgoing && (f.state == "sent" || f.state == "offered") {
            Button(tr("filesWithdraw"), systemImage: "xmark.circle", role: .destructive) {
                Task { await withdraw() }
            }
            .accessibilityIdentifier("file-withdraw")
        }
        if !f.outgoing && f.state == "checked" {
            Button(tr("filesRenameTitle"), systemImage: "pencil") {
                newName = f.name
                nameNote = nil
                renaming = true
            }
        }
    }

    /// A saved received file, or the owner's own.
    private var canOpen: Bool {
        guard MediaPaths.local(f, core: core) != nil else { return false }
        return f.outgoing || f.state == "accepted"
    }

    private func open() {
        if !f.outgoing && f.fetchOnTap {
            Task { await fetch() }
            return
        }
        guard canOpen, let url = MediaPaths.local(f, core: core) else { return }
        MediaShowUI.shared.preview(url, edit: true) { answer in
            switch answer {
            case .success(.cannot): _ = MediaShowUI.shared.share(url) { _ in }
            case .success(.edited(let copy)): onEdited?(copy)
            default: break
            }
        }
    }

    private func run(_ work: () async throws -> FileInfo) async {
        busy = true
        defer { busy = false }
        do {
            var next = MediaFile(try await work(), trusted: f.trusted)
            next.messageId = next.messageId ?? f.messageId
            shown = next
            error = nil
        } catch let e as CoreError {
            if e.code == "file_name_taken" || e.code == "bad_name" || e.code == "file_name_invalid" {
                newName = f.name
                nameNote = tr(e.code == "file_name_taken" ? "filesRenameWhyTaken" : "filesRenameWhyInvalid", ["name": f.name])
                renaming = true
            } else {
                error = e.message
            }
        } catch {
            self.error = tr("filesErrUnknown")
        }
    }

    /// Only the owner saves it: held by the check, a threat, or a check that could not finish.
    private var needsKeep: Bool { f.held != nil || f.verdict == "threat" || f.verdict == "failed" }

    /// Keep anyway: the PIN, then `file_accept {force}` (D-130; the core requires the password for such a file).
    private func keepAnyway() {
        let id = f.id
        ask = OwnerAsk(action: tr("filesKeepAction", ["name": f.name])) { password in
            await run { try await core.fileAccept(id: id, force: true, password: password) }
            return error
        }
    }

    private func fetch() async { await run { try await core.fileFetch(id: f.id) } }
    private func reject() async { await run { try await core.fileReject(id: f.id) } }
    private func withdraw() async { await run { try await core.fileWithdraw(id: f.id) } }

    private func accept(name: String?) async {
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmed, !trimmed.isEmpty, trimmed != f.name,
            let check = try? await core.fileNameCheck(id: f.id, name: trimmed), check.state != "ok", check.state != "same"
        {
            newName = check.suggestion ?? trimmed
            nameNote = check.message ?? tr("filesRenameRefused")
            renaming = true
            return
        }
        await run { try await core.fileAccept(id: f.id, name: (trimmed?.isEmpty ?? true) ? nil : trimmed) }
    }
}
