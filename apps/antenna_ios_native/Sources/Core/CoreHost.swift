// SPDX-License-Identifier: AGPL-3.0-only
// The core's life in the app (D-152, D-164, D-170, D-237), as the Flutter app lives it (lib/phone/main_phone.dart,
// lib/state/app_model.dart, lib/state/park.dart, lib/state/touch_id.dart):
//
// - Start: the folders and keys of AntennaPaths.swift (the Flutter Runner's own code: the same app group folder, the
//   same keychain items, so the upgrade keeps everything), then the node on `core` and `links`, relay `n0`. It starts
//   locked.
// - The gate: a new node with a PIN (`init {password: "", pin}`), unlock with the PIN or a password
//   (`unlock {password}`), or with Face ID (the unlock slot's key from the Secure Enclave, `unlock {key_id, slot_key}`);
//   then the owner session held on its own connection (`login {hold: true}`, with the PIN or with a Face ID proof from
//   the same look). Its token goes into every connection; the subscription feeds `events()`.
// - Park and resume: the app leaves the front, the subscription ends and the core parks under a background task
//   (`antenna_mobile_park_within`, what is left of the background time less a margin); back in the front the PIN's
//   secret and the unlock key go to the core again and it resumes (`antenna_mobile_resume`). Requests made meanwhile
//   wait in EmbeddedCore's gate. A background task that expires releases the core's files first (T-14).

import Foundation
import Observation
import UIKit

enum CorePhase: Equatable {
    case starting
    case failed(String)
    /// No node yet: create one with a PIN.
    case uninitialized
    /// The node is locked: the PIN, the password or Face ID opens it.
    case locked
    /// The node is open but this app holds no owner session: the PIN or Face ID signs in.
    case loginRequired
    case unlocked
}

/// `pin_status` (CONTROL §39).
struct PinStatus: Decodable, Equatable, Sendable {
    var available: Bool
    var pin: Bool
    var password: Bool
    var failures: Int?
    var retryAfterMs: Int64?
}

@MainActor
@Observable
final class CoreHost {
    let core: EmbeddedCore
    private(set) var phase: CorePhase = .starting
    private(set) var pin: PinStatus?
    private(set) var faceIDStatus = FaceIDStatus()
    private(set) var ownerKey: OwnerKeyRecord?
    private(set) var biometry = "none"
    private(set) var busy = false
    /// The node is parked (the app is in the background): its `locked` answers are not the owner's lock.
    private(set) var parked = false
    private(set) var paths: [String: String] = [:]
    /// "Sign in with Face ID" (D-235): on by default; off, the app opens with no prompt.
    private(set) var signInWithFaceID = true
    /// It can be turned off here: Face ID on, with its unlock slot sealed.
    private(set) var canTurnOffSignIn = false

    @ObservationIgnored private var session: CoreDialog?
    @ObservationIgnored private var sessionGen = 0
    @ObservationIgnored private var subscription: CoreDialog?
    @ObservationIgnored private var subscriptionGen = 0
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var guardTask: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private var parking: Task<Void, Never>?
    @ObservationIgnored private var released = false
    @ObservationIgnored private let network = NetworkWatch()
    #if DEBUG
    /// UI tests: the gate over a scripted core in place of the embedded one (GateFake.swift); nothing starts.
    @ObservationIgnored var fake: GateFake?
    #endif

    /// The app's host of the real core (one core per process).
    static let shared = CoreHost()

    /// Starts the shared host's core at once (the app's init), before any view asks for it.
    static func startShared() {
        PushRegistration.shared.attach(shared)
        shared.bootNow()
        Task { await shared.start() }
    }

    init(core: EmbeddedCore = .shared) {
        self.core = core
    }

    var touchIdDir: String { FaceIDKeys.folder(root: paths["touchid"] ?? "") }

