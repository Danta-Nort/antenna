// SPDX-License-Identifier: AGPL-3.0-only
//! Note to Self (`docs/PROTOCOL.md` §33, `docs/CONTROL.md` §46, D-196; experimental): the store of the owner's notes,
//! what arrives from the owner's other devices, and how a note's file stays out of the chat of the link it rode.
//!
//! A note is not a contact and has no link of its own: it lives in `notes`, a table of the node's encrypted database,
//! with a file written here kept in `<data>/notes/<id>/`. The owner's own devices are the contacts held at level 5
//! (D-99); a note goes to each of them as a `control` / `note` message of that link, and a note's file as the next file
//! offer of the link, whose `file_id` the note names. Both sides keep that offer (and the receipts about it) out of the
//! link's chat (`messages.hidden`, read), so the note shows only in Note to Self. The session's side (adding,
//! sending, the list) is `node::notes`.
//!
//! What the owner does to a note afterwards (D-216, PROTOCOL §33.1) is kept per note ID in `note_changes`, whether the
//! note is here yet or not, so every device ends up the same whatever order the changes arrive in: the newest edit by
//! its `ts` wins, the first quote stays, and a deleted note's ID is remembered so a copy that arrives later from another
//! device is not kept.

use antenna_proto::{
    Body, EnvelopeCore, LinkId, MessageId,
    control::{NoteFileView, NoteView},
    files::Manifest,
    note::{NoteBody, NoteChangeBody},
};
use data_encoding::HEXLOWER;
use rusqlite::{Connection, OptionalExtension, params};

use crate::error::Result;

