// SPDX-License-Identifier: AGPL-3.0-only
//! The owner's own name and read receipts (`docs/PROTOCOL.md` §31, `docs/CONTROL.md` §44, D-185).
//!
//! - **The name.** The owner's window hands the daemon the name the person gave themselves (`profile_name_set`); the
//!   daemon keeps it and tells every contact whose node has `name/0` with a signed `control` / `name` message from its
//!   link-root, together with the `@name` it shows. As with pictures (PROTOCOL §25) the history is the record: the
//!   latest name message of this side in the link is compared with what the owner has now, and a new one goes out when
//!   they differ. That runs when the owner changes the name or the `@name`, and when the contact's features are
//!   learned on a connection, so a contact made before this release gets the name on its next connection. A blocked
//!   contact gets nothing new (PROTOCOL §30.1). The contact's name is kept newest by its counter `n`; it is the
//!   contact's own word, shown only where the owner has not named the contact, and never used for anything else.
//! - **Read receipts.** When the owner reads the contact's messages (`mark_read`, `inbox`, on any of the owner's
//!   windows), the messages that turned read are marked to be told, and one receipt per up to 64 of them goes to the
//!   contact (`actor` `owner`, `action` `read_messages`): only when the contact's node has `read/0`, and only while
//!   the owner keeps the contact at `normal`, `close` or `family` (never `limited` or `blocked`). These receipts are
//!   statuses, not lines of the chat: both sides keep them out of the history the windows read, and the sender's node
//!   marks the named messages of its own as read.

use std::sync::{Arc, PoisonError};

use antenna_proto::{
    Body, EnvelopeCore, LinkId, MessageId, MessageType, ReceiptBody,
    closeness::Closeness,
    profile::{NameBody, READ_ACTION, READ_ACTOR, READ_DECISION, valid_name},
};
use rusqlite::{Connection, OptionalExtension, params};

use crate::{
    error::{Error, Result},
    node::{LinkShared, Session},
};

/// `meta` key of the owner's own name.
pub(crate) const META_NAME: &str = "profile_name";
/// The owner's "Read receipts" switch (D-200): `off` when turned off; absent or anything else is on (the default, as
/// before the switch existed).
const META_READ_RECEIPTS: &str = "read_receipts";

/// The owner's "Read receipts" switch (D-200), for chats and groups alike and both ways: off, this node tells nobody
/// what its owner read and shows nobody's reads.
pub(crate) fn receipts_on(conn: &Connection) -> bool {
    conn.query_row(
        "SELECT value FROM meta WHERE key = ?1",
        params![META_READ_RECEIPTS],
        |r| r.get::<_, Vec<u8>>(0),
    )
    .optional()
    .ok()
    .flatten()
    .is_none_or(|v| v != b"off")
}
/// The most of a link's newly read messages told at once (four receipts); older ones are left untold.
const MAX_TELL: usize = 4 * ReceiptBody::MAX_REFS;

/// `messages.read_told` of an incoming message the owner read without seeing it in the opened chat (a peek, a list, a
/// notification, the CLI's `inbox`): not told, but told once the opened chat shows it. 1 (the default) is "nothing
/// to tell", 0 "to tell".
const READ_UNSEEN: i64 = 3;

/// The `SET` part of an update that marks incoming messages read by the owner. Seen in the opened chat
/// (`mark_read.seen`): to be told, unless already told; otherwise only read here, and told once seen.
pub(crate) fn set_read(seen: bool) -> &'static str {
    if seen {
        "read_told = CASE WHEN read = 0 OR read_told = 3 THEN 0 ELSE read_told END, read = 1"
    } else {
        "read_told = CASE WHEN read = 0 THEN 3 ELSE read_told END, read = 1"
    }
}

/// Which incoming messages such an update takes (`prefix` is the table alias with its dot): the unread ones, and
/// when seen also the ones read elsewhere and not told yet.
pub(crate) fn to_mark(seen: bool, prefix: &str) -> String {
    if seen {
        format!("({prefix}read = 0 OR {prefix}read_told = {READ_UNSEEN})")
    } else {
        format!("{prefix}read = 0")
    }
}

