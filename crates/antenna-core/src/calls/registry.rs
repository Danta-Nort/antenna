// SPDX-License-Identifier: AGPL-3.0-only
//! The calls a node holds (`docs/PROTOCOL.md` §26.2): pure state, no I/O and no clock of its own. The node feeds it
//! the contact's steps and the app's commands with the time and the contact's trust level here, and carries out what
//! it returns: events for the app and steps to send. Every rule of §26.2 that does not need the network lives here,
//! so it is tested without one.

use std::collections::{BTreeMap, HashMap, VecDeque};

use antenna_proto::{
    LinkId,
    call::{
        CALL_VERSION, CallAnswer, CallCandidate, CallHangup, CallIce, CallMedia, CallOffer,
        CallRenegotiate, CallSignal, CallStep, HangupReason, RING_SECS, RecordStep, RelayTicket,
        SdpKind, relay_only_sdp, sdp_fingerprint, valid_sdp,
    },
    control::{CallDirection, CallPhase, CallSignalBody, code},
};

use crate::error::{Error, Result};

/// At most this many calls at a time across links (`busy` beyond).
pub(crate) const MAX_CALLS: usize = 4;
/// At most this many offers from one contact per minute (`rate_limited` beyond).
pub(crate) const OFFERS_PER_MINUTE: usize = 6;
/// A gap in the contact's steps waits this long for the missing one, then the call fails.
pub(crate) const GAP_WAIT_MS: u64 = 5_000;
/// How long a call rings before the caller gives up.
pub(crate) const RING_MS: u64 = RING_SECS * 1000;
/// The callee stops ringing a little after the caller would have, in case the caller's `no_answer` is lost.
const RING_GRACE_MS: u64 = 5_000;
/// Steps held while waiting for a missing one.
const MAX_PENDING: usize = 64;
/// An ended call is kept this long, so late steps of it are dropped quietly instead of looking unknown.
const ENDED_KEEP_MS: u64 = 60_000;
/// Steps of a call not known here yet wait this long for its offer: the caller's next steps can overtake the offer
/// on the way (separate link requests), and a step dropped then would leave a gap that never fills.
const EARLY_KEEP_MS: u64 = 15_000;
/// At most this many unknown calls have steps waiting for their offer (beyond, such steps are refused).
const MAX_EARLY_CALLS: usize = 2 * MAX_CALLS;

/// One call.
#[derive(Debug, Clone)]
pub(crate) struct Call {
    /// Random, chosen by the caller.
    pub id: [u8; 16],
    /// The link it runs over.
    pub link: LinkId,
    /// Which way.
    pub direction: CallDirection,
    /// As offered.
    pub media: CallMedia,
    /// Where it stands.
    pub phase: CallPhase,
    /// Only relay candidates leave (every call now, [`relay_only`]).
    pub relay_only: bool,
    /// Relay tickets go to the contact and come from it (level 3 and above here, [`shares_tickets`]).
    pub shares_tickets: bool,
    /// When it started here (Unix ms).
    pub started_ms: u64,
    /// When it was answered.
    pub answered_ms: Option<u64>,
    /// An incoming call's offer, until it is answered or ends.
    pub offer_sdp: Option<String>,
    /// Tickets the contact sent for its relays (only from a contact at level 3 or above).
    pub their_tickets: Vec<RelayTicket>,
    /// How it ended.
    pub reason: Option<HangupReason>,
    /// The smallest (arrival here − the contact's `ts`) over the contact's steps, in ms: the contact's clock offset
    /// plus the fastest one-way delay (a recording's alignment, PROTOCOL §26.8).
    pub clock_in_ms: Option<i64>,
    /// The contact's device says its screen is being captured (PROTOCOL §26.8 `screen`).
    pub their_screen: bool,
    /// The offer's DTLS fingerprint, until the answer gives the call its emoji.
    offer_fp: Option<String>,
    /// The call's 4 emoji (§26.10), once both SDPs are known.
    pub emoji: Option<Vec<String>>,
    ended_ms: Option<u64>,
    next_out: u32,
    next_in: u32,
    pending: BTreeMap<u32, CallStep>,
    gap_since: Option<u64>,
}

