// SPDX-License-Identifier: AGPL-3.0-only
//! Recordings of calls with everyone's consent (`docs/PROTOCOL.md` §26.8, `docs/CONTROL.md` §43, D-176;
//! experimental): pure state, no I/O and no clock of its own, like [`super::registry`]. The node feeds it the app's
//! commands and the contact's `record` steps with the time, and carries out what it returns ([`Act`]).
//!
//! The rules it enforces whatever the app or the contact asks (SPEC §9: the daemon decides, not the app):
//! - nothing records until every participant said yes to every asked kind: the asking side starts only on the
//!   contact's covering consent, the asked side only on a `start` after its own yes;
//! - a consent counts only from the side that was asked: a consent on this side's behalf is ignored;
//! - any `stop`, the end of the call or a restart stops it, on both sides;
//! - no answer within [`ASK_MS`] is a no; no choice within [`DECIDE_MS`] after the call is "discard";
//! - after the call the outcome is all or nothing: both choose "send", or the recording is discarded (and its folder
//!   deleted) on every device;
//! - files of the contact are taken as a recording only when announced (`tracks`, name, size and BLAKE3) and only
//!   while everyone chose to send; an announced file of a discarded recording is refused.

use std::collections::BTreeMap;

use antenna_proto::{
    call::record::{
        ASK_SECS, DECIDE_SECS, RecordAsk, RecordChoice, RecordConsent, RecordKind, RecordStep,
        RecordTrack, max_track_size,
    },
    control::{RecordPhase, RecordReason, RecordTrackInfo, RecordingInfo, TrackSide, code},
};
use serde::{Deserialize, Serialize};

use crate::error::{Error, Result};

/// How long an ask waits for the answers.
pub(crate) const ASK_MS: u64 = ASK_SECS * 1000;
/// The asking side waits a little longer than the asked one, so a late "no" is not taken for silence.
const ASK_GRACE_MS: u64 = 5_000;
/// How long the choice after the call waits.
pub(crate) const DECIDE_MS: u64 = DECIDE_SECS * 1000;
/// A declined ask is remembered this long (the app shows why, late steps are dropped quietly).
const DECLINED_KEEP_MS: u64 = 10 * 60 * 1000;
/// A discarded recording is remembered this long without its files, so a late `decide` is answered.
const DISCARDED_KEEP_MS: u64 = 30 * 24 * 3600 * 1000;
/// The most recordings a node remembers; the oldest finished ones make room.
pub(crate) const MAX_RECORDINGS: usize = 64;
/// The most asks in one call, from both sides together: a contact cannot keep a dialog in the person's face.
pub(crate) const MAX_ASKS: u8 = 3;
/// The start on the asked side may come this much after the asking side's (one network trip, a busy daemon): the
/// files' size bound allows for it.
const START_SKEW_SECS: u64 = 10;

/// What the node does after a change of one recording.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Act {
    /// Send this step inside the running call, in the call's order.
    InCall(RecordStep),
    /// Steps after the call wait in the recording's outbox: deliver them (now, or at the next connection).
    Deliver,
    /// Create the recording's folder (recording starts here).
    MakeDir,
    /// Delete the recording's folder and everything in it.
    DeleteDir,
    /// The recording changed: event `recording`.
    Changed,
}

/// What a contact's step did.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Refuse {
    /// Not a valid step here (the link answer's `malformed`).
    Malformed,
}

/// A file offered by a contact, as a recording sees it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum TrackMatch {
    /// An announced file of a recording everyone sends: taken into its folder under this name.
    Take {
        /// The call (hex).
        call: String,
        /// The announced name.
        name: String,
    },
    /// An announced file of a recording that was discarded: refused.
    Refuse,
}