/// The notes and the files they named on the links of own devices. `notes.from_link` is the own device a note came
/// from (`NULL`: written here); it is not a foreign key, so a note stays when that device's link is removed.
/// `note_files` ties a link's file offer (by the manifest's `file_id`) to its note, on both sides; removed with the
/// link. `note_changes` (D-216) holds a note's newest edit (`edited`, the editing device's clock, and `text`), the note
/// it answers and whether it was deleted, by the note's ID and independent of `notes`.
pub(crate) const SCHEMA: &str = "
CREATE TABLE IF NOT EXISTS notes(
  seq INTEGER PRIMARY KEY AUTOINCREMENT,
  id BLOB NOT NULL UNIQUE,
  ts INTEGER NOT NULL,
  from_link BLOB,
  kind TEXT NOT NULL,
  text TEXT,
  file_name TEXT,
  file_size INTEGER,
  file_mime TEXT,
  file_path TEXT,
  file_id BLOB,
  synced INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE IF NOT EXISTS note_changes(
  id BLOB PRIMARY KEY,
  edited INTEGER,
  text TEXT,
  reply_id BLOB,
  reply_snippet TEXT,
  deleted INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE IF NOT EXISTS note_files(
  link_id BLOB NOT NULL REFERENCES links(link_id) ON DELETE CASCADE,
  file_id BLOB NOT NULL,
  note_id BLOB NOT NULL,
  offer BLOB,
  PRIMARY KEY(link_id, file_id)
);
";

/// The folder of the notes' files under the data folder.
pub(crate) const NOTES_DIR: &str = "notes";

/// One stored note.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct NoteRow {
    pub seq: i64,
    pub id: [u8; 16],
    pub ts: u64,
    pub from_link: Option<LinkId>,
    pub kind: String,
    pub text: Option<String>,
    pub file_name: Option<String>,
    pub file_size: Option<u64>,
    pub file_mime: Option<String>,
    pub file_path: Option<String>,
    pub file_id: Option<[u8; 16]>,
    pub synced: u32,
    /// When its words were last edited (the newest edit's clock); `text` is then the edited words.
    pub edited: Option<u64>,
    /// The note it answers and the start of it sent with the quote.
    pub reply: Option<([u8; 16], String)>,
}

impl NoteRow {
    /// The note as the control protocol shows it; the file's state for a note from another device comes from the
    /// caller (`held`: this device's check held it).
    pub(crate) fn view(&self, from: Option<String>, held: bool) -> NoteView {
        NoteView {
            id: HEXLOWER.encode(&self.id),
            seq: self.seq,
            ts: self.ts,
            kind: self.kind.clone(),
            text: self.text.clone(),
            file: (self.kind == "file").then(|| NoteFileView {
                name: self.file_name.clone().unwrap_or_default(),
                size: self.file_size.unwrap_or(0),
                mime: self
                    .file_mime
                    .clone()
                    .unwrap_or_else(|| "application/octet-stream".into()),
                state: match (&self.file_path, held) {
                    (Some(p), _) if std::path::Path::new(p).is_file() => "saved",
                    (Some(_), _) => "gone",
                    (None, true) => "held",
                    (None, false) => "arriving",
                }
                .into(),
                path: self
                    .file_path
                    .clone()
                    .filter(|p| std::path::Path::new(p).is_file()),
                file_id: self
                    .from_link
                    .and(self.file_id)
                    .map(|f| HEXLOWER.encode(&f)),
                duration_ms: None,
            }),
            from,
            synced: self.synced,
            edited_ms: self.edited,
            reply: None,
        }
    }
}

/// A note as shown: its newest words come from `note_changes`.
const COLUMNS: &str = "n.seq, n.id, n.ts, n.from_link, n.kind, COALESCE(c.text, n.text), n.file_name, n.file_size, \
                       n.file_mime, n.file_path, n.file_id, n.synced, c.edited, c.reply_id, c.reply_snippet";
/// The notes with their changes.
const FROM: &str = "notes n LEFT JOIN note_changes c ON c.id = n.id";

fn row_of(r: &rusqlite::Row<'_>) -> rusqlite::Result<NoteRow> {
    let id: Vec<u8> = r.get(1)?;
    let from: Option<Vec<u8>> = r.get(3)?;
    let file_id: Option<Vec<u8>> = r.get(10)?;
    Ok(NoteRow {
        seq: r.get(0)?,
        id: id.try_into().unwrap_or([0; 16]),
        ts: u64::try_from(r.get::<_, i64>(2)?).unwrap_or(0),
        from_link: from.and_then(|b| <[u8; 32]>::try_from(b).ok()).map(LinkId),
        kind: r.get(4)?,
        text: r.get(5)?,
        file_name: r.get(6)?,
        file_size: r
            .get::<_, Option<i64>>(7)?
            .and_then(|v| u64::try_from(v).ok()),
        file_mime: r.get(8)?,
        file_path: r.get(9)?,
        file_id: file_id.and_then(|b| <[u8; 16]>::try_from(b).ok()),
        synced: u32::try_from(r.get::<_, i64>(11)?).unwrap_or(0),
        edited: r
            .get::<_, Option<i64>>(12)?
            .and_then(|v| u64::try_from(v).ok()),
        reply: r
            .get::<_, Option<Vec<u8>>>(13)?
            .and_then(|b| <[u8; 16]>::try_from(b).ok())
            .map(|id| {
                (
                    id,
                    r.get::<_, Option<String>>(14)
                        .ok()
                        .flatten()
                        .unwrap_or_default(),
                )
            }),
    })
}

/// A new note. Returns false when a note with this ID is already here (the same note again over another way), or was
/// deleted here or on another own device (D-216).
pub(crate) fn insert(conn: &Connection, n: &NoteRow) -> Result<bool> {
    if deleted(conn, &n.id)? {
        return Ok(false);
    }
    let added = conn.execute(
        "INSERT OR IGNORE INTO notes(id, ts, from_link, kind, text, file_name, file_size, file_mime, file_path, \
         file_id, synced) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)",
        params![
            &n.id[..],
            i64::try_from(n.ts).unwrap_or(i64::MAX),
            n.from_link.map(|l| l.0.to_vec()),
            n.kind,
            n.text,
            n.file_name,
            n.file_size.map(|s| i64::try_from(s).unwrap_or(i64::MAX)),
            n.file_mime,
            n.file_path,
            n.file_id.map(|f| f.to_vec()),
            i64::from(n.synced),
        ],
    )?;
    Ok(added > 0)
}

/// One note by ID.
pub(crate) fn get(conn: &Connection, id: &[u8; 16]) -> Result<Option<NoteRow>> {
    Ok(conn
        .query_row(
            &format!("SELECT {COLUMNS} FROM {FROM} WHERE n.id = ?1"),
            params![&id[..]],
            row_of,
        )
        .optional()?)
}

/// Notes before `before` (or the newest), newest first, that match `query` (case-insensitive by Unicode lower case,
/// over the text and the file's name), at most `limit`; and whether older matching ones remain.
pub(crate) fn list(
    conn: &Connection,
    query: Option<&str>,
    before: Option<i64>,
    limit: usize,
) -> Result<(Vec<NoteRow>, bool)> {
    let q = query
        .map(str::trim)
        .filter(|q| !q.is_empty())
        .map(str::to_lowercase);
    let mut st = conn.prepare(&format!(
        "SELECT {COLUMNS} FROM {FROM} WHERE n.seq < ?1 ORDER BY n.seq DESC"
    ))?;
    let rows = st.query_map(params![before.unwrap_or(i64::MAX)], row_of)?;
    let mut out = Vec::new();
    let mut more = false;
    for r in rows {
        let r = r?;
        if let Some(q) = &q {
            let hit =
                |s: &Option<String>| s.as_deref().is_some_and(|s| s.to_lowercase().contains(q));
            if !hit(&r.text) && !hit(&r.file_name) {
                continue;
            }
        }
        if out.len() == limit {
            more = true;
            break;
        }
        out.push(r);
    }
    Ok((out, more))
}

/// How many own devices a note written here went to.
pub(crate) fn set_synced(conn: &Connection, id: &[u8; 16], synced: u32) -> Result<()> {
    conn.execute(
        "UPDATE notes SET synced = ?2 WHERE id = ?1",
        params![&id[..], i64::from(synced)],
    )?;
    Ok(())
}

/// The file of a note that came from another device is saved here.
pub(crate) fn set_path(conn: &Connection, id: &[u8; 16], path: &str) -> Result<()> {
    conn.execute(
        "UPDATE notes SET file_path = ?2 WHERE id = ?1",
        params![&id[..], path],
    )?;
    Ok(())
}

/// Removes a note here and remembers that it was deleted, so a copy that arrives later is not kept; returns it.
pub(crate) fn delete(conn: &Connection, id: &[u8; 16]) -> Result<Option<NoteRow>> {
    let n = get(conn, id)?;
    conn.execute(
        "INSERT INTO note_changes(id, deleted) VALUES (?1, 1)
         ON CONFLICT(id) DO UPDATE SET deleted = 1, text = NULL, reply_snippet = NULL",
        params![&id[..]],
    )?;
    conn.execute("DELETE FROM notes WHERE id = ?1", params![&id[..]])?;
    conn.execute(
        "DELETE FROM note_files WHERE note_id = ?1",
        params![&id[..]],
    )?;
    Ok(n)
}

/// Note `id` was deleted here or on another own device.
pub(crate) fn deleted(conn: &Connection, id: &[u8; 16]) -> Result<bool> {
    Ok(conn
        .query_row(
            "SELECT deleted FROM note_changes WHERE id = ?1",
            params![&id[..]],
            |r| r.get::<_, i64>(0),
        )
        .optional()?
        .is_some_and(|d| d != 0))
}

/// Note `id`'s words as edited at `ts` (that device's clock): kept when no newer edit is (the same `ts`: the larger
/// text, so every device picks the same). Returns whether they are now the note's words.
pub(crate) fn set_edit(conn: &Connection, id: &[u8; 16], ts: u64, text: &str) -> Result<bool> {
    let ts = i64::try_from(ts).unwrap_or(i64::MAX);
    let changed = conn.execute(
        "INSERT INTO note_changes(id, edited, text) VALUES (?1, ?2, ?3)
         ON CONFLICT(id) DO UPDATE SET edited = excluded.edited, text = excluded.text
         WHERE note_changes.deleted = 0 AND (note_changes.edited IS NULL OR note_changes.edited < excluded.edited
           OR (note_changes.edited = excluded.edited AND note_changes.text < excluded.text))",
        params![&id[..], ts, text],
    )?;
    Ok(changed > 0)
}

/// Note `id` answers note `to` (with `snippet` for a device without it), unless it already answers one. Returns whether
/// it was set.
pub(crate) fn set_reply(
    conn: &Connection,
    id: &[u8; 16],
    to: &[u8; 16],
    snippet: &str,
) -> Result<bool> {
    let changed = conn.execute(
        "INSERT INTO note_changes(id, reply_id, reply_snippet) VALUES (?1, ?2, ?3)
         ON CONFLICT(id) DO UPDATE SET reply_id = excluded.reply_id, reply_snippet = excluded.reply_snippet
         WHERE note_changes.deleted = 0 AND note_changes.reply_id IS NULL",
        params![&id[..], &to[..], snippet],
    )?;
    Ok(changed > 0)
}

/// What a note change from another own device did here.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Changed {
    /// Its words or quote changed (or will, once the note arrives).
    Edited([u8; 16]),
    /// It was deleted: the removed note, if it was here (its file's folder goes after the commit).
    Deleted([u8; 16], Option<Box<NoteRow>>),
}

