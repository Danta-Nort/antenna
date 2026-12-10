// SPDX-License-Identifier: AGPL-3.0-only
// Recording a call with everyone's consent (CONTROL §43, PROTOCOL §26.8, D-176; experimental), ported from the Flutter
// app's lib/state/recording.dart. The daemon decides: who agreed, when recording runs, the outcome after the call (all
// or nothing). This follows the daemon's `recording` events: it starts this device's recorder (CallRecorder.swift)
// only while the daemon says `recording`, stops it on anything else, answers an ask this device cannot record with
// "cannot", and holds what the screens show: the question, the indicator, a short notice, the choice after the call and
// the one video made of both sides' files (RecordingAlign.swift, then the Flutter app's composer).

import Foundation
import Observation

/// What one second of recording takes, roughly: 1080p HEVC at about 4 GB an hour, audio far less (RECORDING §2).
let recordBytesPerSecondVideo: Int64 = 4 * 1000 * 1000 * 1000 / 3600
let recordBytesPerSecondAudio: Int64 = 24 * 1000
/// Below this many minutes of free space the app does not start a recording, and does not agree to one.
let recordMinMinutes: Int64 = 2
/// With less free space than this many seconds of recording, the recording stops for everyone while the files can
/// still be finished cleanly.
let recordStopSeconds: Int64 = 60

/// A short line the call screen shows for a few seconds.
enum RecordNotice: Equatable, Sendable {
    case declined, cannot, noAnswer, withdrawn, noSpace, failed, stoppedByContact, unavailableHere
    /// This device stopped the recording for everyone: its storage was almost full.
    case full
    /// This device stopped the recording for everyone: its recorder stopped writing.
    case broke

    func text(name: String) -> String {
        switch self {
        case .declined: tr("recordNoticeDeclined", ["name": name])
        case .cannot: tr("recordNoticeCannot")
        case .noAnswer: tr("recordNoticeNoAnswer")
        case .withdrawn: tr("recordNoticeWithdrawn")
        case .noSpace: tr("recordNoticeNoSpace")
        case .failed: tr("recordNoticeFailed")
        case .stoppedByContact: tr("recordNoticeStopped")
        case .unavailableHere: tr("recordNoticeUnavailableHere", ["name": name])
        case .full: tr("recordNoticeFull")
        case .broke: tr("recordNoticeBroke")
        }
    }
}

/// The recordings' state the screens read.
@MainActor
@Observable
final class CallRecordings {
    /// This device's recorder; `nil`: it cannot record itself (an ask is answered "cannot").
    @ObservationIgnored var recorder: CallRecorder?
    /// The recordings the daemon reported, by call ID (newest state).
    var byCall: [String: RecordingInfo] = [:]
    /// What the call screen says for a moment, and about which call.
    var notice: RecordNotice?
    var noticeCall: String?
    /// Minutes of recording this device's free space allows: measured on an ask or a yes, then every 10 s while it records.
    var minutesLeft: Int64?
    /// Recordings being composed now, the videos made (call ID → path), and those that could not be made.
    var composing: Set<String> = []
    var composed: [String: String] = [:]
    var composeFailed: Set<String> = []
    /// Choices after the call the person put aside (the chat's Decide brings them back).
    var choiceAside: Set<String> = []

    @ObservationIgnored var capturingCall: String?
    @ObservationIgnored var finishing: Task<Void, Never>?
    @ObservationIgnored var spaceTimer: Task<Void, Never>?
    @ObservationIgnored var noticeTimer: Task<Void, Never>?
    /// Why this device stopped a recording itself, by call: the note shown instead of "Recording stopped".
    @ObservationIgnored var ownStop: [String: RecordNotice] = [:]
    /// Timings (tests shorten them).
    @ObservationIgnored var spaceEvery: Duration = .seconds(10)
    @ObservationIgnored var noticeFor: Duration = .seconds(6)
    /// The sample rate the microphones are read at for alignment: enough for the speech envelope, light on memory.
    static let alignRate = 8000

    static func bytesPerSecond(_ video: Bool) -> Int64 { video ? recordBytesPerSecondVideo : recordBytesPerSecondAudio }

