// SPDX-License-Identifier: Apache-2.0
//! Recording a call with everyone's consent (v9, `docs/CONTROL.md` §43, PROTOCOL §26.8, D-176; experimental).
//!
//! The daemon is the authority: it tracks who agreed, starts nothing without a yes from every participant for every
//! asked kind, stops on any stop or at the end of the call, and keeps the outcome after it (all or nothing). The app
//! records its own camera and microphone into [`RecordingInfo::dir`] only while [`RecordingInfo::phase`] is
//! `recording`; it never decides that itself. Owner commands only: an agent has none of them and gets no event.

use serde::{Deserialize, Serialize};

pub use crate::call::record::{RecordChoice, RecordKind};

/// `record_ask`: ask the contact of a running call to allow recording. Reply: `recording`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RecordAskReq {
    /// The call (32 hex).
    pub call: String,
    /// `["audio"]` or `["audio", "video"]`.
    pub kinds: Vec<RecordKind>,
}

/// `record_consent`: this side's answer to the contact's ask. A yes must cover every asked kind; anything else is a
/// no and cancels the ask. Reply: `recording`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RecordConsentReq {
    /// The call (32 hex).
    pub call: String,
    /// Allow recording my voice.
    pub audio: bool,
    /// Allow recording my video (when it was asked for).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub video: Option<bool>,
    /// This device cannot record itself (the app has no recording on this platform): a no the contact is told is
    /// not the person's.
    #[serde(default, skip_serializing_if = "crate::control::is_false")]
    pub cannot: bool,
}

/// `record_stop`, `record_delete`: one recording by its call. Reply: `recording` (`record_stop`), `recordings`
/// (`record_delete`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RecordCallReq {
    /// The call (32 hex).
    pub call: String,
}

/// `record_screen`: this device's screen is (or no longer is) being captured during a call, as its system reports it;
/// the contact's app says "the other person is recording the screen". Reply: `done`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RecordScreenReq {
    /// The call (32 hex).
    pub call: String,
    /// Captured now.
    pub captured: bool,
}

/// `record_decide`: this side's choice after the call. Reply: `recording`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RecordDecideReq {
    /// The call (32 hex).
    pub call: String,
    /// `send` or `discard`.
    pub choice: RecordChoice,
}

/// Where a recording stands.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RecordPhase {
    /// Someone asked; waiting for the answers (60 s).
    Asking,
    /// Everyone said yes: each device records itself. The only phase in which the app captures.
    Recording,
    /// Recording ended: each side chooses to send or not (7 days).
    Stopped,
    /// Everyone chose to send: the files are exchanged end to end.
    Sending,
    /// Someone chose not to send, or did not choose in time: deleted on this device.
    Discarded,
    /// The ask ended without a recording (a no, no answer, withdrawn, the call ended).
    Declined,
}

/// Why a recording was declined or discarded.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RecordReason {
    /// The contact said no.
    ContactDeclined,
    /// The contact's device cannot record itself.
    ContactCannot,
    /// This side said no.
    YouDeclined,
    /// No answer within a minute.
    NoAnswer,
    /// Stopped before everyone agreed.
    Withdrawn,
    /// The call ended before everyone agreed.
    CallEnded,
    /// The contact is below level 3 here: recordings are exchanged as files, from level 3.
    Level,
    /// The contact chose not to send.
    ContactDiscarded,
    /// This side chose not to send.
    YouDiscarded,
    /// Nobody decided within 7 days.
    Expired,
}

/// Which side a file of a recording is from.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TrackSide {
    /// This device recorded it.
    Mine,
    /// The contact's device recorded it.
    Theirs,
}

/// A file of a recording.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RecordTrackInfo {
    /// Whose.
    pub side: TrackSide,
    /// `audio.m4a`, `video.mov` or `timing.json`.
    pub name: String,
    /// Bytes.
    pub size: u64,
    /// The file is on this device (in `dir/mine` or `dir/theirs`).
    pub here: bool,
    /// The file offer that carried it (this side's offer, or the contact's), as in `files`: the chat shows it as part
    /// of the recording.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub file: Option<String>,
}

