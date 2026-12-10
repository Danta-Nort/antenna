// SPDX-License-Identifier: AGPL-3.0-only
//! Group conversations (x-control/8, CONTROL §40, PROTOCOL §28, D-153…D-156; experimental). Owner commands only:
//! group messages reach no agent in this stage (§28.6), so all of these are absent from `AgentRequest`, the MCP
//! server and the agent CLI.

use antenna_proto::control::{
    GroupAdminReq, GroupCallKeysReq, GroupCallRef, GroupCallSfuReq, GroupCallStartReq, GroupCreate,
    GroupInviteReq, GroupMessageStatusReq, GroupMessagesReq, GroupPhoto, GroupReadReq, GroupRef,
    GroupRemove, GroupRename, GroupSend, GroupSendFile, GroupSetReq, Reply,
};

use super::{Answer, b, session};
use crate::node::Node;
use antenna_proto::control::Request;

/// Every group request (the owner dispatcher's one arm for them).
pub(crate) async fn execute(node: &Node, req: Request) -> Answer {
    match req {
        Request::GroupCreate(r) => create(node, r).await,
        Request::GroupInvite(r) => invite(node, r).await,
        Request::GroupAccept(r) => accept(node, r).await,
        Request::GroupDecline(r) => decline(node, r).await,
        Request::GroupSend(r) => send(node, r).await,
        Request::GroupSendFile(r) => send_file(node, r).await,
        Request::GroupRemove(r) => remove(node, r).await,
        Request::GroupLeave(r) => leave(node, r).await,
        Request::GroupList(_) => list(node).await,
        Request::GroupMessages(r) => messages(node, r).await,
        Request::GroupRename(r) => rename(node, r).await,
        Request::GroupPhoto(r) => photo(node, r).await,
        Request::GroupMessageStatus(r) => message_status(node, r).await,
        Request::GroupAdmin(r) => admin(node, r).await,
        Request::GroupSet(r) => set(node, r).await,
        Request::GroupRead(r) => read(node, r).await,
        Request::GroupCallKeys(r) => call_keys(node, r).await,
        Request::GroupCallStart(r) => call_start(node, r).await,
        Request::GroupCallJoin(r) => call_join(node, r).await,
        Request::GroupCallLeave(r) => call_leave(node, r).await,
        Request::GroupCalls(r) => calls(node, r).await,
        Request::GroupCallSfu(r) => call_sfu(node, r).await,
        _ => Err(b(crate::error::Error::internal("not a group request"))),
    }
}

/// `group_create`.
pub(crate) async fn create(node: &Node, req: GroupCreate) -> Answer {
    Ok(Reply::Group(
        session(node).await?.group_create(&req.name).map_err(b)?,
    ))
}

/// `group_invite`.
pub(crate) async fn invite(node: &Node, req: GroupInviteReq) -> Answer {
    Ok(Reply::Group(
        session(node)
            .await?
            .group_invite(&req.group, &req.contact)
            .await
            .map_err(b)?,
    ))
}

/// `group_accept`.
pub(crate) async fn accept(node: &Node, req: GroupRef) -> Answer {
    Ok(Reply::Group(
        session(node).await?.group_accept(&req.group).map_err(b)?,
    ))
}

/// `group_decline`.
pub(crate) async fn decline(node: &Node, req: GroupRef) -> Answer {
    Ok(Reply::Group(
        session(node).await?.group_decline(&req.group).map_err(b)?,
    ))
}

/// `group_send`.
pub(crate) async fn send(node: &Node, req: GroupSend) -> Answer {
    Ok(Reply::GroupSent(
        session(node)
            .await?
            .group_send(&req.group, &req.text, req.reply_to.as_deref())
            .map_err(b)?,
    ))
}

/// `group_send_file` (D-172). Boxed: checking, encrypting and copying a file is a large future, and inlined it would
/// grow every owner request's future (the dispatcher's size is its largest arm's) past a debug build's worker stack.
pub(crate) async fn send_file(node: &Node, req: GroupSendFile) -> Answer {
    let s = session(node).await?;
    Ok(Reply::GroupSent(
        Box::pin(s.group_send_file(req)).await.map_err(b)?,
    ))
}

/// `group_remove`.
pub(crate) async fn remove(node: &Node, req: GroupRemove) -> Answer {
    Ok(Reply::Group(
        session(node)
            .await?
            .group_remove(&req.group, &req.member)
            .map_err(b)?,
    ))
}

