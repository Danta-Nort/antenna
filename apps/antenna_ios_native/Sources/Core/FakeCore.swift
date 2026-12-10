// SPDX-License-Identifier: AGPL-3.0-only
// A core that answers from files: `Fixtures/<cmd>.json` is the `ok` object of that command (a missing file answers
// `err{unknown_cmd}`), and every `Fixtures/events-<area>.jsonl` is replayed as the subscription, one event object per
// line, with an optional `"after_ms"` delay (the files play side by side). Fixtures are written in the real protocol shapes (crates/antenna-proto), so a screen
// that works here works on the real core. Used by previews, screenshots and UI tests (`-core fake`).

import Foundation

final class FakeCore: CoreCalling, @unchecked Sendable {
    private let folder: URL?
    /// Requests the screens made, newest last; tests read it.
    private(set) var requests: [(cmd: String, args: [String: CoreValue])] = []
    private let lock = NSLock()

    init(bundle: Bundle = .main) {
        folder = bundle.url(forResource: "Fixtures", withExtension: nil)
    }

    func call(_ cmd: String, _ args: [String: CoreValue]) async throws -> CoreValue {
        lock.withLock { requests.append((cmd, args)) }
        guard let url = folder?.appendingPathComponent("\(cmd).json"), let data = try? Data(contentsOf: url) else {
            throw CoreError(code: "unknown_cmd", message: "no fixture for \(cmd)")
        }
        return try JSONDecoder().decode(CoreValue.self, from: data)
    }

    func events() -> AsyncStream<CoreEventLine> {
        let files = ((folder.flatMap { try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil) })
            ?? []).filter { $0.lastPathComponent.hasPrefix("events-") && $0.pathExtension == "jsonl" }
        return AsyncStream { cont in
            let task = Task {
                await withTaskGroup(of: Void.self) { group in
                    for url in files {
                        group.addTask {
                            guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
                            for line in text.split(separator: "\n") where !line.isEmpty {
                                guard let v = try? JSONDecoder().decode(CoreValue.self, from: Data(line.utf8)),
                                      let kind = v["kind"]?.string else { continue }
                                if case .int(let ms)? = v["after_ms"] { try? await Task.sleep(for: .milliseconds(ms)) }
                                if Task.isCancelled { return }
                                cont.yield(CoreEventLine(kind: kind, body: v))
                            }
                        }
                    }
                }
            }
            cont.onTermination = { _ in task.cancel() }
        }
    }
}
