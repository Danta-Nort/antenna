// SPDX-License-Identifier: AGPL-3.0-only
//! One end-to-end frame that is not a history message into the contact's current mailbox (MAILBOX §4.5, §17): the
//! plaintext is sealed with the link's ratchet, padded like a message (SPEC §7), wrapped in the mailbox's outer layer
//! and put on the first of the contact's servers this node writes to that takes it. The frames of files (D-187) and
//! calls (D-201) go this way.

use std::sync::{Arc, PoisonError};

use zeroize::Zeroizing;

use super::{caps, client::Fail, db};
use crate::crypto::Secret32;
use crate::error::{Error, Result};
use crate::node::LinkShared;
use crate::store::Db;
use crate::{e2e, history};

/// The server's default blob limit (MAILBOX §4.7): a sealed frame above it is a bug, not something to put.
pub(crate) const BLOB_MAX: usize = 98_304;

/// A frame sealed for the contact's current mailbox, ready to put (the ratchet has moved for it).
pub(crate) struct Sealed {
    /// The outer blob.
    blob: Vec<u8>,
    /// `wcap_i` per server position.
    wcaps: Vec<Secret32>,
    /// The servers this node writes to, with their positions.
    servers: Vec<(usize, String)>,
}

/// What became of one put.
pub(crate) enum Put {
    /// A server took it.
    Done,
    /// Every server answered `rate_limited`, or some did and the rest failed: worth trying again soon.
    Limited,
    /// No server took it.
    Failed,
}

impl LinkShared {
    /// Seals `pt` for the contact's current mailbox. `None`: nowhere to write now (no announced mailbox, or none of
    /// its servers is one this node writes to at this level, §4.10).
    pub(crate) async fn mbx_seal_frame(
        self: &Arc<Self>,
        pt: Zeroizing<Vec<u8>>,
    ) -> Result<Option<Sealed>> {
        let peer = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            db::peer(db.conn(), &self.link_id)?
        };
        let servers = self.writable_servers(peer.as_ref(), &self.mbx.settings());
        let Some(peer) = peer else {
            return Ok(None);
        };
        let Some(ws) = peer.seed.as_ref() else {
            return Ok(None);
        };
        if servers.is_empty() {
            return Ok(None);
        }
        let me = self.clone();
        let ct = tokio::task::spawn_blocking(move || -> Result<Vec<u8>> {
            if let Some(e) = me.send_block() {
                return Err(e);
            }
            let mut db = me.db.lock().unwrap_or_else(PoisonError::into_inner);
            let tx = db.tx()?;
            let enc = e2e::encrypt(&tx, &me.link_id, &me.sig_local, &me.sig_remote, &pt)?;
            // The same padding buckets as a message (SPEC §7)
            let blob = history::seal_blob(&me.link_id, &enc)?;
            let counter = Db::bump_state(&tx, &me.link_id)?;
            tx.commit()?;
            me.after_commit(counter);
            Ok(blob.ct)
        })
        .await
        .map_err(|e| Error::internal(e.to_string()))??;
        let keys = caps::write_keys(ws, &self.link_id, peer.epoch, peer.servers.len());
        let blob = caps::seal(&keys.kbox, &self.link_id, peer.epoch, &ct);
        if blob.len() > BLOB_MAX {
            return Err(Error::internal(format!(
                "a frame sealed to {} bytes, above a mailbox blob",
                blob.len()
            )));
        }
        Ok(Some(Sealed {
            blob,
            wcaps: keys.wcaps,
            servers,
        }))
    }

    /// Puts a sealed frame on the first server that takes it; `notify` asks that server to push (MAILBOX §6.4).
    pub(crate) async fn mbx_put_sealed(&self, s: &Sealed, notify: bool) -> Result<Put> {
        let client = self.mbx.client()?;
        let mut limited = false;
        for (i, url) in &s.servers {
            let Some(wcap) = s.wcaps.get(*i) else {
                continue;
            };
            match client.put(url, wcap, &s.blob, notify, false).await {
                Ok(()) => return Ok(Put::Done),
                Err(Fail::Refused(c)) if c == antenna_proto::control::code::RATE_LIMITED => {
                    limited = true
                }
                Err(e) => tracing::debug!("link {}: mailbox put: {}", self.short(), e.code()),
            }
        }
        Ok(if limited { Put::Limited } else { Put::Failed })
    }
}
