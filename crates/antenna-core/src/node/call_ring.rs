// SPDX-License-Identifier: AGPL-3.0-only
//! A call to a node that cannot be reached (`docs/PROTOCOL.md` §26.9, D-178; experimental): the caller's side.
//!
//! A phone whose app is closed runs no node, and a link at trust 1–2 with the mailboxes on sleeps, so a live offer
//! often has nowhere to go. At `call_start` the caller's node writes one signed `call_ring` message into the history
//! (server first, D-181): it goes into the contact's mailbox at once, whose push wakes the phone, and the phone's
//! notification extension rings by the callee's closeness rules. When the link's messages go only through the
//! mailbox (D-189), the offer and every later step go there too, beside the ring (D-201, `call_mailbox`): the phone's
//! app finds them when it opens. Otherwise, without a live connection the offer is not tried directly: the call keeps
//! ringing on the caller's side and its steps are held in order ([`crate::calls::ring::Held`]); when the ring
//! arrives, or the person opens the app, the callee's node dials the caller (`dial_caller`, `dial_callers`), and on
//! that connection the held steps are handed over in order. A call that ends before the callee's node showed it has
//! the offer (a step of the callee, or the offer handed over on a connection) sends a second `call_ring` with `end`,
//! which stops the phone's ringing.
//!
//! A contact rings this way when its node announced `call-ring/0` or has a mailbox (its feature list may be from
//! before its update, [`LinkShared::may_ring_through_history`]); otherwise a call fails as before.

use std::{
    sync::{Arc, PoisonError, atomic::Ordering},
    time::Duration,
};

use antenna_proto::{
    Body, MessageType,
    call::{CallMessage, CallRingBody, CallSignal, CallStep},
    control::{CallDirection, CallPhase, code},
};

use super::{LinkRt, LinkShared, Session};
use crate::{
    calls::{
        Hub,
        ring::{self, Held, MAX_HELD_STEPS},
    },
    error::{Error, Result},
    now_ms,
};

/// [`LinkShared::peer_feat`] bit: the contact's node takes `call_ring` messages (`call-ring/0`, PROTOCOL §26.9).
pub(super) const FEAT_CALL_RING: u64 = 1 << 18;
/// How long the live offer may take (dial and answer) before the callee's node counts as away.
pub(super) const OFFER_WAIT: Duration = Duration::from_secs(4);
/// The pause after a hand-over that did not go through, before the next one.
const RETRY_MS: u64 = 2_000;
/// How long a step of an answered call is tried again while the contact's node is not reached (a network change,
/// [`Session::retry_answered`]). Longer than the app's wait for a lost media path (30 s, `callReconnectLimit`): the
/// app ends a call that does not come back, and its hang-up stops the tries. Shorter, this ended a call whose network
/// came back after 20 s of its ICE restart's tries, inside the app's wait (`tests/call_reconnect.rs`).
pub(super) const ANSWERED_RETRY_MS: u64 = 35_000;
/// The pause between two tries of such a step.
const ANSWERED_RETRY_EVERY_MS: u64 = 1_000;

/// What became of steps given to the held queue.
pub(super) enum Queued {
    /// The call holds nothing now: send them directly.
    NotHeld(Vec<CallSignal>),
    /// They wait behind the held steps.
    Held,
    /// The queue is full: the call cannot go on.
    Full,
}

impl Hub {
    /// Puts `steps` behind the call's held steps, if it has any (their order is the call's order).
    pub(super) fn queue_if_held(&self, id: &[u8; 16], steps: Vec<CallSignal>) -> Queued {
        let mut held = self.held.lock().unwrap_or_else(PoisonError::into_inner);
        match held.get_mut(id) {
            Some(h) if !h.steps.is_empty() || h.busy => {
                if h.steps.len().saturating_add(steps.len()) > MAX_HELD_STEPS {
                    return Queued::Full;
                }
                h.steps.extend(steps);
                Queued::Held
            }
            _ => Queued::NotHeld(steps),
        }
    }

    /// A step of the callee arrived for this outgoing call: the callee's node has the offer, so an `end` ring is not
    /// owed when the call ends (its hang-up reaches that node as a step).
    pub(super) fn offer_seen(&self, id: &[u8; 16]) {
        if let Some(h) = self
            .held
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .get_mut(id)
        {
            h.offer_delivered = true;
        }
    }
}

/// An error that means "the contact's node was not reached", as opposed to its answer.
fn unreachable(e: &Error) -> bool {
    e.code == code::NETWORK
}

