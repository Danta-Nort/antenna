// SPDX-License-Identifier: AGPL-3.0-only
//! A link's side of closeness and the wake signal (`docs/PROTOCOL.md` §30, `docs/CONTROL.md` §42, D-174;
//! experimental): the owner's commands, the one bit announced to the contact, and what a blocked contact's messages
//! still do for the protocol. The rules themselves are in [`crate::closeness`].

use std::{
    sync::{Arc, PoisonError, atomic::Ordering},
    time::Duration,
};

use antenna_proto::{
    Body, MessageId, MessageType,
    closeness::{Closeness, ClosenessBody, WakeBody, WakeKind},
    control::{ContactsReply, RingStateInfo, WakeView, code},
    link::LinkResponse,
};
use iroh::endpoint::Connection;

use super::{LinkRt, LinkShared, Session, want_with_retry};
use crate::{
    closeness,
    error::{Error, Result},
    events::NodeEvent,
    now_ms,
    store::LinkRow,
};

/// [`LinkShared::peer_feat`] bit: the contact's node takes §30 (`closeness/0`).
pub(super) const FEAT_CLOSENESS: u64 = 1 << 16;

impl LinkShared {
    /// How close the owner keeps the contact now.
    pub(crate) fn closeness(&self) -> Closeness {
        Closeness::from_u8(self.closeness.load(Ordering::SeqCst))
    }

    /// This side shows the contact its presence now ([`closeness::shares_presence`]).
    pub(crate) fn shares_presence(&self) -> bool {
        closeness::shares_presence(self.trust.load(Ordering::SeqCst), self.closeness())
    }

    /// The contact's node takes closeness and wakes (`closeness/0`, PROTOCOL §30).
    pub(crate) fn peer_supports_closeness(&self) -> bool {
        self.peer_feat.load(Ordering::SeqCst) & FEAT_CLOSENESS != 0
    }

    /// Queues a `closeness` message when the bit the contact holds differs from the level now (PROTOCOL §30.2).
    /// Returns true when one was queued.
    fn announce_closeness(&self) -> Result<bool> {
        if !self.peer_supports_closeness() || self.held() || self.send_block().is_some() {
            return Ok(false);
        }
        let want = self.closeness().lets_wake();
        // Claimed under the DB lock before the message is written, so two announcements at once queue one message
        let told = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            let told = closeness::told(db.conn(), &self.link_id)?;
            // Never told reads as "no" on the other side
            if told.unwrap_or(false) == want {
                return Ok(false);
            }
            closeness::set_told(db.conn(), &self.link_id, Some(want))?;
            told
        };
        if let Err(e) = self.append(
            MessageType::Control,
            Body::Closeness(ClosenessBody { wake: want }),
        ) {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            closeness::set_told(db.conn(), &self.link_id, told)?;
            return Err(e);
        }
        Ok(true)
    }

    /// [`Self::announce_closeness`] off the async threads, then the delivery: the owner's own act, so a sleeping
    /// link may dial and the mailbox copy goes too.
    pub(super) fn spawn_closeness_announce(self: &Arc<Self>) {
        if !self.peer_supports_closeness() {
            return;
        }
        let me = self.clone();
        tokio::task::spawn_blocking(move || match me.announce_closeness() {
            Ok(true) => {
                tracing::debug!("link {}: closeness bit queued", me.short());
                me.want_dial();
                me.mbx_own_action();
                me.kick.notify_one();
            }
            Ok(false) => {}
            Err(e) => tracing::warn!("link {}: closeness: {e}", me.short()),
        });
    }

    /// The contact's "may wake" bit from the store, after its `closeness` message was applied.
    pub(super) fn reload_peer_wake(&self) {
        let v = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            closeness::peer_wake(db.conn(), &self.link_id).unwrap_or(false)
        };
        self.peer_wake.store(v, Ordering::SeqCst);
    }

    /// What follows a message from a blocked contact: only the protocol's own work (PROTOCOL §30.1). Nothing reaches
    /// the person, its agents, its notifications or the file pipeline.
    pub(super) fn after_receive_blocked(
        self: &Arc<Self>,
        rcv: crate::linksync::Received,
        conn: Option<&Connection>,
    ) -> LinkResponse {
        if rcv.may_ring_changed {
            self.reload_peer_wake();
        }
        if !rcv.missing.is_empty()
            && let Some(conn) = conn
        {
            let conn = conn.clone();
            let ids = rcv.missing;
            tokio::spawn(async move { want_with_retry(&conn, ids).await });
        }
        for id in &rcv.delivered {
            let _ = self.delivered.send(*id);
            self.emit_status(id, "delivered");
        }
        if rcv.mailbox {
            self.kick.notify_one();
        }
        if let Some(summary) = rcv.summary {
            let me = self.clone();
            tokio::spawn(async move { me.on_mbx_summary(summary).await });
        }
        if !rcv.requeue.is_empty() {
            let me = self.clone();
            tokio::spawn(async move { me.requeue(rcv.requeue).await });
        }
        // Groups (PROTOCOL §28): a blocked contact's invitation is never offered, but the group frames it carries as a
        // member or as the sequencer are the group's, as they are over a live connection; dropping them would stall
        // the whole group for this node
        let groups: Vec<Body> = rcv
            .groups
            .into_iter()
            .filter(|b| !matches!(b, Body::GroupInvite(_)))
            .collect();
        if !groups.is_empty() {
            self.on_group_bodies(groups);
        }
        if let Some((new, want)) = rcv.group_item {
            self.group_item_read(new, want);
        }
        self.emit_history();
        rcv.resp
    }
}