/// A note change of the side's owner from another own device (live or resent, already checked: the link-root authored
/// it; PROTOCOL §33.1, D-216). Applied only while this node holds that contact at level 5, as a note is; from anyone
/// else it stays a service message of the link that nothing shows. Kept by the note's ID even when the note is not
/// here yet. Returns what changed, `None` when nothing did.
pub(crate) fn apply_change(
    conn: &Connection,
    trust: u8,
    body: &NoteChangeBody,
) -> Result<Option<Changed>> {
    if trust < 5 || !body.valid() {
        return Ok(None);
    }
    if body.deleted {
        if deleted(conn, &body.id)? {
            return Ok(None);
        }
        return Ok(Some(Changed::Deleted(
            body.id,
            delete(conn, &body.id)?.map(Box::new),
        )));
    }
    let mut changed = false;
    if let Some(t) = &body.text {
        changed |= set_edit(conn, &body.id, body.ts, t)?;
    }
    if let Some(r) = &body.reply {
        changed |= set_reply(conn, &body.id, &r.id, &r.snippet)?;
    }
    Ok(changed.then_some(Changed::Edited(body.id)))
}

/// The next file offer with `file_id` on `link` carries the file of note `note`.
pub(crate) fn claim_file(
    conn: &Connection,
    link: &LinkId,
    file_id: &[u8; 16],
    note: &[u8; 16],
) -> Result<()> {
    conn.execute(
        "INSERT OR IGNORE INTO note_files(link_id, file_id, note_id) VALUES (?1, ?2, ?3)",
        params![&link.0[..], &file_id[..], &note[..]],
    )?;
    Ok(())
}

