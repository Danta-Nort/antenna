// SPDX-License-Identifier: AGPL-3.0-only
//! A link's "typing" (PROTOCOL §35, MAILBOX §4.11, CONTROL §52, D-231): the owner's `typing` sent as a quiet frame to
//! the contact's mailbox server, and the contact's frames read from this side's mailboxes shown as the `typing` event.
//! The rules are [`crate::typing`]'s; this file gives them the real clock, the mailbox and the events.

use std::sync::{Arc, PoisonError, atomic::Ordering};
use std::time::Duration;

use antenna_proto::control::TypingInfo;
use antenna_proto::quiet::{QuietBody, QuietFrame};

use super::{LinkShared, Session};
use crate::{
    error::Result,
    events::NodeEvent,
    mailbox::{caps, db},
    now_ms,
    typing::{self, Outcome, Step},
};

/// Both directions of one link's typing.
#[derive(Debug, Default)]
pub(crate) struct TypingState {
    out: typing::Out,
    inn: typing::In,
    /// Bumped by every frame that turns typing on here: an off timer of an older one does nothing.
    in_gen: u64,
    /// Bumped by every wish that waits: a timer of an older one does nothing.
    out_gen: u64,
}

impl Session {
    /// `typing {contact, on}` (CONTROL §52): what became of it, at once; the frame itself goes after.
    pub async fn typing(&self, contact: &str, on: bool) -> Result<TypingInfo> {
        let row = self.find_link(contact)?;
        let accepted = !self.link_held(&row.link_id);
        let rt = self.rt(&row.link_id)?;
        // TESTS ONLY (debug builds): a sender that skips its own rules, so the test sees the receiver's hold
        let anyway = self.cfg.pairing_tamper == crate::pairing::Tamper::TypingAnyway;
        let outcome = rt.shared.typing_out(on, accepted, anyway);
        Ok(TypingInfo {
            contact: row.label,
            link_id: row.link_id.to_hex(),
            on,
            outcome: outcome.as_str().into(),
        })
    }
}

impl LinkShared {
    fn typing_state(&self) -> std::sync::MutexGuard<'_, TypingState> {
        self.typing.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// The owner types (`on`) or stopped: by this node's rules, a frame now, one when the 5 s window ends, or none.
    pub(crate) fn typing_out(self: &Arc<Self>, on: bool, accepted: bool, anyway: bool) -> Outcome {
        if !anyway
            && let Err(o) = typing::may_send(
                accepted,
                self.trust.load(Ordering::SeqCst),
                self.closeness(),
                self.peer_supports_typing(),
            )
        {
            return o;
        }
        if !self.typing_writable() {
            return Outcome::Mailbox;
        }
        let now = now_ms();
        let step = if anyway {
            Step::Now(on)
        } else {
            self.typing_state().out.want(on, now)
        };
        match step {
            Step::Now(v) => {
                let me = self.clone();
                tokio::spawn(async move { me.typing_put(v).await });
                Outcome::Sent
            }
            Step::At(at) => {
                let ticket = {
                    let mut st = self.typing_state();
                    st.out_gen = st.out_gen.wrapping_add(1);
                    st.out_gen
                };
                let me = self.clone();
                tokio::spawn(async move {
                    tokio::time::sleep(Duration::from_millis(at.saturating_sub(now_ms()))).await;
                    let due = {
                        let mut st = me.typing_state();
                        if st.out_gen != ticket {
                            return;
                        }
                        // The timer ran to the window's end: due, even when the wall clock says a moment less
                        st.out.due(now_ms().max(at))
                    };
                    if let Some(v) = due {
                        me.typing_put(v).await;
                    }
                });
                Outcome::Later
            }
            Step::Nothing => Outcome::Unchanged,
        }
    }

