// SPDX-License-Identifier: Apache-2.0
//! Recording a call with everyone's consent (`docs/PROTOCOL.md` §26.8, `docs/proposals/RECORDING.md`, D-176; feature
//! `record/0`, experimental).
//!
//! The steps travel inside the call's signalling ([`super::CallStep::Record`]), sealed and authenticated by the link
//! like every other step, so a step can only come from the contact. Each device records only its own camera and
//! microphone; the daemon is the authority on whether it may: it starts nothing without a yes from every participant
//! for every requested kind, and stops on any `stop` or at the end of the call.
//!
//! ```text
//! during the call:  ask {kinds} ─▶   ◀─ consent {audio, video?}   start ─▶   (either side) stop ◀─▶
//! after the call:   tracks [...] ─▶ decide send   (or: decide discard)   ◀─ the same from the contact
//! ```
//!
//! After the call each side decides whether to send its recording; the outcome is all or nothing: everyone sends, or
//! everything is discarded on every device. `tracks` announces, before a `decide: send`, the files this side will offer
//! if everyone sends (name, size, BLAKE3), so the receiving node recognises them among file offers and nothing else.

use serde::{Deserialize, Serialize};

/// Node feature: the `record` call step (PROTOCOL §26.8). A node without it is never asked, and the app's Record
/// button is off for a call with it.
pub const FEATURE_RECORD: &str = "record/0";
/// How long a participant has to answer an `ask`; no answer is a no (RECORDING §1).
pub const ASK_SECS: u64 = 60;
/// How long the choice after the call may wait; no choice is "discard" (RECORDING §3, maintainer decision R-1).
pub const DECIDE_SECS: u64 = 7 * 24 * 3600;
/// The most files one side offers for a recording.
pub const MAX_TRACKS: usize = 3;
/// The names a side's recording files may have: its microphone, its camera with its microphone, and the timing that
/// alignment needs (capture timestamps, the clock samples of the call). Anything else is not a recording.
pub const TRACK_NAMES: &[&str] = &["audio.m4a", "video.mov", "timing.json"];
/// The most bytes a recording file may hold per second of recording, as the receiving node bounds what it takes
/// outside its daily file volume: 64 Mbit/s, above 4K HEVC from a phone's camera.
pub const MAX_BYTES_PER_SEC: u64 = 8 * 1024 * 1024;
/// What a recording file may hold beyond [`MAX_BYTES_PER_SEC`] (headers, a short recording's metadata).
pub const TRACK_SLACK: u64 = 64 * 1024 * 1024;

/// One step of a recording.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", deny_unknown_fields)]
pub enum RecordStep {
    /// Someone tapped Record: the other participants are asked for these kinds.
    Ask(RecordAsk),
    /// A participant's answer to the ask.
    Consent(RecordConsent),
    /// Everyone said yes (sent by the side that asked): each device records itself from now on.
    Start,
    /// Anyone stops (or withdraws the ask): recording ends for everyone.
    Stop,
    /// After the call, before `decide: send`: the files this side offers if everyone sends.
    Tracks(Vec<RecordTrack>),
    /// After the call: this side's choice.
    Decide(RecordChoice),
    /// During the call: this device's screen is (or no longer is) being captured, as its system reports it (iOS
    /// `UIScreen.isCaptured`). An honest client's courtesy, not a protection (RECORDING §6).
    Screen(bool),
}

impl RecordStep {
    /// The fields fit the format.
    pub fn valid(&self) -> bool {
        match self {
            RecordStep::Ask(a) => a.valid(),
            RecordStep::Consent(_)
            | RecordStep::Start
            | RecordStep::Stop
            | RecordStep::Decide(_)
            | RecordStep::Screen(_) => true,
            RecordStep::Tracks(t) => valid_tracks(t),
        }
    }

    /// A step of the time after the call (`tracks`, `decide`): carried outside the call's order, since the call is
    /// over and may be forgotten by then; each of them is idempotent.
    pub fn after_call(&self) -> bool {
        matches!(self, RecordStep::Tracks(_) | RecordStep::Decide(_))
    }
}

