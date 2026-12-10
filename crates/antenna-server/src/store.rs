// SPDX-License-Identifier: AGPL-3.0-only
//! The mailbox store: SQLite with the hashes of capabilities, blobs until they are acknowledged or expire, and the
//! push target a recipient set (MAILBOX §3 "Keys and state").
//!
//! What it holds is exactly what §8.1 lets the operator be compelled to disclose: `rid`/`wid` (hashes, never the
//! capabilities), opaque blobs with their expiry day, the read day of each mailbox and the sealed push handle. No
//! arrival times, no addresses, no `link_id` (the server never sees one). `secure_delete` overwrites what `ack`,
//! `delete` and expiry remove, so a later copy of the file does not hold acknowledged blobs.
//!
//! With the `directory` role (D-171) it also holds the directory's names: each published record exactly as its key
//! signed it, and the names held for a key after it removed or replaced them, with the last day of the hold. The
//! tables are created on open like the others, so an older store gains them on its first start with the role.
//!
//! The write IDs of request inboxes that went (idle expiry or their owner's `delete`) stay in `inbox_gone` for
//! [`INBOX_GONE_DAYS`] with the day they went: an inbox's write capability is public in its name's card, so its
//! address is never released for someone else to create while cards may still name it.

use std::path::Path;

use rusqlite::{Connection, OptionalExtension, params};
use serde_bytes::ByteBuf;

use crate::error::{Error, Result, code};
use crate::wire::{Item, PushTarget};

/// How long the address (`wid`) of a request inbox that went is held after it went, in days: its write capability
/// is public in a card, so it is never released for someone else to create while cards may still name it.
pub const INBOX_GONE_DAYS: u64 = 400;

const SCHEMA: &str = "
CREATE TABLE IF NOT EXISTS mailbox (
    id INTEGER PRIMARY KEY,
    rid BLOB NOT NULL UNIQUE,
    wid BLOB NOT NULL UNIQUE,
    next_seq INTEGER NOT NULL DEFAULT 1,
    blobs INTEGER NOT NULL DEFAULT 0,
    bytes INTEGER NOT NULL DEFAULT 0,
    read_day INTEGER NOT NULL,
    push_gateway TEXT,
    push_handle BLOB
);
CREATE TABLE IF NOT EXISTS blob (
    box INTEGER NOT NULL REFERENCES mailbox(id) ON DELETE CASCADE,
    seq INTEGER NOT NULL,
    exp_day INTEGER NOT NULL,
    data BLOB NOT NULL,
    PRIMARY KEY (box, seq)
) WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS blob_exp ON blob(exp_day);
CREATE TABLE IF NOT EXISTS dir_name (
    name TEXT PRIMARY KEY,
    endpoint BLOB NOT NULL UNIQUE,
    seq INTEGER NOT NULL,
    signed BLOB NOT NULL
);
CREATE TABLE IF NOT EXISTS dir_hold (
    name TEXT PRIMARY KEY,
    endpoint BLOB NOT NULL,
    seq INTEGER NOT NULL,
    until_day INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS dir_hold_endpoint ON dir_hold(endpoint);
CREATE INDEX IF NOT EXISTS dir_hold_until ON dir_hold(until_day);
CREATE TABLE IF NOT EXISTS dir_card (
    name TEXT PRIMARY KEY,
    seq INTEGER NOT NULL,
    signed BLOB NOT NULL
);
CREATE TABLE IF NOT EXISTS inbox_gone (
    wid BLOB PRIMARY KEY,
    day INTEGER NOT NULL
) WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS inbox_gone_day ON inbox_gone(day);
CREATE TABLE IF NOT EXISTS dir_profile (
    name TEXT PRIMARY KEY,
    seq INTEGER NOT NULL,
    signed BLOB
);
";

/// A directory record as the store keeps it: who holds the name and the change it is at; the signed bytes are read
/// only to answer a lookup.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct DirEntry {
    /// The endpoint key the record names and is signed by.
    pub endpoint: [u8; 32],
    /// The record's `seq`.
    pub seq: u64,
}

/// A record to store under its name.
#[derive(Debug)]
pub struct DirWrite<'a> {
    /// The canonical name.
    pub name: &'a str,
    /// Its endpoint key.
    pub endpoint: &'a [u8; 32],
    /// Its `seq`.
    pub seq: u64,
    /// The `signed-record` bytes, served as they are.
    pub signed: &'a [u8],
}

