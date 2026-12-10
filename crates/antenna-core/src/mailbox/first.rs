// SPDX-License-Identifier: AGPL-3.0-only
//! The first announcement of a link, right after pairing (D-162, MAILBOX §4.4). A link learns the other side's
//! mailbox from the `features` exchange and the announcement in the history, and both travel only on a connection;
//! a fresh link has nothing to send, so without this step a phone that sleeps right after pairing has no mailbox its
//! contact can write to. Nothing new goes over the wire: the same `features` request (PROTOCOL §21) and the same
//! `control`/`mailbox` message (§4.4), only sent while both sides are certainly online.

use std::{sync::PoisonError, time::Duration};

use tokio::time::Instant;

use crate::node::LinkShared;

/// The longest a pairing waits for this side's first announcement to reach the contact. Creating the mailboxes takes
/// a proof of work per server (§5.2) and one round trip each; a server that does not answer in time leaves the
/// announcement in the queue, which delivers it on the next connection as it delivers every message.
pub const AFTER_PAIRING: Duration = Duration::from_secs(20);

impl LinkShared {
    /// Right after pairing, while both sides are online: exchange `features` on the pairing's connection and, when
    /// both take mailboxes, make this side's first epoch, announce it and wait (at most [`AFTER_PAIRING`]) until the
    /// queue that carries the announcement is empty. A node with the mailbox off does nothing here: the contact's own
    /// step learns its features on the same exchange.
    pub(crate) async fn mbx_after_pairing(self: &std::sync::Arc<Self>) {
        if !self.mbx.enabled() {
            return;
        }
        let deadline = Instant::now() + AFTER_PAIRING;
        self.learn_features(AFTER_PAIRING).await;
        if !self.peer_supports_mbx() {
            return;
        }
        if let Err(e) = self.mbx_maintain(None).await {
            tracing::info!("link {}: mailbox after pairing: {}", self.short(), e.code);
            return;
        }
        let mut delivered = self.delivered.subscribe();
        loop {
            let queued = self
                .db
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .outbox_len(&self.link_id)
                .unwrap_or(0);
            if queued == 0 {
                return;
            }
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                tracing::info!(
                    "link {}: mailbox announcement still queued after pairing",
                    self.short()
                );
                return;
            }
            // A delivery wakes the check; the short tick covers a delivery between the check and the wait
            let _ =
                tokio::time::timeout(left.min(Duration::from_millis(250)), delivered.recv()).await;
        }
    }
}

impl LinkShared {
    /// This node's own feature list into the contact's mailbox when the contact has not got it yet (D-211): a link
    /// that is server only (D-189) almost never connects, so a `features` exchange no longer comes by itself after
    /// either side updates, and a feature added since pairing (reactions, group calls…) stayed refused as "needs an
    /// update" though both nodes had it. The mailbox loop calls this for every link; it puts at most once per change
    /// of either side's list. A node from before D-211 refuses the frame for good and acknowledges it.
    pub(crate) async fn mbx_tell_features(self: &std::sync::Arc<Self>) {
        if !self.mbx.enabled()
            || !self.peer_supports_mbx()
            || self.held()
            || self.send_block().is_some()
        {
            return;
        }
        let Some(own) = self.features_untold() else {
            return;
        };
        let frame = antenna_proto::mailbox::MbxFeatures {
            features: own.clone(),
        };
        let pt = match antenna_proto::to_cbor(&frame) {
            Ok(b) => zeroize::Zeroizing::new(b),
            Err(e) => return tracing::warn!("link {}: features frame: {e}", self.short()),
        };
        let sealed = match self.mbx_seal_frame(pt).await {
            Ok(Some(s)) => s,
            Ok(None) => return,
            Err(e) => return tracing::debug!("link {}: features frame: {}", self.short(), e.code),
        };
        // No push: the contact's node takes it on its next read (MAILBOX §6.4)
        match self.mbx_put_sealed(&sealed, false).await {
            Ok(super::frame::Put::Done) => {
                self.features_told_now(&own);
                tracing::debug!(
                    "link {}: own features in the contact's mailbox",
                    self.short()
                );
            }
            Ok(_) => tracing::debug!("link {}: features frame not put", self.short()),
            Err(e) => tracing::debug!("link {}: features frame: {}", self.short(), e.code),
        }
    }
}
