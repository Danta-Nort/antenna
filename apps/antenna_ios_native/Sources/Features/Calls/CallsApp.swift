// SPDX-License-Identifier: AGPL-3.0-only
// How the app shell turns calls on: `CallManager.shared.configureForApp(core:)`. Over the real core: WebRTC (1:1 and
// group), CallKit, Picture in Picture, the ring's alarm, the group calls' frame keys from the core in this process
// (`antenna_mobile_group_call_key`, D-203), the recorder of a consented recording, the VoIP push's CallKit host, and
// the chat header's call buttons (`.chatStartCall`). Over the fake core (`-core fake`): the stand-in engine and the
// demo of CallsDemo.swift, no CallKit (the app's own screens ring, so UI tests see them).

import Foundation
import UIKit
import UserNotifications

extension CallManager {
    func configureForApp(core: any CoreCalling) {
        listenToChat()
        let book = self.book
        Task {
            await book.load(core)
            await book.follow(core)
        }
        if core is FakeCore {
            startDemo(core: core)
            return
        }
        let ring = RingerAlerts()
        rings.alerts = ring
        rings.nameOf = { [weak self] in self?.names[$0] }
        // The live test on a simulator: the app's own screens ring (no CallKit, no Picture in Picture), the microphone
        // starts off, and the calls' statistics go to the log
        let args = ProcessInfo.processInfo.arguments
        let live = args.contains("-live-calls")
        // `-live-call-stats` alone: the statistics and the audio route in the log, with CallKit and Picture in Picture
        logStats = live || args.contains("-live-call-stats")
        #if DEBUG || LIVE_HOOKS
        if LiveLogFile.on { logStats = true }
        #endif
        startMuted = live
        // The live test's own relay (`id|url|secret`), added once like a build's relay (calls are relay only, D-189)
        if live, let i = args.firstIndex(of: "-live-call-relay"), i + 1 < args.count { builtInCallRelay = args[i + 1] }
        configure(core: core, engine: WebRTCCallEngine(), system: live ? nil : CallKitSystem(),
                  pip: live ? nil : SystemCallPip(), groupEngine: WebRTCGroupCallEngine(),
                  groupKeys: EmbeddedGroupCallKeys(antenna_mobile_group_call_key))
        // This device records itself for a recording everyone agreed to (CallRecorder.swift), behind its switch
        if CallRecordingSwitch.on {
            recordings.recorder = LocalCallRecorder.shared
            watchScreenCapture()
        }
        // The node for a call while the app is in the background or locked (CoreHost's call hold): a call keeps the
        // node from parking, a VoIP push opens it, an answer waits for it, the call's end lets it park
        let host = CoreHost.shared
        host.parkHeld = { [weak self] in self?.holdsNode ?? false }
        host.callSessionOpened = { [weak self] in await self?.refreshRinging() }
        host.postNotice = { NativeCallKitHost.postNotice($0) }
        callNeedsCore = { await CoreHost.shared.coreForCall() }
        callOver = { CoreHost.shared.endCallHold() }
        CallPushHandler.start(host: NativeCallKitHost.shared)
        Task { await refresh() }
        #if DEBUG || LIVE_HOOKS
            if args.contains("-live-group-dir") { Task { await LiveGroupCall.run(self, core: core) } }
        #endif
    }

    /// The conversation header's phone and camera buttons (ConversationView posts `.chatStartCall`).
    private func listenToChat() {
        if chatObserver != nil { return }
        chatObserver = NotificationCenter.default.addObserver(forName: .chatStartCall, object: nil, queue: .main) {
            [weak self] note in
            guard let c = note.object as? Conversation else { return }
            let video = note.userInfo?["video"] as? Bool ?? false
            MainActor.assumeIsolated {
                guard let self else { return }
                switch c {
                case .contact(let id, let name, _):
                    if self.names[id] == nil, !name.isEmpty { self.names[id] = name }
                    Task { await self.start(contactID: id, video: video) }
                case .group(let id, let name, _):
                    if self.group.groupNames[id] == nil { self.group.groupNames[id] = name }
                    Task { await self.startGroup(groupID: id, video: video) }
                }
            }
        }
    }
}