/// What a write must fit within (from [`crate::limits::Limits`]).
#[derive(Debug, Clone, Copy)]
pub struct PutQuota {
    /// Blobs per mailbox.
    pub box_blobs: u64,
    /// Bytes per mailbox.
    pub box_bytes: u64,
    /// Total stored bytes.
    pub store_bytes: u64,
}

/// What one read may return.
#[derive(Debug, Clone, Copy)]
pub struct ReadWindow {
    /// Return blobs with a larger `seq` only.
    pub after: u64,
    /// The most blobs.
    pub max: u64,
    /// The most bytes of blobs (at least one blob is returned if any waits).
    pub max_bytes: u64,
}

/// A read: the blobs and whether more wait.
#[derive(Debug)]
pub struct Read {
    /// Blobs in ascending `seq`.
    pub items: Vec<Item>,
    /// Whether more blobs wait after these.
    pub more: bool,
}

/// The mailbox store.
pub struct Store {
    conn: Connection,
    /// Total bytes of stored blobs, kept in step with every change (checked against the storage threshold).
    total_bytes: u64,
}

fn to_i64(v: u64) -> Result<i64> {
    i64::try_from(v).map_err(|_| Error::bad("number out of range"))
}

fn to_u64(v: i64) -> u64 {
    u64::try_from(v).unwrap_or(0)
}

fn key32(v: Vec<u8>) -> Result<[u8; 32]> {
    <[u8; 32]>::try_from(v)
        .map_err(|_| Error::new(code::INTERNAL, "db: a stored key is not 32 bytes"))
}

impl Store {
    /// Opens (or creates) the store at `path`; `None` keeps it in memory.
    pub fn open(path: Option<&Path>) -> Result<Self> {
        let conn = match path {
            Some(p) => Connection::open(p)?,
            None => Connection::open_in_memory()?,
        };
        conn.execute_batch(
            "PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL; PRAGMA foreign_keys = ON;
             PRAGMA secure_delete = ON;",
        )?;
        conn.execute_batch(SCHEMA)?;
        // A request inbox (D-190): a column an older store gains on its first start
        let has_inbox = conn
            .prepare("SELECT 1 FROM pragma_table_info('mailbox') WHERE name = 'inbox'")?
            .exists([])?;
        if !has_inbox {
            conn.execute_batch("ALTER TABLE mailbox ADD COLUMN inbox INTEGER NOT NULL DEFAULT 0")?;
        }
        let total: i64 =
            conn.query_row("SELECT COALESCE(SUM(bytes), 0) FROM mailbox", [], |r| {
                r.get(0)
            })?;
        Ok(Self {
            conn,
            total_bytes: to_u64(total),
        })
    }

    /// Total bytes of stored blobs.
    pub fn total_bytes(&self) -> u64 {
        self.total_bytes
    }

    /// Creates a mailbox; `exists` if its read or write ID is taken.
    pub fn create(
        &mut self,
        rid: &[u8; 32],
        wid: &[u8; 32],
        push: Option<&PushTarget>,
        today: u64,
    ) -> Result<()> {
        self.create_kind(rid, wid, push, today, false)
    }

    /// Creates a mailbox, a request inbox when `inbox` (D-190).
    pub fn create_kind(
        &mut self,
        rid: &[u8; 32],
        wid: &[u8; 32],
        push: Option<&PushTarget>,
        today: u64,
        inbox: bool,
    ) -> Result<()> {
        let taken: Option<i64> = self
            .conn
            .query_row(
                "SELECT id FROM mailbox WHERE rid IN (?1, ?2) OR wid IN (?1, ?2)",
                params![&rid[..], &wid[..]],
                |r| r.get(0),
            )
            .optional()?;
        if taken.is_some() {
            return Err(Error::new(code::EXISTS, "mailbox ID taken"));
        }
        // The address of a request inbox that went is held, whatever kind the new mailbox would be: `exists` is the
        // answer every client already takes as "make a new seed"
        if self.inbox_gone(wid)? {
            return Err(Error::new(
                code::EXISTS,
                "the address of a request inbox that went is held",
            ));
        }
        self.conn.execute(
            "INSERT INTO mailbox (rid, wid, read_day, push_gateway, push_handle, inbox)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
            params![
                &rid[..],
                &wid[..],
                to_i64(today)?,
                push.map(|p| p.gateway.as_str()),
                push.map(|p| p.handle.as_slice()),
                inbox
            ],
        )?;
        Ok(())
    }

