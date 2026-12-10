// SPDX-License-Identifier: AGPL-3.0-only
//! Playing a contact's video before all of it has arrived, without changing its bytes (FAMILY §4, `docs/PROTOCOL.md`
//! §27.2, `docs/CONTROL.md` §14 "Media", D-166; experimental).
//!
//! - **The sender** walks a video's top-level boxes while it prepares the file (`antenna_files::outgoing`), and right
//!   after the offer tells a contact whose node has `media-range/0` where they are ([`describe_layout`], a signed
//!   `control` / `media_boxes` message from its link-root). Its link store serves ranges of the offered blob to that
//!   contact only (`antenna_files::blobs`, D-F-10).
//! - **The receiver** keeps the newest layout per file in memory ([`apply_boxes`]): a hint only. `file_play` fetches the
//!   chunks of `ftyp` and `moov` first, finds the real top-level boxes itself from verified chunks, and checks the
//!   movie box with `mp4parse` (D-159) before anything goes out (`antenna_files::early`). `file_range` then gives
//!   verified, decrypted ranges in the order the player asks, fetching what is not here yet. Only from a contact at
//!   trust level 3 and above (the lower of the level at the offer and now, as for files), only while the file is in
//!   quarantine: a saved file plays from where it was saved.
//! - The whole download runs on as before; when the last chunk arrives the whole-file check runs (the manifest's
//!   BLAKE3, then the sandboxed check), and what is saved is the sent file. A player still open then reads the saved
//!   original; a file the check refuses, or the owner rejects, stops playing.

use std::collections::VecDeque;
use std::sync::{Arc, Mutex as StdMutex, PoisonError};
use std::time::Duration;

use antenna_files::early::{EarlyFile, Index};
use antenna_files::media::TopBox;
use antenna_files::quarantine::{Item, State};
use antenna_files::report::Verdict;
use antenna_proto::{
    Body, LinkId, MessageType,
    control::{FILE_RANGE_MAX, FilePlayReply, code},
    media::{MAX_BOXES, MediaBox, MediaBoxes},
};
use data_encoding::HEXLOWER;
use iroh::endpoint::Connection;

use crate::error::{Error, Result};
use crate::files::LinkStore;
use crate::node::{LinkShared, Session};

/// The lowest trust level whose videos play before they have arrived (D-159, D-165: nothing from levels 1–2 is
/// decoded automatically).
pub(crate) const PLAY_MIN_TRUST: u8 = 3;
/// Layouts kept in memory, all links together (the oldest go first). A hint: losing one costs a few ranges.
const MAX_HINTS: usize = 1024;
/// Videos open for early play at once (the least recently used goes first).
const MAX_PLAYS: usize = 4;
/// How long finding and checking the index may take.
const INDEX_TIMEOUT: Duration = Duration::from_secs(120);
/// How long one range may take to arrive.
const RANGE_TIMEOUT: Duration = Duration::from_secs(60);

/// A contact's layout of one file: (link, file id, boxes).
type Hint = (LinkId, [u8; 16], Vec<TopBox>);

/// The contacts' layouts, the newest last.
static HINTS: StdMutex<VecDeque<Hint>> = StdMutex::new(VecDeque::new());

/// The videos open for early play, the most recently used last.
static PLAYS: StdMutex<Vec<Arc<Play>>> = StdMutex::new(Vec::new());

struct Play {
    link: LinkId,
    id: String,
    early: EarlyFile,
    store: Arc<LinkStore>,
    conn: tokio::sync::Mutex<Option<Connection>>,
}

/// A contact's layout (live or resent, already validated, from its link-root): kept for the file, newest last.
pub(crate) fn apply_boxes(link: &LinkId, b: &MediaBoxes) {
    let boxes: Vec<TopBox> = b
        .boxes
        .iter()
        .filter_map(|m| {
            let name: [u8; 4] = m.kind.as_bytes().try_into().ok()?;
            Some(TopBox {
                name,
                offset: m.offset,
                size: m.size,
                header: 8,
            })
        })
        .collect();
    let mut h = HINTS.lock().unwrap_or_else(PoisonError::into_inner);
    h.retain(|(l, f, _)| !(l == link && *f == b.file_id));
    if h.len() >= MAX_HINTS {
        h.pop_front();
    }
    h.push_back((*link, b.file_id, boxes));
}

fn hint_of(link: &LinkId, file_id: &str) -> Vec<TopBox> {
    let Ok(id) = HEXLOWER.decode(file_id.as_bytes()) else {
        return vec![];
    };
    HINTS
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .iter()
        .rev()
        .find(|(l, f, _)| l == link && f[..] == id[..])
        .map(|(_, _, b)| b.clone())
        .unwrap_or_default()
}

/// Forget a revoked link's layouts and open plays.
pub(crate) fn forget_link(link: &LinkId) {
    HINTS
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .retain(|(l, _, _)| l != link);
    PLAYS
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .retain(|p| p.link != *link);
}

