// SPDX-License-Identifier: AGPL-3.0-only
//! The record of the files this node sent (D-222, `docs/CONTROL.md` §14 "Sent files"), kept the way the quarantine
//! keeps the received ones: a window draws a sent photo, video or voice message from it at every step, from the send
//! through the contact's answer and after a restart, instead of from what it happens to remember. One row per sent
//! file and link: what this node's own check found it to be (`kind`: photo, video, voice), a video's or a voice
//! message's length (the check's reading of the container, then the window's own description), the size it shows at,
//! a voice message's waveform and a poster from the window's description (`file_media`), and how far it got (`state`,
//! from the contact's receipts, only forward). Nothing here goes to the contact: the wire is unchanged. Bounded per
//! link, oldest first; a link's rows go with it.

use std::sync::PoisonError;

use antenna_files::{detect::Kind, report::CheckReport};
use antenna_proto::{
    LinkId,
    control::{FileHeld, FileInfo, FileMedia, code},
    media::MediaBody,
};
use data_encoding::HEXLOWER;
use rusqlite::{Connection, OptionalExtension, params};

use crate::error::{Error, Result};
use crate::node::Session;

/// The table (created with the others, `store.rs`; a new table an older build ignores).
pub(crate) const SCHEMA: &str = "
-- The files this node sent (D-222): what each one is, how it shows and how far it got
CREATE TABLE IF NOT EXISTS sent_files(
  link_id BLOB NOT NULL REFERENCES links(link_id) ON DELETE CASCADE,
  file_id BLOB NOT NULL,
  message_id BLOB NOT NULL,
  name TEXT NOT NULL,
  size INTEGER NOT NULL,
  mime TEXT NOT NULL,
  verdict TEXT NOT NULL,
  class TEXT,
  blake3 TEXT NOT NULL,
  created_ms INTEGER NOT NULL,
  kind TEXT CHECK (kind IN ('photo', 'video', 'voice')),
  width INTEGER NOT NULL DEFAULT 0,
  height INTEGER NOT NULL DEFAULT 0,
  duration_ms INTEGER,
  waveform BLOB,
  poster BLOB,
  state TEXT NOT NULL DEFAULT 'sent',
  why TEXT,
  rules TEXT,
  PRIMARY KEY(link_id, file_id)
);
CREATE INDEX IF NOT EXISTS sent_files_message ON sent_files(link_id, message_id);
";

/// The most sent files kept per link (the oldest go first).
const MAX_PER_LINK: i64 = 10_000;

/// What a sent file is, by this node's own check: a photo (any still picture the windows show as one, the camera's
/// HEIF and AVIF included), a video, a voice message (MPEG-4 audio, the recorder's format); `None` for anything else.
pub(crate) fn kind_of(kind: Kind) -> Option<&'static str> {
    match kind {
        Kind::Png
        | Kind::Jpeg
        | Kind::Gif
        | Kind::Webp
        | Kind::Bmp
        | Kind::Ico
        | Kind::Tiff
        | Kind::Heic
        | Kind::Heif
        | Kind::Avif => Some("photo"),
        Kind::QuickTime | Kind::Mp4 => Some("video"),
        Kind::M4a => Some("voice"),
        _ => None,
    }
}

/// How far a sent file got, for moving only forward (the contact may hold a file and accept it later).
fn rank(state: &str) -> u8 {
    match state {
        "held" => 1,
        "blocked" => 2,
        "rejected" => 3,
        "accepted" => 4,
        "withdrawn" => 5,
        _ => 0,
    }
}

/// What the record says a sent file looks like before anyone described it: its length from this node's check (a
/// video, a voice message), `None` otherwise.
pub(crate) fn media_at_send(report: &CheckReport) -> Option<FileMedia> {
    let kind = kind_of(report.kind)?;
    if kind == "photo" {
        return None;
    }
    report.duration_ms.map(|ms| FileMedia {
        width: 0,
        height: 0,
        duration_ms: Some(ms),
        poster: false,
        waveform: None,
        transcript: None,
    })
}

