// SPDX-License-Identifier: AGPL-3.0-only
//! A file's ciphertext through the contact's mailbox (D-187; experimental with D-144 and D-181).
//!
//! The person's act ("send a photo") must not wait for the contact to be online, as for messages (D-181). So right
//! after the offer is queued, the same `xfile/0` ciphertext the link would serve (PROTOCOL §19) goes into the
//! contact's mailbox in pieces of [`FILE_PIECE`] bytes, each inside the link's ratchet ([`MbxFile`]) and under the
//! mailbox's outer layer (MAILBOX §4.5), exactly as a summary or a group item travels: nothing new is encrypted any
//! other way, and a piece looks to the server like any message of the largest padding bucket.
//!
//! - **The sender** records the file ([`out_add`]) and a pass puts its pieces in order, one at a time, remembering how
//!   many are on the server, so a pass that stops (no network, a full mailbox, the app parked) goes on later from the
//!   first missing piece. The offer itself is an ordinary message and goes first, with the one push of the file; no
//!   piece asks for a push (one wake per file, not per piece).
//! - **The receiver** stores each piece in the ratchet's transaction ([`take_piece`]; the phone's extension too, so
//!   it never decrypts a piece twice and never joins one), keyed by (link, file, number): a piece read twice is one
//!   row. Once all are here and the offer is recorded, the file pipeline joins them into the link's blob store,
//!   where they count only if they are exactly the manifest's `blob` (BLAKE3) and `blob_size`; the check, the
//!   quarantine and the trust level's rules then run unchanged.
//! - **Only through the server** when the contact's node lists `mbx-file/1` ([`Session::mbx_file_only`]): the sender
//!   keeps the ciphertext under a tag of its own until the pieces are on the server and never serves it, the receiver
//!   never dials for it. To an older node the file is still served over the link (and the pieces, refused there, go
//!   by the D-181 rule anyway).
//!
//! Bounds: a file through the mailbox is at most [`antenna_proto::mailbox::FILE_MAX`]; pieces of one contact waiting
//! here at most [`IN_LINK_MAX`] bytes; rows of either side live at most 30 days, the mailbox's own ceiling (D-160).

use std::collections::HashMap;
use std::io::SeekFrom;
use std::sync::{Arc, LazyLock, Mutex as StdMutex, PoisonError};
use std::time::{Duration, Instant};

use antenna_proto::LinkId;
use antenna_proto::control::{FileMailbox, code};
use antenna_proto::mailbox::{FILE_PIECE, FilePiece, MbxFile, file_piece_len, file_pieces};
use rusqlite::{Connection, OptionalExtension, params};
use tokio::io::{AsyncReadExt as _, AsyncSeekExt as _};
use zeroize::Zeroizing;

use super::{Files, LinkStore, hex};
use crate::error::{Error, Result};
use crate::mailbox::frame::Put;
use crate::node::{LinkShared, Session};
use crate::now_ms;

/// Tables of the mailbox path (created with the base schema, schema 24).
pub(crate) const SCHEMA: &str = r#"
-- Files this node sends through the contact's mailbox (D-187): `put` of their pieces are on the server
CREATE TABLE IF NOT EXISTS mbx_file_out(
  link_id BLOB NOT NULL,
  file_id BLOB NOT NULL,
  blob BLOB NOT NULL,
  size INTEGER NOT NULL,
  msg BLOB NOT NULL,
  put INTEGER NOT NULL DEFAULT 0,
  created_ms INTEGER NOT NULL,
  PRIMARY KEY(link_id, file_id)
);
-- Pieces of the contacts' files read from this node's mailboxes, until their file is joined (D-187)
CREATE TABLE IF NOT EXISTS mbx_file_in(
  link_id BLOB NOT NULL,
  file_id BLOB NOT NULL,
  i INTEGER NOT NULL,
  blob BLOB NOT NULL,
  size INTEGER NOT NULL,
  data BLOB NOT NULL,
  created_ms INTEGER NOT NULL,
  PRIMARY KEY(link_id, file_id, i)
);
"#;

