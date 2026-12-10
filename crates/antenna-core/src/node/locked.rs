// SPDX-License-Identifier: AGPL-3.0-only
//! A phone's node while the phone is locked (D-164 as amended 2026-12-06, D-217): a call answered on the lock screen
//! runs on the receive store alone, because the history's key is only to be had while the phone is unlocked.
//!
//! What runs: every link's state, with no endpoint and no loop (nothing is sent over a link, nothing is verified); the
//! calls; the mailboxes, read into the spool, of which only what needs no history is taken (a call's steps, a feature
//! list). Everything else (texts, a call's ring line, group items, file pieces, requests) waits in the spool for the
//! session that has the history. What does not run: files, groups, contacts, the own devices, wakes of agents,
//! automatic updates, the LAN, a new mailbox epoch or announcement.

use std::sync::{Arc, PoisonError};

use super::{LinkRt, LinkShared, Node, PeerSlot, Session, ep_mode};
use crate::{error::Result, store::LinkRow};

impl Session {
    /// The link's state without an endpoint or a loop.
    async fn start_bare_link(&self, row: &LinkRow) -> Result<()> {
        let peer = iroh::PublicKey::from_bytes(&row.peer_endpoint)
            .map_err(|_| crate::error::Error::internal("bad peer endpoint in db"))?;
        let slot = PeerSlot::default();
        slot.set(peer);
        let shared = LinkShared::new(row, self.link_ctx(), ep_mode(row.net_mode), slot, peer)?;
        let rt = Arc::new(LinkRt {
            shared,
            worker: tokio::spawn(async {}),
            idle: tokio::spawn(async {}),
        });
        self.links
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .insert(row.link_id, rt);
        Ok(())
    }
}

impl Session {
    /// A message read while the phone is locked has its notification (D-164 as amended 2026-12-07): told to the owner's
    /// subscription, the call's, whose app posts it; held until the app listens.
    pub(crate) fn tell_notice(&self, n: crate::extension::Notice) {
        let mut held = self
            .held_notices
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        match held.as_mut() {
            Some(waiting) => waiting.push(n),
            None => {
                drop(held);
                let _ = self
                    .events
                    .send(crate::events::NodeEvent::Notice(Box::new(n)));
            }
        }
    }

    /// The owner's app listens now: the notices told before go out.
    pub(crate) fn notices_release(&self) {
        let held = self
            .held_notices
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .take();
        for n in held.into_iter().flatten() {
            let _ = self
                .events
                .send(crate::events::NodeEvent::Notice(Box::new(n)));
        }
    }
}

impl Node {
    /// What a receive-only session starts (see the module).
    pub(super) async fn start_receive_only(&self, s: Arc<Session>) -> Result<Arc<Session>> {
        let rows =
            s.db.lock()
                .unwrap_or_else(PoisonError::into_inner)
                .links()?;
        for row in &rows {
            if let Err(e) = s.start_bare_link(row).await {
                tracing::warn!("link {}: cannot start: {e}", &row.link_id.to_hex()[..8]);
            }
        }
        tokio::spawn(s.clone().calls_loop());
        // The call steps the extension left: taken now; the rest stays in the spool
        s.mbx_drain_spool().await;
        tokio::spawn(crate::mailbox::run(Arc::downgrade(&s)));
        tracing::info!("node opened without the history (the phone is locked)");
        Ok(s)
    }
}
