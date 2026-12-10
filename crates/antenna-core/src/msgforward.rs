// SPDX-License-Identifier: AGPL-3.0-only
//! Forwarding a message to another chat (`docs/CONTROL.md` §49, `docs/PROTOCOL.md` §34, D-215).
//!
//! A forward is a new message of the target chat with the source's content and the forward mark, sent the way any
//! message of that chat is sent: a text through `send` (the secret scanner and its approval included) or `group_send`,
//! a file through the file path of that chat (checked in the sandbox, encrypted anew for the target, PROTOCOL §19 and
//! §28.5). Nothing says who wrote the original. A file is taken from what this node keeps: a received file from where
//! the owner saved it, or, not saved, from the node's own encrypted copy once its check passed it clean (D-216: a file
//! still arriving or being checked answers `file_not_ready`, a held or not clean one `file_held`); a sent one from its
//! own encrypted copy while the node still serves it. When none is here the forward is refused (`not_found`), never
//! sent without its content. A photo, video or voice message keeps what the contact said it looks like (its size,
//! length, the poster this node's check rebuilt, a waveform), so the receiver draws it before it arrives.

use std::io::{Seek, SeekFrom, Write};
use std::path::Path;
use std::sync::{Arc, PoisonError};
use std::time::Duration;

use antenna_files::crypt::{FileSecret, StreamDecryptor};
use antenna_proto::{
    Body, LinkId, MessageId,
    control::{ForwardedReply, GroupSendFile, code},
    envelope::EnvelopeCore,
    group::{GroupBody, GroupId},
};
use data_encoding::{BASE64, HEXLOWER};
use rusqlite::{OptionalExtension, params};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

use crate::{
    addressing::AddrReq,
    error::{Error, Result},
    msgactions::{Chat, parse_id},
    node::Session,
};

/// What is forwarded.
enum Source {
    /// A text (its newest version).
    Text(String),
    /// A file: open at its start, with the name it had and what it looks like.
    File(std::fs::File, String, Look),
}

/// What a forwarded photo, video or voice message looks like, as this node knows it of the source (D-216): the
/// contact's description of a received file (PROTOCOL §27) with the poster this node's check rebuilt, or a group file's
/// own size and length (§28.5). Empty when nothing is known: the receiver's check draws it then.
#[derive(Debug, Default, Clone)]
struct Look {
    width: u32,
    height: u32,
    duration_ms: Option<u64>,
    poster: Option<Vec<u8>>,
    waveform: Option<Vec<u8>>,
}

/// How a file of this node is found: a received one by its quarantine record, a sent one by its outgoing record.
enum FileRef {
    /// Received over `link` in message `id`.
    In(LinkId),
    /// Sent over one of `links` in message `id`, encrypted with `secret`.
    Out(Vec<LinkId>, [u8; 32]),
}

