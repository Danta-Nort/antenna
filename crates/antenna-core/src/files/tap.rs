// SPDX-License-Identifier: AGPL-3.0-only
//! Files that wait for the owner's tap (`docs/PROTOCOL.md` §30.1, `docs/CONTROL.md` §42, D-174; experimental): an
//! offer from a contact kept at `limited` is recorded in quarantine as any offer, and nothing is downloaded until the
//! owner's `file_fetch`. The wait is a row of this node's database keyed by link and file ID, so the quarantine
//! record's format stays as it is; the row goes when the owner fetches the file (or with the link).
//!
//! The level counts when the offer arrives, as for the message's `silent` mark: raising it later releases nothing
//! (old files stay tap-to-download, as media auto-download settings work in other messengers), and while the contact
//! is blocked nothing is fetched, not even on a tap.

use std::sync::{Arc, PoisonError};

use antenna_files::quarantine::State;
use antenna_proto::{
    LinkId,
    closeness::Closeness,
    control::{FileInfo, code},
    files::{FileOffer, Manifest},
};
use data_encoding::HEXLOWER;
use rusqlite::{Connection, OptionalExtension, params};

use super::OUT_KEEP_MS;
use crate::{
    error::{Error, Result},
    node::Session,
    now_ms,
};

/// The waiting files, one row per offered file. Removed with the link.
pub(crate) const SCHEMA: &str = "
CREATE TABLE IF NOT EXISTS file_taps(
  link_id BLOB NOT NULL REFERENCES links(link_id) ON DELETE CASCADE,
  file_id TEXT NOT NULL,
  at_ms INTEGER NOT NULL,
  PRIMARY KEY(link_id, file_id)
);
";

/// Whether an offer that arrives at this level waits for the owner's tap.
pub(crate) fn waits_at(level: Closeness) -> bool {
    level == Closeness::Limited
}

/// The quarantine ID an offer will get (the hex of the manifest's `file_id`), before the offer is checked; `None` for
/// a manifest that does not parse (the offer will be refused anyway).
pub(crate) fn offered_id(offer: &FileOffer) -> Option<String> {
    antenna_proto::from_cbor::<Manifest>(&offer.manifest.body)
        .ok()
        .map(|m| HEXLOWER.encode(&m.file_id))
}

/// Marks a file as waiting. Returns false when it already was.
pub(crate) fn hold(conn: &Connection, link: &LinkId, id: &str, now_ms: u64) -> Result<bool> {
    let n = conn.execute(
        "INSERT OR IGNORE INTO file_taps(link_id, file_id, at_ms) VALUES (?1, ?2, ?3)",
        params![&link.0[..], id, i64::try_from(now_ms).unwrap_or(i64::MAX)],
    )?;
    Ok(n > 0)
}

/// Whether the file waits for the owner's tap.
pub(crate) fn waits(conn: &Connection, link: &LinkId, id: &str) -> Result<bool> {
    Ok(conn
        .query_row(
            "SELECT 1 FROM file_taps WHERE link_id = ?1 AND file_id = ?2",
            params![&link.0[..], id],
            |_| Ok(()),
        )
        .optional()?
        .is_some())
}

/// Ends the wait. Returns false when the file was not waiting (so two taps start one download).
pub(crate) fn release(conn: &Connection, link: &LinkId, id: &str) -> Result<bool> {
    let n = conn.execute(
        "DELETE FROM file_taps WHERE link_id = ?1 AND file_id = ?2",
        params![&link.0[..], id],
    )?;
    Ok(n > 0)
}

/// Drops the rows of a link's files that no longer wait in quarantine (rejected, withdrawn), keeping `waiting`.
pub(crate) fn prune(conn: &Connection, link: &LinkId, waiting: &[String]) -> Result<()> {
    let mut st = conn.prepare("SELECT file_id FROM file_taps WHERE link_id = ?1")?;
    let ids = st
        .query_map(params![&link.0[..]], |r| r.get::<_, String>(0))?
        .collect::<std::result::Result<Vec<_>, _>>()?;
    for id in ids.iter().filter(|id| !waiting.contains(id)) {
        release(conn, link, id)?;
    }
    Ok(())
}

