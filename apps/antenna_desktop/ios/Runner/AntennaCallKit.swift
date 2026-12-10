// SPDX-License-Identifier: AGPL-3.0-only
// Calls through CallKit (D-157, CALLS.md §2.5, C3), Flutter-free: shared by the Flutter app (AntennaCalls.swift, the
// `antenna/calls` channel adapter) and the native iPhone app (apps/antenna_ios_native, CallKitSystem.swift). CallKit
// gives a call what the system gives a phone call: the ringtone and the full-screen incoming call (also over the lock
// screen), answering and ending from the system's screen, the green call indicator, Bluetooth and AirPods routing, and
// the audio session handed to WebRTC only when the system activates it (the Apple and WebRTC rule for CallKit:
// `useManualAudio`, then `audioSessionDidActivate`).
//
// The app's side calls `incoming`, `outgoing`, `connected`, `answer`, `end`, `ended`, `muted`, `ringback`, `facts`,
// `screen`; what the person does on the system's screen comes back through `AntennaCallKitListener` (answer, end, mute,
// reset). Calls stay out of the phone's Recents (`includesCallsInRecents = false`): who called whom stays in Antenna.
//
// A call to a phone whose app sleeps or is closed (D-209, experimental): a VoIP push (PushKit) wakes the app, which
// reports a call to CallKit at once, before it knows who calls (iOS ends an app that does not, and stops its VoIP
// pushes after repeats); the caller is a neutral "Antenna" until the core's read of the mailboxes (the host's
// `readForPush`, the notification extension's run) finds the `call_ring`, and then has its name. The pushed call keeps
// its own CallKit UUID: when the app reports the same call (`incoming`), it is bound to that UUID instead of ringing
// twice, and an answer given before is passed on. No ringing call in the mailboxes (a late or repeated push, the caller
// already hung up): the pushed call ends at once. What only the app around it knows (booting in the background, the
// push token, posting the read's notifications) is the `AntennaCallKitHost`'s.
//
// libwebrtc's RTCAudioSession is reached through the Objective-C runtime: the WebRTC framework is linked by the app
// (the flutter_webrtc package, or the native app's WebRTC package), and this file needs four of its members, not its
// module.
import AVFoundation
import CallKit
import Network
import PushKit
import UIKit
import UserNotifications

/// What the person does on the system's call screen, by the call's ID (32 hex).
@MainActor
protocol AntennaCallKitListener: AnyObject {
  func callKitAnswer(_ id: String)
  func callKitEnd(_ id: String)
  func callKitMute(_ id: String, muted: Bool)
  func callKitReset()
}

/// One read of the mailboxes for a VoIP push, as the host's core run describes it.
struct AntennaPushRead {
  struct Ring {
    var id: String
    var title: String?
    var video: Bool
  }
  /// `done`, `busy`, `none`, `locked`, …: the core run's outcome.
  var outcome: String
  /// Calls that ring in the mailboxes (ID 32 hex).
  var ringing: [Ring]
  /// The read posted or will post a missed call.
  var missed: Bool
  /// Posts the read's notifications: with `rings`, the ringing calls' too (CallKit refused the call).
  var post: (_ rings: Bool) -> Void
  /// Posts "open Antenna to answer" (the core could not read who calls: locked).
  var postOpenApp: () -> Void
}

/// What only the app around CallKit knows.
@MainActor
protocol AntennaCallKitHost: AnyObject {
  /// The app's own side is up and follows the core's events (the Flutter engine's channel, the native app's core).
  var appListening: Bool { get }
  /// A VoIP push launched the app in the background: make what the app needs without a scene.
  func bootInBackground()
  /// The PushKit token (hex), or "" when it went.
  func voipToken(_ hex: String)
  /// The app should open its node for a pushed call (`nil`: whichever rings).
  func callPushed(_ id: String?)
  /// The last CallKit call is gone: a VoIP push's hold on the node ends (T-32).
  func callsGone()
  /// The call's audio session went: nothing else keeps the app awake now (T-32).
  func audioDeactivated()
  /// The core's read of the mailboxes, off the main thread, within `deadlineMs`.
  nonisolated func readForPush(deadlineMs: Int64) -> AntennaPushRead
}