impl LinkShared {
    /// The contact's node takes `call_ring` messages (`call-ring/0`, PROTOCOL §26.9).
    pub(crate) fn peer_supports_call_ring(&self) -> bool {
        self.peer_feat.load(Ordering::SeqCst) & FEAT_CALL_RING != 0
    }

    /// A call to this contact may ring through the history: its node announced `call-ring/0`, or it has a mailbox and
    /// its feature list may be stale. Links at trust 1–2 sleep (MAILBOX §9.5) and exchange features only on a live
    /// connection, so a contact that updated since the last exchange still shows the list of its older build. A node
    /// that really is older refuses the message (it parses `control` bodies strictly): it drops the mailbox copy, the
    /// caller's queue marks the message failed after its tries, and the caller's chain shows one message missing there
    /// until that node updates and the resend fills it (PROTOCOL §16). A call that cannot ring a sleeping phone is
    /// worth that.
    pub(crate) fn may_ring_through_history(&self) -> bool {
        self.peer_supports_call_ring() || self.peer_takes_mailbox()
    }

    /// Writes a `call_ring` message into the history and sends it on: into the contact's mailbox now, which wakes its
    /// phone (MAILBOX §6.4), and through the queue whenever the contact is reachable.
    pub(super) fn send_call_ring(self: &Arc<Self>, body: CallRingBody) {
        let me = self.clone();
        tokio::spawn(async move {
            let sh = me.clone();
            // `append` records the ring in its own transaction (the putter must see it with the message)
            let written = tokio::task::spawn_blocking(move || {
                sh.append(MessageType::Control, Body::CallRing(body))
                    .map(|_| ())
            })
            .await
            .map_err(|e| Error::internal(e.to_string()))
            .and_then(|r| r);
            if let Err(e) = written {
                tracing::warn!("link {}: call ring not written: {e}", me.short());
                return;
            }
            tracing::debug!(
                "link {}: call ring{} written",
                me.short(),
                if body.end { " end" } else { "" }
            );
            me.mbx_own_action();
            // The queue puts the copy into the contact's mailbox at once when the link is not live (deliver_all)
            me.kick.notify_one();
        });
    }
}

impl Session {
    /// The steps of an outgoing call that did not reach the callee's node: held, and the callee's phone rung through
    /// the history. False when the call cannot be held (the contact's node is older, the call was answered or ended,
    /// the queue is full): the caller then fails the call as before.
    pub(super) fn hold_call(
        &self,
        rt: &Arc<LinkRt>,
        id: &[u8; 16],
        steps: Vec<CallSignal>,
    ) -> bool {
        let shared = &rt.shared;
        if !shared.may_ring_through_history() || steps.is_empty() {
            return false;
        }
        let media = {
            let reg = self
                .calls
                .registry
                .lock()
                .unwrap_or_else(PoisonError::into_inner);
            match reg.get(id) {
                Some(c)
                    if c.direction == CallDirection::Outgoing
                        && matches!(c.phase, CallPhase::Calling | CallPhase::Ringing) =>
                {
                    c.media
                }
                _ => return false,
            }
        };
        let ring_now = {
            let mut held = self
                .calls
                .held
                .lock()
                .unwrap_or_else(PoisonError::into_inner);
            let h = held.entry(*id).or_insert_with(|| Held {
                link: shared.link_id,
                media,
                // The offer is step 1: a later first step means the callee's node already has the offer
                offer_delivered: steps.first().is_some_and(|s| s.seq != 1),
                steps: Default::default(),
                rang: false,
                busy: false,
                next_try_ms: now_ms(),
            });
            if h.steps.len().saturating_add(steps.len()) > MAX_HELD_STEPS {
                return false;
            }
            h.steps.extend(steps);
            let ring_now = !h.rang && !h.offer_delivered;
            h.rang |= ring_now;
            ring_now
        };
        if ring_now {
            tracing::debug!(
                "link {}: the callee is away: the call rings through the history",
                shared.short()
            );
            shared.send_call_ring(CallRingBody {
                call: *id,
                media,
                end: false,
            });
        }
        true
    }

    /// Every new outgoing call rings through the history at once (PROTOCOL §26.9; server first, D-181), in parallel
    /// with the direct try of the offer: the phone rings as soon as the mailbox and the push carry it, and a live
    /// connection only makes the offer arrive sooner.
    pub(super) fn ring_at_once(&self, rt: &Arc<LinkRt>, id: &[u8; 16]) {
        let shared = &rt.shared;
        if !shared.may_ring_through_history() {
            return;
        }
        let Some(media) = self
            .calls
            .registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .get(id)
            .map(|c| c.media)
        else {
            return;
        };
        self.calls
            .held
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .insert(
                *id,
                Held {
                    link: shared.link_id,
                    media,
                    steps: Default::default(),
                    offer_delivered: false,
                    rang: true,
                    busy: false,
                    next_try_ms: now_ms().saturating_add(RETRY_MS),
                },
            );
        shared.send_call_ring(CallRingBody {
            call: *id,
            media,
            end: false,
        });
    }

