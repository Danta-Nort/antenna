// SPDX-License-Identifier: AGPL-3.0-only
//! Note to Self on this node (`docs/CONTROL.md` §46, `docs/PROTOCOL.md` §33, D-196; experimental): the owner's
//! `notes`, `note_add`, `note_file` and `note_delete`, the `note` event, and how a note reaches the owner's own devices.
//!
//! The owner's own devices are the contacts held at level 5 here (D-99) whose nodes announced `note/0`. A note goes to
//! each as a `control` / `note` message of that link; a note's file as the file offer that follows it, encrypted for
//! that link like any file (PROTOCOL §19), through the contact's mailbox (D-187). On the other device the file is saved
//! into its note's folder, never into the link's folder, and no agent is told (a note is the owner's own). Nothing is
//! relayed: a device gets the notes of the devices it is linked with at level 5.
//!
//! A note's edit, the note it answers and its deletion (`note_edit`, `note_add.reply_to`, `note_delete`; D-216) go the
//! same way as a `control` / `note_change` message to each own device whose node announced `note-change/0`. An own
//! device with only `note/0` gets none of them: it keeps showing the note as written.

use std::path::{Path, PathBuf};
use std::sync::{Arc, PoisonError};

use antenna_proto::{
    Body, LinkId, MessageType,
    control::{NoteEventBody, NoteReplyView, NoteView, NotesReply, NotesReq, code},
    note::{NoteBody, NoteChangeBody, NoteReply},
};
use data_encoding::HEXLOWER;

use super::{LinkShared, NodeEvent, Session};
use crate::{
    addressing::Addr,
    error::{Error, Result},
    notes::{self, NOTES_DIR, NoteRow},
    store::LinkRow,
};

/// `notes` without a limit, and the most it returns.
const NOTES_DEFAULT: u32 = 200;
const NOTES_MAX: u32 = 1000;

/// A note's ID from its hex.
fn note_id(id: &str) -> Result<[u8; 16]> {
    HEXLOWER
        .decode(id.trim().to_ascii_lowercase().as_bytes())
        .ok()
        .and_then(|b| <[u8; 16]>::try_from(b).ok())
        .ok_or_else(|| Error::bad_request("note id: 32 hex characters"))
}

impl LinkShared {
    /// A note from another own device was stored (live or resent): the owner's windows read the list again.
    pub(crate) fn note_arrived(&self, id: &[u8; 16]) {
        let _ = self.events.send(NodeEvent::Note(Box::new(NoteEventBody {
            change: "added".into(),
            id: HEXLOWER.encode(id),
            note: None,
        })));
    }

    /// A note change from another own device was stored (live or resent, D-216): a deleted note's file folder goes, and
    /// the owner's windows hear it (`edited`: read the list again; `deleted`: drop it).
    pub(crate) fn note_changed(&self, c: &notes::Changed) {
        let (change, id) = match c {
            notes::Changed::Edited(id) => ("edited", id),
            notes::Changed::Deleted(id, row) => {
                if let Some(dir) = row.as_deref().and_then(note_file_dir) {
                    let _ = std::fs::remove_dir_all(dir);
                }
                ("deleted", id)
            }
        };
        let _ = self.events.send(NodeEvent::Note(Box::new(NoteEventBody {
            change: change.into(),
            id: HEXLOWER.encode(id),
            note: None,
        })));
    }

    /// This link is to one of the owner's own devices that takes notes now: level 5 here, `note/0` there, and
    /// nothing stops sending.
    fn takes_notes(&self) -> bool {
        self.trust.load(std::sync::atomic::Ordering::SeqCst) >= 5
            && self.peer_supports_note()
            && !self.held()
            && self.send_block().is_none()
            && self.closeness() != antenna_proto::closeness::Closeness::Blocked
    }

    /// An own device that takes notes and their changes (`note-change/0`, D-216).
    fn takes_note_changes(&self) -> bool {
        self.takes_notes() && self.peer_supports_note_change()
    }
}