@MainActor
final class AntennaCallKit: NSObject, CXProviderDelegate, CXCallObserverDelegate, PKPushRegistryDelegate {
  static let shared = AntennaCallKit()

  weak var listener: AntennaCallKitListener?
  weak var host: AntennaCallKitHost?

  /// What the system itself holds of the call (connected, ended), for the device log: what decides its call pill.
  private let observer = CXCallObserver()

  private let controller = CXCallController()
  private lazy var provider: CXProvider = {
    let config = CXProviderConfiguration()
    config.supportsVideo = true
    config.maximumCallGroups = 1
    config.maximumCallsPerCallGroup = 1
    config.supportedHandleTypes = [.generic]
    config.includesCallsInRecents = false
    let p = CXProvider(configuration: config)
    p.setDelegate(self, queue: nil)
    return p
  }()

  /// Ids the app's own buttons ended, so the delegate does not tell the app again what it already did.
  private var endedByApp = Set<UUID>()

  /// A call a VoIP push reported to CallKit before the core knew which call it is (D-209), by its CallKit UUID: the
  /// call's ID once found, whether the app reported it too (`taken`), and an answer given before that.
  private struct Pushed {
    var call: String?
    var taken = false
    var answered = false
  }
  private var pushed: [UUID: Pushed] = [:]
  /// The CallKit UUID of a call that rang through a VoIP push, by the call's ID (32 hex).
  private var alias: [String: UUID] = [:]
  /// The calls CallKit has from this app and that have not ended.
  private var live = Set<UUID>()
  private var voip: PKPushRegistry?

  private let ringbackTone = AntennaRingback()
  private let callScreen = AntennaCallScreen()

  /// CallKit's audio session for a call is active: its audio keeps the app awake in the background.
  private(set) var audioActive = false
  private let network = AntennaNetworkKind()

  /// Starts watching the system's calls and the network kind; the provider is made.
  func start() {
    observer.setDelegate(self, queue: nil)
    network.start()
    _ = provider
  }

