// SPDX-License-Identifier: AGPL-3.0-only
//! Message requests held back while the owner's list is full (CONTACTS §4.1 as amended 2026-12-05, D-190).
//!
//! A node keeps at most [`MAX_PENDING_REQUESTS`] requests without a proven `@name` waiting for its owner. Anyone who knows the `@name` may
//! write to its request inbox, and every add is a fresh identity, so one stranger could fill that list for nothing.
//! Before this, a request past the cap was read, acknowledged and dropped: the adder saw the server's tick, the owner
//! never saw the request, and since D-206 (requests never expire) that lasted until the owner declined each one.
//! Now nothing that decrypts is dropped because of the cap:
//!
//! - **A proven `@name` is never crowded out.** Past the cap, a request whose `@name` the directory proves is taken
//!   while fewer than the cap of proven requests wait (a cap of their own). Throwaway identities have no name to prove, so they never
//!   outrank a person who has one. Nothing waiting is evicted: an unproven request may be a real person without a
//!   shown `@name`.
//! - **The rest is held back here**, in order, at most [`MAX_HELD`] requests and [`MAX_HELD_BYTES`] (a request's
//!   later texts with it), and comes into the list, oldest first, as the owner answers the ones that wait. The owner
//!   sees how many are held (`requests` → `held`).
//! - **Past that, the inbox is not read**: new items stay on the server, unacknowledged, until there is room (the
//!   server's own quota then refuses further writes, so adders keep their texts and try again). Nothing is lost.
//!
//! Junk (a blob that does not open, a request that does not decrypt or is not who it says) is dropped as before.

use std::sync::{Arc, PoisonError};

use antenna_proto::{
    LinkId,
    request::{Hello, MAX_TEXTS},
};
use rusqlite::{Connection, OptionalExtension, params};

use super::username::MAX_PENDING_REQUESTS;
use crate::{
    contacts::inbox::{self, InboxTaken, bind_of},
    crypto,
    error::Result,
    node::Session,
};

/// The table of requests held back (created with the rest of the schema; an older build ignores it).
pub const SCHEMA: &str = r#"
CREATE TABLE IF NOT EXISTS request_held(
  seq INTEGER PRIMARY KEY AUTOINCREMENT,
  link_id BLOB NOT NULL,
  digest BLOB NOT NULL UNIQUE,
  msg BLOB NOT NULL
);
"#;

/// Requests held back at most, besides the ones that wait for the owner.
pub(crate) const MAX_HELD: usize = MAX_PENDING_REQUESTS;
/// Bytes held back at most: the request inbox's own quota on the server (MAILBOX §4.6).
pub(crate) const MAX_HELD_BYTES: usize = 2 << 20;

/// Where a new request goes, by what waits for the owner (`unproven` and `proven` requests, by their `@name`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Room {
    /// Into the owner's list.
    Take,
    /// Into the list if the directory proves its `@name` (there is room for proven ones only).
    IfProven,
    /// Held back.
    Hold,
}

/// The cap's rule: while fewer than `cap` requests without a proven `@name` wait, every request; then only a request
/// that claims an `@name`, while fewer than `cap` proven ones wait, and only once the directory proves the name.
pub(crate) fn room_for(unproven: usize, proven: usize, claims_name: bool, cap: usize) -> Room {
    if unproven < cap {
        Room::Take
    } else if claims_name && proven < cap {
        Room::IfProven
    } else {
        Room::Hold
    }
}

/// The requests waiting for the owner without and with a proven `@name` (one is stored only once proven).
pub(crate) fn request_counts(conn: &Connection) -> Result<(usize, usize)> {
    let (all, proven): (i64, i64) = conn.query_row(
        "SELECT count(*), count(req_username) FROM links WHERE contact_state = 'request' AND state = 'active'",
        [],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )?;
    Ok(((all - proven).max(0) as usize, proven.max(0) as usize))
}

/// What became of an item put aside.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Held {
    /// Kept (or it was already, or it is a text past what a request keeps).
    Kept,
    /// No room: it stays where it is (on the server, or in the extension's spool).
    Full,
}

