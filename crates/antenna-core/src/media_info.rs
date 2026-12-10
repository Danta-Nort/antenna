// SPDX-License-Identifier: AGPL-3.0-only
//! What a photo or video looks like before it arrives (`docs/PROTOCOL.md` §27, `docs/CONTROL.md` §14 "Media",
//! D-165): the sending window describes a camera photo or video it just sent (`file_media`: the shown size, a video's
//! length, a poster frame it made with the OS), and the node tells the contact with a signed `control` / `media`
//! message from its link-root, only when the contact's node has `media/0`. The receiving node keeps the newest
//! description per offered file, shows its size and length in the file's record, and gives the window the poster only
//! as the JPEG its own check rebuilt from it (`file_poster`), only for a contact at trust level 3 or above: nothing from
//! levels 1–2 is decoded automatically (D-159). The poster is the contact's word, never the file: the window replaces it
//! with the original once that is saved and checked. A voice message is described by its length and waveform (§27.3,
//! `media-voice/0`), loudness numbers the window draws as bars before the sound arrives, and, to a node with
//! `media-text/0`, by the words the sender's device recognised while it was recorded (§27.5, D-223): message content,
//! which passes the secret scanner before it goes and is shown on the other side as plain text.

use std::collections::VecDeque;
use std::sync::{Arc, Mutex as StdMutex, PoisonError};

use antenna_files::{detect::Kind, report::CheckReport};
use antenna_proto::{
    Body, LinkId, MessageType,
    closeness::Closeness,
    control::{FileMedia, FileTranscript, TranscriptFate, code},
    media::{MediaBody, MediaPoster, MediaTranscript},
};
use data_encoding::HEXLOWER;
use rusqlite::{Connection, OptionalExtension, params};

use crate::error::{Error, Result};
use crate::node::{LinkShared, Session};

/// The most descriptions kept per link (the oldest go first): a contact cannot fill the database with them.
const MAX_PER_LINK: i64 = 10_000;

/// The lowest trust level whose posters are checked and shown (D-159: nothing from levels 1–2 is decoded automatically),
/// apart from a person the owner keeps Normal, Close or Family ([`shows_posters`]).
pub(crate) const POSTER_MIN_TRUST: u8 = 3;

/// A contact whose posters are checked and shown: level 3 and above, or a person at level 2 the owner keeps close
/// enough, whose photos arrive by themselves (D-165, as built 2026-12-01). A poster is only ever the link-root's.
pub(crate) fn shows_posters(trust: u8, closeness: Closeness) -> bool {
    trust >= POSTER_MIN_TRUST || crate::files::person_media::from_person(trust, closeness)
}

/// Descriptions waiting for a link whose contact's features are not known yet (no connection since this node started or
/// since pairing): sent when the features exchange says the contact's node has `media/0`, dropped when it does not.
/// Memory only and bounded: a description is a nicety, the file goes regardless.
static PENDING: StdMutex<Vec<(LinkId, MediaBody)>> = StdMutex::new(Vec::new());
/// The most descriptions waiting, all links together (the oldest go first).
const MAX_PENDING: usize = 256;

/// The contact's features were just learned: its waiting descriptions go out (off the async threads), or are dropped
/// when its node does not take them.
pub(crate) fn flush_pending(shared: &Arc<LinkShared>) {
    if !shared.peer_features_known() {
        return;
    }
    let mine: Vec<MediaBody> = {
        let mut p = PENDING.lock().unwrap_or_else(PoisonError::into_inner);
        let (mine, rest): (Vec<_>, Vec<_>) = p.drain(..).partition(|(l, _)| *l == shared.link_id);
        *p = rest;
        mine.into_iter().map(|(_, b)| b).collect()
    };
    if mine.is_empty() || !shared.peer_supports_media() {
        return;
    }
    // A voice message's description goes only to a node that reads its waveform (`media-voice/0`), and its transcript
    // only to one that reads that too (`media-text/0`): to any other the description goes without it
    let voice = shared.peer_supports_media_voice();
    let text = shared.peer_supports_media_text();
    let mine: Vec<MediaBody> = mine
        .into_iter()
        .filter(|b| voice || b.waveform.is_none())
        .map(|b| for_peer(b, text).0)
        .collect();
    if mine.is_empty() {
        return;
    }
    let sh = shared.clone();
    tokio::task::spawn_blocking(move || {
        for body in mine {
            if let Err(e) = sh.append(MessageType::Control, Body::Media(body)) {
                tracing::warn!("link {}: a description was not sent: {e}", sh.short());
            }
        }
        sh.kick.notify_one();
    });
}