impl Session {
    /// Whether a quarantine record waits for the owner's tap: only an `offered` one can. A wait that cannot be read
    /// counts as a wait (fail closed): the file stays offered until the owner taps, never downloads on its own.
    pub(crate) fn file_waits(&self, link: &LinkId, id: &str, state: &State) -> bool {
        if *state != State::Offered {
            return false;
        }
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        waits(db.conn(), link, id).unwrap_or_else(|e| {
            tracing::warn!("files: whether a file waits for a tap: {e}");
            true
        })
    }

    /// The owner's `file_fetch` (`antenna files fetch`): a file that waits for the tap is downloaded and checked as any
    /// other, every check unchanged. The download runs on its own; its `file` events follow.
    pub async fn owner_file_fetch(self: &Arc<Self>, id: &str) -> Result<FileInfo> {
        let (item, row) = self.find_file(id, None)?;
        if !self.file_waits(&row.link_id, &item.id, &item.state) {
            return Err(Error::new(
                antenna_files::error::code::BAD_STATE,
                "this file does not wait for a tap: it is downloading or already here",
            ));
        }
        // Blocked after it arrived: nothing of the contact is fetched (PROTOCOL §30.1)
        if row.closeness == Closeness::Blocked {
            return Err(Error::new(
                code::FORBIDDEN,
                "this contact is blocked: unblock them to download their files",
            ));
        }
        // The sender stops serving a file nobody answered within this time
        if item.created_ms.saturating_add(OUT_KEEP_MS) < now_ms() {
            return Err(Error::new(
                antenna_files::error::code::TRANSFER,
                "the contact no longer offers this file: ask them to send it again",
            ));
        }
        let released = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            release(db.conn(), &row.link_id, &item.id)?
        };
        if !released {
            return Err(Error::new(
                antenna_files::error::code::BAD_STATE,
                "this file is already downloading",
            ));
        }
        let info = self.file_info(&item, &row.label);
        self.emit_file(&row.link_id, info.clone());
        let me = self.clone();
        let (link, id) = (row.link_id, item.id);
        tokio::spawn(async move { me.download_and_check(link, id).await });
        Ok(info)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn db() -> Connection {
        let c = Connection::open_in_memory().unwrap();
        c.execute_batch(
            "PRAGMA foreign_keys = ON; CREATE TABLE links(link_id BLOB PRIMARY KEY);
             INSERT INTO links VALUES (x'0101010101010101010101010101010101010101010101010101010101010101');",
        )
        .unwrap();
        c.execute_batch(SCHEMA).unwrap();
        c
    }

    #[test]
    fn only_limited_waits() {
        for (level, waits) in [
            (Closeness::Blocked, false),
            (Closeness::Limited, true),
            (Closeness::Normal, false),
            (Closeness::Close, false),
            (Closeness::Family, false),
        ] {
            assert_eq!(waits_at(level), waits, "{level:?}");
        }
    }

    #[test]
    fn a_wait_is_released_once_and_pruned_when_the_file_is_gone() {
        let c = db();
        let link = LinkId([1; 32]);
        assert!(hold(&c, &link, "aa", 1).unwrap());
        assert!(!hold(&c, &link, "aa", 2).unwrap(), "already waiting");
        assert!(hold(&c, &link, "bb", 3).unwrap());
        assert!(waits(&c, &link, "aa").unwrap());
        assert!(!waits(&c, &LinkId([2; 32]), "aa").unwrap(), "per link");
        assert!(release(&c, &link, "aa").unwrap());
        assert!(
            !release(&c, &link, "aa").unwrap(),
            "a second tap starts nothing"
        );
        assert!(!waits(&c, &link, "aa").unwrap());
        hold(&c, &link, "cc", 4).unwrap();
        prune(&c, &link, &["cc".to_string()]).unwrap();
        assert!(!waits(&c, &link, "bb").unwrap());
        assert!(waits(&c, &link, "cc").unwrap());
    }
}