/// Holds back one inbox item (`msg`, a libsignal message) of `link`: a new request, or a later item of one held.
pub(crate) fn hold(conn: &Connection, link: &LinkId, msg: &[u8]) -> Result<Held> {
    let digest = crypto::sha256(&[msg]);
    let again = conn
        .query_row(
            "SELECT 1 FROM request_held WHERE digest = ?1",
            params![&digest[..]],
            |_| Ok(()),
        )
        .optional()?
        .is_some();
    // The adder put its request again (D-206): the same item under a fresh outer layer
    if again {
        return Ok(Held::Kept);
    }
    let items = link_items(conn, link)?;
    let (links, bytes) = totals(conn)?;
    if (items == 0 && links >= MAX_HELD) || bytes + msg.len() > MAX_HELD_BYTES {
        return Ok(Held::Full);
    }
    // A request keeps at most MAX_TEXTS texts after it (CONTACTS §4.1); the rest go as they would in the list
    if items > MAX_TEXTS {
        return Ok(Held::Kept);
    }
    conn.execute(
        "INSERT INTO request_held(link_id, digest, msg) VALUES (?1, ?2, ?3)",
        params![&link.0[..], &digest[..], msg],
    )?;
    Ok(Held::Kept)
}

/// Whether `link` is a request held back.
pub(crate) fn is_held(conn: &Connection, link: &LinkId) -> Result<bool> {
    Ok(link_items(conn, link)? > 0)
}

/// How many requests are held back.
pub(crate) fn held_count(conn: &Connection) -> usize {
    totals(conn).map(|(n, _)| n).unwrap_or(0)
}

/// No room for another request: the request inbox is not read until there is (its items wait on the server).
pub(crate) fn held_full(conn: &Connection) -> bool {
    totals(conn).is_ok_and(|(n, bytes)| n >= MAX_HELD || bytes >= MAX_HELD_BYTES)
}

fn link_items(conn: &Connection, link: &LinkId) -> Result<usize> {
    let n: i64 = conn.query_row(
        "SELECT count(*) FROM request_held WHERE link_id = ?1",
        params![&link.0[..]],
        |r| r.get(0),
    )?;
    Ok(n.max(0) as usize)
}

/// Requests held back and their bytes.
fn totals(conn: &Connection) -> Result<(usize, usize)> {
    let (n, bytes): (i64, i64) = conn.query_row(
        "SELECT count(DISTINCT link_id), coalesce(sum(length(msg)), 0) FROM request_held",
        [],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )?;
    Ok((n.max(0) as usize, bytes.max(0) as usize))
}

/// A request held back: its link and its items in order (`seq`, `msg`).
type HeldRequest = (LinkId, Vec<(i64, Vec<u8>)>);

/// The oldest request held back.
fn oldest(conn: &Connection) -> Result<Option<HeldRequest>> {
    let first: Option<Vec<u8>> = conn
        .query_row(
            "SELECT link_id FROM request_held ORDER BY seq LIMIT 1",
            [],
            |r| r.get(0),
        )
        .optional()?;
    let Some(Ok(id)) = first.map(<[u8; 32]>::try_from) else {
        // Nothing held, or a row that is not a link ID (never written so): gone
        conn.execute("DELETE FROM request_held WHERE length(link_id) != 32", [])?;
        return Ok(None);
    };
    let mut st =
        conn.prepare("SELECT seq, msg FROM request_held WHERE link_id = ?1 ORDER BY seq")?;
    let items = st
        .query_map(params![&id[..]], |r| Ok((r.get(0)?, r.get(1)?)))?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(Some((LinkId(id), items)))
}

fn forget(conn: &Connection, seq: i64) -> Result<()> {
    conn.execute("DELETE FROM request_held WHERE seq = ?1", params![seq])?;
    Ok(())
}

