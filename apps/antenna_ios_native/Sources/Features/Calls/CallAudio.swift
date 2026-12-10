// SPDX-License-Identifier: AGPL-3.0-only
// A call's audio session (CALLS.md §2.5): what the Flutter app's WebRTC plugin does before a call
// (third_party/flutter_webrtc AudioUtils.m `ensureAudioSessionWithRecording`, `setSpeakerphoneOn`), for the native app.
//
// CallKit activates the app's audio session with the category the app has set, and hands it to WebRTC
// (AntennaCallKit.swift: `useManualAudio`, `audioSessionDidActivate`). A session left in the default category
// (solo ambient) has no microphone and follows the ring/silent switch: with CallKit the call was silent both ways and
// the route stayed on the receiver (owner, build 264450000). So the category is set before CallKit is told of a call
// (`prepare`): play and record, the voice-chat mode for a voice call and the video-chat mode for a video call, which,
// like FaceTime, plays through the speaker by default; Bluetooth headsets, AirPods and AirPlay allowed. WebRTC's own
// configuration is set the same way, for when WebRTC itself (re)configures the session.
//
// The speaker button mirrors the real route (`speakerIsOutput`), read when the route changes, never a wish that the
// session did not take.

import AVFoundation
import WebRTC

@MainActor
enum CallAudio {
    /// The options of a call's session: headsets, AirPods and AirPlay; a video call starts on the speaker.
    nonisolated static func options(video: Bool) -> AVAudioSession.CategoryOptions {
        var o: AVAudioSession.CategoryOptions = [.allowBluetoothHFP, .allowBluetoothA2DP, .allowAirPlay]
        if video { o.insert(.defaultToSpeaker) }
        return o
    }

    nonisolated static func mode(video: Bool) -> AVAudioSession.Mode { video ? .videoChat : .voiceChat }

    /// What the session is set to for a call: before CallKit activates it, and again when a call gains or loses video.
    static func prepare(video: Bool) {
        let config = RTCAudioSessionConfiguration.webRTC()
        config.category = AVAudioSession.Category.playAndRecord.rawValue
        config.categoryOptions = options(video: video)
        config.mode = mode(video: video).rawValue
        RTCAudioSessionConfiguration.setWebRTC(config)
        let s = RTCAudioSession.sharedInstance()
        s.lockForConfiguration()
        defer { s.unlockForConfiguration() }
        do {
            try s.setCategory(.playAndRecord, mode: mode(video: video), options: options(video: video))
        } catch {
            NSLog("antenna calls: the audio session's category was not taken: %@", "\(error)")
        }
    }

    /// The speaker on or off; the route that results is what the call screen shows. The video-chat mode keeps the
    /// sound on the speaker whatever the override says (it implies `defaultToSpeaker`; on the device the button went
    /// back to "on" at every tap), so "off" goes to the voice-chat mode without it, as the Flutter app's WebRTC plugin
    /// does (AudioUtils.m `setSpeakerphoneOn`), and "on" is the speaker override in either mode.
    static func setSpeaker(_ on: Bool) {
        let s = RTCAudioSession.sharedInstance()
        s.lockForConfiguration()
        defer { s.unlockForConfiguration() }
        if !on, AVAudioSession.sharedInstance().mode == .videoChat {
            let config = RTCAudioSessionConfiguration.webRTC()
            config.categoryOptions = options(video: false)
            config.mode = mode(video: false).rawValue
            RTCAudioSessionConfiguration.setWebRTC(config)
            do {
                try s.setCategory(.playAndRecord, mode: mode(video: false), options: options(video: false))
            } catch {
                NSLog("antenna calls: the receiver's mode was not taken: %@", "\(error)")
            }
        }
        try? s.overrideOutputAudioPort(on ? .speaker : .none)
    }

    /// The built-in speaker is where the call's sound goes now.
    static var speakerIsOutput: Bool {
        AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .builtInSpeaker }
    }

    /// The route, the category and mode, and whether CallKit activated the session, for the live test's log.
    static func describeRoute() -> String {
        let a = AVAudioSession.sharedInstance()
        let r = a.currentRoute
        return "out " + r.outputs.map { $0.portType.rawValue }.joined(separator: ",")
            + " in " + r.inputs.map { $0.portType.rawValue }.joined(separator: ",")
            + " category \(a.category.rawValue) mode \(a.mode.rawValue) active \(active)"
    }

    /// Whether the system has activated the call's session (CallKit); before that the route says nothing of the call.
    static var active: Bool { AntennaCallKit.shared.audioActive }
}