impl Session {
    /// `forward` (CONTROL §49): `id` of the chat `from` to the chat `to`. A text with a secret answers
    /// `approval_required` as `send` does; once approved, the owner sends it as a new message.
    pub(crate) async fn forward(
        self: &Arc<Self>,
        from: Chat,
        id: &str,
        to: Chat,
    ) -> Result<ForwardedReply> {
        let mid = parse_id(id)?;
        // The target first: a mistyped one costs nothing
        if let Chat::Contact(c) = &to {
            self.find_link(c)?;
        }
        if let Chat::Group(g) = &to {
            self.group_id(g)?;
        }
        let src = self.forward_source(&from, &mid).await?;
        match (src, to) {
            (Source::Text(t), Chat::Contact(c)) => {
                let req = AddrReq {
                    fwd: true,
                    ..AddrReq::default()
                };
                let sent = self
                    .owner_send(&c, &t, Duration::ZERO, None, &req, false)
                    .await?;
                let row = self.find_link(&c)?;
                Ok(ForwardedReply {
                    id: sent.id,
                    contact: Some(row.label),
                    group: None,
                })
            }
            (Source::Text(t), Chat::Group(g)) => {
                let sent = self.group_send_marked(&g, &t, None, true)?;
                Ok(ForwardedReply {
                    id: sent.id,
                    contact: None,
                    group: Some(sent.group_id),
                })
            }
            (Source::File(file, name, look), Chat::Contact(c)) => {
                let row = self.find_link(&c)?;
                if row.trust <= 1 {
                    return Err(Error::new(code::DENIED, "trust level 1 exchanges no files"));
                }
                let out = self.prepare_outgoing(&row, file, &name).await?;
                let mut reasons: Vec<String> = Self::outgoing_reasons(&out, row.trust)
                    .into_iter()
                    .filter(|r| r.starts_with("secret"))
                    .collect();
                reasons.extend(
                    crate::policy::scan_secrets(&out.prepared.manifest.name)
                        .into_iter()
                        .map(|k| format!("secret_in_name:{k}")),
                );
                let reasons = self.waive_level_5(&row, row.trust, "owner", "share_file", reasons);
                if !reasons.is_empty() {
                    let _ = out.store.blobs.forget_outgoing(out.prepared.blob).await;
                    return Err(Error::new(
                        code::FORBIDDEN,
                        "this file holds what looks like a secret: send it from its folder, where you can approve it",
                    ));
                }
                let addr = crate::addressing::Addr {
                    fwd: true,
                    ..crate::addressing::Addr::default()
                };
                let info = self.send_outgoing(&row, out, &addr).await?;
                self.describe_forwarded(&info.id, look).await;
                Ok(ForwardedReply {
                    id: info.message_id.unwrap_or_default(),
                    contact: Some(row.label),
                    group: None,
                })
            }
            (Source::File(file, name, look), Chat::Group(g)) => {
                // A group file carries its size, length and poster itself; they go only with a width and height
                let sized = look.width > 0 && look.height > 0;
                let req = GroupSendFile {
                    group: g,
                    path: String::new(),
                    name: Some(name.clone()),
                    original: None,
                    width: sized.then_some(look.width),
                    height: sized.then_some(look.height),
                    duration_ms: look.duration_ms.filter(|_| sized),
                    poster_base64: look.poster.filter(|_| sized).map(|p| BASE64.encode(&p)),
                    forwarded: true,
                };
                let sent = self.group_send_open(req, file, name).await?;
                Ok(ForwardedReply {
                    id: sent.id,
                    contact: None,
                    group: Some(sent.group_id),
                })
            }
        }
    }

