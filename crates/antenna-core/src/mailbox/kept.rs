// SPDX-License-Identifier: AGPL-3.0-only
//! What a phone's session decrypted while the phone was locked and keeps for the history (D-164 as amended
//! 2026-12-06 and 2026-12-07, D-217).
//!
//! A call answered on the lock screen runs on the receive store alone and takes a call's steps and feature lists from
//! the mailboxes; everything else belongs to the history, which is closed. Leaving the rest undecrypted in the spool
//! is not enough: every turn of the call is a step of the link's ratchet, libsignal keeps only a few old receiving
//! chains, and a message that waited behind a few turns no longer decrypts once the history opens. So whatever the
//! locked session reads of a link is decrypted in order, and what it cannot take yet is kept here, in the receive
//! store, in the same transaction as its ratchet step; the session that opens with the history takes it from here,
//! in the same order, before the spool and before any mailbox is read.
//!
//! The rows are what an "after first unlock" extraction of a locked phone already yields (the receive store's ratchet
//! decrypted the spool, D-164's "messages received since the last unlocked run"): nothing more is exposed. A row
//! leaves in the transaction that takes its message into the history, and `secure_delete` overwrites it.

use antenna_proto::LinkId;
use rusqlite::{Connection, OptionalExtension, params};
use zeroize::Zeroizing;

use crate::error::Result;

/// The receive store's table of kept messages.
pub(crate) const SCHEMA: &str = r#"
CREATE TABLE IF NOT EXISTS mbx_kept(
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  link_id BLOB NOT NULL REFERENCES links(link_id) ON DELETE CASCADE,
  plaintext BLOB NOT NULL,
  version INTEGER NOT NULL,
  pq_len INTEGER NOT NULL,
  at_ms INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS mbx_kept_link ON mbx_kept(link_id, id);
"#;

/// A kept message: the plaintext of the link's ratchet and the facts of its decryption.
pub(crate) struct Kept {
    /// The plaintext, as the ratchet gave it.
    pub plaintext: Zeroizing<Vec<u8>>,
    /// libsignal's message version.
    pub version: u32,
    /// The length of its SPQR part.
    pub pq_len: u32,
}

/// Keeps a message of `link` (inside the transaction of its ratchet step).
pub(crate) fn keep(
    conn: &Connection,
    link: &LinkId,
    plaintext: &[u8],
    version: u32,
    pq_len: u32,
    now_ms: u64,
) -> Result<()> {
    conn.execute(
        "INSERT INTO mbx_kept(link_id, plaintext, version, pq_len, at_ms) VALUES (?1, ?2, ?3, ?4, ?5)",
        params![
            &link.0[..],
            plaintext,
            i64::from(version),
            i64::from(pq_len),
            i64::try_from(now_ms).unwrap_or(i64::MAX)
        ],
    )?;
    Ok(())
}

/// Every kept message, in the order it was decrypted: its row and its link.
pub(crate) fn waiting(conn: &Connection) -> Result<Vec<(i64, LinkId)>> {
    let mut st = conn.prepare("SELECT id, link_id FROM mbx_kept ORDER BY id")?;
    let rows = st
        .query_map([], |r| Ok((r.get::<_, i64>(0)?, r.get::<_, Vec<u8>>(1)?)))?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows
        .into_iter()
        .filter_map(|(id, l)| Some((id, LinkId(l.try_into().ok()?))))
        .collect())
}

/// Row `id` of `link`, removed (inside the transaction that takes its message): `None` when it is gone already.
pub(crate) fn take(conn: &Connection, link: &LinkId, id: i64) -> Result<Option<Kept>> {
    let row = conn
        .query_row(
            "SELECT plaintext, version, pq_len FROM mbx_kept WHERE id = ?1 AND link_id = ?2",
            params![id, &link.0[..]],
            |r| {
                Ok((
                    Zeroizing::new(r.get::<_, Vec<u8>>(0)?),
                    r.get::<_, i64>(1)?,
                    r.get::<_, i64>(2)?,
                ))
            },
        )
        .optional()?;
    let Some((plaintext, version, pq_len)) = row else {
        return Ok(None);
    };
    remove(conn, id)?;
    Ok(Some(Kept {
        plaintext,
        version: u32::try_from(version).unwrap_or_default(),
        pq_len: u32::try_from(pq_len).unwrap_or_default(),
    }))
}

/// Removes row `id`: its message was taken, or refused for good.
pub(crate) fn remove(conn: &Connection, id: i64) -> Result<()> {
    conn.execute("DELETE FROM mbx_kept WHERE id = ?1", params![id])?;
    Ok(())
}

#[cfg(test)]
#[path = "kept_tests.rs"]
mod tests;
