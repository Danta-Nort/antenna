// SPDX-License-Identifier: AGPL-3.0-only
// The row of folder chips that floats over the chat list as Liquid Glass (Telegram's folder tabs, D-230): All, People,
// Agents, the owner's own folders and "+", each with its unread count. A long press on a chip opens its menu: Rename,
// Change order, Show first / Don't show first, Delete (own, with Undo for 6 s; the chats stay) or Hide (built-in).
//
// The integrator puts it over the list: `.safeAreaInset(edge: .top) { FoldersBar(selection: $folder) }` with
// `@Environment(Folders.self)` set, and filters its rows with `folders.filter(rows, in: folder) { $0.rowID }`.

import SwiftUI

struct FoldersBar: View {
    @Binding var selection: String
    @Environment(Folders.self) private var folders
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var editor: FolderEditorMode?
    @State private var ordering = false

    var body: some View {
        if folders.supported == true {
            VStack(spacing: 8) {
                chips
                if let id = folders.undoing, let f = folders.info.byID(id) {
                    UndoBanner(title: folderTitle(f)) { folders.undoDelete() }
                        .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(reduceMotion ? .easeInOut(duration: 0.15) : .snappy, value: folders.undoing)
            .alert(tr("foldersTitle"), isPresented: Binding(get: { folders.failure != nil },
                                                            set: { if !$0 { folders.failure = nil } })) {
                Button(tr("commonClose"), role: .cancel) {}
            } message: {
                Text(folders.failure ?? "")
            }
            .sheet(item: $editor) { mode in
                FolderEditor(mode: mode) { created in
                    if let created { selection = created }
                }
            }
            .sheet(isPresented: $ordering) { FolderOrderSheet() }
        }
    }

    private var chips: some View {
        let shown = folders.shown(selection)
        return ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                GlassEffectContainer(spacing: 8) {
                    HStack(spacing: 8) {
                        ForEach(folders.rowFolders) { f in
                            FolderChip(folder: f, active: f.id == shown, count: folders.unread(in: f.id)) {
                                withAnimation(reduceMotion ? nil : .snappy) { selection = f.id }
                            }
                            .id(f.id)
                            .contextMenu { menu(for: f) }
                        }
                        Button {
                            if folders.ownFolders.count >= maxFolders {
                                folders.failure = tr("folderLimit")
                            } else {
                                editor = .new
                            }
                        } label: {
                            Image(systemName: "plus").font(.body.weight(.semibold)).frame(width: 40, height: 36)
                        }
                        .buttonStyle(.plain)
                        .glassEffect(.regular.interactive(), in: .capsule)
                        .accessibilityLabel(tr("folderNew"))
                        .accessibilityIdentifier("folder-add")
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 4)
                }
            }
            .onChange(of: shown) { _, new in proxy.scrollTo(new) }
        }
        .accessibilityIdentifier("folder-row")
        .sensoryFeedback(.selection, trigger: selection)
    }

    @ViewBuilder private func menu(for f: ChatFolder) -> some View {
        if !f.builtin {
            Button { editor = .edit(f) } label: { Label(tr("folderRename"), systemImage: "pencil") }
        }
        Button { ordering = true } label: { Label(tr("folderReorder"), systemImage: "arrow.up.arrow.down") }
        if f.id != FolderID.all {
            if folders.mainFolder == f.id {
                Button { Task { await folders.setMain(nil) } } label: { Label(tr("folderNotMain"), systemImage: "pin.slash") }
            } else {
                Button { Task { await folders.setMain(f.id) } } label: { Label(tr("folderMakeMain"), systemImage: "pin") }
            }
        }
        if f.builtin {
            Button { Task { await folders.hide(f.id) } } label: { Label(tr("folderHide"), systemImage: "eye.slash") }
        } else {
            Button(role: .destructive) {
                if selection == f.id { selection = FolderID.all }
                folders.startDelete(f.id)
            } label: { Label(tr("folderDelete"), systemImage: "trash") }
        }
    }
}

struct FolderChip: View {
    let folder: ChatFolder
    let active: Bool
    let count: Int
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: folderSymbol(folder)).font(.subheadline)
                Text(folderTitle(folder)).font(.subheadline.weight(.semibold)).lineLimit(1)
                if count > 0 {
                    Text(count > 99 ? "99+" : "\(count)")
                        .font(.caption2.weight(.bold)).monospacedDigit()
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(active ? Color.white.opacity(0.3) : Color.accentColor, in: .capsule)
                        .foregroundStyle(active ? Color.white : Color.white)
                }
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 36)
            .foregroundStyle(active ? Color.white : Color.primary)
        }
        .buttonStyle(.plain)
        .glassEffect(active ? .regular.tint(.accentColor).interactive() : .regular.interactive(), in: .capsule)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(active ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("folder-chip-\(folder.id)")
    }
}

private struct UndoBanner: View {
    let title: String
    let undo: () -> Void

    var body: some View {
        HStack {
            Text(tr("folderDeleted")).font(.subheadline)
            Text(title).font(.subheadline.weight(.semibold)).lineLimit(1)
            Spacer(minLength: 8)
            Button(tr("folderUndo"), action: undo).font(.subheadline.weight(.semibold))
                .accessibilityIdentifier("folder-undo")
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .glassEffect(.regular, in: .capsule)
        .padding(.horizontal, 16)
    }
}

// MARK: - Order

struct FolderOrderSheet: View {
    @Environment(Folders.self) private var folders
    @Environment(\.dismiss) private var dismiss
    @State private var ids: [String] = []
    @State private var editMode: EditMode = .active

    var body: some View {
        NavigationStack {
            List {
                Section { Text(tr("folderReorderHint")).font(.footnote).foregroundStyle(.secondary) }
                ForEach(ids, id: \.self) { id in
                    if let f = folders.info.byID(id) {
                        HStack {
                            Label(folderTitle(f), systemImage: folderSymbol(f))
                                .foregroundStyle(f.hidden ? .secondary : .primary)
                            if f.hidden {
                                Spacer()
                                Button(tr("folderShow")) { Task { await folders.hide(f.id, hidden: false) } }
                                    .buttonStyle(.borderless)
                            }
                        }
                    }
                }
                .onMove { from, to in ids.move(fromOffsets: from, toOffset: to) }
            }
            .environment(\.editMode, $editMode)
            .navigationTitle(tr("folderReorder"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(role: .confirm) {
                        Task { if await folders.order(ids) { dismiss() } }
                    }
                    .accessibilityLabel(tr("commonDone"))
                    .accessibilityIdentifier("folder-order-done")
                }
            }
        }
        .presentationDetents([.medium, .large])
        .onAppear { ids = folders.info.folders.filter { $0.id != folders.undoing }.map(\.id) }
    }
}
