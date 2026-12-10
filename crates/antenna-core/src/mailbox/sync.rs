// SPDX-License-Identifier: AGPL-3.0-only
//! History verification through the mailboxes (`docs/MAILBOX.md` §17, D-146; experimental like the mailbox).
//!
//! Two sides that keep each other at levels 1–2 with mailboxes both sleep (D-145) and never meet directly, so the
//! summary exchange of PROTOCOL §16 never runs between them, and a queued message used to leave the queue only when
//! the contact's next message named it as a parent. Here a side puts its summary, the same `sync-summary` with no
//! message content, into the contact's mailbox as an end-to-end frame inside the link's ratchet
//! ([`antenna_proto::mailbox::MbxFrame`]): not a history message, so it has no counter, no receipt and is never
//! answered by another summary. The receiving side compares it with its own copy exactly like a direct summary and
//! then:
//! - removes from its queue every message of its own the summary counts (the author chain matched, so the contact
//!   has exactly those messages), so they show `delivered`;
//! - marks the queued messages the summary shows missing for a fresh copy in the contact's current mailbox (a server
//!   lost or expired the blob);
//! - takes a match of both sides' heads and chains as "history verified", like a direct exchange.
//!
//! When a summary is written is what keeps D-145 intact at level 1: there only on this side's own actions (a message
//! of its owner or agents whose direct attempt failed, `antenna verify`), never in reaction to reading the mailbox, so
//! the contact does not learn when this side read it; the fresh copies a summary asks for wait for the next own
//! action too. At levels 3+, where the contact sees presence anyway, and at level 2 for an accepted contact (D-199:
//! the sender's second tick, as in every messenger), a summary also follows reading the contact's messages from the
//! mailbox, so a pair of phones that are never online together still empties its queues. A summary
//! goes only to a node that lists `mbx-sync/1`.
//!
//! Not covered through the mailbox: locating a divergence (the `chain` exchange is interactive), resending messages
//! that have left the queue (only after a rollback, which needs a rekey and so the contact directly), and the
//! contact's own messages after its rollback. Those wait for the sides to meet.

use std::{
    collections::{HashMap, HashSet},
    sync::{Arc, Mutex as StdMutex, PoisonError, atomic::Ordering},
    time::Duration,
};

use antenna_proto::{LinkId, link::SyncSummary, mailbox::MbxFrame};
use zeroize::Zeroizing;

use super::{caps, db};
use crate::{
    e2e,
    error::{Error, Result},
    history,
    node::LinkShared,
    store::Db,
};

/// How many of this side's messages (author `own`) the contact's summary proves it has: its count, when the comparison
/// found the chain value at that count equal to this side's (no divergence on them) and the contact does not claim
/// more than this side wrote (a rollback, PROTOCOL §17); otherwise none.
fn proven_count(peer: &SyncSummary, c: &crate::sync::Comparison, own: &[u8; 32]) -> u64 {
    if c.i_rolled_back || c.localize.iter().any(|(a, _)| a == own) {
        return 0;
    }
    peer.authors
        .iter()
        .find(|a| a.author == *own)
        .map_or(0, |a| a.count)
}

/// After reading the contact's messages, wait this long for the rest of a burst before the summary. Short: the
/// summary is the sender's second tick (D-199), and one fetch's messages are already counted together.
const AFTER_READ: Duration = Duration::from_millis(300);

/// What one blob read from this side's mailbox was, for the summary that answers reading (D-199). Only the contact's
/// history messages are counted by a summary, so only they can owe one; and only a message new to this side, or a
/// repeated one the last summary did not count, does. Otherwise a read answers what the reading itself made the
/// contact put: a file's pieces (D-187) drew one summary per long-poll wake for as long as the file kept coming (the
/// night e2e of 2026-12-02: one about every 0.6 s for 20 s), and copies the contact puts again because a summary shows
/// them missing (a gap this side cannot fill) would draw the same summary again, round after round.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Read {
    /// The contact's summary or a call's step (D-201): says nothing a person reads.
    Frame,
    /// A piece of a file (D-187) or an item of a group outbox (D-177): received, but the history a summary counts did
    /// not change, and each has its own acknowledgement.
    Other,
    /// A history message of the contact this side did not have.
    New,
    /// A history message this side already had: a copy put again (a lost acknowledgement, a new epoch, a summary that
    /// showed a gap).
    Repeated,
}

impl Read {
    /// What a blob the session took (`deliver` answered without a refusal) was.
    pub(crate) fn of(rcv: &crate::linksync::Received) -> Read {
        if rcv.summary.is_some() || rcv.call.is_some() || rcv.features.is_some() {
            Read::Frame
        } else if rcv.file_piece.is_some() || rcv.group_item.is_some() {
            Read::Other
        } else if rcv.resp == antenna_proto::link::LinkResponse::Ok {
            Read::New
        } else {
            Read::Repeated
        }
    }