    /// Stores a blob in the mailbox with write ID `wid`; returns its `seq`.
    pub fn put(
        &mut self,
        wid: &[u8; 32],
        blob: &[u8],
        exp_day: u64,
        quota: PutQuota,
    ) -> Result<u64> {
        let len = blob.len() as u64;
        let tx = self.conn.transaction()?;
        let row: Option<(i64, i64, i64, i64)> = tx
            .query_row(
                "SELECT id, next_seq, blobs, bytes FROM mailbox WHERE wid = ?1",
                params![&wid[..]],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )
            .optional()?;
        let (id, seq, blobs, bytes) = row.ok_or_else(Error::unknown)?;
        let (blobs, bytes) = (to_u64(blobs), to_u64(bytes));
        if blobs.saturating_add(1) > quota.box_blobs || bytes.saturating_add(len) > quota.box_bytes
        {
            return Err(Error::new(code::QUOTA, "mailbox full"));
        }
        if self.total_bytes.saturating_add(len) > quota.store_bytes {
            return Err(Error::new(code::BUSY, "storage at the threshold"));
        }
        tx.execute(
            "INSERT INTO blob (box, seq, exp_day, data) VALUES (?1, ?2, ?3, ?4)",
            params![id, seq, to_i64(exp_day)?, blob],
        )?;
        tx.execute(
            "UPDATE mailbox SET next_seq = next_seq + 1, blobs = blobs + 1, bytes = bytes + ?2 WHERE id = ?1",
            params![id, to_i64(len)?],
        )?;
        tx.commit()?;
        self.total_bytes = self.total_bytes.saturating_add(len);
        Ok(to_u64(seq))
    }

    /// Whether `wid` is the address of a request inbox that went and is still held.
    pub fn inbox_gone(&self, wid: &[u8; 32]) -> Result<bool> {
        Ok(self
            .conn
            .query_row(
                "SELECT 1 FROM inbox_gone WHERE wid = ?1",
                params![&wid[..]],
                |_| Ok(()),
            )
            .optional()?
            .is_some())
    }