    /// The same files by link, announced name and exact size, and by offer: the chat shows them as the recording's.
    var fileIds: Set<String> { Set(byCall.values.flatMap { $0.tracks.compactMap(\.file) }) }

    /// The recordings with one contact that still mean something (waiting, being exchanged, ready, discarded).
    func with(_ linkId: String) -> [RecordingInfo] {
        byCall.values.filter { $0.linkId == linkId && $0.phase != "declined" && $0.phase != "asking" }
            .sorted { $0.askedMs > $1.askedMs }
    }
}

extension CallManager {
    // MARK: what the screens read

    /// The recording of the call on this device, if any.
    var liveRecording: RecordingInfo? {
        guard let id = activeCall?.id else { return nil }
        return recordings.byCall[id]
    }

    /// The call may be recorded now: the daemon allows it, this device records, the call runs, nothing is asked yet.
    var canAskRecording: Bool {
        guard let c = activeCall, !c.over, c.stage == .connected, c.canRecord, recordings.recorder != nil else { return false }
        guard let r = liveRecording else { return true }
        return r.phase == "declined"
    }

    /// The contact's question that waits for this person's answer.
    var recordQuestion: RecordingInfo? {
        guard let r = liveRecording, !r.byMe, r.phase == "asking", r.answered == nil else { return nil }
        return r
    }

    /// A recording whose choice after the call waits for this person, once no call runs.
    var recordChoice: RecordingInfo? {
        if let c = activeCall, !c.over { return nil }
        return recordings.byCall.values.filter { $0.phase == "stopped" && $0.mine == nil && !recordings.choiceAside.contains($0.call) }
            .sorted { $0.askedMs > $1.askedMs }.first
    }

    /// This side's own recording: how long and how many bytes (the choice after the call shows them).
    func ownRecordingSize(_ r: RecordingInfo) -> (seconds: Int, bytes: Int64) {
        let ms = Int64(r.stoppedMs ?? 0) - Int64(r.startedMs ?? 0)
        var bytes: Int64 = 0
        if let dir = r.dir {
            for name in ["video.mov", "audio.m4a", "timing.json"] {
                let p = (dir as NSString).appendingPathComponent("mine/\(name)")
                if let s = (try? FileManager.default.attributesOfItem(atPath: p))?[.size] as? NSNumber {
                    bytes += s.int64Value
                }
            }
        }
        return (Int(max(0, ms) / 1000), bytes)
    }

    // MARK: the daemon's events

    /// After an unlock or a resume: what the daemon holds.
    func refreshRecordings() async {
        guard let list = try? await core.recordings() else { return }
        for r in list {
            recordings.byCall[r.call] = r
            composeWhenReady(r)
        }
    }

    /// Starts following this device's screen capture (once).
    func watchScreenCapture() {
        guard let rec = recordings.recorder, rec.onScreen == nil else { return }
        rec.onScreen = { [weak self] captured in
            guard let self, let c = self.activeCall, let id = c.id, !c.over else { return }
            let core = self.core
            Task { try? await core.recordScreen(call: id, captured: captured) }
        }
    }

    /// A `recording` event (or reply).
    func onRecording(_ r: RecordingInfo) {
        let state = recordings
        let before = state.byCall[r.call]
        state.byCall[r.call] = r
        if logStats, before?.phase != r.phase || before?.complete != r.complete {
            NSLog("antenna live: recording %@%@ %@", r.phase, r.complete ? " complete" : "", r.reason ?? "")
        }
        let mine = activeCall?.id == r.call
        if mine { activeCall?.recording = r }
        // Capture follows the daemon, never the other way round
        if r.capturing, r.dir != nil, state.capturingCall == nil, state.recorder != nil {
            startCapture(r)
        } else if !r.capturing, state.capturingCall == r.call {
            stopCapture(r)
        }
        if mine, r.phase == "asking", !r.byMe, r.answered == nil, state.recorder == nil {
            // This device cannot record itself: answered for the person, who is told why
            let core = self.core
            Task { [weak self] in
                if let reply = try? await core.recordConsent(call: r.call, allow: false, video: nil, cannot: true) {
                    self?.onRecording(reply)
                }
            }
            notice(r.call, .unavailableHere)
        }
        // This side's own Cancel needs no note
        if mine, r.phase == "declined", before?.phase == "asking", r.byMe, r.reason != "withdrawn" {
            notice(r.call, r.reason == "contact_cannot" ? .cannot : r.reason == "no_answer" ? .noAnswer : .declined)
        }
        if mine, r.phase == "declined", before?.phase == "asking", !r.byMe, r.reason == "withdrawn" {
            notice(r.call, .withdrawn)
        }
        if mine, r.phase == "stopped", before?.phase == "recording" {
            notice(r.call, state.ownStop.removeValue(forKey: r.call) ?? .stoppedByContact)
        }
        composeWhenReady(r)
    }