/// One recording.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Rec {
    /// The call (hex).
    pub call: String,
    /// The link (hex).
    pub link: String,
    /// This side asked.
    pub by_me: bool,
    /// What is recorded.
    pub kinds: Vec<RecordKind>,
    /// Where it stands.
    pub phase: RecordPhase,
    /// This side's answer to the contact's ask.
    #[serde(default)]
    pub answered: Option<bool>,
    /// Asks in this call so far (both sides).
    #[serde(default)]
    pub asks: u8,
    /// Times on this device's clock (Unix ms).
    pub asked_ms: u64,
    #[serde(default)]
    pub started_ms: Option<u64>,
    #[serde(default)]
    pub stopped_ms: Option<u64>,
    /// When it was declined, discarded or everyone chose to send.
    #[serde(default)]
    pub outcome_ms: Option<u64>,
    #[serde(default)]
    pub mine: Option<RecordChoice>,
    #[serde(default)]
    pub theirs: Option<RecordChoice>,
    #[serde(default)]
    pub reason: Option<RecordReason>,
    /// This side's files, announced with its "send".
    #[serde(default)]
    pub my_tracks: Vec<RecordTrack>,
    /// The contact's files, as it announced them.
    #[serde(default)]
    pub their_tracks: Option<Vec<RecordTrack>>,
    /// Names of the contact's files that arrived, with the file offer's ID.
    #[serde(default)]
    pub received: BTreeMap<String, String>,
    /// This side's offers (file IDs by name), once made.
    #[serde(default)]
    pub offers: BTreeMap<String, String>,
    /// This side's files were offered (every one of them).
    #[serde(default)]
    pub offered: bool,
    /// Steps after the call not yet delivered, in order.
    #[serde(default)]
    pub outbox: Vec<RecordStep>,
    /// The call's clock sample (CONTROL §43 `clock_in_ms`).
    #[serde(default)]
    pub clock_in_ms: Option<i64>,
}

impl Rec {
    fn ask(&self) -> RecordAsk {
        RecordAsk {
            kinds: self.kinds.clone(),
        }
    }

    fn secs(&self) -> u64 {
        match (self.started_ms, self.stopped_ms) {
            (Some(a), Some(b)) => b.saturating_sub(a) / 1000,
            _ => 0,
        }
    }

    /// Recording ended here and the outcome is not known yet.
    fn pending(&self) -> bool {
        self.phase == RecordPhase::Stopped
    }

    fn decline(&mut self, reason: RecordReason, now: u64) {
        self.phase = RecordPhase::Declined;
        self.reason = Some(reason);
        self.outcome_ms = Some(now);
    }

    fn stop_here(&mut self, now: u64) {
        self.phase = RecordPhase::Stopped;
        self.stopped_ms = Some(now);
    }

    /// The outcome, once known: everyone sends, or someone does not.
    fn settle(&mut self, now: u64) -> Vec<Act> {
        if !self.pending() {
            return Vec::new();
        }
        let discard = match (self.mine, self.theirs) {
            (Some(RecordChoice::Discard), _) => Some(RecordReason::YouDiscarded),
            (_, Some(RecordChoice::Discard)) => Some(RecordReason::ContactDiscarded),
            (Some(RecordChoice::Send), Some(RecordChoice::Send)) => {
                self.phase = RecordPhase::Sending;
                self.outcome_ms = Some(now);
                return Vec::new();
            }
            _ => None,
        };
        match discard {
            Some(r) => {
                self.phase = RecordPhase::Discarded;
                self.reason = Some(r);
                self.outcome_ms = Some(now);
                vec![Act::DeleteDir]
            }
            None => Vec::new(),
        }
    }

