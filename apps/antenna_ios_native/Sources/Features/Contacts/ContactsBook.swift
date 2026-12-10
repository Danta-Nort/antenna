// SPDX-License-Identifier: AGPL-3.0-only
// The owner's contacts as the contacts and groups screens show them: `contacts` (with the pending ones), `pictures`
// (a drawn picture, or the core's rebuilt photo by its id) and the subscription's `contact`, `contact_state` and
// `contact_accepted` events, which read the list again. One book per screen that needs it; the core is the truth.

import Observation
import SwiftUI
import UIKit

@MainActor
@Observable
final class ContactsBook {
    private(set) var contacts: [PeerContact] = []
    private(set) var pending: [PeerPending] = []
    private(set) var loaded = false
    private(set) var error: String?
    /// The drawn picture id by link ID (`set1/fox`).
    private var drawn: [String: String] = [:]
    /// The rebuilt photo's id by link ID, and the photos fetched so far.
    private var photoIds: [String: String] = [:]
    private var photos: [String: UIImage] = [:]

    func contact(_ id: String) -> PeerContact? {
        // A link ID, a unique prefix of one (as the core takes it), or the label
        contacts.first { $0.linkId == id } ?? contacts.first { $0.label == id }
            ?? (id.count >= 2 ? contacts.first { $0.linkId.hasPrefix(id) } : nil)
    }

    /// Contacts a person can talk to now, by name.
    var active: [PeerContact] {
        contacts.filter(\.isActive).sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    func picture(_ c: PeerContact) -> Picture {
        .contactsPicture(drawn: drawn[c.linkId], name: c.shownName ?? c.label)
    }

    func photo(_ linkId: String) -> UIImage? { photoIds[linkId].flatMap { photos[$0] } }

    func load(_ core: any CoreCalling) async {
        do {
            let r = try await core.contactsList()
            contacts = r.contacts
            pending = r.pending ?? []
            error = nil
        } catch {
            self.error = contactsErrorText(error)
        }
        loaded = true
        guard let pics = try? await core.picturesList() else { return }
        for p in pics.pictures where p.agent == nil {
            guard let link = p.linkId else { continue }
            if let d = p.drawn { drawn[link] = d }
            if let ph = p.photo { photoIds[link] = ph }
        }
        for (_, id) in photoIds where photos[id] == nil {
            if let r = try? await core.picturePhoto(id: id), let data = Data(base64Encoded: r.dataBase64),
               let image = UIImage(data: data)
            {
                photos[id] = image
            }
        }
    }

    /// One contact as the core answered it (`closeness_set`, `verify_mark`).
    func replace(_ c: PeerContact) {
        if let i = contacts.firstIndex(where: { $0.linkId == c.linkId }) { contacts[i] = c } else { contacts.append(c) }
    }

    func remove(_ linkId: String) { contacts.removeAll { $0.linkId == linkId } }

    /// Read the list again whenever the core says a contact changed.
    func follow(_ core: any CoreCalling) async {
        for await line in core.events() {
            switch line.kind {
            case "contact", "contact_state", "contact_accepted", "lagged": await load(core)
            default: break
            }
        }
    }
}

/// A person's picture: the core's rebuilt photo when there is one, else the drawn animal or initials.
struct ContactPicture: View {
    let picture: Picture
    var photo: UIImage?
    var size: CGFloat = 52

    var body: some View {
        if let photo {
            Image(uiImage: photo).resizable().scaledToFill()
                .frame(width: size, height: size)
                .clipShape(Circle())
                .accessibilityHidden(true)
        } else {
            Avatar(picture: picture, size: size)
        }
    }
}

/// The verified mark: a green seal when the keys were compared or scanned in person, a quiet line when not.
struct ContactVerifiedMark: View {
    let verified: Bool
    var scanned = false

    var body: some View {
        Label(verified ? (scanned ? tr("verifyScannedInPerson") : tr("verifyVerified")) : tr("verifyNotVerified"),
              systemImage: verified ? "checkmark.seal.fill" : "seal")
            .font(.subheadline)
            .foregroundStyle(verified ? Color.green : Color.secondary)
            .accessibilityElement(children: .combine)
            .accessibilityHint(verified ? tr("verifyVerifiedTooltip") : tr("verifyNotVerifiedTooltip"))
    }
}