    /// Face ID is on here: a record of the enrolled key and its blobs.
    var faceIDOn: Bool { ownerKey != nil && faceIDStatus.enrolled && !faceIDStatus.domainChanged }
    /// "Unlock with Face ID" works now.
    var faceIDUnlockReady: Bool { faceIDOn && faceIDStatus.available && (ownerKey?.unlock ?? false) && faceIDStatus.hpke }

    // MARK: Start

    func start() async {
        // One start at a time: the app's init starts it, the first screen's task joins that start
        if let running = starting { return await running.value }
        guard phase == .starting || phase.isFailed else { return }
        let task = Task { await startNow() }
        starting = task
        await task.value
        starting = nil
    }

    @ObservationIgnored private var starting: Task<Void, Never>?

    /// The folders, the keys and the core's start, at once on the main thread (a few tens of ms): the app's init calls
    /// it before the first frame, so the core is up while the first screen draws. `false` when it did not start.
    @discardableResult
    func bootNow() -> Bool {
        if booted { return true }
        #if DEBUG
        if let fake { return fakeBoot(fake) }
        #endif
        phase = .starting
        observeLifecycle()
        // "Sign in with Face ID" on (the default): no passcode-only copy of the unlock key may stay (D-235)
        AntennaTouchID.reconcileOpening()
        do {
            StartTiming.mark("host_start")
            #if DEBUG || LIVE_HOOKS
            // The upgrade test (upgrade-m2a.py): what an earlier build left here, before this start makes anything
            // (whether each exists, never a key)
            let folder = AntennaShared.coreFolder()
            NSLog("antenna-upgrade group=%@ device_key=%@ unlock_key=%@ core_folder=%@ keystore=%@ preview=%d",
                  AntennaShared.group ?? "none",
                  AntennaShared.deviceKey(create: false) != nil ? "found" : "none",
                  AntennaShared.unlockKey(create: false) != nil ? "found" : "none",
                  folder?.path ?? "none",
                  folder.map { FileManager.default.fileExists(atPath: $0.appendingPathComponent("keystore.cbor").path) }
                      ?? false ? "found" : "none",
                  AntennaShared.preview())
            #endif
            paths = try AntennaPaths.prepare()
            StartTiming.mark("paths_ready")
            guard let data = paths["core"], let links = paths["links"] else {
                throw CoreError(code: "start_failed", message: "no data folder")
            }
            try core.start(dataDir: data, linksDir: links)
            StartTiming.mark("core_started")
            network.start(self)
            booted = true
            return true
        } catch let e as CoreError {
            phase = .failed(e.message)
        } catch {
            phase = .failed(String(describing: error))
        }
        return false
    }

    @ObservationIgnored private var booted = false

    private func startNow() async {
        guard bootNow() else { return }
        await refresh()
        StartTiming.mark("core_state")
    }

    /// The core's state now: the gate's phase, the PIN's state, Face ID's.
    func refresh() async {
        #if DEBUG
        if let fake { return fakeRefresh(fake) }
        #endif
        do {
            let h: CoreValue
            #if DEBUG || LIVE_HOOKS
            let serial = ProcessInfo.processInfo.arguments.contains("-live-serial-refresh")
            #else
            let serial = false
            #endif
            if serial {
                // The timing run's "before": one after the other, as the first builds did
                h = try await core.hello()
                pin = try? await core.call("pin_status", [:], as: PinStatus.self)
                await refreshFaceID()
            } else {
                // The three side by side: the gate waits for the slowest, not for their sum
                async let pinNow = try? core.call("pin_status", [:], as: PinStatus.self)
                async let faceID: Void = refreshFaceID()
                h = try await core.hello()
                pin = await pinNow
                await faceID
            }
            switch h["state"]?.string {
            case "uninitialized": setPhase(.uninitialized)
            case "unlocked":
                if h["session"]?.string == "held", core.sessionToken != nil { await enterUnlocked() }
                else {
                    // A calls-only session opened the node (CONTROL §50): its token stays for the call's requests
                    if h["session"]?.string != "call" { core.sessionToken = nil }
                    setPhase(.loginRequired)
                }
            default:
                setPhase(.locked)
                await openQuietly()
            }
        } catch let e as CoreError {
            phase = .failed(e.message)
        } catch {
            phase = .failed(String(describing: error))
        }
    }