/// The description as a contact's node takes it: without the transcript where it does not read one (`text`: it has
/// `media-text/0`). Returns whether a transcript was dropped.
fn for_peer(mut body: MediaBody, text: bool) -> (MediaBody, bool) {
    let dropped = !text && body.transcript.take().is_some();
    (body, dropped)
}

/// Files this node offered lately (their ID in hex) and the link each went on: `file_media` describes a sent file by
/// its ID whatever became of the offer since (D-218). The offer's own record ([`crate::files::Files::offers`]) is not
/// enough: a file that goes only through the contact's mailbox has none (D-187), and the record is gone once the
/// contact answered, which a contact that saves at once does before the window's description comes. Memory only and
/// bounded: the window describes a file right after it sent it.
static SENT: StdMutex<VecDeque<(String, LinkId)>> = StdMutex::new(VecDeque::new());
/// The most files [`SENT`] keeps, all links together (the oldest go first).
const MAX_SENT: usize = 1024;

/// A file was just offered on `link`: [`Session::owner_file_media`] finds it by its ID from now on.
pub(crate) fn remember_sent(link: &LinkId, file_id: &[u8; 16]) {
    let id = HEXLOWER.encode(file_id);
    let mut s = SENT.lock().unwrap_or_else(PoisonError::into_inner);
    s.retain(|(x, _)| *x != id);
    if s.len() >= MAX_SENT {
        s.pop_front();
    }
    s.push_back((id, *link));
}

/// The link a file this node offered lately went on ([`remember_sent`]).
fn sent_on(file_id: &str) -> Option<LinkId> {
    let s = SENT.lock().unwrap_or_else(PoisonError::into_inner);
    s.iter().rev().find(|(x, _)| x == file_id).map(|(_, l)| *l)
}

/// Checks run one at a time, like the profile pictures' (a poster is checked once, however many windows ask).
static CHECKS: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

/// A contact's description (live or resent, already validated): kept if it is newer than the one kept for the file.
/// Returns whether anything changed.
pub(crate) fn apply_peer(
    conn: &Connection,
    link: &LinkId,
    body: &MediaBody,
    n: u64,
    now_ms: u64,
) -> Result<bool> {
    let prev: Option<i64> = conn
        .query_row(
            "SELECT n FROM peer_media WHERE link_id = ?1 AND file_id = ?2",
            params![&link.0[..], &body.file_id[..]],
            |r| r.get(0),
        )
        .optional()?;
    if prev.is_some_and(|p| p >= n as i64) {
        return Ok(false);
    }
    let poster = body.poster.as_ref().map(|p| p.jpeg.clone());
    // The newest description wins whole: a later one without a transcript (sent without text) clears it
    let (text, lang) = match &body.transcript {
        Some(t) => (Some(t.text.as_str()), Some(t.lang.as_str())),
        None => (None, None),
    };
    conn.execute(
        "INSERT INTO peer_media(link_id, file_id, n, width, height, duration_ms, poster, shown, state, updated_ms,
           waveform, transcript, transcript_lang)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, NULL, ?8, ?9, ?10, ?11, ?12)
         ON CONFLICT(link_id, file_id) DO UPDATE SET n = excluded.n, width = excluded.width, height = excluded.height,
           duration_ms = excluded.duration_ms, poster = excluded.poster, shown = NULL, state = excluded.state,
           updated_ms = excluded.updated_ms, waveform = excluded.waveform, transcript = excluded.transcript,
           transcript_lang = excluded.transcript_lang",
        params![
            &link.0[..],
            &body.file_id[..],
            n as i64,
            body.width,
            body.height,
            body.duration_ms.map(|d| d as i64),
            poster,
            poster.as_ref().map(|_| "unchecked"),
            now_ms as i64,
            body.waveform,
            text,
            lang
        ],
    )?;
    conn.execute(
        "DELETE FROM peer_media WHERE link_id = ?1 AND rowid NOT IN
           (SELECT rowid FROM peer_media WHERE link_id = ?1 ORDER BY n DESC LIMIT ?2)",
        params![&link.0[..], MAX_PER_LINK],
    )?;
    Ok(true)
}

