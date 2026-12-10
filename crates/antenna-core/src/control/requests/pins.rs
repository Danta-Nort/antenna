// SPDX-License-Identifier: AGPL-3.0-only
//! A phone's PIN and an added password (`docs/CONTROL.md` §39, D-170). The password (or the PIN) of `pin_set`,
//! `pin_remove` and `password_set` was checked in `authorize`, as for every password command.

use antenna_proto::control::{ErrorBody, Reply, code};
use zeroize::Zeroizing;

use super::{Answer, b};
use crate::node::Node;

/// A wrong PIN or a PIN that has to wait, as the client gets it: with the wait the PIN slot now asks for
/// (`retry_after_ms`), read from the slot when the error goes out.
pub(crate) async fn with_wait(node: &Node, mut body: ErrorBody) -> ErrorBody {
    if body.code == code::WRONG_PIN || body.code == code::PIN_WAIT {
        body.retry_after_ms = node.pin_status().await.ok().and_then(|s| s.retry_after_ms);
    }
    body
}

/// `pin_status`: no session, any state.
pub(crate) async fn status(node: &Node) -> Answer {
    Ok(Reply::PinStatus(node.pin_status().await.map_err(b)?))
}

/// `pin_set`.
pub(crate) async fn set(node: &Node, password: String, pin: String) -> Answer {
    let auth = Zeroizing::new(password);
    node.pin_set(&auth, Zeroizing::new(pin)).await.map_err(b)?;
    Ok(Reply::Done {
        state: "pin_set".into(),
    })
}

/// `pin_remove`.
pub(crate) async fn remove(node: &Node, password: String) -> Answer {
    let auth = Zeroizing::new(password);
    node.pin_remove(&auth).await.map_err(b)?;
    Ok(Reply::Done {
        state: "pin_removed".into(),
    })
}

/// `password_set`.
pub(crate) async fn password_set(node: &Node, password: String, new_password: String) -> Answer {
    let auth = Zeroizing::new(password);
    node.password_set(&auth, Zeroizing::new(new_password))
        .await
        .map_err(b)?;
    Ok(Reply::Done {
        state: "password_set".into(),
    })
}