    /// "Sign in with Face ID" off (D-235): the kept unlock slot's key opens the node with no prompt
    /// (`unlock {key_id, slot_key}`). The owner session still needs the PIN or a Face ID proof (`login {hold}`): the
    /// gate then asks for that alone.
    private func openQuietly() async {
        guard let rec = ownerKey, let key = AntennaTouchID.shared.quietSlotKey() else { return }
        do {
            _ = try await core.call("unlock", [
                "password": "", "key_id": .string(rec.keyId), "slot_key": .string(key.base64EncodedString()),
            ])
            core.sessionToken = nil
            setPhase(.loginRequired)
        } catch {
            // The kept key no longer opens it (the owner key was removed elsewhere): the gate asks as usual
        }
    }

    func refreshFaceID() async {
        #if DEBUG
        if let fake { return fakeFaceID(fake) }
        #endif
        biometry = await FaceIDKeys.biometry()
        guard paths["touchid"] != nil else { return }
        faceIDStatus = await FaceIDKeys.status(touchIdDir)
        ownerKey = FaceIDKeys.readRecord(touchIdDir)
        let opening = AntennaTouchID.shared.openingStatus(URL(fileURLWithPath: touchIdDir, isDirectory: true))
        signInWithFaceID = opening["signInWithFaceID"] ?? true
        canTurnOffSignIn = opening["canTurnOff"] ?? false
    }

    /// "Sign in with Face ID" (D-235): off takes one Face ID look (cancel changes nothing), on takes none.
    func setSignInWithFaceID(_ on: Bool, reason: String) async -> Error? {
        #if DEBUG
        if let fake { fake.signIn = on; fakeFaceID(fake); return nil }
        #endif
        let dir = URL(fileURLWithPath: touchIdDir, isDirectory: true)
        busy = true
        defer { busy = false }
        // Off the main thread: turning it off blocks while the Face ID sheet is up
        let result: Result<Void, Error> = await Task.detached(priority: .userInitiated) {
            do {
                if on { try AntennaTouchID.shared.turnOnSignInWithFaceID(dir) }
                else { try AntennaTouchID.shared.turnOffSignInWithFaceID(dir, reason: reason) }
                return .success(())
            } catch let e as TouchIDError {
                return .failure(FaceIDError(code: e.code, message: e.message))
            } catch {
                return .failure(error)
            }
        }.value
        await refreshFaceID()
        if case .failure(let e) = result { return e }
        return nil
    }

    private func setPhase(_ p: CorePhase) {
        phase = p
        core.setOpen(p == .unlocked && !parked)
    }

    // MARK: The gate

    /// A new node opened by `pin` (4 to 6 digits): the core makes a password it never shows (CONTROL §39).
    func createNode(pin: String) async -> Error? {
        #if DEBUG
        if let fake { fake.create(pin: pin); return fakeOp(fake) {} }
        #endif
        return await keyOp(secret: pin) { [core] in
            _ = try await core.call("init", ["password": "", "pin": .string(pin)])
        } session: { [core] in
            try await core.dialog("login", ["password": .string(pin), "hold": true])
        }
    }

    /// Unlock with the PIN (or a password, on a node made with one), then sign in with it.
    func unlock(secret: String) async -> Error? {
        #if DEBUG
        if let fake { return fakeOp(fake) { try fake.open(secret) } }
        #endif
        let state = phase
        return await keyOp(secret: secret) { [core] in
            if state != .loginRequired { _ = try await core.call("unlock", ["password": .string(secret)]) }
        } session: { [core] in
            try await core.dialog("login", ["password": .string(secret), "hold": true])
        }
    }