/// Forget the descriptions of a revoked link (a contact's poster is personal data).
pub(crate) fn forget_link(conn: &Connection, link: &LinkId) -> Result<()> {
    conn.execute(
        "DELETE FROM peer_media WHERE link_id = ?1",
        params![&link.0[..]],
    )?;
    Ok(())
}

/// What the contact said file `file_id` (hex) looks like, for its record; `poster` only where `file_poster` may return
/// one: a poster that was not refused, from a contact whose posters are shown ([`shows_posters`]), on a node that can
/// check it.
pub(crate) fn media_of(
    conn: &Connection,
    link: &LinkId,
    file_id: &str,
    trust: u8,
    closeness: Closeness,
    can_check: bool,
) -> Option<FileMedia> {
    let id = HEXLOWER.decode(file_id.as_bytes()).ok()?;
    conn.query_row(
        "SELECT width, height, duration_ms, state, waveform, transcript, transcript_lang FROM peer_media
         WHERE link_id = ?1 AND file_id = ?2",
        params![&link.0[..], id],
        |r| {
            let state: Option<String> = r.get(3)?;
            Ok(FileMedia {
                width: r.get(0)?,
                height: r.get(1)?,
                duration_ms: r.get::<_, Option<i64>>(2)?.map(|d| d as u64),
                poster: can_check
                    && shows_posters(trust, closeness)
                    && matches!(state.as_deref(), Some("unchecked" | "ok")),
                // Numbers the window draws as bars, at any level: nothing of them is decoded
                waveform: r.get(4)?,
                // The contact's words, shown as plain text wherever its file is (D-223)
                transcript: match (r.get::<_, Option<String>>(5)?, r.get::<_, Option<String>>(6)?) {
                    (Some(text), Some(lang)) => Some(FileTranscript { text, lang }),
                    _ => None,
                },
            })
        },
    )
    .optional()
    .ok()
    .flatten()
}

/// The length this node's own check read from a received file's container (D-218), where the contact said none: a voice
/// message nobody described (an older node, a file shared without a description, a forward, a group's or an own
/// device's file) gets the record a voice description has, its length without a waveform; a described video without
/// a length gets its length. Numbers only, from the sandboxed check's report, never the contact's word.
pub(crate) fn with_own_length(media: &mut Option<FileMedia>, report: Option<&CheckReport>) {
    let Some(r) = report else {
        return;
    };
    let Some(ms) = r.duration_ms else {
        return;
    };
    match media {
        Some(m) if m.duration_ms.is_none() => m.duration_ms = Some(ms),
        Some(_) => {}
        None if r.kind == Kind::M4a => {
            *media = Some(FileMedia {
                width: 0,
                height: 0,
                duration_ms: Some(ms),
                poster: false,
                waveform: None,
                transcript: None,
            })
        }
        None => {}
    }
}

/// The history line of a media message: sizes and numbers only.
pub(crate) fn display(m: &MediaBody) -> String {
    if m.waveform.is_some() {
        // The words never: only that there were some
        let text = if m.transcript.is_some() {
            ", transcript"
        } else {
            ""
        };
        return format!("media: voice, {} ms{text}", m.duration_ms.unwrap_or(0));
    }
    let mut s = format!("media: {}×{}", m.width, m.height);
    if let Some(d) = m.duration_ms {
        s.push_str(&format!(", {d} ms"));
    }
    if m.poster.is_some() {
        s.push_str(", poster");
    }
    s
}

