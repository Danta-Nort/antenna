// SPDX-License-Identifier: AGPL-3.0-only
// The core of a view that sits outside every root (`FakeRoot`, `RealRoot`, the harnesses): none. The environment's
// default is the fake core for previews and tests, so a sheet attached above the root's `.environment(\.core, …)`
// silently read the demo fixtures in the real app (10.12.2026: a chat's profile showed "New contact" for the owner's
// wife). The app's window sets this one instead, and every request through it fails with `no_core`, so such a view
// shows an error in a test at once.

import Foundation

final class NoCore: CoreCalling, @unchecked Sendable {
    func call(_ cmd: String, _ args: [String: CoreValue]) async throws -> CoreValue {
        throw CoreError(code: "no_core", message: "\(cmd): this view is outside the app's core")
    }

    func events() -> AsyncStream<CoreEventLine> {
        AsyncStream { $0.finish() }
    }
}
