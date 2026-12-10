// SPDX-License-Identifier: AGPL-3.0-only
//! Files, photos and videos in group conversations over live links (PROTOCOL §28.5, D-156, D-172; experimental).
//!
//! - **Sending** (`group_send_file`): the file is checked and encrypted **once** (`xfile/0`, §19) into the store of the
//!   first member's link; the same ciphertext (same BLAKE3) is copied into the stores of the other members' links
//!   and offered there, and only then does the one MLS message with the manifest and the secret go out. Nothing is
//!   encrypted per member; the secret exists only inside MLS, so a member removed before the message never has it.
//! - **Receiving**: a member's file becomes an incoming file record of the author's link, at the lower of that link's
//!   level and 3, and then goes the way every received file goes: download verified by bao, the sandboxed check (the picture check,
//!   the camera containers of D-159), quarantine, the owner's accept, the original saved bit-identical. The sender's
//!   size, length and poster become the record's media description (D-165), so the poster path is the link one. A
//!   file whose author is not this node's contact comes from the sequencer at the stranger's level, which takes none
//!   (D-224): no record is made under the sequencer's link.
//! - **Passing on** (the sequencer): for the members it passes the author's frame to, it fetches the ciphertext from
//!   the author once and serves the same bytes to them.
//! - **Serving ends** when the contact answers the offer (its accept or reject receipt), after 14 days (§19), or when
//!   the member is no longer in the group ([`Session::group_prune_serving`]).

use std::sync::{Arc, PoisonError};
use std::time::Duration;

use antenna_proto::control::{GroupFileView, GroupSendFile, GroupSent, code};
use antenna_proto::envelope::{LinkId, MessageId};
use antenna_proto::group::{GroupFile, GroupId};
use antenna_proto::media::{MediaBody, MediaPoster};
use data_encoding::{BASE64, HEXLOWER};

use super::Session;
use crate::error::{Error, Result};
use crate::files::OutRecord;
use crate::groups::{self, files as gf};

/// Tries of the sequencer's fetch from the author before it gives up passing a file on.
const RELAY_TRIES: u32 = 8;

fn hex(b: &[u8]) -> String {
    HEXLOWER.encode(b)
}

/// A poster JPEG and the shown width and height.
type MediaParts = (Option<Vec<u8>>, Option<(u32, u32)>);

/// What the owner's window says about a photo or video it sends, checked like `file_media` (D-165).
fn media_parts(req: &GroupSendFile) -> Result<MediaParts> {
    let poster = match &req.poster_base64 {
        Some(p) => Some(
            BASE64
                .decode(p.as_bytes())
                .map_err(|_| Error::bad_request("poster_base64: not base64"))?,
        ),
        None => None,
    };
    let dims = match (req.width, req.height) {
        (Some(w), Some(h)) => Some((w, h)),
        (None, None) => None,
        _ => return Err(Error::bad_request("width and height go together")),
    };
    if dims.is_some() || poster.is_some() || req.duration_ms.is_some() {
        let (width, height) = dims
            .ok_or_else(|| Error::bad_request("a poster or a length needs the width and height"))?;
        let body = MediaBody {
            file_id: [0; 16],
            width,
            height,
            duration_ms: req.duration_ms,
            poster: poster.clone().map(|jpeg| MediaPoster { jpeg }),
            waveform: None,
            transcript: None,
        };
        if !body.valid() {
            return Err(Error::bad_request(format!(
                "media: width and height 1…{}, a length up to a day, a JPEG poster of at most {} bytes",
                antenna_proto::media::MAX_SIDE,
                antenna_proto::media::MAX_POSTER
            )));
        }
    }
    Ok((poster, dims))
}

/// The view of a group file in a message.
pub(super) fn file_view(f: &GroupFile, link: Option<&LinkId>) -> GroupFileView {
    GroupFileView {
        id: hex(&f.manifest.file_id),
        size: f.manifest.size,
        sender_mime: f.manifest.mime.clone(),
        original: f.original,
        width: f.dims.map(|d| d.0),
        height: f.dims.map(|d| d.1),
        duration_ms: f.duration_ms,
        link_id: link.map(LinkId::to_hex),
    }
}