    // MARK: the person's actions

    /// Record: the daemon asks the contact (voice, and the camera in a video call).
    func askToRecord() async {
        guard canAskRecording, let c = activeCall, let id = c.id, let rec = recordings.recorder else { return }
        if let free = rec.freeBytes() {
            recordings.minutesLeft = free / CallRecordings.bytesPerSecond(c.video) / 60
            if recordings.minutesLeft! < recordMinMinutes {
                notice(id, .noSpace)
                return
            }
        }
        do {
            onRecording(try await core.recordAsk(call: id, video: c.video))
        } catch {
            notice(id, .failed)
        }
    }

    /// The answer to the contact's question. A yes needs room for a few minutes here: without it this device answers
    /// that it cannot record, and this person is told why.
    func answerRecording(allow: Bool) async {
        guard let q = recordQuestion else { return }
        if allow, let rec = recordings.recorder, let free = rec.freeBytes() {
            recordings.minutesLeft = free / CallRecordings.bytesPerSecond(q.video) / 60
            if recordings.minutesLeft! < recordMinMinutes {
                notice(q.call, .noSpace)
                if let reply = try? await core.recordConsent(call: q.call, allow: false, video: nil, cannot: true) {
                    onRecording(reply)
                }
                return
            }
        }
        if let reply = try? await core.recordConsent(call: q.call, allow: allow, video: q.video ? allow : nil) {
            onRecording(reply)
        }
    }

    /// Stops the recording (or withdraws the ask) for everyone.
    func stopRecording() async {
        guard let r = liveRecording, r.phase == "recording" || r.phase == "asking" else { return }
        if let reply = try? await core.recordStop(call: r.call) { onRecording(reply) }
    }

    /// The choice after the call. "Send" waits until this device finished writing its files.
    func decideRecording(_ call: String, send: Bool) async {
        if send { await recordings.finishing?.value }
        if let reply = try? await core.recordDecide(call: call, send: send) { onRecording(reply) }
    }

    /// The person closed the choice without choosing: it waits in the chat (the 7 days run on).
    func putRecordChoiceAside(_ call: String) { recordings.choiceAside.insert(call) }
    func bringRecordChoiceBack(_ call: String) { recordings.choiceAside.remove(call) }

    /// Deletes a finished recording on this device (the contact keeps theirs).
    func deleteRecording(_ call: String) async {
        guard let left = try? await core.recordDelete(call: call) else { return }
        recordings.byCall[call] = nil
        for r in left { recordings.byCall[r.call] = r }
    }

    // MARK: capture

    private func notice(_ call: String, _ n: RecordNotice) {
        let state = recordings
        state.notice = n
        state.noticeCall = call
        state.noticeTimer?.cancel()
        let wait = state.noticeFor
        state.noticeTimer = Task { [weak state] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled, let state, state.noticeCall == call else { return }
            state.notice = nil
        }
    }

