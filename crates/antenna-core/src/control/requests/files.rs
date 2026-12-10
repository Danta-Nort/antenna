// SPDX-License-Identifier: AGPL-3.0-only
//! Files (CONTROL §14, SPEC §10): sending, requesting, the quarantine.

use antenna_proto::control::{
    FileMediaReply, FilePosterReply, FileRangeReply, Reply, Request, code,
};
use data_encoding::BASE64;

use super::{Answer, b, session};
use crate::error::Error;
use crate::node::Node;

/// `share_file`.
pub(crate) async fn share(
    node: &Node,
    contact: String,
    path: String,
    name: Option<String>,
    approval_id: Option<String>,
    addr: crate::addressing::Addr,
) -> Answer {
    Ok(Reply::File(
        session(node)
            .await?
            .owner_share_file(
                &contact,
                &path,
                name.as_deref(),
                approval_id.as_deref(),
                &addr,
            )
            .await
            .map_err(b)?,
    ))
}

/// `request_file`.
pub(crate) async fn request(node: &Node, contact: String, path: String) -> Answer {
    let (contact, id, status) = session(node)
        .await?
        .owner_request_file(&contact, &path)
        .await
        .map_err(b)?;
    Ok(Reply::FileRequested {
        contact,
        id,
        status,
    })
}

/// `files_pending`.
pub(crate) async fn pending(node: &Node, contact: Option<String>, all: bool) -> Answer {
    let s = session(node).await?;
    let only = contact
        .as_deref()
        .map(|c| s.find_link(c))
        .transpose()
        .map_err(b)?
        .map(|r| r.link_id);
    Ok(Reply::Files {
        files: s
            .files_list(None, only.as_ref(), all)
            .map_err(b)?
            .into_iter()
            .map(|(i, _, _)| i)
            .collect(),
    })
}

/// `files_sent` (D-222): the record of the files this node sent.
pub(crate) async fn sent(node: &Node, contact: Option<String>) -> Answer {
    Ok(Reply::Files {
        files: session(node)
            .await?
            .files_sent(contact.as_deref())
            .map_err(b)?,
    })
}

/// `file_preview`.
pub(crate) async fn preview(node: &Node, id: String) -> Answer {
    let s = session(node).await?;
    let (item, row) = s.find_file(&id, None).map_err(b)?;
    let preview = s.preview_of(&item).map_err(b)?;
    Ok(Reply::FilePreview {
        file: s.file_info(&item, &row.label),
        preview,
    })
}

/// `file_accept` (with `force`, the password was checked in `owner`).
pub(crate) async fn accept(
    node: &Node,
    id: String,
    name: Option<String>,
    force: bool,
    allow_special: bool,
) -> Answer {
    Ok(Reply::File(
        session(node)
            .await?
            .owner_file_accept(&id, name.as_deref(), force, allow_special)
            .await
            .map_err(b)?,
    ))
}

/// `file_name_check` (preview.8): whether a received file can be accepted under a name.
pub(crate) async fn name_check(node: &Node, id: String, name: Option<String>) -> Answer {
    Ok(Reply::FileName(
        session(node)
            .await?
            .owner_file_name_check(&id, name.as_deref())
            .await
            .map_err(b)?,
    ))
}

/// `file_reject`.
pub(crate) async fn reject(node: &Node, id: String) -> Answer {
    Ok(Reply::File(
        session(node)
            .await?
            .owner_file_reject(&id)
            .await
            .map_err(b)?,
    ))
}

/// `file_fetch` (CONTROL §42, D-174): a file that waits for the owner's tap.
pub(crate) async fn fetch(node: &Node, id: String) -> Answer {
    Ok(Reply::File(
        session(node)
            .await?
            .owner_file_fetch(&id)
            .await
            .map_err(b)?,
    ))
}

/// `file_withdraw` (PROTOCOL §19): a sent file the contact has not answered yet.
pub(crate) async fn withdraw(node: &Node, id: String) -> Answer {
    Ok(Reply::File(
        session(node)
            .await?
            .owner_file_withdraw(&id)
            .await
            .map_err(b)?,
    ))
}