  nonisolated func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
    NSLog("antenna calls: system call %@%@%@", call.isOutgoing ? "outgoing" : "incoming",
          call.hasConnected ? " connected" : "", call.hasEnded ? " ended" : "")
  }

  /// The UUID CallKit has for a call: a call that rang through a VoIP push keeps its own (D-209).
  private func callUUID(_ id: String) -> UUID? {
    guard let own = Self.uuid(id) else { return nil }
    return alias[id] ?? own
  }

  // MARK: the app's side

  /// A call rings here; an error when the system refused it (Do Not Disturb, a blocked caller, its own limits).
  func incoming(_ id: String, name: String, video: Bool) async -> Error? {
    guard let uuid = callUUID(id) else { return Self.badId }
    NSLog("antenna calls: incoming%@", video ? " (video)" : "")
    Self.takeAwayRinging(Self.uuid(id) ?? uuid)
    // The call already rings through its VoIP push (D-209): that CallKit call is this one, with its name now
    if let pushedUUID = alias[id] ?? pushed.first(where: { $0.value.call == nil })?.key {
      take(pushedUUID, id: id, name: name, video: video)
      return nil
    }
    let update = CXCallUpdate()
    update.remoteHandle = CXHandle(type: .generic, value: name)
    update.localizedCallerName = name
    update.hasVideo = video
    update.supportsHolding = false
    update.supportsGrouping = false
    update.supportsUngrouping = false
    update.supportsDTMF = false
    Self.manualAudio(true)
    return await withCheckedContinuation { cont in
      provider.reportNewIncomingCall(with: uuid, update: update) { error in
        Task { @MainActor in
          if let error = error {
            let e = error as NSError
            NSLog("antenna calls: the system refused the call: %@ %ld", e.domain, e.code)
            // The app's screen still rings.
            Self.manualAudio(false)
          } else {
            self.live.insert(uuid)
          }
          cont.resume(returning: error)
        }
      }
    }
  }

  func outgoing(_ id: String, name: String, video: Bool) async -> Error? {
    guard let uuid = callUUID(id) else { return Self.badId }
    return await request(CXStartCallAction(call: uuid, handle: CXHandle(type: .generic, value: name)), video: video)
  }

  func connected(_ id: String) {
    guard let uuid = callUUID(id) else { return }
    ringbackTone.stop()
    provider.reportOutgoingCall(with: uuid, connectedAt: nil)
  }

  /// The app's Accept: the system answers and then tells the listener.
  func answer(_ id: String) async -> Error? {
    guard let uuid = callUUID(id) else { return Self.badId }
    return await request(CXAnswerCallAction(call: uuid), video: false)
  }

  /// The app's Decline or End (the listener is not told).
  func end(_ id: String) async -> Error? {
    guard let uuid = callUUID(id) else { return Self.badId }
    endedByApp.insert(uuid)
    forget(uuid)
    return await request(CXEndCallAction(call: uuid), video: false)
  }

  /// The call ended elsewhere (the contact, the daemon, a failure).
  func ended(_ id: String, reason: String?) {
    guard let uuid = callUUID(id) else { return }
    ringbackTone.stop()
    endedByApp.insert(uuid)
    forget(uuid)
    provider.reportCall(with: uuid, endedAt: nil, reason: Self.reason(reason))
  }

  func muted(_ id: String, muted: Bool) async -> Error? {
    guard let uuid = callUUID(id) else { return Self.badId }
    return await request(CXSetMutedCallAction(call: uuid, muted: muted), video: false)
  }

  /// The outgoing call's ringback tone, played in the call's audio session once CallKit activates it (CALLS.md §2.8).
  func ringback(_ id: String, on: Bool) {
    guard let uuid = callUUID(id) else { return }
    if on { ringbackTone.want(uuid) } else { ringbackTone.stop() }
  }

  /// Auto-Lock held off in a video call or on the speaker, the proximity sensor at the ear.
  func screen(keepOn: Bool, proximity: Bool) {
    callScreen.set(keepOn: keepOn, proximity: proximity)
  }

  private static let badId = NSError(
    domain: "antenna.calls", code: 1, userInfo: [NSLocalizedDescriptionKey: "a call id of 32 hex digits"])

  /// The call rang as a notification while the app was closed (PROTOCOL §26.9, NotificationService.swift): CallKit
  /// rings it now, so that notification and the family alarm the extension may have scheduled go.
  nonisolated static func takeAwayRinging(_ uuid: UUID) {
    AntennaRingStop.stopAlarm(uuid)
    let hex = Self.hex(uuid)
    let center = UNUserNotificationCenter.current()
    center.getDeliveredNotifications { list in
      let ids = list.filter { ($0.request.content.userInfo["antenna_call"] as? String) == hex }.map {
        $0.request.identifier
      }
      if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
    }
  }

  private func request(_ action: CXCallAction, video: Bool) async -> Error? {
    if let start = action as? CXStartCallAction {
      start.isVideo = video
      Self.manualAudio(true)
    }
    return await withCheckedContinuation { cont in
      controller.request(CXTransaction(action: action)) { error in
        Task { @MainActor in
          if error != nil {
            if action is CXStartCallAction { Self.manualAudio(false) }
          } else if action is CXStartCallAction {
            self.live.insert(action.callUUID)
            self.provider.reportOutgoingCall(with: action.callUUID, startedConnectingAt: nil)
          }
          cont.resume(returning: error)
        }
      }
    }
  }

  // MARK: CXProviderDelegate

  nonisolated func providerDidReset(_ provider: CXProvider) {
    NSLog("antenna calls: provider reset")
    Task { @MainActor in
      self.audioActive = false
      self.ringbackTone.stop()
      Self.manualAudio(false)
      self.listener?.callKitReset()
    }
  }

  nonisolated func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
    action.fulfill()
  }

  nonisolated func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
    NSLog("antenna calls: system answer")
    let uuid = action.callUUID
    Task { @MainActor in
      // A pushed call the app does not have yet (D-209): the answer waits for it
      if var p = self.pushed[uuid], !p.taken {
        p.answered = true
        self.pushed[uuid] = p
        self.endIfNotTaken(uuid, after: 25, reason: .failed)
        return
      }
      self.listener?.callKitAnswer(self.callId(uuid))
    }
    action.fulfill()
  }

  nonisolated func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
    NSLog("antenna calls: system end")
    let uuid = action.callUUID
    Task { @MainActor in
      self.ringbackTone.stop()
      let id = self.callId(uuid)
      let known = self.pushed[uuid].map { $0.taken } ?? true
      self.forget(uuid)
      if self.endedByApp.remove(uuid) == nil && known {
        self.listener?.callKitEnd(id)
      }
      Self.manualAudio(false)
    }
    action.fulfill()
  }

  nonisolated func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
    let uuid = action.callUUID
    let muted = action.isMuted
    Task { @MainActor in self.listener?.callKitMute(self.callId(uuid), muted: muted) }
    action.fulfill()
  }

  nonisolated func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
    NSLog("antenna calls: audio session activated")
    Task { @MainActor in
      self.audioActive = true
      Self.webrtcAudio(activated: audioSession)
      self.ringbackTone.sessionActive(true)
    }
  }

  nonisolated func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
    NSLog("antenna calls: audio session deactivated")
    Task { @MainActor in
      self.audioActive = false
      self.ringbackTone.sessionActive(false)
      Self.webrtcAudio(deactivated: audioSession)
      // The call's audio kept the app awake: nothing else stands between the core and a suspension now (T-32)
      self.host?.audioDeactivated()
    }
  }

  // MARK: a call's VoIP push (D-209)

  /// The call's ID the app knows for a CallKit UUID.
  private func callId(_ uuid: UUID) -> String {
    pushed[uuid]?.call ?? Self.hex(uuid)
  }

  /// CallKit is done with this call. The last one gone ends a VoIP push's hold on the node at once (T-32).
  private func forget(_ uuid: UUID) {
    let had = live.remove(uuid) != nil
    if let id = pushed.removeValue(forKey: uuid)?.call { alias[id] = nil }
    if had && live.isEmpty { host?.callsGone() }
  }

  /// Registers for VoIP pushes at launch, so a push that launched the app is handed over.
  func startVoip() {
    guard voip == nil else { return }
    let r = PKPushRegistry(queue: .main)
    r.delegate = self
    r.desiredPushTypes = [.voIP]
    voip = r
    _ = provider
  }

  nonisolated func pushRegistry(
    _ registry: PKPushRegistry, didUpdate pushCredentials: PKPushCredentials, for type: PKPushType
  ) {
    guard type == .voIP else { return }
    let hex = pushCredentials.token.map { String(format: "%02x", $0) }.joined()
    Task { @MainActor in self.host?.voipToken(hex) }
  }

  nonisolated func pushRegistry(_ registry: PKPushRegistry, didInvalidatePushTokenFor type: PKPushType) {
    guard type == .voIP else { return }
    Task { @MainActor in self.host?.voipToken("") }
  }

  // The registry's queue is the main queue: CallKit hears of the call before this returns, as iOS requires.
  nonisolated func pushRegistry(
    _ registry: PKPushRegistry, didReceiveIncomingPushWith payload: PKPushPayload, for type: PKPushType,
    completion: @escaping () -> Void
  ) {
    guard type == .voIP else {
      completion()
      return
    }
    MainActor.assumeIsolated { self.voipPush(completion) }
  }

  /// A VoIP push, or a development build's debug hook: CallKit rings "Antenna" now, then the core reads the mailboxes
  /// for the call.
  func voipPush(_ completion: @escaping () -> Void) {
    NSLog("antenna calls: voip push")
    if !(host?.appListening ?? false) { host?.bootInBackground() }
    // CallKit already has a call from this app: the push is reported as that call, and nothing new rings
    if let current = live.first {
      provider.reportNewIncomingCall(with: current, update: CXCallUpdate()) { _ in completion() }
      return
    }
    let uuid = UUID()
    pushed[uuid] = Pushed()
    let update = CXCallUpdate()
    update.remoteHandle = CXHandle(type: .generic, value: "Antenna")
    update.localizedCallerName = "Antenna"
    update.hasVideo = false
    update.supportsHolding = false
    update.supportsGrouping = false
    update.supportsUngrouping = false
    update.supportsDTMF = false
    Self.manualAudio(true)
    provider.reportNewIncomingCall(with: uuid, update: update) { error in
      completion()
      Task { @MainActor in
        let reported = error == nil
        if let error = error {
          let e = error as NSError
          // Do Not Disturb, Focus or the system's limits: the read below shows the call as a notification (D-178)
          NSLog("antenna calls: the system refused the pushed call: %@ %ld", e.domain, e.code)
          self.pushed[uuid] = nil
          Self.manualAudio(false)
        } else {
          self.live.insert(uuid)
        }
        self.read(for: uuid, reported: reported)
      }
    }
  }

  /// The core's read of the mailboxes for a pushed call, off the main thread, under a background task.
  private func read(for uuid: UUID, reported: Bool) {
    guard let host else {
      end(uuid, reason: .failed)
      return
    }
    let app = UIApplication.shared
    let task = AntennaBackgroundTask(app, name: "antenna-voip")
    // 15 s at most; never past the background time less a margin: the run holds the data folder's lock (T-32)
    let left = app.backgroundTimeRemaining
    let deadlineMs: Int64 = left > 600 ? 15_000 : Int64(max(2, min(15, left - 8)) * 1000)
    DispatchQueue.global(qos: .userInitiated).async {
      let run = host.readForPush(deadlineMs: deadlineMs)
      Task { @MainActor in
        self.resolve(uuid, run, reported: reported)
        task.end()
      }
    }
  }

  private func resolve(_ uuid: UUID, _ run: AntennaPushRead, reported: Bool) {
    let ringing = run.ringing.filter { $0.id.count == 32 }
    NSLog("antenna calls: voip read %@, %ld ringing", run.outcome, ringing.count)
    // CallKit refused the call: everything shows as the notification extension would show it, the ring included
    guard reported else {
      run.post(true)
      if let id = ringing.first?.id { host?.callPushed(id) }
      return
    }
    run.post(false)
    guard let p = pushed[uuid] else { return }
    if p.taken || p.call != nil { return } // the app found the call first
    if let ring = ringing.first {
      let id = ring.id
      // The same call already rings as its own CallKit call: this one goes
      if let own = Self.uuid(id), live.contains(own) || (alias[id].map { $0 != uuid } ?? false) {
        end(uuid, reason: .remoteEnded)
        return
      }
      var b = p
      b.call = id
      pushed[uuid] = b
      alias[id] = uuid
      let update = CXCallUpdate()
      let name = ring.title ?? "Antenna"
      update.remoteHandle = CXHandle(type: .generic, value: name)
      update.localizedCallerName = name
      update.hasVideo = ring.video
      provider.reportCall(with: uuid, updated: update)
      host?.callPushed(id)
      // The caller rings for a minute at most; the app takes the call long before, or it never comes
      endIfNotTaken(uuid, after: 60, reason: .unanswered)
      return
    }
    switch run.outcome {
    case "done":
      // No call rings: the push was late or repeated, or the caller hung up
      end(uuid, reason: run.missed ? .unanswered : .remoteEnded)
    case "busy":
      // The app's own node holds the folder and reads the ring itself: its `incoming` takes this call
      host?.callPushed(nil)
      endIfNotTaken(uuid, after: 10, reason: .remoteEnded)
    case "none" where host?.appListening ?? false:
      // A build without the app group: only the app's node can read
      host?.callPushed(nil)
      endIfNotTaken(uuid, after: 10, reason: .remoteEnded)
    default:
      // Antenna is locked: the call goes, and a notification asks the person to open the app (D-178)
      end(uuid, reason: .failed)
      run.postOpenApp()
    }
  }

  /// The app reports a call that rang through a VoIP push: the pushed CallKit call is that call.
  private func take(_ uuid: UUID, id: String, name: String, video: Bool) {
    var p = pushed[uuid] ?? Pushed()
    p.call = id
    p.taken = true
    pushed[uuid] = p
    alias[id] = uuid
    let update = CXCallUpdate()
    update.remoteHandle = CXHandle(type: .generic, value: name)
    update.localizedCallerName = name
    update.hasVideo = video
    provider.reportCall(with: uuid, updated: update)
    if p.answered { listener?.callKitAnswer(id) }
  }

  /// Ends a pushed call the app has not taken within `seconds`: never a ghost call.
  private func endIfNotTaken(_ uuid: UUID, after seconds: Double, reason: CXCallEndedReason) {
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
      MainActor.assumeIsolated {
        guard let p = self.pushed[uuid], !p.taken else { return }
        self.end(uuid, reason: reason)
      }
    }
  }

  private func end(_ uuid: UUID, reason: CXCallEndedReason) {
    NSLog("antenna calls: the pushed call ends (%ld)", reason.rawValue)
    forget(uuid)
    provider.reportCall(with: uuid, endedAt: nil, reason: reason)
    Self.manualAudio(false)
  }

  // MARK: libwebrtc's audio session (RTCAudioSession, through the Objective-C runtime)

  private static func rtcAudioSession() -> NSObject? {
    guard let cls = NSClassFromString("RTCAudioSession") as? NSObject.Type,
      cls.responds(to: NSSelectorFromString("sharedInstance")),
      let shared = cls.perform(NSSelectorFromString("sharedInstance"))?.takeUnretainedValue() as? NSObject
    else { return nil }
    return shared
  }

  /// CallKit owns the session while a call is reported: WebRTC starts its audio only once the system activates it.
  private static func manualAudio(_ on: Bool) {
    guard let s = rtcAudioSession() else { return }
    s.setValue(on, forKey: "useManualAudio")
    if !on { s.setValue(true, forKey: "isAudioEnabled") }
  }

  private static func webrtcAudio(activated session: AVAudioSession) {
    guard let s = rtcAudioSession() else { return }
    _ = s.perform(NSSelectorFromString("audioSessionDidActivate:"), with: session)
    s.setValue(true, forKey: "isAudioEnabled")
  }

  private static func webrtcAudio(deactivated session: AVAudioSession) {
    guard let s = rtcAudioSession() else { return }
    _ = s.perform(NSSelectorFromString("audioSessionDidDeactivate:"), with: session)
    s.setValue(false, forKey: "isAudioEnabled")
  }

  // MARK: a failed call's report (CALLS.md §2.9): kinds and versions only

  func facts() -> [String: String] {
    var out = [
      "os": "iOS \(UIDevice.current.systemVersion)",
      "network": network.kind,
    ]
    if let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String { out["build"] = build }
    var u = utsname()
    uname(&u)
    let machine = withUnsafeBytes(of: &u.machine) { raw in
      String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
    }
    if !machine.isEmpty { out["device"] = machine }
    return out
  }

  // MARK: ids and reasons

  /// The call's id (16 bytes as 32 hex) is the CallKit UUID, so both sides name a call the same way.
  nonisolated static func uuid(_ hex: String) -> UUID? {
    guard hex.count == 32 else { return nil }
    var bytes = [UInt8]()
    var i = hex.startIndex
    while i < hex.endIndex {
      let j = hex.index(i, offsetBy: 2)
      guard let b = UInt8(hex[i..<j], radix: 16) else { return nil }
      bytes.append(b)
      i = j
    }
    let t = (
      bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7], bytes[8], bytes[9], bytes[10],
      bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
    )
    return UUID(uuid: t)
  }

  nonisolated static func hex(_ uuid: UUID) -> String {
    withUnsafeBytes(of: uuid.uuid) { $0.map { String(format: "%02x", $0) }.joined() }
  }

  static func reason(_ r: String?) -> CXCallEndedReason {
    switch r {
    case "no_answer": return .unanswered
    case "failed", "error": return .failed
    case "declined", "busy": return .declinedElsewhere
    default: return .remoteEnded
    }
  }
}