impl Call {
    fn live(&self) -> bool {
        self.phase != CallPhase::Ended
    }

    /// The answer is known: the call's emoji from the two fingerprints (§26.10).
    fn set_emoji(&mut self, answer_sdp: &str) {
        if let (Some(o), Some(a)) = (self.offer_fp.take(), sdp_fingerprint(answer_sdp)) {
            self.emoji = Some(super::emoji::from_fingerprints(&self.id, &o, &a));
        }
    }
}

/// What the node does after a change.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Out {
    /// The call changed: event `call` to the app.
    Changed([u8; 16]),
    /// The contact sent this: event `call_signal` to the app.
    Signal([u8; 16], CallSignalBody),
    /// Send this step to the contact over the link.
    Send(LinkId, CallSignal),
    /// The contact's `record` step, in the call's order: for the recordings (PROTOCOL §26.8).
    Record([u8; 16], RecordStep),
}

/// Why a contact's step is refused (the link answer's `reason`, §26.1).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Refuse {
    /// A contact at level 1 cannot make this device ring.
    Level,
    /// Too many offers from this contact.
    RateLimited,
    /// Not a valid step here.
    Malformed,
}

impl Refuse {
    /// The link answer's reason.
    pub(crate) fn reason(self) -> &'static str {
        match self {
            Refuse::Level => "level",
            Refuse::RateLimited => code::RATE_LIMITED,
            Refuse::Malformed => "malformed",
        }
    }
}

/// The calls of one node.
#[derive(Debug, Default)]
pub(crate) struct Registry {
    calls: HashMap<[u8; 16], Call>,
    offers: HashMap<LinkId, VecDeque<u64>>,
    early: HashMap<[u8; 16], Early>,
}

/// Steps of a call that arrived before its offer, waiting for it.
#[derive(Debug)]
struct Early {
    link: LinkId,
    since: u64,
    steps: BTreeMap<u32, CallSignal>,
}

/// Media goes directly between the devices where the level allows it (SPEC §4: levels 3–5). Off: every call is relay
/// only, through TURN, whatever the level (the maintainer's "nothing directly" rule, D-189). Reserved for a future
/// opt-in secret chat, which would decide it per link.
pub(crate) const DIRECT_MEDIA: bool = false;

/// Only relay candidates leave for a contact at this level: always while [`DIRECT_MEDIA`] is off, and at levels 1–2
/// in any case (SPEC §4: IP privacy).
pub(crate) fn relay_only(level: u8) -> bool {
    level < 3 || !DIRECT_MEDIA
}

/// Relay tickets go to a contact at this level and are taken from it: level 3 and above (below, a contact's relay
/// would see this device's address, SPEC §4).
pub(crate) fn shares_tickets(level: u8) -> bool {
    level >= 3
}

fn not_found() -> Error {
    Error::new(code::NOT_FOUND, "no such call (it may have ended)")
}

fn busy(message: &str) -> Error {
    Error::new(code::BUSY, message.to_string())
}

impl Registry {
    /// A call by ID.
    pub(crate) fn get(&self, id: &[u8; 16]) -> Option<&Call> {
        self.calls.get(id)
    }

    /// The calls set up, ringing or running.
    pub(crate) fn live(&self) -> impl Iterator<Item = &Call> {
        self.calls.values().filter(|c| c.live())
    }

    fn live_on(&self, link: &LinkId) -> Option<&Call> {
        self.live().find(|c| &c.link == link)
    }

    fn step(&mut self, id: &[u8; 16], msg: CallStep, now: u64) -> Option<Out> {
        let c = self.calls.get_mut(id)?;
        let seq = c.next_out;
        c.next_out = c.next_out.checked_add(1)?;
        Some(Out::Send(
            c.link,
            CallSignal {
                v: CALL_VERSION,
                call: *id,
                seq,
                ts: now,
                msg,
            },
        ))
    }

    fn end(&mut self, id: &[u8; 16], reason: HangupReason, now: u64) {
        if let Some(c) = self.calls.get_mut(id) {
            c.phase = CallPhase::Ended;
            c.reason = Some(reason);
            c.ended_ms = Some(now);
            c.offer_sdp = None;
            c.pending.clear();
            c.gap_since = None;
        }
    }

