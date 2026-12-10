// SPDX-License-Identifier: AGPL-3.0-only
//! A link's side of message requests (CONTACTS §6, PROTOCOL §29.4; D-171, experimental): the `contact` frames and the
//! hold rules a link applies while it is not an ordinary contact yet.

use std::sync::{Arc, PoisonError};

use antenna_proto::{
    RoutingBlob,
    contact::{ContactMsg, MAX_WAITING, MAX_WAITING_TEXT},
    control::code,
    envelope::{Body, MessageType},
    link::{LinkRequest, LinkResponse},
};
use zeroize::Zeroizing;

use super::{LinkShared, request};
use crate::{
    contacts::{ContactState, Job, state_of},
    error::{Error, Result},
};

impl LinkShared {
    /// Where the contact stands (D-171).
    pub(crate) fn contact_state(&self) -> ContactState {
        state_of(&self.held, &self.link_id)
    }

    /// Sends one `contact` frame over the live connection (or a new one).
    pub(crate) async fn contact_send(self: &Arc<Self>, msg: &ContactMsg) -> Result<()> {
        let conn = self.connect_raw().await?;
        let pt = Zeroizing::new(antenna_proto::to_cbor(msg)?);
        let me = self.clone();
        let blob = tokio::task::spawn_blocking(move || me.seal_ephemeral(&pt))
            .await
            .map_err(|e| Error::internal(e.to_string()))??;
        self.touch();
        match request(&conn, &LinkRequest::Contact { blob }).await? {
            LinkResponse::Ok => Ok(()),
            LinkResponse::Rejected { reason } => Err(Error::new(
                code::REJECTED,
                format!(
                    "the contact refused the frame: {}",
                    reason.chars().take(32).collect::<String>()
                ),
            )),
            other => Err(Error::network(format!("contact: {other:?}"))),
        }
    }

    /// A `contact` frame from the contact: checked here, acted on by the session.
    pub(super) async fn serve_contact(self: &Arc<Self>, blob: RoutingBlob) -> LinkResponse {
        let reject = |reason: &str| LinkResponse::Rejected {
            reason: reason.into(),
        };
        let me = self.clone();
        let msg = match tokio::task::spawn_blocking(move || me.open_ephemeral(&blob)).await {
            Ok(Ok(pt)) => antenna_proto::from_cbor::<ContactMsg>(&pt)
                .ok()
                .filter(ContactMsg::valid),
            _ => None,
        };
        let Some(msg) = msg else {
            return reject("malformed");
        };
        let state = self.contact_state();
        let job = match msg {
            // Only the side that was added sends a request, once, on a link made with v2
            ContactMsg::Request(r)
                if matches!(state, ContactState::Request | ContactState::Active) =>
            {
                Job::Request(self.link_id, r)
            }
            ContactMsg::Accepted {} if state == ContactState::Requested => {
                Job::Accepted(self.link_id)
            }
            // A repeat after the state moved on (the answer was lost): nothing to do
            ContactMsg::Accepted {} | ContactMsg::Request(_) => return LinkResponse::Ok,
            ContactMsg::Verified {} => Job::Verified(self.link_id),
            // Only from an accepted contact; the session keeps it only on a Support node (D-183)
            ContactMsg::Diag(d) if state == ContactState::Active => Job::Diag(Box::new(d)),
            ContactMsg::Diag(_) => return reject("not accepted"),
        };
        let _ = self.contact_jobs.send(job);
        LinkResponse::Ok
    }

    /// What this side may write on the link (CONTACTS §6.2): nothing while it is a request to answer; while waiting
    /// for acceptance only the owner's text, at most 3 messages of at most 4 KB.
    pub(crate) fn contact_gate(
        &self,
        kind: MessageType,
        body: &Body,
        agent: Option<&str>,
    ) -> Result<()> {
        match self.contact_state() {
            ContactState::Active => Ok(()),
            ContactState::Request => Err(Error::new(
                code::NOT_ACCEPTED,
                "this is a message request: accept it first (`antenna request accept`)",
            )),
            ContactState::Requested | ContactState::Pending => {
                let text = match (kind, body) {
                    (MessageType::Text, Body::Text(t)) if agent.is_none() => t,
                    _ => {
                        return Err(Error::new(
                            code::NOT_ACCEPTED,
                            "until the contact accepts the request only your text messages go",
                        ));
                    }
                };
                if text.len() > MAX_WAITING_TEXT {
                    return Err(Error::new(
                        code::TEXT_TOO_LONG,
                        "until the contact accepts, a message is at most 4 KB",
                    ));
                }
                let sent = self
                    .db
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .own_texts(&self.link_id)?;
                let flood = self.cfg.pairing_tamper == crate::pairing::Tamper::RequestFlood;
                if sent >= MAX_WAITING && !flood {
                    return Err(Error::new(
                        code::NOT_ACCEPTED,
                        "three messages went with the request; the rest go when the contact accepts",
                    ));
                }
                Ok(())
            }
        }
    }

    /// A message from the contact while this side holds a request (CONTACTS §6.4): text only, not to an agent, at most
    /// 4 KB, at most 3 kept; anything else is refused. `None` when the link is an ordinary contact.
    pub(crate) fn request_refusal(
        &self,
        conn: &rusqlite::Connection,
        kind: MessageType,
        body: &Body,
        to_agent: bool,
    ) -> Option<LinkResponse> {
        if self.contact_state() != ContactState::Request {
            return None;
        }
        let reject = |r: &str| Some(LinkResponse::Rejected { reason: r.into() });
        match (kind, body) {
            // Not to an agent: a request reaches no agent (CONTACTS §6.4)
            (MessageType::Text, Body::Text(t)) if t.len() <= MAX_WAITING_TEXT && !to_agent => {}
            _ => return reject("request"),
        }
        let kept: i64 = conn
            .query_row(
                "SELECT count(*) FROM messages WHERE link_id = ?1 AND direction = 'in' AND kind = 'text'",
                rusqlite::params![&self.link_id.0[..]],
                |r| r.get(0),
            )
            .unwrap_or(i64::MAX);
        let kept = kept.max(0) as u64;
        if kept >= MAX_WAITING {
            return reject("request_full");
        }
        None
    }

    /// The link is not an ordinary contact yet: nothing of it reaches chats, agents, wakes or receipts.
    pub(crate) fn held(&self) -> bool {
        self.contact_state() != ContactState::Active
    }

    /// A message from the contact reached this side while it is `requested`, waiting for the contact's `accepted`
    /// frame. Only a contact that accepted writes on the link (CONTACTS §6.2: a `request` side sends nothing), and the
    /// frame goes on its own retry while the contact's queue goes on the first connection, so the message can come
    /// first. The session takes it as the acceptance (the frame proves no more: both come from the contact's link
    /// keys). Returns whether the link is `requested`: the caller then refuses the message for now.
    pub(crate) fn contact_wrote_while_requested(&self) -> bool {
        if self.contact_state() != ContactState::Requested {
            return false;
        }
        let _ = self.contact_jobs.send(Job::Accepted(self.link_id));
        true
    }

    /// A request took a message: the session updates its quiet line.
    pub(crate) fn request_took_message(&self) {
        let _ = self.contact_jobs.send(Job::RequestMessage(self.link_id));
    }
}