/// The native app's side of a VoIP push (D-209): its core runs in this process, so a pushed call is read by the same
/// run the notification extension uses (AntennaNotices, AntennaShared.swift) and its notifications posted the same way.
/// The PushKit token is kept for the push registration (AntennaPush of the core area reads `voipToken`).
@MainActor
final class NativeCallKitHost: AntennaCallKitHost {
    static let shared = NativeCallKitHost()
    static let voipTokenChanged = Notification.Name("antenna.calls.voipToken")

    private(set) var voipToken = ""

    var appListening: Bool { true }
    func bootInBackground() {}

    func voipToken(_ hex: String) {
        voipToken = hex
        NotificationCenter.default.post(name: Self.voipTokenChanged, object: hex)
    }

    func callPushed(_ id: String?) {
        // The node opens for the call (a parked one resumes, a locked one opens a calls-only session) and stays open
        // while the call rings; the app's own node then reads the ring (CallManager follows `call`)
        Task {
            await CoreHost.shared.holdForCallPush()
            await CallManager.shared.refreshRinging()
        }
    }

    func callsGone() { CoreHost.shared.endCallHold() }
    func audioDeactivated() {}

    nonisolated func readForPush(deadlineMs: Int64) -> AntennaPushRead {
        // This process's node holds the data folder (the app runs, or a push launched it and the core started): the
        // extension's run cannot open it, so the app's own node reads the call (`busy`: CallKit waits for `incoming`)
        if EmbeddedCore.shared.holdsFolder {
            NSLog("antenna calls: voip read by the app's own node")
            return AntennaPushRead(outcome: "busy", ringing: [], missed: false, post: { _ in }, postOpenApp: {})
        }
        let run = AntennaNotices.run(deadlineMs: deadlineMs)
        let isRing: (AntennaNotices.Notice) -> Bool = { $0.kind == "call" && ($0.id?.count ?? 0) == 32 }
        let rings = run.notices.filter(isRing).compactMap { n in
            n.id.map { AntennaPushRead.Ring(id: $0, title: n.title, video: n.video) }
        }
        let notices = run.notices
        return AntennaPushRead(
            outcome: run.outcome, ringing: rings, missed: notices.contains { $0.kind == "missed_call" },
            post: { withRings in Self.post(withRings ? notices : notices.filter { !isRing($0) }) },
            postOpenApp: {
                Self.post([AntennaNotices.Notice(title: nil, kind: "call", text: nil, thread: nil, level: "time_sensitive",
                                                 id: nil, video: false)])
            })
    }

    /// A message the calls-only session read while the phone is locked (CONTROL §50 `notice`): posted as the
    /// extension would have.
    nonisolated static func postNotice(_ n: CoreValue) {
        let notice = AntennaNotices.Notice(
            title: n["title"]?.string, kind: n["kind"]?.string, text: n["text"]?.string, thread: n["thread"]?.string,
            level: n["level"]?.string ?? "active", id: n["id"]?.string, video: n["video"]?.bool ?? false,
            group: n["group"]?.string, agent: n["agent"]?.string, name: n["name"]?.string,
            durationMs: n["duration_ms"]?.int.map { Int($0) }, videoNote: n["video_note"]?.bool ?? false)
        post([notice])
    }

    nonisolated private static func post(_ notices: [AntennaNotices.Notice]) {
        let center = UNUserNotificationCenter.current()
        for n in notices {
            if n.kind == "missed_call", let id = n.id, let u = AntennaCallKit.uuid(id) { AntennaCallKit.takeAwayRinging(u) }
            let c = AntennaNotices.content(for: n, base: UNMutableNotificationContent())
            center.add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
        }
    }
}