    /// The offer reached the callee's node directly: a call held only for its ring hands nothing over.
    pub(super) fn offer_delivered(&self, id: &[u8; 16]) {
        if let Some(h) = self
            .calls
            .held
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .get_mut(id)
        {
            h.offer_delivered = true;
        }
    }

    /// Sends the offer with [`OFFER_WAIT`] as its limit when the callee's node could be rung through the history;
    /// any other step as before. Without a live connection the offer is not tried here at all: the call is held at
    /// once ([`Self::hold_after`] takes the `network` error) and handed over as soon as a connection comes up.
    pub(super) async fn send_step(&self, rt: &Arc<LinkRt>, s: &CallSignal) -> Result<()> {
        let msg = CallMessage::Signal(s.clone());
        // Through the mailbox the offer goes at once, beside the ring (D-201)
        if matches!(s.msg, CallStep::Offer(_))
            && rt.shared.may_ring_through_history()
            && !rt.shared.call_via_mailbox(&msg)
        {
            if rt.shared.live_conn().is_none() {
                return Err(Error::network(
                    "no live connection: the offer waits for one",
                ));
            }
            return tokio::time::timeout(OFFER_WAIT, rt.shared.call_send(&msg))
                .await
                .unwrap_or_else(|_| Err(Error::network("the offer was not taken in time")));
        }
        rt.shared.call_send(&msg).await
    }

    /// The call is answered here (media may flow: a step that cannot go now is tried again, not fatal).
    pub(super) fn call_answered(&self, id: &[u8; 16]) -> bool {
        self.calls
            .registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .get(id)
            .is_some_and(|c| c.phase == CallPhase::Answered)
    }

    /// The steps of an answered call after the first of them failed with `e`: while the contact's node is not
    /// reached they are sent again, in order, every second for up to [`ANSWERED_RETRY_MS`]. A phone that moves from
    /// Wi-Fi to cellular loses the link for a few seconds exactly when its ICE restart must reach the contact; ending
    /// the call then would end every call that changes networks. A repeat that did arrive is dropped by `seq` (§26.2).
    /// `Ok` also when the call ended meanwhile (nothing left to send).
    pub(super) async fn retry_answered(
        &self,
        rt: &Arc<LinkRt>,
        id: &[u8; 16],
        e: Error,
        steps: Vec<CallSignal>,
    ) -> Result<()> {
        if !unreachable(&e) {
            return Err(e);
        }
        let deadline = now_ms().saturating_add(ANSWERED_RETRY_MS);
        for s in steps {
            loop {
                tokio::time::sleep(Duration::from_millis(ANSWERED_RETRY_EVERY_MS)).await;
                if !self.call_answered(id) {
                    return Ok(());
                }
                match self.send_step(rt, &s).await {
                    Ok(()) => break,
                    Err(e) if unreachable(&e) && now_ms() < deadline => {}
                    Err(e) => return Err(e),
                }
            }
        }
        Ok(())
    }

    /// [`Self::hold_call`] for a step that failed with `e`: only when the contact's node was not reached.
    pub(super) fn hold_after(
        &self,
        rt: &Arc<LinkRt>,
        id: &[u8; 16],
        e: &Error,
        steps: Vec<CallSignal>,
    ) -> bool {
        unreachable(e) && self.hold_call(rt, id, steps)
    }

