// SPDX-License-Identifier: AGPL-3.0-only
//! Calls on the node (`docs/PROTOCOL.md` §26, `docs/CONTROL.md` §35, D-157; experimental). The app runs WebRTC; this
//! daemon carries the signalling as `call` link requests, sealed with the link's session like `device` (not part of
//! the history), and enforces §26.2 whatever the app asks (SPEC §9): the rules themselves live in
//! [`crate::calls::registry`], the relays in [`crate::calls::grants`]. A `call` goes only to a contact whose node
//! announced `call/0`.

use std::{
    sync::{Arc, PoisonError, atomic::Ordering},
    time::Duration,
};

use antenna_proto::{
    LinkId, RoutingBlob,
    call::{
        CallCandidate, CallMedia, CallMessage, CallSignal, CallStep, GrantScope, HangupReason,
        SdpKind,
    },
    control::{
        CallInfo, CallServers, CallSignalEvent, CallsReply, RelayGrantAdd, RelayGrants, code,
    },
    link::{LinkRequest, LinkResponse},
};
use zeroize::Zeroizing;

use super::{FEAT_CALL, LinkRt, LinkShared, Session, call_ring::Queued, request};
use crate::{
    calls::{
        grants::{Grants, Shared, no_such_grant},
        registry::{Call, Out, relay_only, shares_tickets},
    },
    error::{Error, Result},
    events::NodeEvent,
    now_ms,
};

/// How often the timers run (ringing, gaps) and grants go to contacts that have not taken them.
const TICK: Duration = Duration::from_secs(1);
/// Grants are offered to a connected contact at most this often.
const GRANT_EVERY_MS: u64 = 15_000;
/// Grants kept per contact that shared them.
const MAX_RECEIVED: usize = 8;

fn link_of_hex(hex: &str) -> Option<LinkId> {
    data_encoding::HEXLOWER_PERMISSIVE
        .decode(hex.as_bytes())
        .ok()
        .and_then(|b| <[u8; 32]>::try_from(b).ok())
        .map(LinkId)
}

fn call_id(hex: &str) -> Result<[u8; 16]> {
    data_encoding::HEXLOWER_PERMISSIVE
        .decode(hex.as_bytes())
        .ok()
        .and_then(|b| <[u8; 16]>::try_from(b).ok())
        .ok_or_else(|| Error::bad_request("a call ID is 32 hex characters"))
}

fn refused(reason: &str) -> Error {
    match reason {
        "level" => Error::new(
            code::FORBIDDEN,
            "the contact does not take calls from you (you are at level 1 there)",
        ),
        "busy" => Error::new(code::BUSY, "the contact is in another call"),
        code::RATE_LIMITED => Error::new(
            code::RATE_LIMITED,
            "too many calls to this contact: wait a minute",
        ),
        code::READ_ONLY => Error::new(
            code::READ_ONLY,
            "the link waits for its owner (history divergence)",
        ),
        "malformed" => Error::new(
            code::UNKNOWN_COMMAND,
            "the contact's Antenna does not take this call: it may need an update",
        ),
        other => Error::new(code::REJECTED, format!("the contact refused: {other}")),
    }
}

/// The `call` event and reply of a call. `can_record`: the contact may be asked to record it (CONTROL §43).
fn info(c: &Call, contact: &str, can_record: bool) -> CallInfo {
    CallInfo {
        call: data_encoding::HEXLOWER.encode(&c.id),
        contact: contact.to_string(),
        link_id: c.link.to_hex(),
        direction: c.direction,
        media: c.media,
        phase: c.phase,
        relay_only: c.relay_only,
        started_ms: c.started_ms,
        answered_ms: c.answered_ms,
        offer_sdp: c.offer_sdp.clone(),
        reason: c.reason,
        can_record: can_record && c.phase != antenna_proto::control::CallPhase::Ended,
        contact_screen_captured: c.their_screen
            && c.phase != antenna_proto::control::CallPhase::Ended,
        sas_emoji: c
            .emoji
            .clone()
            .filter(|_| c.phase != antenna_proto::control::CallPhase::Ended),
    }
}

