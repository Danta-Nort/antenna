// SPDX-License-Identifier: AGPL-3.0-only
//! The owner's answers to message requests (CONTACTS §6.4) and verification after the fact (§5).

use std::sync::{Arc, PoisonError};

use antenna_proto::{
    LinkId,
    contact::ContactMsg,
    control::{RequestInfo, VerifyInfo, code, contacts::VERIFY_QR_PREFIX},
    pairing::V1,
};

use super::ContactState;
use crate::{
    crypto,
    error::{Error, Result},
    events::NodeEvent,
    node::Session,
    pairing::calc,
    store::LinkRow,
};

/// How long a joiner's `join` answer waits for the inviter's `accepted` (D-206): it comes over the relay right after
/// the pairing, well within this on a working network.
const JOINED_WAIT: std::time::Duration = std::time::Duration::from_secs(5);

impl Session {
    /// Pending requests, oldest first (no text).
    pub fn requests_list(&self) -> Result<Vec<RequestInfo>> {
        let ids: Vec<LinkId> = self
            .db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .links_in_state(ContactState::Request)?;
        let mut out: Vec<RequestInfo> = ids.iter().filter_map(|l| self.request_info(l)).collect();
        out.sort_by_key(|r| r.created_ms);
        Ok(out)
    }

    /// The link of a request, by its ID or the link's label.
    pub(crate) fn request_row(&self, id: &str) -> Result<LinkRow> {
        let row = self
            .find_link(id)
            .map_err(|_| Error::new(code::NOT_FOUND, format!("no message request {id:?}")))?;
        if self.contact_state(&row.link_id) != ContactState::Request {
            return Err(Error::new(
                code::NOT_FOUND,
                format!("{id:?} is not a message request"),
            ));
        }
        Ok(row)
    }

    /// Accept: the link becomes an ordinary contact at the level the owner chose (default: the invite's, else 2,
    /// D-25), the waiting messages show in the chat, `accepted` goes to the sender.
    pub(crate) async fn request_accept(
        self: &Arc<Self>,
        link: &LinkId,
        trust: Option<u8>,
    ) -> Result<()> {
        if let Some(t) = trust {
            self.db
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .set_accept_trust(link, t)?;
        }
        // A request that came through the inbox is answered through the adder's mailbox, before anything the link
        // queues (PROTOCOL §29.8); one made by a live pairing by the `accepted` frame
        let dropped = self.cfg.pairing_tamper == crate::pairing::Tamper::DropAccepted;
        if !self.async_accept(link).await? && !dropped {
            let frame = antenna_proto::to_cbor(&ContactMsg::Accepted {})?;
            self.db
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .due_set(link, &frame)?;
        }
        self.become_active(link).await?;
        // Came through a group's link (D-197): invited to the group now
        self.group_link_accepted(*link);
        // What waited appears now as new messages for the owner (they were held out of chats and agents)
        if let Ok(rt) = self.rt(link) {
            rt.shared.inbox.send_modify(|v| *v += 1);
        }
        Ok(())
    }

    /// Decline (and Block): the link and its messages go locally, nothing is sent; the sender's chat keeps saying
    /// "waiting" (CONTACTS §6.4). Block also remembers a proven `@name` for the address invite (§7).
    pub(crate) async fn request_decline(
        self: &Arc<Self>,
        link: &LinkId,
        block: bool,
    ) -> Result<()> {
        if block {
            let name = self
                .db
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .link_contact(link)?
                .and_then(|c| c.req_username);
            if let Some(n) = name {
                self.db
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .block_username(&n, crate::now_ms())?;
            }
        }
        self.request_remove(link).await
    }