    /// The read ID of the mailbox with write ID `wid`, and whether it is a request inbox (`None`: no such mailbox). A
    /// read only: a quiet frame (MAILBOX §4.11) finds its reader by it and writes nothing.
    pub fn rid_of(&self, wid: &[u8; 32]) -> Result<Option<([u8; 32], bool)>> {
        let row: Option<(Vec<u8>, bool)> = self
            .conn
            .query_row(
                "SELECT rid, inbox FROM mailbox WHERE wid = ?1",
                params![&wid[..]],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        row.map(|(rid, inbox)| Ok((key32(rid)?, inbox))).transpose()
    }

    /// Whether the mailbox with write ID `wid` is a request inbox (`None`: no such mailbox).
    pub fn is_inbox(&self, wid: &[u8; 32]) -> Result<Option<bool>> {
        Ok(self
            .conn
            .query_row(
                "SELECT inbox FROM mailbox WHERE wid = ?1",
                params![&wid[..]],
                |r| r.get::<_, bool>(0),
            )
            .optional()?)
    }

    /// The signed card of a name, as its key signed it.
    pub fn dir_card(&self, name: &str) -> Result<Option<(u64, Vec<u8>)>> {
        Ok(self
            .conn
            .query_row(
                "SELECT seq, signed FROM dir_card WHERE name = ?1",
                params![name],
                |r| Ok((to_u64(r.get::<_, i64>(0)?), r.get::<_, Vec<u8>>(1)?)),
            )
            .optional()?)
    }

    /// Stores the card of a name (replacing an older one).
    pub fn dir_card_put(&mut self, name: &str, seq: u64, signed: &[u8]) -> Result<()> {
        self.conn.execute(
            "INSERT INTO dir_card (name, seq, signed) VALUES (?1, ?2, ?3)
             ON CONFLICT(name) DO UPDATE SET seq = excluded.seq, signed = excluded.signed",
            params![name, to_i64(seq)?, signed],
        )?;
        Ok(())
    }

    /// Removes the card of a name (its record went or moved).
    pub fn dir_card_delete(&mut self, name: &str) -> Result<()> {
        self.conn
            .execute("DELETE FROM dir_card WHERE name = ?1", params![name])?;
        Ok(())
    }

    /// The profile of a name (D-207): its `seq` and the signed bytes, or no bytes after its key deleted it (the `seq`
    /// stays while the name's record does, so the deleted profile cannot be put back).
    pub fn dir_profile(&self, name: &str) -> Result<Option<(u64, Option<Vec<u8>>)>> {
        Ok(self
            .conn
            .query_row(
                "SELECT seq, signed FROM dir_profile WHERE name = ?1",
                params![name],
                |r| Ok((to_u64(r.get::<_, i64>(0)?), r.get::<_, Option<Vec<u8>>>(1)?)),
            )
            .optional()?)
    }

    /// Stores the profile of a name at `seq`, replacing an older one; `None` deletes it and keeps the `seq`.
    pub fn dir_profile_put(&mut self, name: &str, seq: u64, signed: Option<&[u8]>) -> Result<()> {
        self.conn.execute(
            "INSERT INTO dir_profile (name, seq, signed) VALUES (?1, ?2, ?3)
             ON CONFLICT(name) DO UPDATE SET seq = excluded.seq, signed = excluded.signed",
            params![name, to_i64(seq)?, signed],
        )?;
        // The owner took the profile down: no copy of the picture stays in the write-ahead log either
        if signed.is_none() {
            self.forget()?;
        }
        Ok(())
    }

    /// How many names have a profile.
    pub fn dir_profile_count(&self) -> Result<u64> {
        let n: i64 = self.conn.query_row(
            "SELECT COUNT(*) FROM dir_profile WHERE signed IS NOT NULL",
            [],
            |r| r.get(0),
        )?;
        Ok(to_u64(n))
    }

    fn box_by_rid(&self, rid: &[u8; 32]) -> Result<Option<i64>> {
        Ok(self
            .conn
            .query_row(
                "SELECT id FROM mailbox WHERE rid = ?1",
                params![&rid[..]],
                |r| r.get(0),
            )
            .optional()?)
    }

    /// Reads the mailbox with read ID `rid` (`None`: no such mailbox) and records the read day.
    pub fn read(&mut self, rid: &[u8; 32], window: ReadWindow, today: u64) -> Result<Option<Read>> {
        let Some(id) = self.box_by_rid(rid)? else {
            return Ok(None);
        };
        self.conn.execute(
            "UPDATE mailbox SET read_day = ?2 WHERE id = ?1",
            params![id, to_i64(today)?],
        )?;
        let mut stmt = self.conn.prepare_cached(
            "SELECT seq, data FROM blob WHERE box = ?1 AND seq > ?2 AND exp_day >= ?3 ORDER BY seq LIMIT ?4",
        )?;
        let fetch = window.max.saturating_add(1);
        let rows = stmt.query_map(
            params![id, to_i64(window.after)?, to_i64(today)?, to_i64(fetch)?],
            |r| Ok((r.get::<_, i64>(0)?, r.get::<_, Vec<u8>>(1)?)),
        )?;
        let mut items = Vec::new();
        let mut size = 0u64;
        let mut more = false;
        for row in rows {
            let (seq, data) = row?;
            let len = data.len() as u64;
            let full = items.len() as u64 >= window.max
                || (!items.is_empty() && size.saturating_add(len) > window.max_bytes);
            if full {
                more = true;
                break;
            }
            size = size.saturating_add(len);
            items.push(Item {
                seq: to_u64(seq),
                blob: ByteBuf::from(data),
            });
        }
        Ok(Some(Read { items, more }))
    }

    /// Makes a removal final in the files: `secure_delete` zeroes the pages in the database, but until a checkpoint the
    /// WAL still holds the frames with the removed blobs (measured: an acknowledged blob was readable in
    /// `mailbox.sqlite-wal` while the server ran). A truncating checkpoint after every removal leaves no copy in either
    /// file. What the filesystem keeps in freed blocks is below this layer (the operator's disk encryption).
    fn forget(&self) -> Result<()> {
        self.conn
            .query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |_| Ok(()))
            .optional()?;
        Ok(())
    }

    /// Deletes every blob with `seq ≤ through` in the mailbox with read ID `rid`.
    pub fn ack(&mut self, rid: &[u8; 32], through: u64, today: u64) -> Result<()> {
        let id = self.box_by_rid(rid)?.ok_or_else(Error::unknown)?;
        let tx = self.conn.transaction()?;
        let (n, freed): (i64, i64) = tx.query_row(
            "SELECT COUNT(*), COALESCE(SUM(LENGTH(data)), 0) FROM blob WHERE box = ?1 AND seq <= ?2",
            params![id, to_i64(through.min(i64::MAX as u64))?],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )?;
        tx.execute(
            "DELETE FROM blob WHERE box = ?1 AND seq <= ?2",
            params![id, to_i64(through.min(i64::MAX as u64))?],
        )?;
        tx.execute(
            "UPDATE mailbox SET blobs = blobs - ?2, bytes = bytes - ?3, read_day = ?4 WHERE id = ?1",
            params![id, n, freed, to_i64(today)?],
        )?;
        tx.commit()?;
        self.total_bytes = self.total_bytes.saturating_sub(to_u64(freed));
        self.forget()
    }