impl LinkShared {
    /// The contact's node takes calls (`call/0`, PROTOCOL §26).
    pub(crate) fn peer_supports_call(&self) -> bool {
        self.peer_feat.load(Ordering::SeqCst) & FEAT_CALL != 0
    }

    /// A `call` request of the contact: decrypted with the link's session, parsed strictly, checked against §26.2.
    pub(super) async fn serve_call(self: &Arc<Self>, blob: RoutingBlob) -> LinkResponse {
        let reject = |reason: &str| LinkResponse::Rejected {
            reason: reason.into(),
        };
        let me = self.clone();
        let msg = match tokio::task::spawn_blocking(move || me.open_ephemeral(&blob)).await {
            Ok(Ok(pt)) => antenna_proto::from_cbor::<CallMessage>(&pt)
                .ok()
                .filter(CallMessage::valid),
            _ => None,
        };
        let Some(msg) = msg else {
            return reject("malformed");
        };
        // The contact's steps of this call come over the link (it holds its offer for a connection): this side's go
        // back the same way (D-201)
        if let CallMessage::Signal(s) = &msg
            && !self.held()
        {
            self.calls
                .by_link
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .insert(s.call);
        }
        self.take_call(msg, false)
    }

    /// A `call` message of the contact, over the link or from this node's mailbox (`batch`: its events and steps wait
    /// for [`Session::calls_flush`], D-201): checked against §26.2 whatever the app asks (SPEC §9).
    pub(super) fn take_call(self: &Arc<Self>, msg: CallMessage, batch: bool) -> LinkResponse {
        let reject = |reason: &str| LinkResponse::Rejected {
            reason: reason.into(),
        };
        if !msg.valid() {
            return reject("malformed");
        }
        // No calls before a request is accepted (CONTACTS §6.2, §6.4)
        if self.held() {
            return reject("level");
        }
        let level = self.trust.load(Ordering::SeqCst);
        let link = self.link_id.to_hex();
        // Closeness (PROTOCOL §30.1): a blocked contact's calls are taken and dropped (the caller hears no answer); a
        // limited contact's become missed calls without a ring
        let closeness = self.closeness();
        if closeness == antenna_proto::closeness::Closeness::Blocked {
            return LinkResponse::Ok;
        }
        let quiet = closeness == antenna_proto::closeness::Closeness::Limited;
        let presence = self.shares_presence();
        match msg {
            // A recording's steps after the call come outside its order: the call may be over and forgotten
            CallMessage::Signal(CallSignal {
                call,
                msg: CallStep::Record(step),
                ..
            }) if step.after_call() => match self.rec_after_call(call, step) {
                None => LinkResponse::Ok,
                Some(r) => reject(r),
            },
            CallMessage::Signal(s) => {
                let id = s.call;
                let r = {
                    let mut reg = self
                        .calls
                        .registry
                        .lock()
                        .unwrap_or_else(PoisonError::into_inner);
                    if quiet {
                        reg.receive_quietly(self.link_id, level, s, now_ms())
                    } else {
                        reg.receive_with(self.link_id, level, presence, s, now_ms())
                    }
                };
                match r {
                    Ok(outs) => {
                        // A step of the callee: its node has the offer, so no `end` ring is owed (PROTOCOL §26.9)
                        self.calls.offer_seen(&id);
                        if batch {
                            self.calls_batch(outs);
                        } else {
                            self.call_outs(outs);
                        }
                        LinkResponse::Ok
                    }
                    Err(f) => reject(f.reason()),
                }
            }
            // A relay only from a contact at level 3 or above: below, its operator must not see this device
            CallMessage::RelayGrant(g) if level >= 3 => {
                let r = self.grants_update(|gs| {
                    let full = gs
                        .received
                        .get(&link)
                        .is_some_and(|m| m.len() >= MAX_RECEIVED && !m.contains_key(&g.id));
                    if full {
                        return Err(Error::new(code::RATE_LIMITED, "too many grants"));
                    }
                    gs.receive(&link, g);
                    Ok(())
                });
                match r {
                    Ok(()) => LinkResponse::Ok,
                    Err(e) => reject(e.code),
                }
            }
            CallMessage::RelayGrant(_) => reject("level"),
            CallMessage::RelayRevoke { id } => {
                let _ = self.grants_update(|gs| {
                    gs.revoke(&link, &id);
                    Ok(())
                });
                LinkResponse::Ok
            }
        }
    }