/// Bytes of pieces one contact may have waiting here: two of the largest files.
pub(crate) const IN_LINK_MAX: u64 = 2 * antenna_proto::mailbox::FILE_MAX;
/// How long a row of either side lives: the mailbox never keeps a blob longer (D-160).
const KEEP_MS: u64 = 30 * 24 * 3600 * 1000;
/// How long a pass waits for a server that answered `rate_limited` before it tries the same piece again, and how
/// many times.
const RATE_WAIT: Duration = Duration::from_secs(5);
const RATE_TRIES: u32 = 24;
/// Progress events of one file: at most this often.
const PROGRESS_EVERY: Duration = Duration::from_millis(500);

fn i64_of(v: u64) -> i64 {
    i64::try_from(v).unwrap_or(i64::MAX)
}

fn u64_of(v: i64) -> u64 {
    u64::try_from(v).unwrap_or(0)
}

fn arr<const N: usize>(v: Vec<u8>, what: &str) -> Result<[u8; N]> {
    v.try_into()
        .map_err(|_| Error::internal(format!("db: {what} is not {N} bytes")))
}

// The sender's rows

/// A file being put into the contact's mailbox.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct OutRow {
    /// The manifest's `file_id`.
    pub file_id: [u8; 16],
    /// The manifest's `blob`.
    pub blob: [u8; 32],
    /// The manifest's `blob_size`.
    pub size: u64,
    /// Pieces on the server: `0..put`.
    pub put: u32,
    /// Pieces in all.
    pub total: u32,
    /// The offer message.
    pub msg: [u8; 32],
}

/// Records a sent file for the mailbox. `None`: too large (or empty) for the mailbox, nothing recorded.
pub(crate) fn out_add(
    conn: &Connection,
    link: &LinkId,
    file_id: &[u8; 16],
    blob: &[u8; 32],
    size: u64,
    msg: &[u8; 32],
    now: u64,
) -> Result<Option<u32>> {
    let Some(total) = file_pieces(size) else {
        return Ok(None);
    };
    conn.execute(
        "INSERT OR IGNORE INTO mbx_file_out(link_id, file_id, blob, size, msg, put, created_ms)
         VALUES (?1, ?2, ?3, ?4, ?5, 0, ?6)",
        params![
            &link.0[..],
            &file_id[..],
            &blob[..],
            i64_of(size),
            &msg[..],
            i64_of(now)
        ],
    )?;
    Ok(Some(total))
}

/// The link's files with pieces still to put, oldest first.
pub(crate) fn out_pending(conn: &Connection, link: &LinkId) -> Result<Vec<OutRow>> {
    let mut st = conn.prepare(
        "SELECT file_id, blob, size, put, msg FROM mbx_file_out WHERE link_id = ?1 ORDER BY created_ms, rowid",
    )?;
    let rows = st
        .query_map(params![&link.0[..]], |r| {
            Ok((
                r.get::<_, Vec<u8>>(0)?,
                r.get::<_, Vec<u8>>(1)?,
                r.get::<_, i64>(2)?,
                r.get::<_, i64>(3)?,
                r.get::<_, Vec<u8>>(4)?,
            ))
        })?
        .collect::<std::result::Result<Vec<_>, _>>()?;
    let mut out = Vec::new();
    for (id, blob, size, put, msg) in rows {
        let size = u64_of(size);
        let Some(total) = file_pieces(size) else {
            continue;
        };
        let put = u32::try_from(put).unwrap_or(u32::MAX).min(total);
        if put < total {
            out.push(OutRow {
                file_id: arr(id, "file id")?,
                blob: arr(blob, "blob")?,
                size,
                put,
                total,
                msg: arr(msg, "message id")?,
            });
        }
    }
    Ok(out)
}

/// Some piece of a sent file whose ID or offer message ID starts with `prefix` (lowercase hex) is on the server.
pub(crate) fn out_on_server(conn: &Connection, prefix: &str) -> Result<bool> {
    let like = format!("{prefix}%");
    Ok(conn
        .query_row(
            "SELECT 1 FROM mbx_file_out WHERE put > 0
             AND (lower(hex(file_id)) LIKE ?1 OR lower(hex(msg)) LIKE ?1) LIMIT 1",
            params![like],
            |_| Ok(()),
        )
        .optional()?
        .is_some())
}

/// Pieces `0..put` of a sent file are on the server.
pub(crate) fn out_set_put(
    conn: &Connection,
    link: &LinkId,
    file_id: &[u8; 16],
    put: u32,
) -> Result<()> {
    conn.execute(
        "UPDATE mbx_file_out SET put = max(put, ?3) WHERE link_id = ?1 AND file_id = ?2",
        params![&link.0[..], &file_id[..], put],
    )?;
    Ok(())
}