    /// Deletes the mailbox with read ID `rid`, its blobs and its push target; a request inbox's address is held
    /// from `today` ([`INBOX_GONE_DAYS`]).
    pub fn delete(&mut self, rid: &[u8; 32], today: u64) -> Result<()> {
        let tx = self.conn.transaction()?;
        let row: Option<(i64, i64)> = tx
            .query_row(
                "SELECT id, bytes FROM mailbox WHERE rid = ?1",
                params![&rid[..]],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        let (id, bytes) = row.ok_or_else(Error::unknown)?;
        tx.execute(
            "INSERT OR IGNORE INTO inbox_gone (wid, day) SELECT wid, ?2 FROM mailbox WHERE id = ?1 AND inbox = 1",
            params![id, to_i64(today)?],
        )?;
        tx.execute("DELETE FROM blob WHERE box = ?1", params![id])?;
        tx.execute("DELETE FROM mailbox WHERE id = ?1", params![id])?;
        tx.commit()?;
        self.total_bytes = self.total_bytes.saturating_sub(to_u64(bytes));
        self.forget()
    }

    /// Sets or removes the push target of the mailbox with read ID `rid`.
    pub fn set_push(&mut self, rid: &[u8; 32], target: Option<&PushTarget>) -> Result<()> {
        let n = self.conn.execute(
            "UPDATE mailbox SET push_gateway = ?2, push_handle = ?3 WHERE rid = ?1",
            params![
                &rid[..],
                target.map(|p| p.gateway.as_str()),
                target.map(|p| p.handle.as_slice())
            ],
        )?;
        if n == 0 {
            return Err(Error::unknown());
        }
        Ok(())
    }

    /// The mailbox with write ID `wid` and its push target, if it has one (a `put` that asks to wake, D-163).
    pub fn push_of(&self, wid: &[u8; 32]) -> Result<Option<(i64, PushTarget)>> {
        let row: Option<(i64, Option<String>, Option<Vec<u8>>)> = self
            .conn
            .query_row(
                "SELECT id, push_gateway, push_handle FROM mailbox WHERE wid = ?1",
                params![&wid[..]],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .optional()?;
        Ok(match row {
            Some((id, Some(gateway), Some(handle))) => Some((
                id,
                PushTarget {
                    gateway,
                    handle: ByteBuf::from(handle),
                },
            )),
            _ => None,
        })
    }

    /// The push target of the mailbox `id` as it is now.
    pub fn push_by_id(&self, id: i64) -> Result<Option<PushTarget>> {
        let row: Option<(Option<String>, Option<Vec<u8>>)> = self
            .conn
            .query_row(
                "SELECT push_gateway, push_handle FROM mailbox WHERE id = ?1",
                params![id],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        Ok(match row {
            Some((Some(gateway), Some(handle))) => Some(PushTarget {
                gateway,
                handle: ByteBuf::from(handle),
            }),
            _ => None,
        })
    }

    /// Removes the push target of the mailbox `id` when it is still `handle` (the gateway answered `gone`); a target
    /// the recipient replaced in the meantime stays.
    pub fn clear_push(&mut self, id: i64, handle: &[u8]) -> Result<bool> {
        let n = self.conn.execute(
            "UPDATE mailbox SET push_gateway = NULL, push_handle = NULL WHERE id = ?1 AND push_handle = ?2",
            params![id, handle],
        )?;
        if n > 0 {
            self.forget()?;
        }
        Ok(n > 0)
    }

    /// Deletes expired blobs (their `exp_day` is before `today`) and mailboxes not read for more than `idle_days`,
    /// holds the addresses of the request inboxes among them and forgets the holds older than [`INBOX_GONE_DAYS`];
    /// returns how many blobs and mailboxes went.
    pub fn gc(&mut self, today: u64, idle_days: u64) -> Result<(u64, u64)> {
        let tx = self.conn.transaction()?;
        let cutoff = to_i64(today.saturating_sub(idle_days))?;
        tx.execute(
            "INSERT OR IGNORE INTO inbox_gone (wid, day) SELECT wid, ?2 FROM mailbox WHERE read_day < ?1 AND inbox = 1",
            params![cutoff, to_i64(today)?],
        )?;
        tx.execute(
            "DELETE FROM inbox_gone WHERE day < ?1",
            params![to_i64(today.saturating_sub(INBOX_GONE_DAYS))?],
        )?;
        tx.execute(
            "DELETE FROM blob WHERE box IN (SELECT id FROM mailbox WHERE read_day < ?1)",
            params![cutoff],
        )?;
        let gone_boxes = tx.execute("DELETE FROM mailbox WHERE read_day < ?1", params![cutoff])?;
        let expired = tx.execute(
            "DELETE FROM blob WHERE exp_day < ?1",
            params![to_i64(today)?],
        )?;
        // Recount what is left rather than track each deleted row: one pass, and the counters can never drift.
        tx.execute_batch(
            "UPDATE mailbox SET
                 blobs = (SELECT COUNT(*) FROM blob WHERE blob.box = mailbox.id),
                 bytes = (SELECT COALESCE(SUM(LENGTH(data)), 0) FROM blob WHERE blob.box = mailbox.id);",
        )?;
        let total: i64 = tx.query_row("SELECT COALESCE(SUM(bytes), 0) FROM mailbox", [], |r| {
            r.get(0)
        })?;
        tx.commit()?;
        self.total_bytes = to_u64(total);
        if expired > 0 || gone_boxes > 0 {
            self.forget()?;
        }
        Ok((expired as u64, gone_boxes as u64))
    }
}

/// The directory's names (D-171). The caller holds the store's lock across a read and the write that depends on it.
impl Store {
    /// The `signed-record` bytes stored under `name`.
    pub fn dir_signed(&self, name: &str) -> Result<Option<Vec<u8>>> {
        Ok(self
            .conn
            .query_row(
                "SELECT signed FROM dir_name WHERE name = ?1",
                params![name],
                |r| r.get(0),
            )
            .optional()?)
    }

    /// The record under `name`.
    pub fn dir_by_name(&self, name: &str) -> Result<Option<DirEntry>> {
        let row: Option<(Vec<u8>, i64)> = self
            .conn
            .query_row(
                "SELECT endpoint, seq FROM dir_name WHERE name = ?1",
                params![name],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        row.map(|(e, seq)| {
            Ok(DirEntry {
                endpoint: key32(e)?,
                seq: to_u64(seq),
            })
        })
        .transpose()
    }

    /// The name and `seq` of the record of `endpoint` (a key has at most one).
    pub fn dir_by_endpoint(&self, endpoint: &[u8; 32]) -> Result<Option<(String, u64)>> {
        let row: Option<(String, i64)> = self
            .conn
            .query_row(
                "SELECT name, seq FROM dir_name WHERE endpoint = ?1",
                params![&endpoint[..]],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        Ok(row.map(|(n, s)| (n, to_u64(s))))
    }

    /// The hold on `name` that is still in force on `today`.
    pub fn dir_hold(&self, name: &str, today: u64) -> Result<Option<DirEntry>> {
        let row: Option<(Vec<u8>, i64)> = self
            .conn
            .query_row(
                "SELECT endpoint, seq FROM dir_hold WHERE name = ?1 AND until_day >= ?2",
                params![name, to_i64(today)?],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        row.map(|(e, seq)| {
            Ok(DirEntry {
                endpoint: key32(e)?,
                seq: to_u64(seq),
            })
        })
        .transpose()
    }

    /// The highest `seq` the store still knows for `endpoint`: its record's and its holds' in force on `today`.
    pub fn dir_last_seq(&self, endpoint: &[u8; 32], today: u64) -> Result<Option<u64>> {
        let seq: Option<i64> = self.conn.query_row(
            "SELECT MAX(seq) FROM (
                 SELECT seq FROM dir_name WHERE endpoint = ?1
                 UNION ALL SELECT seq FROM dir_hold WHERE endpoint = ?1 AND until_day >= ?2)",
            params![&endpoint[..], to_i64(today)?],
            |r| r.get(0),
        )?;
        Ok(seq.map(to_u64))
    }

    /// How many names have a record.
    pub fn dir_count(&self) -> Result<u64> {
        let n: i64 = self
            .conn
            .query_row("SELECT COUNT(*) FROM dir_name", [], |r| r.get(0))?;
        Ok(to_u64(n))
    }

    /// Stores `w` under its name, replacing the record there (an update by the same key) and any hold on the name.
    /// When the key had a record under another name (`replaced`: that name and its `seq`), that record goes and its
    /// name is held for the key through `hold_until_day`.
    pub fn dir_put(
        &mut self,
        w: &DirWrite<'_>,
        replaced: Option<(&str, u64)>,
        hold_until_day: u64,
    ) -> Result<()> {
        let tx = self.conn.transaction()?;
        if let Some((old, old_seq)) = replaced {
            tx.execute("DELETE FROM dir_name WHERE name = ?1", params![old])?;
            tx.execute("DELETE FROM dir_card WHERE name = ?1", params![old])?;
            tx.execute("DELETE FROM dir_profile WHERE name = ?1", params![old])?;
            tx.execute(
                "INSERT OR REPLACE INTO dir_hold (name, endpoint, seq, until_day) VALUES (?1, ?2, ?3, ?4)",
                params![old, &w.endpoint[..], to_i64(old_seq)?, to_i64(hold_until_day)?],
            )?;
        }
        tx.execute("DELETE FROM dir_hold WHERE name = ?1", params![w.name])?;
        // A card and a profile belong to the key that signed them: a name that comes to another key loses both
        tx.execute(
            "DELETE FROM dir_card WHERE name = ?1
               AND NOT EXISTS (SELECT 1 FROM dir_name WHERE name = ?1 AND endpoint = ?2)",
            params![w.name, &w.endpoint[..]],
        )?;
        tx.execute(
            "DELETE FROM dir_profile WHERE name = ?1
               AND NOT EXISTS (SELECT 1 FROM dir_name WHERE name = ?1 AND endpoint = ?2)",
            params![w.name, &w.endpoint[..]],
        )?;
        tx.execute(
            // An upsert on the name only: a second record of the same key violates `endpoint UNIQUE` and fails,
            // where `INSERT OR REPLACE` would silently delete the key's other record without holding its name
            "INSERT INTO dir_name (name, endpoint, seq, signed) VALUES (?1, ?2, ?3, ?4)
             ON CONFLICT(name) DO UPDATE SET endpoint = excluded.endpoint, seq = excluded.seq, signed = excluded.signed",
            params![w.name, &w.endpoint[..], to_i64(w.seq)?, w.signed],
        )?;
        tx.commit()?;
        Ok(())
    }

    /// Removes the record under `name` and holds the name for `endpoint` through `hold_until_day`, at `seq` (the
    /// deletion's).
    pub fn dir_delete(
        &mut self,
        name: &str,
        endpoint: &[u8; 32],
        seq: u64,
        hold_until_day: u64,
    ) -> Result<()> {
        let tx = self.conn.transaction()?;
        tx.execute("DELETE FROM dir_name WHERE name = ?1", params![name])?;
        tx.execute("DELETE FROM dir_card WHERE name = ?1", params![name])?;
        tx.execute("DELETE FROM dir_profile WHERE name = ?1", params![name])?;
        tx.execute(
            "INSERT OR REPLACE INTO dir_hold (name, endpoint, seq, until_day) VALUES (?1, ?2, ?3, ?4)",
            params![name, &endpoint[..], to_i64(seq)?, to_i64(hold_until_day)?],
        )?;
        tx.commit()?;
        self.forget()
    }

    /// Forgets holds that ended before `today`; returns how many.
    pub fn dir_gc(&mut self, today: u64) -> Result<u64> {
        let n = self.conn.execute(
            "DELETE FROM dir_hold WHERE until_day < ?1",
            params![to_i64(today)?],
        )?;
        if n > 0 {
            self.forget()?;
        }
        Ok(n as u64)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const Q: PutQuota = PutQuota {
        box_blobs: 3,
        box_bytes: 1000,
        store_bytes: 1 << 20,
    };

    fn all() -> ReadWindow {
        ReadWindow {
            after: 0,
            max: 256,
            max_bytes: 1 << 20,
        }
    }

    #[test]
    fn put_read_ack_keeps_counters_in_step() {
        let mut s = Store::open(None).unwrap();
        s.create(&[1; 32], &[2; 32], None, 100).unwrap();
        assert_eq!(s.put(&[2; 32], b"one", 130, Q).unwrap(), 1);
        assert_eq!(s.put(&[2; 32], b"two", 130, Q).unwrap(), 2);
        assert_eq!(s.total_bytes(), 6);
        let r = s.read(&[1; 32], all(), 101).unwrap().unwrap();
        assert_eq!(r.items.len(), 2);
        s.ack(&[1; 32], 1, 101).unwrap();
        assert_eq!(s.total_bytes(), 3);
        let r = s.read(&[1; 32], all(), 101).unwrap().unwrap();
        assert_eq!(r.items.iter().map(|i| i.seq).collect::<Vec<_>>(), vec![2]);
        s.gc(101, 60).unwrap();
        assert_eq!(s.total_bytes(), 3);
    }

    #[test]
    fn the_read_id_does_not_write_and_the_write_id_does_not_read() {
        let mut s = Store::open(None).unwrap();
        s.create(&[1; 32], &[2; 32], None, 100).unwrap();
        assert_eq!(
            s.put(&[1; 32], b"x", 130, Q).unwrap_err().code,
            code::UNKNOWN
        );
        assert!(s.read(&[2; 32], all(), 100).unwrap().is_none());
        assert_eq!(s.ack(&[2; 32], 9, 100).unwrap_err().code, code::UNKNOWN);
        assert_eq!(s.delete(&[2; 32], 100).unwrap_err().code, code::UNKNOWN);
    }

    #[test]
    fn a_name_moves_holds_and_expires() {
        let mut s = Store::open(None).unwrap();
        let (e1, e2) = ([1u8; 32], [2u8; 32]);
        let w = |name, endpoint, seq| DirWrite {
            name,
            endpoint,
            seq,
            signed: b"signed",
        };
        s.dir_put(&w("alice", &e1, 1), None, 0).unwrap();
        assert_eq!(s.dir_by_endpoint(&e1).unwrap(), Some(("alice".into(), 1)));
        // The key moves to another name: the old one is held for it, the record goes
        s.dir_put(&w("alice2", &e1, 2), Some(("alice", 1)), 114)
            .unwrap();
        assert!(s.dir_by_name("alice").unwrap().is_none());
        assert_eq!(
            s.dir_hold("alice", 114).unwrap(),
            Some(DirEntry {
                endpoint: e1,
                seq: 1
            })
        );
        assert!(s.dir_hold("alice", 115).unwrap().is_none());
        assert_eq!(s.dir_last_seq(&e1, 100).unwrap(), Some(2));
        assert_eq!(s.dir_last_seq(&e2, 100).unwrap(), None);
        // A record under a held name replaces the hold
        s.dir_put(&w("alice", &e1, 3), Some(("alice2", 2)), 114)
            .unwrap();
        assert!(s.dir_hold("alice", 100).unwrap().is_none());
        s.dir_delete("alice", &e1, 4, 114).unwrap();
        assert_eq!(s.dir_count().unwrap(), 0);
        assert_eq!(s.dir_last_seq(&e1, 100).unwrap(), Some(4));
        assert_eq!(s.dir_gc(115).unwrap(), 2);
        assert_eq!(s.dir_last_seq(&e1, 115).unwrap(), None);
        // One record per key is also the schema's rule
        s.dir_put(&w("bobby", &e2, 1), None, 0).unwrap();
        assert!(s.dir_put(&w("carol", &e2, 2), None, 0).is_err());
    }

    /// D-207: a profile keeps its `seq` when deleted, and goes with its name's record when the name goes, moves or
    /// comes to another key.
    #[test]
    fn a_profile_goes_with_its_name() {
        let mut s = Store::open(None).unwrap();
        let (e1, e2) = ([1u8; 32], [2u8; 32]);
        let w = |name, endpoint, seq| DirWrite {
            name,
            endpoint,
            seq,
            signed: b"signed",
        };
        s.dir_put(&w("alice", &e1, 1), None, 0).unwrap();
        s.dir_profile_put("alice", 1, Some(b"p1")).unwrap();
        assert_eq!(s.dir_profile_count().unwrap(), 1);
        s.dir_profile_put("alice", 2, None).unwrap();
        assert_eq!(s.dir_profile("alice").unwrap(), Some((2, None)));
        assert_eq!(s.dir_profile_count().unwrap(), 0);
        s.dir_profile_put("alice", 3, Some(b"p3")).unwrap();
        // An update of the record by its key keeps the profile
        s.dir_put(&w("alice", &e1, 2), None, 0).unwrap();
        assert!(s.dir_profile("alice").unwrap().is_some());
        // The key moves to another name: the old name's profile goes
        s.dir_put(&w("alice2", &e1, 3), Some(("alice", 2)), 114)
            .unwrap();
        assert!(s.dir_profile("alice").unwrap().is_none());
        s.dir_profile_put("alice2", 4, Some(b"p4")).unwrap();
        s.dir_delete("alice2", &e1, 5, 114).unwrap();
        assert!(s.dir_profile("alice2").unwrap().is_none());
        // A name that comes to another key loses the old key's profile
        s.dir_put(&w("bobby", &e1, 6), None, 0).unwrap();
        s.dir_profile_put("bobby", 1, Some(b"pb")).unwrap();
        s.dir_delete("bobby", &e1, 7, 0).unwrap();
        s.dir_profile_put("bobby", 2, Some(b"stray")).unwrap();
        s.dir_put(&w("bobby", &e2, 1), None, 0).unwrap();
        assert!(s.dir_profile("bobby").unwrap().is_none());
    }
}