/// Keep the record of file `info` (just sent on `link` in offer `message_id`), of `kind` with the check's `length`.
pub(crate) fn record(
    conn: &Connection,
    link: &LinkId,
    file_id: &[u8; 16],
    message_id: &[u8; 32],
    info: &FileInfo,
    kind: Option<&str>,
    length: Option<u64>,
) -> Result<()> {
    conn.execute(
        "INSERT INTO sent_files(link_id, file_id, message_id, name, size, mime, verdict, class, blake3, created_ms,
           kind, duration_ms)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12)
         ON CONFLICT(link_id, file_id) DO UPDATE SET message_id = excluded.message_id, created_ms = excluded.created_ms,
           state = 'sent', why = NULL, rules = NULL",
        params![
            &link.0[..],
            &file_id[..],
            &message_id[..],
            info.name,
            info.size as i64,
            info.mime.as_deref().unwrap_or(&info.sender_mime),
            info.verdict.as_deref().unwrap_or(""),
            info.class,
            info.blake3,
            info.created_ms as i64,
            kind,
            length.map(|d| d as i64),
        ],
    )?;
    conn.execute(
        "DELETE FROM sent_files WHERE link_id = ?1 AND rowid NOT IN
           (SELECT rowid FROM sent_files WHERE link_id = ?1 ORDER BY created_ms DESC, rowid DESC LIMIT ?2)",
        params![&link.0[..], MAX_PER_LINK],
    )?;
    Ok(())
}

/// The window's own description `d` of a file it sent (`file_media`): kept whether or not the contact takes it. A
/// length, waveform or poster it leaves out keeps what the record had. `false`: no record of the file on `link`.
pub(crate) fn describe(conn: &Connection, link: &LinkId, d: &MediaBody) -> Result<bool> {
    let n = conn.execute(
        "UPDATE sent_files SET width = ?3, height = ?4, duration_ms = coalesce(?5, duration_ms),
           waveform = coalesce(?6, waveform), poster = coalesce(?7, poster)
         WHERE link_id = ?1 AND file_id = ?2",
        params![
            &link.0[..],
            &d.file_id[..],
            d.width,
            d.height,
            d.duration_ms.map(|ms| ms as i64),
            d.waveform,
            d.poster.as_ref().map(|p| p.jpeg.as_slice())
        ],
    )?;
    Ok(n > 0)
}