/// A sent file is no longer put (its blob is gone from the link store).
pub(crate) fn out_forget(conn: &Connection, link: &LinkId, file_id: &[u8; 16]) -> Result<()> {
    conn.execute(
        "DELETE FROM mbx_file_out WHERE link_id = ?1 AND file_id = ?2",
        params![&link.0[..], &file_id[..]],
    )?;
    Ok(())
}

/// How far a sent file is: (pieces on the server, pieces in all).
pub(crate) fn out_state(
    conn: &Connection,
    link: &LinkId,
    file_id: &[u8; 16],
) -> Result<Option<(u32, u32)>> {
    let r: Option<(i64, i64)> = conn
        .query_row(
            "SELECT size, put FROM mbx_file_out WHERE link_id = ?1 AND file_id = ?2",
            params![&link.0[..], &file_id[..]],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?;
    Ok(r.and_then(|(size, put)| {
        let total = file_pieces(u64_of(size))?;
        Some((u32::try_from(put).unwrap_or(u32::MAX).min(total), total))
    }))
}

// The receiver's rows

/// What became of one piece read from this node's mailbox.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Taken {
    /// Stored (`new`), or the same piece was here already; with the file's pieces here and in all.
    Stored { new: bool, done: u32, total: u32 },
    /// Refused for good (acknowledged, the sender's direct path remains): the code says why.
    Refused(&'static str),
}

/// Stores a piece in the caller's transaction (the ratchet's). A piece that disagrees with the file's earlier pieces
/// (another blob or size), one whose fields do not hold, or one beyond the link's [`IN_LINK_MAX`] is refused.
pub(crate) fn take_piece(
    conn: &Connection,
    link: &LinkId,
    p: &FilePiece,
    now: u64,
) -> Result<Taken> {
    if !p.valid() {
        return Ok(Taken::Refused(code::BAD_REQUEST));
    }
    let Some(total) = file_pieces(p.size) else {
        return Ok(Taken::Refused(code::BAD_REQUEST));
    };
    let other: Option<(Vec<u8>, i64)> = conn
        .query_row(
            "SELECT blob, size FROM mbx_file_in WHERE link_id = ?1 AND file_id = ?2 LIMIT 1",
            params![&link.0[..], &p.id[..]],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?;
    if let Some((blob, size)) = other
        && (blob != p.blob || u64_of(size) != p.size)
    {
        return Ok(Taken::Refused(code::BAD_REQUEST));
    }
    let have = conn
        .query_row(
            "SELECT 1 FROM mbx_file_in WHERE link_id = ?1 AND file_id = ?2 AND i = ?3",
            params![&link.0[..], &p.id[..], p.i],
            |_| Ok(()),
        )
        .optional()?
        .is_some();
    if !have {
        let used: i64 = conn.query_row(
            "SELECT coalesce(sum(length(data)), 0) FROM mbx_file_in WHERE link_id = ?1",
            params![&link.0[..]],
            |r| r.get(0),
        )?;
        if u64_of(used).saturating_add(p.data.len() as u64) > IN_LINK_MAX {
            return Ok(Taken::Refused(code::TOO_LARGE));
        }
        conn.execute(
            "INSERT INTO mbx_file_in(link_id, file_id, i, blob, size, data, created_ms)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
            params![
                &link.0[..],
                &p.id[..],
                p.i,
                &p.blob[..],
                i64_of(p.size),
                &p.data,
                i64_of(now)
            ],
        )?;
    }
    let done = in_count(conn, link, &p.id)?;
    Ok(Taken::Stored {
        new: !have,
        done,
        total,
    })
}

fn in_count(conn: &Connection, link: &LinkId, file_id: &[u8; 16]) -> Result<u32> {
    let n: i64 = conn.query_row(
        "SELECT count(*) FROM mbx_file_in WHERE link_id = ?1 AND file_id = ?2",
        params![&link.0[..], &file_id[..]],
        |r| r.get(0),
    )?;
    Ok(u32::try_from(n).unwrap_or(u32::MAX))
}

/// The pieces of a file here: (blob, size, pieces here, pieces in all).
type InState = ([u8; 32], u64, u32, u32);

/// The pieces of a file here ([`InState`]), `None` when there are none.
pub(crate) fn in_state(
    conn: &Connection,
    link: &LinkId,
    file_id: &[u8; 16],
) -> Result<Option<InState>> {
    let first: Option<(Vec<u8>, i64)> = conn
        .query_row(
            "SELECT blob, size FROM mbx_file_in WHERE link_id = ?1 AND file_id = ?2 LIMIT 1",
            params![&link.0[..], &file_id[..]],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?;
    let Some((blob, size)) = first else {
        return Ok(None);
    };
    let size = u64_of(size);
    let Some(total) = file_pieces(size) else {
        return Ok(None);
    };
    Ok(Some((
        arr(blob, "blob")?,
        size,
        in_count(conn, link, file_id)?,
        total,
    )))
}

/// Piece `i` of a file, if it is here.
pub(crate) fn in_piece(
    conn: &Connection,
    link: &LinkId,
    file_id: &[u8; 16],
    i: u32,
) -> Result<Option<Vec<u8>>> {
    Ok(conn
        .query_row(
            "SELECT data FROM mbx_file_in WHERE link_id = ?1 AND file_id = ?2 AND i = ?3",
            params![&link.0[..], &file_id[..], i],
            |r| r.get(0),
        )
        .optional()?)
}

/// The pieces of a file are not needed any more (joined, refused, downloaded over the link).
pub(crate) fn in_forget(conn: &Connection, link: &LinkId, file_id: &[u8; 16]) -> Result<()> {
    conn.execute(
        "DELETE FROM mbx_file_in WHERE link_id = ?1 AND file_id = ?2",
        params![&link.0[..], &file_id[..]],
    )?;
    Ok(())
}

/// Rows older than 30 days leave both tables.
pub(crate) fn expire(conn: &Connection, now: u64) -> Result<usize> {
    let before = i64_of(now.saturating_sub(KEEP_MS));
    let a = conn.execute(
        "DELETE FROM mbx_file_out WHERE created_ms < ?1",
        params![before],
    )?;
    let b = conn.execute(
        "DELETE FROM mbx_file_in WHERE created_ms < ?1",
        params![before],
    )?;
    Ok(a + b)
}

/// The pieces of a ciphertext, as the sender puts them.
#[cfg(test)]
fn split(file_id: [u8; 16], blob: [u8; 32], ct: &[u8]) -> Vec<FilePiece> {
    ct.chunks(FILE_PIECE)
        .enumerate()
        .map(|(i, d)| FilePiece {
            id: file_id,
            blob,
            size: ct.len() as u64,
            i: u32::try_from(i).unwrap_or(u32::MAX),
            data: d.to_vec(),
        })
        .collect()
}

// The sender's pass

/// One pass at a time per link: a second caller (the park's flush while the send's own pass runs) waits for it and
/// then finds what is left, so the park returns only when the pass is done or its own time is up.
static PASSES: LazyLock<StdMutex<HashMap<LinkId, Arc<tokio::sync::Mutex<()>>>>> =
    LazyLock::new(|| StdMutex::new(HashMap::new()));

fn pass_lock(link: &LinkId) -> Arc<tokio::sync::Mutex<()>> {
    PASSES
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .entry(*link)
        .or_default()
        .clone()
}

impl LinkShared {
    /// The contact gets files through its mailbox: this node writes to mailboxes and the contact takes copies there
    /// (the rule of D-181: its signed announcement is enough, a feature list from before its update does not block).
    pub(crate) fn mbx_takes_files(&self) -> bool {
        self.mbx.enabled() && self.peer_takes_mailbox() && !self.delivery_paused()
    }

    /// One piece into the contact's current mailbox, inside the link's ratchet. `false`: nowhere to write now, or no
    /// server took it (the pass stops and goes on later from this piece).
    async fn mbx_put_piece(self: &Arc<Self>, piece: FilePiece) -> Result<bool> {
        if !self.mbx_takes_files() {
            return Ok(false);
        }
        let pt = Zeroizing::new(antenna_proto::to_cbor(&MbxFile { file: piece })?);
        let Some(sealed) = self.mbx_seal_frame(pt).await? else {
            return Ok(false);
        };
        for _ in 0..RATE_TRIES {
            // No push: the offer brought the one wake of this file (MAILBOX §6.4)
            match self.mbx_put_sealed(&sealed, false).await? {
                Put::Done => return Ok(true),
                Put::Limited => tokio::time::sleep(RATE_WAIT).await,
                Put::Failed => break,
            }
        }
        Ok(false)
    }
}

impl Session {
    /// A file to or from this contact goes only through the mailbox (D-187): both sides take mailbox copies, the
    /// contact's node lists `mbx-file/1`, and the ciphertext fits. Then nothing is served or pulled over the link.
    pub(crate) fn mbx_file_only(&self, link: &LinkId, size: u64) -> bool {
        file_pieces(size).is_some()
            && self
                .rt(link)
                .is_ok_and(|rt| rt.shared.mbx_takes_files() && rt.shared.peer_supports_mbx_file())
    }

    /// A sent file named by `id` (a prefix of its ID or of its offer's message ID) has pieces on the server.
    pub(crate) fn mbx_file_sent(&self, id: &str) -> bool {
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        out_on_server(db.conn(), id).unwrap_or(false)
    }

    /// A file just sent goes into the contact's mailbox too, when the contact takes it there and it is not too large:
    /// recorded, and the pass started. What the sender shows of it (`putting`, no piece yet), or `None`.
    pub(crate) fn mbx_file_queue(
        &self,
        link: &LinkId,
        file_id: &[u8; 16],
        blob: &[u8; 32],
        size: u64,
        msg: &antenna_proto::MessageId,
    ) -> Option<FileMailbox> {
        let rt = self.rt(link).ok()?;
        if !rt.shared.mbx_takes_files() {
            return None;
        }
        let total = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            match out_add(db.conn(), link, file_id, blob, size, &msg.0, now_ms()) {
                Ok(t) => t?,
                Err(e) => {
                    tracing::warn!("files: mailbox record: {}", e.code);
                    return None;
                }
            }
        };
        if let Ok(f) = self.files() {
            let _ = f.jobs.send(super::Job::PutPieces { link: *link });
        }
        Some(FileMailbox {
            state: "putting".into(),
            done: 0,
            total,
        })
    }

    /// Where a sent file is in the mailbox, for replies about it.
    pub(crate) fn mbx_file_out_state(
        &self,
        link: &LinkId,
        file_id: &[u8; 16],
    ) -> Option<FileMailbox> {
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        let (done, total) = out_state(db.conn(), link, file_id).ok().flatten()?;
        Some(FileMailbox {
            state: if done >= total { "stored" } else { "putting" }.into(),
            done,
            total,
        })
    }

    /// Puts the pieces still missing of every file this link sends through the mailbox, in order; stops at the first
    /// that no server takes (the next pass goes on from there).
    pub(crate) async fn mbx_put_files(self: &Arc<Self>, link: LinkId) {
        let lock = pass_lock(&link);
        let _one = lock.lock().await;
        loop {
            if self.is_closed() {
                return;
            }
            let rows = {
                let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
                let _ = expire(db.conn(), now_ms());
                out_pending(db.conn(), &link)
            };
            let rows = match rows {
                Ok(r) => r,
                Err(e) => return tracing::warn!("files: mailbox rows: {}", e.code),
            };
            let Some(row) = rows.into_iter().next() else {
                return;
            };
            match self.mbx_put_file(&link, &row).await {
                Ok(true) => {}
                Ok(false) => return,
                Err(e) => {
                    return tracing::debug!(
                        "link {}: file into the mailbox: {}",
                        &link.to_hex()[..8],
                        e.code
                    );
                }
            }
        }
    }

    /// The missing pieces of one file. `true`: all of them are on the server now (or the file is gone and forgotten).
    async fn mbx_put_file(self: &Arc<Self>, link: &LinkId, row: &OutRow) -> Result<bool> {
        let f = self.files()?.clone();
        let shared = self.rt(link)?.shared.clone();
        let lr = self.row_of(link)?;
        let peer = iroh::PublicKey::from_bytes(&lr.peer_endpoint)
            .map_err(|_| Error::internal("bad peer endpoint in db"))?;
        let store: Arc<LinkStore> = f.store(link, peer).await?;
        let hash = iroh_blobs::Hash::from_bytes(row.blob);
        if !store
            .blobs
            .local(hash)
            .await
            .is_ok_and(|(n, c)| c && n == row.size)
        {
            // Withdrawn or collected: nothing left to put
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            out_forget(db.conn(), link, &row.file_id)?;
            return Ok(true);
        }
        let mut r = store.blobs.reader(hash);
        r.seek(SeekFrom::Start(u64::from(row.put) * FILE_PIECE as u64))
            .await
            .map_err(|e| Error::internal(format!("blob seek: {e}")))?;
        let mut last = Instant::now();
        for i in row.put..row.total {
            let len = file_piece_len(row.size, i).ok_or_else(|| Error::internal("piece length"))?;
            let mut data = vec![0u8; len];
            r.read_exact(&mut data)
                .await
                .map_err(|e| Error::internal(format!("blob read: {e}")))?;
            let piece = FilePiece {
                id: row.file_id,
                blob: row.blob,
                size: row.size,
                i,
                data,
            };
            if !shared.mbx_put_piece(piece).await? {
                return Ok(false);
            }
            {
                let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
                out_set_put(db.conn(), link, &row.file_id, i + 1)?;
            }
            let done = i + 1;
            if done == row.total || last.elapsed() >= PROGRESS_EVERY {
                last = Instant::now();
                self.emit_out_progress(&lr, row, done);
            }
        }
        // All on the server: a blob kept only for the mailbox can go (one also served over the link stays)
        if let Err(e) = store.blobs.release_kept(hash).await {
            tracing::debug!("files: release: {e}");
        }
        tracing::debug!(
            "link {}: a file's {} piece(s) in the contact's mailbox",
            &link.to_hex()[..8],
            row.total
        );
        Ok(true)
    }

    /// A `file` event for a sent file whose pieces went to the server: still `sent`, with how many are there.
    fn emit_out_progress(&self, lr: &crate::store::LinkRow, row: &OutRow, done: u32) {
        let msg = antenna_proto::MessageId(row.msg);
        let mut info = self.sent_file_info(lr, &msg, &hex(&row.file_id));
        info.mailbox = Some(FileMailbox {
            state: if done >= row.total {
                "stored"
            } else {
                "putting"
            }
            .into(),
            done,
            total: row.total,
        });
        self.emit_file(&lr.link_id, info);
    }

    /// The pieces of an offered file from this node's mailbox, joined into the link's store when they are all here.
    pub(crate) async fn mbx_file_join(
        self: &Arc<Self>,
        f: &Files,
        link: &LinkId,
        item: &antenna_files::quarantine::Item,
        store: &LinkStore,
    ) -> Joined {
        let file_id = item.manifest.file_id;
        let state = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            in_state(db.conn(), link, &file_id)
        };
        let (blob, size, done, total) = match state {
            Ok(Some(s)) => s,
            Ok(None) => return Joined::No,
            Err(e) => {
                tracing::warn!("files: mailbox pieces: {}", e.code);
                return Joined::No;
            }
        };
        if blob != item.manifest.blob || size != item.manifest.blob_size {
            // Pieces for another blob under this file's ID: the manifest decides, they go
            tracing::warn!(
                "link {}: file {}: mailbox pieces of another blob, dropped",
                &link.to_hex()[..8],
                &item.id[..8.min(item.id.len())]
            );
            self.mbx_file_forget(link, &file_id);
            return Joined::No;
        }
        if done < total {
            return Joined::Coming;
        }
        let (tx, rx) = tokio::sync::mpsc::channel::<std::io::Result<Vec<u8>>>(4);
        let (db, l) = (self.db.clone(), *link);
        let feed = tokio::task::spawn_blocking(move || {
            for i in 0..total {
                let p = {
                    let db = db.lock().unwrap_or_else(PoisonError::into_inner);
                    in_piece(db.conn(), &l, &file_id, i)
                };
                let item = match p {
                    Ok(Some(d)) => Ok(d),
                    Ok(None) => Err(std::io::Error::other("a piece is missing")),
                    Err(e) => Err(std::io::Error::other(e.message)),
                };
                let stop = item.is_err();
                if tx.blocking_send(item).is_err() || stop {
                    return;
                }
            }
        });
        let r = f.q.take_joined(&link.0, &item.id, &store.blobs, rx).await;
        let _ = feed.await;
        match r {
            Ok(()) => {
                tracing::info!(
                    "link {}: file {}: joined from {total} mailbox piece(s)",
                    &link.to_hex()[..8],
                    &item.id[..8.min(item.id.len())]
                );
                self.mbx_file_forget(link, &file_id);
                Joined::Yes
            }
            // Downloaded over the link in the meantime
            Err(e) if e.code == antenna_files::error::code::BAD_STATE => {
                self.mbx_file_forget(link, &file_id);
                Joined::Yes
            }
            Err(e) if e.code == antenna_files::error::code::CORRUPT => {
                self.mbx_file_forget(link, &file_id);
                Joined::Damaged
            }
            Err(e) => {
                tracing::warn!("link {}: file join: {e}", &link.to_hex()[..8]);
                Joined::No
            }
        }
    }

    /// How far an offered file is in this node's mailbox, when it comes only that way (`fetching`, maybe 0 pieces).
    pub(crate) fn mbx_file_in_progress(
        &self,
        link: &LinkId,
        file_id: &[u8; 16],
        size: u64,
    ) -> Option<FileMailbox> {
        if !self.mbx_file_only(link, size) {
            return None;
        }
        let total = file_pieces(size)?;
        let done = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            in_state(db.conn(), link, file_id)
                .ok()
                .flatten()
                .map_or(0, |s| s.2)
        };
        Some(FileMailbox {
            state: "fetching".into(),
            done: done.min(total),
            total,
        })
    }

    /// Drops the pieces of a file kept here.
    pub(crate) fn mbx_file_forget(&self, link: &LinkId, file_id: &[u8; 16]) {
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        if let Err(e) = in_forget(db.conn(), link, file_id) {
            tracing::warn!("files: mailbox pieces: {}", e.code);
        }
    }

    /// A piece of a file arrived in this node's mailbox (already stored): the offered file shows how many are here,
    /// and once all are, it is joined and checked.
    pub(crate) async fn on_mbx_piece(
        self: Arc<Self>,
        link: LinkId,
        file_id: [u8; 16],
        done: u32,
        total: u32,
    ) {
        let Ok(f) = self.files().cloned() else { return };
        let id = hex(&file_id);
        // No offer yet: the offer joins them when it comes
        let Ok(item) = f.q.get(&link.0, &id) else {
            return;
        };
        if item.state != antenna_files::quarantine::State::Offered {
            // Downloaded over the link already: the pieces are not needed
            self.mbx_file_forget(&link, &file_id);
            return;
        }
        if done < total {
            if done == 1 || done.is_multiple_of(8) {
                let Ok(row) = self.row_of(&link) else { return };
                let mut info = self.file_info(&item, &row.label);
                info.mailbox = Some(FileMailbox {
                    state: "fetching".into(),
                    done,
                    total,
                });
                self.emit_file(&link, info);
            }
            return;
        }
        // A download waiting for the contact gives way at once; otherwise this joins it
        f.arrived.notify_waiters();
        if f.downloading(&link, &id) {
            return;
        }
        self.download_and_check(link, id).await;
    }
}

