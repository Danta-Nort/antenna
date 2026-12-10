// SPDX-License-Identifier: AGPL-3.0-only
// The start, the gate and Settings → Privacy & Security over a scripted core, for UI tests (debug builds only):
// `-core fake -gate <name>` reads `Fixtures/gate-<name>.json` and runs the app's own screens (StartView, GateView,
// SecurityView) on `CoreHost` with this script in place of the embedded core; every other screen answers from
// `FakeCore`. The script plays what the core decides (CONTROL §39, D-170): a start that fails, the PIN or the
// password that opens the node, the wrong ones counted and the wait the core then asks for, and Face ID as the
// simulator cannot give it (no Secure Enclave there: the real Face ID is a device test).

#if DEBUG
import SwiftUI

/// `Fixtures/gate-<name>.json`.
struct GateScenario: Decodable {
    /// The start fails with each of these in turn (the core's own words), then the core starts.
    var startFailures: [String]?
    /// What `hello` says: `uninitialized`, `locked`, `login_required` or `unlocked`.
    var state: String
    /// `pin_status` before anything is typed.
    var pinStatus: PinStatus
    /// The PIN that opens the node (a PIN node), or nil.
    var pin: String?
    /// The password that opens it (a password node, or one added next to the PIN), or nil.
    var password: String?
    /// After this many wrong PINs in a row the core asks to wait `waitMs` (the core's own steps are 5 → 1 minute,
    /// 10 → 15 minutes, 15 → 1 hour; a test's script uses seconds).
    var waitAfter: Int?
    var waitMs: Int64?
    /// Face ID as the device would have it: available, on (an enrolled owner key), "Sign in with Face ID".
    var faceId: FaceIDScript?

    struct FaceIDScript: Decodable {
        var available: Bool
        var on: Bool
        var signIn: Bool?
    }

    /// The script named by `-gate <name>` (with `-core fake`), nil without one.
    static func fromArguments() -> GateScenario? {
        guard Launch.value("-core") == "fake", let name = Launch.value("-gate"),
              let url = Bundle.main.url(forResource: "Fixtures", withExtension: nil)?
                  .appendingPathComponent("gate-\(name).json"),
              let data = try? Data(contentsOf: url) else { return nil }
        do {
            return try JSONDecoder.core.decode(GateScenario.self, from: data)
        } catch {
            NSLog("gate-fake: %@ does not read: %@", url.lastPathComponent, String(describing: error))
            return nil
        }
    }
}

@MainActor
final class GateFake {
    let scenario: GateScenario
    private(set) var state: String
    private var failures = 0
    private var waitUntil: Date?
    private var startFailures: [String]
    var faceAvailable: Bool
    var faceOn: Bool
    var signIn: Bool

    init(_ s: GateScenario) {
        scenario = s
        state = s.state
        failures = s.pinStatus.failures ?? 0
        startFailures = s.startFailures ?? []
        faceAvailable = s.faceId?.available ?? false
        faceOn = s.faceId?.on ?? false
        signIn = s.faceId?.signIn ?? true
    }

    /// The start: nil when the core started, otherwise why it did not.
    func start() -> String? {
        startFailures.isEmpty ? nil : startFailures.removeFirst()
    }

    /// `pin_status` now: the wrong tries so far and what is left of the wait.
    var pinStatus: PinStatus {
        var p = scenario.pinStatus
        p.failures = failures
        let left = waitUntil.map { Int64(($0.timeIntervalSinceNow * 1000).rounded(.up)) } ?? 0
        p.retryAfterMs = left > 0 ? left : nil
        return p
    }

    /// `unlock` (or `login`) with a PIN or a password, as the core checks it.
    func open(_ secret: String) throws {
        let isPin = scenario.pinStatus.pin && (4...6).contains(secret.count) && secret.allSatisfy(\.isNumber)
        if isPin, let w = waitUntil, w > Date() {
            throw CoreError(code: "pin_wait", message: "too many wrong PINs: wait")
        }
        if isPin ? secret == scenario.pin : secret == scenario.password {
            failures = 0
            waitUntil = nil
            state = "unlocked"
            return
        }
        guard isPin else { throw CoreError(code: "wrong_password", message: "wrong password") }
        failures += 1
        if let n = scenario.waitAfter, failures >= n {
            waitUntil = Date().addingTimeInterval(Double(scenario.waitMs ?? 60_000) / 1000)
        }
        throw CoreError(code: "wrong_pin", message: "wrong PIN")
    }

    func create(pin: String) {
        state = "unlocked"
    }

    func lock() { state = "locked" }

    /// `pin_set`: the current PIN or password, then the new PIN.
    func changePin(current: String, new: String) throws {
        guard current == scenario.pin || current == scenario.password else {
            throw CoreError(code: scenario.pinStatus.pin ? "wrong_pin" : "wrong_password", message: "wrong")
        }
    }

    /// Face ID on, with the PIN or password just typed (the look itself is the device's).
    func enrollFaceID(secret: String) throws {
        guard faceAvailable else { throw FaceIDError(code: "unavailable", message: "unavailable") }
        guard secret == scenario.pin || secret == scenario.password else {
            throw CoreError(code: scenario.pinStatus.pin ? "wrong_pin" : "wrong_password", message: "wrong")
        }
        faceOn = true
        signIn = true
    }

    func unlockWithFaceID() throws {
        guard faceOn, faceAvailable else { throw FaceIDError(code: "unavailable", message: "unavailable") }
        state = "unlocked"
    }
}

/// The app over the script: the start, the gate, then the tabs on the fake core, as `RealRoot` shows them.
struct GateFakeRoot: View {
    let start: LaunchScreen
    @State private var host: CoreHost
    @State private var state = AppState(core: FakeCore())

    init(scenario: GateScenario, start: LaunchScreen) {
        self.start = start
        let h = CoreHost()
        h.fake = GateFake(scenario)
        _host = State(initialValue: h)
    }

    var body: some View {
        Group {
            switch host.phase {
            case .starting, .failed: StartView()
            case .uninitialized, .locked, .loginRequired: GateView()
            case .unlocked: RootView(start: start).task { await state.start() }
            }
        }
        .environment(host)
        .environment(state)
        .environment(\.core, state.core)
        .environment(CallManager.shared)
        .task {
            CallManager.shared.configureForApp(core: state.core)
            await host.start()
        }
    }
}
#endif