    fn grants_update<T>(&self, f: impl FnOnce(&mut Grants) -> Result<T>) -> Result<T> {
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        let mut g = Grants::load(&db)?;
        let out = f(&mut g)?;
        g.save(&db)?;
        Ok(out)
    }

    /// Events for the app now; steps for the contact in order, in the background.
    pub(super) fn call_outs(self: &Arc<Self>, outs: Vec<Out>) {
        let e = emit(
            &self.events,
            &self.calls.registry,
            &self.label,
            self.may_record(),
            outs,
        );
        self.rec_follow(e.records, e.ended);
        // A held call's steps wait behind its held ones (PROTOCOL §26.9)
        let mut sends = Vec::new();
        for s in e.sends {
            let id = s.call;
            match self.calls.queue_if_held(&id, vec![s]) {
                Queued::NotHeld(v) => sends.extend(v),
                Queued::Held => {}
                Queued::Full => {
                    tracing::debug!("link {}: a held call's queue is full", self.short())
                }
            }
        }
        if sends.is_empty() {
            return;
        }
        let me = self.clone();
        tokio::spawn(async move {
            for s in sends {
                if let Err(e) = me.call_send(&CallMessage::Signal(s)).await {
                    tracing::debug!("link {}: call step not sent: {e}", me.short());
                }
            }
        });
    }

    /// Sends one `call` message: through the contact's mailbox when the link's messages go only there (D-201),
    /// otherwise over the live connection (or a new one).
    pub(crate) async fn call_send(self: &Arc<Self>, msg: &CallMessage) -> Result<()> {
        if self.held() {
            return Err(Error::new(
                code::NOT_ACCEPTED,
                "no calls until the message request is accepted",
            ));
        }
        if !self.peer_supports_call() {
            return Err(Error::new(
                code::UNKNOWN_COMMAND,
                "the contact's Antenna does not take calls yet: it needs an update",
            ));
        }
        if self.call_via_mailbox(msg) {
            return self.mbx_put_call(msg).await;
        }
        let conn = self.connect_raw().await?;
        let pt = Zeroizing::new(antenna_proto::to_cbor(msg)?);
        let me = self.clone();
        let blob = tokio::task::spawn_blocking(move || me.seal_ephemeral(&pt))
            .await
            .map_err(|e| Error::internal(e.to_string()))??;
        self.touch();
        match request(&conn, &LinkRequest::Call { blob }).await? {
            LinkResponse::Ok => Ok(()),
            LinkResponse::Rejected { reason } => Err(refused(&reason)),
            other => Err(Error::network(format!("call: {other:?}"))),
        }
    }
}

/// What [`emit`] leaves to its caller.
#[derive(Default)]
struct Emitted {
    /// Steps to send, in order.
    sends: Vec<CallSignal>,
    /// The contact's `record` steps, in the call's order (PROTOCOL §26.8).
    records: Vec<([u8; 16], antenna_proto::call::RecordStep)>,
    /// Calls that ended: a recording of them stops.
    ended: Vec<[u8; 16]>,
}