/// A background task for a short job, ended once (by the job or at its expiry).
@MainActor
final class AntennaBackgroundTask {
  private var id = UIBackgroundTaskIdentifier.invalid
  private let app: UIApplication

  init(_ app: UIApplication, name: String) {
    self.app = app
    id = app.beginBackgroundTask(withName: name) { [weak self] in
      MainActor.assumeIsolated { self?.end() }
    }
  }

  func end() {
    guard id != .invalid else { return }
    app.endBackgroundTask(id)
    id = .invalid
  }
}

/// The ringback tone of an outgoing call (CALLS.md §2.8): 425 Hz, 1 s on and 4 s off, the tone ITU-T E.180 lists for
/// most of the world's networks, generated here as PCM, so the app ships no sound file. It plays only inside the
/// call's audio session, after CallKit activates it, through the call's route, and it stops at the answer, the end, a
/// reset and a deactivation. Silent under UI tests (`-UITestsMuted YES` or `STILLBYTE_TEST_MUTED=1`): volume 0.
@MainActor
final class AntennaRingback {
  private var wanted: UUID?
  private var active = false
  private var player: AVAudioPlayer?

  private static var muted: Bool {
    UserDefaults.standard.bool(forKey: "UITestsMuted")
      || ProcessInfo.processInfo.environment["STILLBYTE_TEST_MUTED"] == "1"
  }