/// A wake's message ID from the control socket (64 hex).
fn wake_id(hex: &str) -> Result<MessageId> {
    data_encoding::HEXLOWER_PERMISSIVE
        .decode(hex.as_bytes())
        .ok()
        .and_then(|b| <[u8; 32]>::try_from(b).ok())
        .map(MessageId)
        .ok_or_else(|| Error::bad_request("a wake's ID is 64 hex characters"))
}

/// "in N min" for a refusal: when the next one may go.
fn wait_words(until_ms: u64, now: u64) -> String {
    let mins = until_ms.saturating_sub(now).div_ceil(60_000).max(1);
    if mins == 1 {
        "in a minute".into()
    } else {
        format!("in {mins} minutes")
    }
}

impl Session {
    fn active_row(&self, contact: &str) -> Result<LinkRow> {
        let row = self.find_link(contact)?;
        if self.link_held(&row.link_id) {
            return Err(Error::new(
                code::NOT_ACCEPTED,
                "this contact is not added yet: a level and a wake come after the request is accepted",
            ));
        }
        Ok(row)
    }

    /// `closeness_set` (CONTROL §42): the receiving rules apply from the next message, call or wake.
    pub async fn closeness_set(&self, contact: &str, level: &str) -> Result<ContactsReply> {
        let level = Closeness::parse(level).ok_or_else(|| {
            Error::bad_request("the level is blocked, limited, normal, close or family")
        })?;
        let row = self.active_row(contact)?;
        {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            closeness::set_level(db.conn(), &row.link_id, level)?;
        }
        if let Ok(rt) = self.rt(&row.link_id) {
            rt.shared.closeness.store(level.to_u8(), Ordering::SeqCst);
            rt.shared.emit_contact();
            // Right after pairing the contact's features may not be known yet: find out, so "you may wake me" goes now
            // (otherwise it goes at the next features exchange)
            if level.lets_wake() != row.closeness.lets_wake() {
                rt.shared.learn_features(Duration::from_secs(3)).await;
            }
            rt.shared.spawn_closeness_announce();
            // A blocked contact got no picture changes (PROTOCOL §30.1): unblocked, it catches up now
            if row.closeness == Closeness::Blocked && level != Closeness::Blocked {
                let sh = rt.shared.clone();
                tokio::task::spawn_blocking(move || match sh.sync_pictures() {
                    Ok(0) => {}
                    Ok(_) => sh.kick.notify_one(),
                    Err(e) => tracing::warn!("pictures: {e}"),
                });
                // Nor name changes (PROTOCOL §31.1)
                rt.shared.spawn_name_sync();
            }
        }
        self.receipt(
            &row.link_id,
            "owner",
            "closeness",
            "changed",
            &format!("{} -> {}", row.closeness.as_str(), level.as_str()),
            None,
            None,
        );
        let all = self.contacts().await?;
        Ok(ContactsReply {
            contacts: all
                .contacts
                .into_iter()
                .filter(|c| c.link_id == row.link_id.to_hex())
                .collect(),
            pending: Vec::new(),
        })
    }

    /// The contact lets this side wake it, and its node takes the signal.
    pub(crate) fn may_ring(rt: Option<&Arc<LinkRt>>) -> bool {
        rt.is_some_and(|rt| {
            rt.shared.peer_supports_closeness() && rt.shared.peer_wake.load(Ordering::SeqCst)
        })
    }

    /// `ring_state` (CONTROL §42).
    pub fn ring_state(&self, contact: &str) -> Result<RingStateInfo> {
        let row = self.active_row(contact)?;
        self.ring_state_of(&row)
    }