/// The owner's own name as kept here (empty: none).
pub(crate) fn own_name(conn: &Connection) -> Result<String> {
    let v: Option<Vec<u8>> = conn
        .query_row(
            "SELECT value FROM meta WHERE key = ?1",
            params![META_NAME],
            |r| r.get(0),
        )
        .optional()?;
    Ok(v.map(|v| String::from_utf8_lossy(&v).into_owned())
        .unwrap_or_default())
}

/// What this side tells its contacts now: the owner's name and the `@name` it shows (only a shown one).
fn own_body(conn: &Connection) -> Result<NameBody> {
    let username: Option<String> = conn
        .query_row(
            "SELECT shown FROM username WHERE id = 1 AND state = 'shown'",
            [],
            |r| r.get(0),
        )
        .optional()?;
    let body = NameBody {
        name: own_name(conn)?,
        username: username.unwrap_or_default(),
    };
    // A name kept by an older build or an `@name` that does not fit the wire rules is not sent rather than refused
    Ok(NameBody {
        name: if valid_name(&body.name) {
            body.name
        } else {
            String::new()
        },
        username: if body.username.is_empty()
            || antenna_proto::profile::valid_username(&body.username)
        {
            body.username
        } else {
            String::new()
        },
    })
}

/// This side's latest name message in the link's history.
fn last_sent(conn: &Connection, link: &LinkId, own_root: &[u8; 32]) -> Result<Option<NameBody>> {
    let mut st = conn.prepare(
        "SELECT core FROM messages WHERE link_id = ?1 AND author = ?2 AND kind = 'control' ORDER BY n DESC",
    )?;
    let rows = st.query_map(params![&link.0[..], &own_root[..]], |r| {
        r.get::<_, Vec<u8>>(0)
    })?;
    for core in rows {
        if let Ok(EnvelopeCore {
            body: Body::Name(n),
            ..
        }) = antenna_proto::from_cbor::<EnvelopeCore>(&core?)
        {
            return Ok(Some(n));
        }
    }
    Ok(None)
}

