// SPDX-License-Identifier: AGPL-3.0-only
//! Offline mailboxes (CONTROL §36, D-144; experimental): the owner's settings, the state per contact, a new epoch; and
//! wakes through a push gateway with the read the app asks for (CONTROL §38, D-163).
//! Owner commands only: where the mailboxes are decides where metadata goes (MAILBOX §9.5), so they are absent from
//! `AgentRequest`, the MCP server and the agent CLI.

use antenna_proto::control::Reply;

use super::{Answer, b, session};
use crate::node::Node;

/// `mailbox_set` (turning it on: the password was checked in `owner`).
pub(crate) async fn set(
    node: &Node,
    enabled: bool,
    servers: Option<Vec<String>>,
    trusted: Option<Vec<String>>,
) -> Answer {
    let s = session(node).await?;
    Ok(Reply::Mailbox(
        s.mailbox_set(enabled, servers, trusted).await.map_err(b)?,
    ))
}

/// `mailbox_status`.
pub(crate) async fn status(node: &Node) -> Answer {
    Ok(Reply::Mailbox(
        session(node).await?.mailbox_status().map_err(b)?,
    ))
}

/// `mailbox_rotate`.
pub(crate) async fn rotate(node: &Node, contact: String) -> Answer {
    let s = session(node).await?;
    let row = s.find_link(&contact).map_err(b)?;
    Ok(Reply::Mailbox(
        s.mailbox_rotate(&row.link_id).await.map_err(b)?,
    ))
}

/// `push_register` (a given gateway: the password was checked in `owner`).
pub(crate) async fn push_register(
    node: &Node,
    device: crate::mailbox::push::PushDevice,
    gateway: Option<String>,
) -> Answer {
    let s = session(node).await?;
    Ok(Reply::Mailbox(
        s.push_register(device, gateway).await.map_err(b)?,
    ))
}

/// `push_code`.
pub(crate) async fn push_code(node: &Node, code: String) -> Answer {
    let s = session(node).await?;
    Ok(Reply::Mailbox(s.push_code(&code).await.map_err(b)?))
}

/// `push_off`.
pub(crate) async fn push_off(node: &Node) -> Answer {
    let s = session(node).await?;
    Ok(Reply::Mailbox(s.push_off().await.map_err(b)?))
}

/// The default and the longest wait of `mailbox_fetch`.
const FETCH_DEFAULT_MS: u64 = 8_000;
const FETCH_MAX_MS: u64 = 25_000;

/// `mailbox_fetch`.
pub(crate) async fn fetch(node: &Node, timeout_ms: Option<u64>) -> Answer {
    let s = session(node).await?;
    let ms = timeout_ms
        .unwrap_or(FETCH_DEFAULT_MS)
        .clamp(1, FETCH_MAX_MS);
    Ok(Reply::MailboxFetch(
        s.mailbox_fetch(std::time::Duration::from_millis(ms))
            .await
            .map_err(b)?,
    ))
}