    /// One of the contact's messages, for the count of a read the app asked for (`mailbox_fetch`).
    pub(crate) fn message(self) -> bool {
        self != Read::Frame
    }
}

/// Which links owe the contact a summary through its mailbox.
#[derive(Default)]
pub(crate) struct SyncDue {
    /// An own action whose direct attempt has not reached the contact yet.
    own: StdMutex<HashSet<LinkId>>,
    /// A summary after reading is scheduled (levels 3+).
    after_read: StdMutex<HashSet<LinkId>>,
    /// How many of the contact's messages the last summary it got from this side counted (directly or through the
    /// mailbox, since this unlock): an own action with nothing new from the contact since then owes no summary.
    told: StdMutex<HashMap<LinkId, u64>>,
}

impl SyncDue {
    fn set(set: &StdMutex<HashSet<LinkId>>, link: &LinkId, on: bool) -> bool {
        let mut g = set.lock().unwrap_or_else(PoisonError::into_inner);
        if on { g.insert(*link) } else { g.remove(link) }
    }

    fn told_of(&self, link: &LinkId) -> Option<u64> {
        self.told
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .get(link)
            .copied()
    }

    fn has(set: &StdMutex<HashSet<LinkId>>, link: &LinkId) -> bool {
        set.lock()
            .unwrap_or_else(PoisonError::into_inner)
            .contains(link)
    }
}

impl LinkShared {
    /// Summaries go through the mailbox: the owner has it on and the contact's node takes them.
    fn mbx_sync_on(&self) -> bool {
        self.mbx.enabled() && self.peer_supports_mbx() && self.peer_supports_mbx_sync()
    }

    /// This side's owner or an agent sent a message: if it does not reach the contact directly, a summary goes into
    /// the contact's mailbox with the copy.
    pub(crate) fn mbx_own_action(&self) {
        if self.mbx_sync_on() {
            SyncDue::set(&self.mbx.sync_due.own, &self.link_id, true);
        }
    }

    /// This side's summary `s` reached the contact (a direct `sync` or the mailbox).
    pub(crate) fn mbx_told(&self, s: &SyncSummary) {
        let count = s
            .authors
            .iter()
            .find(|a| a.author == self.peer_root)
            .map_or(0, |a| a.count);
        self.mbx
            .sync_due
            .told
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .insert(self.link_id, count);
    }

    /// The own action reached the contact directly, where the summaries of PROTOCOL §16 are exchanged.
    pub(crate) fn mbx_summary_done(&self) {
        SyncDue::set(&self.mbx.sync_due.own, &self.link_id, false);
    }

    /// After the queue's copies went into the contact's mailbox: the summary an own action owes, if any, unless the
    /// contact's last summary from this side already counted every message of the contact this side has (it would
    /// learn nothing; the copies carry this side's own messages). It stays owed when no server took it, and goes with
    /// the queue's next try.
    pub(crate) async fn mbx_summary_if_due(self: &Arc<Self>) {
        if !SyncDue::has(&self.mbx.sync_due.own, &self.link_id) {
            return;
        }
        if self.mbx_told_all() {
            self.mbx_summary_done();
            return;
        }
        match self.mbx_put_summary().await {
            Ok(true) => self.mbx_summary_done(),
            Ok(false) => {}
            Err(e) => tracing::debug!("link {}: mailbox summary: {e}", self.short()),
        }
    }

    /// `antenna verify` while the contact is not reachable directly: this side's summary into its mailbox. Whether
    /// one went.
    pub(crate) async fn mbx_verify_async(self: &Arc<Self>) -> bool {
        match self.mbx_put_summary().await {
            Ok(put) => put,
            Err(e) => {
                tracing::debug!("link {}: mailbox summary: {e}", self.short());
                false
            }
        }
    }

    /// The contact's messages were read from this side's mailbox: a summary follows once the burst is read, so the
    /// sender's messages show "delivered" (D-199, amending D-145). It goes at levels 3+ (the contact sees presence
    /// anyway) and at level 2 for an accepted contact that is not blocked; never at level 1 or to a message request
    /// (D-145: those contacts must not learn when the mailbox was read). A live connection exchanges summaries
    /// itself, except on a link whose messages go only through the server (D-189), where nothing does.
    ///
    /// `new`: the read brought a history message this side did not have. Otherwise (only messages it had already)
    /// the summary is owed only when the last one this side gave did not count every message of the contact it has
    /// (it never went, or was put before this session): one more would tell the contact nothing, and answering every
    /// copy it puts again would keep both sides writing.
    pub(crate) fn mbx_after_read(self: &Arc<Self>, new: bool) {
        if !new && self.mbx_told_all() {
            return;
        }
        if !self.mbx_receipts_on()
            || !self.mbx_sync_on()
            || (self.live_conn().is_some() && !self.server_only())
            || !SyncDue::set(&self.mbx.sync_due.after_read, &self.link_id, true)
        {
            return;
        }
        let me = self.clone();
        tokio::spawn(async move {
            tokio::time::sleep(AFTER_READ).await;
            SyncDue::set(&me.mbx.sync_due.after_read, &me.link_id, false);
            if (me.live_conn().is_none() || me.server_only())
                && let Err(e) = me.mbx_put_summary().await
            {
                tracing::debug!("link {}: mailbox summary: {e}", me.short());
            }
        });
    }