    /// The contact announced a mailbox this node may write to (MAILBOX §4.10).
    pub(crate) fn typing_writable(&self) -> bool {
        let peer = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            db::peer(db.conn(), &self.link_id).ok().flatten()
        };
        !self
            .writable_servers(peer.as_ref(), &self.mbx.settings())
            .is_empty()
    }

    /// One typing frame into the contact's current mailbox.
    async fn typing_put(&self, on: bool) {
        self.quiet_put(|_, _| QuietBody::Typing { on }).await;
    }

    /// One quiet frame into the contact's current mailbox, on the first of its servers that relays quiet frames;
    /// `body` is made with that epoch's `kbox` and number (a live frame is sealed under them). Best effort: a frame
    /// that finds no server is simply not shown.
    pub(crate) async fn quiet_put(&self, body: impl FnOnce(&[u8; 32], u32) -> QuietBody) {
        let peer = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            db::peer(db.conn(), &self.link_id).ok().flatten()
        };
        let servers = self.writable_servers(peer.as_ref(), &self.mbx.settings());
        let Some(peer) = peer else { return };
        let Some(ws) = peer.seed.as_ref() else { return };
        let Ok(client) = self.mbx.client() else {
            return;
        };
        let keys = caps::write_keys(ws, &self.link_id, peer.epoch, peer.servers.len());
        let pt = match (QuietFrame {
            ts: now_ms(),
            body: body(&keys.kbox, peer.epoch),
        })
        .to_padded()
        {
            Ok(p) => p,
            Err(e) => {
                tracing::warn!("link {}: quiet frame: {}", self.short(), e.0);
                return;
            }
        };
        let frame = caps::seal_quiet(&keys.kbox, &self.link_id, peer.epoch, &pt);
        for (i, url) in &servers {
            let Some(wcap) = keys.wcaps.get(*i) else {
                continue;
            };
            if !client.takes_quiet(url).await {
                continue;
            }
            match client.qput(url, wcap, &frame).await {
                Ok(()) => return,
                Err(e) => tracing::debug!("link {}: quiet frame: {}", self.short(), e.code()),
            }
        }
    }

    /// A message of the owner (or an agent) went to the contact: its arrival turns typing off there.
    pub(crate) fn typing_message_sent(&self) {
        let mut st = self.typing_state();
        st.out.message_sent();
        st.out_gen = st.out_gen.wrapping_add(1);
    }

    /// A quiet frame from this side's mailbox `(kbox, epoch)` for this link (MAILBOX §4.11): shown as the `typing`
    /// event when it opens, says something new, and this side shows the contact's typing ([`typing::may_show`]).
    pub(crate) fn typing_frame(self: &Arc<Self>, kbox: &[u8; 32], epoch: u32, frame: &[u8]) {
        let Some(pt) = caps::open_quiet(kbox, &self.link_id, epoch, frame) else {
            tracing::debug!("link {}: a quiet frame that does not open", self.short());
            return;
        };
        let Ok(f) = QuietFrame::from_padded(&pt) else {
            tracing::debug!("link {}: a quiet frame that does not parse", self.short());
            return;
        };
        let accepted = !self
            .held
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .contains_key(&self.link_id);
        if !typing::may_show(accepted, self.closeness()) {
            return;
        }
        let on = match f.body {
            QuietBody::Typing { on } => on,
            QuietBody::Live { id, seq, ct } => {
                self.live_frame(kbox, epoch, f.ts, id, seq, &ct);
                return;
            }
            QuietBody::LiveResync { id, have } => {
                self.live_resync(id, have);
                return;
            }
        };
        let now = now_ms();
        let (changed, took, ticket) = {
            let mut st = self.typing_state();
            let changed = st.inn.frame(f.ts, on, now);
            // Taken (not a replay, not stale): its `ts` is the newest now
            let took = st.inn.last_ts() == f.ts;
            if took && on {
                st.in_gen = st.in_gen.wrapping_add(1);
            }
            (changed, took, st.in_gen)
        };
        if let Some(v) = changed {
            self.emit_typing(v);
        }
        if took && on {
            // Off by itself 15 s after the newest frame, unless a newer one came meanwhile
            let me = self.clone();
            tokio::spawn(async move {
                let until = me.typing_state().inn.until();
                let Some(until) = until else { return };
                tokio::time::sleep(Duration::from_millis(until.saturating_sub(now_ms()))).await;
                let off = {
                    let mut st = me.typing_state();
                    // The timer ran its time: off, even when the wall clock says a moment less
                    st.in_gen == ticket && st.inn.expire(now_ms().max(until))
                };
                if off {
                    me.emit_typing(false);
                }
            });
        }
    }

    /// A message of the contact arrived: typing goes off at once.
    pub(crate) fn typing_message_in(&self) {
        let off = self.typing_state().inn.message();
        if off {
            self.emit_typing(false);
        }
    }

    fn emit_typing(&self, on: bool) {
        let _ = self.events.send(NodeEvent::Typing {
            link: self.link_id,
            info: Box::new(TypingInfo {
                contact: self.label.clone(),
                link_id: self.link_id.to_hex(),
                on,
                outcome: String::new(),
            }),
        });
    }
}