    /// The app rings a contact at `level` here with its offer. Non-relay candidates are removed from the SDP at
    /// levels 1–2, and `tickets` (for the contact's use of this node's relays) go only to level 3 and above.
    #[allow(
        clippy::too_many_arguments,
        reason = "each is one fact of a new call; a struct for one caller adds nothing"
    )]
    pub(crate) fn start(
        &mut self,
        id: [u8; 16],
        link: LinkId,
        level: u8,
        media: CallMedia,
        sdp: &str,
        tickets: Vec<RelayTicket>,
        now: u64,
    ) -> Result<Vec<Out>> {
        if self.calls.contains_key(&id) {
            return Err(Error::internal("call id collision"));
        }
        if self.live_on(&link).is_some() {
            return Err(busy("a call with this contact is already set up"));
        }
        if self.live().count() >= MAX_CALLS {
            return Err(busy("too many calls at once"));
        }
        let relay_only = relay_only(level);
        let sdp = outgoing_sdp(sdp, relay_only)?;
        let relays = if shares_tickets(level) {
            tickets
        } else {
            Vec::new()
        };
        self.calls.insert(
            id,
            Call {
                id,
                link,
                direction: CallDirection::Outgoing,
                media,
                phase: CallPhase::Calling,
                relay_only,
                shares_tickets: shares_tickets(level),
                started_ms: now,
                answered_ms: None,
                offer_sdp: None,
                their_tickets: Vec::new(),
                reason: None,
                clock_in_ms: None,
                their_screen: false,
                offer_fp: sdp_fingerprint(&sdp),
                emoji: None,
                ended_ms: None,
                next_out: 1,
                next_in: 1,
                pending: BTreeMap::new(),
                gap_since: None,
            },
        );
        let send = self
            .step(&id, CallStep::Offer(CallOffer { media, sdp, relays }), now)
            .ok_or_else(|| Error::internal("call step"))?;
        Ok(vec![send, Out::Changed(id)])
    }

    /// The app answers an incoming call.
    pub(crate) fn answer(
        &mut self,
        id: &[u8; 16],
        sdp: &str,
        tickets: Vec<RelayTicket>,
        now: u64,
    ) -> Result<Vec<Out>> {
        let c = self.calls.get_mut(id).ok_or_else(not_found)?;
        if c.direction != CallDirection::Incoming || c.phase != CallPhase::Incoming {
            return Err(Error::new(
                code::BAD_REQUEST,
                "this call is not ringing here",
            ));
        }
        let sdp = outgoing_sdp(sdp, c.relay_only)?;
        let relays = if c.shares_tickets {
            tickets
        } else {
            Vec::new()
        };
        c.phase = CallPhase::Answered;
        c.answered_ms = Some(now);
        c.offer_sdp = None;
        c.set_emoji(&sdp);
        let send = self
            .step(id, CallStep::Answer(CallAnswer { sdp, relays }), now)
            .ok_or_else(|| Error::internal("call step"))?;
        Ok(vec![send, Out::Changed(*id)])
    }

    /// The app's ICE candidates: at levels 1–2 only relay candidates leave.
    pub(crate) fn ice(
        &mut self,
        id: &[u8; 16],
        candidates: Vec<CallCandidate>,
        end: bool,
        now: u64,
    ) -> Result<Vec<Out>> {
        let c = self
            .calls
            .get(id)
            .filter(|c| c.live())
            .ok_or_else(not_found)?;
        if candidates.len() > antenna_proto::call::MAX_CANDIDATES
            || !candidates.iter().all(CallCandidate::valid)
        {
            return Err(Error::bad_request("an ICE candidate is malformed"));
        }
        let candidates: Vec<CallCandidate> = candidates
            .into_iter()
            .filter(|k| !c.relay_only || k.kind() == Some("relay"))
            .collect();
        if candidates.is_empty() && !end {
            return Ok(Vec::new());
        }
        let send = self
            .step(id, CallStep::Ice(CallIce { candidates, end }), now)
            .ok_or_else(|| Error::internal("call step"))?;
        Ok(vec![send])
    }

    /// The app's new offer or answer during an answered call.
    pub(crate) fn renegotiate(
        &mut self,
        id: &[u8; 16],
        kind: SdpKind,
        sdp: &str,
        now: u64,
    ) -> Result<Vec<Out>> {
        let c = self.calls.get(id).ok_or_else(not_found)?;
        if c.phase != CallPhase::Answered {
            return Err(Error::bad_request("the call is not answered"));
        }
        let sdp = outgoing_sdp(sdp, c.relay_only)?;
        let send = self
            .step(
                id,
                CallStep::Renegotiate(CallRenegotiate { kind, sdp }),
                now,
            )
            .ok_or_else(|| Error::internal("call step"))?;
        Ok(vec![send])
    }

    /// A `record` step of this side during an answered call (PROTOCOL §26.8), in the call's order.
    pub(crate) fn record(&mut self, id: &[u8; 16], step: RecordStep, now: u64) -> Result<Vec<Out>> {
        if !self
            .calls
            .get(id)
            .is_some_and(|c| c.phase == CallPhase::Answered)
        {
            return Err(Error::bad_request("the call is not running"));
        }
        let send = self
            .step(id, CallStep::Record(step), now)
            .ok_or_else(|| Error::internal("call step"))?;
        Ok(vec![send])
    }

    /// The app ends, declines or cancels a call.
    pub(crate) fn hangup(
        &mut self,
        id: &[u8; 16],
        reason: HangupReason,
        now: u64,
    ) -> Result<Vec<Out>> {
        if !self.calls.get(id).is_some_and(Call::live) {
            return Err(not_found());
        }
        let send = self
            .step(id, CallStep::Hangup(CallHangup { reason }), now)
            .ok_or_else(|| Error::internal("call step"))?;
        self.end(id, reason, now);
        Ok(vec![send, Out::Changed(*id)])
    }

    /// A step from the contact on `link`, at `level` here; "ringing" goes back from level 3 (SPEC §4). The node uses
    /// [`Self::receive_with`], which also takes closeness into account (PROTOCOL §30.1).
    #[cfg(test)]
    pub(crate) fn receive(
        &mut self,
        link: LinkId,
        level: u8,
        s: CallSignal,
        now: u64,
    ) -> std::result::Result<Vec<Out>, Refuse> {
        self.receive_with(link, level, level >= 3, s, now)
    }

    /// [`Self::receive`] where `presence` says whether "ringing" goes back (PROTOCOL §30.1: from level 3, or from a
    /// close or family contact; never to blocked or limited).
    pub(crate) fn receive_with(
        &mut self,
        link: LinkId,
        level: u8,
        presence: bool,
        s: CallSignal,
        now: u64,
    ) -> std::result::Result<Vec<Out>, Refuse> {
        if !s.valid() {
            return Err(Refuse::Malformed);
        }
        if let Some(c) = self
            .calls
            .get_mut(&s.call)
            .filter(|c| c.link == link && c.live())
        {
            let d = i64::try_from(now)
                .unwrap_or(i64::MAX)
                .saturating_sub(i64::try_from(s.ts).unwrap_or(i64::MAX));
            c.clock_in_ms = Some(c.clock_in_ms.map_or(d, |m| m.min(d)));
        }
        let known = self.calls.get(&s.call).filter(|c| c.link == link);
        match (known, &s.msg) {
            (None, CallStep::Offer(_)) => self.offer(link, level, presence, s, now),
            // A step that overtook its offer waits for it; one of a call that never comes is forgotten in time
            (None, _) => self.hold_early(link, level, s, now),
            (Some(c), _) if !c.live() => Ok(Vec::new()),
            (Some(_), _) => self.in_order(level, s, now),
        }
    }

    /// [`Self::receive`] for a contact the owner keeps at `limited` (PROTOCOL §30.1): an offer becomes a missed call
    /// at once, exactly as one that arrived after its ring time (§26.3): nothing rings and nothing goes back.
    pub(crate) fn receive_quietly(
        &mut self,
        link: LinkId,
        level: u8,
        mut s: CallSignal,
        now: u64,
    ) -> std::result::Result<Vec<Out>, Refuse> {
        if matches!(s.msg, CallStep::Offer(_)) {
            s.ts = now.saturating_sub(RING_MS + 1);
        }
        self.receive_with(link, level, false, s, now)
    }

    fn offer(
        &mut self,
        link: LinkId,
        level: u8,
        presence: bool,
        s: CallSignal,
        now: u64,
    ) -> std::result::Result<Vec<Out>, Refuse> {
        if level < 2 {
            return Err(Refuse::Level);
        }
        if s.seq != 1 || self.calls.contains_key(&s.call) {
            return Err(Refuse::Malformed);
        }
        let recent = self.offers.entry(link).or_default();
        while recent
            .front()
            .is_some_and(|t| now.saturating_sub(*t) >= 60_000)
        {
            recent.pop_front();
        }
        if recent.len() >= OFFERS_PER_MINUTE {
            return Err(Refuse::RateLimited);
        }
        recent.push_back(now);
        let CallStep::Offer(offer) = s.msg else {
            return Err(Refuse::Malformed);
        };
        let mut out = Vec::new();
        // Glare: both rang each other at once. The lower ID wins; this side drops its own offer and rings.
        if let Some(mine) = self.live_on(&link).map(|c| (c.id, c.direction, c.phase)) {
            let (mine_id, dir, phase) = mine;
            let simultaneous = dir == CallDirection::Outgoing
                && matches!(phase, CallPhase::Calling | CallPhase::Ringing)
                && s.call < mine_id;
            if !simultaneous {
                return Ok(self.refuse_busy(link, s.call, now));
            }
            self.end(&mine_id, HangupReason::Canceled, now);
            out.push(Out::Changed(mine_id));
        }
        if self.live().count() >= MAX_CALLS {
            return Ok(self.refuse_busy(link, s.call, now));
        }
        let relay_only = relay_only(level);
        let missed = now.saturating_sub(s.ts) > RING_MS;
        self.calls.insert(
            s.call,
            Call {
                id: s.call,
                link,
                direction: CallDirection::Incoming,
                media: offer.media,
                phase: CallPhase::Incoming,
                relay_only,
                shares_tickets: shares_tickets(level),
                started_ms: now,
                answered_ms: None,
                offer_fp: sdp_fingerprint(&offer.sdp),
                emoji: None,
                offer_sdp: Some(offer.sdp),
                their_tickets: if shares_tickets(level) {
                    offer.relays
                } else {
                    Vec::new()
                },
                reason: None,
                clock_in_ms: None,
                their_screen: false,
                ended_ms: None,
                next_out: 1,
                next_in: 2,
                pending: BTreeMap::new(),
                gap_since: None,
            },
        );
        if missed {
            // Arrived after the caller stopped ringing (a sleeping phone's mailbox): a missed call, not a ring
            self.end(&s.call, HangupReason::NoAnswer, now);
        } else if presence {
            // Presence only for level 3 and above (SPEC §4), or close and family (PROTOCOL §30.1)
            out.extend(self.step(&s.call, CallStep::Ringing, now));
        }
        out.push(Out::Changed(s.call));
        out.extend(self.replay_early(link, level, &s.call, now));
        Ok(out)
    }

    /// A step of a call not known here: held until its offer comes ([`EARLY_KEEP_MS`]). Below level 2 an offer is
    /// refused anyway, so the step is dropped as before.
    fn hold_early(
        &mut self,
        link: LinkId,
        level: u8,
        s: CallSignal,
        now: u64,
    ) -> std::result::Result<Vec<Out>, Refuse> {
        if level < 2 || s.seq < 2 {
            return Ok(Vec::new());
        }
        if !self.early.contains_key(&s.call) && self.early.len() >= MAX_EARLY_CALLS {
            return Err(Refuse::RateLimited);
        }
        let e = self.early.entry(s.call).or_insert_with(|| Early {
            link,
            since: now,
            steps: BTreeMap::new(),
        });
        if e.link != link {
            return Ok(Vec::new());
        }
        if !e.steps.contains_key(&s.seq) && e.steps.len() >= MAX_PENDING {
            return Err(Refuse::RateLimited);
        }
        e.steps.insert(s.seq, s);
        Ok(Vec::new())
    }

    /// The steps that came before the offer of a call just set up here, in their order.
    fn replay_early(&mut self, link: LinkId, level: u8, id: &[u8; 16], now: u64) -> Vec<Out> {
        let Some(e) = self.early.remove(id) else {
            return Vec::new();
        };
        if e.link != link {
            return Vec::new();
        }
        let mut out = Vec::new();
        for (_, s) in e.steps {
            if !self.calls.get(id).is_some_and(Call::live) {
                break;
            }
            // A refused step stays a gap, exactly as if it had come after the offer
            if let Ok(o) = self.in_order(level, s, now) {
                out.extend(o);
            }
        }
        out
    }

    /// `hangup{busy}` for a call this node does not take; kept as ended, so its late steps are dropped.
    fn refuse_busy(&mut self, link: LinkId, id: [u8; 16], now: u64) -> Vec<Out> {
        let send = Out::Send(
            link,
            CallSignal {
                v: CALL_VERSION,
                call: id,
                seq: 1,
                ts: now,
                msg: CallStep::Hangup(CallHangup {
                    reason: HangupReason::Busy,
                }),
            },
        );
        self.calls.insert(
            id,
            Call {
                id,
                link,
                direction: CallDirection::Incoming,
                media: CallMedia::Audio,
                phase: CallPhase::Ended,
                relay_only: true,
                shares_tickets: false,
                started_ms: now,
                answered_ms: None,
                offer_sdp: None,
                their_tickets: Vec::new(),
                reason: Some(HangupReason::Busy),
                clock_in_ms: None,
                their_screen: false,
                offer_fp: None,
                emoji: None,
                ended_ms: Some(now),
                next_out: 2,
                next_in: 2,
                pending: BTreeMap::new(),
                gap_since: None,
            },
        );
        vec![send]
    }

    /// A step of a known live call: in order, held while a gap waits, a repeat dropped.
    fn in_order(
        &mut self,
        level: u8,
        s: CallSignal,
        now: u64,
    ) -> std::result::Result<Vec<Out>, Refuse> {
        let id = s.call;
        let Some(c) = self.calls.get_mut(&id) else {
            return Ok(Vec::new());
        };
        if s.seq < c.next_in {
            return Ok(Vec::new());
        }
        if s.seq > c.next_in {
            if c.pending.len() >= MAX_PENDING {
                return Err(Refuse::RateLimited);
            }
            c.pending.insert(s.seq, s.msg);
            c.gap_since.get_or_insert(now);
            return Ok(Vec::new());
        }
        let mut out = Vec::new();
        let mut next = Some(s.msg);
        while let Some(msg) = next {
            out.extend(self.apply(&id, level, msg, now)?);
            let Some(c) = self.calls.get_mut(&id) else {
                break;
            };
            if !c.live() {
                break;
            }
            c.next_in = c.next_in.saturating_add(1);
            next = c.pending.remove(&c.next_in);
            if c.pending.is_empty() {
                c.gap_since = None;
            }
        }
        Ok(out)
    }

    fn apply(
        &mut self,
        id: &[u8; 16],
        level: u8,
        msg: CallStep,
        now: u64,
    ) -> std::result::Result<Vec<Out>, Refuse> {
        let Some(c) = self.calls.get_mut(id) else {
            return Ok(Vec::new());
        };
        let outgoing = c.direction == CallDirection::Outgoing;
        match msg {
            CallStep::Offer(_) => Err(Refuse::Malformed),
            CallStep::Ringing if outgoing => {
                if c.phase == CallPhase::Calling {
                    c.phase = CallPhase::Ringing;
                    return Ok(vec![Out::Changed(*id)]);
                }
                Ok(Vec::new())
            }
            CallStep::Answer(a)
                if outgoing && matches!(c.phase, CallPhase::Calling | CallPhase::Ringing) =>
            {
                c.phase = CallPhase::Answered;
                c.answered_ms = Some(now);
                c.set_emoji(&a.sdp);
                if shares_tickets(level) {
                    c.their_tickets = a.relays;
                }
                Ok(vec![
                    Out::Signal(*id, CallSignalBody::Answer { sdp: a.sdp }),
                    Out::Changed(*id),
                ])
            }
            CallStep::Ice(i) => Ok(vec![Out::Signal(
                *id,
                CallSignalBody::Ice {
                    candidates: i.candidates,
                    end: i.end,
                },
            )]),
            CallStep::Renegotiate(r) if c.phase == CallPhase::Answered => Ok(vec![Out::Signal(
                *id,
                CallSignalBody::Renegotiate {
                    kind: r.kind,
                    sdp: r.sdp,
                },
            )]),
            CallStep::Hangup(h) => {
                self.end(id, h.reason, now);
                Ok(vec![Out::Changed(*id)])
            }
            CallStep::Record(RecordStep::Screen(on)) if c.phase == CallPhase::Answered => {
                if c.their_screen == on {
                    return Ok(Vec::new());
                }
                c.their_screen = on;
                Ok(vec![Out::Changed(*id)])
            }
            CallStep::Record(r) if c.phase == CallPhase::Answered && !r.after_call() => {
                Ok(vec![Out::Record(*id, r)])
            }
            // A ringing or an answer from the callee side, an answer twice, a renegotiation before the answer
            _ => Err(Refuse::Malformed),
        }
    }

    /// Timers: a call nobody answers, a gap that never fills, ended calls to forget.
    pub(crate) fn tick(&mut self, now: u64) -> Vec<Out> {
        let mut out = Vec::new();
        let mut give_up = Vec::new();
        let mut missed = Vec::new();
        let mut failed = Vec::new();
        for c in self.calls.values() {
            if !c.live() {
                continue;
            }
            let ringing_for = now.saturating_sub(c.started_ms);
            match (c.direction, c.phase) {
                (CallDirection::Outgoing, CallPhase::Calling | CallPhase::Ringing)
                    if ringing_for >= RING_MS =>
                {
                    give_up.push(c.id);
                }
                (CallDirection::Incoming, CallPhase::Incoming)
                    if ringing_for >= RING_MS + RING_GRACE_MS =>
                {
                    missed.push(c.id);
                }
                _ => {
                    if c.gap_since
                        .is_some_and(|t| now.saturating_sub(t) >= GAP_WAIT_MS)
                    {
                        failed.push(c.id);
                    }
                }
            }
        }
        for id in give_up {
            if let Ok(o) = self.hangup(&id, HangupReason::NoAnswer, now) {
                out.extend(o);
            }
        }
        for id in missed {
            self.end(&id, HangupReason::NoAnswer, now);
            out.push(Out::Changed(id));
        }
        for id in failed {
            if let Ok(o) = self.hangup(&id, HangupReason::Failed, now) {
                out.extend(o);
            }
        }
        self.calls.retain(|_, c| {
            c.ended_ms
                .is_none_or(|t| now.saturating_sub(t) < ENDED_KEEP_MS)
        });
        self.offers
            .retain(|_, q| q.back().is_some_and(|t| now.saturating_sub(*t) < 60_000));
        self.early
            .retain(|_, e| now.saturating_sub(e.since) < EARLY_KEEP_MS);
        out
    }

    /// A step of this call could not reach the contact: the call ends here as failed.
    pub(crate) fn link_failed(&mut self, id: &[u8; 16], now: u64) -> Vec<Out> {
        if !self.calls.get(id).is_some_and(Call::live) {
            return Vec::new();
        }
        self.end(id, HangupReason::Failed, now);
        vec![Out::Changed(*id)]
    }

    /// The link is gone (revoked): its call ends without a word to the contact.
    pub(crate) fn link_gone(&mut self, link: &LinkId, now: u64) -> Vec<Out> {
        let ids: Vec<[u8; 16]> = self
            .live()
            .filter(|c| &c.link == link)
            .map(|c| c.id)
            .collect();
        ids.into_iter()
            .map(|id| {
                self.end(&id, HangupReason::Failed, now);
                Out::Changed(id)
            })
            .collect()
    }
}

/// The SDP this side sends: relay candidates only at levels 1–2, and it must pass the §26.2 checks.
fn outgoing_sdp(sdp: &str, relay_only: bool) -> Result<String> {
    let sdp = if relay_only {
        relay_only_sdp(sdp)
    } else {
        sdp.to_string()
    };
    if !valid_sdp(&sdp) {
        return Err(Error::bad_request(
            "the SDP is not a DTLS-SRTP description with a SHA-256 or stronger fingerprint",
        ));
    }
    Ok(sdp)
}

#[cfg(test)]
mod tests;