    /// The last summary the contact got from this side (since this unlock) counted every message of the contact this
    /// side has.
    fn mbx_told_all(&self) -> bool {
        let have = self
            .hist
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .index
            .as_ref()
            .map(|ix| ix.theirs.count);
        have.is_some() && have == self.mbx.sync_due.told_of(&self.link_id)
    }

    /// Reading the contact's messages from the mailbox answers with a summary (D-199): levels 3+ as before, and
    /// level 2 for an accepted contact that is not blocked.
    fn mbx_receipts_on(&self) -> bool {
        if self.shares_presence() {
            return true;
        }
        self.trust.load(Ordering::SeqCst) >= 2
            && self.closeness() != antenna_proto::closeness::Closeness::Blocked
            && self.contact_state() == crate::contacts::ContactState::Active
    }

    /// This side's summary into the contact's current mailbox, inside the ratchet. `false`: nothing to write to (the
    /// contact's node does not take summaries, no writable server at this level, sending is blocked).
    async fn mbx_put_summary(self: &Arc<Self>) -> Result<bool> {
        if !self.mbx_sync_on() || self.send_block().is_some() {
            return Ok(false);
        }
        let peer = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            db::peer(db.conn(), &self.link_id)?
        };
        let servers = self.writable_servers(peer.as_ref(), &self.mbx.settings());
        let Some(peer) = peer else {
            return Ok(false);
        };
        let Some(ws) = peer.seed.as_ref() else {
            return Ok(false);
        };
        if servers.is_empty() {
            return Ok(false);
        }
        self.ensure_index().await?;
        let me = self.clone();
        let (ct, sync) = tokio::task::spawn_blocking(move || -> Result<(Vec<u8>, SyncSummary)> {
            if let Some(e) = me.send_block() {
                return Err(e);
            }
            let frame = MbxFrame {
                sync: me.my_summary()?,
            };
            let pt = Zeroizing::new(antenna_proto::to_cbor(&frame)?);
            let sync = frame.sync;
            let mut db = me.db.lock().unwrap_or_else(PoisonError::into_inner);
            let tx = db.tx()?;
            let enc = e2e::encrypt(&tx, &me.link_id, &me.sig_local, &me.sig_remote, &pt)?;
            // The same padding buckets as a message (SPEC §7)
            let blob = history::seal_blob(&me.link_id, &enc)?;
            let counter = Db::bump_state(&tx, &me.link_id)?;
            tx.commit()?;
            me.after_commit(counter);
            Ok((blob.ct, sync))
        })
        .await
        .map_err(|e| Error::internal(e.to_string()))??;
        let keys = caps::write_keys(ws, &self.link_id, peer.epoch, peer.servers.len());
        let sealed = caps::seal(&keys.kbox, &self.link_id, peer.epoch, &ct);
        let client = self.mbx.client()?;
        for (i, url) in &servers {
            // No push: a summary is not worth waking the contact's phone for (MAILBOX §6.4)
            match client
                .put(url, &keys.wcaps[*i], &sealed, false, false)
                .await
            {
                Ok(()) => {
                    self.mbx_told(&sync);
                    tracing::debug!(
                        "link {}: history summary in the contact's mailbox",
                        self.short()
                    );
                    return Ok(true);
                }
                Err(e) => tracing::debug!("link {}: mailbox put: {}", self.short(), e.code()),
            }
        }
        Err(Error::network("no mailbox server took the summary"))
    }

    /// The contact's summary from this side's mailbox: compare, take what it proves, ask for what it lacks.
    pub(crate) async fn on_mbx_summary(self: &Arc<Self>, peer: SyncSummary) {
        if let Err(e) = self.ensure_index().await {
            tracing::debug!("link {}: mailbox summary: {e}", self.short());
            return;
        }
        let _one = self.sync_lock.lock().await;
        let c = match self.apply_peer_summary(&peer, true) {
            Ok(c) => c,
            Err(e) => {
                tracing::debug!("link {}: mailbox summary: {e}", self.short());
                return;
            }
        };
        let own = self.own_root;
        let counted = proven_count(&peer, &c, &own);
        let (delivered, reput) = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            let delivered = if counted > 0 {
                db::delivered_by_count(db.conn(), &self.link_id, &own, counted)
            } else {
                Ok(vec![])
            };
            let mut reput = 0;
            // Only queued copies are put again (the queue delivers them anyway), so a restore's range counts too
            for (a, from, to) in c.push.iter().chain(&c.restore) {
                if *a == own {
                    reput += db::reput(db.conn(), &self.link_id, &own, *from, *to).unwrap_or(0);
                }
            }
            (delivered, reput)
        };
        let delivered = match delivered {
            Ok(d) => d,
            Err(e) => {
                tracing::debug!("link {}: mailbox summary: {e}", self.short());
                vec![]
            }
        };
        for id in &delivered {
            let _ = self.delivered.send(*id);
            self.emit_status(id, "delivered");
        }
        tracing::info!(
            "link {}: history summary from the mailbox: {} delivered, {} to put again{}{}",
            self.short(),
            delivered.len(),
            reput,
            if c.equal { ", copies equal" } else { "" },
            if c.localize.is_empty() {
                ""
            } else {
                ", a divergence waits for the contact directly"
            }
        );
        drop(_one);
        // At levels 1–2 the fresh copies wait for this side's next own action (D-145: no reaction to reading)
        if reput > 0 && self.trust.load(Ordering::SeqCst) > 2 {
            self.mbx_put_pending().await;
        }
    }
}