impl Session {
    /// `group_send_file`: one ciphertext for the whole group.
    pub(crate) async fn group_send_file(self: &Arc<Self>, req: GroupSendFile) -> Result<GroupSent> {
        let f = self.files()?.clone();
        let (file, _canon, default_name) = crate::files::open_for_share(&f, &req.path)?;
        self.group_send_open(req, file, default_name).await
    }

    /// [`Self::group_send_file`] of a file already open (`forward` hands over one it made itself, CONTROL §49).
    pub(crate) async fn group_send_open(
        self: &Arc<Self>,
        req: GroupSendFile,
        file: std::fs::File,
        default_name: String,
    ) -> Result<GroupSent> {
        let g = self.group_id(&req.group)?;
        let (poster, dims) = media_parts(&req)?;
        let links = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            gf::serve_links(&db, &g)?
        };
        let Some(first) = links.first().copied() else {
            return Err(Error::new(
                code::BAD_REQUEST,
                "nobody in this group to send to: invite someone first, or the group is no longer yours to write to",
            ));
        };
        let f = self.files()?.clone();
        let name = req.name.clone().unwrap_or(default_name);
        let row = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            db.link(&first)?
        };
        let out = self.prepare_outgoing(&row, file, &name).await?;
        let blob = out.prepared.blob;
        // No approval path for groups yet (G3): what would need one at any level is refused, never sent
        let r = &out.prepared.report;
        let needs_approval = r.findings.iter().any(|x| x.code.starts_with("secret"))
            || !crate::policy::scan_secrets(&out.prepared.manifest.name).is_empty()
            || matches!(
                r.verdict,
                antenna_files::report::Verdict::Threat | antenna_files::report::Verdict::Failed
            );
        if needs_approval {
            let _ = out.store.blobs.forget_outgoing(blob).await;
            return Err(Error::new(
                code::DENIED,
                "this file would need an approval (a secret, or the check found a threat or failed): groups take no such file yet",
            ));
        }
        // The one ciphertext into every other member's link store
        let mut serving = vec![(first, out.store.clone())];
        for l in &links[1..] {
            let r = async {
                let row = {
                    let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
                    db.link(l)?
                };
                let peer = iroh::PublicKey::from_bytes(&row.peer_endpoint)
                    .map_err(|_| Error::internal("bad peer endpoint in db"))?;
                let st = f.store(l, peer).await?;
                st.blobs.import_copy(&out.store.blobs, blob).await?;
                Ok::<_, Error>(st)
            }
            .await;
            match r {
                Ok(st) => serving.push((*l, st)),
                Err(e) => tracing::warn!(
                    "group: a file was not copied for {}: {}",
                    &l.to_hex()[..8],
                    e.code
                ),
            }
        }
        let m = out.prepared.manifest.clone();
        let file = GroupFile {
            manifest: m.clone(),
            secret: out.prepared.offer.secret,
            original: req.original.unwrap_or(true),
            preview: poster,
            dims,
            duration_ms: req.duration_ms,
        };
        let sent = {
            let mut db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            groups::send_file(&mut db, &g, file, req.forwarded)
        };
        let (id, outs) = match sent {
            Ok(x) => x,
            Err(e) => {
                for (_, st) in &serving {
                    let _ = st.blobs.forget_outgoing(blob).await;
                }
                return Err(e);
            }
        };
        // Served before the message goes, so a member can fetch the moment it reads the message
        let file_id = hex(&m.file_id);
        for (l, st) in &serving {
            if let Err(e) = st.blobs.offer_existing(blob).await {
                tracing::warn!(
                    "group: a file is not served to {}: {}",
                    &l.to_hex()[..8],
                    e.code
                );
                continue;
            }
            let rec = OutRecord {
                blob: *blob.as_bytes(),
                message_id: id.0,
                created_ms: crate::now_ms(),
                size: m.blob_size,
                src_key: [0; 32],
                sha256: Some(out.prepared.sha256),
                agent: None,
                group: Some(g.0),
            };
            if let Err(e) = f.out_save(l, &file_id, &rec) {
                tracing::warn!("files: outgoing record: {e}");
            }
        }
        self.group_out(outs);
        self.group_message_event(&g, &id);
        Ok(GroupSent {
            group_id: hex(&g.0),
            id: id.to_hex(),
            file_id: Some(file_id),
        })
    }

    /// A member's file arrived in a group message `id` (live, or applied after the Welcome). `from`: the link its
    /// frame came over; `relay`: the links this node (the sequencer) passed that frame on to.
    pub(crate) async fn group_file_in(
        self: Arc<Self>,
        g: GroupId,
        id: MessageId,
        from: Option<LinkId>,
        relay: Vec<LinkId>,
    ) {
        let found = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            gf::file_of(&db, &g, &id)
        };
        let Ok(Some((author, own, file))) = found else {
            return;
        };
        if own {
            return;
        }
        if let Some(from) = from
            && !relay.is_empty()
        {
            let authors = {
                let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
                gf::is_authors_link(&db, &g, &author, &from).unwrap_or(false)
            };
            if authors {
                let me = self.clone();
                let file = file.clone();
                tokio::spawn(async move { me.group_relay_file(g, id, file, from, relay).await });
            }
        }
        let src = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            gf::source(&db, &g, &author)
        };
        let Ok(Some(src)) = src else {
            tracing::warn!("group: no link to fetch a member's file over");
            return;
        };
        let Ok(f) = self.files().cloned() else { return };
        let row = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            db.link(&src.link)
        };
        let Ok(row) = row else { return };
        // The author's level, never the link's it comes over (D-224)
        let level = gf::receive_level(&src, row.trust);
        if antenna_files::policy::level_files(level, None).is_none() {
            tracing::info!(
                "group: a member's file is not received: their level {level} takes no files"
            );
            return;
        }
        let folder = self.folder_for(&row);
        let r = {
            let (f, link, file) = (f.clone(), src.link, file.clone());
            tokio::task::spawn_blocking(move || {
                let _g = f.offer_lock.lock().unwrap_or_else(PoisonError::into_inner);
                let pending =
                    f.q.items(&link.0)?
                        .iter()
                        .filter(|i| {
                            !matches!(i.state, antenna_files::quarantine::State::Accepted { .. })
                        })
                        .count();
                if pending >= crate::files::MAX_PENDING {
                    return Err(antenna_files::error::Error::new(
                        antenna_files::error::code::QUOTA,
                        "too many files of this contact are waiting in quarantine",
                    ));
                }
                let used = f.q.volume_since(
                    &link.0,
                    crate::now_ms().saturating_sub(crate::files::DAY_MS),
                );
                f.q.offer_group(
                    &link.0,
                    &folder,
                    level,
                    &file.manifest,
                    &file.secret,
                    used,
                    id.0,
                )
            })
            .await
            .unwrap_or_else(|_| Err(antenna_files::error::Error::internal("offer task")))
        };
        let item = match r {
            Ok(item) => item,
            Err(e) => {
                tracing::info!(
                    "group: a member's file is refused: {} (via {})",
                    e.code,
                    &src.link.to_hex()[..8]
                );
                return;
            }
        };
        // The sender's size, length and poster: the record's media description, as a `media/0` one (D-165)
        if let Some((width, height)) = file.dims {
            let body = MediaBody {
                file_id: file.manifest.file_id,
                width,
                height,
                duration_ms: file.duration_ms,
                poster: file.preview.clone().map(|jpeg| MediaPoster { jpeg }),
                waveform: None,
                transcript: None,
            };
            if body.valid() {
                let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
                if let Err(e) =
                    crate::media_info::apply_peer(db.conn(), &src.link, &body, 1, crate::now_ms())
                {
                    tracing::debug!("group: a file's description was not kept: {}", e.code);
                }
            }
        }
        self.emit_file(&src.link, self.file_info(&item, &row.label));
        self.download_and_check(src.link, item.id).await;
    }

    /// The sequencer passes a member's file on to the members it passed the frame to: it fetches the ciphertext from
    /// the author once, verified by bao, and serves the same bytes over each of their links. Bounded by the author's
    /// level like a file the sequencer receives itself.
    async fn group_relay_file(
        self: Arc<Self>,
        g: GroupId,
        id: MessageId,
        file: GroupFile,
        from: LinkId,
        targets: Vec<LinkId>,
    ) {
        let Ok(f) = self.files().cloned() else { return };
        let from_row = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            db.link(&from)
        };
        let Ok(from_row) = from_row else { return };
        let m = &file.manifest;
        if let Err(e) =
            antenna_files::policy::admit(gf::file_level(from_row.trust), m.size, 0, None)
        {
            tracing::info!("group: a member's file is not passed on: {}", e.code);
            return;
        }
        let hash = iroh_blobs::Hash::from_bytes(m.blob);
        let file_id = hex(&m.file_id);
        let tag = format!("relay-{file_id}");
        let mut stores = Vec::new();
        for l in &targets {
            let row = {
                let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
                db.link(l)
            };
            let Ok(row) = row else { continue };
            let Ok(peer) = iroh::PublicKey::from_bytes(&row.peer_endpoint) else {
                continue;
            };
            match f.store(l, peer).await {
                Ok(st) => stores.push((*l, st)),
                Err(e) => tracing::warn!("files: store: {e}"),
            }
        }
        let Some((_, first)) = stores.first().cloned() else {
            return;
        };
        let mut pause = Duration::from_secs(1);
        let mut fetched = false;
        for _ in 0..RELAY_TRIES {
            if self.is_closed() {
                return;
            }
            let conn = match self.rt(&from) {
                Ok(rt) => rt.shared.blob_conn().await,
                Err(e) => Err(e),
            };
            let r = match conn {
                Ok(conn) => {
                    let r = first
                        .blobs
                        .fetch(conn.clone(), hash, m.blob_size, &tag, |_| {})
                        .await
                        .map_err(Error::from);
                    conn.close(0u32.into(), b"");
                    r
                }
                Err(e) => Err(e),
            };
            match r {
                Ok(_) => {
                    fetched = true;
                    break;
                }
                Err(e) if e.code == antenna_files::error::code::CORRUPT => {
                    tracing::warn!("group: the author served another blob: not passed on");
                    return;
                }
                Err(_) => {
                    tokio::time::sleep(pause).await;
                    pause = (pause * 2).min(Duration::from_secs(60));
                }
            }
        }
        if !fetched {
            tracing::info!("group: a member's file could not be fetched to pass on");
            return;
        }
        for (i, (l, st)) in stores.iter().enumerate() {
            if i > 0
                && let Err(e) = st.blobs.import_copy(&first.blobs, hash).await
            {
                tracing::warn!(
                    "group: a file was not copied for {}: {}",
                    &l.to_hex()[..8],
                    e.code
                );
                continue;
            }
            if let Err(e) = st.blobs.offer_existing(hash).await {
                tracing::warn!(
                    "group: a file is not served to {}: {}",
                    &l.to_hex()[..8],
                    e.code
                );
                continue;
            }
            let rec = OutRecord {
                blob: m.blob,
                message_id: id.0,
                created_ms: crate::now_ms(),
                size: m.blob_size,
                src_key: [0; 32],
                sha256: None,
                agent: None,
                group: Some(g.0),
            };
            if let Err(e) = f.out_save(l, &file_id, &rec) {
                tracing::warn!("files: outgoing record: {e}");
            }
        }
        // The copy is served under `out/` now; the fetch's own tag goes
        let _ = first.blobs.forget_incoming(hash, &tag).await;
    }

    /// Stops serving a group's files over links that are no longer bound to a member of its current epoch (a member
    /// was removed or left, or this node is out). Runs after every membership change.
    pub(crate) async fn group_prune_serving(self: Arc<Self>, g: GroupId) {
        let Ok(f) = self.files().cloned() else { return };
        let (keep, rows) = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            (
                gf::serve_links(&db, &g).unwrap_or_default(),
                db.links().unwrap_or_default(),
            )
        };
        for row in rows {
            if keep.contains(&row.link_id) {
                continue;
            }
            let recs: Vec<_> = f
                .out_list(&row.link_id)
                .into_iter()
                .filter(|(_, r)| r.group == Some(g.0))
                .collect();
            if recs.is_empty() {
                continue;
            }
            let Ok(peer) = iroh::PublicKey::from_bytes(&row.peer_endpoint) else {
                continue;
            };
            let Ok(st) = f.store(&row.link_id, peer).await else {
                continue;
            };
            for (p, r) in recs {
                f.out_forget(&st, &p, &r).await;
            }
        }
    }
}