    /// One look: the unlock slot's key opens the node, and the same look signs the sign-in (CONTROL §22.3).
    func unlockWithFaceID(reason: String) async -> Error? {
        #if DEBUG
        if let fake { return fakeOp(fake) { try fake.unlockWithFaceID() } }
        #endif
        guard let rec = ownerKey else { return FaceIDError(code: "unavailable", message: "Face ID is off") }
        let dir = touchIdDir
        let state = phase
        let err = await keyOp { [core] in
            guard state != .loginRequired else { return }
            let slot = try await FaceIDKeys.openSlot(dir, reason: reason)
            _ = try await core.call("unlock", ["password": "", "key_id": .string(rec.keyId), "slot_key": .string(slot)])
        } session: { [core] in
            let ch = try await core.call("owner_challenge", [:])
            guard let nonce = ch["nonce"]?.string else { throw CoreError(code: "internal", message: "no nonce") }
            let req = requestText("login", ["password": "", "hold": true])
            let sig = try await FaceIDKeys.sign(dir, nonce: nonce, request: req, reason: reason, reuse: state != .loginRequired)
            return try await core.dialog(
                requestText: req, cmd: "login",
                proof: ["key_id": .string(rec.keyId), "nonce": .string(nonce), "sig": .string(sig)])
        }
        if err != nil { await refresh() }
        return err
    }

    /// `op` changes the keys' state; then `session` opens the held session and the app enters.
    private func keyOp(secret: String? = nil, _ op: @escaping () async throws -> Void,
                       session open: @escaping () async throws -> CoreDialog) async -> Error?
    {
        busy = true
        defer { busy = false }
        do {
            StartTiming.mark("gate_submit")
            try await op()
            StartTiming.mark("keys_open")
            try await holdSession(open)
            StartTiming.mark("session_held")
            // The app first; the PIN's state after (Settings reads it, the first frame does not)
            await enterUnlocked()
            pin = try? await core.call("pin_status", [:], as: PinStatus.self)
            // The phone's mailbox on by default (once, with the PIN just typed) and its wakes (lib/state/push.dart)
            Task { await PushRegistration.shared.afterUnlock(secret: secret) }
            return nil
        } catch {
            pin = try? await core.call("pin_status", [:], as: PinStatus.self)
            return error
        }
    }

    /// The `login {hold}` dialog: its `session` event's token goes into every connection; its end closes the session.
    private func holdSession(_ open: () async throws -> CoreDialog) async throws {
        sessionGen += 1
        let gen = sessionGen
        session?.cancel()
        session = nil
        let d = try await open()
        var token: String?
        for await e in d.events where e["kind"]?.string == "session" {
            token = e["token"]?.string
            break
        }
        guard let token else {
            // The dialog ended without a session: its error says why
            _ = try await d.result()
            throw CoreError(code: "internal", message: "no session event")
        }
        core.sessionToken = token
        session = d
        Task { [weak self] in
            let end: Error? = await { do { _ = try await d.result(); return nil } catch { return error } }()
            await self?.sessionClosed(gen: gen, error: end)
        }
    }

    private func sessionClosed(gen: Int, error: Error?) async {
        guard gen == sessionGen else { return }
        core.sessionToken = nil
        session = nil
        if parked { return }
        if let e = error as? CoreError, e.code == "locked" { setPhase(.locked) }
        else if phase == .unlocked { setPhase(.loginRequired) }
    }

    private func enterUnlocked() async {
        StartTiming.mark("unlocked")
        // The owner's session hears the calls now: a calls-only session ends (the node stays open: the owner opened it)
        closeCallSession()
        setPhase(.unlocked)
        subscribe()
        // Back from a park or a lock: what came meanwhile is read again by every screen (as after `lagged`)
        core.publish(["kind": "lagged", "missed": 0])
    }