    /// The `join` answer of a v2 joiner (D-206): the inviter of a `link` or `qr` invite added the contact at once and
    /// sends `accepted` right after the pairing, so the answer waits for it a little and says what the person has
    /// now (`active`, the chosen level). An inviter of a release before D-206 holds a `link` as a request: after the
    /// wait the answer says `requested`, as before.
    pub(crate) async fn joined_reply(
        &self,
        link: &LinkId,
        mut reply: antenna_proto::control::LinkedReply,
    ) -> antenna_proto::control::LinkedReply {
        let until = std::time::Instant::now() + JOINED_WAIT;
        while self.contact_state(link) == ContactState::Requested
            && std::time::Instant::now() < until
            && !self.is_closed()
        {
            tokio::time::sleep(std::time::Duration::from_millis(100)).await;
        }
        if self.contact_state(link) == ContactState::Active
            && let Ok(now) = self.linked_reply(link).await
        {
            reply.trust = now.trust;
            reply.net_mode = now.net_mode;
            reply.state = now.state;
        }
        reply
    }

    /// The `linked` answer for a contact that exists (after `request_accept`).
    pub(crate) async fn linked_reply(
        &self,
        link: &LinkId,
    ) -> Result<antenna_proto::control::LinkedReply> {
        let all = self.contacts().await?;
        let c = all
            .contacts
            .into_iter()
            .find(|c| c.link_id == link.to_hex())
            .ok_or_else(|| Error::new(code::NOT_FOUND, "no such contact"))?;
        Ok(antenna_proto::control::LinkedReply {
            contact: c.label,
            link_id: c.link_id,
            trust: c.trust,
            net_mode: c.net_mode,
            kx_group: c.transport.pairing_kx_group,
            pairing_ms: 0,
            pair_version: None,
            via: c.via,
            verified: c.verified,
            state: c.state,
        })
    }

    /// `verify_code`: the security code and the verify QR of a v2 link (CONTACTS §5.1, §5.2); a v1 link was
    /// verified when it was added and shows no code (§5.3).
    pub fn verify_code(&self, contact: &str) -> Result<VerifyInfo> {
        let row = self.find_link(contact)?;
        let c = self
            .db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .link_contact(&row.link_id)?
            .ok_or_else(|| Error::new(code::NOT_FOUND, "no such contact"))?;
        // A link made through a request inbox has its `TH` once the adder's nonce came (PROTOCOL §29.8)
        let ready = super::inbox::code_ready(
            self.db
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .conn(),
            &row.link_id,
        )?;
        let v2 = c.pair_version != V1 && ready;
        let sas = v2.then(|| calc::sas(&c.th));
        Ok(VerifyInfo {
            contact: c.label,
            verified: c.verified,
            via: c.via.as_str().into(),
            sas_emoji: sas.as_deref().and_then(antenna_proto::sas::to_emoji),
            sas,
            qr: v2.then(|| {
                format!(
                    "{VERIFY_QR_PREFIX}{}",
                    data_encoding::BASE64URL_NOPAD.encode(&calc::verify_qr(&c.th))
                )
            }),
        })
    }

    /// `verify_mark`: `code` after the people compared the codes; `qr` with the value scanned from the other's
    /// screen, which must equal this link's `VQ` (constant time). Each side keeps its own mark (CONTACTS §5).
    pub async fn verify_mark(
        &self,
        contact: &str,
        how: &str,
        value: Option<&str>,
    ) -> Result<VerifyInfo> {
        let row = self.find_link(contact)?;
        let c = self
            .db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .link_contact(&row.link_id)?
            .ok_or_else(|| Error::new(code::NOT_FOUND, "no such contact"))?;
        if c.pair_version == V1 {
            return self.verify_code(contact);
        }
        let ready = super::inbox::code_ready(
            self.db
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .conn(),
            &row.link_id,
        )?;
        if !ready {
            return Err(Error::new(
                code::NOT_ACCEPTED,
                "the security code is ready once the contact's first message after the request has arrived",
            ));
        }
        if how == "qr" {
            let v = value.unwrap_or_default().trim();
            let b64 = v.strip_prefix(VERIFY_QR_PREFIX).unwrap_or(v);
            let got = data_encoding::BASE64URL_NOPAD
                .decode(b64.as_bytes())
                .unwrap_or_default();
            if !crypto::ct_eq(&got, &calc::verify_qr(&c.th)) {
                return Err(Error::new(
                    code::SAS_MISMATCH,
                    "this code is not the one of this contact: the link may be intercepted; delete it and add the \
                     contact again in person",
                ));
            }
        }
        self.db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .set_key_verified(&row.link_id)?;
        // A courtesy for the other screen (never proof there: each side trusts only its own check)
        if how == "qr"
            && let Ok(rt) = self.rt(&row.link_id)
        {
            let shared = rt.shared.clone();
            tokio::spawn(async move {
                let _ = shared.contact_send(&ContactMsg::Verified {}).await;
            });
        }
        let _ = self.events.send(NodeEvent::ContactState {
            link: Some(row.link_id),
            contact: c.label,
            state: c.state.as_str(),
            verified: true,
        });
        self.verify_code(contact)
    }
}

