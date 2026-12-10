// SPDX-License-Identifier: AGPL-3.0-only
// Face ID's Secure Enclave keys for the owner (D-102, CONTROL §22): the Flutter Runner's own code
// (apps/antenna_desktop/ios/Runner/TouchIDCore.swift, compiled into this app) with the same method names, arguments
// and folder as the Flutter app's `antenna/touchid` channel (lib/host/touch_id.dart): one folder per core,
// `<Application Support>/Antenna/touchid/<FNV-1a 64 of "in-process">`, holding the key blobs and `owner_key.json`
// (which key the core enrolled, and whether an unlock slot was sealed). So Face ID turned on in the Flutter app keeps
// working after the upgrade (D-237).

import Foundation

/// What the Flutter app records next to the blobs: `{"key_id": "<16 hex>", "unlock": true}`.
struct OwnerKeyRecord: Codable, Equatable, Sendable {
    var keyId: String
    var unlock: Bool

    enum CodingKeys: String, CodingKey {
        case keyId = "key_id"
        case unlock
    }
}

/// The keys' state on this iPhone now (`status`).
struct FaceIDStatus: Equatable, Sendable {
    var available = false
    var hpke = false
    var enrolled = false
    var domainChanged = false
    var reason: String?
}

/// A Face ID failure with the channel's code: cancelled, unavailable, lockout, key_invalidated, not_enrolled, failed.
struct FaceIDError: Error, Sendable {
    var code: String
    var message: String
}

enum FaceIDKeys {
    /// What the core is called on a phone (main_phone.dart `phoneCoreName`), which names the key folder.
    static let coreName = "in-process"

    /// `touchIdFolderName`: FNV-1a 64 of the UTF-8 bytes, 16 hex.
    static func folderName(_ socketPath: String) -> String {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in socketPath.utf8 {
            h ^= UInt64(b)
            h = h &* 0x0000_0100_0000_01b3
        }
        return String(format: "%016llx", h)
    }

    /// The key folder of this app's core, under the `touchid` folder of AntennaPaths.
    static func folder(root: String) -> String { root + "/" + folderName(coreName) }

    static func perform(_ method: String, _ args: [String: Any]) async throws -> Any? {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<SendableAny, Error>) in
            AntennaTouchID.shared.perform(method, args) { r in
                switch r {
                case .success(let v): c.resume(returning: SendableAny(value: v))
                case .failure(let e): c.resume(throwing: FaceIDError(code: e.code, message: e.message))
                }
            }
        }.value
    }

    /// `faceID`, `touchID`, `opticID` or `none`.
    static func biometry() async -> String {
        (try? await perform("biometry", [:])) as? String ?? "none"
    }

    static func status(_ dir: String) async -> FaceIDStatus {
        guard let m = (try? await perform("status", ["dir": dir])) as? [String: Any] else { return FaceIDStatus() }
        return FaceIDStatus(
            available: m["available"] as? Bool ?? false, hpke: m["hpke"] as? Bool ?? false,
            enrolled: m["enrolled"] as? Bool ?? false, domainChanged: m["domainChanged"] as? Bool ?? false,
            reason: m["reason"] as? String)
    }

    /// New keys: their key ID, the signing key's public point and the agreement key's (base64 of X9.63).
    static func create(_ dir: String) async throws -> (keyId: String, signingPublic: String) {
        guard let m = try await perform("create", ["dir": dir]) as? [String: Any], let id = m["keyId"] as? String,
              let pub = m["signingPublic"] as? String
        else { throw FaceIDError(code: "failed", message: "no keys") }
        return (id, pub)
    }

    /// The proof's signature (base64 of r ‖ s) over `request` and the challenge's `nonce`, after one look.
    static func sign(_ dir: String, nonce: String, request: String, reason: String, reuse: Bool = false) async throws
        -> String
    {
        guard let m = try await perform(
            "sign", ["dir": dir, "nonce": nonce, "request": request, "reason": reason, "reuse": reuse])
            as? [String: Any], let sig = m["sig"] as? String
        else { throw FaceIDError(code: "failed", message: "no signature") }
        return sig
    }

    static func seal(_ dir: String, slotKey: String) async throws {
        _ = try await perform("seal", ["dir": dir, "slotKey": slotKey])
    }

    /// The unlock slot's key (base64), after one look; the same look signs the next `sign` with `reuse`.
    static func openSlot(_ dir: String, reason: String) async throws -> String {
        guard let m = try await perform("openSlot", ["dir": dir, "reason": reason]) as? [String: Any],
              let k = m["slotKey"] as? String
        else { throw FaceIDError(code: "failed", message: "no slot key") }
        return k
    }

    static func delete(_ dir: String) async {
        _ = try? await perform("delete", ["dir": dir])
    }

    static func readRecord(_ dir: String) -> OwnerKeyRecord? {
        guard let data = FileManager.default.contents(atPath: dir + "/owner_key.json"),
              let r = try? JSONDecoder().decode(OwnerKeyRecord.self, from: data),
              r.keyId.range(of: "^[0-9a-f]{16}$", options: .regularExpression) != nil
        else { return nil }
        return r
    }

    static func writeRecord(_ dir: String, _ record: OwnerKeyRecord) throws {
        let data = try JSONEncoder().encode(record)
        let tmp = dir + "/owner_key.json.tmp"
        try data.write(to: URL(fileURLWithPath: tmp))
        guard rename(tmp, dir + "/owner_key.json") == 0 else {
            throw FaceIDError(code: "failed", message: "cannot write owner_key.json")
        }
    }

    /// The label of this phone's key in the core's list (`ownerKeyLabel`): `touchid@<host>`, printable ASCII.
    static func label() -> String {
        let host = ProcessInfo.processInfo.hostName.filter { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }
        return String(("touchid@" + (host.isEmpty ? "mac" : host)).prefix(64))
    }
}

/// A reply of the Secure Enclave queue, carried across to the caller unchanged (plist values only).
struct SendableAny: @unchecked Sendable { let value: Any? }