impl Session {
    /// The requests held back come into the owner's list, oldest first, while there is room; the inbox is read
    /// again once it no longer is full (the contacts loop runs this every tick).
    pub(crate) async fn held_round(self: &Arc<Self>) {
        let was_full = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            held_full(db.conn())
        };
        loop {
            let next = {
                let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
                let room = self.cfg.service_address.is_some()
                    || request_counts(db.conn()).is_ok_and(|(u, _)| u < self.cfg.max_requests);
                if !room {
                    break;
                }
                match (oldest(db.conn()), inbox::current_inbox(db.conn())) {
                    (Ok(Some(o)), Ok(Some((_, keys)))) => Some((o, keys)),
                    _ => None,
                }
            };
            let Some(((link, items), keys)) = next else {
                break;
            };
            let mut stopped = false;
            for (seq, msg) in items {
                match self.inbox_item(link, &msg, &keys, true).await {
                    // No room after all, or not now: it stays held
                    InboxTaken::Stop => {
                        stopped = true;
                        break;
                    }
                    InboxTaken::Done | InboxTaken::Garbage => {
                        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
                        if forget(db.conn(), seq).is_err() {
                            stopped = true;
                            break;
                        }
                    }
                }
            }
            if stopped {
                break;
            }
            tracing::info!(
                "link {}: a request held back came into the list",
                &link.to_hex()[..8]
            );
        }
        let full = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            held_full(db.conn())
        };
        // What waited on the server comes now
        if was_full && !full {
            self.mbx.changed.notify_waiters();
        }
    }

    /// Whether a new request has room in the owner's list now (CONTACTS §4.1 as amended 2026-12-05, `room_for`):
    /// while fewer than the cap of requests without a proven `@name` wait, always; then only when the directory proves
    /// the request's `@name` over its link (the same check as CONTACTS §6.3, before the link is made), while fewer
    /// than the cap of proven ones wait. A service node takes every request (D-180).
    pub(crate) async fn request_room(&self, link: &LinkId, h: &Hello) -> Result<bool> {
        if self.cfg.service_address.is_some() {
            return Ok(true);
        }
        let (unproven, proven) = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            request_counts(db.conn())?
        };
        let claim = h.username.as_deref().zip(h.proof.as_ref());
        match room_for(unproven, proven, claim.is_some(), self.cfg.max_requests) {
            Room::Take => Ok(true),
            Room::Hold => Ok(false),
            Room::IfProven => {
                let Some((user, proof)) = claim else {
                    return Ok(false);
                };
                match self
                    .name_proven(link, &bind_of(link, &h.party), user, proof)
                    .await
                {
                    Ok(()) => Ok(true),
                    Err(e) => {
                        tracing::info!(
                            "request inbox: past the cap, the @name was not proven: {}",
                            e.code
                        );
                        Ok(false)
                    }
                }
            }
        }
    }

    pub(crate) fn held_link(&self, link: &LinkId) -> Result<bool> {
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        is_held(db.conn(), link)
    }

    /// Holds back an item of a request past the cap; with no room for it either, it stays where it is (on the server,
    /// unacknowledged, or in the extension's spool) and the inbox is not read until there is.
    pub(crate) fn hold_item(&self, link: &LinkId, msg: &[u8]) -> Result<InboxTaken> {
        let r = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            hold(db.conn(), link, msg)?
        };
        match r {
            Held::Kept => {
                tracing::info!(
                    "link {}: request inbox: held back until the owner answers a request",
                    &link.to_hex()[..8]
                );
                Ok(InboxTaken::Done)
            }
            Held::Full => {
                tracing::info!(
                    "request inbox: the requests held back are full; the rest wait on the server"
                );
                Ok(InboxTaken::Stop)
            }
        }
    }

    /// How many requests are held back (`requests` → `held`).
    pub(crate) fn requests_held(&self) -> u32 {
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        held_count(db.conn()) as u32
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The cap's rule (CONTACTS §4.1 as amended 2026-12-05): a stranger's throwaway identities fill the list but
    /// never keep out a request whose `@name` is proven, and nothing past both caps is taken. Negative control: with
    /// `IfProven` replaced by `Hold`, the proven request after 20 unproven ones was held.
    #[test]
    fn a_proven_name_gets_in_past_twenty_strangers() {
        let cap = MAX_PENDING_REQUESTS;
        assert_eq!(room_for(0, 0, false, cap), Room::Take);
        assert_eq!(room_for(cap - 1, 5, false, cap), Room::Take);
        // 20 throwaway identities wait: an unproven request is held, one claiming a name is taken once proven
        assert_eq!(room_for(cap, 0, false, cap), Room::Hold);
        assert_eq!(room_for(cap, 0, true, cap), Room::IfProven);
        assert_eq!(room_for(cap, cap - 1, true, cap), Room::IfProven);
        // Proven ones have a cap of their own, and do not take the room of the unproven
        assert_eq!(room_for(cap, cap, true, cap), Room::Hold);
        assert_eq!(room_for(cap - 1, cap, false, cap), Room::Take);
    }

    fn db() -> Connection {
        let c = Connection::open_in_memory().unwrap();
        c.execute_batch(SCHEMA).unwrap();
        c.execute_batch(
            "CREATE TABLE links(link_id BLOB PRIMARY KEY, contact_state TEXT, state TEXT, req_username TEXT);",
        )
        .unwrap();
        c
    }

    /// The counts the rule reads: only requests of live links, the proven ones by their stored `@name`.
    #[test]
    fn the_counts_are_the_requests_that_wait() {
        let c = db();
        for (i, (cs, st, user)) in [
            ("request", "active", None),
            ("request", "active", Some("carol_friend")),
            ("active", "active", Some("dana_k")),
            ("request", "revoked", None),
        ]
        .into_iter()
        .enumerate()
        {
            c.execute(
                "INSERT INTO links VALUES (?1, ?2, ?3, ?4)",
                params![&[i as u8; 32][..], cs, st, user],
            )
            .unwrap();
        }
        assert_eq!(request_counts(&c).unwrap(), (1, 1));
    }

    /// A request over the cap is kept here, never dropped, with its later texts, once (the adder's request again is
    /// the same item); past the held cap nothing is taken and the inbox is not read, so the blob stays on the server
    /// unacknowledged. Negative control: `hold` answering `Kept` without storing lost the request.
    #[test]
    fn a_request_over_the_cap_is_held_not_dropped() {
        let c = db();
        let first = LinkId([1; 32]);
        assert_eq!(hold(&c, &first, b"hello").unwrap(), Held::Kept);
        assert_eq!(hold(&c, &first, b"hello").unwrap(), Held::Kept);
        assert_eq!(hold(&c, &first, b"text 1").unwrap(), Held::Kept);
        assert!(is_held(&c, &first).unwrap());
        assert_eq!(held_count(&c), 1);
        let (link, items) = oldest(&c).unwrap().unwrap();
        assert_eq!(link, first);
        assert_eq!(
            items.iter().map(|(_, m)| m.as_slice()).collect::<Vec<_>>(),
            [b"hello".as_slice(), b"text 1".as_slice()]
        );
        for i in 2..=MAX_HELD as u8 {
            assert_eq!(hold(&c, &LinkId([i; 32]), &[i]).unwrap(), Held::Kept);
        }
        assert!(held_full(&c));
        // Full: a new request is not taken (it stays where it is); a held request's text still is
        let late = LinkId([0xee; 32]);
        assert_eq!(hold(&c, &late, b"late hello").unwrap(), Held::Full);
        assert!(!is_held(&c, &late).unwrap());
        assert_eq!(hold(&c, &first, b"text 2").unwrap(), Held::Kept);
        // Bytes count too
        let big = vec![7u8; MAX_HELD_BYTES];
        assert_eq!(hold(&c, &first, &big).unwrap(), Held::Full);
        // Promoted: room again
        for (seq, _) in oldest(&c).unwrap().unwrap().1 {
            forget(&c, seq).unwrap();
        }
        assert!(!held_full(&c));
        assert_eq!(held_count(&c), MAX_HELD - 1);
        assert_eq!(oldest(&c).unwrap().unwrap().0, LinkId([2; 32]));
    }

    /// A request keeps at most `MAX_TEXTS` texts, held or not.
    #[test]
    fn a_held_request_keeps_as_many_texts_as_a_listed_one() {
        let c = db();
        let l = LinkId([3; 32]);
        for i in 0..MAX_TEXTS + 5 {
            assert_eq!(
                hold(&c, &l, format!("item {i}").as_bytes()).unwrap(),
                Held::Kept
            );
        }
        assert_eq!(link_items(&c, &l).unwrap(), MAX_TEXTS + 1);
    }
}