    /// The content of message `mid` of chat `from`, as this node has it now.
    async fn forward_source(self: &Arc<Self>, from: &Chat, mid: &MessageId) -> Result<Source> {
        let gone = || {
            Error::new(
                code::NOT_FOUND,
                "no text, photo or file with this ID in the chat",
            )
        };
        let (file, name, mut look) = match from {
            Chat::Contact(c) => {
                let row = self.find_link(c)?;
                let (direction, core, shown) = {
                    let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
                    let m: Option<(String, Vec<u8>)> = db
                        .conn()
                        .query_row(
                            "SELECT direction, core FROM messages WHERE link_id = ?1 AND id = ?2 AND hidden = 0
                             AND kind IN ('text', 'file')",
                            params![&row.link_id.0[..], &mid.0[..]],
                            |r| Ok((r.get(0)?, r.get(1)?)),
                        )
                        .optional()?;
                    let Some((d, c)) = m else { return Err(gone()) };
                    (
                        d,
                        c,
                        crate::msgactions::link_shown(db.conn(), &row.link_id, mid)?,
                    )
                };
                if shown.deleted || shown.hidden {
                    return Err(gone());
                }
                let core: EnvelopeCore = antenna_proto::from_cbor(&core)?;
                match core.body {
                    Body::Text(t) => return Ok(Source::Text(shown.edit.map_or(t, |e| e.0))),
                    Body::File(o) => {
                        let m: antenna_proto::files::Manifest =
                            antenna_proto::from_cbor(&o.manifest.body)?;
                        if direction == "in" {
                            (FileRef::In(row.link_id), m.name, Look::default())
                        } else {
                            (
                                FileRef::Out(vec![row.link_id], o.secret),
                                m.name,
                                Look::default(),
                            )
                        }
                    }
                    _ => return Err(gone()),
                }
            }
            Chat::Group(g) => {
                let g: GroupId = self.group_id(g)?;
                let (m, shown, links) = {
                    let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
                    let m = crate::groups::message_by_id(&db, &g, mid)?.ok_or_else(gone)?;
                    let shown = crate::msgactions::group_shown(db.conn(), &g, mid, None, false)?;
                    let links: Vec<LinkId> = crate::groups::members_of(&db, &g)?
                        .into_iter()
                        .filter_map(|(_, l)| l)
                        .collect();
                    (m, shown, links)
                };
                if shown.deleted || shown.hidden {
                    return Err(gone());
                }
                match m.body {
                    GroupBody::Text(t) => return Ok(Source::Text(shown.edit.map_or(t, |e| e.0))),
                    GroupBody::File(f) => {
                        let look = f.dims.map_or_else(Look::default, |(width, height)| Look {
                            width,
                            height,
                            duration_ms: f.duration_ms,
                            ..Look::default()
                        });
                        if m.own {
                            (FileRef::Out(links, f.secret), f.manifest.name.clone(), look)
                        } else {
                            (FileRef::In(LinkId([0; 32])), f.manifest.name.clone(), look)
                        }
                    }
                    _ => return Err(gone()),
                }
            }
        };
        let file = match file {
            FileRef::In(link) => {
                let (file, seen) = self.forward_received(link, mid).await?;
                if let Some(seen) = seen {
                    look = seen;
                }
                file
            }
            FileRef::Out(links, secret) => self.forward_sent(&links, mid, secret).await?,
        };
        Ok(Source::File(file, name, look))
    }

