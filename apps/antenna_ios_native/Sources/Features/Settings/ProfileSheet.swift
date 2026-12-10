// SPDX-License-Identifier: AGPL-3.0-only
// The profile as a real sheet, as Contacts edits a card and Messages edits "Name and Photo": a grabber, the system's
// Cancel (✕) top left and Done (✓) top right, the picture large in the middle with "Change…" under it, the name and the
// @name as grouped rows with the system's own text fields. Done is off until something changed and the @name is well
// formed; a refusal of the directory (taken, held) stays on screen and the sheet stays open.

import SwiftUI

struct ProfileSheet: View {
    var model: SettingsModel
    var focusNameOnAppear = false
    @Environment(\.core) private var core
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var username = ""
    @State private var loaded = false
    @State private var busy = false
    @State private var refusal: String?
    @State private var showPicker = false
    @FocusState private var field: Field?

    enum Field { case name, username }

    private var problem: (key: String, args: [String: Int])? {
        username.isEmpty ? nil : UsernameRules.problem(username)
    }

    private var changed: Bool {
        name.trimmingCharacters(in: .whitespaces) != model.name
            || (!username.isEmpty && username.lowercased() != (model.username?.name ?? ""))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(spacing: 10) {
                        OwnerAvatar(model: model, size: 116)
                        Button(tr("pictureChange")) { showPicker = true }
                            .font(.subheadline.weight(.semibold))
                            .buttonStyle(.bordered)
                            .buttonBorderShape(.capsule)
                            .accessibilityIdentifier("profile-picture-change")
                    }
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                }

                Section {
                    TextField(tr("profileNameLabel"), text: $name)
                        .textContentType(.name)
                        .submitLabel(.next)
                        .focused($field, equals: .name)
                        .onSubmit { field = .username }
                        .accessibilityIdentifier("profile-name")
                } footer: {
                    Text(tr("profileNameHint"))
                }

                Section {
                    HStack(spacing: 2) {
                        Text("@").foregroundStyle(.secondary)
                        TextField(tr("usernameHint"), text: $username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .textContentType(.username)
                            .submitLabel(.done)
                            .focused($field, equals: .username)
                            .accessibilityIdentifier("profile-username")
                    }
                } header: {
                    Text(tr("profileUsernameLabel"))
                } footer: {
                    if let refusal {
                        Text(refusal).foregroundStyle(.red)
                    } else if let p = problem {
                        Text(tr(p.key, p.args.mapValues { $0 as CustomStringConvertible })).foregroundStyle(.red)
                    } else {
                        Text(tr("usernameRules"))
                    }
                }
            }
            .navigationTitle(tr("settingsSectionProfile"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .cancel) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(role: .confirm) { save() }
                        .disabled(!changed || problem != nil || busy)
                        .accessibilityIdentifier("profile-save")
                }
            }
        }
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(changed)
        .sheet(isPresented: $showPicker) {
            PicturePicker(current: model.drawn, hasPicture: model.drawn != nil || model.photo != nil) { choice in
                Task {
                    switch choice {
                    case .drawn(let a): await model.choose(animal: a, core: core)
                    case .photo(let p): await model.choose(photo: p, core: core)
                    case .remove: await model.removePicture(core: core)
                    }
                }
            }
        }
        .onAppear {
            guard !loaded else { return }
            loaded = true
            name = model.name
            username = model.username?.name ?? ""
        }
        .task {
            guard focusNameOnAppear else { return }
            try? await Task.sleep(for: .milliseconds(700))
            field = .name
        }
    }

    private func save() {
        busy = true
        refusal = nil
        Task {
            defer { busy = false }
            do {
                try await model.saveProfile(name: name, username: username, core: core)
                dismiss()
            } catch let e as SettingsFailure {
                refusal = e.text
            } catch {
                refusal = tr("commonFailed")
            }
        }
    }
}

/// The owner's picture: the photo if there is one, the drawn animal, or initials.
struct OwnerAvatar: View {
    var model: SettingsModel
    var size: CGFloat

    var body: some View {
        if let photo = model.photo {
            Image(uiImage: photo).resizable().scaledToFill()
                .frame(width: size, height: size).clipShape(Circle()).accessibilityHidden(true)
        } else {
            Avatar(picture: model.picture, size: size)
        }
    }
}