/// What the pieces of an offered file gave.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Joined {
    /// None here.
    No,
    /// Some here, the rest on its way.
    Coming,
    /// Joined: the record is `downloaded`.
    Yes,
    /// Joined to something other than the manifest's blob: the file is damaged.
    Damaged,
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::store::Db;

    fn db() -> (tempfile::TempDir, Db) {
        let d = tempfile::tempdir().unwrap();
        let db = Db::open(&d.path().join("db"), &Zeroizing::new([1; 32])).unwrap();
        (d, db)
    }

    fn join(conn: &Connection, link: &LinkId, id: &[u8; 16]) -> Option<Vec<u8>> {
        let (_, _, done, total) = in_state(conn, link, id).unwrap()?;
        if done < total {
            return None;
        }
        let mut out = Vec::new();
        for i in 0..total {
            out.extend(in_piece(conn, link, id, i).unwrap()?);
        }
        Some(out)
    }

    /// The sender's pass stops at a piece no server took and goes on from it; the receiver keeps each piece once
    /// and joins exactly the ciphertext. Negative control (seen failing once): `out_set_put` with `put = ?3` instead of
    /// `max(put, ?3)` let a late, smaller count send the pass back over pieces already on the server.
    #[test]
    fn pieces_go_in_order_a_missing_one_is_put_again_and_the_join_is_the_ciphertext() {
        let (_d, db) = db();
        let c = db.conn();
        let link = LinkId([3; 32]);
        let id = [7u8; 16];
        let ct: Vec<u8> = (0..(FILE_PIECE * 3 + 1234))
            .map(|i| (i * 31 % 251) as u8)
            .collect();
        let blob = *blake3::hash(&ct).as_bytes();
        assert_eq!(
            out_add(c, &link, &id, &blob, ct.len() as u64, &[8; 32], 1).unwrap(),
            Some(4)
        );
        assert_eq!(
            out_add(c, &link, &id, &[0; 32], 0, &[8; 32], 1).unwrap(),
            None,
            "empty: not through the mailbox"
        );
        assert!(
            !out_on_server(c, "0707").unwrap(),
            "nothing on the server yet"
        );
        let pieces = split(id, blob, &ct);
        assert_eq!(pieces.len(), 4);
        assert!(pieces.iter().all(FilePiece::valid));

        // The first pass: pieces 0 and 1 reach the server, piece 2 does not (no server took it)
        for p in &pieces[..2] {
            assert!(matches!(
                take_piece(c, &link, p, 2).unwrap(),
                Taken::Stored { new: true, .. }
            ));
            out_set_put(c, &link, &id, p.i + 1).unwrap();
        }
        let left = out_pending(c, &link).unwrap();
        assert_eq!(left.len(), 1);
        assert_eq!((left[0].put, left[0].total), (2, 4));
        assert_eq!(join(c, &link, &id), None, "two of four: not joined");
        assert_eq!(
            in_state(c, &link, &id).unwrap().map(|s| (s.2, s.3)),
            Some((2, 4))
        );

        // A late count does not move it back; the next pass goes on from piece 2 and the receiver gets piece 1 twice
        out_set_put(c, &link, &id, 1).unwrap();
        assert_eq!(out_pending(c, &link).unwrap()[0].put, 2);
        assert_eq!(
            take_piece(c, &link, &pieces[1], 3).unwrap(),
            Taken::Stored {
                new: false,
                done: 2,
                total: 4
            }
        );
        for p in &pieces[left[0].put as usize..] {
            take_piece(c, &link, p, 3).unwrap();
            out_set_put(c, &link, &id, p.i + 1).unwrap();
        }
        assert!(out_pending(c, &link).unwrap().is_empty());
        assert_eq!(out_state(c, &link, &id).unwrap(), Some((4, 4)));
        assert!(out_on_server(c, "0707").unwrap() && out_on_server(c, "080808").unwrap());
        assert!(!out_on_server(c, "0909").unwrap());
        let joined = join(c, &link, &id).unwrap();
        assert_eq!(joined, ct);
        assert_eq!(*blake3::hash(&joined).as_bytes(), blob);

        // A piece that disagrees with the file's others, or whose length does not hold, is refused
        let mut other = pieces[0].clone();
        other.blob = [9; 32];
        assert_eq!(
            take_piece(c, &link, &other, 4).unwrap(),
            Taken::Refused(code::BAD_REQUEST)
        );
        let mut short = pieces[3].clone();
        short.data.pop();
        assert_eq!(
            take_piece(c, &LinkId([4; 32]), &short, 4).unwrap(),
            Taken::Refused(code::BAD_REQUEST)
        );

        // Joined: the pieces go; rows older than 30 days go too
        in_forget(c, &link, &id).unwrap();
        assert_eq!(in_state(c, &link, &id).unwrap(), None);
        assert_eq!(expire(c, 2 + KEEP_MS).unwrap(), 1, "the sender's row");
    }

    #[test]
    fn a_contact_keeps_at_most_two_large_files_of_pieces_here() {
        let (_d, db) = db();
        let c = db.conn();
        let link = LinkId([5; 32]);
        let size = antenna_proto::mailbox::FILE_MAX;
        let piece = |id: u8, i: u32| FilePiece {
            id: [id; 16],
            blob: [id; 32],
            size,
            i,
            data: vec![0; file_piece_len(size, i).unwrap()],
        };
        let total = file_pieces(size).unwrap();
        for id in [1, 2] {
            for i in 0..total {
                assert!(matches!(
                    take_piece(c, &link, &piece(id, i), 1).unwrap(),
                    Taken::Stored { .. }
                ));
            }
        }
        assert_eq!(
            take_piece(c, &link, &piece(3, 0), 1).unwrap(),
            Taken::Refused(code::TOO_LARGE)
        );
        // Another contact is not affected
        assert!(matches!(
            take_piece(c, &LinkId([6; 32]), &piece(3, 0), 1).unwrap(),
            Taken::Stored { new: true, .. }
        ));
    }
}