    /// A received file of message `mid` (`link` all zeros: any link, as a group's file is received over the link it was
    /// fetched from), with what the contact said it looks like: from where the owner saved it, or, when it is not saved
    /// (or that copy is gone), from the node's own encrypted copy, only once its check passed it clean (D-216).
    async fn forward_received(
        &self,
        link: LinkId,
        mid: &MessageId,
    ) -> Result<(std::fs::File, Option<Look>)> {
        let f = self.files()?.clone();
        let rows = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            db.links()?
        };
        for row in rows {
            if link.0 != [0; 32] && row.link_id != link {
                continue;
            }
            for item in f.q.items(&row.link_id.0)? {
                if item.message_id != Some(mid.0) {
                    continue;
                }
                let look = self.look_of(&row.link_id, &item.id);
                if let Some(path) = f.saved_path(&item).filter(|p| Path::new(p).is_file()) {
                    let (file, _, _) = crate::files::open_for_share(&f, &path)?;
                    return Ok((file, look));
                }
                // Could not verify = refuse: the quarantine hands over only an accepted file or one checked clean for
                // this contact now (`file_not_ready`, `file_held` otherwise)
                let peer = iroh::PublicKey::from_bytes(&row.peer_endpoint)
                    .map_err(|_| Error::internal("bad peer endpoint in db"))?;
                let store = f.store(&row.link_id, peer).await?;
                let mut out = crate::files::stage_outgoing(f.data_dir(), &row.link_id)?;
                let mut w = tokio::fs::File::from_std(out.try_clone()?);
                let allow = self.file_allow(&row.link_id);
                f.q.read_clean(
                    &row.link_id.0,
                    &item.id,
                    &store.blobs,
                    row.trust,
                    &allow,
                    &mut w,
                )
                .await
                .map_err(|e| {
                    if e.code == antenna_files::error::code::INTERNAL {
                        Error::new(code::NOT_FOUND, "this file is no longer on this device")
                    } else {
                        Error::from(e)
                    }
                })?;
                w.flush().await?;
                drop(w);
                out.seek(SeekFrom::Start(0))?;
                return Ok((out, look));
            }
        }
        Err(Error::new(
            code::NOT_FOUND,
            "this file is no longer on this device",
        ))
    }

    /// What the contact said its file `file_id` (hex) looks like: the size, a length, a waveform, and the poster only
    /// as the JPEG this node's own check rebuilt from it (never the contact's bytes).
    fn look_of(&self, link: &LinkId, file_id: &str) -> Option<Look> {
        let id = HEXLOWER.decode(file_id.as_bytes()).ok()?;
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        db.conn()
            .query_row(
                "SELECT width, height, duration_ms, shown, state, waveform FROM peer_media
                 WHERE link_id = ?1 AND file_id = ?2",
                params![&link.0[..], id],
                |r| {
                    let state: Option<String> = r.get(4)?;
                    Ok(Look {
                        width: r.get(0)?,
                        height: r.get(1)?,
                        duration_ms: r
                            .get::<_, Option<i64>>(2)?
                            .and_then(|d| u64::try_from(d).ok()),
                        poster: r.get::<_, Option<Vec<u8>>>(3)?.filter(|p| {
                            state.as_deref() == Some("ok")
                                && p.len() <= antenna_proto::media::MAX_POSTER
                        }),
                        waveform: r.get(5)?,
                    })
                },
            )
            .optional()
            .ok()
            .flatten()
    }

    /// The forwarded file `id` (hex) is described to the contact as its source was (PROTOCOL §27), when anything is
    /// known; a description is a nicety, so a refusal only goes to the log.
    async fn describe_forwarded(&self, id: &str, look: Look) {
        if look.width == 0 && look.waveform.is_none() {
            return;
        }
        let d = crate::media_info::Describe {
            id: id.to_string(),
            width: look.width,
            height: look.height,
            duration_ms: look.duration_ms,
            poster: look.poster,
            waveform: look.waveform,
            // The words were the original sender's description, not part of the file: a forward goes without them
            transcript: None,
        };
        if let Err(e) = self.owner_file_media(d).await {
            tracing::info!("forward: no description went with the file: {}", e.code);
        }
    }

    /// A file this node sent in message `mid`, decrypted from its own encrypted copy into an unnamed staging file.
    async fn forward_sent(
        &self,
        links: &[LinkId],
        mid: &MessageId,
        secret: [u8; 32],
    ) -> Result<std::fs::File> {
        let f = self.files()?.clone();
        for link in links {
            let Some((_, rec)) = f
                .out_list(link)
                .into_iter()
                .find(|(_, r)| r.message_id == mid.0)
            else {
                continue;
            };
            let row = {
                let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
                db.link(link)?
            };
            let peer = iroh::PublicKey::from_bytes(&row.peer_endpoint)
                .map_err(|_| Error::internal("bad peer endpoint in db"))?;
            let store = f.store(link, peer).await?;
            let mut reader = store.blobs.reader(iroh_blobs::Hash::from_bytes(rec.blob));
            let mut out = crate::files::stage_outgoing(f.data_dir(), link)?;
            let mut d = StreamDecryptor::new(&FileSecret::from_bytes(secret));
            let mut buf = vec![0u8; 1 << 20];
            let mut plain = Vec::new();
            loop {
                let n = reader.read(&mut buf).await.map_err(|e| {
                    Error::new(
                        code::NOT_FOUND,
                        format!("this file is no longer on this device: {e}"),
                    )
                })?;
                if n == 0 {
                    break;
                }
                d.update(&buf[..n], &mut plain)
                    .map_err(|e| Error::internal(format!("forward: {}", e.code)))?;
                out.write_all(&plain)?;
                plain.clear();
            }
            d.finish(&mut plain)
                .map_err(|e| Error::internal(format!("forward: {}", e.code)))?;
            out.write_all(&plain)?;
            out.seek(SeekFrom::Start(0))?;
            return Ok(out);
        }
        Err(Error::new(
            code::NOT_FOUND,
            "this file is no longer on this device: Antenna keeps a sent file only until the contact has it",
        ))
    }
}