  func want(_ call: UUID) {
    wanted = call
    play()
  }

  func sessionActive(_ on: Bool) {
    active = on
    if on { play() } else { silence() }
  }

  func stop() {
    wanted = nil
    silence()
  }

  private func play() {
    guard wanted != nil, active, player == nil else { return }
    let session = AVAudioSession.sharedInstance()
    // WebRTC sets play-and-record when it takes the microphone; a session left in another category would follow the
    // ring/silent switch and could not share the route with the call.
    if session.category != .playAndRecord {
      try? session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth])
    }
    guard let p = try? AVAudioPlayer(data: Self.tone, fileTypeHint: AVFileType.wav.rawValue) else { return }
    p.numberOfLoops = -1
    p.volume = Self.muted ? 0 : 0.6
    p.prepareToPlay()
    p.play()
    player = p
  }

  private func silence() {
    player?.stop()
    player = nil
  }

  /// One 5 s cycle as a WAV file: 16 kHz mono 16-bit, 1 s of 425 Hz with 10 ms ramps (no clicks), then 4 s of silence.
  private static let tone: Data = {
    let rate = 16_000
    let on = rate
    let total = rate * 5
    let ramp = rate / 100
    var pcm = Data(capacity: total * 2)
    for i in 0..<total {
      var v: Int16 = 0
      if i < on {
        let env = min(1.0, Double(min(i, on - 1 - i)) / Double(ramp))
        v = Int16(sin(2 * Double.pi * 425 * Double(i) / Double(rate)) * env * 0.5 * Double(Int16.max))
      }
      withUnsafeBytes(of: v.littleEndian) { pcm.append(contentsOf: $0) }
    }
    var wav = Data()
    func u32(_ x: UInt32) { withUnsafeBytes(of: x.littleEndian) { wav.append(contentsOf: $0) } }
    func u16(_ x: UInt16) { withUnsafeBytes(of: x.littleEndian) { wav.append(contentsOf: $0) } }
    wav.append(contentsOf: Array("RIFF".utf8))
    u32(UInt32(36 + pcm.count))
    wav.append(contentsOf: Array("WAVEfmt ".utf8))
    u32(16)
    u16(1)
    u16(1)
    u32(UInt32(rate))
    u32(UInt32(rate * 2))
    u16(2)
    u16(16)
    wav.append(contentsOf: Array("data".utf8))
    u32(UInt32(pcm.count))
    wav.append(pcm)
    return wav
  }()
}