/// The sender's side: right after the offer of a video, tell the contact where its `ftyp`, `mdat` and `moov` are, when
/// its node has `media-range/0` (a node without it refuses the unknown body). Nothing when the features are not known
/// yet: the receiver finds the boxes itself, at the cost of a few ranges.
pub(crate) fn describe_layout(shared: &Arc<LinkShared>, file_id: &[u8; 16], boxes: &[TopBox]) {
    let boxes: Vec<MediaBox> = boxes
        .iter()
        .filter(|b| matches!(&b.name, b"ftyp" | b"mdat" | b"moov"))
        .filter_map(|b| {
            Some(MediaBox {
                kind: std::str::from_utf8(&b.name).ok()?.to_string(),
                offset: b.offset,
                size: b.size,
            })
        })
        .take(MAX_BOXES)
        .collect();
    let body = MediaBoxes {
        file_id: *file_id,
        boxes,
    };
    if !body.valid() || !shared.peer_supports_media_range() || shared.send_block().is_some() {
        return;
    }
    let sh = shared.clone();
    tokio::task::spawn_blocking(move || {
        if let Err(e) = sh.append(MessageType::Control, Body::MediaBoxes(body)) {
            tracing::warn!("link {}: a video's layout was not sent: {e}", sh.short());
        }
        sh.kick.notify_one();
    });
}

/// The history line of a layout: types and numbers only.
pub(crate) fn display(b: &MediaBoxes) -> String {
    let names: Vec<&str> = b.boxes.iter().map(|m| m.kind.as_str()).collect();
    format!("media boxes: {}", names.join(", "))
}

/// The record may play early: the level floor, and a check that already ran found nothing against it.
fn gate(item: &Item, trust: u8) -> Result<()> {
    if trust.min(item.level_at_offer) < PLAY_MIN_TRUST {
        return Err(Error::new(
            code::FORBIDDEN,
            "a video plays before it has arrived only from contacts at trust level 3 and above",
        ));
    }
    if item.state == State::Checked
        && !item.report.as_ref().is_some_and(|r| {
            r.verdict == Verdict::Clean
                && !r
                    .findings
                    .iter()
                    .any(|f| matches!(f.code.as_str(), "malformed_media" | "media_unverified"))
        })
    {
        return Err(Error::new(
            code::NOT_PLAYABLE,
            "the file check did not pass this video",
        ));
    }
    Ok(())
}

fn find_play(link: &LinkId, id: &str) -> Option<Arc<Play>> {
    let mut plays = PLAYS.lock().unwrap_or_else(PoisonError::into_inner);
    let i = plays.iter().position(|p| p.link == *link && p.id == id)?;
    let p = plays.remove(i);
    plays.push(p.clone());
    Some(p)
}

fn drop_play(link: &LinkId, id: &str) {
    PLAYS
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .retain(|p| !(p.link == *link && p.id == id));
}

fn mime(i: &Index) -> &'static str {
    i.kind.mime()
}

impl Session {
    /// A connection to the contact's link store for a play: the one it has, or a new one.
    async fn play_conn(&self, p: &Play, fresh: bool) -> Result<Connection> {
        let mut c = p.conn.lock().await;
        if !fresh
            && let Some(conn) = c.as_ref()
            && conn.close_reason().is_none()
        {
            return Ok(conn.clone());
        }
        let conn = self.rt(&p.link)?.shared.blob_conn().await?;
        *c = Some(conn.clone());
        Ok(conn)
    }

    /// `file_play`: fetch and check a contact's video's index, so it can play before all of it has arrived.
    pub async fn owner_file_play(&self, id: &str) -> Result<FilePlayReply> {
        let (item, row) = self.find_file(id, None)?;
        gate(&item, row.trust)?;
        // A file that waits for the owner's tap fetches nothing before it (D-174): `file_fetch` first
        if self.file_waits(&row.link_id, &item.id, &item.state) {
            return Err(Error::new(
                antenna_files::error::code::BAD_STATE,
                "this file waits for the owner's tap: download it first",
            ));
        }
        let f = self.files()?.clone();
        let (item, early) = f.q.early(&row.link_id.0, &item.id)?;
        let peer = iroh::PublicKey::from_bytes(&row.peer_endpoint)
            .map_err(|_| Error::internal("bad peer endpoint in db"))?;
        let store = f.store(&row.link_id, peer).await?;
        drop_play(&row.link_id, &item.id);
        let play = Arc::new(Play {
            link: row.link_id,
            id: item.id.clone(),
            early,
            store,
            conn: tokio::sync::Mutex::new(None),
        });
        let hint = hint_of(&row.link_id, &item.id);
        let index = async {
            // A file that arrived whole needs no connection: what is here is read
            let conn = match self.play_conn(&play, false).await {
                Ok(c) => Some(c),
                Err(e) => {
                    tracing::debug!("file_play without a connection: {e}");
                    None
                }
            };
            play.early
                .index(&play.store.blobs, conn.as_ref(), &hint)
                .await
                .map_err(Error::from)
        };
        let index = match tokio::time::timeout(INDEX_TIMEOUT, Box::pin(index)).await {
            Ok(r) => r?,
            Err(_) => {
                return Err(Error::new(
                    code::TIMEOUT,
                    "the video's index did not arrive in time",
                ));
            }
        };
        tracing::info!(
            "link {}: file {}: plays before it has arrived ({} boxes, {} hops)",
            &row.link_id.to_hex()[..8],
            &item.id[..8],
            index.boxes.len(),
            index.hops
        );
        {
            let mut plays = PLAYS.lock().unwrap_or_else(PoisonError::into_inner);
            plays.push(play.clone());
            while plays.len() > MAX_PLAYS {
                plays.remove(0);
            }
        }
        Ok(FilePlayReply {
            id: item.id,
            size: play.early.len(),
            mime: mime(&index).into(),
        })
    }