/// The folder a note's file lives in, `<data>/notes/<id>/`, from its stored path: only when the path really is that
/// (the folder is named by the note's ID inside `notes`), so a deletion never removes anything else.
fn note_file_dir(n: &NoteRow) -> Option<PathBuf> {
    let dir = Path::new(n.file_path.as_deref()?).parent()?;
    let named = dir.file_name()?.to_str()? == HEXLOWER.encode(&n.id);
    let inside = dir.parent()?.file_name()?.to_str()? == NOTES_DIR;
    (named && inside).then(|| dir.to_path_buf())
}

impl Session {
    /// The folder of one note's file.
    fn note_dir(&self, id: &[u8; 16]) -> PathBuf {
        self.cfg.data_dir.join(NOTES_DIR).join(HEXLOWER.encode(id))
    }

    /// The running links of the owner's own devices that take notes now.
    fn note_devices(&self) -> Vec<Arc<LinkShared>> {
        self.running_links()
            .into_iter()
            .map(|rt| rt.shared.clone())
            .filter(|sh| sh.takes_notes())
            .collect()
    }

    /// A stored note as the owner sees it: the device it came from by its label, and whether this device's check
    /// held its file.
    fn note_view(&self, n: &NoteRow) -> NoteView {
        let from = n.from_link.map(|l| {
            self.db
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .link(&l)
                .map(|r| r.label)
                .unwrap_or_default()
        });
        // The file's record here, for a note from another own device: whether the check held it, and the length it
        // read from a voice or video message's container (D-218)
        let item = match (n.from_link, n.file_id) {
            (Some(l), Some(f)) => self
                .files()
                .ok()
                .and_then(|files| files.q.get(&l.0, &HEXLOWER.encode(&f)).ok()),
            _ => None,
        };
        let held = n.file_path.is_none() && item.as_ref().is_some_and(|it| it.held.is_some());
        let mut v = n.view(from, held);
        if let Some(file) = v.file.as_mut() {
            file.duration_ms = item
                .as_ref()
                .and_then(|it| it.report.as_ref())
                .and_then(|r| r.duration_ms);
        }
        v.reply = n.reply.as_ref().map(|(to, sent)| {
            let here = {
                let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
                notes::get(db.conn(), to).ok().flatten()
            };
            NoteReplyView {
                id: HEXLOWER.encode(to),
                snippet: here
                    .as_ref()
                    .and_then(|h| h.text.clone().or_else(|| h.file_name.clone()))
                    .map_or_else(
                        || sent.clone(),
                        |w| antenna_proto::msgaction::snippet_of(&w),
                    ),
                found: here.is_some(),
            }
        });
        v
    }

    fn emit_note(&self, change: &str, id: &[u8; 16], note: Option<NoteView>) {
        let _ = self.events.send(NodeEvent::Note(Box::new(NoteEventBody {
            change: change.into(),
            id: HEXLOWER.encode(id),
            note,
        })));
    }

