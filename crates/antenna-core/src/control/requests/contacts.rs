// SPDX-License-Identifier: AGPL-3.0-only
//! Adding contacts (CONTROL §41, D-171): message requests, verification after the fact, pending contacts.

use antenna_proto::control::{Reply, Request, code};

use super::{Answer, b, session};
use crate::error::Error;
use crate::node::Node;

/// `requests`.
pub(crate) async fn requests(node: &Node) -> Answer {
    let s = session(node).await?;
    Ok(Reply::Requests {
        requests: s.requests_list().map_err(b)?,
        held: s.requests_held(),
    })
}

/// `request_open`: the waiting messages of one request.
pub(crate) async fn request_open(node: &Node, id: String) -> Answer {
    let s = session(node).await?;
    let row = s.request_row(&id).map_err(b)?;
    let h = s.history_of(&row, 0, None, Some(16), None).map_err(b)?;
    // A request through the inbox carried its texts outside the history (PROTOCOL §29.8)
    let carried = s.request_items(&row.link_id);
    Ok(Reply::RequestMessages {
        id,
        messages: carried
            .into_iter()
            .chain(h.messages)
            .filter(|m| m.direction == "in" && m.kind == "text")
            .map(|m| antenna_proto::control::RequestMessage {
                id: m.id,
                text: m.text,
                ts_ms: m.ts,
            })
            .collect(),
    })
}

/// `request_accept` (the password was checked in `owner`).
pub(crate) async fn request_accept(node: &Node, id: String, trust: Option<u8>) -> Answer {
    let s = session(node).await?;
    let row = s.request_row(&id).map_err(b)?;
    if let Some(t) = trust
        && !(1..=5).contains(&t)
    {
        return Err(Error::bad_request("trust must be 1..5").body());
    }
    Box::pin(s.request_accept(&row.link_id, trust))
        .await
        .map_err(b)?;
    Ok(Reply::Linked(
        s.linked_reply(&row.link_id).await.map_err(b)?,
    ))
}

/// `request_decline` / `request_block`.
pub(crate) async fn request_decline(node: &Node, id: String, block: bool) -> Answer {
    let s = session(node).await?;
    let row = s.request_row(&id).map_err(b)?;
    Box::pin(s.request_decline(&row.link_id, block))
        .await
        .map_err(b)?;
    Ok(Reply::Requests {
        requests: s.requests_list().map_err(b)?,
        held: s.requests_held(),
    })
}

/// `verify_code`.
pub(crate) async fn verify_code(node: &Node, contact: String) -> Answer {
    Ok(Reply::VerifyCode(
        session(node).await?.verify_code(&contact).map_err(b)?,
    ))
}

/// `verify_mark`.
pub(crate) async fn verify_mark(
    node: &Node,
    contact: String,
    how: String,
    value: Option<String>,
) -> Answer {
    let s = session(node).await?;
    match how.as_str() {
        "code" | "qr" => {}
        _ => return Err(Error::new(code::BAD_REQUEST, "how must be code or qr").body()),
    }
    let v = s
        .verify_mark(&contact, &how, value.as_deref())
        .await
        .map_err(b)?;
    let mut all = s.contacts().await.map_err(b)?;
    all.contacts.retain(|c| c.label == v.contact);
    all.pending.clear();
    Ok(Reply::Contacts(all))
}

/// `support_diag` (D-183).
pub(crate) async fn support_diag(
    node: &Node,
    report: antenna_proto::contact::DiagReport,
) -> Answer {
    session(node).await?.support_diag(report).await.map_err(b)?;
    Ok(Reply::Done {
        state: "sent".into(),
    })
}

/// `agent_catalog` (CONTROL §48): the catalog of this node's directory.
pub(crate) async fn agent_catalog(node: &Node) -> Answer {
    let c = session(node).await?.agent_catalog().await.map_err(b)?;
    Ok(Reply::AgentCatalog {
        catalog: (*c).clone(),
    })
}

/// `username_get`.
pub(crate) async fn username_get(node: &Node) -> Answer {
    Ok(Reply::Username(
        session(node).await?.username_get().map_err(b)?,
    ))
}

/// `username_lookup` (CONTROL §41, D-204).
pub(crate) async fn username_lookup(node: &Node, username: String) -> Answer {
    let s = session(node).await?;
    Ok(Reply::UsernameLookup(
        Box::pin(s.username_lookup(&username)).await.map_err(b)?,
    ))
}

/// `username_profile` (CONTROL §41, D-207): show the owner's name and picture with the `@name`, or not.
pub(crate) async fn username_profile(node: &Node, shared: bool) -> Answer {
    let s = session(node).await?;
    Ok(Reply::Username(
        Box::pin(s.username_profile(shared)).await.map_err(b)?,
    ))
}

/// `profile_name_set` (CONTROL §44): the owner's own name, told to contacts that take it.
pub(crate) async fn profile_name_set(node: &Node, name: String) -> Answer {
    let s = session(node).await?;
    let name = s.profile_name_set(&name).await.map_err(b)?;
    // The directory profile shows the same name (D-207)
    s.dir_profile_spawn(false);
    Ok(Reply::ProfileName { name })
}

/// `read_receipts` and `read_receipts_set` (D-200).
pub(crate) async fn read_receipts(node: &Node, req: Request) -> Answer {
    let s = session(node).await?;
    let enabled = match req {
        Request::ReadReceiptsSet { enabled } => s.read_receipts_set(enabled).map_err(b)?,
        _ => s.read_receipts(),
    };
    Ok(Reply::ReadReceipts { enabled })
}

/// `username_set`. Contacts hear the `@name` this side shows with its name (PROTOCOL §31.1), whatever the outcome.
pub(crate) async fn username_set(node: &Node, name: String) -> Answer {
    let s = session(node).await?;
    let r = Box::pin(s.username_set(&name)).await;
    s.sync_names_everywhere();
    Ok(Reply::Username(r.map_err(b)?))
}

/// `username_hide`.
pub(crate) async fn username_hide(node: &Node) -> Answer {
    let s = session(node).await?;
    let r = Box::pin(s.username_hide()).await;
    s.sync_names_everywhere();
    Ok(Reply::Username(r.map_err(b)?))
}

/// `username_remove`.
pub(crate) async fn username_remove(node: &Node) -> Answer {
    let s = session(node).await?;
    let r = Box::pin(s.username_remove()).await;
    s.sync_names_everywhere();
    Ok(Reply::Username(r.map_err(b)?))
}

/// `contact_add` (the password was checked in `owner`).
pub(crate) async fn contact_add(
    node: &Node,
    username: String,
    trust: u8,
    label: Option<String>,
    name: Option<String>,
) -> Answer {
    let s = session(node).await?;
    Box::pin(s.contact_add(&username, trust, label, name.unwrap_or_default()))
        .await
        .map_err(b)
}

/// `pending_cancel` → `contacts`.
pub(crate) async fn pending_cancel(node: &Node, id: String) -> Answer {
    let s = session(node).await?;
    s.pending_cancel(&id).map_err(b)?;
    Ok(Reply::Contacts(s.contacts().await.map_err(b)?))
}