    /// The recording's facts for the app. `dir` is its folder on this device; it is given only while the folder holds
    /// (or is about to hold) files.
    pub(crate) fn info(&self, contact: &str, dir: Option<String>) -> RecordingInfo {
        let until_ms = match self.phase {
            RecordPhase::Asking => Some(self.asked_ms.saturating_add(ASK_MS)),
            RecordPhase::Stopped => self.stopped_ms.map(|t| t.saturating_add(DECIDE_MS)),
            _ => None,
        };
        let has_files = matches!(
            self.phase,
            RecordPhase::Recording | RecordPhase::Stopped | RecordPhase::Sending
        );
        let mut tracks: Vec<RecordTrackInfo> = Vec::new();
        if self.mine == Some(RecordChoice::Send) && has_files {
            tracks.extend(self.my_tracks.iter().map(|t| RecordTrackInfo {
                side: TrackSide::Mine,
                name: t.name.clone(),
                size: t.size,
                here: true,
                file: self.offers.get(&t.name).cloned(),
            }));
        }
        if let Some(theirs) = self.their_tracks.as_ref().filter(|_| has_files) {
            tracks.extend(theirs.iter().map(|t| RecordTrackInfo {
                side: TrackSide::Theirs,
                name: t.name.clone(),
                size: t.size,
                here: self.received.contains_key(&t.name),
                file: self.received.get(&t.name).cloned(),
            }));
        }
        RecordingInfo {
            call: self.call.clone(),
            contact: contact.to_string(),
            link_id: self.link.clone(),
            by_me: self.by_me,
            kinds: self.kinds.clone(),
            phase: self.phase,
            answered: self.answered,
            asked_ms: self.asked_ms,
            started_ms: self.started_ms,
            stopped_ms: self.stopped_ms,
            until_ms,
            mine: self.mine,
            theirs: self.theirs,
            reason: self.reason,
            dir: dir.filter(|_| has_files),
            tracks,
            clock_in_ms: self.clock_in_ms,
            complete: self.complete(),
        }
    }

    /// Everyone sent, this side offered its files and every announced file of the contact is here.
    pub(crate) fn complete(&self) -> bool {
        self.phase == RecordPhase::Sending
            && self.offered
            && self
                .their_tracks
                .as_ref()
                .is_some_and(|t| t.iter().all(|x| self.received.contains_key(&x.name)))
    }
}

/// The recordings a node keeps, by call (hex). Stored as JSON in the node's encrypted `meta` (no schema change), so
/// a choice and an outcome survive a restart; the folders with the files are the app's protected storage.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Book {
    #[serde(default)]
    pub recs: BTreeMap<String, Rec>,
}

fn hex(b: &[u8]) -> String {
    data_encoding::HEXLOWER.encode(b)
}

fn no_recording() -> Error {
    Error::new(code::NOT_FOUND, "no such recording")
}

impl Book {
    /// A recording by call (hex).
    pub(crate) fn get(&self, call: &str) -> Option<&Rec> {
        self.recs.get(call)
    }

    /// After a restart (or a node that was locked): a recording cannot be running, and an ask cannot be answered.
    pub(crate) fn restore(&mut self, now: u64) -> Vec<String> {
        let mut changed = Vec::new();
        for r in self.recs.values_mut() {
            match r.phase {
                RecordPhase::Recording => r.stop_here(now),
                RecordPhase::Asking => r.decline(RecordReason::CallEnded, now),
                _ => continue,
            }
            changed.push(r.call.clone());
        }
        changed
    }

    /// Room for one more recording: the oldest finished ones go.
    fn make_room(&mut self) -> bool {
        while self.recs.len() >= MAX_RECORDINGS {
            let oldest = self
                .recs
                .values()
                .filter(|r| matches!(r.phase, RecordPhase::Declined | RecordPhase::Discarded))
                .min_by_key(|r| r.outcome_ms.unwrap_or(r.asked_ms))
                .map(|r| r.call.clone());
            match oldest {
                Some(c) => {
                    self.recs.remove(&c);
                }
                None => return false,
            }
        }
        true
    }

