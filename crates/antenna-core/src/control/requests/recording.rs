// SPDX-License-Identifier: AGPL-3.0-only
//! Recording a call with everyone's consent (CONTROL §43, PROTOCOL §26.8, D-176; experimental): owner commands, an
//! owner session, no password. The daemon decides whether anything may be recorded; the app only asks it.

use antenna_proto::{
    call::record::RecordConsent,
    control::{
        RecordAskReq, RecordCallReq, RecordConsentReq, RecordDecideReq, RecordScreenReq, Reply,
    },
};

use super::{Answer, b, session};
use crate::node::Node;

/// `record_ask`.
pub(crate) async fn ask(node: &Node, r: RecordAskReq) -> Answer {
    Ok(Reply::Recording(
        session(node)
            .await?
            .record_ask(&r.call, r.kinds)
            .map_err(b)?,
    ))
}

/// `record_consent`.
pub(crate) async fn consent(node: &Node, r: RecordConsentReq) -> Answer {
    let c = RecordConsent {
        audio: r.audio,
        video: r.video,
        cannot: r.cannot,
    };
    Ok(Reply::Recording(
        session(node).await?.record_consent(&r.call, c).map_err(b)?,
    ))
}

/// `record_stop`.
pub(crate) async fn stop(node: &Node, r: RecordCallReq) -> Answer {
    Ok(Reply::Recording(
        session(node).await?.record_stop(&r.call).map_err(b)?,
    ))
}

/// `record_decide`.
pub(crate) async fn decide(node: &Node, r: RecordDecideReq) -> Answer {
    Ok(Reply::Recording(
        Box::pin(session(node).await?.record_decide(&r.call, r.choice))
            .await
            .map_err(b)?,
    ))
}

/// `record_delete`.
pub(crate) async fn delete(node: &Node, r: RecordCallReq) -> Answer {
    Ok(Reply::Recordings(
        session(node).await?.record_delete(&r.call).map_err(b)?,
    ))
}

/// `recordings`.
pub(crate) async fn list(node: &Node) -> Answer {
    Ok(Reply::Recordings(
        session(node).await?.recordings().map_err(b)?,
    ))
}

/// `record_screen`.
pub(crate) async fn screen(node: &Node, r: RecordScreenReq) -> Answer {
    session(node)
        .await?
        .record_screen(&r.call, r.captured)
        .map_err(b)?;
    Ok(Reply::Done {
        state: "sent".into(),
    })
}