/// Whether a request's name (stored without control and direction characters) is the name one of this node's contacts
/// shows: the owner's label for it or the contact's own name (D-185), compared without case or the spaces at either
/// end. A stranger who calls themselves "Mom" is then marked "Not your contact Mom" (CONTACTS §6.4 as amended
/// 2026-12-05); the proven `@name` stays the real check.
pub(crate) fn name_like_contact(
    conn: &rusqlite::Connection,
    link: &LinkId,
    name: &str,
) -> Result<bool> {
    let key = |s: &str| antenna_proto::profile::strip_name(s).to_lowercase();
    let wanted = key(name);
    if wanted.is_empty() {
        return Ok(false);
    }
    let mut st = conn.prepare(
        "SELECT c.label, l.peer_name FROM links l JOIN contacts c ON c.id = l.contact_id
         WHERE l.state = 'active' AND l.contact_state = 'active' AND l.link_id != ?1",
    )?;
    let rows = st.query_map(rusqlite::params![&link.0[..]], |r| {
        Ok((r.get::<_, String>(0)?, r.get::<_, Option<String>>(1)?))
    })?;
    for r in rows {
        let (label, own) = r?;
        if key(&label) == wanted || own.is_some_and(|o| key(&o) == wanted) {
            return Ok(true);
        }
    }
    Ok(false)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A request named like a contact is marked whatever its case, spaces or direction characters, by the owner's label
    /// or the contact's own name; other requests and removed links are not contacts. Negative control:
    /// with the comparison made case-sensitive, "MOM " was not marked.
    #[test]
    fn a_request_named_like_a_contact_is_marked() {
        let c = rusqlite::Connection::open_in_memory().unwrap();
        c.execute_batch(
            "CREATE TABLE contacts(id INTEGER PRIMARY KEY, label TEXT NOT NULL);
             CREATE TABLE links(link_id BLOB PRIMARY KEY, contact_id INTEGER, state TEXT, contact_state TEXT,
               peer_name TEXT);
             INSERT INTO contacts VALUES (1, 'Mom'), (2, 'contact-bb6c33ad'), (3, 'Stranger'), (4, 'Old friend');
             INSERT INTO links VALUES (x'01', 1, 'active', 'active', NULL),
               (x'02', 2, 'active', 'active', 'Maria Ivanova'),
               (x'03', 3, 'active', 'request', NULL),
               (x'04', 4, 'revoked', 'active', NULL);",
        )
        .unwrap();
        let req = LinkId([9; 32]);
        let like = |n: &str| name_like_contact(&c, &req, n).unwrap();
        assert!(like("Mom"));
        assert!(like(" MOM "));
        assert!(like("Mom\u{202E}"));
        assert!(like("maria ivanova"), "the contact's own name counts");
        assert!(!like("Stranger"), "another request is not a contact");
        assert!(!like("Old friend"), "a removed link is not a contact");
        assert!(!like("Mo m"));
        assert!(!like(""));
    }
}