    /// A new ask in this call may be made: none running, none recorded, not too many.
    fn may_ask(&self, call: &str) -> std::result::Result<u8, &'static str> {
        match self.recs.get(call) {
            None => Ok(0),
            Some(r) if r.phase != RecordPhase::Declined => {
                Err("this call is already being recorded or asked about")
            }
            Some(r) if r.asks >= MAX_ASKS => Err("asked too often in this call"),
            Some(r) => Ok(r.asks),
        }
    }

    /// This side asks to record a running call. The caller checked that the contact can be asked (`record/0`, level
    /// 2 or above) and that the call is answered.
    pub(crate) fn ask(
        &mut self,
        call: &[u8; 16],
        link: &str,
        kinds: Vec<RecordKind>,
        now: u64,
    ) -> Result<Vec<Act>> {
        let ask = RecordAsk { kinds };
        if !ask.valid() {
            return Err(Error::bad_request(
                "a recording is of the voice, or of the voice and the video",
            ));
        }
        let id = hex(call);
        let asks = self.may_ask(&id).map_err(|m| Error::new(code::BUSY, m))?;
        if !self.make_room() {
            return Err(Error::new(code::RATE_LIMITED, "too many recordings kept"));
        }
        self.recs.insert(
            id.clone(),
            new_rec(&id, link, true, ask.kinds.clone(), asks, now),
        );
        Ok(vec![Act::InCall(RecordStep::Ask(ask)), Act::Changed])
    }

    /// This side answers the contact's ask: a yes must cover every asked kind; anything else declines it.
    pub(crate) fn consent(&mut self, call: &str, c: RecordConsent, now: u64) -> Result<Vec<Act>> {
        let r = self.recs.get_mut(call).ok_or_else(no_recording)?;
        if r.by_me || r.phase != RecordPhase::Asking || r.answered.is_some() {
            return Err(Error::bad_request("there is no question to answer here"));
        }
        let yes = c.covers(&r.ask());
        r.answered = Some(yes);
        if !yes {
            r.decline(RecordReason::YouDeclined, now);
        }
        Ok(vec![Act::InCall(RecordStep::Consent(c)), Act::Changed])
    }

    /// This side stops recording, or withdraws its ask or its yes, for everyone.
    pub(crate) fn stop(&mut self, call: &str, now: u64) -> Result<Vec<Act>> {
        let r = self.recs.get_mut(call).ok_or_else(no_recording)?;
        match r.phase {
            RecordPhase::Asking => r.decline(RecordReason::Withdrawn, now),
            RecordPhase::Recording => r.stop_here(now),
            _ => return Err(Error::bad_request("nothing is being recorded")),
        }
        Ok(vec![Act::InCall(RecordStep::Stop), Act::Changed])
    }

    /// The call ended (hung up, failed, the link gone): recording stops, an open ask is over.
    pub(crate) fn call_ended(&mut self, call: &str, now: u64) -> Vec<Act> {
        let Some(r) = self.recs.get_mut(call) else {
            return Vec::new();
        };
        match r.phase {
            RecordPhase::Asking => r.decline(RecordReason::CallEnded, now),
            RecordPhase::Recording => r.stop_here(now),
            _ => return Vec::new(),
        }
        vec![Act::Changed]
    }

    /// This side's choice after the call. "Send" announces `tracks` (this side's files, already final) before the
    /// choice; "discard" deletes the folder at once. "Send" can still become "discard" until the outcome is known;
    /// "discard" is final.
    pub(crate) fn decide(
        &mut self,
        call: &str,
        choice: RecordChoice,
        tracks: Vec<RecordTrack>,
        now: u64,
    ) -> Result<Vec<Act>> {
        let r = self.recs.get_mut(call).ok_or_else(no_recording)?;
        if !r.pending() {
            return match r.phase {
                RecordPhase::Asking | RecordPhase::Recording => {
                    Err(Error::bad_request("the recording has not ended yet"))
                }
                RecordPhase::Declined => Err(Error::bad_request("nothing was recorded")),
                // The outcome is known already (the contact's choice arrived first): nothing to change
                _ => Ok(vec![Act::Changed]),
            };
        }
        if r.mine == Some(RecordChoice::Discard) || r.mine == Some(choice) {
            return Ok(vec![Act::Changed]);
        }
        let mut acts = Vec::new();
        match choice {
            RecordChoice::Send => {
                if !RecordStep::Tracks(tracks.clone()).valid() {
                    return Err(Error::bad_request("these are not the files of a recording"));
                }
                r.my_tracks = tracks.clone();
                r.outbox.push(RecordStep::Tracks(tracks));
            }
            RecordChoice::Discard => {}
        }
        r.mine = Some(choice);
        r.outbox.push(RecordStep::Decide(choice));
        acts.extend(r.settle(now));
        acts.push(Act::Deliver);
        acts.push(Act::Changed);
        Ok(acts)
    }

    /// The owner deletes a recording on this device: before the outcome that is "don't send"; after it, the folder
    /// and the record go.
    pub(crate) fn delete(&mut self, call: &str, now: u64) -> Result<Vec<Act>> {
        let r = self.recs.get(call).ok_or_else(no_recording)?;
        match r.phase {
            RecordPhase::Asking | RecordPhase::Recording => {
                Err(Error::bad_request("stop the recording first"))
            }
            RecordPhase::Stopped => self.decide(call, RecordChoice::Discard, Vec::new(), now),
            RecordPhase::Sending | RecordPhase::Discarded | RecordPhase::Declined => {
                self.recs.remove(call);
                Ok(vec![Act::DeleteDir])
            }
        }
    }

    /// A `record` step from the contact on `link`. In-call steps come here in the call's order; `level_ok`: the
    /// contact is at level 2 or above here (below, an ask is answered no without a question).
    pub(crate) fn receive(
        &mut self,
        call: &[u8; 16],
        link: &str,
        step: RecordStep,
        level_ok: bool,
        now: u64,
    ) -> std::result::Result<Vec<Act>, Refuse> {
        if !step.valid() {
            return Err(Refuse::Malformed);
        }
        let id = hex(call);
        // A recording of another link's call is not this contact's to touch
        if self.recs.get(&id).is_some_and(|r| r.link != link) {
            return Err(Refuse::Malformed);
        }
        match step {
            RecordStep::Tracks(t) => self.receive_tracks(&id, t),
            RecordStep::Decide(c) => self.receive_decide(&id, c, now),
            other => self.receive_in_call(&id, link, other, level_ok, now),
        }
    }

    /// A step after the call (`tracks`, `decide`) proves the contact's recording ended, and its `stop`, which travels
    /// in the call's order, may come later than these, which travel outside it: a recording still running here stops
    /// as on that `stop`. Called before [`Self::receive`] gives the step itself, so the stop's acts (this device's
    /// recorder stops) hold even when the step is then refused. Otherwise this side, still recording, would drop the
    /// steps as late and answer `ok`, the contact would never send them again, and the recording would wait here for a
    /// choice that already came (found on an iPhone, 2026-12-04).
    pub(crate) fn stop_overtaken(
        &mut self,
        call: &[u8; 16],
        link: &str,
        step: &RecordStep,
        now: u64,
    ) -> Vec<Act> {
        let id = hex(call);
        let running = self
            .recs
            .get(&id)
            .is_some_and(|r| r.link == link && r.phase == RecordPhase::Recording);
        if running && step.valid() && matches!(step, RecordStep::Tracks(_) | RecordStep::Decide(_))
        {
            self.receive_stop(&id, now)
        } else {
            Vec::new()
        }
    }

    /// The steps during the call, in its order.
    fn receive_in_call(
        &mut self,
        id: &str,
        link: &str,
        step: RecordStep,
        level_ok: bool,
        now: u64,
    ) -> std::result::Result<Vec<Act>, Refuse> {
        let id = id.to_string();
        match step {
            RecordStep::Ask(ask) => Ok(self.receive_ask(&id, link, ask, level_ok, now)),
            RecordStep::Consent(c) => Ok(self.receive_consent(&id, c, now)),
            RecordStep::Start => Ok(self.receive_start(&id, now)),
            RecordStep::Stop => Ok(self.receive_stop(&id, now)),
            RecordStep::Tracks(t) => self.receive_tracks(&id, t),
            RecordStep::Decide(c) => self.receive_decide(&id, c, now),
            // The call's own business (the registry keeps it on the call), not a recording's
            RecordStep::Screen(_) => Ok(Vec::new()),
        }
    }

    fn receive_ask(
        &mut self,
        id: &str,
        link: &str,
        ask: RecordAsk,
        level_ok: bool,
        now: u64,
    ) -> Vec<Act> {
        let asks = match self.may_ask(id) {
            Ok(n) => n,
            // One at a time, and not too often: a repeat is dropped without a word
            Err(_) => return Vec::new(),
        };
        if !level_ok || !self.make_room() {
            return vec![Act::InCall(RecordStep::Consent(RecordConsent::no()))];
        }
        self.recs.insert(
            id.to_string(),
            new_rec(id, link, false, ask.kinds, asks, now),
        );
        vec![Act::Changed]
    }

    fn receive_consent(&mut self, id: &str, c: RecordConsent, now: u64) -> Vec<Act> {
        // Only an answer to this side's own open ask counts. A "consent" on a question the contact asked would be the
        // contact answering for this side: ignored.
        let Some(r) = self
            .recs
            .get_mut(id)
            .filter(|r| r.by_me && r.phase == RecordPhase::Asking)
        else {
            return Vec::new();
        };
        if c.covers(&r.ask()) {
            r.phase = RecordPhase::Recording;
            r.started_ms = Some(now);
            return vec![Act::InCall(RecordStep::Start), Act::MakeDir, Act::Changed];
        }
        let reason = if c.cannot {
            RecordReason::ContactCannot
        } else {
            RecordReason::ContactDeclined
        };
        r.decline(reason, now);
        vec![Act::Changed]
    }

    fn receive_start(&mut self, id: &str, now: u64) -> Vec<Act> {
        let Some(r) = self
            .recs
            .get_mut(id)
            .filter(|r| !r.by_me && r.phase == RecordPhase::Asking)
        else {
            return Vec::new();
        };
        if r.answered != Some(true) {
            // A start without this side's yes: nothing records here, and the contact is told to stop
            r.decline(RecordReason::Withdrawn, now);
            return vec![Act::InCall(RecordStep::Stop), Act::Changed];
        }
        r.phase = RecordPhase::Recording;
        r.started_ms = Some(now);
        vec![Act::MakeDir, Act::Changed]
    }

    fn receive_stop(&mut self, id: &str, now: u64) -> Vec<Act> {
        let Some(r) = self.recs.get_mut(id) else {
            return Vec::new();
        };
        match r.phase {
            RecordPhase::Asking => {
                let reason = if r.by_me {
                    RecordReason::ContactDeclined
                } else {
                    RecordReason::Withdrawn
                };
                r.decline(reason, now);
            }
            RecordPhase::Recording => r.stop_here(now),
            _ => return Vec::new(),
        }
        vec![Act::Changed]
    }

    fn receive_tracks(
        &mut self,
        id: &str,
        t: Vec<RecordTrack>,
    ) -> std::result::Result<Vec<Act>, Refuse> {
        let Some(r) = self.recs.get_mut(id) else {
            return Ok(Vec::new());
        };
        if !r.pending() || r.theirs.is_some() {
            // Late or repeated: the outcome or the contact's choice is already here
            return Ok(Vec::new());
        }
        // Each file is bounded by how long the recording ran here, so a contact cannot fill the disk under the name of
        // a recording (the files are taken outside the level's daily volume)
        let max = max_track_size(r.secs().saturating_add(START_SKEW_SECS));
        if t.iter().any(|x| x.size > max) {
            return Err(Refuse::Malformed);
        }
        r.their_tracks = Some(t);
        Ok(vec![Act::Changed])
    }

    fn receive_decide(
        &mut self,
        id: &str,
        c: RecordChoice,
        now: u64,
    ) -> std::result::Result<Vec<Act>, Refuse> {
        let Some(r) = self.recs.get_mut(id) else {
            return Ok(Vec::new());
        };
        match (r.phase, c) {
            (RecordPhase::Stopped, RecordChoice::Send) => {
                if r.their_tracks.is_none() {
                    // "send" without the files it sends: the steps came out of order or were forged
                    return Err(Refuse::Malformed);
                }
                r.theirs = Some(c);
                let mut acts = r.settle(now);
                acts.push(Act::Changed);
                Ok(acts)
            }
            (RecordPhase::Stopped, RecordChoice::Discard) => {
                r.theirs = Some(c);
                let mut acts = r.settle(now);
                acts.push(Act::Changed);
                Ok(acts)
            }
            // Both had chosen to send, then the contact took it back before its own outcome was known: nobody gets
            // half a recording, so this side discards too (and withdraws what it offered)
            (RecordPhase::Sending, RecordChoice::Discard) => {
                r.theirs = Some(c);
                r.phase = RecordPhase::Discarded;
                r.reason = Some(RecordReason::ContactDiscarded);
                r.outcome_ms = Some(now);
                Ok(vec![Act::DeleteDir, Act::Changed])
            }
            // A "send" for a recording discarded here (this side's "discard" may not have arrived): say it again
            (RecordPhase::Discarded, RecordChoice::Send) => {
                if !r
                    .outbox
                    .contains(&RecordStep::Decide(RecordChoice::Discard))
                {
                    r.outbox.push(RecordStep::Decide(RecordChoice::Discard));
                }
                Ok(vec![Act::Deliver])
            }
            _ => Ok(Vec::new()),
        }
    }

    /// A step after the call reached the contact: the next one may go.
    pub(crate) fn delivered(&mut self, call: &str, step: &RecordStep) {
        if let Some(r) = self.recs.get_mut(call)
            && r.outbox.first() == Some(step)
        {
            r.outbox.remove(0);
        }
    }

    /// The next step after the call to deliver for `call`.
    pub(crate) fn next_out(&self, call: &str) -> Option<RecordStep> {
        self.recs.get(call).and_then(|r| r.outbox.first().cloned())
    }

    /// The call's clock sample changed.
    pub(crate) fn set_clock(&mut self, call: &str, clock_in_ms: Option<i64>) {
        if let Some(r) = self.recs.get_mut(call)
            && clock_in_ms.is_some()
        {
            r.clock_in_ms = clock_in_ms;
        }
    }

    /// Timers: an ask nobody answered, a choice nobody made, finished recordings to forget. Returns what to do per
    /// call.
    pub(crate) fn tick(&mut self, now: u64) -> Vec<(String, Vec<Act>)> {
        let mut out = Vec::new();
        let mut forget = Vec::new();
        for r in self.recs.values_mut() {
            let acts = match r.phase {
                RecordPhase::Asking if r.by_me => {
                    if now.saturating_sub(r.asked_ms) < ASK_MS + ASK_GRACE_MS {
                        continue;
                    }
                    r.decline(RecordReason::NoAnswer, now);
                    vec![Act::InCall(RecordStep::Stop), Act::Changed]
                }
                RecordPhase::Asking => {
                    let waited = now.saturating_sub(r.asked_ms);
                    match r.answered {
                        None if waited >= ASK_MS => {
                            r.answered = Some(false);
                            r.decline(RecordReason::NoAnswer, now);
                            vec![
                                Act::InCall(RecordStep::Consent(RecordConsent::no())),
                                Act::Changed,
                            ]
                        }
                        Some(_) if waited >= ASK_MS + ASK_GRACE_MS => {
                            r.decline(RecordReason::NoAnswer, now);
                            vec![Act::Changed]
                        }
                        _ => continue,
                    }
                }
                RecordPhase::Stopped => {
                    let since = r.stopped_ms.unwrap_or(r.asked_ms);
                    if now.saturating_sub(since) < DECIDE_MS {
                        continue;
                    }
                    // No choice in time is "discard", for this side and so for everyone
                    r.mine = Some(RecordChoice::Discard);
                    r.outbox.push(RecordStep::Decide(RecordChoice::Discard));
                    r.phase = RecordPhase::Discarded;
                    r.reason = Some(RecordReason::Expired);
                    r.outcome_ms = Some(now);
                    vec![Act::DeleteDir, Act::Deliver, Act::Changed]
                }
                RecordPhase::Declined | RecordPhase::Discarded => {
                    let keep = if r.phase == RecordPhase::Declined {
                        DECLINED_KEEP_MS
                    } else {
                        DISCARDED_KEEP_MS
                    };
                    if r.outbox.is_empty()
                        && now.saturating_sub(r.outcome_ms.unwrap_or(r.asked_ms)) >= keep
                    {
                        forget.push(r.call.clone());
                    }
                    continue;
                }
                RecordPhase::Recording | RecordPhase::Sending => continue,
            };
            out.push((r.call.clone(), acts));
        }
        for c in forget {
            self.recs.remove(&c);
        }
        out
    }

    /// What a contact's file offer on `link` is to the recordings: an announced file of a recording everyone sends, of
    /// a discarded one, or nothing (`None`: an ordinary file).
    pub(crate) fn track_match(
        &self,
        link: &str,
        size: u64,
        blake3: &[u8; 32],
    ) -> Option<TrackMatch> {
        for r in self.recs.values().filter(|r| r.link == link) {
            let Some(t) = r
                .their_tracks
                .as_ref()
                .and_then(|ts| ts.iter().find(|t| t.size == size && &t.blake3 == blake3))
            else {
                continue;
            };
            match r.phase {
                RecordPhase::Sending if !r.received.contains_key(&t.name) => {
                    return Some(TrackMatch::Take {
                        call: r.call.clone(),
                        name: t.name.clone(),
                    });
                }
                RecordPhase::Discarded => return Some(TrackMatch::Refuse),
                _ => {}
            }
        }
        None
    }

    /// A file of the contact arrived in the recording's folder.
    pub(crate) fn track_received(&mut self, call: &str, name: &str, file: &str) -> bool {
        match self.recs.get_mut(call) {
            Some(r) if r.phase == RecordPhase::Sending => {
                r.received.insert(name.to_string(), file.to_string());
                true
            }
            _ => false,
        }
    }

    /// This side's files were offered to the contact.
    pub(crate) fn offered(&mut self, call: &str, offers: BTreeMap<String, String>) -> bool {
        match self.recs.get_mut(call) {
            Some(r) if r.phase == RecordPhase::Sending => {
                r.offers = offers;
                r.offered = true;
                true
            }
            _ => false,
        }
    }

    /// Recordings whose files should be offered now: everyone sends, this side's steps were delivered.
    pub(crate) fn to_offer(&self) -> Vec<(String, String, Vec<RecordTrack>)> {
        self.recs
            .values()
            .filter(|r| r.phase == RecordPhase::Sending && !r.offered && r.outbox.is_empty())
            .map(|r| (r.call.clone(), r.link.clone(), r.my_tracks.clone()))
            .collect()
    }

    /// Recordings with steps to deliver, by link.
    pub(crate) fn with_outbox(&self) -> Vec<(String, String)> {
        self.recs
            .values()
            .filter(|r| !r.outbox.is_empty())
            .map(|r| (r.call.clone(), r.link.clone()))
            .collect()
    }

    /// Every recording of a revoked link goes, with its folder.
    pub(crate) fn link_gone(&mut self, link: &str) -> Vec<String> {
        let gone: Vec<String> = self
            .recs
            .values()
            .filter(|r| r.link == link)
            .map(|r| r.call.clone())
            .collect();
        for c in &gone {
            self.recs.remove(c);
        }
        gone
    }
}

fn new_rec(id: &str, link: &str, by_me: bool, kinds: Vec<RecordKind>, asks: u8, now: u64) -> Rec {
    Rec {
        call: id.to_string(),
        link: link.to_string(),
        by_me,
        kinds,
        phase: RecordPhase::Asking,
        answered: None,
        asks: asks.saturating_add(1),
        asked_ms: now,
        started_ms: None,
        stopped_ms: None,
        outcome_ms: None,
        mine: None,
        theirs: None,
        reason: None,
        my_tracks: Vec::new(),
        their_tracks: None,
        received: BTreeMap::new(),
        offers: BTreeMap::new(),
        offered: false,
        outbox: Vec::new(),
        clock_in_ms: None,
    }
}

#[cfg(test)]
mod tests;
