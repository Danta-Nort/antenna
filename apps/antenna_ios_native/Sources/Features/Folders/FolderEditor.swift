// SPDX-License-Identifier: AGPL-3.0-only
// New folder / Edit folder (folder_sheets.dart): a name, an icon from the app's set, the chats to put in it (a search,
// people and agents together with the agents marked). A sheet with a close and a confirm button; saving goes to the core
// (`folder_set`) and the bar selects a new folder at once.

import SwiftUI

enum FolderEditorMode: Identifiable {
    case new
    case newWith(chats: [String])
    case edit(ChatFolder)

    var id: String {
        switch self {
        case .new, .newWith: "new"
        case .edit(let f): f.id
        }
    }
}

struct FolderEditor: View {
    let mode: FolderEditorMode
    /// Called after a successful save with the new folder's ID (nil when an existing one was changed).
    var done: (String?) -> Void = { _ in }

    @Environment(Folders.self) private var folders
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var icon: String?
    @State private var picked: Set<String> = []
    @State private var query = ""
    @State private var saving = false
    @State private var error: String?
    @FocusState private var nameFocused: Bool

    private var editing: ChatFolder? { if case .edit(let f) = mode { f } else { nil } }

    private var canSave: Bool {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return !n.isEmpty && n.count <= maxFolderName && !saving
    }

    private var rows: [FolderChat] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        return folders.chats.filter { q.isEmpty || $0.title.lowercased().contains(q) }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(tr("folderName"), text: $name)
                        .focused($nameFocused)
                        .textInputAutocapitalization(.sentences)
                        .onChange(of: name) { _, v in if v.count > maxFolderName { name = String(v.prefix(maxFolderName)) } }
                        .accessibilityIdentifier("folder-name")
                    if let error { Text(error).font(.footnote).foregroundStyle(.red) }
                }
                Section(tr("folderIcon")) {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 6), spacing: 8) {
                        ForEach(folderSymbols, id: \.name) { item in
                            let selected = (icon ?? "folder") == item.name
                            Button { icon = item.name } label: {
                                Image(systemName: item.symbol)
                                    .font(.title3)
                                    .frame(maxWidth: .infinity, minHeight: 44)
                                    .foregroundStyle(selected ? Color.white : Color.primary)
                                    .background(selected ? Color.accentColor : Color(.secondarySystemFill), in: .rect(cornerRadius: 12))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(item.name)
                            .accessibilityAddTraits(selected ? .isSelected : [])
                            .accessibilityIdentifier("folder-icon-\(item.name)")
                        }
                    }
                    .padding(.vertical, 4)
                }
                Section(tr("folderChats")) {
                    TextField(tr("listSearchHint"), text: $query)
                        .accessibilityIdentifier("folder-search")
                    ForEach(rows) { chat in
                        Button {
                            if picked.contains(chat.row) { picked.remove(chat.row) } else { picked.insert(chat.row) }
                        } label: {
                            HStack {
                                Text(chat.title).foregroundStyle(.primary)
                                if folders.rowIsAgent(chat.row) {
                                    Text(tr("folderAgentMark")).font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 6).padding(.vertical, 2)
                                        .background(Color.accentColor.opacity(0.15), in: .capsule)
                                        .foregroundStyle(Color.accentColor)
                                }
                                Spacer()
                                if picked.contains(chat.row) { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
                            }
                        }
                        .accessibilityAddTraits(picked.contains(chat.row) ? .isSelected : [])
                        .accessibilityIdentifier("folder-pick-\(chat.row)")
                    }
                }
            }
            .navigationTitle(editing == nil ? tr("folderNew") : tr("folderEdit"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(role: .close) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(role: .confirm) { Task { await save() } }
                        .disabled(!canSave)
                        .accessibilityLabel(tr("commonDone"))
                        .accessibilityIdentifier("folder-sheet-done")
                }
            }
        }
        .presentationDetents([.large])
        .onAppear {
            switch mode {
            case .new: nameFocused = true
            case .newWith(let chats): picked = Set(chats); nameFocused = true
            case .edit(let f): name = f.name ?? ""; icon = f.icon; picked = Set(f.chats)
            }
        }
    }

    private func save() async {
        saving = true
        error = nil
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        // The order of the chat list, not of the taps
        let chats = folders.chats.map(\.row).filter(picked.contains)
        if let f = editing {
            if await folders.edit(f.id, name: trimmed, icon: icon ?? "", chats: chats) {
                done(nil); dismiss()
            }
        } else if let id = await folders.create(name: trimmed, icon: icon, chats: chats) {
            done(id); dismiss()
        }
        if folders.failure != nil { error = folders.failure }
        saving = false
    }
}