/// The description after the secret scanner (AGENTS "Security rules", PROTOCOL §27.5): a transcript in which it finds
/// a key, a token, a password or a seed phrase is dropped, the rest goes. The finding's kind goes to the log, never the
/// words.
fn scanned(mut body: MediaBody) -> (MediaBody, Option<TranscriptFate>) {
    let Some(t) = &body.transcript else {
        return (body, None);
    };
    let found = antenna_files::secrets::scan_secrets(&t.text);
    if found.is_empty() {
        return (body, Some(TranscriptFate::Sent));
    }
    tracing::info!(
        "a voice message's transcript was not sent: the scanner found {}",
        found.join(", ")
    );
    body.transcript = None;
    (body, Some(TranscriptFate::Secret))
}

/// A stored poster: the contact's bytes, the rebuilt JPEG, the check's state.
struct PosterRow {
    poster: Option<Vec<u8>>,
    shown: Option<Vec<u8>>,
    state: Option<String>,
}

/// What the window asks to send (`file_media`).
#[derive(Debug, Clone)]
pub struct Describe {
    /// The sent file's ID: all 32 hex.
    pub id: String,
    /// Width as shown.
    pub width: u32,
    /// Height as shown.
    pub height: u32,
    /// A video's length, ms.
    pub duration_ms: Option<u64>,
    /// The poster JPEG.
    pub poster: Option<Vec<u8>>,
    /// A voice message's waveform (its width and height are 0).
    pub waveform: Option<Vec<u8>>,
    /// A voice message's transcript (D-223).
    pub transcript: Option<MediaTranscript>,
}

/// `file_media`'s outcome: whether the description went (or waits), and what became of its transcript.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Described {
    /// Sent, or waiting for the contact's features.
    pub sent: bool,
    /// The transcript's fate, when the description had one.
    pub transcript: Option<TranscriptFate>,
}