/// The contact's name message (live or resent, already checked): kept when it is newer than the one kept. Returns
/// true when what is shown changed.
pub(crate) fn apply_peer(
    conn: &Connection,
    link: &LinkId,
    body: &NameBody,
    n: u64,
) -> Result<bool> {
    let prev: Option<(i64, Option<String>, Option<String>)> = conn
        .query_row(
            "SELECT peer_name_n, peer_name, peer_username FROM links WHERE link_id = ?1",
            params![&link.0[..]],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .optional()?;
    let Some((prev_n, name, username)) = prev else {
        return Ok(false);
    };
    if prev_n >= n as i64 {
        return Ok(false);
    }
    let new_name = (!body.name.is_empty()).then(|| body.name.clone());
    let new_username = (!body.username.is_empty()).then(|| body.username.clone());
    conn.execute(
        "UPDATE links SET peer_name = ?2, peer_username = ?3, peer_name_n = ?4 WHERE link_id = ?1",
        params![&link.0[..], new_name, new_username, n as i64],
    )?;
    Ok(name != new_name || username != new_username)
}

/// The contact's own name and `@name`, as it last told them.
pub(crate) fn peer(conn: &Connection, link: &LinkId) -> Result<(Option<String>, Option<String>)> {
    Ok(conn
        .query_row(
            "SELECT peer_name, peer_username FROM links WHERE link_id = ?1",
            params![&link.0[..]],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?
        .unwrap_or((None, None)))
}

/// A receipt that says the contact's owner read messages (PROTOCOL §31.2).
pub(crate) fn is_read_receipt(r: &ReceiptBody) -> bool {
    r.actor == READ_ACTOR && r.action == READ_ACTION && r.decision == READ_DECISION
}

/// The contact's read receipt: our own messages it names are read now. Returns the ones that turned read.
pub(crate) fn apply_read(
    conn: &Connection,
    link: &LinkId,
    refs: &[MessageId],
    now_ms: u64,
) -> Result<Vec<MessageId>> {
    let mut out = Vec::new();
    // Switched off (D-200): the contact's reads are not taken; the signed receipt stays in the history all the same
    if !receipts_on(conn) {
        return Ok(out);
    }
    for id in refs.iter().take(ReceiptBody::MAX_REFS) {
        let n = conn.execute(
            "UPDATE messages SET read_ms = ?3
             WHERE link_id = ?1 AND id = ?2 AND direction = 'out' AND read_ms IS NULL AND kind IN ('text', 'file')",
            params![&link.0[..], &id.0[..], now_ms as i64],
        )?;
        if n > 0 {
            out.push(*id);
        }
    }
    Ok(out)
}

/// A read receipt is a status, not a line of the chat: kept out of what the windows read (`messages.hidden`).
pub(crate) fn hide_receipt(conn: &Connection, id: &MessageId) -> Result<()> {
    conn.execute(
        "UPDATE messages SET hidden = 1 WHERE id = ?1",
        params![&id.0[..]],
    )?;
    Ok(())
}

/// The contact's messages this owner read and has not told yet, newest first.
fn untold(conn: &Connection, link: &LinkId) -> Result<Vec<MessageId>> {
    let mut st = conn.prepare(
        "SELECT id FROM messages WHERE link_id = ?1 AND direction = 'in' AND read_told = 0 AND read = 1
           AND hidden = 0 AND kind IN ('text', 'file') ORDER BY seq DESC LIMIT ?2",
    )?;
    let rows = st.query_map(params![&link.0[..], MAX_TELL as i64], |r| {
        r.get::<_, Vec<u8>>(0)
    })?;
    let mut out = Vec::new();
    for r in rows {
        out.push(MessageId(r?.try_into().map_err(|_| {
            Error::internal("db: message id is not 32 bytes")
        })?));
    }
    Ok(out)
}

/// Everything read on the link counts as told (sent now, or never to be sent).
fn set_told(conn: &Connection, link: &LinkId) -> Result<()> {
    conn.execute(
        "UPDATE messages SET read_told = 1 WHERE link_id = ?1 AND read_told = 0",
        params![&link.0[..]],
    )?;
    Ok(())
}

/// One link tells its reads at a time: two `mark_read` calls at once must not send the same receipt twice.
static TELLING: std::sync::Mutex<()> = std::sync::Mutex::new(());

impl LinkShared {
    /// The contact's node takes the `name` body (`name/0`, PROTOCOL §31.1).
    pub(crate) fn peer_supports_name(&self) -> bool {
        self.peer_feat.load(std::sync::atomic::Ordering::SeqCst) & crate::node::FEAT_NAME != 0
    }

    /// The contact's node shows the owner's read receipts as statuses (`read/0`, PROTOCOL §31.2).
    pub(crate) fn peer_supports_read(&self) -> bool {
        self.peer_feat.load(std::sync::atomic::Ordering::SeqCst) & crate::node::FEAT_READ != 0
    }

    /// Queue a name message when what the contact last heard differs from what the owner has now. Nothing to a node
    /// without `name/0`, to a blocked contact, while the link is a request or sending is blocked. Returns true when
    /// one was queued.
    pub(crate) fn sync_name(&self) -> Result<bool> {
        if !self.peer_supports_name()
            || self.held()
            || self.send_block().is_some()
            || self.closeness() == Closeness::Blocked
        {
            return Ok(false);
        }
        let _one = TELLING.lock().unwrap_or_else(PoisonError::into_inner);
        let (want, last) = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            (
                own_body(db.conn())?,
                last_sent(db.conn(), &self.link_id, &self.own_root)?,
            )
        };
        // Never told and nothing to tell: the contact already shows its own label
        if last.as_ref() == Some(&want) || (last.is_none() && want == NameBody::default()) {
            return Ok(false);
        }
        self.append(MessageType::Control, Body::Name(want))?;
        Ok(true)
    }

    /// [`Self::sync_name`] off the async threads, then the delivery.
    pub(crate) fn spawn_name_sync(self: &Arc<Self>) {
        if !self.peer_supports_name() {
            return;
        }
        let me = self.clone();
        tokio::task::spawn_blocking(move || match me.sync_name() {
            Ok(true) => {
                tracing::debug!("link {}: name queued", me.short());
                me.want_dial();
                me.kick.notify_one();
            }
            Ok(false) => {}
            Err(e) => tracing::warn!("link {}: name: {e}", me.short()),
        });
    }

    /// Right after pairing or acceptance both sides are online: the features exchange happens now, not at the first
    /// message, so each side's name (and picture) reaches the other while they still stand together (PROTOCOL §31.1).
    /// A node whose mailbox is on has already asked (MAILBOX §4.4).
    pub(crate) fn spawn_learn_after_pairing(self: &Arc<Self>) {
        if self.peer_features_known() {
            return;
        }
        let me = self.clone();
        tokio::spawn(async move {
            me.learn_features(std::time::Duration::from_secs(10)).await;
        });
    }

    /// Tell the contact which of its messages the owner read (PROTOCOL §31.2). Waits while the contact's features are
    /// unknown, the link is a request or sending is blocked; otherwise everything read counts as told, and receipts go
    /// only to a node with `read/0` kept at `normal` or closer. Returns true when a receipt was queued.
    pub(crate) fn tell_reads(&self) -> Result<bool> {
        if !self.peer_features_known() || self.held() || self.send_block().is_some() {
            return Ok(false);
        }
        let _one = TELLING.lock().unwrap_or_else(PoisonError::into_inner);
        let ids = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            let ids = untold(db.conn(), &self.link_id)?;
            if ids.is_empty() {
                return Ok(false);
            }
            set_told(db.conn(), &self.link_id)?;
            // Switched off (D-200): what is read now counts as told and is never sent, also after switching on
            if !receipts_on(db.conn()) {
                return Ok(false);
            }
            ids
        };
        if !self.peer_supports_read() || self.closeness() < Closeness::Normal {
            return Ok(false);
        }
        // Oldest first, so the receipts go in the order the messages were read
        let mut ids = ids;
        ids.reverse();
        for refs in ids.chunks(ReceiptBody::MAX_REFS) {
            let a = self.append(
                MessageType::Receipt,
                Body::Receipt(ReceiptBody {
                    actor: READ_ACTOR.into(),
                    action: READ_ACTION.into(),
                    decision: READ_DECISION.into(),
                    refs: refs.to_vec(),
                    ..ReceiptBody::default()
                }),
            )?;
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            hide_receipt(db.conn(), &a.id)?;
        }
        Ok(true)
    }

    /// [`Self::tell_reads`] off the async threads, then the delivery.
    pub(crate) fn spawn_tell_reads(self: &Arc<Self>) {
        let me = self.clone();
        tokio::task::spawn_blocking(move || match me.tell_reads() {
            Ok(true) => {
                me.want_dial();
                me.kick.notify_one();
            }
            Ok(false) => {}
            Err(e) => tracing::warn!("link {}: read receipt: {e}", me.short()),
        });
    }
}

