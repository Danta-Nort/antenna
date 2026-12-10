// SPDX-License-Identifier: AGPL-3.0-only
// The native app as a member of the group call rig (tools/groupcall-rig/rig.py --ios --ios-native, through
// ios_native_side.sh and live-m1-sim.sh): a new node with a PIN, then the app's live hook (LiveGroupCall.swift) pairs
// with Alice, accepts the group, sets the rig's SFU and joins the call through the app's own group call path; this
// test waits for its report and keeps a screenshot of the call. TEST_RUNNER_LIVE_GROUP_DIR, _SFU and _SECONDS come
// from the side script; the run folder is the Mac's, which the simulator reads.

import XCTest

final class LiveGroupCallUITests: XCTestCase {
    private var env: [String: String] { ProcessInfo.processInfo.environment }

    private func shot(_ name: String) {
        let png = XCUIScreen.main.screenshot().pngRepresentation
        let a = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        a.name = name
        a.lifetime = .keepAlways
        add(a)
        if let dir = env["SHOTS_DIR"], !dir.isEmpty {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
        }
    }

    /// A new node opens the first-run profile page over the chats (Features/Onboarding): accept its suggestion.
    private func passFirstRunProfile(_ app: XCUIApplication) {
        let done = app.buttons["profile-setup-done"]
        if done.waitForExistence(timeout: 20) { done.tap() }
    }

    private func enterPin(_ app: XCUIApplication, _ pin: String) {
        let field = app.secureTextFields["gate-pin"]
        XCTAssertTrue(field.waitForExistence(timeout: 90), "the gate's PIN field")
        field.tap()
        field.typeText(pin)
        app.buttons["gate-go"].tap()
    }

    private func has(_ dir: String, _ name: String) -> Bool {
        FileManager.default.fileExists(atPath: "\(dir)/\(name)")
    }

    private func sideLog(_ dir: String) -> String {
        (try? String(contentsOfFile: "\(dir)/side.log", encoding: .utf8)) ?? ""
    }

    func testTheAppInARigGroupCall() throws {
        guard let dir = env["LIVE_GROUP_DIR"], let sfu = env["LIVE_GROUP_SFU"] else {
            throw XCTSkip("no LIVE_GROUP_DIR: run tools/groupcall-rig/rig.py --ios --ios-native")
        }
        let seconds = Int(env["LIVE_GROUP_SECONDS"] ?? "60") ?? 60
        let pin = "246810"
        let app = XCUIApplication()
        app.launchArguments = ["-core", "real", "-UITestsMuted", "YES", "-live-calls", "-live-sim-camera",
                               "-live-pin", pin, "-live-group-dir", dir, "-live-group-sfu", sfu,
                               "-live-group-seconds", String(seconds)]
        app.launch()
        enterPin(app, pin)
        enterPin(app, pin)
        passFirstRunProfile(app)
        // The hook does the rest; the rig drives the others. Up to an hour for the rig's own steps.
        let end = Date().addingTimeInterval(TimeInterval(3600 + seconds))
        var shotTaken = false
        var liveAt: Date?
        while Date() < end, !has(dir, "done"), !has(dir, "cancel") {
            if liveAt == nil, sideLog(dir).contains("live in the call") { liveAt = Date() }
            if let t = liveAt, !shotTaken, Date().timeIntervalSince(t) > 12 {
                // The system's notification question would cover the tiles
                let ask = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
                if ask.exists, ask.buttons.count > 1 {
                    ask.buttons.element(boundBy: 1).tap()
                    sleep(1)
                }
                shot("live-group-call")
                shotTaken = true
            }
            sleep(2)
        }
        XCTAssertTrue(has(dir, "done"), "the member's report: \(sideLog(dir).suffix(400))")
        let data = try XCTUnwrap(FileManager.default.contents(atPath: "\(dir)/iphone.json"), "iphone.json")
        let report = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual((report["errors"] as? [String]) ?? ["?"], [], "the member's errors")
        app.terminate()
    }
}
