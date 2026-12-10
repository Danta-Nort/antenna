// SPDX-License-Identifier: AGPL-3.0-only
// What the Settings screens know about the owner, read from the core and kept in step with it. The name is the app's
// own (the core only announces it: `profile_name_set`), kept in UserDefaults like the Flutter app's profile store.

import SwiftUI
import UIKit

@MainActor @Observable
final class SettingsModel {
    var name: String = UserDefaults.standard.string(forKey: "profileName") ?? ""
    var username: UsernameInfo?
    var drawn: String?
    var photoID: String?
    var photo: UIImage?
    var readReceipts: Bool?
    var mailbox: MailboxInfo?
    var folders: FoldersInfo?
    /// The last refusal worth saying, shown by the screen that asked.
    var failure: String?
    var loaded = false

    /// Initials for a picture-less owner.
    var initials: String {
        let t = name.trimmingCharacters(in: .whitespaces)
        return t.isEmpty ? "?" : String(t.prefix(1)).uppercased()
    }

    /// `@name` or empty.
    var atName: String { username?.name.map { "@\($0)" } ?? "" }

    var picture: Picture { Picture(drawn: drawn, initials: initials) }

    func load(_ core: any CoreCalling) async {
        if let u = try? await core.usernameGet() { username = u }
        if let p = try? await core.profilePictures() { await apply(p, core) }
        if let r = try? await core.readReceipts() { readReceipts = r.enabled }
        if let m = try? await core.mailboxStatus() { mailbox = m }
        if let f = try? await core.folders() { folders = f }
        loaded = true
    }

    private func apply(_ reply: PicturesReply, _ core: any CoreCalling) async {
        let mine = reply.mine
        // `set1/fox` -> the animal's file name
        drawn = mine?.drawn.map { String($0.split(separator: "/").last ?? "") }
        if let id = mine?.photo {
            if id != photoID, let r = try? await core.ownPicturePhoto(id: id),
               let data = Data(base64Encoded: r.dataBase64) {
                photo = UIImage(data: data)
            }
            photoID = id
        } else {
            photoID = nil
            photo = nil
        }
    }

    // MARK: Profile

    /// Keeps the name here and tells the core; the `@name` goes only when it changed. A refusal is thrown as text.
    func saveProfile(name newName: String, username newUsername: String, core: any CoreCalling) async throws {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed != name {
            name = trimmed
            UserDefaults.standard.set(trimmed, forKey: "profileName")
            try? await core.profileNameSet(trimmed)
        }
        let want = UsernameRules.typed(newUsername)
        if !want.isEmpty, want.lowercased() != (username?.name ?? "").lowercased() {
            do { username = try await core.usernameSet(want) } catch let e as CoreError { throw SettingsFailure(text: e.settingsText(name: "@" + want)) }
        }
    }

    // MARK: Username

    func claim(_ typed: String, core: any CoreCalling) async {
        guard let canon = UsernameRules.normalized(typed) else { return }
        do { username = try await core.usernameSet(canon); failure = nil } catch let e as CoreError {
            failure = e.settingsText(name: "@" + canon)
        } catch { failure = tr("commonFailed") }
    }

    func hide(core: any CoreCalling) async {
        do { username = try await core.usernameHide(); failure = nil } catch { failure = (error as? CoreError)?.settingsText() ?? tr("commonFailed") }
    }

    func show(core: any CoreCalling) async {
        // Showing it again is setting the same name
        guard let n = username?.name else { return }
        await claim(n, core: core)
    }

    func remove(core: any CoreCalling) async {
        do { username = try await core.usernameRemove(); failure = nil } catch { failure = (error as? CoreError)?.settingsText() ?? tr("commonFailed") }
    }

    func shareProfile(_ on: Bool, core: any CoreCalling) async {
        if let u = try? await core.usernameProfile(shared: on) { username = u }
    }

    // MARK: Picture

    func choose(animal: String, core: any CoreCalling) async {
        do { await applyPictures(try await core.pictureSet(drawn: "set1/\(animal)"), core); failure = nil }
        catch { failure = (error as? CoreError)?.settingsText() ?? tr("pictureErrBad") }
    }

    func choose(photo image: UIImage, core: any CoreCalling) async {
        guard let data = image.jpegData(compressionQuality: 0.9) else { failure = tr("pictureErrOpen"); return }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("profile-photo-\(UUID().uuidString).jpg")
        do {
            try data.write(to: url)
            defer { try? FileManager.default.removeItem(at: url) }
            await applyPictures(try await core.pictureSet(photoPath: url.path), core)
            failure = nil
        } catch let e as CoreError {
            failure = e.code == "picture_refused" ? tr("pictureErrRefused") : e.settingsText()
        } catch { failure = tr("pictureErrStage") }
    }

    func removePicture(core: any CoreCalling) async {
        if let r = try? await core.pictureRemove() { await applyPictures(r, core) }
    }

    private func applyPictures(_ r: PicturesReply, _ core: any CoreCalling) async { await apply(r, core) }

    // MARK: Switches

    func setReadReceipts(_ on: Bool, core: any CoreCalling) async {
        let before = readReceipts
        readReceipts = on
        do { readReceipts = try await core.readReceiptsSet(on).enabled; failure = nil } catch {
            readReceipts = before
            failure = tr("groupActionFailed", ["reason": (error as? CoreError)?.message ?? tr("commonFailed")])
        }
    }

    func setMailbox(_ on: Bool, core: any CoreCalling) async {
        let before = mailbox
        do {
            let servers = (mailbox?.servers.isEmpty ?? true) ? [defaultMailboxServer] : nil
            mailbox = try await core.mailboxSet(enabled: on, servers: on ? servers : nil)
            failure = nil
        } catch {
            mailbox = before
            failure = tr("groupActionFailed", ["reason": (error as? CoreError)?.message ?? tr("commonFailed")])
        }
    }

    func setMainFolder(_ id: String?, core: any CoreCalling) async {
        if let f = try? await core.foldersMain(id) { folders = f }
    }
}

struct SettingsFailure: Error, LocalizedError {
    var text: String
    var errorDescription: String? { text }
}