/// What may be recorded.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RecordKind {
    /// The participant's microphone.
    Audio,
    /// The participant's camera.
    Video,
}

/// The ask: `["audio"]` or `["audio", "video"]`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RecordAsk {
    /// The kinds, in this order.
    pub kinds: Vec<RecordKind>,
}

impl RecordAsk {
    /// Exactly `["audio"]` or `["audio", "video"]`: a picture without the voice is not a recording of a call.
    pub fn valid(&self) -> bool {
        matches!(
            self.kinds.as_slice(),
            [RecordKind::Audio] | [RecordKind::Audio, RecordKind::Video]
        )
    }

    /// Video is asked for.
    pub fn video(&self) -> bool {
        self.kinds.contains(&RecordKind::Video)
    }
}

/// A participant's answer, per kind. A yes is a yes for every asked kind; anything else cancels the ask.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RecordConsent {
    /// "Allow recording my voice".
    pub audio: bool,
    /// "…and my video": present when video was asked for.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub video: Option<bool>,
    /// This device cannot record itself (no recording on its platform): a no that is not the person's.
    #[serde(default, skip_serializing_if = "super::is_false")]
    pub cannot: bool,
}

impl RecordConsent {
    /// A no to everything.
    pub fn no() -> Self {
        RecordConsent {
            audio: false,
            video: None,
            cannot: false,
        }
    }

    /// A yes to every kind of `ask`.
    pub fn covers(&self, ask: &RecordAsk) -> bool {
        !self.cannot && self.audio && (!ask.video() || self.video == Some(true))
    }
}

/// A file of one side's recording.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RecordTrack {
    /// One of [`TRACK_NAMES`].
    pub name: String,
    /// Its size in bytes (the file offer's manifest must say the same).
    pub size: u64,
    /// BLAKE3 of its content (the file offer's manifest must say the same).
    #[serde(with = "serde_bytes")]
    pub blake3: [u8; 32],
}

/// The choice after the call.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RecordChoice {
    /// Send my recording to everyone (it is exchanged only if everyone chooses this).
    Send,
    /// Don't send: the recording is discarded on every device.
    Discard,
}

fn valid_tracks(t: &[RecordTrack]) -> bool {
    t.len() <= MAX_TRACKS
        && t.iter().all(|x| TRACK_NAMES.contains(&x.name.as_str()))
        && t.iter()
            .enumerate()
            .all(|(i, x)| t[..i].iter().all(|y| y.name != x.name))
}