    /// Lock: the node closes, the session and the subscription end, the gate shows.
    func lock() async {
        #if DEBUG
        if let fake { fake.lock(); return fakeRefresh(fake) }
        #endif
        sessionGen += 1
        session?.cancel()
        session = nil
        core.sessionToken = nil
        endSubscription()
        _ = try? await core.call("lock", [:])
        PushRegistration.shared.reset()
        // Lock turns "Sign in with Face ID" back on: the next opening asks (D-235)
        if !signInWithFaceID { _ = await setSignInWithFaceID(true, reason: "") }
        setPhase(.locked)
    }

    // MARK: The subscription

    private func subscribe() {
        subscriptionGen += 1
        let gen = subscriptionGen
        subscription?.cancel()
        subscription = nil
        Task { [weak self, core] in
            guard let d = try? await core.dialog("subscribe") else {
                await self?.subscriptionEnded(gen: gen, error: nil)
                return
            }
            self?.setSubscription(d, gen: gen)
            for await e in d.events { core.publish(e) }
            let end: Error? = await { do { _ = try await d.result(); return nil } catch { return error } }()
            await self?.subscriptionEnded(gen: gen, error: end)
        }
    }

    private func setSubscription(_ d: CoreDialog, gen: Int) {
        if gen == subscriptionGen { subscription = d } else { d.cancel() }
    }

    private func subscriptionEnded(gen: Int, error: Error?) async {
        guard gen == subscriptionGen, !parked else { return }
        subscription = nil
        if let e = error as? CoreError, e.code == "locked" {
            setPhase(.locked)
            return
        }
        guard phase == .unlocked else { return }
        // A subscription that fell behind or ended by itself: read the state again and listen again
        core.publish(["kind": "lagged", "missed": 0])
        try? await Task.sleep(for: .seconds(1))
        if phase == .unlocked, gen == subscriptionGen { subscribe() }
    }

    private func endSubscription() {
        subscriptionGen += 1
        subscription?.cancel()
        subscription = nil
    }

    // MARK: Park and resume (park.dart, AntennaPlatform.swift)

