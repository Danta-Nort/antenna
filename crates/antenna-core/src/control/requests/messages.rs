// SPDX-License-Identifier: AGPL-3.0-only
//! Messages: sending, the inbox, history (CONTROL §7), read marks, topics (CONTROL §20), the audit log, streams in
//! progress (CONTROL §15).

use std::time::Duration;

use antenna_proto::control::{ChatRef, Reply, Request};

use super::{Answer, b, session};
use crate::addressing::AddrReq;
use crate::error::Error;
use crate::node::Node;

/// `send`.
pub(crate) async fn send(node: &Node, req: Request) -> Answer {
    let Request::Send {
        contact,
        text,
        wait_ms,
        approval_id,
        to,
        to_agent,
        topic,
        topic_id,
        urgent,
        reply_to,
    } = req
    else {
        return Err(Error::internal("not a send").body());
    };
    let s = session(node).await?;
    // A pending contact, or a request that already carries its three messages: the text waits here (CONTACTS §6.2)
    // A text to the person (what the window sends) is the plain case: only agent addresses, topics and urgency are
    // something a request cannot carry
    let plain = to.as_deref().is_none_or(|t| t == "person")
        && to_agent.is_none()
        && topic.is_none()
        && topic_id.is_none()
        && !urgent
        && reply_to.is_none();
    if plain && crate::contacts::hold_send(&s, &contact, &text).map_err(b)? {
        // A text to a pending contact made through a card goes into the name's inbox now (D-190): the reply is the
        // server's tick and the text's ID in the request, as the history shows it (PROTOCOL §29.8)
        let carried = s.async_send_now(&contact, &text).await;
        let (id, status) = carried.map_or_else(
            || (String::new(), "waiting".to_string()),
            |m| (m.id, m.status),
        );
        return Ok(Reply::Sent(antenna_proto::control::SentReply {
            id,
            status,
            lamport: 0,
            parents: Vec::new(),
            to: None,
            to_agent: None,
            topic: None,
            addressed: None,
            no_agent: false,
            peer_agents: Vec::new(),
            local: false,
            urgent: None,
        }));
    }
    Ok(Reply::Sent(
        s.owner_send(
            &contact,
            &text,
            Duration::from_millis(wait_ms.min(60_000)),
            approval_id.as_deref(),
            &AddrReq::new(to, to_agent, topic, topic_id).reply_to(reply_to),
            urgent,
        )
        .await
        .map_err(b)?,
    ))
}

/// `inbox`.
pub(crate) async fn inbox(
    node: &Node,
    wait: bool,
    timeout_ms: Option<u64>,
    contact: Option<String>,
) -> Answer {
    Ok(Reply::Inbox(
        session(node)
            .await?
            .inbox(
                wait,
                timeout_ms.map(Duration::from_millis),
                contact.as_deref(),
            )
            .await
            .map_err(b)?,
    ))
}

/// `search` (CONTROL §45).
pub(crate) async fn search(
    node: &Node,
    query: String,
    contact: Option<String>,
    before: Option<i64>,
    limit: Option<u32>,
) -> Answer {
    let s = session(node).await?;
    s.search(&query, contact.as_deref(), before, limit)
        .map(Reply::SearchResults)
        .map_err(b)
}

/// `history` (with `chat`, v7: one chat of the link, CONTROL §26).
pub(crate) async fn history(
    node: &Node,
    contact: String,
    before: Option<i64>,
    limit: Option<u32>,
    chat: Option<ChatRef>,
) -> Answer {
    let s = session(node).await?;
    let row = match s.find_link(&contact) {
        Ok(r) => r,
        // A pending contact (by its ID or label): its waiting messages are its history (CONTROL §41)
        Err(e) => match s.pending_history(&contact).map_err(b)? {
            Some(h) => return Ok(Reply::History(h)),
            None => return Err(b(e)),
        },
    };
    let chat = chat.map(|c| chat_key(c.agent)).transpose().map_err(b)?;
    let mut page = s
        .history_of(&row, 0, before, limit, chat.as_deref())
        .map_err(b)?;
    // The person chat asked by name (`chat: {}`, what the window asks) is the same person chat: what a request
    // carried and what waits for acceptance belong to it (the first message to an @name vanished from the adder's
    // chat once the contact accepted, 2026-12-01)
    let person = chat.as_deref().is_none_or(str::is_empty);
    // What a request through the inbox carried comes before the oldest page (PROTOCOL §29.8)
    if page.next_before.is_none() && person {
        let mut carried = s.request_items(&row.link_id);
        if !carried.is_empty() {
            carried.append(&mut page.messages);
            page.messages = carried;
        }
    }
    // The reactions under the page's messages (CONTROL §47): the owner's history only
    s.fill_reactions(&row.link_id, &mut page.messages)
        .map_err(b)?;
    // Edits, deletions, quotes and forward marks (CONTROL §49): every view applies them the same way
    s.fill_actions(&row.link_id, &mut page.messages)
        .map_err(b)?;
    // What waits for the contact's acceptance follows the newest page, as the adder's own `waiting` messages
    if before.is_none() && person {
        page.messages
            .extend(s.waiting_items(None, Some(&row.link_id)));
    }
    Ok(Reply::History(page))
}