/// `file_allow` (D-130; the password was checked in `owner`).
pub(crate) async fn allow(node: &Node, contact: String, entries: Vec<String>) -> Answer {
    Ok(Reply::FileAllow(
        session(node)
            .await?
            .owner_file_allow(&contact, &entries)
            .await
            .map_err(b)?,
    ))
}

/// `file_disallow` (D-130): an owner session, no password.
pub(crate) async fn disallow(node: &Node, contact: String, entries: Vec<String>) -> Answer {
    Ok(Reply::FileAllow(
        session(node)
            .await?
            .owner_file_disallow(&contact, &entries)
            .await
            .map_err(b)?,
    ))
}

/// `file_save_dir` (D-130; setting one: the password was checked in `owner`).
pub(crate) async fn save_dir(
    node: &Node,
    contact: String,
    agent: Option<String>,
    path: Option<String>,
) -> Answer {
    Ok(Reply::FileSaveDirs(
        session(node)
            .await?
            .owner_file_save_dir(&contact, agent.as_deref(), path.as_deref())
            .await
            .map_err(b)?,
    ))
}

/// `file_media` (D-165): describe a sent camera photo or video, or a voice message, to the contact.
pub(crate) async fn media(node: &Node, req: Request) -> Answer {
    let Request::FileMedia {
        id,
        width,
        height,
        duration_ms,
        poster_base64,
        waveform,
        transcript,
    } = req
    else {
        return Err(Error::internal("not a file_media").body());
    };
    let poster = match poster_base64 {
        Some(p) => Some(
            BASE64
                .decode(p.as_bytes())
                .map_err(|_| Error::bad_request("poster_base64: not base64").body())?,
        ),
        None => None,
    };
    let d = session(node)
        .await?
        .owner_file_media(crate::media_info::Describe {
            id,
            width,
            height,
            duration_ms,
            poster,
            waveform,
            transcript: transcript.map(|t| antenna_proto::media::MediaTranscript {
                text: t.text,
                lang: t.lang,
            }),
        })
        .await
        .map_err(b)?;
    Ok(Reply::FileMedia(FileMediaReply {
        sent: d.sent,
        transcript: d.transcript,
    }))
}

/// `file_poster` (D-165): a received file's poster, rebuilt by the check.
pub(crate) async fn poster(node: &Node, id: String) -> Answer {
    let s = session(node).await?;
    // A received file's poster as the check rebuilt it; else the owner's own poster of a file this node sent (D-222)
    let jpeg = match s.file_poster(&id).await {
        Ok(j) => j,
        Err(e) if e.code == code::NOT_FOUND => s.sent_poster(&id).map_err(|_| b(e))?,
        Err(e) => return Err(b(e)),
    };
    Ok(Reply::FilePoster(FilePosterReply {
        id,
        mime: antenna_files::picture::MIME.into(),
        data_base64: BASE64.encode(&jpeg),
    }))
}

/// `file_play` (D-166): fetch and check a contact's video's index, to play it before it has arrived.
pub(crate) async fn play(node: &Node, id: String) -> Answer {
    // Boxed: the index fetch is a deep future, and the dispatcher's own future holds the largest arm (a debug build
    // overflowed a worker's stack without it)
    let s = session(node).await?;
    let r = Box::pin(s.owner_file_play(&id)).await.map_err(b)?;
    Ok(Reply::FilePlay(r))
}

/// `file_range` (D-166): verified, decrypted bytes of a video `file_play` opened.
pub(crate) async fn range(node: &Node, id: String, offset: u64, len: u64) -> Answer {
    let s = session(node).await?;
    let bytes = Box::pin(s.owner_file_range(&id, offset, len))
        .await
        .map_err(b)?;
    let (item, _) = s.find_file(&id, None).map_err(b)?;
    Ok(Reply::FileRange(FileRangeReply {
        id: item.id,
        offset,
        data_base64: BASE64.encode(&bytes),
    }))
}