    private func observeLifecycle() {
        guard observers.isEmpty else { return }
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { self.park() }
        })
        observers.append(nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                // Before the core resumes: it opens the history with the unlock slot
                AntennaPaths.giveUnlockKey()
                Task { await self.resume() }
            }
        })
        observers.append(nc.addObserver(
            forName: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil, queue: .main
        ) { _ in _ = antenna_mobile_unlock_key(nil, 0) })
        observers.append(nc.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main
        ) { _ in AntennaPaths.giveUnlockKey() })
    }

    /// The app went to the background: the subscription ends, the core parks under a background task.
    func park() {
        guard core.isRunning, !parked, phase != .starting else { return }
        // A call runs, or a VoIP push holds the node for its call: it parks when that ends (park.dart `_parkDeferred`)
        if parkHeld() || callHold != nil {
            parkDeferred = true
            return
        }
        parked = true
        core.parked = true
        core.setOpen(false)
        endSubscription()
        beginGuard()
        let left = UIApplication.shared.backgroundTimeRemaining
        let limitMs: Int64 = left > 600 ? 15_000 : Int64(max(0, min(15, left - 8)) * 1000)
        parking = Task.detached(priority: .userInitiated) {
            _ = antenna_mobile_park_within(limitMs)
            await MainActor.run { self.endGuard() }
        }
    }

    /// The app is in the front again: the core takes its folder back and opens the node with the device slot.
    func resume() async {
        guard parked || released else { return }
        await parking?.value
        parking = nil
        AntennaPin.giveToCore()
        _ = await Task.detached(priority: .userInitiated) { antenna_mobile_resume() }.value
        released = false
        parked = false
        core.parked = false
        await refresh()
        // Back in the front: the mailboxes are read at once (lib/state/push.dart `fetchMailboxNow`), not at the next
        // turn of a long poll that may have died while the phone slept
        if phase == .unlocked { await fetchMailboxes() }
    }

    /// `mailbox_fetch` (CONTROL §38): every mailbox server read once now. Quiet on failure: the core's own long poll
    /// reads them anyway (the mailbox off, locked meanwhile).
    func fetchMailboxes() async {
        _ = try? await core.call("mailbox_fetch", ["timeout_ms": 8000])
    }

    /// The network changed (NetworkWatch): Wi-Fi to cellular, or back online. The core follows interfaces itself
    /// (iroh's network watcher); what it cannot know is that its mailbox long poll is stuck on the old path, so it
    /// reads the mailboxes again at once, as the Flutter app does when a call's network breaks (calls.dart
    /// `_readServersAgain`).
    func networkChanged() async {
        guard phase == .unlocked, !parked else { return }
        await fetchMailboxes()
    }

    // MARK: A call while the app is in the background or the node is locked (park.dart `holdForCallPush`,
    // `coreForCall`, `openCallSession`; CONTROL §50, D-209, D-217)
    //
    // A VoIP push rang CallKit before the app knew the call: the node opens now so the call's offer is read, and stays
    // open for `callPushHold` or until no call is left. A parked node resumes; a locked one (the app was closed, or
    // locked, and nobody typed the PIN) opens a calls-only session from the device slot: its token lets the call's own
    // requests through the gate and its subscription hears `call`, `call_signal` and `notice`, so a call answered on
    // the lock screen or the system's banner connects before the PIN. The owner's unlock ends it.

    /// Whether a call holds the node now (CallManager's `holdsNode`), set by the calls area.
    @ObservationIgnored var parkHeld: () -> Bool = { false }
    @ObservationIgnored private var parkDeferred = false
    @ObservationIgnored private var callHold: Task<Void, Never>?
    @ObservationIgnored private var callSession: CoreDialog?
    @ObservationIgnored private var callEvents: CoreDialog?
    @ObservationIgnored private var callSessionOpening = false
    /// The Flutter app's hold (park.dart `callPushHold`): the caller rings for a minute at most.
    static let callPushHold: Duration = .seconds(70)
    /// What a message read during the call's session is posted as (the extension's own run cannot run meanwhile).
    @ObservationIgnored var postNotice: (CoreValue) -> Void = { _ in }
    /// The calls-only session is open: the calls area reads the calls that ring.
    @ObservationIgnored var callSessionOpened: () async -> Void = {}
    @ObservationIgnored private var callToken: String?

    /// A VoIP push rang CallKit: the node opens for the call and stays open for `callPushHold`.
    func holdForCallPush() async {
        callHold?.cancel()
        callHold = Task { [weak self] in
            try? await Task.sleep(for: Self.callPushHold)
            guard !Task.isCancelled else { return }
            self?.endCallHold()
        }
        await coreForCall()
    }

    /// No call is left (the call is over, CallKit has none): the push's hold ends, a calls-only session closes, and a
    /// node open in the background parks.
    func endCallHold() {
        callHold?.cancel()
        callHold = nil
        if parkHeld() { return }
        closeCallSession()
        guard parkDeferred else { return }
        parkDeferred = false
        if UIApplication.shared.applicationState == .background { park() }
    }

    /// A call needs the node now (a push, an answer, maybe on the lock screen): a parked node opens again, a locked one
    /// opens a calls-only session.
    func coreForCall() async {
        if phase == .starting { await start() }
        if phase == .unlocked {
            if parked || released { await resume() }
            return
        }
        guard phase == .locked || phase == .loginRequired else { return }
        await openCallSession()
    }

    private func openCallSession() async {
        guard callSession == nil, !callSessionOpening, core.isRunning else { return }
        callSessionOpening = true
        defer { callSessionOpening = false }
        // What a notification may show (the extension's setting): the session tells each message it reads
        let preview = ["content", "name", "nothing"][Int(AntennaShared.preview())]
        guard let d = try? await core.dialog("call_session", ["preview": .string(preview)]) else {
            NSLog("antenna calls: no calls-only session")
            return
        }
        var token: String?
        for await e in d.events where e["kind"]?.string == "session" {
            token = e["token"]?.string
            break
        }
        guard let token, phase != .unlocked else {
            d.cancel()
            return
        }
        NSLog("antenna calls: a calls-only session holds the node")
        callSession = d
        callToken = token
        if core.sessionToken == nil { core.sessionToken = token }
        core.callsOpen = true
        Task { [weak self] in
            _ = try? await d.result()
            self?.callSessionEnded(d)
        }
        guard let sub = try? await core.dialog("subscribe") else { return }
        if callSession !== d {
            sub.cancel()
            return
        }
        callEvents = sub
        Task { [weak self, core] in
            for await e in sub.events {
                if e["kind"]?.string == "notice", let n = e["notice"] { self?.postNotice(n) } else { core.publish(e) }
            }
        }
        // A call that rang before the subscription: the calls area reads the list
        await callSessionOpened()
    }

    private func closeCallSession() {
        guard let d = callSession else { return }
        callSession = nil
        callEvents?.cancel()
        callEvents = nil
        core.callsOpen = false
        if let t = callToken, core.sessionToken == t { core.sessionToken = nil }
        callToken = nil
        d.cancel()
        NSLog("antenna calls: the calls-only session ends")
    }

    private func callSessionEnded(_ d: CoreDialog) {
        guard callSession === d else { return }
        callSession = nil
        callEvents?.cancel()
        callEvents = nil
        core.callsOpen = false
        if let t = callToken, core.sessionToken == t { core.sessionToken = nil }
        callToken = nil
    }

    private func beginGuard() {
        guard guardTask == .invalid else { return }
        guardTask = UIApplication.shared.beginBackgroundTask(withName: "antenna-park") {
            MainActor.assumeIsolated {
                // Out of time: the core gives its files up before iOS suspends the app (T-14, `0xdead10cc`)
                let code = antenna_mobile_release()
                if (0...3).contains(code) {
                    self.released = true
                    self.core.parked = true
                }
                self.endGuard()
            }
        }
    }

    private func endGuard() {
        guard guardTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(guardTask)
        guardTask = .invalid
    }

    // MARK: Security settings (Features/Security)

    /// `pin_set`: the current PIN (or password) and the new PIN.
    func changePin(current: String, new: String) async -> Error? {
        #if DEBUG
        if let fake { return fakeOp(fake) { try fake.changePin(current: current, new: new) } }
        #endif
        do {
            _ = try await core.call("pin_set", ["password": .string(current), "pin": .string(new)])
            pin = try? await core.call("pin_status", [:], as: PinStatus.self)
            return nil
        } catch { return error }
    }

    /// Turn Face ID on with the PIN (lib/state/touch_id.dart `enrollTouchId`): new Secure Enclave keys, the signing
    /// key enrolled with the PIN and its own proof (one look), the unlock slot's key sealed to the agreement key.
    func enrollFaceID(secret: String, reason: String) async -> Error? {
        #if DEBUG
        if let fake { return fakeOp(fake) { try fake.enrollFaceID(secret: secret) } }
        #endif
        busy = true
        defer { busy = false }
        let dir = touchIdDir
        do {
            if let old = ownerKey {
                _ = try? await core.call("owner_key_remove", ["key_id": .string(old.keyId)])
                await FaceIDKeys.delete(dir)
                ownerKey = nil
            }
            let st = await FaceIDKeys.status(dir)
            guard st.available else { throw FaceIDError(code: "unavailable", message: st.reason ?? "unavailable") }
            let keys = try await FaceIDKeys.create(dir)
            let ch = try await core.call("owner_challenge", ["enroll": true])
            guard let nonce = ch["nonce"]?.string else { throw CoreError(code: "internal", message: "no nonce") }
            let req = requestText("owner_key_add", [
                "public_key": .string(keys.signingPublic), "label": .string(FaceIDKeys.label()),
                "unlock": .bool(st.hpke), "password": .string(secret),
            ])
            let sig = try await FaceIDKeys.sign(dir, nonce: nonce, request: req, reason: reason)
            let reply = try await core.call(
                requestText: req, cmd: "owner_key_add",
                proof: ["key_id": .string(keys.keyId), "nonce": .string(nonce), "sig": .string(sig)])
            guard reply["key"]?["key_id"]?.string == keys.keyId else {
                if let other = reply["key"]?["key_id"]?.string {
                    _ = try? await core.call("owner_key_remove", ["key_id": .string(other)])
                }
                throw CoreError(code: "internal", message: "the core enrolled a different key ID")
            }
            var unlock = false
            if let slot = reply["slot_key"]?.string {
                do {
                    try await FaceIDKeys.seal(dir, slotKey: slot)
                    unlock = true
                } catch {
                    // The slot stays unopenable in the core; unlocking keeps the PIN
                }
            }
            let rec = OwnerKeyRecord(keyId: keys.keyId, unlock: unlock)
            try FaceIDKeys.writeRecord(dir, rec)
            ownerKey = rec
            faceIDStatus = await FaceIDKeys.status(dir)
            return nil
        } catch {
            if ownerKey == nil { await FaceIDKeys.delete(dir) }
            faceIDStatus = await FaceIDKeys.status(dir)
            return error
        }
    }

    /// Turn Face ID off: the core removes the key and its unlock slot (no PIN needed, D-84), the local keys go.
    func disableFaceID() async -> Error? {
        #if DEBUG
        if let fake { fake.faceOn = false; fakeFaceID(fake); return nil }
        #endif
        guard let rec = ownerKey else { return nil }
        busy = true
        defer { busy = false }
        var err: Error?
        do {
            _ = try await core.call("owner_key_remove", ["key_id": .string(rec.keyId)])
        } catch let e as CoreError where e.code == "not_found" {
        } catch { err = error }
        await FaceIDKeys.delete(touchIdDir)
        ownerKey = nil
        faceIDStatus = await FaceIDKeys.status(touchIdDir)
        return err
    }
}