/// Sends the events of `outs` and returns the steps to send, in order, with what the recordings must hear.
fn emit(
    events: &tokio::sync::broadcast::Sender<NodeEvent>,
    registry: &std::sync::Mutex<crate::calls::registry::Registry>,
    contact: &str,
    can_record: bool,
    outs: Vec<Out>,
) -> Emitted {
    let mut e = Emitted::default();
    for o in outs {
        match o {
            Out::Changed(id) => {
                let i = registry
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .get(&id)
                    .map(|c| info(c, contact, can_record));
                if let Some(i) = i {
                    if i.phase == antenna_proto::control::CallPhase::Ended {
                        e.ended.push(id);
                    }
                    let _ = events.send(NodeEvent::Call(Box::new(i)));
                }
            }
            Out::Signal(id, signal) => {
                let _ = events.send(NodeEvent::CallSignal(Box::new(CallSignalEvent {
                    call: data_encoding::HEXLOWER.encode(&id),
                    contact: contact.to_string(),
                    signal,
                })));
            }
            Out::Send(_, s) => e.sends.push(s),
            Out::Record(id, step) => e.records.push((id, step)),
        }
    }
    e
}

impl Session {
    pub(super) fn grants(&self) -> Result<Grants> {
        Grants::load(&self.db.lock().unwrap_or_else(PoisonError::into_inner))
    }

    fn grants_update<T>(&self, f: impl FnOnce(&mut Grants) -> Result<T>) -> Result<T> {
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        let mut g = Grants::load(&db)?;
        let out = f(&mut g)?;
        g.save(&db)?;
        Ok(out)
    }

    pub(super) fn level_of_hex(&self, hex: &str) -> u8 {
        link_of_hex(hex).map_or(0, |l| self.link_trust(&l))
    }

    /// The running link of a contact, with the contact's label.
    fn call_rt(&self, contact: &str) -> Result<Arc<LinkRt>> {
        let row = self.find_link(contact)?;
        self.rt(&row.link_id)
    }

    /// The running link of a call.
    pub(super) fn call_of(&self, hex: &str) -> Result<([u8; 16], Arc<LinkRt>)> {
        let id = call_id(hex)?;
        let link = self
            .calls
            .registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .get(&id)
            .map(|c| c.link)
            .ok_or_else(|| Error::new(code::NOT_FOUND, "no such call (it may have ended)"))?;
        Ok((id, self.rt(&link)?))
    }

    fn call_info(&self, id: &[u8; 16], contact: &str) -> Result<CallInfo> {
        let can_record = self
            .call_of(&data_encoding::HEXLOWER.encode(id))
            .is_ok_and(|(_, rt)| rt.shared.may_record());
        self.calls
            .registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .get(id)
            .map(|c| info(c, contact, can_record))
            .ok_or_else(|| Error::new(code::NOT_FOUND, "no such call (it may have ended)"))
    }

    /// Steps of the app's command: sent in order now; a step that cannot reach the contact ends the call as
    /// failed, and the app gets the error. An outgoing call whose callee's node is away is held instead and rings
    /// through the history, when that node takes it (PROTOCOL §26.9).
    async fn call_carry(&self, rt: &Arc<LinkRt>, id: &[u8; 16], outs: Vec<Out>) -> Result<()> {
        let shared = &rt.shared;
        let e = emit(
            &self.events,
            &self.calls.registry,
            &shared.label,
            shared.may_record(),
            outs,
        );
        shared.rec_follow(e.records, e.ended);
        let mut sends = match self.calls.queue_if_held(id, e.sends) {
            Queued::NotHeld(v) => v.into_iter(),
            Queued::Held => return Ok(()),
            Queued::Full => {
                return Err(Error::new(
                    code::BUSY,
                    "too many steps wait for the contact",
                ));
            }
        };
        while let Some(s) = sends.next() {
            let offer = matches!(s.msg, antenna_proto::call::CallStep::Offer(_));
            // Put into the mailbox, the offer is on the server, not yet at the callee's node (D-201)
            let direct = !shared.call_via_mailbox(&CallMessage::Signal(s.clone()));
            let sent = self.send_step(rt, &s).await;
            if sent.is_ok() && offer && direct {
                self.offer_delivered(id);
            }
            if let Err(e) = sent {
                let mut rest = vec![s];
                rest.extend(sends.by_ref());
                let e = if self.call_answered(id) {
                    match self.retry_answered(rt, id, e, rest).await {
                        Ok(()) => return Ok(()),
                        Err(e) => e,
                    }
                } else if self.hold_after(rt, id, &e, rest) {
                    return Ok(());
                } else {
                    e
                };
                let outs = self
                    .calls
                    .registry
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .link_failed(id, now_ms());
                let failed = emit(
                    &self.events,
                    &self.calls.registry,
                    &shared.label,
                    false,
                    outs,
                );
                shared.rec_follow(failed.records, failed.ended);
                return Err(e);
            }
        }
        Ok(())
    }

