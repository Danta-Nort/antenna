// SPDX-License-Identifier: AGPL-3.0-only
// The one seam between the screens and the core. Every screen area speaks the control protocol (docs/CONTROL.md)
// through `call`, and listens to the subscription through `events`. Typed wrappers per area live next to the area's
// screens as `extension CoreCalling { … }` (Sources/Features/<Area>/<Area>API.swift), so they work unchanged on the real
// core (`EmbeddedCore`, over the C ABI of D-152) and on `FakeCore` (answers from Fixtures/*.json).

import Foundation

/// A JSON value as the control protocol carries it.
enum CoreValue: Codable, Hashable, Sendable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([CoreValue])
    case object([String: CoreValue])

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let i = try? c.decode(Int64.self) { self = .int(i) }
        else if let d = try? c.decode(Double.self) { self = .double(d) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([CoreValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: CoreValue].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .int(let i): try c.encode(i)
        case .double(let d): try c.encode(d)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }

    subscript(key: String) -> CoreValue? {
        if case .object(let o) = self { return o[key] }
        return nil
    }

    var string: String? { if case .string(let s) = self { return s }; return nil }
}

extension CoreValue: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByBooleanLiteral,
    ExpressibleByDictionaryLiteral, ExpressibleByArrayLiteral
{
    init(stringLiteral v: String) { self = .string(v) }
    init(integerLiteral v: Int64) { self = .int(v) }
    init(booleanLiteral v: Bool) { self = .bool(v) }
    init(dictionaryLiteral elements: (String, CoreValue)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { $1 }))
    }
    init(arrayLiteral elements: CoreValue...) { self = .array(elements) }
}

/// One `event` of the subscription: `kind` plus the whole object, decoded by whoever cares about that kind.
struct CoreEventLine: Sendable {
    var kind: String
    var body: CoreValue

    func decode<T: Decodable>(_ type: T.Type) throws -> T {
        try JSONDecoder.core.decode(T.self, from: JSONEncoder().encode(body))
    }
}

/// A refusal from the core: `err{code, message}`; callers match on `code`, never on the text.
struct CoreError: Error, Sendable {
    var code: String
    var message: String
}

protocol CoreCalling: AnyObject, Sendable {
    /// One request `{"req":{"cmd":cmd, …args}}`; the final `ok` object, or `CoreError` for `err`.
    func call(_ cmd: String, _ args: [String: CoreValue]) async throws -> CoreValue
    /// The owner subscription's events, every kind, as they come. Each access is a new listener.
    func events() -> AsyncStream<CoreEventLine>
}

extension CoreCalling {
    /// `call` with the `ok` object decoded as `R` (snake_case keys map to camelCase properties).
    func call<R: Decodable>(_ cmd: String, _ args: [String: CoreValue] = [:], as type: R.Type) async throws -> R {
        let ok = try await call(cmd, args)
        return try JSONDecoder.core.decode(R.self, from: JSONEncoder().encode(ok))
    }

    /// The events of one kind, decoded as `T`; undecodable ones are skipped.
    func events<T: Decodable>(_ kind: String, as type: T.Type) -> AsyncStream<T> {
        let all = events()
        return AsyncStream { cont in
            let task = Task {
                for await line in all where line.kind == kind {
                    if let v = try? line.decode(T.self) { cont.yield(v) }
                }
                cont.finish()
            }
            cont.onTermination = { _ in task.cancel() }
        }
    }
}

extension JSONDecoder {
    static let core: JSONDecoder = {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }()
}

import SwiftUI

extension EnvironmentValues {
    /// The core the screens talk to: `EmbeddedCore` in the app, `FakeCore` in previews, screenshots and UI tests.
    @Entry var core: any CoreCalling = FakeCore()
}