impl Session {
    /// `profile_name_set`: keep the owner's name and tell every contact that takes it.
    pub async fn profile_name_set(&self, name: &str) -> Result<String> {
        let name = name.trim();
        if !valid_name(name) {
            return Err(Error::bad_request(
                "a name is at most 64 bytes, without control characters",
            ));
        }
        {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            if name.is_empty() {
                db.meta_delete(META_NAME)?;
            } else {
                db.meta_set(META_NAME, name)?;
            }
        }
        self.sync_names_everywhere();
        Ok(name.to_string())
    }

    /// The name or the `@name` changed: every running link whose contact takes names is told; a link whose
    /// contact's features are not known yet learns them first (the exchange then sends the name).
    pub(crate) fn sync_names_everywhere(&self) {
        for rt in self.running_links() {
            let sh = rt.shared.clone();
            if !sh.peer_features_known() {
                tokio::spawn(async move {
                    sh.learn_features(std::time::Duration::from_secs(10)).await;
                });
                continue;
            }
            sh.spawn_name_sync();
        }
    }

    /// `read_receipts`: the owner's switch (D-200).
    pub fn read_receipts(&self) -> bool {
        receipts_on(
            self.db
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .conn(),
        )
    }

    /// `read_receipts_set`: keep the switch, and tell every window (owner event `read_receipts`).
    pub fn read_receipts_set(&self, enabled: bool) -> Result<bool> {
        self.db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .meta_set(META_READ_RECEIPTS, if enabled { "on" } else { "off" })?;
        let _ = self
            .events
            .send(crate::events::NodeEvent::ReadReceipts(enabled));
        Ok(enabled)
    }