    /// `notes`.
    pub async fn notes_list(&self, req: &NotesReq) -> Result<NotesReply> {
        let limit = req.limit.unwrap_or(NOTES_DEFAULT).clamp(1, NOTES_MAX) as usize;
        let (rows, more) = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            notes::list(db.conn(), req.query.as_deref(), req.before, limit)?
        };
        let mut views: Vec<NoteView> = rows.iter().map(|n| self.note_view(n)).collect();
        views.reverse();
        Ok(NotesReply {
            notes: views,
            more,
            devices: u32::try_from(self.note_devices().len()).unwrap_or(u32::MAX),
            changes: true,
        })
    }

    /// `note_add`: kept here, then sent to every own device that takes notes. A secret in it goes without asking, as
    /// to any level-5 contact, and the audit log of each link keeps what the scanner found (D-99). `reply_to`: the note
    /// it answers, quoted on every own device that takes note changes (D-216).
    pub async fn note_add(&self, text: &str, reply_to: Option<&str>) -> Result<NoteView> {
        super::check_text(text)?;
        let reply = reply_to.map(|r| self.quote_of(r)).transpose()?;
        let id = crate::crypto::random::<16>();
        let mut row = NoteRow {
            seq: 0,
            id,
            ts: crate::now_ms(),
            from_link: None,
            kind: "text".into(),
            text: Some(text.to_string()),
            file_name: None,
            file_size: None,
            file_mime: None,
            file_path: None,
            file_id: None,
            synced: 0,
            edited: None,
            reply: None,
        };
        {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            notes::insert(db.conn(), &row)?;
            if let Some(r) = &reply {
                notes::set_reply(db.conn(), &id, &r.id, &r.snippet)?;
            }
        }
        let secrets: Vec<String> = crate::policy::scan_secrets(text)
            .into_iter()
            .map(|k| format!("secret:{k}"))
            .collect();
        let mut synced = 0u32;
        for sh in self.note_devices() {
            if !secrets.is_empty()
                && let Ok(r) = self.find_link(&sh.link_id.to_hex())
            {
                self.waive_level_5(&r, r.trust, "owner", "note", secrets.clone());
            }
            let body = Body::Note(NoteBody {
                id,
                ts: row.ts,
                text: Some(text.to_string()),
                file: None,
            });
            if self.send_note_body(&sh, body).await {
                synced += 1;
                // The quote follows the note in the same link, to a device that takes it
                if let Some(r) = reply.clone().filter(|_| sh.takes_note_changes()) {
                    let change = Body::NoteChange(NoteChangeBody {
                        id,
                        ts: row.ts,
                        reply: Some(r),
                        ..NoteChangeBody::default()
                    });
                    self.send_note_body(&sh, change).await;
                }
            }
        }
        self.finish_note(&mut row, synced)
    }

    /// The quote of note `to` (hex) for a note that answers it: its start as this device has it.
    fn quote_of(&self, to: &str) -> Result<NoteReply> {
        let to = note_id(to)?;
        let n = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            notes::get(db.conn(), &to)?
        };
        let n = n.ok_or_else(|| Error::new(code::NOT_FOUND, "no such note to answer"))?;
        let words = n.text.or(n.file_name).unwrap_or_default();
        Ok(NoteReply {
            id: to,
            snippet: antenna_proto::msgaction::snippet_of(&words),
        })
    }

    /// `note_edit` (D-216): a note's new words and/or the note it answers (when it has none yet), kept here and sent to
    /// every own device that takes note changes. Any note of the owner's may be edited, from whichever device it came,
    /// with no time limit: nobody else reads it. Only a text note has words to edit.
    pub async fn note_edit(
        &self,
        id: &str,
        text: Option<&str>,
        reply_to: Option<&str>,
    ) -> Result<NoteView> {
        let id = note_id(id)?;
        if text.is_none() && reply_to.is_none() {
            return Err(Error::bad_request(
                "note_edit: the new text or the note it answers",
            ));
        }
        if let Some(t) = text {
            super::check_text(t)?;
        }
        let reply = reply_to.map(|r| self.quote_of(r)).transpose()?;
        if reply.as_ref().is_some_and(|r| r.id == id) {
            return Err(Error::bad_request("a note does not answer itself"));
        }
        let ts = crate::now_ms();
        let (row, changed) = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            let Some(n) = notes::get(db.conn(), &id)? else {
                return Err(Error::new(code::NOT_FOUND, "no such note"));
            };
            if text.is_some() && n.kind != "text" {
                return Err(Error::bad_request("only a text note has words to edit"));
            }
            // A clock behind the last edit's still makes this the newest
            let ts = n.edited.map_or(ts, |e| ts.max(e.saturating_add(1)));
            let mut changed = false;
            if let Some(t) = text {
                changed |= notes::set_edit(db.conn(), &id, ts, t)?;
            }
            if let Some(r) = &reply {
                changed |= notes::set_reply(db.conn(), &id, &r.id, &r.snippet)?;
            }
            (
                notes::get(db.conn(), &id)?.unwrap_or(n),
                changed.then_some(ts),
            )
        };
        if let Some(ts) = changed {
            let body = NoteChangeBody {
                id,
                ts,
                text: text.map(str::to_string),
                reply,
                deleted: false,
            };
            if let Some(t) = text {
                self.note_secrets_waived(t);
            }
            for sh in self.note_devices() {
                if sh.takes_note_changes() {
                    self.send_note_body(&sh, Body::NoteChange(body.clone()))
                        .await;
                }
            }
        }
        let view = self.note_view(&row);
        self.emit_note("edited", &id, Some(view.clone()));
        Ok(view)
    }

    /// A secret in a note's words goes to the own devices without asking, as to any level-5 contact; each link's audit
    /// log keeps what the scanner found (D-99).
    fn note_secrets_waived(&self, text: &str) {
        let secrets: Vec<String> = crate::policy::scan_secrets(text)
            .into_iter()
            .map(|k| format!("secret:{k}"))
            .collect();
        if secrets.is_empty() {
            return;
        }
        for sh in self.note_devices() {
            if sh.takes_note_changes()
                && let Ok(r) = self.find_link(&sh.link_id.to_hex())
            {
                self.waive_level_5(&r, r.trust, "owner", "note", secrets.clone());
            }
        }
    }

    /// `note_file`: the daemon's own copy in the note's folder (the source may be a temporary file), without a check
    /// or an accept, since it is the owner's own; then offered to every own device that takes notes.
    pub async fn note_file(&self, path: &str, name: Option<&str>) -> Result<NoteView> {
        let f = self.files()?.clone();
        let (mut src, _canon, default_name) = crate::files::open_for_share(&f, path)?;
        let name = name
            .map(str::trim)
            .filter(|n| !n.is_empty())
            .map(str::to_string)
            .unwrap_or(default_name);
        let name = safe_name(&name)?;
        let id = crate::crypto::random::<16>();
        let dir = self.note_dir(&id);
        let dest = dir.join(&name);
        let size = {
            use crate::owner_only::OwnerOnly;
            std::fs::DirBuilder::new()
                .recursive(true)
                .owner_only()
                .create(&dir)?;
            let mut o = std::fs::OpenOptions::new();
            o.write(true).create_new(true).owner_only();
            let mut out = o.open(&dest)?;
            let n = std::io::copy(&mut src, &mut out)?;
            out.sync_all()?;
            n
        };
        let mime = sniff_mime(&dest);
        let mut row = NoteRow {
            seq: 0,
            id,
            ts: crate::now_ms(),
            from_link: None,
            kind: "file".into(),
            text: None,
            file_name: Some(name.clone()),
            file_size: Some(size),
            file_mime: Some(mime),
            file_path: Some(dest.to_string_lossy().into_owned()),
            file_id: None,
            synced: 0,
            edited: None,
            reply: None,
        };
        {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            if let Err(e) = notes::insert(db.conn(), &row) {
                drop(db);
                let _ = std::fs::remove_dir_all(&dir);
                return Err(e);
            }
        }
        let mut synced = 0u32;
        for sh in self.note_devices() {
            match self.offer_note_file(&sh, (&id, row.ts), &dest, &name).await {
                Ok(()) => synced += 1,
                Err(e) => tracing::info!("link {}: a note's file: {}", sh.short(), e.code),
            }
        }
        self.finish_note(&mut row, synced)
    }

    /// The count of devices is kept, the owner's windows are told, and the note comes back as stored.
    fn finish_note(&self, row: &mut NoteRow, synced: u32) -> Result<NoteView> {
        let stored = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            if synced > 0 {
                notes::set_synced(db.conn(), &row.id, synced)?;
            }
            notes::get(db.conn(), &row.id)?
        };
        if let Some(s) = stored {
            *row = s;
        }
        let view = self.note_view(row);
        self.emit_note("added", &row.id, Some(view.clone()));
        Ok(view)
    }

    /// One `note` control message on the link, queued for delivery (through the contact's mailbox first, D-189).
    async fn send_note_body(&self, sh: &Arc<LinkShared>, body: Body) -> bool {
        let me = sh.clone();
        let r = tokio::task::spawn_blocking(move || me.append(MessageType::Control, body)).await;
        match r {
            Ok(Ok(_)) => {
                sh.want_dial();
                sh.mbx_own_action();
                sh.kick.notify_one();
                true
            }
            Ok(Err(e)) => {
                tracing::info!("link {}: a note: {}", sh.short(), e.code);
                false
            }
            Err(e) => {
                tracing::warn!("link {}: a note: {e}", sh.short());
                false
            }
        }
    }

    /// A note's file to one own device: encrypted for that link, the `note` naming its `file_id` first, then the offer.
    async fn offer_note_file(
        &self,
        sh: &Arc<LinkShared>,
        (id, ts): (&[u8; 16], u64),
        path: &Path,
        name: &str,
    ) -> Result<()> {
        let row: LinkRow = self.find_link(&sh.link_id.to_hex())?;
        // The daemon's own copy in its data folder: opened here, not through `open_for_share`, which keeps the data
        // folder's files from ever being shared on purpose
        let file = std::fs::File::open(path)?;
        let out = self.prepare_outgoing(&row, file, name).await?;
        let reasons = Self::outgoing_reasons(&out, row.trust);
        let kept = self.waive_level_5(&row, row.trust, "owner", "note_file", reasons);
        if !kept.is_empty() {
            let _ = out.store.blobs.forget_outgoing(out.prepared.blob).await;
            return Err(Error::new(
                code::DENIED,
                "the note's file needs the owner's approval",
            ));
        }
        let file_id = out.prepared.manifest.file_id;
        {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            notes::claim_file(db.conn(), &sh.link_id, &file_id, id)?;
        }
        let body = Body::Note(NoteBody {
            id: *id,
            ts,
            text: None,
            file: Some(file_id),
        });
        if !self.send_note_body(sh, body).await {
            let _ = out.store.blobs.forget_outgoing(out.prepared.blob).await;
            return Err(Error::internal("the note did not go"));
        }
        self.send_outgoing(&row, out, &Addr::default()).await?;
        Ok(())
    }

    /// `note_delete`: the note and this device's copy of its file go, here and on every own device that takes note
    /// changes (D-216); an own device with only `note/0` keeps its copy.
    pub async fn note_delete(&self, id: &str) -> Result<NoteView> {
        let id = note_id(id)?;
        let gone = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            notes::delete(db.conn(), &id)?
        };
        let Some(n) = gone else {
            return Err(Error::new(code::NOT_FOUND, "no such note"));
        };
        let view = self.note_view(&n);
        let dir = self.note_dir(&id);
        if dir.is_dir() {
            let _ = std::fs::remove_dir_all(&dir);
        }
        let body = NoteChangeBody {
            id,
            ts: crate::now_ms(),
            deleted: true,
            ..NoteChangeBody::default()
        };
        for sh in self.note_devices() {
            if sh.takes_note_changes() {
                self.send_note_body(&sh, Body::NoteChange(body.clone()))
                    .await;
            }
        }
        self.emit_note("deleted", &id, None);
        Ok(view)
    }

    /// The offer `file_id` on `link` carries a note's file: that note.
    pub(crate) fn note_of_file(&self, link: &LinkId, file_id: &[u8; 16]) -> Option<[u8; 16]> {
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        notes::note_of_file(db.conn(), link, file_id).ok().flatten()
    }

    /// A note's file from another own device passed the check (the file pipeline, at level 5): saved into the note's
    /// folder under its offered name, with the accept's receipts to the sender, and no agent told. A file the rules
    /// hold never comes here; it waits in Files for the owner like any other.
    pub(crate) async fn accept_note_file(
        &self,
        item: &antenna_files::quarantine::Item,
        row: &LinkRow,
        note: &[u8; 16],
    ) -> Result<()> {
        let f = self.files()?.clone();
        let dir = self.note_dir(note);
        {
            use crate::owner_only::OwnerOnly;
            std::fs::DirBuilder::new()
                .recursive(true)
                .owner_only()
                .create(&dir)?;
        }
        let peer = iroh::PublicKey::from_bytes(&row.peer_endpoint)
            .map_err(|_| Error::internal("bad peer endpoint in db"))?;
        let store = f.store(&row.link_id, peer).await?;
        let allow = self.file_allow(&row.link_id);
        let name = safe_name(&item.manifest.name).unwrap_or_else(|_| "file".into());
        let acc =
            f.q.accept_to(
                &row.link_id.0,
                &item.id,
                &store.blobs,
                row.trust,
                &antenna_files::policy::Acceptor::Owner,
                &dir,
                &name,
                &allow,
            )
            .await?;
        let path = dir.join(&acc.name);
        {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            notes::set_path(db.conn(), note, &path.to_string_lossy())?;
        }
        let item = f.q.get(&row.link_id.0, &item.id)?;
        let refs: Vec<antenna_proto::MessageId> = item
            .message_id
            .map(antenna_proto::MessageId)
            .into_iter()
            .collect();
        self.receipt(
            &row.link_id,
            "owner",
            "accept_file",
            crate::approvals::ALLOWED_AT_5,
            &format!("{} bytes into a note to self", acc.size),
            refs.first(),
            None,
        );
        self.dag_receipt_numbered(&row.link_id, "owner", "accept_file", "accepted", &refs, 0);
        self.emit_file(&row.link_id, self.file_info(&item, &row.label));
        let stored = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            notes::get(db.conn(), note)?
        };
        let view = stored.map(|n| self.note_view(&n));
        self.emit_note("file", note, view);
        Ok(())
    }
}

