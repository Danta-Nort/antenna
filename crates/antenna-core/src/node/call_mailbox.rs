// SPDX-License-Identifier: AGPL-3.0-only
//! A call's signalling through the mailboxes (`docs/PROTOCOL.md` §26.9, D-201; experimental with D-178, D-189).
//!
//! Server only (D-189) covers calls too: every `call` message (offer, answer, ICE candidates, ringing, renegotiation,
//! hang-up, recording steps, relay grants) to a contact whose messages go only through its mailbox is one frame in
//! that mailbox, `{"call": call-message}` inside the link's ratchet ([`MbxCall`]), with no push: the ring is the one
//! wake of a call (the `call_ring` message, D-178). The receiver's long poll (MAILBOX §4.8, `wait = 25`) returns as
//! soon as a frame lands, so a step takes one put and one wake. The link is never dialled for a call: the offer goes
//! into the mailbox at `call_start` beside the ring, the callee's node no longer dials the caller back, and the
//! links of levels 1–2 sleep through the whole call. The media path is unchanged (relay only, D-189).
//!
//! The order of a call is its `seq` (§26.2): the registry puts steps in order, and holds steps that came before their
//! offer, whatever order the mailbox gives them. The steps of one read are applied together and their events go out
//! after the read ([`Session::calls_flush`]), so an offer and its hang-up that waited together end as one missed call.
//!
//! A caller that holds its offer for a connection (a build before D-201, or one that writes to no mailbox) is still
//! served: when the offer has not come through the mailbox within [`OFFER_WAIT`] of the ring, the callee's node dials
//! it, and that call's steps go back over the link ([`crate::calls::Hub::by_link`]).

use std::{
    sync::{Arc, PoisonError},
    time::Duration,
};

use antenna_proto::{call::CallMessage, mailbox::MbxCall};
use zeroize::Zeroizing;

use super::{LinkShared, Session, call_ring::OFFER_WAIT};
use crate::{
    calls::registry::Out,
    error::{Error, Result},
    mailbox::frame::Put,
    now_ms,
};

/// How long the call steps read from the spool wait for the app's subscription before their events go anyway.
const SPOOL_HOLD_MS: u64 = 3_000;
/// Tries of one put while the servers answer `rate_limited`, and the pause between them.
const PUT_TRIES: u32 = 3;
const LIMITED_WAIT: Duration = Duration::from_millis(500);

impl LinkShared {
    /// A call's messages to this contact go through its mailbox (D-201): whenever the link's messages do (D-189).
    pub(crate) fn calls_by_mailbox(&self) -> bool {
        self.server_only()
    }

    /// `msg` goes to the contact through its mailbox: the link is for a call whose contact's steps came over it.
    pub(super) fn call_via_mailbox(&self, msg: &CallMessage) -> bool {
        if let CallMessage::Signal(s) = msg
            && self
                .calls
                .by_link
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .contains(&s.call)
        {
            return false;
        }
        self.calls_by_mailbox()
    }

    /// One `call` message into the contact's mailbox, without a push. `network` when no server took it: the caller
    /// treats it as a contact that was not reached (held, or tried again while the call is answered).
    pub(super) async fn mbx_put_call(self: &Arc<Self>, msg: &CallMessage) -> Result<()> {
        let pt = Zeroizing::new(antenna_proto::to_cbor(&MbxCall { call: msg.clone() })?);
        let Some(sealed) = self.mbx_seal_frame(pt).await? else {
            return Err(Error::network("no mailbox of the contact to write to"));
        };
        for _ in 0..PUT_TRIES {
            match self.mbx_put_sealed(&sealed, false).await? {
                Put::Done => return Ok(()),
                Put::Limited => tokio::time::sleep(LIMITED_WAIT).await,
                Put::Failed => break,
            }
        }
        Err(Error::network("no mailbox server took the call step"))
    }

    /// A `call` message of the contact read from this node's mailbox: applied now, its events after the read.
    pub(super) fn take_call_from_mailbox(self: &Arc<Self>, msg: CallMessage) {
        if let antenna_proto::link::LinkResponse::Rejected { reason } = self.take_call(msg, true) {
            // No answer goes back through a mailbox: the caller's call rings out (a refusal would also tell a level
            // 1–2 contact that this node read its mailbox, MAILBOX §9.5)
            tracing::debug!(
                "link {}: a call step from the mailbox refused: {reason}",
                self.short()
            );
        }
    }

    /// Outs of the contact's steps from the mailbox, for [`Session::calls_flush`].
    pub(super) fn calls_batch(&self, outs: Vec<Out>) {
        if outs.is_empty() {
            return;
        }
        self.calls
            .batch
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .entry(self.link_id)
            .or_default()
            .extend(outs);
    }

    /// The contact's call `call` rang here (PROTOCOL §26.9). Through the mailboxes its offer comes with the ring and
    /// nothing is dialled; a caller that holds its offer for a connection is dialled when the offer has not come
    /// within [`OFFER_WAIT`].
    pub(super) fn dial_caller(self: &Arc<Self>, call: [u8; 16]) {
        if self.live_conn().is_some() {
            return;
        }
        let me = self.clone();
        tokio::spawn(async move {
            if me.calls_by_mailbox() {
                tokio::time::sleep(OFFER_WAIT).await;
                let known = me
                    .calls
                    .registry
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .get(&call)
                    .is_some();
                if known || me.live_conn().is_some() {
                    return;
                }
                tracing::debug!(
                    "link {}: the offer did not come through the mailbox: dialing the caller",
                    me.short()
                );
            }
            if let Err(e) = me.connect_raw().await {
                tracing::debug!("link {}: the caller is not reachable: {e}", me.short());
            }
        });
    }
}

impl Session {
    /// The events and steps of the contacts' call steps read from the mailboxes (D-201): after each read, and every
    /// second as a backstop; while the spool's steps wait for the app ([`Self::calls_hold_for_app`]), not yet.
    pub(crate) fn calls_flush(&self) {
        if now_ms()
            < self
                .calls
                .batch_hold_until
                .load(std::sync::atomic::Ordering::SeqCst)
        {
            return;
        }
        let batch = std::mem::take(
            &mut *self
                .calls
                .batch
                .lock()
                .unwrap_or_else(PoisonError::into_inner),
        );
        for (link, outs) in batch {
            if let Ok(rt) = self.rt(&link) {
                rt.shared.call_outs(outs);
            }
        }
    }

    /// The spool's call steps were read before the app listens: their events wait for its subscription, at most
    /// [`SPOOL_HOLD_MS`].
    pub(crate) fn calls_hold_for_app(&self) {
        let pending = !self
            .calls
            .batch
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .is_empty();
        if pending {
            self.calls.batch_hold_until.store(
                now_ms().saturating_add(SPOOL_HOLD_MS),
                std::sync::atomic::Ordering::SeqCst,
            );
        }
    }

    /// The owner's app subscribed to the events: the call steps that waited for it go now.
    pub(crate) fn calls_release(&self) {
        self.calls
            .batch_hold_until
            .store(0, std::sync::atomic::Ordering::SeqCst);
        self.calls_flush();
    }

    /// The links with a call set up, ringing or running: their mailboxes are in every long poll (D-201).
    pub(crate) fn call_links(&self) -> Vec<antenna_proto::LinkId> {
        self.calls
            .registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .live()
            .map(|c| c.link)
            .collect()
    }

    /// Calls the registry forgot leave [`crate::calls::Hub::by_link`].
    pub(super) fn calls_by_link_tick(&self) {
        let reg = self
            .calls
            .registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        self.calls
            .by_link
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .retain(|id| reg.get(id).is_some());
    }
}
