// SPDX-License-Identifier: AGPL-3.0-only
//! Chat folders (CONTROL §51, D-230): the owner's sorting of the chat list, kept on this node; every command answers
//! with every folder.

use antenna_proto::control::{Reply, Request};

use super::{Answer, b, session};
use crate::error::Error;
use crate::node::Node;

/// `folders`, `folder_set`, `folder_order`, `folder_delete`, `folders_main`, `folders_kind`.
pub(crate) async fn execute(node: &Node, req: Request) -> Answer {
    let s = session(node).await?;
    match req {
        Request::Folders(_) => s.folders(),
        Request::FolderSet(set) => s.folder_set(&set),
        Request::FolderOrder(o) => s.folder_order(&o.ids),
        Request::FolderDelete(r) => s.folder_delete(&r.id),
        Request::FoldersMain(m) => s.folders_main(m.id.as_deref()),
        Request::FoldersKind(k) => s.folders_kind(&k.chat, k.kind.as_deref()),
        _ => Err(Error::internal("not a folder command")),
    }
    .map(Reply::Folders)
    .map_err(b)
}