/// A file name to keep: its last path component, without control characters, not empty, not `.` or `..`, at most 255
/// bytes (cut at a character boundary, the extension kept when it fits).
fn safe_name(name: &str) -> Result<String> {
    let base = name.rsplit(['/', '\\']).next().unwrap_or("");
    let clean: String = base.chars().filter(|c| !c.is_control()).collect();
    let clean = clean.trim().to_string();
    if clean.is_empty() || clean == "." || clean == ".." {
        return Err(Error::bad_request("the file needs a name"));
    }
    if clean.len() <= 255 {
        return Ok(clean);
    }
    let (stem, ext) = match clean.rfind('.') {
        Some(i) if clean.len() - i <= 16 => clean.split_at(i),
        _ => (clean.as_str(), ""),
    };
    let mut cut = 255 - ext.len();
    while !stem.is_char_boundary(cut) {
        cut -= 1;
    }
    Ok(format!("{}{ext}", &stem[..cut]))
}

/// The content's type by its first bytes (the same sniffing the check starts with); never parsed further.
fn sniff_mime(path: &Path) -> String {
    use std::io::Read;
    let mut head = vec![0u8; 4096];
    let n = std::fs::File::open(path)
        .and_then(|mut f| f.read(&mut head))
        .unwrap_or(0);
    head.truncate(n);
    antenna_files::detect::sniff(&head).mime().to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn names_are_kept_safe() {
        assert_eq!(safe_name("photo.jpg").unwrap(), "photo.jpg");
        assert_eq!(safe_name("../../etc/passwd").unwrap(), "passwd");
        assert_eq!(safe_name("a\\b\\c.txt").unwrap(), "c.txt");
        assert_eq!(safe_name("bad\u{7}name.txt").unwrap(), "badname.txt");
        assert!(safe_name("..").is_err());
        assert!(safe_name("dir/").is_err());
        let long = format!("{}.jpeg", "é".repeat(200));
        let s = safe_name(&long).unwrap();
        assert!(s.len() <= 255 && s.ends_with(".jpeg"), "{s}");
    }

    #[test]
    fn note_ids_are_32_hex() {
        assert_eq!(note_id(&"ab".repeat(16)).unwrap(), [0xab; 16]);
        assert!(note_id("abcd").is_err());
        assert!(note_id(&"zz".repeat(16)).is_err());
    }
}
