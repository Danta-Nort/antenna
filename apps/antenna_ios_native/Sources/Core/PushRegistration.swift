// SPDX-License-Identifier: AGPL-3.0-only
// Wakes on the iPhone (CONTROL §38, D-163, D-209), as the Flutter app does them (lib/state/push.dart,
// lib/state/mailbox.dart, lib/host/push_host.dart): once the node is unlocked with an owner session, the mailbox goes on
// by default once (D-162, with the PIN just typed), and with the mailbox on the app asks iOS for the device token
// (AntennaPushCore, the Flutter Runner's own code) and hands it to the core with `push_register {platform, token, app,
// voip?}`; the verification push's code goes to the core with `push_code`. A new device token or a new PushKit VoIP token
// (calls' NativeCallKitHost) registers again; the core asks the gateway for nothing when nothing changed. A push or a
// tap asks the core to read its mailboxes at once; a tap also opens the chat it is about (NotificationOpen).
// The real push needs a device (APNs gives a simulator no token).

import Foundation
import Observation
import UserNotifications

enum PushAPI {
    /// The server a phone's mailbox uses by default (lib/state/mailbox.dart `defaultMailboxServer`).
    static let defaultMailboxServer = "https://sync.antennachat.com/"

    /// `push_register`'s fields, as PushRegisterRequest.fields in lib/protocol/src/requests_mailbox.dart: `voip` only
    /// when there is one and only for APNs (a core before it refuses the unknown field).
    static func registerArgs(platform: String, token: String, app: String, voip: String?) -> [String: CoreValue] {
        var args: [String: CoreValue] = ["platform": .string(platform), "token": .string(token), "app": .string(app)]
        if let voip, !voip.isEmpty, platform.hasPrefix("apns") { args["voip"] = .string(voip) }
        return args
    }

    /// The phone's default (`setMailbox(enabled: true)` with no servers set yet): `mailbox_set {enabled, servers,
    /// password}`; `password` is the PIN just typed, or `""` with an owner proof after a Face ID unlock.
    static func mailboxDefaultArgs(password: String) -> [String: CoreValue] {
        ["enabled": true, "servers": [.string(defaultMailboxServer)], "password": .string(password)]
    }

    /// `mailbox_status` / `mailbox_set` / `push_register` / `push_code` answer the mailbox's state (`MailboxReply`).
    struct Mailbox: Decodable, Sendable {
        var enabled: Bool
        var servers: [String]?
        var trusted: [String]?
        var push: CoreValue?

        /// Never set by anyone: the phone's default may turn it on (`MailboxReply.neverSet`).
        var neverSet: Bool { !enabled && (servers ?? []).isEmpty && (trusted ?? []).isEmpty }
    }
}

@MainActor
@Observable
final class PushRegistration {
    static let shared = PushRegistration()

    /// The device token event (`AntennaPushCore.tokenEvent`), once iOS gave one.
    private(set) var token: [String: String]?
    private(set) var mailbox: PushAPI.Mailbox?
    /// The phone's default waits for one owner touch: the node was opened with Face ID, so the app has no PIN to
    /// confirm `mailbox_set` with (lib/state/mailbox.dart `mailboxDefaultPending`). The chat list asks once.
    private(set) var mailboxDefaultPending = false
    @ObservationIgnored private var voip = ""
    @ObservationIgnored private var pendingCode: String?
    @ObservationIgnored private var asked = false
    @ObservationIgnored private var defaultTried = false
    @ObservationIgnored private var observer: NSObjectProtocol?
    @ObservationIgnored weak var host: CoreHost?

    private var core: EmbeddedCore { host?.core ?? .shared }
    private var ready: Bool { host?.phase == .unlocked }

