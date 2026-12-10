// SPDX-License-Identifier: AGPL-3.0-only
//! Adding contacts (CONTROL §41): message requests, adding by @name, the owner's @name.

use antenna_proto::control::{Reply, Request};

use super::Owner;
use crate::client::CliResult;
use crate::{
    AddArgs, CloseArgs, PendingArgs, PendingCommand, RequestsArgs, RequestsCommand, RingArgs,
    UsernameArgs, UsernameCommand,
};

/// `antenna pending [cancel <id>]`.
pub(super) async fn pending(o: &Owner, a: &PendingArgs) -> CliResult<Reply> {
    match &a.cmd {
        None => o.call(Request::Contacts {}).await,
        Some(PendingCommand::Cancel { id }) => {
            o.call(Request::PendingCancel { id: id.clone() }).await
        }
    }
}

/// `antenna requests [open|accept|decline|block <id>]`.
pub(super) async fn requests(o: &Owner, a: &RequestsArgs) -> CliResult<Reply> {
    match &a.cmd {
        None => o.call(Request::Requests {}).await,
        Some(RequestsCommand::Open { id }) => o.call(Request::RequestOpen { id: id.clone() }).await,
        Some(RequestsCommand::Accept { id, trust, pw }) => {
            o.call_pw(pw, |password| Request::RequestAccept {
                id: id.clone(),
                trust: *trust,
                password,
            })
            .await
        }
        Some(RequestsCommand::Decline { id }) => {
            o.call(Request::RequestDecline { id: id.clone() }).await
        }
        Some(RequestsCommand::Block { id }) => {
            o.call(Request::RequestBlock { id: id.clone() }).await
        }
    }
}

/// `antenna add @name`.
pub(super) async fn add(o: &Owner, a: &AddArgs) -> CliResult<Reply> {
    let username = a.username.trim().trim_start_matches('@').to_string();
    // The built-in Support contact takes no password: its address and level are the build's (D-180)
    if antenna_proto::directory::is_support_name(&username) {
        return o
            .call(Request::ContactAdd {
                username,
                trust: a.trust,
                label: a.label.clone(),
                name: a.name.clone(),
                password: String::new(),
            })
            .await;
    }
    o.call_pw(&a.pw, |password| Request::ContactAdd {
        username: username.clone(),
        trust: a.trust,
        label: a.label.clone(),
        name: a.name.clone(),
        password,
    })
    .await
}

/// `antenna close <contact> [level]` (CONTROL §42): without a level, where the wake signal stands.
pub(super) async fn close(o: &Owner, a: &CloseArgs) -> CliResult<Reply> {
    match &a.level {
        None => {
            o.call(Request::RingState {
                contact: a.contact.clone(),
            })
            .await
        }
        Some(level) => {
            o.call(Request::ClosenessSet {
                contact: a.contact.clone(),
                level: level.to_ascii_lowercase(),
            })
            .await
        }
    }
}

/// `antenna ring <contact> [--sos]` (CONTROL §42).
pub(super) async fn ring(o: &Owner, a: &RingArgs) -> CliResult<Reply> {
    o.call(Request::RingSend {
        contact: a.contact.clone(),
        kind: if a.sos { "sos" } else { "wake" }.into(),
    })
    .await
}

/// `antenna username [set|hide|remove|profile]`.
pub(super) async fn username(o: &Owner, a: &UsernameArgs) -> CliResult<Reply> {
    match &a.cmd {
        None => o.call(Request::UsernameGet {}).await,
        Some(UsernameCommand::Set { name }) => {
            o.call(Request::UsernameSet {
                name: name.trim().trim_start_matches('@').to_string(),
            })
            .await
        }
        Some(UsernameCommand::Hide) => o.call(Request::UsernameHide {}).await,
        Some(UsernameCommand::Remove) => o.call(Request::UsernameRemove {}).await,
        Some(UsernameCommand::Profile { state }) => {
            o.call(Request::UsernameProfile {
                shared: state == "on",
            })
            .await
        }
    }
}