/// The note whose file is the offer `file_id` on `link`, if any.
pub(crate) fn note_of_file(
    conn: &Connection,
    link: &LinkId,
    file_id: &[u8; 16],
) -> Result<Option<[u8; 16]>> {
    let v: Option<Vec<u8>> = conn
        .query_row(
            "SELECT note_id FROM note_files WHERE link_id = ?1 AND file_id = ?2",
            params![&link.0[..], &file_id[..]],
            |r| r.get(0),
        )
        .optional()?;
    Ok(v.and_then(|b| <[u8; 16]>::try_from(b).ok()))
}

/// A note of the side's owner from another own device (live or resent, already checked: the link-root authored it).
/// Kept only while this node holds that contact at level 5 (its owner's own device, D-99); from anyone else it stays
/// a service message of the link that nothing shows. Returns the note's ID when it is new here.
pub(crate) fn apply_peer(
    conn: &Connection,
    link: &LinkId,
    trust: u8,
    body: &NoteBody,
) -> Result<Option<[u8; 16]>> {
    if trust < 5 || !body.valid() {
        return Ok(None);
    }
    if let Some(f) = &body.file {
        claim_file(conn, link, f, &body.id)?;
    }
    let added = insert(
        conn,
        &NoteRow {
            seq: 0,
            id: body.id,
            ts: body.ts,
            from_link: Some(*link),
            kind: if body.file.is_some() { "file" } else { "text" }.into(),
            text: body.text.clone(),
            file_name: None,
            file_size: None,
            file_mime: None,
            file_path: None,
            file_id: body.file,
            synced: 0,
            edited: None,
            reply: None,
        },
    )?;
    Ok(added.then_some(body.id))
}

