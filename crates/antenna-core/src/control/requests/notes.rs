// SPDX-License-Identifier: AGPL-3.0-only
//! Note to Self (x-control/9 addition, CONTROL §46, PROTOCOL §33, D-196; experimental). Owner commands only: a note is
//! the owner's own, so all of these are absent from `AgentRequest`, the MCP server and the agent CLI.

use antenna_proto::control::{NoteAdd, NoteEdit, NoteFile, NoteRef, NotesReq, Reply};

use super::{Answer, b, session};
use crate::node::Node;

/// `notes`.
pub(crate) async fn list(node: &Node, req: NotesReq) -> Answer {
    Ok(Reply::Notes(
        session(node).await?.notes_list(&req).await.map_err(b)?,
    ))
}

/// `note_add`.
pub(crate) async fn add(node: &Node, req: NoteAdd) -> Answer {
    Ok(Reply::Note(
        session(node)
            .await?
            .note_add(&req.text, req.reply_to.as_deref())
            .await
            .map_err(b)?,
    ))
}

/// `note_file`.
pub(crate) async fn file(node: &Node, req: NoteFile) -> Answer {
    Ok(Reply::Note(
        session(node)
            .await?
            .note_file(&req.path, req.name.as_deref())
            .await
            .map_err(b)?,
    ))
}

/// `note_delete`.
pub(crate) async fn delete(node: &Node, req: NoteRef) -> Answer {
    Ok(Reply::Note(
        session(node).await?.note_delete(&req.id).await.map_err(b)?,
    ))
}

/// `note_edit` (D-216).
pub(crate) async fn edit(node: &Node, req: NoteEdit) -> Answer {
    Ok(Reply::Note(
        session(node)
            .await?
            .note_edit(&req.id, req.text.as_deref(), req.reply_to.as_deref())
            .await
            .map_err(b)?,
    ))
}