/// A recording (`recording` reply and event, an item of `recordings`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RecordingInfo {
    /// The call's ID (32 hex).
    pub call: String,
    /// Contact label.
    pub contact: String,
    /// Link ID (hex).
    pub link_id: String,
    /// This side asked.
    pub by_me: bool,
    /// What is recorded.
    pub kinds: Vec<RecordKind>,
    /// Where it stands.
    pub phase: RecordPhase,
    /// This side's answer to the contact's ask (absent until it answered, and on the asking side).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub answered: Option<bool>,
    /// When it was asked (Unix ms, this device's clock).
    pub asked_ms: u64,
    /// When recording started here.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub started_ms: Option<u64>,
    /// When recording ended here.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stopped_ms: Option<u64>,
    /// When the current wait ends: the answers to the ask (`asking`), or the choice after the call (`stopped`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub until_ms: Option<u64>,
    /// This side's choice.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mine: Option<RecordChoice>,
    /// The contact's choice, once it arrived.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub theirs: Option<RecordChoice>,
    /// Why it was declined or discarded.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<RecordReason>,
    /// The recording's folder on this device (from `recording` on, until it is deleted): the app writes this side's
    /// files into `mine/`, the contact's arrive in `theirs/`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub dir: Option<String>,
    /// The files: this side's once it chose to send, the contact's once announced.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub tracks: Vec<RecordTrackInfo>,
    /// The smallest of (arrival here − the contact's `ts`) over the call's steps, in ms: the contact's clock offset
    /// plus the fastest one-way delay. With the contact's own value it gives the clock offset for alignment.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub clock_in_ms: Option<i64>,
    /// Everyone sent and every file of the contact is here.
    #[serde(default, skip_serializing_if = "crate::control::is_false")]
    pub complete: bool,
}

/// Reply `recordings`: the recordings this node keeps (also declined and discarded ones for a while, without files).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RecordingsReply {
    /// The recordings, newest first.
    pub recordings: Vec<RecordingInfo>,
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::control::{AgentRequest, Event, Reply, Request};

    /// Every recording command parses from the JSON the app sends, round-trips, has its name, needs an owner session
    /// and no password, and is no agent request.
    #[test]
    fn recording_commands_parse_and_are_the_owners_only() {
        for (json, name) in [
            (
                r#"{"cmd":"record_ask","call":"00","kinds":["audio","video"]}"#,
                "record_ask",
            ),
            (
                r#"{"cmd":"record_consent","call":"00","audio":true,"video":false}"#,
                "record_consent",
            ),
            (
                r#"{"cmd":"record_consent","call":"00","audio":false,"cannot":true}"#,
                "record_consent",
            ),
            (r#"{"cmd":"record_stop","call":"00"}"#, "record_stop"),
            (
                r#"{"cmd":"record_decide","call":"00","choice":"send"}"#,
                "record_decide",
            ),
            (r#"{"cmd":"record_delete","call":"00"}"#, "record_delete"),
            (r#"{"cmd":"recordings"}"#, "recordings"),
            (
                r#"{"cmd":"record_screen","call":"00","captured":true}"#,
                "record_screen",
            ),
        ] {
            let r: Request = serde_json::from_str(json).unwrap_or_else(|e| panic!("{json}: {e}"));
            assert_eq!(r.name(), name);
            let back: Request = serde_json::from_str(&serde_json::to_string(&r).unwrap()).unwrap();
            assert_eq!(back, r);
            assert!(r.owner_password().is_none(), "{name}");
            assert!(!r.allowed_without_session(), "{name}");
            assert!(
                serde_json::from_str::<AgentRequest>(json).is_err(),
                "{name}"
            );
            assert!(!AgentRequest::NAMES.contains(&name));
        }
        for bad in [
            r#"{"cmd":"record_ask","call":"00","kinds":["screen"]}"#,
            r#"{"cmd":"record_decide","call":"00","choice":"later"}"#,
            r#"{"cmd":"record_stop","call":"00","x":1}"#,
        ] {
            assert!(serde_json::from_str::<Request>(bad).is_err(), "{bad}");
        }
    }

    /// The event and the replies have their wire names and round-trip.
    #[test]
    fn the_event_and_replies_round_trip() {
        let info = RecordingInfo {
            call: "00112233445566778899aabbccddeeff".into(),
            contact: "bob".into(),
            link_id: "ab".into(),
            by_me: true,
            kinds: vec![RecordKind::Audio, RecordKind::Video],
            phase: RecordPhase::Recording,
            answered: None,
            asked_ms: 1,
            started_ms: Some(2),
            stopped_ms: None,
            until_ms: None,
            mine: None,
            theirs: None,
            reason: None,
            dir: Some("/tmp/r".into()),
            tracks: vec![],
            clock_in_ms: Some(-40),
            complete: false,
        };
        let e = Event::Recording(info.clone());
        let j = serde_json::to_string(&e).unwrap();
        assert!(j.contains(r#""kind":"recording""#), "{j}");
        assert!(j.contains(r#""phase":"recording""#), "{j}");
        assert_eq!(serde_json::from_str::<Event>(&j).unwrap(), e);
        for r in [
            Reply::Recording(info.clone()),
            Reply::Recordings(RecordingsReply {
                recordings: vec![info],
            }),
        ] {
            let j = serde_json::to_string(&r).unwrap();
            assert_eq!(serde_json::from_str::<Reply>(&j).unwrap(), r, "{j}");
        }
    }
}
