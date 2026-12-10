// SPDX-License-Identifier: AGPL-3.0-only
// Note to Self (lib/ui/notes/notes_chat.dart), as Signal's Note to Self and Telegram's Saved Messages: a chat with
// oneself, pinned first in Chats. The notes on the right, newest at the bottom, each with its time and whether it went
// to the owner's other devices ("From <device>" for one written elsewhere); the header says where notes go. A text goes
// with Save; photos and files from the + menu (`note_file`). A long press: Reply, Copy, Edit, Delete. The search field
// keeps only the notes with the words (`notes {query}`). No calls here.

import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// The list's first row: Note to Self with the pin, its newest note or what it is for.
struct NotesRow: View {
    let model: NotesModel
    /// At the accessibility sizes the name gets the whole line and the time goes under it, as in ChatListRow.
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        let large = textSize.isAccessibilitySize
        HStack(alignment: .top, spacing: 12) {
            NotesAvatar(size: 54)
            VStack(alignment: .leading, spacing: 2) {
                if large {
                    Text(tr("notesTitle")).font(.body.weight(.semibold)).lineLimit(2)
                    HStack(alignment: .firstTextBaseline) {
                        pin
                        time
                    }
                } else {
                    HStack(alignment: .firstTextBaseline) {
                        Text(tr("notesTitle")).font(.body.weight(.semibold)).lineLimit(1)
                        pin
                        Spacer(minLength: 8)
                        time
                    }
                }
                Text(model.last.map(NotesModel.preview) ?? tr("notesEmptyRow"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(large ? 3 : 2, reservesSpace: !large)
                    .accessibilityIdentifier("notes-row-preview")
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var pin: some View {
        Image(systemName: "pin.fill").font(.caption).foregroundStyle(.secondary)
            .accessibilityHidden(true)
    }

    @ViewBuilder private var time: some View {
        if let last = model.last {
            Text(ChatListRow.time(Date(timeIntervalSince1970: Double(last.ts) / 1000)))
                .font(.subheadline).foregroundStyle(.secondary)
        }
    }
}

struct NotesAvatar: View {
    let size: CGFloat

    var body: some View {
        Image(systemName: "bookmark.fill")
            .font(.system(size: size * 0.42))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(Circle().fill(Color.accentColor.gradient))
            .accessibilityHidden(true)
    }
}

struct NotesView: View {
    let model: NotesModel
    @Environment(\.core) private var core
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var text = ""
    @State private var search = ""
    @State private var replying: NotesAPI.Entry?
    @State private var editing: NotesAPI.Entry?
    @State private var pickingPhotos = false
    @State private var photos: [PhotosPickerItem] = []
    @State private var importing = false
    @State private var saved = 0
    @FocusState private var focused: Bool

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(model.notes) { note in
                        NoteBubble(note: note)
                            .id(note.id)
                            .contextMenu { menu(note) }
                            .transition(reduceMotion ? AnyTransition.opacity : AnyTransition.scale(scale: 0.6, anchor: .bottomTrailing).combined(with: .opacity))
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .animation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(duration: 0.35, bounce: 0.25), value: model.notes.map(\.id))
            }
            .defaultScrollAnchor(.bottom)
            .scrollDismissesKeyboard(.interactively)
            .accessibilityIdentifier("notes-page")
            .overlay {
                if model.notes.isEmpty, model.supported == true {
                    if model.query.isEmpty {
                        Text(tr("notesEmpty"))
                            .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                            .padding(32)
                            .accessibilityIdentifier("notes-empty")
                    } else {
                        ContentUnavailableView.search(text: model.query)
                            .accessibilityIdentifier("notes-nothing")
                    }
                }
            }
            .onChange(of: model.notes.last?.id) { _, id in
                guard let id, model.query.isEmpty else { return }
                withAnimation(reduceMotion ? nil : .default) { proxy.scrollTo(id, anchor: .bottom) }
            }
        }
        .safeAreaBar(edge: .bottom) { composer }
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 0) {
                    Text(tr("notesTitle")).font(.headline)
                    Text(model.devices > 0 ? tr("notesDevices", ["count": model.devices]) : tr("notesThisDeviceOnly"))
                        .font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("notes-devices")
                }
                .accessibilityElement(children: .combine)
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: tr("notesSearchHint"))
        .task(id: search) { await model.search(search, core: core) }
        .task { await model.load(core: core) }
        .photosPicker(isPresented: $pickingPhotos, selection: $photos, matching: .any(of: [.images, .videos]))
        .onChange(of: photos) { _, items in
            guard !items.isEmpty else { return }
            photos = []
            Task { for item in items { await sendPhoto(item) } }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            Task { for url in urls { await sendFile(url) } }
        }
        .alert(model.error ?? "", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button(tr("commonClose"), role: .cancel) { model.error = nil }
        }
        .sensoryFeedback(.impact(weight: .light), trigger: saved)
        .toolbar(.hidden, for: .tabBar)
    }

    @ViewBuilder private func menu(_ note: NotesAPI.Entry) -> some View {
        Button { replying = note; editing = nil; focused = true } label: {
            Label(tr("msgActionReply"), systemImage: "arrowshape.turn.up.left")
        }
        .accessibilityIdentifier("note-reply")
        if let t = note.text, note.kind == "text" {
            Button { UIPasteboard.general.string = t } label: { Label(tr("msgActionCopy"), systemImage: "doc.on.doc") }
                .accessibilityIdentifier("note-copy")
            Button { editing = note; replying = nil; text = t; focused = true } label: {
                Label(tr("msgActionEdit"), systemImage: "pencil")
            }
            .accessibilityIdentifier("note-edit")
        }
        Divider()
        Button(role: .destructive) { Task { await model.delete(note.id, core: core) } } label: {
            Label(tr("notesDelete"), systemImage: "trash")
        }
        .accessibilityIdentifier("note-delete")
    }

    private var composer: some View {
        VStack(spacing: 6) {
            if let r = replying ?? editing {
                HStack(spacing: 8) {
                    Image(systemName: editing != nil ? "pencil" : "arrowshape.turn.up.left").foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(editing != nil ? tr("msgEditing") : tr("msgActionReply"))
                            .font(.caption.weight(.semibold)).foregroundStyle(.tint)
                        Text(NotesModel.preview(r)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Button {
                        if editing != nil { text = "" }
                        replying = nil
                        editing = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .accessibilityLabel(tr("commonCancel"))
                }
                .padding(.horizontal, 14)
                .accessibilityIdentifier("notes-banner")
            }
            HStack(alignment: .bottom, spacing: 8) {
                Menu {
                    Button { pickingPhotos = true } label: { Label(tr("notesPhotos"), systemImage: "photo.on.rectangle") }
                    Button { importing = true } label: { Label(tr("notesAttachFile"), systemImage: "doc") }
                } label: {
                    Image(systemName: "plus")
                        .font(.title3.weight(.medium))
                        .frame(width: 44, height: 44)
                        .glassEffect(.regular.interactive(), in: .circle)
                }
                .accessibilityLabel(tr("notesAttachFile"))
                .accessibilityIdentifier("notes-attach")
                HStack(alignment: .bottom, spacing: 4) {
                    TextField(tr("notesComposerHint"), text: $text, axis: .vertical)
                        .lineLimit(1...6)
                        .focused($focused)
                        .padding(.vertical, 11)
                        .padding(.leading, 16)
                        .accessibilityIdentifier("notes-field")
                    if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button { save() } label: {
                            Image(systemName: "arrow.up.circle.fill")
                                .font(.system(.title, design: .rounded))
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(.white, Color.accentColor)
                        }
                        .padding(4)
                        .accessibilityLabel(tr("notesSend"))
                        .accessibilityIdentifier("notes-save")
                    }
                }
                .frame(minHeight: 44)
                .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 22))
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 6)
        }
    }

    private func save() {
        let words = text
        let edit = editing
        let reply = replying
        text = ""
        editing = nil
        replying = nil
        saved += 1
        Task {
            if let edit {
                await model.edit(edit.id, text: words, core: core)
            } else if !(await model.add(words, replyTo: reply?.id, core: core)) {
                text = words
            }
        }
    }

    private func sendPhoto(_ item: PhotosPickerItem) async {
        guard let data = try? await item.loadTransferable(type: Data.self) else { return }
        let ext = item.supportedContentTypes.first?.preferredFilenameExtension ?? "jpg"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("antenna-notes", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let file = url.appendingPathComponent("\(UUID().uuidString).\(ext)")
        guard (try? data.write(to: file)) != nil else { return }
        await model.addFile(file, name: nil, core: core)
        try? FileManager.default.removeItem(at: file)
    }

    private func sendFile(_ source: URL) async {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("antenna-notes/\(UUID().uuidString)",
                                                                                isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let copy = dir.appendingPathComponent(source.lastPathComponent)
        guard (try? FileManager.default.copyItem(at: source, to: copy)) != nil else { return }
        await model.addFile(copy, name: source.lastPathComponent, core: core)
        try? FileManager.default.removeItem(at: dir)
    }
}

/// One note on the right: its quote, its words or file, and the time with where it went.
private struct NoteBubble: View {
    let note: NotesAPI.Entry

    var body: some View {
        HStack {
            Spacer(minLength: 48)
            VStack(alignment: .trailing, spacing: 4) {
                if let from = note.from {
                    Text(tr("notesFrom", ["device": from])).font(.caption2).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 6) {
                    if let r = note.reply {
                        HStack(spacing: 6) {
                            Capsule().fill(.white.opacity(0.7)).frame(width: 3)
                            Text(r.snippet).font(.footnote).lineLimit(2).foregroundStyle(.white.opacity(0.85))
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    content
                    HStack(spacing: 4) {
                        Spacer(minLength: 0)
                        if note.editedMs != nil {
                            Text(tr("msgEdited")).font(.caption2)
                        }
                        Text(Date(timeIntervalSince1970: Double(note.ts) / 1000).formatted(date: .omitted, time: .shortened))
                            .font(.caption2)
                        if note.from == nil {
                            Image(systemName: (note.synced ?? 0) > 0 ? "checkmark.circle.fill" : "checkmark")
                                .font(.caption2)
                                .accessibilityLabel(tr((note.synced ?? 0) > 0 ? "notesSynced" : "notesSaved"))
                        }
                    }
                    .foregroundStyle(.white.opacity(0.8))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .foregroundStyle(.white)
                .background(Color.accentColor, in: .rect(cornerRadius: 18))
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("note-\(note.id.prefix(8))")
    }

    @ViewBuilder private var content: some View {
        if note.kind == "file", let f = note.file {
            if f.state == "saved", f.mime.hasPrefix("image/"), let p = f.path, let image = UIImage(contentsOfFile: p) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 240, maxHeight: 320)
                    .clipShape(.rect(cornerRadius: 12))
                    .accessibilityLabel(f.name)
            } else {
                HStack(spacing: 10) {
                    Image(systemName: f.mime.hasPrefix("audio/") ? "waveform" : "doc.fill").font(.title2)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(f.name).font(.subheadline.weight(.semibold)).lineLimit(2)
                        Text(stateLine(f)).font(.caption).opacity(0.85)
                    }
                }
            }
        } else {
            Text(note.text ?? "").font(.body).textSelection(.enabled)
        }
    }

    private func stateLine(_ f: NotesAPI.File) -> String {
        switch f.state {
        case "arriving": tr("notesArriving")
        case "held": tr("notesHeld")
        case "gone": tr("notesGone")
        default: ByteCountFormatter.string(fromByteCount: f.size, countStyle: .file)
        }
    }
}