    /// Listens for the PushKit token (calls). Called once, at the app's start.
    func attach(_ host: CoreHost) {
        self.host = host
        let current: String = NativeCallKitHost.shared.voipToken
        voip = current
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: NativeCallKitHost.voipTokenChanged, object: nil, queue: .main
        ) { note in
            let hex = note.object as? String ?? ""
            MainActor.assumeIsolated {
                guard hex != PushRegistration.shared.voip else { return }
                PushRegistration.shared.voip = hex
                Task { await PushRegistration.shared.register() }
            }
        }
    }

    /// Right after an unlock (`_phoneAfterUnlock`): the mailbox's default with the PIN just typed, then the wakes.
    func afterUnlock(secret: String?) async {
        await refreshMailbox()
        if let m = mailbox, m.neverSet, !defaultTried {
            if let secret {
                defaultTried = true
                do {
                    mailbox = try await core.call("mailbox_set", PushAPI.mailboxDefaultArgs(password: secret),
                                                  as: PushAPI.Mailbox.self)
                } catch {
                    defaultTried = false
                }
            } else {
                // Opened with Face ID: no PIN is kept to send; one touch confirms it (turnOnMailboxDefault)
                mailboxDefaultPending = true
            }
        }
        await start()
    }

    func refreshMailbox() async {
        if let m = try? await core.call("mailbox_status", [:], as: PushAPI.Mailbox.self) { mailbox = m }
    }

    /// The phone's default with one Face ID touch (`ownerOp` with a proof): `mailbox_set {…, password: ""}` signed by
    /// the owner key over a fresh challenge (CONTROL §22.2).
    func turnOnMailboxDefault(reason: String) async -> Error? {
        guard let host, let rec = host.ownerKey else { return FaceIDError(code: "unavailable", message: "Face ID is off") }
        do {
            let ch = try await core.call("owner_challenge", [:])
            guard let nonce = ch["nonce"]?.string else { throw CoreError(code: "internal", message: "no nonce") }
            let req = requestText("mailbox_set", PushAPI.mailboxDefaultArgs(password: ""))
            let sig = try await FaceIDKeys.sign(host.touchIdDir, nonce: nonce, request: req, reason: reason)
            let ok = try await core.call(
                requestText: req, cmd: "mailbox_set",
                proof: ["key_id": .string(rec.keyId), "nonce": .string(nonce), "sig": .string(sig)])
            mailbox = try JSONDecoder.core.decode(PushAPI.Mailbox.self, from: JSONEncoder().encode(ok))
            mailboxDefaultPending = false
            defaultTried = true
            await start()
            return nil
        } catch {
            return error
        }
    }

    /// With the mailbox on: the token, asked once per run (iOS answers with the same token unless it changed).
    func start() async {
        guard ready, mailbox?.enabled ?? false else { return }
        if token != nil {
            await register()
            return
        }
        guard !asked else { return }
        asked = true
        AntennaPushCore.requestToken { _ in }
    }

    /// The device token from the app delegate.
    func tokenArrived(_ data: Data) {
        token = AntennaPushCore.tokenEvent(data)
        Task { await register() }
    }

    func register() async {
        guard let t = token, let platform = t["platform"], let hex = t["token"], let app = t["app"], ready,
              mailbox?.enabled ?? false
        else { return }
        do {
            mailbox = try await core.call(
                "push_register", PushAPI.registerArgs(platform: platform, token: hex, app: app, voip: voip),
                as: PushAPI.Mailbox.self)
        } catch {
            NSLog("antenna: push_register: %@", (error as? CoreError)?.code ?? "failed")
            return
        }
        await sendCode()
    }

    private func sendCode() async {
        guard let code = pendingCode, ready, mailbox?.push != nil else { return }
        if let m = try? await core.call("push_code", ["code": .string(code)], as: PushAPI.Mailbox.self) {
            mailbox = m
            pendingCode = nil
        }
    }

    /// A push the app was handed, or a tap (`thread`): the code goes to the core; anything else reads the mailboxes
    /// at once, and a tap opens its chat. Returns whether it was the verification push.
    @discardableResult
    func received(_ userInfo: [AnyHashable: Any], thread: String? = nil) -> Bool {
        let event = AntennaPushCore.receivedEvent(userInfo, thread: thread)
        if event["kind"] == "code" {
            pendingCode = event["code"]
            Task { await sendCode() }
            return true
        }
        if let t = event["thread"] { NotificationOpen.shared.pendingThread = t }
        Task { if ready, mailbox?.enabled ?? false { await host?.fetchMailboxes() } }
        return false
    }

    /// The app's lock: the next unlock asks the core again.
    func reset() {
        mailbox = nil
        mailboxDefaultPending = false
    }
}
