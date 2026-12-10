// SPDX-License-Identifier: AGPL-3.0-only
//! Calls and relays (CONTROL §35, PROTOCOL §26, D-157; experimental): owner commands, an owner session, no password.
//! The daemon checks every step against PROTOCOL §26.2 whatever the app sends. Each handler that sends over a link is
//! `Box::pin`ned: the control dispatcher's future holds its largest arm, and a link send inline overflows a debug
//! build's worker stack (TROUBLESHOOTING 2026-11-28).

use antenna_proto::control::{
    CallAnswerReq, CallHangupReq, CallIceReq, CallRenegotiateReq, CallServersReq, CallStart,
    RelayGrantAdd, RelayGrantShare, Reply,
};

use super::{Answer, b, session};
use crate::node::Node;

/// `call_servers`.
pub(crate) async fn servers(node: &Node, r: CallServersReq) -> Answer {
    Ok(Reply::CallServers(
        session(node)
            .await?
            .call_servers(&r.contact, r.call.as_deref())
            .map_err(b)?,
    ))
}

/// `call_start`.
pub(crate) async fn start(node: &Node, r: CallStart) -> Answer {
    Ok(Reply::Call(
        Box::pin(session(node).await?.call_start(&r.contact, r.media, &r.sdp))
            .await
            .map_err(b)?,
    ))
}

/// `call_answer`.
pub(crate) async fn answer(node: &Node, r: CallAnswerReq) -> Answer {
    Ok(Reply::Call(
        Box::pin(session(node).await?.call_answer(&r.call, &r.sdp))
            .await
            .map_err(b)?,
    ))
}

/// `call_ice`.
pub(crate) async fn ice(node: &Node, r: CallIceReq) -> Answer {
    Box::pin(session(node).await?.call_ice(&r.call, r.candidates, r.end))
        .await
        .map_err(b)?;
    Ok(Reply::Done {
        state: "sent".into(),
    })
}

/// `call_renegotiate`.
pub(crate) async fn renegotiate(node: &Node, r: CallRenegotiateReq) -> Answer {
    Box::pin(
        session(node)
            .await?
            .call_renegotiate(&r.call, r.kind, &r.sdp),
    )
    .await
    .map_err(b)?;
    Ok(Reply::Done {
        state: "sent".into(),
    })
}

/// `call_hangup`.
pub(crate) async fn hangup(node: &Node, r: CallHangupReq) -> Answer {
    Ok(Reply::Call(
        Box::pin(session(node).await?.call_hangup(&r.call, r.reason))
            .await
            .map_err(b)?,
    ))
}

/// `calls`.
pub(crate) async fn list(node: &Node) -> Answer {
    Ok(Reply::Calls(session(node).await?.calls_list().map_err(b)?))
}

/// `relay_grants`.
pub(crate) async fn grants(node: &Node) -> Answer {
    Ok(Reply::RelayGrants(
        session(node).await?.relay_grants().map_err(b)?,
    ))
}

/// `relay_grant_add`.
pub(crate) async fn grant_add(node: &Node, r: RelayGrantAdd) -> Answer {
    Ok(Reply::RelayGrants(
        session(node).await?.relay_grant_add(r).map_err(b)?,
    ))
}

/// `relay_grant_remove`.
pub(crate) async fn grant_remove(node: &Node, id: String) -> Answer {
    Ok(Reply::RelayGrants(
        Box::pin(session(node).await?.relay_grant_remove(&id))
            .await
            .map_err(b)?,
    ))
}

/// `relay_grant_share`.
pub(crate) async fn grant_share(node: &Node, r: RelayGrantShare) -> Answer {
    Ok(Reply::RelayGrants(
        Box::pin(
            session(node)
                .await?
                .relay_grant_share(&r.id, &r.contact, r.scope),
        )
        .await
        .map_err(b)?,
    ))
}

/// `relay_grant_unshare`.
pub(crate) async fn grant_unshare(node: &Node, id: String, contact: String) -> Answer {
    Ok(Reply::RelayGrants(
        Box::pin(session(node).await?.relay_grant_unshare(&id, &contact))
            .await
            .map_err(b)?,
    ))
}
