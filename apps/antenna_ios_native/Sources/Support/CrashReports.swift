// SPDX-License-Identifier: AGPL-3.0-only
// The app's own crashes and hangs, kept on the phone and handed to Support with the person's next message there
// (owner, build 264470000: the app crashed several times in the Support chat and nothing of it reached us).
//
// MetricKit gives the system's report of each crash and hang at the next launch (`MXCrashDiagnostic`,
// `MXHangDiagnostic`): the build, the exception and signal, and the call stacks as binary names and offsets. Each is
// turned into a short text (`summary`: what, when, which build, the crashed thread's frames; no message text, no
// names, nothing else of the person's) and kept in the app's support folder, at most `keep` of them. When the person
// writes to Support (ConversationModel, after their message was sent), the pending summaries follow it as one message
// of their own, then they are marked sent. A debug build can crash on purpose (`-debug-crash-now`, Settings → About in
// a debug build) to check the path on a phone: the report arrives at the launch after.

import Foundation
import MetricKit

/// One diagnostic as the app keeps it: MetricKit's fields we use, so tests can make one without the system.
struct AppDiagnostic: Sendable, Equatable {
    var kind: String          // "crash" or "hang"
    var build: String
    var exceptionType: Int?
    var signal: Int?
    var reason: String?
    var hangSeconds: Double?
    var at: Date
    /// MetricKit's `callStackTree.jsonRepresentation()`.
    var stackJSON: Data
}

@MainActor
final class CrashReports: NSObject {
    static let shared = CrashReports()
    static let keep = 10
    static let framesShown = 18

    private var started = false
    private let folder: URL

    init(folder: URL? = nil) {
        self.folder = folder ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Antenna/diagnostics", isDirectory: true)
        super.init()
    }

    /// At launch: listen for MetricKit's reports, and take in those already delivered.
    func start() {
        guard !started else { return }
        started = true
        MXMetricManager.shared.add(self)
        take(MXMetricManager.shared.pastDiagnosticPayloads)
        #if DEBUG || LIVE_HOOKS
        if ProcessInfo.processInfo.arguments.contains("-debug-crash-now") { Self.crashNow() }
        #endif
    }

    fileprivate func take(_ payloads: [MXDiagnosticPayload]) {
        for p in payloads {
            for c in p.crashDiagnostics ?? [] {
                keepPending(AppDiagnostic(
                    kind: "crash", build: c.metaData.applicationBuildVersion, exceptionType: c.exceptionType?.intValue,
                    signal: c.signal?.intValue, reason: c.terminationReason, hangSeconds: nil, at: p.timeStampEnd,
                    stackJSON: c.callStackTree.jsonRepresentation()))
            }
            for h in p.hangDiagnostics ?? [] {
                keepPending(AppDiagnostic(
                    kind: "hang", build: h.metaData.applicationBuildVersion, exceptionType: nil, signal: nil,
                    reason: nil, hangSeconds: h.hangDuration.converted(to: .seconds).value, at: p.timeStampEnd,
                    stackJSON: h.callStackTree.jsonRepresentation()))
            }
        }
    }

    // MARK: Pending summaries

    private var pendingFolder: URL { folder.appendingPathComponent("pending", isDirectory: true) }

    /// Keeps [d]'s summary until it is sent; the same report twice is kept once; the oldest go past `keep`.
    func keepPending(_ d: AppDiagnostic) {
        let text = Self.summary(d)
        let fm = FileManager.default
        try? fm.createDirectory(at: pendingFolder, withIntermediateDirectories: true)
        let name = String(format: "%013.0f-%08x.txt", d.at.timeIntervalSince1970 * 1000, UInt32(truncatingIfNeeded: text.hashValue))
        let url = pendingFolder.appendingPathComponent(name)
        if pendingTexts().contains(text) { return }
        try? Data(text.utf8).write(to: url, options: .atomic)
        let all = pendingFiles()
        if all.count > Self.keep { for old in all.prefix(all.count - Self.keep) { try? fm.removeItem(at: old) } }
    }

    private func pendingFiles() -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: pendingFolder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "txt" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    func pendingTexts() -> [String] {
        pendingFiles().compactMap { try? String(contentsOf: $0, encoding: .utf8) }
    }

    /// The message that goes to Support after the person's own: every pending report, oldest first; nil when none.
    func messageForSupport() -> String? {
        let texts = pendingTexts()
        guard !texts.isEmpty else { return nil }
        return "Antenna for iPhone, automatic report (\(texts.count)): crashes and hangs since the last one, stacks only.\n\n"
            + texts.joined(separator: "\n\n")
    }

    func markSent() {
        for f in pendingFiles() { try? FileManager.default.removeItem(at: f) }
    }

    // MARK: Summary

    /// What, when, which build, and the frames of the thread that crashed (or the main thread of a hang): each frame
    /// as its binary and offset, which our symbols turn back into code. Nothing of the person's.
    nonisolated static func summary(_ d: AppDiagnostic) -> String {
        let f = ISO8601DateFormatter()
        var head = "\(d.kind) · build \(d.build) · \(f.string(from: d.at))"
        if let e = d.exceptionType { head += " · exception \(e)" }
        if let s = d.signal { head += " · signal \(s)" }
        if let r = d.reason, !r.isEmpty { head += " · \(r.prefix(160))" }
        if let h = d.hangSeconds { head += String(format: " · %.1f s", h) }
        let frames = Self.frames(d.stackJSON)
        let shown = frames.prefix(Self.framesShown).enumerated().map { "  \($0.offset) \($0.element)" }
        return ([head] + shown + (frames.count > Self.framesShown ? ["  … \(frames.count - Self.framesShown) more"] : []))
            .joined(separator: "\n")
    }

    /// The frames of the attributed thread (the crashed one; else the first), outermost last, from MetricKit's call
    /// stack tree: `binaryName + offset` (the address when there is no binary).
    nonisolated static func frames(_ json: Data) -> [String] {
        guard let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let stacks = root["callStacks"] as? [[String: Any]], !stacks.isEmpty else { return [] }
        let stack = stacks.first { ($0["threadAttributed"] as? Bool) == true } ?? stacks[0]
        var out: [String] = []
        var level = stack["callStackRootFrames"] as? [[String: Any]] ?? []
        while let frame = level.first {
            let name = frame["binaryName"] as? String
            let offset = (frame["offsetIntoBinaryTextSegment"] as? NSNumber)?.int64Value
            let address = (frame["address"] as? NSNumber)?.uint64Value
            if let name, let offset { out.append("\(name) + \(offset)") }
            else if let address { out.append(String(format: "0x%llx", address)) }
            level = frame["subFrames"] as? [[String: Any]] ?? []
        }
        return out
    }

    #if DEBUG || LIVE_HOOKS
    /// A crash on purpose, to check the path on a phone (its report comes at the next launch).
    static func crashNow() {
        let empty: [Int] = []
        _ = empty[1]
    }
    #endif
}

extension CrashReports: MXMetricManagerSubscriber {
    nonisolated func didReceive(_ payloads: [MXDiagnosticPayload]) {
        Task { @MainActor in self.take(payloads) }
    }
}