    /// A revoked link: its call ends without a word to the contact, its grants go.
    pub(in crate::node) fn calls_forget(&self, link: &LinkId, label: &str) {
        let outs = self
            .calls
            .registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .link_gone(link, now_ms());
        emit(&self.events, &self.calls.registry, label, false, outs);
        self.recordings_forget(link);
        let hex = link.to_hex();
        if let Err(e) = self.grants_update(|g| {
            g.link_gone(&hex);
            Ok(())
        }) {
            tracing::warn!("relay grants: {e}");
        }
    }

    /// `call_servers`.
    pub(crate) fn call_servers(&self, contact: &str, call: Option<&str>) -> Result<CallServers> {
        let rt = self.call_rt(contact)?;
        let link = rt.shared.link_id;
        let level = rt.shared.trust.load(Ordering::SeqCst);
        let mut servers = self
            .grants()?
            .tickets(&link.to_hex(), now_ms() / 1000, |h| self.level_of_hex(h));
        if let Some(hex) = call {
            let id = call_id(hex)?;
            let reg = self
                .calls
                .registry
                .lock()
                .unwrap_or_else(PoisonError::into_inner);
            let c = reg
                .get(&id)
                .filter(|c| c.link == link)
                .ok_or_else(|| Error::new(code::NOT_FOUND, "no such call with this contact"))?;
            if c.shares_tickets {
                servers.extend(c.their_tickets.iter().cloned());
            }
        }
        Ok(CallServers {
            servers,
            policy: if relay_only(level) { "relay" } else { "all" }.into(),
        })
    }

    /// `call_start`.
    pub(crate) async fn call_start(
        &self,
        contact: &str,
        media: CallMedia,
        sdp: &str,
    ) -> Result<CallInfo> {
        let rt = self.call_rt(contact)?;
        let shared = &rt.shared;
        if !shared.peer_supports_call() {
            return Err(Error::new(
                code::UNKNOWN_COMMAND,
                "the contact's Antenna does not take calls yet: it needs an update",
            ));
        }
        let level = shared.trust.load(Ordering::SeqCst);
        let tickets = if !shares_tickets(level) {
            Vec::new()
        } else {
            self.grants()?
                .tickets(&shared.link_id.to_hex(), now_ms() / 1000, |h| {
                    self.level_of_hex(h)
                })
        };
        let id = crate::crypto::random::<16>();
        let outs = self
            .calls
            .registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .start(id, shared.link_id, level, media, sdp, tickets, now_ms())?;
        self.ring_at_once(&rt, &id);
        self.call_carry(&rt, &id, outs).await?;
        self.call_info(&id, &shared.label)
    }

    /// `call_answer`.
    pub(crate) async fn call_answer(&self, call: &str, sdp: &str) -> Result<CallInfo> {
        let (id, rt) = self.call_of(call)?;
        let shared = &rt.shared;
        let level = shared.trust.load(Ordering::SeqCst);
        let tickets = if !shares_tickets(level) {
            Vec::new()
        } else {
            self.grants()?
                .tickets(&shared.link_id.to_hex(), now_ms() / 1000, |h| {
                    self.level_of_hex(h)
                })
        };
        let outs = self
            .calls
            .registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .answer(&id, sdp, tickets, now_ms())?;
        self.call_carry(&rt, &id, outs).await?;
        self.call_info(&id, &shared.label)
    }

    /// `call_ice`.
    pub(crate) async fn call_ice(
        &self,
        call: &str,
        candidates: Vec<CallCandidate>,
        end: bool,
    ) -> Result<()> {
        let (id, rt) = self.call_of(call)?;
        let outs = self
            .calls
            .registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .ice(&id, candidates, end, now_ms())?;
        self.call_carry(&rt, &id, outs).await
    }