    /// The owner read messages of `link` here: tell the contact.
    pub(crate) fn reads_changed(&self, link: &LinkId) {
        if let Ok(rt) = self.rt(link) {
            rt.shared.spawn_tell_reads();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn db() -> Connection {
        let c = Connection::open_in_memory().unwrap();
        c.execute_batch(
            "CREATE TABLE links(link_id BLOB PRIMARY KEY, peer_name TEXT, peer_username TEXT,
               peer_name_n INTEGER NOT NULL DEFAULT 0);
             CREATE TABLE messages(seq INTEGER PRIMARY KEY, id BLOB, link_id BLOB, direction TEXT, kind TEXT,
               read INTEGER NOT NULL DEFAULT 0, read_ms INTEGER, read_told INTEGER NOT NULL DEFAULT 1,
               hidden INTEGER NOT NULL DEFAULT 0);
             INSERT INTO links(link_id) VALUES (x'0101010101010101010101010101010101010101010101010101010101010101');",
        )
        .unwrap();
        c
    }

    const L: LinkId = LinkId([1; 32]);

    fn body(n: &str, u: &str) -> NameBody {
        NameBody {
            name: n.into(),
            username: u.into(),
        }
    }

    #[test]
    fn the_newest_name_by_counter_wins() {
        let c = db();
        assert!(apply_peer(&c, &L, &body("Maria", ""), 5).unwrap());
        // An older message (a resend after a newer one) changes nothing
        assert!(!apply_peer(&c, &L, &body("Old", ""), 4).unwrap());
        assert_eq!(peer(&c, &L).unwrap(), (Some("Maria".into()), None));
        // The same name again is not a change
        assert!(!apply_peer(&c, &L, &body("Maria", ""), 6).unwrap());
        assert!(apply_peer(&c, &L, &body("", "maria_s"), 7).unwrap());
        assert_eq!(peer(&c, &L).unwrap(), (None, Some("maria_s".into())));
        // An unknown link keeps nothing
        assert!(!apply_peer(&c, &LinkId([9; 32]), &body("X", ""), 1).unwrap());
    }

    #[test]
    fn only_what_is_seen_in_the_opened_chat_is_told_and_only_ours_turns_read() {
        let c = db();
        let ins = |seq: i64, dir: &str, kind: &str, read: i64| {
            c.execute(
                "INSERT INTO messages(seq, id, link_id, direction, kind, read) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
                params![seq, vec![seq as u8; 32], &L.0[..], dir, kind, read],
            )
            .unwrap();
        };
        let mark = |seen: bool, upto: i64| {
            c.execute(
                &format!(
                    "UPDATE messages SET {} WHERE direction = 'in' AND {} AND seq <= ?1",
                    set_read(seen),
                    to_mark(seen, "")
                ),
                params![upto],
            )
            .unwrap();
        };
        // Read before the column existed (default 1: nothing to tell), unread, a receipt
        ins(1, "in", "text", 1);
        ins(2, "in", "text", 0);
        ins(3, "in", "receipt", 0);
        ins(4, "out", "text", 0);
        ins(5, "in", "text", 0);
        // A peek reads without telling
        mark(false, 2);
        assert!(untold(&c, &L).unwrap().is_empty(), "a peek tells nothing");
        // The opened chat shows them: the peeked one and the unread one are told, the old one never
        mark(true, 5);
        assert_eq!(
            untold(&c, &L).unwrap(),
            vec![MessageId([5; 32]), MessageId([2; 32])]
        );
        // Told once: seeing them again tells nothing more
        set_told(&c, &L).unwrap();
        mark(true, 5);
        assert!(untold(&c, &L).unwrap().is_empty());
        // The contact's receipt marks only our own message
        let got = apply_read(&c, &L, &[MessageId([2; 32]), MessageId([4; 32])], 77).unwrap();
        assert_eq!(got, vec![MessageId([4; 32])]);
        assert!(
            apply_read(&c, &L, &[MessageId([4; 32])], 78)
                .unwrap()
                .is_empty()
        );
    }
}