    /// `file_range`: verified, decrypted bytes of a video `file_play` opened, fetched first when they are not here.
    pub async fn owner_file_range(&self, id: &str, offset: u64, len: u64) -> Result<Vec<u8>> {
        let (item, row) = self.find_file(id, None)?;
        let Some(play) = find_play(&row.link_id, &item.id) else {
            return Err(Error::new(
                code::NOT_FOUND,
                "this video is not open for playing: file_play first",
            ));
        };
        // The rules hold for every range: a level lowered, a check that refused it, a rejection stop the play
        if let Err(e) = gate(&item, row.trust) {
            drop_play(&row.link_id, &item.id);
            return Err(e);
        }
        let end = offset
            .saturating_add(len.min(FILE_RANGE_MAX))
            .min(play.early.len());
        if offset >= end {
            return Ok(Vec::new());
        }
        if matches!(item.state, State::Accepted { .. }) {
            // Saved after the whole-file check: the rest plays from the saved original
            return self.saved_range(&item, offset..end).await;
        }
        let blobs = &play.store.blobs;
        if let Some(b) = Box::pin(play.early.read(blobs, offset..end)).await? {
            return Ok(b);
        }
        let mut last = None;
        for fresh in [false, true] {
            let conn = Box::pin(self.play_conn(&play, fresh)).await?;
            let want = offset..end;
            let fetch = Box::pin(play.early.fetch(blobs, &conn, std::slice::from_ref(&want)));
            match tokio::time::timeout(RANGE_TIMEOUT, fetch).await {
                Ok(Ok(_)) => {
                    if let Some(b) = play.early.read(blobs, offset..end).await? {
                        return Ok(b);
                    }
                }
                Ok(Err(e)) => last = Some(Error::from(e)),
                Err(_) => {
                    last = Some(Error::new(
                        code::TIMEOUT,
                        "the range did not arrive in time",
                    ))
                }
            }
        }
        // The whole download may have finished and the file been saved meanwhile
        if let Ok((it, _)) = self.find_file(&item.id, Some(&[row.link_id]))
            && matches!(it.state, State::Accepted { .. })
        {
            return self.saved_range(&it, offset..end).await;
        }
        Err(last.unwrap_or_else(|| Error::new(code::NETWORK, "the range did not arrive")))
    }

    /// A range of the saved original (accepted after the whole-file check).
    async fn saved_range(&self, item: &Item, r: std::ops::Range<u64>) -> Result<Vec<u8>> {
        let Some(path) = self.files()?.saved_path(item) else {
            return Err(Error::new(code::NOT_FOUND, "the saved file is gone"));
        };
        tokio::task::spawn_blocking(move || -> Result<Vec<u8>> {
            use std::io::{Read, Seek, SeekFrom};
            let mut f = std::fs::File::open(&path)?;
            f.seek(SeekFrom::Start(r.start))?;
            let mut out = Vec::with_capacity((r.end - r.start) as usize);
            f.take(r.end - r.start).read_to_end(&mut out)?;
            Ok(out)
        })
        .await
        .map_err(|_| Error::internal("read task"))?
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn boxes(id: u8) -> MediaBoxes {
        MediaBoxes {
            file_id: [id; 16],
            boxes: vec![
                MediaBox {
                    kind: "ftyp".into(),
                    offset: 0,
                    size: 20,
                },
                MediaBox {
                    kind: "moov".into(),
                    offset: 100,
                    size: 50,
                },
            ],
        }
    }

    #[test]
    fn a_layout_is_kept_per_file_newest_wins_and_a_revoked_link_forgets_it() {
        let l = LinkId([0xA1; 32]);
        let other = LinkId([0xA2; 32]);
        apply_boxes(&l, &boxes(1));
        let mut newer = boxes(1);
        newer.boxes[1].offset = 200;
        apply_boxes(&l, &newer);
        let id = HEXLOWER.encode(&[1; 16]);
        let h = hint_of(&l, &id);
        assert_eq!(h.len(), 2);
        assert_eq!((&h[1].name, h[1].offset), (b"moov", 200));
        assert!(hint_of(&other, &id).is_empty(), "per link");
        assert!(hint_of(&l, "zz").is_empty());
        forget_link(&l);
        assert!(hint_of(&l, &id).is_empty());
    }

    #[test]
    fn the_history_line_names_types_only() {
        assert_eq!(display(&boxes(1)), "media boxes: ftyp, moov");
    }
}