    /// `call_renegotiate`.
    pub(crate) async fn call_renegotiate(
        &self,
        call: &str,
        kind: SdpKind,
        sdp: &str,
    ) -> Result<()> {
        let (id, rt) = self.call_of(call)?;
        let outs = self
            .calls
            .registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .renegotiate(&id, kind, sdp, now_ms())?;
        self.call_carry(&rt, &id, outs).await
    }

    /// `call_hangup`: ends here at once; the contact is told if it can be reached.
    pub(crate) async fn call_hangup(&self, call: &str, reason: HangupReason) -> Result<CallInfo> {
        let (id, rt) = self.call_of(call)?;
        let outs = self
            .calls
            .registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .hangup(&id, reason, now_ms())?;
        if let Err(e) = self.call_carry(&rt, &id, outs).await {
            tracing::debug!("call: hangup not delivered: {e}");
        }
        self.call_info(&id, &rt.shared.label)
    }

    /// `calls`.
    pub(crate) fn calls_list(&self) -> Result<CallsReply> {
        let reg = self
            .calls
            .registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        let calls = reg
            .live()
            .map(|c| {
                let (label, can_record) = self
                    .rt(&c.link)
                    .map(|rt| (rt.shared.label.clone(), rt.shared.may_record()))
                    .unwrap_or_default();
                info(c, &label, can_record)
            })
            .collect();
        Ok(CallsReply { calls })
    }

    fn label_of_hex(&self, hex: &str) -> String {
        link_of_hex(hex)
            .and_then(|l| self.rt(&l).ok())
            .map(|rt| rt.shared.label.clone())
            .unwrap_or_default()
    }

    /// `relay_grants`.
    pub(crate) fn relay_grants(&self) -> Result<RelayGrants> {
        let (own, received) = self.grants()?.info(|h| self.label_of_hex(h));
        Ok(RelayGrants { own, received })
    }

    /// `relay_grant_add`: a new revision goes to the contacts it is shared with at their next connection.
    pub(crate) fn relay_grant_add(&self, r: RelayGrantAdd) -> Result<RelayGrants> {
        self.grants_update(|g| g.add_own(&r.id, r.urls, r.secret))?;
        self.relay_grants()
    }

    /// `relay_grant_share`: only with a contact at level 3 or above; sent now if the contact is reachable, otherwise
    /// at its next connection.
    pub(crate) async fn relay_grant_share(
        &self,
        id: &str,
        contact: &str,
        scope: GrantScope,
    ) -> Result<RelayGrants> {
        let rt = self.call_rt(contact)?;
        if rt.shared.trust.load(Ordering::SeqCst) < 3 {
            return Err(Error::new(
                code::FORBIDDEN,
                "a relay is shared only with a contact at level 3 or above",
            ));
        }
        let link = rt.shared.link_id.to_hex();
        self.grants_update(|g| {
            let own = g.own.get_mut(id).ok_or_else(no_such_grant)?;
            own.shared.insert(
                link.clone(),
                Shared {
                    scope,
                    delivered: 0,
                },
            );
            Ok(())
        })?;
        self.deliver_grants(&rt).await;
        self.relay_grants()
    }

    /// `relay_grant_unshare`: the contact is told to forget it (best effort; the relay operator's `antenna-relay
    /// grant remove` is what stops its tickets).
    pub(crate) async fn relay_grant_unshare(&self, id: &str, contact: &str) -> Result<RelayGrants> {
        let rt = self.call_rt(contact)?;
        let link = rt.shared.link_id.to_hex();
        self.grants_update(|g| {
            let own = g.own.get_mut(id).ok_or_else(no_such_grant)?;
            own.shared.remove(&link);
            Ok(())
        })?;
        let revoke = CallMessage::RelayRevoke { id: id.to_string() };
        if let Err(e) = rt.shared.call_send(&revoke).await {
            tracing::debug!("relay: revoke not delivered: {e}");
        }
        self.relay_grants()
    }