/// `group_leave`.
pub(crate) async fn leave(node: &Node, req: GroupRef) -> Answer {
    Ok(Reply::Group(
        session(node).await?.group_leave(&req.group).map_err(b)?,
    ))
}

/// `group_rename` (D-175).
pub(crate) async fn rename(node: &Node, req: GroupRename) -> Answer {
    Ok(Reply::Group(
        session(node)
            .await?
            .group_rename(&req.group, &req.name)
            .map_err(b)?,
    ))
}

/// `group_photo` (D-175). Boxed: the photo's check is a large future (see `send_file`).
pub(crate) async fn photo(node: &Node, req: GroupPhoto) -> Answer {
    let s = session(node).await?;
    Ok(Reply::Group(
        Box::pin(s.group_photo(&req.group, req.path.as_deref(), req.remove))
            .await
            .map_err(b)?,
    ))
}

/// `group_list`.
pub(crate) async fn list(node: &Node) -> Answer {
    Ok(Reply::Groups {
        groups: session(node).await?.group_list().map_err(b)?,
    })
}

/// `group_admin` (D-197).
pub(crate) async fn admin(node: &Node, req: GroupAdminReq) -> Answer {
    Ok(Reply::Group(
        session(node)
            .await?
            .group_admin(&req.group, &req.member, req.admin)
            .map_err(b)?,
    ))
}

/// `group_set` (D-197).
pub(crate) async fn set(node: &Node, req: GroupSetReq) -> Answer {
    Ok(Reply::Group(
        session(node)
            .await?
            .group_set(&req.group, req.muted, req.blocked)
            .map_err(b)?,
    ))
}

/// `group_read` (D-198).
pub(crate) async fn read(node: &Node, req: GroupReadReq) -> Answer {
    let told = session(node)
        .await?
        .group_read(&req.group, &req.id)
        .map_err(b)?;
    Ok(Reply::Done {
        state: if told { "told" } else { "nothing" }.into(),
    })
}

/// `group_call_keys` (D-202): the public part only; the key stays in the daemon.
pub(crate) async fn call_keys(node: &Node, req: GroupCallKeysReq) -> Answer {
    Ok(Reply::GroupCallKeys(
        session(node)
            .await?
            .group_call_keys_view(&req.group, req.suite)
            .map_err(b)?,
    ))
}

/// `group_call_start` (D-210): the reply carries the SFU join token, never a key.
pub(crate) async fn call_start(node: &Node, req: GroupCallStartReq) -> Answer {
    Ok(Reply::GroupCall(
        session(node)
            .await?
            .group_call_start(&req.group, req.video)
            .map_err(b)?,
    ))
}

/// `group_call_join` (D-210).
pub(crate) async fn call_join(node: &Node, req: GroupCallRef) -> Answer {
    Ok(Reply::GroupCall(
        session(node)
            .await?
            .group_call_join(&req.group, &req.call)
            .map_err(b)?,
    ))
}

/// `group_call_leave` (D-210).
pub(crate) async fn call_leave(node: &Node, req: GroupCallRef) -> Answer {
    session(node)
        .await?
        .group_call_leave(&req.group, &req.call)
        .map_err(b)?;
    Ok(Reply::Done {
        state: "left".into(),
    })
}

/// `group_calls` (D-210).
pub(crate) async fn calls(node: &Node, req: GroupRef) -> Answer {
    Ok(Reply::GroupCalls(
        session(node).await?.group_calls(&req.group).map_err(b)?,
    ))
}

/// `group_call_sfu` (D-210): the secret goes into the store and never comes back.
pub(crate) async fn call_sfu(node: &Node, req: GroupCallSfuReq) -> Answer {
    Ok(Reply::GroupCallSfu(
        session(node).await?.group_call_sfu(req).map_err(b)?,
    ))
}

/// `group_message_status` (D-191).
pub(crate) async fn message_status(node: &Node, req: GroupMessageStatusReq) -> Answer {
    Ok(Reply::GroupMessageStatus(
        session(node)
            .await?
            .group_message_status(&req.group, req.id.as_deref())
            .map_err(b)?,
    ))
}

/// `group_messages`.
pub(crate) async fn messages(node: &Node, req: GroupMessagesReq) -> Answer {
    Ok(Reply::GroupMessages(
        session(node)
            .await?
            .group_messages(&req.group, req.limit)
            .map_err(b)?,
    ))
}
