// SPDX-License-Identifier: AGPL-3.0-only
// The first launch's last step (D-170, lib/ui/phone/profile_setup.dart): one profile page, already filled in, so Done
// works at once. A random drawn animal of the app's set, a name (the animal's, in the app's language) and an @name made
// of the animal and four digits; the person changes only what they want. A tap on the picture opens the picture picker
// (a drawn animal, or a photo cropped in a circle); the name and the @name follow a new animal until the person typed in
// them. Done sets the picture (`picture_set`, which contacts see), keeps the name (`profile_name_set`, and this phone's
// settings, as Settings → Profile does) and claims the @name (`username_set`). A refusal of the directory (taken, held,
// malformed) stays on the page under the field; anything else (no network) does not stop the first launch: Settings →
// Username claims it later. The page shows once, right after a new node's PIN (`.firstRunProfile`).

import SwiftUI
import UIKit

struct ProfileSetupView: View {
    /// The page is done: the app goes on.
    var onDone: () -> Void

    @Environment(\.core) private var core
    @State private var model = SettingsModel()
    @State private var drawn: String?
    @State private var photo: UIImage?
    @State private var name = ""
    @State private var username = ""
    @State private var nameTyped = false
    @State private var usernameTyped = false
    @State private var refusal: String?
    @State private var busy = false
    @State private var picking = false
    @State private var prefilled = false
    @State private var success = 0

    private var problem: (key: String, args: [String: Int])? {
        username.isEmpty ? nil : UsernameRules.problem(username)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(spacing: 10) {
                        Button { picking = true } label: {
                            picture
                                .overlay(alignment: .bottomTrailing) {
                                    Image(systemName: "pencil.circle.fill")
                                        .font(.title)
                                        .symbolRenderingMode(.palette)
                                        .foregroundStyle(.white, .tint)
                                        .accessibilityHidden(true)
                                }
                        }
                        .buttonStyle(.plain)
                        .disabled(busy)
                        .accessibilityLabel(tr("pictureChange"))
                        .accessibilityValue(drawn.map { ProfileSetupView.animalName($0) } ?? (photo == nil ? "" : tr("pictureCurrentPhoto")))
                        .accessibilityIdentifier("profile-setup-picture")
                    }
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                }

                Section {
                    TextField(tr("profileNameLabel"), text: Binding(get: { name }, set: {
                        name = $0
                        nameTyped = true
                    }))
                    .textContentType(.name)
                    .textInputAutocapitalization(.words)
                    .submitLabel(.next)
                    .accessibilityIdentifier("profile-setup-name")
                } footer: {
                    Text(tr("profileNameHint"))
                }