    fn ring_state_of(&self, row: &LinkRow) -> Result<RingStateInfo> {
        let rt = self.rt(&row.link_id).ok();
        let now = now_ms();
        let may_ring = Self::may_ring(rt.as_ref());
        let level = rt
            .as_ref()
            .map(|rt| rt.shared.closeness())
            .unwrap_or(row.closeness);
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        let (next_wake_ms, next_sos_ms) = closeness::next_times(db.conn(), &row.link_id, now)?;
        Ok(RingStateInfo {
            contact: row.label.clone(),
            link_id: row.link_id.to_hex(),
            closeness: level.as_str().into(),
            may_ring,
            next_wake_ms,
            next_sos_ms,
            ringing: closeness::ringing(db.conn(), &row.link_id, &row.label, now)?,
        })
    }

    /// `ring_send` (CONTROL §42): a person's wake or SOS, as a history message (PROTOCOL §30.3).
    pub async fn ring_send(&self, contact: &str, kind: &str) -> Result<RingStateInfo> {
        let kind = WakeKind::parse(kind)
            .filter(|k| k.rings())
            .ok_or_else(|| Error::bad_request("the kind is wake or sos"))?;
        let row = self.active_row(contact)?;
        let rt = self.rt(&row.link_id)?;
        rt.shared.learn_features(Duration::from_secs(3)).await;
        // TESTS ONLY (debug builds): a sender that ignores the contact's word and its own count, so the test sees the
        // receiver's rule hold by itself
        let anyway = self.cfg.pairing_tamper == crate::pairing::Tamper::RingAnyway;
        if !rt.shared.peer_supports_closeness() {
            return Err(Error::new(
                code::FORBIDDEN,
                "the contact's Antenna does not take a wake yet: it needs an update",
            ));
        }
        if !anyway && !Self::may_ring(Some(&rt)) {
            return Err(Error::new(
                code::FORBIDDEN,
                "only someone who made you family can be woken: they have not",
            ));
        }
        let now = now_ms();
        let (next_wake, next_sos) = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            closeness::next_times(db.conn(), &row.link_id, now)?
        };
        let next = if kind == WakeKind::Sos {
            next_sos
        } else {
            next_wake
        };
        if !anyway && next > now {
            return Err(Error::new(
                code::RATE_LIMITED,
                format!(
                    "{} can go again {}",
                    if kind == WakeKind::Sos {
                        "an SOS"
                    } else {
                        "a wake"
                    },
                    wait_words(next, now)
                ),
            ));
        }
        self.send_wake(
            &row,
            &rt,
            WakeBody {
                kind,
                reference: None,
            },
        )
        .await?;
        self.ring_state_of(&row)
    }

    /// `ring_answer` (CONTROL §42): the owner's answer to a wake that rang here.
    pub async fn ring_answer(
        &self,
        contact: &str,
        id: &str,
        answer: &str,
    ) -> Result<RingStateInfo> {
        if !closeness::ANSWERS.contains(&answer) {
            return Err(Error::bad_request("the answer is ok, dismiss or answer"));
        }
        let row = self.active_row(contact)?;
        let id = wake_id(id)?;
        {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            closeness::answer(db.conn(), &row.link_id, &id, answer, now_ms())?;
        }
        if answer == "ok" {
            let rt = self.rt(&row.link_id)?;
            if rt.shared.peer_supports_closeness() {
                self.send_wake(
                    &row,
                    &rt,
                    WakeBody {
                        kind: WakeKind::Ok,
                        reference: Some(id),
                    },
                )
                .await?;
            }
        }
        self.ring_state_of(&row)
    }

    /// Queues a wake message, records it and shows it to the owner's subscribers.
    async fn send_wake(
        &self,
        row: &LinkRow,
        rt: &Arc<LinkRt>,
        body: WakeBody,
    ) -> Result<MessageId> {
        let sh = rt.shared.clone();
        // `append` records the wake in its own transaction (the putter must see it with the message)
        let a =
            tokio::task::spawn_blocking(move || sh.append(MessageType::Control, Body::Wake(body)))
                .await
                .map_err(|e| Error::internal(e.to_string()))??;
        let mut item = a.item;
        item.kind = closeness::ITEM_KIND.into();
        item.text = String::new();
        item.wake = Some(WakeView {
            kind: body.kind.as_str().into(),
            reference: body.reference.map(|r| r.to_hex()),
            rang: None,
            answer: None,
        });
        let _ = self.events.send(NodeEvent::Message {
            link: row.link_id,
            contact: row.label.clone(),
            trust: row.trust,
            item: Box::new(item),
        });
        // The owner's own act: a sleeping link may try the contact directly, and the mailbox copy wakes its phone
        rt.shared.want_dial();
        rt.shared.mbx_own_action();
        rt.shared.kick.notify_one();
        Ok(a.id)
    }
}
