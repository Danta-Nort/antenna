// SPDX-License-Identifier: AGPL-3.0-only
// Links that open the app: `antenna://pair#…` (the app's scheme) and `https://antenna.contact/#…` (the site's handler
// page, a universal link; the fragment is the whole link or just its body, and a short QR code is all upper case,
// PROTOCOL §29.9). Parsing is lib/state/invite_link.dart's, line for line: normalize to a form `join` accepts, tell a
// link apart from garbage; the core checks the signature. An invite never joins by itself: the link opens "Add this
// contact?" (`JoinContactView`) and the person taps Add (as lib/host/links.dart pre-fills Join).
//
// The app shell calls `LinkRouter.shared.handle(url)` from `.onOpenURL` / the scene's user activity and puts
// `.contactLinkSheets()` once on its root view, inside the environment that gives it the core (RootView; never above
// it: the sheets would talk to the environment's default fake core); the same modifier opens the contact page or the
// group's info when a chat's header is tapped (`.chatOpenProfile`).

import Observation
import SwiftUI

/// An invite link to ask about.
struct PendingJoin: Identifiable, Equatable {
    let id = UUID()
    /// Normalized: `x://pair#…`, `antenna://pair#…`.
    let link: String
    /// Read from the other person's screen just now (a scan): verified on this side.
    let scanned: Bool
}

@MainActor
@Observable
final class LinkRouter {
    static let shared = LinkRouter()

    /// The link the app was opened with, waiting for "Add this contact?".
    var pendingJoin: PendingJoin?

    /// Takes an incoming URL; `false` when it is not an invite link (the caller may route it elsewhere).
    @discardableResult
    func handle(_ url: URL) -> Bool {
        handle(text: url.absoluteString)
    }

    /// Takes a link as text (a paste, a scan, a launch argument).
    @discardableResult
    func handle(text: String, scanned: Bool = false) -> Bool {
        guard let link = Self.normalize(text) else { return false }
        pendingJoin = PendingJoin(link: link, scanned: scanned)
        return true
    }

    // MARK: Parsing (lib/state/invite_link.dart)

    static let invitePrefix = "x://pair#"
    static let inviteSchemePrefix = "antenna://pair#"
    static let verifyPrefix = "antenna://verify#"
    private static let siteHosts: Set<String> = ["antenna.contact", "www.antenna.contact"]

    /// The link body: `<E_A>.<s>.<relay>[.<direct>]`, base32/base64url parts separated by dots, no whitespace.
    /// `^[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}(\.[A-Za-z0-9_\-%:/.]+)*$`
    static func isBody(_ s: String) -> Bool {
        func word(_ c: Character) -> Bool { c.isASCII && (c.isLetter || c.isNumber || c == "_" || c == "-") }
        var rest = Substring(s)
        for _ in 0..<2 {
            let token = rest.prefix(while: word)
            guard token.count >= 8 else { return false }
            rest = rest.dropFirst(token.count)
            if token.startIndex == s.startIndex {
                guard rest.first == "." else { return false }
                rest = rest.dropFirst()
            }
        }
        if rest.isEmpty { return true }
        return rest.first == "." && rest.count >= 2 && rest.allSatisfy { word($0) || "%:/.".contains($0) }
    }

    /// Normalize a link to the form `join` accepts; `nil` when it is not an invite link.
    static func normalize(_ raw: String) -> String? {
        var s = raw.components(separatedBy: .whitespacesAndNewlines).joined()
        if s.isEmpty { return nil }
        // https://antenna.contact/#… (also without a scheme, with www, a trailing "/" or a query), any case
        if let site = siteFragment(s) {
            let body = site.removingPercentEncoding ?? site
            if isBody(body) { return invitePrefix + body }
            s = body
        }
        for p in [invitePrefix, inviteSchemePrefix] where s.lowercased().hasPrefix(p) {
            let body = String(s.dropFirst(p.count))
            return isBody(body) ? p + body : nil
        }
        return nil
    }

    /// `^(?:https?://)?([^/#?]+)/?(?:\?[^#]*)?#(.+)$` with a host of the site: the fragment.
    private static func siteFragment(_ s: String) -> String? {
        var rest = Substring(s)
        for scheme in ["https://", "http://"] where rest.lowercased().hasPrefix(scheme) {
            rest = rest.dropFirst(scheme.count)
            break
        }
        guard let hostEnd = rest.firstIndex(where: { $0 == "/" || $0 == "#" || $0 == "?" }) else { return nil }
        let host = rest[..<hostEnd].lowercased()
        guard siteHosts.contains(host) else { return nil }
        var after = rest[hostEnd...]
        if after.hasPrefix("/") { after = after.dropFirst() }
        if after.hasPrefix("?") {
            guard let hash = after.firstIndex(of: "#") else { return nil }
            after = after[hash...]
        }
        guard after.hasPrefix("#") else { return nil }
        let fragment = after.dropFirst()
        return fragment.isEmpty ? nil : String(fragment)
    }

    static func looksLikeInvite(_ raw: String) -> Bool { normalize(raw) != nil }

    /// A security code's QR (`antenna://verify#…`): scanned outside the verify screen, it is not an invite.
    static func looksLikeVerifyCode(_ raw: String) -> Bool {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix(verifyPrefix)
    }
}

extension View {
    /// "Add this contact?" for a link the app was opened with (`LinkRouter.shared`).
    func contactLinkSheets() -> some View {
        modifier(ContactLinkSheets())
    }
}

private struct ContactLinkSheets: ViewModifier {
    @Bindable private var router = LinkRouter.shared
    @State private var profile: ProfileTarget?

    func body(content: Content) -> some View {
        content
            .sheet(item: $router.pendingJoin) { join in
                JoinContactView(link: join.link, scanned: join.scanned)
            }
            // The chat's header and its card at the top of the history post `.chatOpenProfile` with the conversation:
            // a contact opens its page, a group its info, as a full-height sheet with ✕ (Signal's and Messages')
            .onReceive(NotificationCenter.default.publisher(for: .chatOpenProfile)) { note in
                guard let c = note.object as? Conversation else { return }
                profile = ProfileTarget(id: c.id, group: c.isGroup,
                                        known: ProfileKnown(name: c.name, picture: c.picture))
            }
            .sheet(item: $profile) { p in ProfileSheetHost(target: p) }
    }
}

/// Whose page the profile sheet shows.
struct ProfileTarget: Identifiable, Hashable {
    let id: String
    let group: Bool
    /// What the screen that opened it shows of the person (the card of someone with no link is made of it).
    var known: ProfileKnown?
}

/// The contact page or the group's info in a sheet of its own, with ✕ to close it.
private struct ProfileSheetHost: View {
    let target: ProfileTarget
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if target.group {
                    GroupInfoView(groupID: target.id)
                } else {
                    ContactPage(contactID: target.id, known: target.known, onDeleted: { dismiss() })
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .cancel) { dismiss() }
                        .accessibilityIdentifier("profile-close")
                }
            }
        }
        .presentationDragIndicator(.visible)
    }
}