    /// The held calls each second (from `calls_loop`): a call that ended before its offer was handed over sends its
    /// `end` and is forgotten; the others try the callee's node again.
    pub(super) fn held_tick(self: &Arc<Self>, now: u64) {
        let mut ends = Vec::new();
        let mut tries = Vec::new();
        // Links whose held steps can go now: a live connection (the callee dialed back), or the contact's mailbox
        // (a put that failed is tried again, D-201)
        let held_links: std::collections::HashSet<antenna_proto::LinkId> = self
            .calls
            .held
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .values()
            .map(|h| h.link)
            .collect();
        if held_links.is_empty() {
            return;
        }
        let live: std::collections::HashSet<antenna_proto::LinkId> = held_links
            .into_iter()
            .filter(|l| {
                self.rt(l)
                    .is_ok_and(|rt| rt.shared.live_conn().is_some() || rt.shared.calls_by_mailbox())
            })
            .collect();
        {
            let reg = self
                .calls
                .registry
                .lock()
                .unwrap_or_else(PoisonError::into_inner);
            let mut held = self
                .calls
                .held
                .lock()
                .unwrap_or_else(PoisonError::into_inner);
            held.retain(|id, h| {
                let phase = reg.get(id).map(|c| c.phase);
                let ended = phase.is_none_or(|p| p == CallPhase::Ended);
                if ended && !h.offer_delivered {
                    if h.rang {
                        ends.push((
                            h.link,
                            CallRingBody {
                                call: *id,
                                media: h.media,
                                end: true,
                            },
                        ));
                    }
                    return false;
                }
                // Forgotten by the registry, or everything handed over (a call held only for its ring keeps its entry
                // until its offer is delivered or the call ends, so its `end` can still go)
                if phase.is_none() || (h.steps.is_empty() && !h.busy && h.offer_delivered) {
                    return false;
                }
                // Handed over only on a live connection: the callee's node dials this one when the ring arrives (or when
                // its app opens), and the queue's direct delivery of the ring connects to a node that is awake. A dial
                // from here would wait for its timeout on a node that sleeps, and hold the hand-over back meanwhile
                if !h.busy && !h.steps.is_empty() && now >= h.next_try_ms && live.contains(&h.link)
                {
                    h.busy = true;
                    tries.push((*id, h.link));
                }
                true
            });
        }
        for (link, body) in ends {
            if let Ok(rt) = self.rt(&link) {
                rt.shared.send_call_ring(body);
            }
        }
        for (id, link) in tries {
            let me = self.clone();
            tokio::spawn(async move { me.hand_over(id, link).await });
        }
    }

    /// Hands the held steps of a call over, in order, until one does not reach the callee's node.
    async fn hand_over(self: Arc<Self>, id: [u8; 16], link: antenna_proto::LinkId) {
        let rt = self.rt(&link).ok();
        let set_idle = |retry: bool| {
            let mut held = self
                .calls
                .held
                .lock()
                .unwrap_or_else(PoisonError::into_inner);
            if let Some(h) = held.get_mut(&id) {
                h.busy = false;
                if retry {
                    h.next_try_ms = now_ms().saturating_add(RETRY_MS);
                }
            }
        };
        let Some(rt) = rt else {
            set_idle(true);
            return;
        };
        loop {
            let next = self
                .calls
                .held
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .get(&id)
                .and_then(|h| h.steps.front().cloned());
            let Some(s) = next else {
                set_idle(false);
                return;
            };
            let msg = CallMessage::Signal(s.clone());
            // A step put into the mailbox is on the server, not yet at the callee's node (D-201)
            let direct = !rt.shared.call_via_mailbox(&msg);
            match rt.shared.call_send(&msg).await {
                Ok(()) => {
                    let mut held = self
                        .calls
                        .held
                        .lock()
                        .unwrap_or_else(PoisonError::into_inner);
                    if let Some(h) = held.get_mut(&id) {
                        if h.steps.front() == Some(&s) {
                            h.steps.pop_front();
                        }
                        if direct && matches!(s.msg, CallStep::Offer(_)) {
                            h.offer_delivered = true;
                            tracing::debug!(
                                "link {}: the held offer was handed over",
                                rt.shared.short()
                            );
                        }
                    }
                }
                Err(e) if unreachable(&e) => {
                    set_idle(true);
                    return;
                }
                // The callee's node answered with a refusal (busy, a level): the call ends here as failed; its offer
                // never arrived there, so the tick sends the `end` that stops the phone's ringing
                Err(e) => {
                    tracing::debug!(
                        "link {}: a held call step was refused: {e}",
                        rt.shared.short()
                    );
                    if let Some(h) = self
                        .calls
                        .held
                        .lock()
                        .unwrap_or_else(PoisonError::into_inner)
                        .get_mut(&id)
                    {
                        h.steps.clear();
                    }
                    let outs = self
                        .calls
                        .registry
                        .lock()
                        .unwrap_or_else(PoisonError::into_inner)
                        .link_failed(&id, now_ms());
                    rt.shared.call_outs(outs);
                    set_idle(true);
                    return;
                }
            }
        }
    }

    /// The callers whose calls rang here within the last minute (PROTOCOL §26.9): when the app opens, a caller whose
    /// offer has not come through the mailbox is dialled, so its held offer comes at once (D-201).
    pub(super) fn dial_callers(&self) {
        let links = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            ring::rang_recently(db.conn(), now_ms()).unwrap_or_default()
        };
        for (link, call) in links {
            if let Ok(rt) = self.rt(&link) {
                rt.shared.dial_caller(call);
            }
        }
    }
}