/// The screen during a call: Auto-Lock held off (`isIdleTimerDisabled`) in a video call and on the speaker, and the
/// proximity sensor on for a voice call through the earpiece. iOS can drop the idle timer setting across a trip to the
/// background, a lock or an audio route change, so both are set again on every return and every route change.
@MainActor
final class AntennaCallScreen {
  private var keepOn = false
  private var proximity = false
  private var observers: [NSObjectProtocol] = []

  func set(keepOn: Bool, proximity: Bool) {
    let wasActive = self.keepOn || self.proximity
    self.keepOn = keepOn
    self.proximity = proximity
    let active = keepOn || proximity
    if active && !wasActive {
      NSLog("antenna: call screen: low power mode %@", ProcessInfo.processInfo.isLowPowerModeEnabled ? "on" : "off")
      observe()
    }
    apply()
    if !active { stopObserving() }
  }

  private func apply() {
    // Off and on again: a plain `true` over a `true` the system has quietly dropped is sometimes not applied.
    if keepOn { UIApplication.shared.isIdleTimerDisabled = false }
    UIApplication.shared.isIdleTimerDisabled = keepOn
    // At the ear only: with AirPods, a headset or the speaker the screen stays on near a face.
    let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
    let earpiece = outputs.isEmpty || outputs.contains { $0.portType == .builtInReceiver }
    UIDevice.current.isProximityMonitoringEnabled = proximity && earpiece
  }

