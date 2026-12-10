// SPDX-License-Identifier: AGPL-3.0-only
// What the media unit tests share: the app's Fixtures folder (Fixtures/media holds real photos, a video with a poster,
// a JPEG with a place in its EXIF), a scratch folder per test, and `MediaTestCore`, a core that records every request,
// lets a test look at what it was handed at the moment it was handed (a staged file before the send deletes it), and
// answers from a test's handler or, for any other command, from the fixtures like FakeCore.

import Foundation
import ImageIO
import XCTest
@testable import AntennaNative

final class MediaTestCore: CoreCalling, @unchecked Sendable {
    typealias Handler = (_ cmd: String, _ args: [String: CoreValue]) throws -> CoreValue?

    private let lock = NSLock()
    private var log: [(cmd: String, args: [String: CoreValue])] = []
    private let fixtures = FakeCore()
    private let handler: Handler?

    init(_ handler: Handler? = nil) {
        self.handler = handler
    }

    var requests: [(cmd: String, args: [String: CoreValue])] { lock.withLock { log } }
    var commands: [String] { requests.map(\.cmd) }

    func call(_ cmd: String, _ args: [String: CoreValue]) async throws -> CoreValue {
        lock.withLock { log.append((cmd, args)) }
        if let handler, let reply = try handler(cmd, args) { return reply }
        return try await fixtures.call(cmd, args)
    }

    func events() -> AsyncStream<CoreEventLine> { AsyncStream { $0.finish() } }
}

enum MediaFixtures {
    static var folder: URL {
        get throws { try XCTUnwrap(MediaPaths.fixtures, "the app bundle's Fixtures folder") }
    }

    static func url(_ name: String) throws -> URL { try folder.appendingPathComponent("media/\(name)") }

    /// A fresh folder of its own for one test.
    static func scratch() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("media-tests-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// A copy of fixture [name] in [dir] (the fixtures in the bundle are never changed).
    static func copy(_ name: String, into dir: URL, as newName: String? = nil) throws -> URL {
        let dest = dir.appendingPathComponent(newName ?? name)
        try FileManager.default.copyItem(at: try url(name), to: dest)
        return dest
    }

    /// The pixel size an image file says it has.
    static func pixelSize(_ url: URL) -> (Int, Int)? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
            let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
            let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        return (w, h)
    }

    /// A `FileInfo` reply as the core gives it for `share_file`, for [n]th send of [name].
    static func sharedFile(_ name: String, n: Int, mime: String = "image/jpeg") -> CoreValue {
        let id = String(format: "b0b0%028x", n)
        return [
            "id": .string(id), "contact": "anna", "link_id": "9f2c4e7a1b3d5f60", "direction": "out",
            "name": .string(name), "size": 1000, "sender_mime": .string(mime), "sender_verdict": "clean",
            "state": "sent", "blake3": .string(String(repeating: "0", count: 64)),
            "message_id": .string(String(format: "5e%014x", n)), "created_ms": 1_796_818_800_000,
        ]
    }
}