/// Called for every message stored in a link's history (`Db::insert_message`): a file offer a note claimed on this
/// link, sent or received, and a receipt about such an offer, are kept out of the chat (hidden and read); an incoming
/// offer also gives its note the file's name, size and type. Returns true when the message was hidden.
pub(crate) fn on_stored(
    conn: &Connection,
    link: &LinkId,
    id: &MessageId,
    kind: &str,
    incoming: bool,
    core: &[u8],
) -> Result<bool> {
    if kind != "file" && kind != "receipt" {
        return Ok(false);
    }
    // Most links never carry a note: one cheap look before parsing anything
    let any: bool = conn
        .query_row(
            "SELECT 1 FROM note_files WHERE link_id = ?1 LIMIT 1",
            params![&link.0[..]],
            |_| Ok(()),
        )
        .optional()?
        .is_some();
    if !any {
        return Ok(false);
    }
    let Ok(core) = antenna_proto::from_cbor::<EnvelopeCore>(core) else {
        return Ok(false);
    };
    match &core.body {
        Body::File(offer) => {
            let Ok(m) = antenna_proto::from_cbor::<Manifest>(&offer.manifest.body) else {
                return Ok(false);
            };
            let Some(note) = note_of_file(conn, link, &m.file_id)? else {
                return Ok(false);
            };
            conn.execute(
                "UPDATE note_files SET offer = ?3 WHERE link_id = ?1 AND file_id = ?2",
                params![&link.0[..], &m.file_id[..], &id.0[..]],
            )?;
            if incoming {
                conn.execute(
                    "UPDATE notes SET file_name = ?2, file_size = ?3, file_mime = ?4 \
                     WHERE id = ?1 AND from_link = ?5",
                    params![
                        &note[..],
                        antenna_files::text::escape_visible(&m.name, 300),
                        i64::try_from(m.size).unwrap_or(i64::MAX),
                        m.mime,
                        &link.0[..]
                    ],
                )?;
            }
            hide(conn, id)?;
            Ok(true)
        }
        Body::Receipt(r) if !r.refs.is_empty() => {
            let mut st =
                conn.prepare("SELECT 1 FROM note_files WHERE link_id = ?1 AND offer = ?2")?;
            for re in &r.refs {
                if !st.exists(params![&link.0[..], &re.0[..]])? {
                    return Ok(false);
                }
            }
            hide(conn, id)?;
            Ok(true)
        }
        _ => Ok(false),
    }
}

/// Out of the chat: never listed, never unread.
fn hide(conn: &Connection, id: &MessageId) -> Result<()> {
    conn.execute(
        "UPDATE messages SET hidden = 1, read = 1 WHERE id = ?1",
        params![&id.0[..]],
    )?;
    Ok(())
}