/// The contact's answer about offer `message_id` on `link` (or the owner's withdrawal): the record moves to `state`,
/// only forward, with the contact's reason and rules. Returns the file's ID when the record moved.
pub(crate) fn set_state(
    conn: &Connection,
    link: &LinkId,
    message_id: &[u8; 32],
    state: &str,
    why: Option<&str>,
    rules: &[String],
) -> Result<Option<[u8; 16]>> {
    let row: Option<(Vec<u8>, String)> = conn
        .query_row(
            "SELECT file_id, state FROM sent_files WHERE link_id = ?1 AND message_id = ?2",
            params![&link.0[..], &message_id[..]],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?;
    let Some((file_id, now)) = row else {
        return Ok(None);
    };
    if rank(state) <= rank(&now) {
        return Ok(None);
    }
    conn.execute(
        "UPDATE sent_files SET state = ?3, why = ?4, rules = ?5 WHERE link_id = ?1 AND message_id = ?2",
        params![
            &link.0[..],
            &message_id[..],
            state,
            why.filter(|w| !w.is_empty()),
            (!rules.is_empty()).then(|| rules.join(","))
        ],
    )?;
    Ok(file_id.try_into().ok())
}

/// The records of `link` (`None`: every link), oldest first, as `FileInfo` with the contact's `label`. `only`: one
/// file's ID.
pub(crate) fn list(
    conn: &Connection,
    link: Option<&LinkId>,
    label: &dyn Fn(&LinkId) -> String,
    only: Option<&[u8; 16]>,
) -> Result<Vec<FileInfo>> {
    let mut st = conn.prepare(
        "SELECT link_id, file_id, message_id, name, size, mime, verdict, class, blake3, created_ms, kind, width, height,
           duration_ms, waveform, poster IS NOT NULL, state, why, rules
         FROM sent_files WHERE (?1 IS NULL OR link_id = ?1) AND (?2 IS NULL OR file_id = ?2)
         ORDER BY created_ms, rowid",
    )?;
    let rows = st.query_map(
        params![link.map(|l| l.0.to_vec()), only.map(|f| f.to_vec())],
        |r| {
            let link: Vec<u8> = r.get(0)?;
            let file_id: Vec<u8> = r.get(1)?;
            let message_id: Vec<u8> = r.get(2)?;
            let mime: String = r.get(5)?;
            let verdict: String = r.get(6)?;
            let kind: Option<String> = r.get(10)?;
            let width: u32 = r.get(11)?;
            let height: u32 = r.get(12)?;
            let duration_ms: Option<i64> = r.get(13)?;
            let waveform: Option<Vec<u8>> = r.get(14)?;
            let poster: bool = r.get(15)?;
            let why: Option<String> = r.get(17)?;
            let rules: Option<String> = r.get(18)?;
            let described = width > 0 || duration_ms.is_some() || waveform.is_some() || poster;
            Ok((
                link,
                FileInfo {
                    id: HEXLOWER.encode(&file_id),
                    contact: String::new(),
                    link_id: String::new(),
                    direction: "out".into(),
                    name: r.get(3)?,
                    size: r.get::<_, i64>(4)? as u64,
                    sender_mime: mime.clone(),
                    sender_verdict: verdict.clone(),
                    state: r.get(16)?,
                    verdict: Some(verdict).filter(|v| !v.is_empty()),
                    mime: Some(mime),
                    findings: vec![],
                    sandbox: None,
                    dest: None,
                    saved_as: None,
                    saved_path: None,
                    blake3: r.get(8)?,
                    sha256: None,
                    message_id: Some(HEXLOWER.encode(&message_id)),
                    created_ms: r.get::<_, i64>(9)? as u64,
                    expires_ms: None,
                    reason: None,
                    withdrawal: None,
                    duplicate: false,
                    held: why.map(|code| FileHeld {
                        message: crate::file_fate::fate_message(&code).to_string(),
                        code,
                        rules: rules
                            .map(|r| r.split(',').map(str::to_string).collect())
                            .unwrap_or_default(),
                    }),
                    class: r.get(7)?,
                    labels: vec![],
                    media: described.then(|| FileMedia {
                        width,
                        height,
                        duration_ms: duration_ms.map(|d| d as u64),
                        poster,
                        waveform,
                        // The record keeps no words; the phone keeps its own (D-223)
                        transcript: None,
                    }),
                    fetch_on_tap: false,
                    mailbox: None,
                    media_kind: kind,
                },
            ))
        },
    )?;
    let mut out = Vec::new();
    for row in rows {
        let (link, mut info) = row?;
        let Ok(link) = <[u8; 32]>::try_from(link) else {
            continue;
        };
        let link = LinkId(link);
        info.contact = label(&link);
        info.link_id = link.to_hex();
        out.push(info);
    }
    Ok(out)
}

/// The poster the window gave for a file this node sent (`file_media`), or `None`.
pub(crate) fn poster(conn: &Connection, file_id: &[u8; 16]) -> Result<Option<Vec<u8>>> {
    Ok(conn
        .query_row(
            "SELECT poster FROM sent_files WHERE file_id = ?1 AND poster IS NOT NULL ORDER BY created_ms DESC",
            params![&file_id[..]],
            |r| r.get(0),
        )
        .optional()?)
}

/// The link file `file_id` was sent on, the newest when it went on several.
pub(crate) fn link_of(conn: &Connection, file_id: &[u8; 16]) -> Option<LinkId> {
    let link: Vec<u8> = conn
        .query_row(
            "SELECT link_id FROM sent_files WHERE file_id = ?1 ORDER BY created_ms DESC",
            params![&file_id[..]],
            |r| r.get(0),
        )
        .optional()
        .ok()
        .flatten()?;
    Some(LinkId(link.try_into().ok()?))
}

/// Forget a link's records (the link is removed with its history).
pub(crate) fn forget_link(conn: &Connection, link: &LinkId) -> Result<()> {
    conn.execute(
        "DELETE FROM sent_files WHERE link_id = ?1",
        params![&link.0[..]],
    )?;
    Ok(())
}

/// A sent file's ID: all 32 hex characters.
fn file_id_of(id: &str) -> Option<[u8; 16]> {
    HEXLOWER
        .decode(id.trim().to_ascii_lowercase().as_bytes())
        .ok()
        .and_then(|v| v.try_into().ok())
}

impl Session {
    /// `files_sent`: the files this node sent, from their record, oldest first; `contact`: only on that link.
    pub fn files_sent(&self, contact: Option<&str>) -> Result<Vec<FileInfo>> {
        let link = contact
            .map(|c| self.find_link(c))
            .transpose()?
            .map(|r| r.link_id);
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        let rows = db.links()?;
        let label = |l: &LinkId| {
            rows.iter()
                .find(|r| r.link_id == *l)
                .map(|r| r.label.clone())
                .unwrap_or_default()
        };
        list(db.conn(), link.as_ref(), &label, None)
    }

    /// The record of file `id` this node sent on `link`, to send in its `file` event once it changed.
    pub(crate) fn sent_file_event(&self, link: &LinkId, file_id: &[u8; 16]) {
        let info = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            let Ok(rows) = db.links() else { return };
            let label = |l: &LinkId| {
                rows.iter()
                    .find(|r| r.link_id == *l)
                    .map(|r| r.label.clone())
                    .unwrap_or_default()
            };
            list(db.conn(), Some(link), &label, Some(file_id))
                .ok()
                .and_then(|mut v| v.pop())
        };
        if let Some(info) = info {
            self.emit_file(link, info);
        }
    }

    /// The poster of a file this node sent, as its window gave it: the owner's own picture, never a contact's.
    /// `not_found` when there is none.
    pub(crate) fn sent_poster(&self, id: &str) -> Result<Vec<u8>> {
        let none = || Error::new(code::NOT_FOUND, "no poster to show for this file");
        let file_id = file_id_of(id).ok_or_else(none)?;
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        poster(db.conn(), &file_id)?.ok_or_else(none)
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

    /// A link id with no `links` row: the foreign key is off for these tests, as in `media_info::tests`.
    fn link(db: &Db, n: u8) -> LinkId {
        db.conn()
            .execute_batch("PRAGMA foreign_keys = OFF")
            .unwrap();
        LinkId([n; 32])
    }

    /// A file as `send_outgoing` answers `share_file` for it.
    fn sent(name: &str, mime: &str) -> FileInfo {
        FileInfo {
            id: String::new(),
            contact: "Amira".into(),
            link_id: String::new(),
            direction: "out".into(),
            name: name.into(),
            size: 9569,
            sender_mime: mime.into(),
            sender_verdict: "clean".into(),
            state: "sent".into(),
            verdict: Some("clean".into()),
            mime: Some(mime.into()),
            findings: vec![],
            sandbox: None,
            dest: None,
            saved_as: None,
            saved_path: None,
            blake3: "b3".into(),
            sha256: None,
            message_id: None,
            created_ms: 1_000,
            expires_ms: None,
            reason: None,
            withdrawal: None,
            duplicate: false,
            held: None,
            class: None,
            labels: vec![],
            media: None,
            fetch_on_tap: false,
            mailbox: None,
            media_kind: None,
        }
    }

    fn all(c: &Connection, l: &LinkId) -> Vec<FileInfo> {
        list(c, Some(l), &|_| "Amira".into(), None).unwrap()
    }

    /// The check's kinds a window draws as a photo, a video or a voice message; anything else is a file.
    #[test]
    fn a_sent_file_is_what_this_nodes_check_found() {
        for k in [Kind::Png, Kind::Jpeg, Kind::Heic, Kind::Avif, Kind::Webp] {
            assert_eq!(kind_of(k), Some("photo"), "{k:?}");
        }
        assert_eq!(kind_of(Kind::QuickTime), Some("video"));
        assert_eq!(kind_of(Kind::Mp4), Some("video"));
        assert_eq!(kind_of(Kind::M4a), Some("voice"));
        for k in [Kind::Pdf, Kind::Svg, Kind::Text, Kind::Zip, Kind::Unknown] {
            assert_eq!(kind_of(k), None, "{k:?}");
        }
        let mut r = CheckReport::failed("x", "y");
        r.kind = Kind::M4a;
        r.duration_ms = Some(2400);
        assert_eq!(media_at_send(&r).and_then(|m| m.duration_ms), Some(2400));
        r.kind = Kind::Jpeg;
        assert!(media_at_send(&r).is_none(), "a photo has no length");
    }

    /// D-222: the record of a sent photo, voice message and video keeps what each one is, its length, waveform and
    /// poster from the window's description, and its fate moving only forward, and lists it again as it was.
    #[test]
    fn a_sent_file_keeps_its_kind_length_waveform_poster_and_fate() {
        let (_d, db) = db();
        let l = link(&db, 9);
        let c = db.conn();
        let photo = sent("IMG_4101.jpeg", "image/jpeg");
        let voice = sent("voice-20261205-101500.m4a", "audio/mp4");
        let video = sent("IMG_4103.mov", "video/quicktime");
        record(c, &l, &[1; 16], &[0xA1; 32], &photo, Some("photo"), None).unwrap();
        record(
            c,
            &l,
            &[2; 16],
            &[0xA2; 32],
            &voice,
            Some("voice"),
            Some(2400),
        )
        .unwrap();
        record(
            c,
            &l,
            &[3; 16],
            &[0xA3; 32],
            &video,
            Some("video"),
            Some(5000),
        )
        .unwrap();

        let v = all(c, &l);
        assert_eq!(v.len(), 3);
        assert_eq!(v[0].media_kind.as_deref(), Some("photo"));
        assert!(v[0].media.is_none(), "nothing described yet");
        assert_eq!(v[1].media_kind.as_deref(), Some("voice"));
        assert_eq!(
            v[1].media.as_ref().and_then(|m| m.duration_ms),
            Some(2400),
            "the check's length"
        );
        assert_eq!(v[1].message_id, Some(HEXLOWER.encode(&[0xA2; 32])));
        assert_eq!(
            (v[1].direction.as_str(), v[1].state.as_str()),
            ("out", "sent")
        );
        assert_eq!(v[1].contact, "Amira");
        assert_eq!(v[1].link_id, l.to_hex());

        // The window describes them: the voice message's waveform, the video's size and poster
        let wave = [0u8, 40, 255, 12];
        let body =
            |n: u8, width, height, duration_ms, waveform: Option<&[u8]>, poster: Option<&[u8]>| {
                MediaBody {
                    file_id: [n; 16],
                    width,
                    height,
                    duration_ms,
                    poster: poster.map(|p| antenna_proto::media::MediaPoster { jpeg: p.to_vec() }),
                    waveform: waveform.map(<[u8]>::to_vec),
                    transcript: None,
                }
            };
        assert!(describe(c, &l, &body(2, 0, 0, Some(2410), Some(&wave), None)).unwrap());
        let jpeg = [0xFF, 0xD8, 0xFF, 0xD9];
        assert!(describe(c, &l, &body(3, 1920, 1080, None, None, Some(&jpeg))).unwrap());
        assert!(
            !describe(c, &l, &body(4, 1, 1, None, None, None)).unwrap(),
            "no such file"
        );
        let v = all(c, &l);
        let m = v[1].media.as_ref().unwrap();
        assert_eq!(
            (m.duration_ms, m.waveform.as_deref()),
            (Some(2410), Some(&wave[..]))
        );
        let m = v[2].media.as_ref().unwrap();
        assert_eq!(
            (m.width, m.height, m.duration_ms, m.poster),
            (1920, 1080, Some(5000), true)
        );
        assert_eq!(
            poster(c, &[3; 16]).unwrap(),
            Some(vec![0xFF, 0xD8, 0xFF, 0xD9])
        );
        assert_eq!(poster(c, &[1; 16]).unwrap(), None);

        // The contact's answers: forward only, with its reason
        assert_eq!(
            set_state(c, &l, &[0xA1; 32], "held", Some("review"), &["r1".into()]).unwrap(),
            Some([1; 16])
        );
        assert_eq!(
            set_state(c, &l, &[0xA1; 32], "accepted", None, &[]).unwrap(),
            Some([1; 16])
        );
        assert_eq!(
            set_state(c, &l, &[0xA1; 32], "held", None, &[]).unwrap(),
            None,
            "never back"
        );
        assert_eq!(
            set_state(c, &l, &[0xEE; 32], "accepted", None, &[]).unwrap(),
            None
        );
        set_state(
            c,
            &l,
            &[0xA2; 32],
            "blocked",
            Some("limit"),
            &["a".into(), "b".into()],
        )
        .unwrap();
        let v = all(c, &l);
        assert_eq!(
            (v[0].state.as_str(), v[0].held.is_none()),
            ("accepted", true)
        );
        let h = v[1].held.as_ref().unwrap();
        assert_eq!(
            (v[1].state.as_str(), h.code.as_str(), h.rules.clone()),
            ("blocked", "limit", vec!["a".to_string(), "b".to_string()])
        );
        // Still what it is after its fate
        assert_eq!(v[1].media_kind.as_deref(), Some("voice"));

        // Another link's files are its own; a link's records go with it
        let other = link(&db, 8);
        record(
            c,
            &other,
            &[5; 16],
            &[0xB5; 32],
            &photo,
            Some("photo"),
            None,
        )
        .unwrap();
        assert_eq!(all(c, &l).len(), 3);
        assert_eq!(list(c, None, &|_| String::new(), None).unwrap().len(), 4);
        forget_link(c, &l).unwrap();
        assert!(all(c, &l).is_empty());
        assert_eq!(all(c, &other).len(), 1);
    }
}
