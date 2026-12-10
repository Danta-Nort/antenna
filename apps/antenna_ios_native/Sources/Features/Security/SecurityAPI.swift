// SPDX-License-Identifier: AGPL-3.0-only
// Security requests in the shapes of crates/antenna-proto (CONTROL §22, §39): the owner keys list. The PIN and Face
// ID's own requests (`init`, `unlock`, `login`, `pin_set`, `owner_challenge`, `owner_key_add`) are CoreHost's, since
// the gate needs them before any screen.

import Foundation

enum SecurityAPI {
    /// `OwnerKeyInfo`.
    struct OwnerKey: Decodable, Identifiable, Hashable, Sendable {
        var id: String { keyId }
        var keyId: String
        var label: String
        var createdMs: Int64
        var lastUsedMs: Int64?
        var unlock: Bool
    }

    /// `owner_keys {keys, password_due_ms, test_key}`.
    struct OwnerKeys: Decodable, Sendable {
        var keys: [OwnerKey]
        var passwordDueMs: Int64?
    }
}

extension CoreCalling {
    func ownerKeys() async throws -> SecurityAPI.OwnerKeys {
        try await call("owner_key_list", as: SecurityAPI.OwnerKeys.self)
    }

    func pinStatus() async throws -> PinStatus {
        try await call("pin_status", as: PinStatus.self)
    }
}
