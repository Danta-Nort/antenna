// SPDX-License-Identifier: AGPL-3.0-only
// M2a (UPGRADE.md): the native app with the shipping identity, installed over the Flutter app's data in the same
// simulator (upgrade-m2a.py): the PIN the Flutter app was set up with opens it, and the chat with the computer is there
// with the messages written before the upgrade. TEST_RUNNER_UPGRADE_NONCE comes from the driver.

import XCTest

final class UpgradeUITests: XCTestCase {
    private var env: [String: String] { ProcessInfo.processInfo.environment }

    private func shot(_ name: String) {
        let png = XCUIScreen.main.screenshot().pngRepresentation
        let a = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        a.name = name
        a.lifetime = .keepAlways
        add(a)
        if let dir = env["SHOTS_DIR"], !dir.isEmpty {
            try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
        }
    }

    private func text(_ app: XCUIApplication, containing s: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", s)).firstMatch
    }

    func testOpensTheFlutterAppsData() throws {
        guard let nonce = env["UPGRADE_NONCE"], !nonce.isEmpty else { throw XCTSkip("no UPGRADE_NONCE: run upgrade-m2a.py") }
        let pin = env["UPGRADE_PIN"] ?? "246810"
        let app = XCUIApplication()
        app.launchArguments = ["-core", "real", "-UITestsMuted", "YES"]
        app.launch()
        // The node the Flutter app made is there: the gate asks for its PIN, not for a new one
        let field = app.secureTextFields["gate-pin"]
        XCTAssertTrue(field.waitForExistence(timeout: 90), "the gate")
        shot("m2a-after-gate")
        field.tap()
        field.typeText(pin)
        app.buttons["gate-go"].tap()
        let row = text(app, containing: "computer")
        XCTAssertTrue(row.waitForExistence(timeout: 60), "the computer's chat after the upgrade")
        shot("m2a-after-chats")
        row.tap()
        XCTAssertTrue(text(app, containing: "Before the upgrade, from the Flutter app \(nonce)").waitForExistence(timeout: 30),
                      "the Flutter app's own message")
        XCTAssertTrue(text(app, containing: "Answer from the computer \(nonce)").waitForExistence(timeout: 30),
                      "the computer's answer received by the Flutter app")
        shot("m2a-after-chat")
        app.terminate()
    }
}
