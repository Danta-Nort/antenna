// SPDX-License-Identifier: AGPL-3.0-only
// A new group (new_group.dart), as Messages and Signal make one: a sheet, first who is in it (ticks on the owner's
// contacts, `.searchable`), then its name and photo, then Create. The creator is the admin, the only one who adds
// people (D-155); each contact gets an invitation and is in once their owner accepts. A contact whose Antenna cannot
// take groups yet, or who is not online to learn about the group, is named afterwards with why, and the group is
// made anyway. The photo is picked and cropped in a circle (GroupPhotoPicker.swift): the cropped square goes to the
// core as a 512 × 512 JPEG from the app's temporary folder, and the core checks it and rebuilds it before any member
// sees it.

import SwiftUI
import UIKit

struct NewGroupView: View {
    /// The group was made: its ID (the integrator opens its chat).
    var onCreated: ((String) -> Void)?

    @Environment(\.core) private var core
    @Environment(\.dismiss) private var dismiss
    @State private var book = ContactsBook()
    @State private var picked: Set<String> = []
    @State private var query = ""
    @State private var path: [Int] = []

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if book.loaded && book.active.isEmpty {
                    Text(tr("groupNoContacts")).foregroundStyle(.secondary)
                }
                Section {
                    ForEach(shown) { c in
                        Button { toggle(c.linkId) } label: {
                            HStack(spacing: 12) {
                                ContactPicture(picture: book.picture(c), photo: book.photo(c.linkId), size: 40)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(c.displayName).foregroundStyle(.primary)
                                    if let u = c.shownUsername {
                                        Text("@\(u)").font(.subheadline).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                Image(systemName: picked.contains(c.linkId) ? "checkmark.circle.fill" : "circle")
                                    .font(.title3)
                                    .foregroundStyle(picked.contains(c.linkId) ? Color.accentColor : Color.secondary)
                                    .accessibilityHidden(true)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(picked.contains(c.linkId) ? .isSelected : [])
                        .accessibilityIdentifier("group-pick-\(c.linkId.prefix(8))")
                    }
                } header: {
                    Text(tr("groupPickHint"))
                }
            }
            .searchable(text: $query)
            .navigationTitle(tr("groupPickTitle"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .cancel) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(picked.isEmpty ? tr("groupNext") : tr("groupNextCount", ["count": picked.count])) {
                        path = [1]
                    }
                    .disabled(picked.isEmpty)
                    .accessibilityIdentifier("group-next")
                }
            }
            .navigationDestination(for: Int.self) { _ in
                NewGroupDetails(book: book, picked: book.active.filter { picked.contains($0.linkId) }) { id in
                    onCreated?(id)
                    dismiss()
                }
            }
            .task { await book.load(core) }
        }
        .presentationDragIndicator(.visible)
    }

    private var shown: [PeerContact] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return book.active }
        return book.active.filter {
            $0.displayName.localizedCaseInsensitiveContains(q) || ($0.shownUsername ?? "").localizedCaseInsensitiveContains(q)
        }
    }

    private func toggle(_ id: String) {
        if picked.contains(id) { picked.remove(id) } else { picked.insert(id) }
    }
}

/// The name and photo, the chosen members, and Create.
private struct NewGroupDetails: View {
    let book: ContactsBook
    let picked: [PeerContact]
    let created: (String) -> Void

    @Environment(\.core) private var core
    @State private var name = ""
    @State private var picking = false
    @State private var photo: UIImage?
    @State private var busy = false
    @State private var error: String?
    @State private var failed: String?
    @State private var madeID: String?
    @State private var success = 0
    @FocusState private var focused: Bool