#[cfg(test)]
mod tests {
    use antenna_proto::link::{AuditState, AuthorChain, LinkState};

    use super::*;
    use crate::sync::{Chain, Index};

    /// Only the contact's history messages owe the summary that answers reading; a file's pieces, group items,
    /// summaries and call steps never do (D-199), and a repeated message only when the last summary missed it.
    #[test]
    fn only_a_history_message_owes_the_summary_that_answers_reading() {
        use crate::linksync::Received;
        use antenna_proto::link::LinkResponse;
        let summary = SyncSummary {
            v: 1,
            heads: vec![],
            authors: vec![],
            audit: AuditState::Ok,
            state: LinkState::Ok,
        };
        let new = Received::just(LinkResponse::Ok);
        assert_eq!(Read::of(&new), Read::New);
        assert_eq!(
            Read::of(&Received::just(LinkResponse::Duplicate)),
            Read::Repeated
        );
        let mut piece = Received::just(LinkResponse::Ok);
        piece.file_piece = Some(([1; 16], 1, 35));
        assert_eq!(Read::of(&piece), Read::Other);
        let mut group = Received::just(LinkResponse::Ok);
        group.group_item = Some((true, None));
        assert_eq!(Read::of(&group), Read::Other);
        let mut sync = Received::just(LinkResponse::Ok);
        sync.summary = Some(summary);
        assert_eq!(Read::of(&sync), Read::Frame);
        // What `mailbox_fetch` counts as received is unchanged: everything but summaries and call steps
        assert!(Read::Other.message() && Read::New.message() && Read::Repeated.message());
        assert!(!Read::Frame.message());
    }

    #[test]
    fn only_a_summary_whose_chain_matches_proves_delivery() {
        let dir = tempfile::tempdir().unwrap();
        let db = Db::open(&dir.path().join("t.db"), &Zeroizing::new([1; 32])).unwrap();
        let link = LinkId([6; 32]);
        let (me, them) = ([1u8; 32], [2u8; 32]);
        let index = Index {
            own: me,
            peer: them,
            mine: Chain {
                count: 3,
                tip: [7; 32],
                ..Chain::default()
            },
            theirs: Chain::default(),
        };
        let summary = |count: u64, tip: [u8; 32]| SyncSummary {
            v: 1,
            heads: vec![],
            authors: vec![
                AuthorChain {
                    author: me,
                    count,
                    tip,
                },
                AuthorChain {
                    author: them,
                    count: 0,
                    tip: crate::history::CHAIN_ZERO,
                },
            ],
            audit: AuditState::Ok,
            state: LinkState::Ok,
        };
        let proven = |peer: &SyncSummary| {
            let c = crate::sync::compare(
                db.conn(),
                &link,
                &index,
                &[],
                &AuditState::Ok,
                peer,
                crate::restore::Held::default(),
            )
            .unwrap();
            proven_count(peer, &c, &me)
        };
        assert_eq!(proven(&summary(3, [7; 32])), 3);
        // The same count with another chain value: the contact has different messages under those numbers
        assert_eq!(proven(&summary(3, [8; 32])), 0);
        // More of mine than I wrote: my state was rolled back, nothing is taken from it
        assert_eq!(proven(&summary(4, [7; 32])), 0);
        // A summary without my chain proves nothing
        let mut none = summary(3, [7; 32]);
        none.authors.retain(|a| a.author != me);
        assert_eq!(proven(&none), 0);
    }
}