  private func observe() {
    guard observers.isEmpty else { return }
    let center = NotificationCenter.default
    let names: [Notification.Name] = [
      UIApplication.didBecomeActiveNotification, UIApplication.willEnterForegroundNotification,
      AVAudioSession.routeChangeNotification,
    ]
    for name in names {
      observers.append(
        center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
          Task { @MainActor in self?.apply() }
        })
    }
  }

  private func stopObserving() {
    for o in observers { NotificationCenter.default.removeObserver(o) }
    observers.removeAll()
  }
}

/// The kind of network the phone is on now (Wi-Fi, cellular), for a call report; never an address.
final class AntennaNetworkKind: @unchecked Sendable {
  private let monitor = NWPathMonitor()
  private let lock = NSLock()
  private var current = "other"
  private var started = false

  func start() {
    lock.lock()
    defer { lock.unlock() }
    if started { return }
    started = true
    monitor.pathUpdateHandler = { [weak self] path in
      var k: String
      if path.status != .satisfied {
        k = "none"
      } else if path.usesInterfaceType(.wifi) {
        k = "wifi"
      } else if path.usesInterfaceType(.cellular) {
        k = "cellular"
      } else if path.usesInterfaceType(.wiredEthernet) {
        k = "wired"
      } else {
        k = "other"
      }
      if path.isConstrained { k += " low-data" }
      self?.set(k)
    }
    monitor.start(queue: DispatchQueue(label: "antenna.network-kind"))
  }

  private func set(_ k: String) {
    lock.lock()
    current = k
    lock.unlock()
  }

  var kind: String {
    lock.lock()
    defer { lock.unlock() }
    return current
  }
}