    private func startCapture(_ r: RecordingInfo) {
        let state = recordings
        guard let rec = state.recorder, let dir = r.dir else { return }
        state.capturingCall = r.call
        do {
            try rec.start(dir: dir, video: r.video)
        } catch {
            // The camera or microphone would not record: stop for everyone rather than record one side only
            state.capturingCall = nil
            notice(r.call, .failed)
            let core = self.core
            Task { [weak self] in if let reply = try? await core.recordStop(call: r.call) { self?.onRecording(reply) } }
            return
        }
        // A side that stops recording in the middle stops it for everyone (one side only is no recording, D-176)
        rec.onFailed = { [weak self] in self?.stopForEveryone(r.call, .broke) }
        let every = state.spaceEvery
        state.spaceTimer = Task { [weak self] in
            while !Task.isCancelled {
                self?.checkSpace(r.call, video: r.video)
                try? await Task.sleep(for: every)
            }
        }
    }

    private func unwatchCapture() {
        recordings.spaceTimer?.cancel()
        recordings.spaceTimer = nil
        recordings.recorder?.onFailed = nil
    }

    /// The free space while this device records: the minutes left, and the stop before the storage is full.
    private func checkSpace(_ call: String, video: Bool) {
        let state = recordings
        guard let rec = state.recorder, state.capturingCall == call, let free = rec.freeBytes() else { return }
        state.minutesLeft = free / CallRecordings.bytesPerSecond(video) / 60
        if free < CallRecordings.bytesPerSecond(video) * recordStopSeconds { stopForEveryone(call, .full) }
    }

    /// This device cannot go on recording: the daemon stops it for everyone, and this person reads why.
    private func stopForEveryone(_ call: String, _ why: RecordNotice) {
        let state = recordings
        guard state.capturingCall == call, state.ownStop[call] == nil else { return }
        unwatchCapture()
        state.ownStop[call] = why
        notice(call, why)
        let core = self.core
        Task { [weak self] in
            if let reply = try? await core.recordStop(call: call) {
                self?.onRecording(reply)
            } else {
                self?.recordings.ownStop[call] = nil
            }
        }
    }

    private func stopCapture(_ r: RecordingInfo) {
        let state = recordings
        state.capturingCall = nil
        unwatchCapture()
        guard let rec = state.recorder else { return }
        let clock = r.clockInMs
        let live = logStats
        state.finishing = Task {
            await rec.stop(clockInMs: clock)
            if live, let dir = r.dir { Self.logFiles((dir as NSString).appendingPathComponent("mine")) }
        }
    }

    /// The session ended: nothing keeps recording.
    func clearRecordings() async {
        let state = recordings
        if state.capturingCall != nil {
            state.capturingCall = nil
            unwatchCapture()
            await state.recorder?.stop(clockInMs: nil)
        }
        state.noticeTimer?.cancel()
        state.byCall = [:]
        state.notice = nil
    }

    // MARK: the one video

