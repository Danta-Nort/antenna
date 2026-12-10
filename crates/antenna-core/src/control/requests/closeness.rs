// SPDX-License-Identifier: AGPL-3.0-only
//! Closeness and the wake signal (CONTROL §42, D-174): owner requests only, with an owner session.

use antenna_proto::control::Reply;

use super::{Answer, b, session};
use crate::node::Node;

/// `closeness_set` → `contacts` (that contact).
pub(crate) async fn closeness_set(node: &Node, contact: String, level: String) -> Answer {
    let s = session(node).await?;
    let reply = s.closeness_set(&contact, &level).await.map_err(b)?;
    // Whether this contact's call may ring the phone with a VoIP push follows the level (D-209): the mailbox's push
    // target is replaced now, not at the next pass, since a phone app may be parked a second later
    tokio::spawn(async move { s.push_maintain().await });
    Ok(Reply::Contacts(reply))
}

/// `ring_send` → `ring_state`.
pub(crate) async fn ring_send(node: &Node, contact: String, kind: String) -> Answer {
    let s = session(node).await?;
    Ok(Reply::RingState(
        Box::pin(s.ring_send(&contact, &kind)).await.map_err(b)?,
    ))
}

/// `ring_answer` → `ring_state`.
pub(crate) async fn ring_answer(
    node: &Node,
    contact: String,
    id: String,
    answer: String,
) -> Answer {
    let s = session(node).await?;
    Ok(Reply::RingState(
        Box::pin(s.ring_answer(&contact, &id, &answer))
            .await
            .map_err(b)?,
    ))
}

/// `ring_state`.
pub(crate) async fn ring_state(node: &Node, contact: String) -> Answer {
    Ok(Reply::RingState(
        session(node).await?.ring_state(&contact).map_err(b)?,
    ))
}