impl Session {
    /// `file_media`: describe a file this node sent and still offers. `sent`: sent, or waiting for the contact's
    /// features (the first connection after a start or a pairing); not sent: the contact's node does not take
    /// descriptions (no `media/0`), or the link is not running. A transcript the secret scanner finds anything in is
    /// dropped before anything goes (AGENTS "Security rules": everything that goes to a contact passes it), and one a
    /// contact's node does not read is left out; the voice message's description goes either way.
    pub async fn owner_file_media(&self, d: Describe) -> Result<Described> {
        let id = d.id.trim().to_ascii_lowercase();
        let file_id: [u8; 16] = HEXLOWER
            .decode(id.as_bytes())
            .ok()
            .and_then(|v| v.try_into().ok())
            .ok_or_else(|| Error::bad_request("file id: the sent file's 32 hex characters"))?;
        let body = MediaBody {
            file_id,
            width: d.width,
            height: d.height,
            duration_ms: d.duration_ms,
            poster: d.poster.map(|jpeg| MediaPoster { jpeg }),
            waveform: d.waveform,
            transcript: d.transcript,
        };
        if !body.valid() {
            return Err(Error::bad_request(format!(
                "media: width and height 1…{}, a length up to a day, a JPEG poster of at most {} bytes; a voice \
                 message: width and height 0, its length, 1…{} waveform samples, no poster, and a transcript of \
                 1…{} bytes without control characters, with a language tag",
                antenna_proto::media::MAX_SIDE,
                antenna_proto::media::MAX_POSTER,
                antenna_proto::media::MAX_WAVEFORM,
                antenna_proto::media::MAX_TRANSCRIPT
            )));
        }
        let (body, fate) = scanned(body);
        let f = self.files()?.clone();
        // A file sent lately, whatever the contact did with it since; else one this node keeps a record of (D-222);
        // else one whose offer is still served
        let recorded = || {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            crate::sent_files::link_of(db.conn(), &file_id)
        };
        let link = match sent_on(&id).or_else(recorded) {
            Some(l) => Some(l),
            None => {
                let rows = self
                    .db
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .links()?;
                rows.into_iter()
                    .map(|row| row.link_id)
                    .find(|l| f.offers(l, &id))
            }
        };
        let Some(link) = link else {
            return Err(Error::new(
                code::NOT_FOUND,
                "no file this node sent lately has this id",
            ));
        };
        // The record keeps the window's own description, whatever the contact's node takes (D-222)
        let kept = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            crate::sent_files::describe(db.conn(), &link, &body)
        };
        match kept {
            Ok(true) => self.sent_file_event(&link, &file_id),
            Ok(false) => {}
            Err(e) => tracing::warn!("files: sent file record: {e}"),
        }
        let not_sent = Described {
            sent: false,
            transcript: fate,
        };
        let Ok(rt) = self.rt(&link) else {
            return Ok(not_sent);
        };
        if !rt.shared.peer_features_known() {
            let mut p = PENDING.lock().unwrap_or_else(PoisonError::into_inner);
            if p.len() >= MAX_PENDING {
                p.remove(0);
            }
            p.push((link, body));
            return Ok(Described {
                sent: true,
                transcript: fate,
            });
        }
        if !rt.shared.peer_supports_media() || rt.shared.send_block().is_some() {
            return Ok(not_sent);
        }
        if body.waveform.is_some() && !rt.shared.peer_supports_media_voice() {
            return Ok(not_sent);
        }
        let (body, dropped) = for_peer(body, rt.shared.peer_supports_media_text());
        rt.shared.append(MessageType::Control, Body::Media(body))?;
        rt.shared.kick.notify_one();
        Ok(Described {
            sent: true,
            transcript: if dropped {
                Some(TranscriptFate::NotTaken)
            } else {
                fate
            },
        })
    }

    /// A contact's poster for a file as stored: as received, as rebuilt, and its check's state.
    fn poster_row(&self, link: &LinkId, file_id: &[u8]) -> Result<Option<PosterRow>> {
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        Ok(db
            .conn()
            .query_row(
                "SELECT poster, shown, state FROM peer_media WHERE link_id = ?1 AND file_id = ?2",
                params![&link.0[..], file_id],
                |r| {
                    Ok(PosterRow {
                        poster: r.get(0)?,
                        shown: r.get(1)?,
                        state: r.get(2)?,
                    })
                },
            )
            .optional()?)
    }

    /// `file_poster`: the poster of a received file, as the JPEG this node's check rebuilt from the contact's; checked
    /// on the first ask. Only from a contact whose posters are shown ([`shows_posters`]); `not_found` when there is none
    /// to show.
    pub async fn file_poster(&self, id: &str) -> Result<Vec<u8>> {
        let (item, row) = self.find_file(id, None)?;
        let none = || Error::new(code::NOT_FOUND, "no poster to show for this file");
        if !shows_posters(row.trust, row.closeness) {
            return Err(none());
        }
        let file_id = HEXLOWER.decode(item.id.as_bytes()).map_err(|_| none())?;
        let _one = CHECKS.lock().await;
        let Some(PosterRow {
            poster,
            shown,
            state,
        }) = self.poster_row(&row.link_id, &file_id)?
        else {
            return Err(none());
        };
        match (state.as_deref(), shown, poster) {
            (Some("ok"), Some(jpeg), _) => Ok(jpeg),
            (Some("unchecked"), _, Some(poster)) => {
                let files = self.files()?.clone();
                let r = antenna_files::picture::rebuild(
                    files.checker_for(row.trust, true),
                    &poster,
                    "poster.jpg",
                    &["image/jpeg"],
                )
                .await;
                let (state, shown) = match r {
                    Ok(jpeg) => ("ok", Some(jpeg)),
                    // Tried again on the next ask: the sandbox may come back (it is never skipped)
                    Err(e) if e.code == code::SANDBOX_UNAVAILABLE => {
                        tracing::warn!("a poster was not checked: {}", e.detail);
                        return Err(Error::new(
                            code::SANDBOX_UNAVAILABLE,
                            "the check could not run",
                        ));
                    }
                    Err(e) => {
                        tracing::info!("a poster was refused: {}: {}", e.code, e.detail);
                        ("refused", None)
                    }
                };
                {
                    let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
                    db.conn().execute(
                        "UPDATE peer_media SET state = ?3, shown = ?4 WHERE link_id = ?1 AND file_id = ?2",
                        params![&row.link_id.0[..], &file_id, state, shown],
                    )?;
                }
                shown.ok_or_else(none)
            }
            _ => Err(none()),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::store::Db;

    fn db() -> (tempfile::TempDir, Db) {
        let dir = tempfile::tempdir().unwrap();
        let db = Db::open(
            &dir.path().join("x.db"),
            &zeroize::Zeroizing::new([7u8; 32]),
        )
        .unwrap();
        (dir, db)
    }

    /// A link id with no `links` row: the foreign key is off for these tests, as in `pictures::tests`.
    fn link(db: &Db) -> LinkId {
        db.conn()
            .execute_batch("PRAGMA foreign_keys = OFF")
            .unwrap();
        LinkId([9; 32])
    }

    fn video(n: u8) -> MediaBody {
        MediaBody {
            file_id: [n; 16],
            width: 1920,
            height: 1080,
            duration_ms: Some(2000),
            poster: Some(MediaPoster {
                jpeg: vec![0xFF, 0xD8, 0xFF, 0xD9],
            }),
            waveform: None,
            transcript: None,
        }
    }

    /// A voice message's description (§27.3): its length and waveform are kept and given to the window at any level
    /// (numbers only); it has no poster.
    #[test]
    fn a_voice_message_keeps_its_waveform_for_the_window() {
        let (_d, db) = db();
        let l = link(&db);
        let c = db.conn();
        let voice = MediaBody {
            file_id: [4; 16],
            width: 0,
            height: 0,
            duration_ms: Some(4200),
            poster: None,
            waveform: Some(vec![0, 40, 255, 12]),
            transcript: None,
        };
        assert!(voice.valid());
        assert!(apply_peer(c, &l, &voice, 1, 1).unwrap());
        let id = HEXLOWER.encode(&[4; 16]);
        for level in [1, 2, 3, 5] {
            let m = media_of(c, &l, &id, level, Closeness::Limited, true).unwrap();
            assert_eq!(m.waveform.as_deref(), Some(&[0, 40, 255, 12][..]));
            assert_eq!(
                (m.width, m.height, m.duration_ms, m.poster),
                (0, 0, Some(4200), false)
            );
        }
        assert_eq!(display(&voice), "media: voice, 4200 ms");
        // A photo's description has none
        apply_peer(c, &l, &video(5), 1, 1).unwrap();
        let m = media_of(
            c,
            &l,
            &HEXLOWER.encode(&[5; 16]),
            3,
            Closeness::Normal,
            true,
        )
        .unwrap();
        assert!(m.waveform.is_none());
    }

    #[test]
    fn a_description_is_kept_per_file_and_only_a_newer_one_replaces_it() {
        let (_d, db) = db();
        let l = link(&db);
        let c = db.conn();
        assert!(apply_peer(c, &l, &video(1), 5, 1).unwrap());
        let id = HEXLOWER.encode(&[1; 16]);
        let m = media_of(c, &l, &id, 3, Closeness::Normal, true).unwrap();
        assert_eq!(
            (m.width, m.height, m.duration_ms, m.poster),
            (1920, 1080, Some(2000), true)
        );
        // An older message (a resend) changes nothing; a newer one replaces it and its poster waits for the check
        let photo = MediaBody {
            duration_ms: None,
            poster: None,
            width: 4032,
            height: 3024,
            ..video(1)
        };
        assert!(!apply_peer(c, &l, &photo, 4, 2).unwrap());
        assert!(apply_peer(c, &l, &photo, 6, 3).unwrap());
        let m = media_of(c, &l, &id, 3, Closeness::Normal, true).unwrap();
        assert_eq!((m.width, m.duration_ms, m.poster), (4032, None, false));
        assert!(
            media_of(
                c,
                &l,
                &HEXLOWER.encode(&[2; 16]),
                3,
                Closeness::Normal,
                true
            )
            .is_none()
        );
    }

    #[test]
    fn a_poster_is_offered_from_level_3_or_a_close_enough_person_and_where_it_can_be_checked() {
        let (_d, db) = db();
        let l = link(&db);
        let c = db.conn();
        apply_peer(c, &l, &video(1), 1, 1).unwrap();
        let id = HEXLOWER.encode(&[1; 16]);
        assert!(
            media_of(c, &l, &id, 3, Closeness::Normal, true)
                .unwrap()
                .poster
        );
        // Level 2: only from a person kept Normal or closer (D-165, as built), never Limited or Blocked
        for (closeness, shown) in [
            (Closeness::Normal, true),
            (Closeness::Family, true),
            (Closeness::Limited, false),
            (Closeness::Blocked, false),
        ] {
            assert_eq!(
                media_of(c, &l, &id, 2, closeness, true).unwrap().poster,
                shown,
                "level 2 {closeness:?}"
            );
        }
        assert!(
            !media_of(c, &l, &id, 1, Closeness::Family, true)
                .unwrap()
                .poster,
            "level 1: never"
        );
        assert!(
            !media_of(c, &l, &id, 5, Closeness::Normal, false)
                .unwrap()
                .poster,
            "no check here: none"
        );
        c.execute("UPDATE peer_media SET state = 'refused'", [])
            .unwrap();
        assert!(
            !media_of(c, &l, &id, 5, Closeness::Normal, true)
                .unwrap()
                .poster,
            "a refused poster is gone"
        );
        // The size stays: it is only numbers
        assert_eq!(
            media_of(c, &l, &id, 2, Closeness::Limited, true)
                .unwrap()
                .width,
            1920
        );
    }

    #[test]
    fn a_link_keeps_a_bounded_number_and_forgets_them_when_revoked() {
        let (_d, db) = db();
        let l = link(&db);
        let c = db.conn();
        for i in 0..5u8 {
            apply_peer(c, &l, &video(i), u64::from(i) + 1, 1).unwrap();
        }
        let count = |c: &Connection| -> i64 {
            c.query_row("SELECT count(*) FROM peer_media", [], |r| r.get(0))
                .unwrap()
        };
        assert_eq!(count(c), 5);
        forget_link(c, &l).unwrap();
        assert_eq!(count(c), 0);
    }

    /// D-218: a voice message nobody described gets the length this node's check read, as a voice description's
    /// record without a waveform; a described video without a length gets it; the contact's own length stays; nothing
    /// for a photo, a video nobody described, or a report without a length.
    #[test]
    fn the_checks_own_length_fills_what_the_contact_did_not_say() {
        let report = |kind: Kind, ms: Option<u64>| {
            let mut r = CheckReport::failed("x", "");
            r.kind = kind;
            r.duration_ms = ms;
            r
        };
        let voice = report(Kind::M4a, Some(2090));
        let mut m = None;
        with_own_length(&mut m, Some(&voice));
        assert_eq!(
            m,
            Some(FileMedia {
                width: 0,
                height: 0,
                duration_ms: Some(2090),
                poster: false,
                waveform: None,
                transcript: None,
            })
        );
        // The contact's description wins where it says a length
        let said = FileMedia {
            width: 0,
            height: 0,
            duration_ms: Some(4200),
            poster: false,
            waveform: Some(vec![1, 2, 3]),
            transcript: None,
        };
        let mut m = Some(said.clone());
        with_own_length(&mut m, Some(&voice));
        assert_eq!(m, Some(said));
        // A described video without a length gets one; an undescribed video stays undescribed
        let video = report(Kind::Mp4, Some(1000));
        let mut m = Some(FileMedia {
            width: 720,
            height: 720,
            duration_ms: None,
            poster: true,
            waveform: None,
            transcript: None,
        });
        with_own_length(&mut m, Some(&video));
        assert_eq!(m.as_ref().and_then(|m| m.duration_ms), Some(1000));
        let mut m = None;
        with_own_length(&mut m, Some(&video));
        assert_eq!(m, None);
        let mut m = None;
        with_own_length(&mut m, Some(&report(Kind::M4a, None)));
        with_own_length(&mut m, None);
        assert_eq!(m, None);
    }

    /// D-218: a file sent lately is found by its ID whatever became of its offer, newest first, and the oldest go.
    #[test]
    fn a_file_sent_lately_is_found_by_its_id() {
        let (a, b) = (LinkId([1; 32]), LinkId([2; 32]));
        remember_sent(&a, &[0xA1; 16]);
        assert_eq!(sent_on(&HEXLOWER.encode(&[0xA1; 16])), Some(a));
        remember_sent(&b, &[0xA1; 16]);
        assert_eq!(sent_on(&HEXLOWER.encode(&[0xA1; 16])), Some(b));
        assert_eq!(sent_on(&HEXLOWER.encode(&[0xA2; 16])), None);
        for i in 0..MAX_SENT as u32 {
            let mut id = [0xB0; 16];
            id[..4].copy_from_slice(&i.to_be_bytes());
            remember_sent(&a, &id);
        }
        assert_eq!(
            sent_on(&HEXLOWER.encode(&[0xA1; 16])),
            None,
            "the oldest went"
        );
        assert!(SENT.lock().unwrap().len() <= MAX_SENT);
    }

    #[test]
    fn the_history_line_has_no_bytes() {
        assert_eq!(display(&video(1)), "media: 1920×1080, 2000 ms, poster");
        let said = said("the code word is heron");
        assert_eq!(display(&said), "media: voice, 4200 ms, transcript");
    }

    fn said(text: &str) -> MediaBody {
        MediaBody {
            file_id: [6; 16],
            width: 0,
            height: 0,
            duration_ms: Some(4200),
            poster: None,
            waveform: Some(vec![0, 40, 255, 12]),
            transcript: Some(MediaTranscript {
                text: text.into(),
                lang: "en-US".into(),
            }),
        }
    }

    /// The contact's words are kept with the description and given to the window at every level (D-223); a newer
    /// description without them (sent without text) clears them; a revoked link forgets them.
    #[test]
    fn a_transcript_is_kept_with_its_description_and_the_newest_wins() {
        let (_d, db) = db();
        let l = link(&db);
        let c = db.conn();
        let body = said("see you at six");
        assert!(body.valid());
        assert!(apply_peer(c, &l, &body, 1, 1).unwrap());
        let id = HEXLOWER.encode(&[6; 16]);
        for level in [1, 2, 3, 5] {
            let m = media_of(c, &l, &id, level, Closeness::Limited, true).unwrap();
            let t = m.transcript.unwrap();
            assert_eq!(
                (t.text.as_str(), t.lang.as_str()),
                ("see you at six", "en-US")
            );
        }
        let plain = MediaBody {
            transcript: None,
            ..said("")
        };
        assert!(apply_peer(c, &l, &plain, 2, 2).unwrap());
        let m = media_of(c, &l, &id, 3, Closeness::Normal, true).unwrap();
        assert!(m.transcript.is_none() && m.waveform.is_some());
        // An older description does not bring the words back
        assert!(!apply_peer(c, &l, &body, 1, 3).unwrap());
        assert!(apply_peer(c, &l, &said("later"), 3, 4).unwrap());
        forget_link(c, &l).unwrap();
        assert!(media_of(c, &l, &id, 3, Closeness::Normal, true).is_none());
    }

    /// AGENTS "Security rules": what goes to a contact passes the secret scanner. A transcript with a key, a token, a
    /// password or a seed phrase is dropped; the description goes without it. Negative control: with the scan
    /// skipped in [`scanned`], every finding below fails.
    #[test]
    fn a_transcript_with_a_secret_is_dropped_and_clean_words_go() {
        let (body, fate) = scanned(said("see you at six by the north entrance"));
        assert_eq!(fate, Some(TranscriptFate::Sent));
        assert!(body.transcript.is_some());
        for secret in [
            "the key is AKIAIOSFODNN7EXAMPLE",
            "password: hunter2hunter2",
            "abandon ability able about above absent absorb abstract absurd abuse access accident",
        ] {
            let (body, fate) = scanned(said(secret));
            assert_eq!(fate, Some(TranscriptFate::Secret), "{secret}");
            assert!(body.transcript.is_none(), "{secret}");
            assert!(
                body.waveform.is_some() && body.valid(),
                "the voice message still goes"
            );
        }
        let (body, fate) = scanned(video(1));
        assert_eq!((fate, body.transcript), (None, None));
    }

    /// A node without `media-text/0` gets the description without the words (it would refuse the unknown field).
    #[test]
    fn a_node_without_the_feature_gets_the_description_without_the_words() {
        let (body, dropped) = for_peer(said("hello"), false);
        assert!(dropped && body.transcript.is_none() && body.waveform.is_some());
        let (body, dropped) = for_peer(said("hello"), true);
        assert!(!dropped && body.transcript.is_some());
        let (_, dropped) = for_peer(video(1), false);
        assert!(!dropped);
    }
}