extension CoreHost {
    /// `pin_status` again (the gate's "Try again" while the core's wait runs).
    func refreshPin() async {
        #if DEBUG
        if let fake { pin = fake.pinStatus; return }
        #endif
        pin = try? await core.call("pin_status", [:], as: PinStatus.self)
    }
}

#if DEBUG
/// The scripted core of the UI tests (GateFake.swift): the same phases and fields the real paths set.
extension CoreHost {
    fileprivate func fakeBoot(_ f: GateFake) -> Bool {
        if let why = f.start() {
            phase = .failed(why)
            return false
        }
        booted = true
        return true
    }

    fileprivate func fakeRefresh(_ f: GateFake) {
        pin = f.pinStatus
        fakeFaceID(f)
        switch f.state {
        case "uninitialized": setPhase(.uninitialized)
        case "unlocked": setPhase(.unlocked)
        case "login_required": setPhase(.loginRequired)
        default: setPhase(.locked)
        }
    }

    fileprivate func fakeFaceID(_ f: GateFake) {
        biometry = "faceID"
        faceIDStatus = FaceIDStatus(available: f.faceAvailable, hpke: true, enrolled: f.faceOn)
        ownerKey = f.faceOn ? OwnerKeyRecord(keyId: "a1b2c3d4e5f60718", unlock: true) : nil
        signInWithFaceID = f.signIn
        canTurnOffSignIn = f.faceOn
    }

    /// One step of the script: its refusal is the error, as the core's would be; the phase follows its state.
    fileprivate func fakeOp(_ f: GateFake, _ op: () throws -> Void) -> Error? {
        defer { fakeRefresh(f) }
        do { try op() } catch { return error }
        return nil
    }
}
#endif

extension CorePhase {
    var isFailed: Bool { if case .failed = self { return true }; return false }
}