/// `react` (CONTROL §47): the owner's reaction under a message, replaced or taken back.
pub(crate) async fn react(
    node: &Node,
    contact: String,
    id: String,
    emoji: Option<String>,
) -> Answer {
    Ok(Reply::Reactions(
        session(node)
            .await?
            .react(&contact, &id, emoji)
            .await
            .map_err(b)?,
    ))
}

/// `typing` (CONTROL §52, D-231): answers at once; the quiet frame goes after.
pub(crate) async fn typing(node: &Node, req: Request) -> Answer {
    let Request::Typing { contact, on } = req else {
        return Err(Error::internal("typing: another request").body());
    };
    Ok(Reply::Typing(
        session(node).await?.typing(&contact, on).await.map_err(b)?,
    ))
}

/// `live_open`, `live_append`, `live_abort`, `live_end` and `scan` (CONTROL §53, D-232).
pub(crate) async fn live(node: &Node, req: Request) -> Answer {
    let s = session(node).await?;
    match req {
        Request::LiveOpen { contact } => Ok(Reply::Live(s.live_open(&contact).await.map_err(b)?)),
        Request::LiveAppend { id, text } => {
            Ok(Reply::Live(s.live_append(&id, &text).await.map_err(b)?))
        }
        Request::LiveAbort { id } => Ok(Reply::Live(s.live_abort(&id).await.map_err(b)?)),
        Request::LiveEnd { id, text, wait_ms } => Ok(Reply::Sent(
            s.live_end(&id, &text, Duration::from_millis(wait_ms.min(60_000)))
                .await
                .map_err(b)?,
        )),
        Request::Scan { text } => Ok(Reply::Scan {
            findings: s.scan(&text),
        }),
        _ => Err(Error::internal("live: another request").body()),
    }
}

/// `message_edit`, `message_delete` and `forward` (CONTROL §49).
pub(crate) async fn actions(node: &Node, req: Request) -> Answer {
    use crate::msgactions::Chat;
    let s = session(node).await?;
    match req {
        Request::MessageEdit(r) => Ok(Reply::MessageChanged(
            s.message_edit(
                Chat::of(r.contact, r.group, "message_edit").map_err(b)?,
                &r.id,
                &r.text,
            )
            .await
            .map_err(b)?,
        )),
        Request::MessageDelete(r) => Ok(Reply::MessageChanged(
            s.message_delete(
                Chat::of(r.contact, r.group, "message_delete").map_err(b)?,
                &r.id,
                r.everyone,
            )
            .await
            .map_err(b)?,
        )),
        Request::Forward(r) => {
            let from = Chat::of(r.contact, r.group, "forward").map_err(b)?;
            let to = Chat::of(r.to_contact, r.to_group, "forward to").map_err(b)?;
            Ok(Reply::Forwarded(
                s.forward(from, &r.id, to).await.map_err(b)?,
            ))
        }
        _ => Err(Error::internal("not a message action").body()),
    }
}

/// `mark_read` (with `chat`, v7: only that chat up to `up_to_seq`).
pub(crate) async fn mark_read(
    node: &Node,
    contact: String,
    up_to_seq: i64,
    ids: Option<Vec<String>>,
    chat: Option<ChatRef>,
    seen: bool,
) -> Answer {
    let s = session(node).await?;
    let row = s.find_link(&contact).map_err(b)?;
    let chat = chat.map(|c| chat_key(c.agent)).transpose().map_err(b)?;
    Ok(Reply::Contacts(
        s.mark_read(
            &row,
            up_to_seq,
            ids.as_deref().unwrap_or_default(),
            chat.as_deref(),
            seen,
        )
        .await
        .map_err(b)?,
    ))
}

/// A chat named in a request → its key in the store (`""` for the person chat); an agent name follows the rule of
/// agent names (PROTOCOL §21).
fn chat_key(agent: Option<String>) -> crate::error::Result<String> {
    match agent {
        None => Ok(String::new()),
        Some(a) if antenna_proto::AgentAnnounce::valid_name(&a) => Ok(a),
        Some(_) => Err(Error::bad_request(
            "chat: the agent name is 1–64 characters of [A-Za-z0-9._-]",
        )),
    }
}

/// `topics`.
pub(crate) async fn topics(node: &Node, contact: String) -> Answer {
    let s = session(node).await?;
    let row = s.find_link(&contact).map_err(b)?;
    Ok(Reply::Topics {
        contact: row.label.clone(),
        link_id: row.link_id.to_hex(),
        topics: s.topics(&row).map_err(b)?,
    })
}

/// `log`: the link's audit log.
pub(crate) async fn log(node: &Node, contact: String, limit: Option<u32>) -> Answer {
    let s = session(node).await?;
    let row = s.find_link(&contact).map_err(b)?;
    Ok(Reply::Log {
        contact: row.label.clone(),
        entries: s.log(&row, limit).map_err(b)?,
    })
}

/// `streams`.
pub(crate) async fn streams(node: &Node) -> Answer {
    Ok(Reply::Streams {
        streams: session(node).await?.streams(),
    })
}