/// The stored message is a note's file offer or a receipt about one, kept out of the chat by [`on_stored`].
pub(crate) fn kept_out(conn: &Connection, link: &LinkId, id: &MessageId) -> Result<bool> {
    let hidden = conn
        .query_row(
            "SELECT hidden FROM messages WHERE id = ?1",
            params![&id.0[..]],
            |r| r.get::<_, i64>(0),
        )
        .optional()?
        .is_some_and(|h| h != 0);
    Ok(hidden
        && conn
            .query_row(
                "SELECT 1 FROM note_files WHERE link_id = ?1 LIMIT 1",
                params![&link.0[..]],
                |_| Ok(()),
            )
            .optional()?
            .is_some())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn db() -> Connection {
        let c = Connection::open_in_memory().unwrap();
        c.execute_batch(
            "CREATE TABLE links(link_id BLOB PRIMARY KEY);
             CREATE TABLE messages(id BLOB PRIMARY KEY, hidden INTEGER NOT NULL DEFAULT 0, read INTEGER NOT NULL DEFAULT 0);",
        )
        .unwrap();
        c.execute_batch(SCHEMA).unwrap();
        c.execute(
            "INSERT INTO links(link_id) VALUES (?1)",
            params![&[1u8; 32][..]],
        )
        .unwrap();
        c
    }

    fn text_note(id: u8, text: &str) -> NoteRow {
        NoteRow {
            seq: 0,
            id: [id; 16],
            ts: 1_790_000_000_000 + u64::from(id),
            from_link: None,
            kind: "text".into(),
            text: Some(text.into()),
            file_name: None,
            file_size: None,
            file_mime: None,
            file_path: None,
            file_id: None,
            synced: 0,
            edited: None,
            reply: None,
        }
    }

    #[test]
    fn notes_list_newest_first_and_search_by_unicode_lower_case() {
        let c = db();
        assert!(insert(&c, &text_note(1, "Buy milk")).unwrap());
        assert!(insert(&c, &text_note(2, "Κάλεσε την Άννα")).unwrap());
        assert!(insert(&c, &text_note(3, "https://example.com/a")).unwrap());
        // The same note again (another way in) is not a second note
        assert!(!insert(&c, &text_note(1, "Buy milk")).unwrap());
        let (all, more) = list(&c, None, None, 10).unwrap();
        assert_eq!(
            all.iter().map(|n| n.id[0]).collect::<Vec<_>>(),
            vec![3, 2, 1]
        );
        assert!(!more);
        let (hit, _) = list(&c, Some("ΆΝΝΑ"), None, 10).unwrap();
        assert_eq!(hit.len(), 1);
        assert_eq!(hit[0].id, [2; 16]);
        let (hit, _) = list(&c, Some("MILK"), None, 10).unwrap();
        assert_eq!(hit[0].id, [1; 16]);
        let (page, more) = list(&c, None, None, 2).unwrap();
        assert_eq!(page.len(), 2);
        assert!(more);
        let (rest, more) = list(&c, None, Some(page[1].seq), 2).unwrap();
        assert_eq!(rest.iter().map(|n| n.id[0]).collect::<Vec<_>>(), vec![1]);
        assert!(!more);
    }

    #[test]
    fn a_note_from_a_device_below_level_5_is_not_kept() {
        let c = db();
        let link = LinkId([1; 32]);
        let body = NoteBody {
            id: [9; 16],
            ts: 1,
            text: Some("hello".into()),
            file: None,
        };
        assert_eq!(apply_peer(&c, &link, 4, &body).unwrap(), None);
        assert!(get(&c, &[9; 16]).unwrap().is_none());
        assert_eq!(apply_peer(&c, &link, 5, &body).unwrap(), Some([9; 16]));
        let n = get(&c, &[9; 16]).unwrap().unwrap();
        assert_eq!(n.from_link, Some(link));
        assert_eq!(n.text.as_deref(), Some("hello"));
        // Again (a resend): nothing new
        assert_eq!(apply_peer(&c, &link, 5, &body).unwrap(), None);
    }

    #[test]
    fn a_file_note_claims_its_offer_and_the_receipts_about_it() {
        let c = db();
        let link = LinkId([1; 32]);
        let body = NoteBody {
            id: [5; 16],
            ts: 1,
            text: None,
            file: Some([6; 16]),
        };
        assert_eq!(apply_peer(&c, &link, 5, &body).unwrap(), Some([5; 16]));
        assert_eq!(note_of_file(&c, &link, &[6; 16]).unwrap(), Some([5; 16]));
        let v = get(&c, &[5; 16]).unwrap().unwrap().view(None, false);
        assert_eq!(v.file.as_ref().unwrap().state, "arriving");
        let v = get(&c, &[5; 16]).unwrap().unwrap().view(None, true);
        assert_eq!(v.file.as_ref().unwrap().state, "held");
        assert!(delete(&c, &[5; 16]).unwrap().is_some());
        assert_eq!(note_of_file(&c, &link, &[6; 16]).unwrap(), None);
    }

    /// D-216: an edit, a quote and a deletion from another own device, whatever the order. Negative control: with the
    /// level check of `apply_change` loosened to 4, the first assertion fails.
    #[test]
    fn a_change_from_another_device_lands_whatever_the_order() {
        use antenna_proto::note::NoteReply;
        let c = db();
        let link = LinkId([1; 32]);
        let edit = |ts: u64, text: &str| NoteChangeBody {
            id: [3; 16],
            ts,
            text: Some(text.into()),
            ..NoteChangeBody::default()
        };
        // Not an own device: nothing
        assert_eq!(apply_change(&c, 4, &edit(5, "x")).unwrap(), None);
        // The edit comes before its note (another device edited a note this one has not got yet)
        assert_eq!(
            apply_change(&c, 5, &edit(10, "Buy oat milk")).unwrap(),
            Some(Changed::Edited([3; 16]))
        );
        let body = NoteBody {
            id: [3; 16],
            ts: 1,
            text: Some("Buy milk".into()),
            file: None,
        };
        assert!(apply_peer(&c, &link, 5, &body).unwrap().is_some());
        let n = get(&c, &[3; 16]).unwrap().unwrap();
        assert_eq!(n.text.as_deref(), Some("Buy oat milk"));
        assert_eq!(n.edited, Some(10));
        // An older edit changes nothing; a newer one wins; the search finds the newest words
        assert_eq!(apply_change(&c, 5, &edit(9, "old")).unwrap(), None);
        assert!(
            apply_change(&c, 5, &edit(11, "Buy rice"))
                .unwrap()
                .is_some()
        );
        let (hit, _) = list(&c, Some("rice"), None, 10).unwrap();
        assert_eq!(hit.len(), 1);
        let (miss, _) = list(&c, Some("oat"), None, 10).unwrap();
        assert!(miss.is_empty());
        // The first quote stays
        let quote = |to: u8| NoteChangeBody {
            id: [3; 16],
            ts: 12,
            reply: Some(NoteReply {
                id: [to; 16],
                snippet: "Passport".into(),
            }),
            ..NoteChangeBody::default()
        };
        assert!(apply_change(&c, 5, &quote(4)).unwrap().is_some());
        assert_eq!(apply_change(&c, 5, &quote(5)).unwrap(), None);
        let n = get(&c, &[3; 16]).unwrap().unwrap();
        assert_eq!(n.reply, Some(([4; 16], "Passport".into())));
        // The deletion removes it, and a copy arriving later (from a third device) is not kept again
        let gone = NoteChangeBody {
            id: [3; 16],
            ts: 13,
            deleted: true,
            ..NoteChangeBody::default()
        };
        let Some(Changed::Deleted(id, Some(row))) = apply_change(&c, 5, &gone).unwrap() else {
            panic!("deleted");
        };
        assert_eq!((id, row.text.as_deref()), ([3; 16], Some("Buy rice")));
        assert!(get(&c, &[3; 16]).unwrap().is_none());
        assert_eq!(apply_change(&c, 5, &gone).unwrap(), None, "once");
        assert_eq!(apply_peer(&c, &LinkId([1; 32]), 5, &body).unwrap(), None);
        assert!(apply_change(&c, 5, &edit(20, "back")).unwrap().is_none());
        assert!(get(&c, &[3; 16]).unwrap().is_none());
    }
}