    /// Once everyone's recording is here, the one video is made by itself (RECORDING §4: every device composes the same
    /// video); one made before (a restart) is found on disk. A failed one waits for the chat's Make the video.
    private func composeWhenReady(_ r: RecordingInfo) {
        let state = recordings
        guard r.phase == "sending", r.complete, let dir = r.dir, state.recorder != nil else { return }
        if state.composed[r.call] != nil || state.composing.contains(r.call) || state.composeFailed.contains(r.call) { return }
        for name in ["call.mov", "call.m4a"] {
            let p = (dir as NSString).appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: p) {
                state.composed[r.call] = p
                return
            }
        }
        Task { await makeRecordingVideo(r.call) }
    }

    /// One side's files: its media and its timing.
    struct RecordingSide: Sendable {
        var media: String
        var startWallMs: Int64
        var clockInMs: Int64?
    }

    nonisolated static func side(_ d: String) -> RecordingSide? {
        let fm = FileManager.default
        let video = (d as NSString).appendingPathComponent("video.mov")
        let audio = (d as NSString).appendingPathComponent("audio.m4a")
        let media = fm.fileExists(atPath: video) ? video : fm.fileExists(atPath: audio) ? audio : nil
        guard let media else { return nil }
        var start: Int64 = 0
        var clock: Int64?
        // No timing: the files' own start (alignment falls back to the microphones, or none)
        if let data = fm.contents(atPath: (d as NSString).appendingPathComponent("timing.json")),
           let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            start = (j["start_wall_ms"] as? NSNumber)?.int64Value ?? 0
            clock = (j["clock_in_ms"] as? NSNumber)?.int64Value
        }
        return RecordingSide(media: media, startWallMs: start, clockInMs: clock)
    }

    /// Where the right side starts on the left side's timeline: the clocks, then the microphones (RECORDING §4).
    nonisolated static func placement(left: RecordingSide, right: RecordingSide, pcmLeft: [Float]?, pcmRight: [Float]?)
        -> Double
    {
        let rtt = left.clockInMs.flatMap { l in right.clockInMs.map { l + $0 } }
        func timing(_ s: RecordingSide) -> RecordingAlign.Timing {
            var samples: [RecordingAlign.ClockSample] = []
            if let c = s.clockInMs, let rtt { samples.append(.init(localMs: Double(c), remoteMs: 0, rttMs: Double(rtt))) }
            return RecordingAlign.Timing(startWallMs: s.startWallMs, samples: samples)
        }
        return RecordingAlign.align(a: timing(left), b: timing(right), pcmA: pcmLeft, pcmB: pcmRight,
                                    sampleRate: CallRecordings.alignRate, twoWay: true).deltaMs
    }

    /// Makes the one video of a recording both sides sent: the side that asked on the left on every device (the same
    /// layout from the same files), placed on one timeline from the clocks and then the microphones.
    func makeRecordingVideo(_ call: String) async {
        let state = recordings
        guard let r = state.byCall[call], let rec = state.recorder, let dir = r.dir, r.complete,
              !state.composing.contains(call) else { return }
        state.composing.insert(call)
        state.composeFailed.remove(call)
        defer { state.composing.remove(call) }
        guard let mine = Self.side((dir as NSString).appendingPathComponent("mine")),
              let theirs = Self.side((dir as NSString).appendingPathComponent("theirs")) else {
            state.composeFailed.insert(call)
            return
        }
        let (left, right) = r.byMe ? (mine, theirs) : (theirs, mine)
        let pcmL = await rec.pcm(left.media, rate: CallRecordings.alignRate, seconds: 600)
        let pcmR = await rec.pcm(right.media, rate: CallRecordings.alignRate, seconds: 600)
        let delta = await Task.detached(priority: .userInitiated) {
            Self.placement(left: left, right: right, pcmLeft: pcmL, pcmRight: pcmR)
        }.value
        do {
            let made = try await rec.compose(dir: dir, left: left.media, right: right.media, deltaMs: delta)
            state.composed[call] = made
            if logStats {
                NSLog("antenna live: recording composed %@ delta %.1f ms", (made as NSString).lastPathComponent, delta)
                Self.logFiles(dir)
            }
        } catch {
            state.composeFailed.insert(call)
            if logStats { NSLog("antenna live: recording compose failed: %@", error.localizedDescription) }
        }
    }

    /// The live test: a folder's files with their sizes (no paths, no names of people).
    nonisolated static func logFiles(_ dir: String) {
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: dir))?.sorted() ?? [] {
            let size = ((try? fm.attributesOfItem(atPath: (dir as NSString).appendingPathComponent(name)))?[.size]
                as? NSNumber)?.int64Value ?? -1
            NSLog("antenna live: recording file %@ %lld", name, size)
        }
    }

    /// The separate full-quality files of both sides, to the share sheet (for an editor).
    func exportRecordingTracks(_ call: String) {
        guard let dir = recordings.byCall[call]?.dir, let rec = recordings.recorder else { return }
        var paths: [String] = []
        for side in ["mine", "theirs"] {
            for name in ["video.mov", "audio.m4a", "timing.json"] {
                let p = (dir as NSString).appendingPathComponent("\(side)/\(name)")
                if FileManager.default.fileExists(atPath: p) { paths.append(p) }
            }
        }
        rec.share(paths)
    }

    /// The composed video of a recording, to share.
    func shareRecordingVideo(_ call: String) {
        guard let p = recordings.composed[call] else { return }
        recordings.recorder?.share([p])
    }
}
