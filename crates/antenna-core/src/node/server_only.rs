// SPDX-License-Identifier: AGPL-3.0-only
//! Server only (D-189, the maintainer's rule): messages go to a contact only through its mailbox.
//!
//! Every queued message (texts, file offers, receipts, announcements, a call's ring) is put into the contact's mailbox
//! at once (D-181), and the queue never delivers it over the link: no dial for delivery, no direct-first, nothing the
//! send waits for. The receiver reads its mailbox (a long poll while its app is open, a push when it is not). A call's
//! signalling goes the same way (D-201, `call_mailbox`). The link still carries what has no mailbox path yet: a file's
//! bytes the contact fetches after the offer when they do not fit the mailbox (D-187), the history verification the
//! owner asks for (`antenna verify`), and the presence connection kept for close contacts.
//!
//! Direct delivery stays for two cases only: a contact without a mailbox to write to (none announced, or only on
//! servers this side may not write to at its level, MAILBOX §4.10; or this node's mailbox turned off), where it is the
//! only way, and a future opt-in secret chat ([`LinkShared::direct_chat`], not built).

use std::sync::atomic::Ordering;

use super::LinkShared;

impl LinkShared {
    /// The link is a secret chat that delivers directly (reserved: none exists yet, D-189).
    pub(crate) fn direct_chat(&self) -> bool {
        false
    }

    /// This link's messages go only through the contact's mailbox (D-189): it is not a secret chat, this node's
    /// mailbox is on, and the contact has announced a mailbox this side can write to. Until that announcement arrives
    /// (right after pairing, both sides announce at once) the queue still delivers directly, or neither announcement
    /// would ever arrive.
    ///
    /// "Can write to" is [`LinkShared::writable_servers`]: at levels 1–2 only this node's own or trusted servers
    /// (MAILBOX §4.10, D-162), and the announced mailbox still exists. A contact whose mailbox is only on another
    /// server, or whose every server answered `unknown` for it (a wiped server: the contact's new announcement goes
    /// into this side's mailbox, which the same wipe may have taken), has, for this side, no mailbox: the queue
    /// delivers directly as for a contact without one, until the contact announces a newer epoch. Were the link server
    /// only, nothing would carry its messages, its announcement among them, at all.
    pub(crate) fn server_only(&self) -> bool {
        if self.direct_chat() || !self.mbx.enabled() {
            return false;
        }
        let peer = {
            let db = self
                .db
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            crate::mailbox::db::peer(db.conn(), &self.link_id)
                .ok()
                .flatten()
        };
        if peer.as_ref().is_some_and(|p| self.mbx_peer_lost(p.epoch)) {
            return false;
        }
        !self
            .writable_servers(peer.as_ref(), &self.mbx.settings())
            .is_empty()
    }

    /// Every writable server answered `unknown` for the contact's mailbox of this epoch.
    pub(crate) fn mbx_peer_lost(&self, epoch: u32) -> bool {
        self.mbx_peer_gone.load(Ordering::SeqCst) == u64::from(epoch) + 1
    }
}