    /// `relay_grant_remove`: every contact it was shared with is told to forget it.
    pub(crate) async fn relay_grant_remove(&self, id: &str) -> Result<RelayGrants> {
        let links = self.grants_update(|g| {
            let own = g.own.remove(id).ok_or_else(no_such_grant)?;
            Ok(own.shared.into_keys().collect::<Vec<String>>())
        })?;
        let revoke = CallMessage::RelayRevoke { id: id.to_string() };
        for h in links {
            if let Some(rt) = link_of_hex(&h).and_then(|l| self.rt(&l).ok())
                && let Err(e) = rt.shared.call_send(&revoke).await
            {
                tracing::debug!("relay: revoke not delivered: {e}");
            }
        }
        self.relay_grants()
    }

    /// Sends a contact the own grants it has not taken in their current revision.
    async fn deliver_grants(&self, rt: &Arc<LinkRt>) {
        let shared = &rt.shared;
        if !shared.peer_supports_call() {
            return;
        }
        let link = shared.link_id.to_hex();
        let pending = match self.grants() {
            Ok(g) => g.undelivered(&link),
            Err(_) => return,
        };
        for g in pending {
            let (id, rev) = (g.id.clone(), g.rev);
            match shared.call_send(&CallMessage::RelayGrant(g)).await {
                Ok(()) => {
                    let _ = self.grants_update(|gs| {
                        if let Some(s) = gs.own.get_mut(&id).and_then(|o| o.shared.get_mut(&link)) {
                            s.delivered = s.delivered.max(rev);
                        }
                        Ok(())
                    });
                }
                Err(e) => {
                    tracing::debug!("link {}: relay grant not delivered: {e}", shared.short())
                }
            }
        }
    }

    /// The timers of calls, and grants to connected contacts that have not taken them.
    pub(in crate::node) async fn calls_loop(self: Arc<Self>) {
        let mut tick = tokio::time::interval(TICK);
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        let mut last_grants = 0u64;
        let mut last_rec_try = 0u64;
        let mut ticks = 0u32;
        loop {
            tokio::select! {
                _ = tick.tick() => {}
                _ = self.closed_wait() => break,
            }
            let now = now_ms();
            let outs = self
                .calls
                .registry
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .tick(now);
            for o in outs {
                let link = match &o {
                    Out::Send(l, _) => *l,
                    Out::Changed(id) | Out::Signal(id, _) | Out::Record(id, _) => match self
                        .calls
                        .registry
                        .lock()
                        .unwrap_or_else(PoisonError::into_inner)
                        .get(id)
                    {
                        Some(c) => c.link,
                        None => continue,
                    },
                };
                if let Ok(rt) = self.rt(&link) {
                    rt.shared.call_outs(vec![o]);
                }
            }
            // Steps read from a mailbox whose read did not flush them (a backstop: every read flushes its own)
            self.calls_flush();
            self.calls_by_link_tick();
            self.held_tick(now);
            // The app opened after a call rang through the history: dial its callers (PROTOCOL §26.9)
            ticks = ticks.saturating_add(1);
            if ticks == 1 || ticks == 5 {
                self.dial_callers();
            }
            self.recordings_tick(now, &mut last_rec_try).await;
            if now.saturating_sub(last_grants) >= GRANT_EVERY_MS {
                last_grants = now;
                let links: Vec<String> = match self.grants() {
                    Ok(g) => g
                        .own
                        .values()
                        .flat_map(|o| {
                            o.shared
                                .iter()
                                .filter(|(_, s)| s.delivered < o.rev)
                                .map(|(l, _)| l.clone())
                        })
                        .collect(),
                    Err(_) => continue,
                };
                for h in links {
                    if let Some(rt) = link_of_hex(&h).and_then(|l| self.rt(&l).ok())
                        && (rt.shared.live_conn().is_some() || rt.shared.calls_by_mailbox())
                    {
                        self.deliver_grants(&rt).await;
                    }
                }
            }
        }
    }
}