/// The most bytes the files of a recording that lasted `secs` may hold, each.
pub fn max_track_size(secs: u64) -> u64 {
    secs.saturating_mul(MAX_BYTES_PER_SEC)
        .saturating_add(TRACK_SLACK)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::call::{CALL_VERSION, CallMessage, CallSignal, CallStep};
    use crate::{from_cbor, to_cbor};

    fn signal(step: RecordStep) -> CallMessage {
        CallMessage::Signal(CallSignal {
            v: CALL_VERSION,
            call: [7; 16],
            seq: 3,
            ts: 1_790_000_000_000,
            msg: CallStep::Record(step),
        })
    }

    fn json_of(step: &RecordStep) -> serde_json::Value {
        serde_json::to_value(step).unwrap()
    }

    /// The wire shapes of PROTOCOL §26.8, and every step round-trips through CBOR inside a call signal.
    #[test]
    fn steps_have_the_wire_shapes_of_section_26_8() {
        let ask = RecordStep::Ask(RecordAsk {
            kinds: vec![RecordKind::Audio, RecordKind::Video],
        });
        assert_eq!(
            json_of(&ask),
            serde_json::json!({"ask": {"kinds": ["audio", "video"]}})
        );
        let yes = RecordStep::Consent(RecordConsent {
            audio: true,
            video: Some(true),
            cannot: false,
        });
        assert_eq!(
            json_of(&yes),
            serde_json::json!({"consent": {"audio": true, "video": true}})
        );
        assert_eq!(json_of(&RecordStep::Start), serde_json::json!("start"));
        assert_eq!(json_of(&RecordStep::Stop), serde_json::json!("stop"));
        assert_eq!(
            json_of(&RecordStep::Decide(RecordChoice::Discard)),
            serde_json::json!({"decide": "discard"})
        );
        let tracks = RecordStep::Tracks(vec![RecordTrack {
            name: "video.mov".into(),
            size: 10,
            blake3: [1; 32],
        }]);
        for s in [
            ask,
            yes,
            RecordStep::Start,
            RecordStep::Stop,
            tracks,
            RecordStep::Decide(RecordChoice::Send),
            RecordStep::Screen(true),
        ] {
            let m = signal(s);
            assert!(m.valid(), "{m:?}");
            let back: CallMessage = from_cbor(&to_cbor(&m).unwrap()).unwrap();
            assert_eq!(back, m);
        }
    }

    /// Only `["audio"]` and `["audio","video"]` are asks; unknown fields, kinds and names are refused.
    #[test]
    fn malformed_steps_are_refused() {
        for kinds in [
            vec![],
            vec![RecordKind::Video],
            vec![RecordKind::Video, RecordKind::Audio],
            vec![RecordKind::Audio, RecordKind::Audio],
            vec![RecordKind::Audio, RecordKind::Video, RecordKind::Video],
        ] {
            assert!(!signal(RecordStep::Ask(RecordAsk { kinds })).valid());
        }
        let t = |name: &str| RecordTrack {
            name: name.into(),
            size: 1,
            blake3: [0; 32],
        };
        assert!(!signal(RecordStep::Tracks(vec![t("../x")])).valid());
        assert!(!signal(RecordStep::Tracks(vec![t("video.mov"), t("video.mov")])).valid());
        assert!(
            !signal(RecordStep::Tracks(vec![
                t("audio.m4a"),
                t("video.mov"),
                t("timing.json"),
                t("audio.m4a")
            ]))
            .valid()
        );
        assert!(signal(RecordStep::Tracks(vec![])).valid());
        for bad in [
            serde_json::json!({"ask": {"kinds": ["audio"], "x": 1}}),
            serde_json::json!({"ask": {"kinds": ["screen"]}}),
            serde_json::json!({"consent": {"audio": true, "screen": true}}),
            serde_json::json!({"decide": "later"}),
            serde_json::json!("pause"),
        ] {
            assert!(
                serde_json::from_value::<RecordStep>(bad.clone()).is_err(),
                "{bad}"
            );
        }
    }

    /// A consent covers an ask only when it says yes to every asked kind and the device can record.
    #[test]
    fn a_consent_covers_an_ask_only_with_a_yes_to_every_kind() {
        let av = RecordAsk {
            kinds: vec![RecordKind::Audio, RecordKind::Video],
        };
        let a = RecordAsk {
            kinds: vec![RecordKind::Audio],
        };
        let c = |audio, video, cannot| RecordConsent {
            audio,
            video,
            cannot,
        };
        assert!(c(true, Some(true), false).covers(&av));
        assert!(!c(true, None, false).covers(&av));
        assert!(!c(true, Some(false), false).covers(&av));
        assert!(!c(false, Some(true), false).covers(&av));
        assert!(c(true, None, false).covers(&a));
        assert!(!c(true, Some(true), true).covers(&a));
        assert!(!RecordConsent::no().covers(&a));
    }

    #[test]
    fn the_size_bound_grows_with_the_recording_and_never_overflows() {
        assert_eq!(max_track_size(0), TRACK_SLACK);
        assert_eq!(max_track_size(10), 10 * MAX_BYTES_PER_SEC + TRACK_SLACK);
        assert_eq!(max_track_size(u64::MAX), u64::MAX);
    }
}