                Section {
                    HStack(spacing: 2) {
                        Text("@").foregroundStyle(.secondary).accessibilityHidden(true)
                        TextField(tr("usernameHint"), text: Binding(get: { username }, set: {
                            username = UsernameRules.typed($0).lowercased()
                            usernameTyped = true
                            refusal = nil
                        }))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.asciiCapable)
                        .textContentType(.username)
                        .submitLabel(.done)
                        .onSubmit(done)
                        .accessibilityLabel(tr("profileUsernameLabel"))
                        .accessibilityIdentifier("profile-setup-username")
                    }
                } header: {
                    Text(tr("profileUsernameLabel"))
                } footer: {
                    Group {
                        if let refusal {
                            Text(refusal).foregroundStyle(.red)
                        } else if let p = problem {
                            Text(tr(p.key, p.args.mapValues { $0 as CustomStringConvertible })).foregroundStyle(.red)
                        } else {
                            Text(tr("usernameRules"))
                        }
                    }
                    .accessibilityIdentifier("profile-setup-username-note")
                }

                Section {
                    Text(tr("profileSetupLater"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .multilineTextAlignment(.center)
                        .listRowBackground(Color.clear)
                        .accessibilityIdentifier("profile-setup-later")
                }
            }
            .navigationTitle(tr("profileSetupTitle"))
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    if busy {
                        ProgressView()
                    } else {
                        Button(tr("commonDone"), role: .confirm, action: done)
                            .disabled(problem != nil)
                            .accessibilityIdentifier("profile-setup-done")
                    }
                }
            }
            .sheet(isPresented: $picking) {
                PicturePicker(current: drawn, hasPicture: false) { choice in
                    switch choice {
                    case .drawn(let animal):
                        photo = nil
                        follow(animal)
                    case .photo(let image):
                        photo = image
                        drawn = nil
                    case .remove:
                        break
                    }
                }
            }
            .sensoryFeedback(.success, trigger: success)
        }
        .interactiveDismissDisabled()
        .onAppear(perform: prefill)
    }

    @ViewBuilder private var picture: some View {
        if let photo {
            Image(uiImage: photo).resizable().scaledToFill()
                .frame(width: 120, height: 120).clipShape(Circle())
        } else if let drawn {
            Avatar(picture: Picture(drawn: drawn, initials: ""), size: 120)
        } else {
            Circle().fill(Color(.secondarySystemFill)).frame(width: 120, height: 120)
        }
    }

    private func prefill() {
        guard !prefilled else { return }
        prefilled = true
        if let pick = ProfileSetupView.randomAnimal() { follow(pick) }
    }

    /// A new animal: the name and the @name follow it until the person typed in them.
    private func follow(_ animal: String) {
        drawn = animal
        if !nameTyped { name = ProfileSetupView.animalName(animal) }
        if !usernameTyped {
            username = ProfileSetupView.suggestUsername(animal)
            refusal = nil
        }
    }

    private func done() {
        guard problem == nil, !busy else { return }
        busy = true
        refusal = nil
        Task {
            defer { busy = false }
            if let photo {
                await model.choose(photo: photo, core: core)
            } else if let drawn {
                await model.choose(animal: drawn, core: core)
            }
            // The picture can be set again in Settings; the first launch does not stop for it
            model.failure = nil
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                // Where Settings keeps the name (SettingsModel), and the core announces it to contacts
                UserDefaults.standard.set(trimmed, forKey: "profileName")
                try? await core.profileNameSet(trimmed)
            }
            if let canon = UsernameRules.normalized(username) {
                do {
                    _ = try await core.usernameSet(canon)
                } catch let e as CoreError where Self.directoryRefusals.contains(e.code) {
                    refusal = e.settingsText(name: "@" + canon)
                    return
                } catch {
                    // No directory now: Settings → Username claims it later
                }
            }
            FirstRun.profileDone = true
            success += 1
            onDone()
        }
    }

    /// The directory's answers about the @name itself: the person picks another one here.
    static let directoryRefusals: Set<String> = ["name_taken", "name_held", "bad_name"]

    // MARK: The prefilled profile (lib/state/profile.dart)

    /// The drawn animals the app bundles (`set1`), by file name.
    static let animals: [String] = {
        guard let dir = Bundle.main.url(forResource: "set1", withExtension: nil),
              let files = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return [] }
        return files.compactMap { $0.hasSuffix("-512.webp") ? String($0.dropLast("-512.webp".count)) : nil }.sorted()
    }()

    static func randomAnimal<R: RandomNumberGenerator>(using rng: inout R) -> String? {
        animals.randomElement(using: &rng)
    }

    static func randomAnimal() -> String? {
        var rng = SystemRandomNumberGenerator()
        return randomAnimal(using: &rng)
    }

    /// The animal's name in the app's language (`snow-leopard` → "Snow Leopard").
    static func animalName(_ animal: String) -> String {
        tr("pictureAnimal", ["animal": animal.replacingOccurrences(of: "-", with: "_")])
    }

    /// A readable @name made of the animal and four digits: `fox4821`, `snowleopard0375`.
    static func suggestUsername<R: RandomNumberGenerator>(_ animal: String, using rng: inout R) -> String {
        var base = String(animal.lowercased().unicodeScalars.filter { ("a"..."z").contains($0) || ("0"..."9").contains($0) })
        if base.isEmpty || !(base.first.map { $0 >= "a" && $0 <= "z" } ?? false) { base = "friend" + base }
        if base.count > 24 { base = String(base.prefix(24)) }
        return base + String(format: "%04ld", Int.random(in: 0..<10_000, using: &rng))
    }

    static func suggestUsername(_ animal: String) -> String {
        var rng = SystemRandomNumberGenerator()
        return suggestUsername(animal, using: &rng)
    }
}

/// Whether the first launch's profile page was done (kept on this phone, as the Flutter app's setup step).
enum FirstRun {
    static let profileKey = "firstRunProfileDone"

    static var profileDone: Bool {
        get { UserDefaults.standard.bool(forKey: profileKey) }
        set { UserDefaults.standard.set(newValue, forKey: profileKey) }
    }
}

extension View {
    /// The profile page over the app once a new node was made in this launch (its PIN set): the phase went from
    /// `uninitialized` to `unlocked`. A node that was already there never sees it.
    func firstRunProfile(_ phase: CorePhase) -> some View {
        modifier(FirstRunProfile(phase: phase))
    }
}

private struct FirstRunProfile: ViewModifier {
    let phase: CorePhase
    @State private var sawNewNode = false
    @State private var showing = false

    func body(content: Content) -> some View {
        content
            .onChange(of: phase, initial: true) { _, p in
                if p == .uninitialized { sawNewNode = true }
                if p == .unlocked, sawNewNode, !FirstRun.profileDone { showing = true }
            }
            .fullScreenCover(isPresented: $showing) {
                ProfileSetupView { showing = false }
            }
    }
}