    private var valid: Bool {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return !n.isEmpty && n.count <= 64
    }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    Button { picking = true } label: {
                        ZStack(alignment: .bottomTrailing) {
                            GroupCirclePicture(name: name, photo: photo, size: 64)
                            Image(systemName: "camera.circle.fill")
                                .font(.title3)
                                .symbolRenderingMode(.multicolor)
                                .background(Circle().fill(Color(.systemBackground)))
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(tr("groupPhotoChoose"))
                    .accessibilityIdentifier("group-photo")
                    TextField(tr("groupNameHint"), text: $name)
                        .font(.title3)
                        .focused($focused)
                        .submitLabel(.done)
                        .accessibilityLabel(tr("groupNameLabel"))
                        .accessibilityIdentifier("group-name")
                }
            } footer: {
                if !name.isEmpty && !valid { Text(tr("groupNameInvalid")).foregroundStyle(.red) }
                else { Text(tr("groupAdminNote")) }
            }

            Section {
                ForEach(picked) { c in
                    HStack(spacing: 12) {
                        ContactPicture(picture: book.picture(c), photo: book.photo(c.linkId), size: 32)
                        Text(c.displayName)
                    }
                }
            } header: {
                Text(tr("groupMembersCount", ["count": picked.count + 1]))
            } footer: {
                if let error { Text(error).foregroundStyle(.red).accessibilityIdentifier("group-error") }
            }
        }
        .navigationTitle(tr("groupNew"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                if busy {
                    ProgressView()
                } else {
                    Button(tr("groupCreate"), role: .confirm) { Task { await create() } }
                        .disabled(!valid)
                        .accessibilityIdentifier("group-create")
                }
            }
        }
        .onAppear { focused = true }
        .croppedPhotoPicker(isPresented: $picking) { photo = $0 }
        .alert(tr("groupNew"), isPresented: Binding(get: { failed != nil }, set: { if !$0 { finish() } })) {
            Button(tr("commonDone")) { finish() }
        } message: {
            Text(tr("groupInviteFailed", ["list": failed ?? ""]))
        }
        .sensoryFeedback(.success, trigger: success)
    }

    private func create() async {
        busy = true
        defer { busy = false }
        error = nil
        do {
            let g = try await core.groupCreate(name: name.trimmingCharacters(in: .whitespacesAndNewlines))
            madeID = g.groupId
            var notInvited: [String] = []
            for c in picked {
                do { _ = try await core.groupInvite(g.groupId, contact: c.linkId) } catch {
                    notInvited.append("\(c.displayName): \(groupErrorText(error))")
                }
            }
            if let photo, let path = GroupPhotoFile.write(photo) {
                _ = try? await core.groupPhoto(g.groupId, path: path)
                GroupPhotoFile.remove(path)
            }
            success += 1
            if notInvited.isEmpty { finish() } else { failed = notInvited.joined(separator: "\n") }
        } catch {
            self.error = groupErrorText(error)
        }
    }

    private func finish() {
        failed = nil
        if let madeID { created(madeID) }
    }
}

/// The picked photo as the core takes it: a 512 × 512 JPEG of the middle square in the app's temporary folder, read
/// by the core (in process) and removed after.
enum GroupPhotoFile {
    static func write(_ image: UIImage) -> String? {
        let side = min(image.size.width, image.size.height)
        guard side > 0 else { return nil }
        let crop = CGRect(x: (image.size.width - side) / 2, y: (image.size.height - side) / 2, width: side, height: side)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let out = UIGraphicsImageRenderer(size: CGSize(width: 512, height: 512), format: format).image { _ in
            image.draw(in: CGRect(x: -crop.minX * 512 / side, y: -crop.minY * 512 / side,
                                  width: image.size.width * 512 / side, height: image.size.height * 512 / side))
        }
        guard let data = out.jpegData(compressionQuality: 0.9) else { return nil }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("group-photo-\(UUID().uuidString).jpg")
        do {
            try data.write(to: url, options: .completeFileProtection)
            return url.path
        } catch {
            return nil
        }
    }

    static func remove(_ path: String) { try? FileManager.default.removeItem(atPath: path) }
}
