// SPDX-License-Identifier: AGPL-3.0-only
// Wakes (CONTROL §38): the native app's requests and events in the exact shapes of the Flutter app's
// (lib/protocol/src/requests_mailbox.dart `PushRegisterRequest.fields`, ios/Runner/AntennaPush.swift's events), and the
// notification's thread as the core makes it (extension.rs `thread_of`). The real push needs a device.

import XCTest
@testable import AntennaNative

final class PushRequestTests: XCTestCase {
    private func json(_ cmd: String, _ args: [String: CoreValue]) throws -> [String: Any] {
        let data = Data(requestText(cmd, args).utf8)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    /// `{cmd, platform, token, app}`: no `voip` without one (a core before D-209 refuses the unknown field).
    func testRegisterWithoutVoip() throws {
        let r = try json("push_register",
                         PushAPI.registerArgs(platform: "apns-sandbox", token: "0aff", app: "com.stillbyte.antenna", voip: nil))
        XCTAssertEqual(Set(r.keys), ["cmd", "platform", "token", "app"])
        XCTAssertEqual(r["cmd"] as? String, "push_register")
        XCTAssertEqual(r["platform"] as? String, "apns-sandbox")
        XCTAssertEqual(r["token"] as? String, "0aff")
        XCTAssertEqual(r["app"] as? String, "com.stillbyte.antenna")
        let empty = try json("push_register", PushAPI.registerArgs(platform: "apns", token: "0aff", app: "a", voip: ""))
        XCTAssertNil(empty["voip"])
    }

    /// The PushKit token goes with an APNs token only, as `_pushRegister` sends it.
    func testRegisterWithVoip() throws {
        let r = try json("push_register", PushAPI.registerArgs(platform: "apns", token: "0aff", app: "a", voip: "beef"))
        XCTAssertEqual(Set(r.keys), ["cmd", "platform", "token", "app", "voip"])
        XCTAssertEqual(r["voip"] as? String, "beef")
        let up = try json("push_register", PushAPI.registerArgs(platform: "up", token: "https://x", app: "a", voip: "beef"))
        XCTAssertNil(up["voip"])
    }

    /// The device token event: lowercase hex, this build's environment, the bundle id (AntennaPush `token`).
    func testTokenEvent() {
        let e = AntennaPushCore.tokenEvent(Data([0x0a, 0xff, 0x00, 0x7b]))
        XCTAssertEqual(e["kind"], "token")
        XCTAssertEqual(e["token"], "0aff007b")
        XCTAssertEqual(e["app"], Bundle.main.bundleIdentifier)
        // A development build has no production entitlement
        XCTAssertEqual(e["platform"], "apns-sandbox")
    }

    /// The verification push's code, and a tap with its thread (AntennaPush `received`).
    func testReceivedEvents() {
        XCTAssertEqual(AntennaPushCore.receivedEvent(["c": "q1w2e3"]), ["kind": "code", "code": "q1w2e3"])
        XCTAssertEqual(AntennaPushCore.receivedEvent([:], thread: "0123456789abcdef"),
                       ["kind": "opened", "thread": "0123456789abcdef"])
        XCTAssertEqual(AntennaPushCore.receivedEvent([:], thread: "short"), ["kind": "opened"])
    }

    /// SHA-256("x/notify/v1/thread" ‖ bytes 0…31)[..8], hex (computed independently with Python's hashlib).
    func testThreadOfLink() {
        let link = (0..<32).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(AntennaPushCore.thread(ofLink: link), "9fea3b45cc315f36")
        XCTAssertEqual(NotificationOpen.thread(of: link), "9fea3b45cc315f36")
        XCTAssertNil(AntennaPushCore.thread(ofLink: "abc"))
    }

    /// `push_code {code}` and the mailbox's default (`mailbox_set {enabled, servers, password}`).
    func testCodeAndMailboxDefault() throws {
        let c = try json("push_code", ["code": "q1w2e3"])
        XCTAssertEqual(Set(c.keys), ["cmd", "code"])
        // Byte for byte the Flutter app's `defaultMailboxServer` (lib/state/mailbox.dart): scheme and trailing slash
        XCTAssertEqual(PushAPI.defaultMailboxServer, "https://sync.antennachat.com/")
        let m = try json("mailbox_set", PushAPI.mailboxDefaultArgs(password: "246810"))
        XCTAssertEqual(Set(m.keys), ["cmd", "enabled", "servers", "password"])
        XCTAssertEqual(m["servers"] as? [String], ["https://sync.antennachat.com/"])
        XCTAssertEqual(m["enabled"] as? Bool, true)
        XCTAssertEqual(m["password"] as? String, "246810")
        let never = try JSONDecoder.core.decode(PushAPI.Mailbox.self, from: Data(#"{"type":"mailbox","enabled":false}"#.utf8))
        XCTAssertTrue(never.neverSet)
    }

    /// After a Face ID unlock the default goes with an owner proof, never a PIN: `password` is `""` and the proof line
    /// is `{"req": <the signed text>, "proof": {key_id, nonce, sig}}` (CONTROL §22.2, `ownerOp` with TouchAuth).
    func testMailboxDefaultWithAProof() throws {
        let req = requestText("mailbox_set", PushAPI.mailboxDefaultArgs(password: ""))
        let r = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(req.utf8)) as? [String: Any])
        XCTAssertEqual(r["password"] as? String, "")
        XCTAssertEqual(r["servers"] as? [String], ["https://sync.antennachat.com/"])
        let proof: CoreValue = ["key_id": "a1b2c3d4e5f60718", "nonce": "00", "sig": "AA=="]
        let line = "{\"req\":" + req + ",\"proof\":" + proof.jsonText + "}"
        let l = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        XCTAssertEqual(Set(l.keys), ["req", "proof"])
        XCTAssertEqual(Set((l["proof"] as? [String: Any] ?? [:]).keys), ["key_id", "nonce", "sig"])
        // The signed bytes are the req value exactly as sent
        XCTAssertTrue(line.contains(req))
    }
}
