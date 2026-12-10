// SPDX-License-Identifier: AGPL-3.0-only
//! The built-in Support contact (D-180, experimental).
//!
//! **In every app.** `contact_add` with the name [`SUPPORT_NAME`] pairs with the address pinned in the build
//! ([`DEFAULT_SUPPORT_LINK`], `NodeConfig::support_link`) instead of asking the directory, at the fixed level
//! [`SUPPORT_TRUST`] (relay only: the person's address stays hidden from us), and needs no password: the target and
//! the level are the build's, not a choice the owner makes. It is idempotent: a node that has Support (a link or a
//! pending contact) gets that back. The name is reserved in the directory, so no one else's contact can carry it.
//!
//! **On the Support node.** `antennad --service-address <level>` keeps a permanent address invite that is published
//! nowhere: its link is written to [`SERVICE_LINK_FILE`] in the data directory and goes into the build. Every message
//! request is accepted at once at that level, so people's messages and files arrive without anyone tapping Accept.

use std::sync::{Arc, PoisonError};

use antenna_proto::{
    LinkId,
    control::{Reply, code},
    directory::{SUPPORT_NAME, SUPPORT_TRUST},
    invite::InviteLink,
};
use ed25519_dalek::SigningKey;
use zeroize::Zeroizing;

use super::{ContactState, username::OwnName};
use crate::{
    crypto,
    error::{Error, Result},
    node::Session,
};

/// The Support node's address (D-180): the link its `--service-address` wrote (relay `euc1-1.relay.n0.iroh.link`,
/// pinned with `--relay` on the node). Empty: this build has no Support contact.
pub const DEFAULT_SUPPORT_LINK: &str = "https://antenna.contact/#hfkzqs6l6lpe6ses3hmgmyz4agieiyizc4ly5a2i4kged3ipqgwq.4kb2hafse2pbpqb4rdmclkglgeh5o6ph34jm5rfo4zhmtjrpmoeq.aHR0cHM6Ly9ldWMxLTEucmVsYXkubjAuaXJvaC5saW5rLi8";

/// The state of the own-name row of a service node: an address with no name in any directory.
pub(crate) const SERVICE_STATE: &str = "service";

/// Pairing attempts a service address takes in an hour (an ordinary `@name` takes 30, CONTACTS §4.1).
pub(crate) const SERVICE_ATTEMPTS_PER_HOUR: usize = 3600;

/// The file in the data directory where a service node writes its address link (0600).
pub const SERVICE_LINK_FILE: &str = "service-address.link";

/// The label a new Support contact gets.
pub const SUPPORT_LABEL: &str = "Antenna Support";

impl Session {
    /// `contact_add @user` when the person is here already (D-193): their ordinary contact or our unanswered add, as it
    /// is; their waiting request to us, accepted at `trust`; a pending add of them, as it is. `None`: not here.
    pub(super) async fn same_person(
        self: &Arc<Self>,
        user: &str,
        trust: u8,
    ) -> Result<Option<Reply>> {
        let all = self
            .db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .link_contacts()?;
        let mine: Vec<(LinkId, ContactState)> = all
            .into_iter()
            .filter(|(_, c)| c.req_username.as_deref() == Some(user))
            .map(|(id, c)| (LinkId(id), c.state))
            .collect();
        if let Some((id, _)) = mine
            .iter()
            .find(|(_, s)| matches!(s, ContactState::Active | ContactState::Requested))
        {
            return Ok(Some(Reply::Linked(self.linked_reply(id).await?)));
        }
        if let Some((id, _)) = mine.iter().find(|(_, s)| *s == ContactState::Request) {
            Box::pin(self.request_accept(id, Some(trust))).await?;
            return Ok(Some(Reply::Linked(self.linked_reply(id).await?)));
        }
        let pending = self
            .db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .pending_all()?
            .into_iter()
            .find(|p| p.username.as_deref() == Some(user));
        Ok(pending.map(|p| Reply::Pending(self.pending_info(&p))))
    }

    /// One link per person (D-193): a request from an `@name` that is already an ordinary contact here goes silently,
    /// and so does our own unanswered add of that person when nothing waits in it (two people who added each other at
    /// the same time keep the link that was accepted). Run by the contacts loop.
    pub(crate) async fn duplicates_round(self: &Arc<Self>) {
        let Ok(all) = self
            .db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .link_contacts()
        else {
            return;
        };
        let active: std::collections::HashSet<String> = all
            .values()
            .filter(|c| c.state == ContactState::Active)
            .filter_map(|c| c.req_username.clone())
            .collect();
        for (id, c) in all {
            let Some(user) = c.req_username.as_ref() else {
                continue;
            };
            if !active.contains(user) || c.state == ContactState::Active {
                continue;
            }
            let link = LinkId(id);
            match c.state {
                ContactState::Request => {
                    tracing::info!("contacts: a second request from a contact went");
                    let _ = Box::pin(self.request_remove(&link)).await;
                }
                ContactState::Requested | ContactState::Pending => {
                    let waiting = self
                        .db
                        .lock()
                        .unwrap_or_else(PoisonError::into_inner)
                        .waiting_of(None, Some(&link))
                        .map(|w| w.len())
                        .unwrap_or(1);
                    if waiting > 0 {
                        continue;
                    }
                    let row = self
                        .db
                        .lock()
                        .unwrap_or_else(PoisonError::into_inner)
                        .link(&link);
                    if let Ok(row) = row {
                        tracing::info!("contacts: our second add of a contact went");
                        let _ = Box::pin(self.revoke(&row, true)).await;
                    }
                }
                ContactState::Active => {}
            }
        }
    }

    /// The link of the Support contact, if this node has one.
    pub fn support_link_id(&self) -> Result<Option<LinkId>> {
        let all = self
            .db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .link_contacts()?;
        Ok(all
            .into_iter()
            .find(|(_, c)| c.req_username.as_deref() == Some(SUPPORT_NAME))
            .map(|(id, _)| LinkId(id)))
    }

    /// `contact_add` of [`SUPPORT_NAME`]: the pinned address at [`SUPPORT_TRUST`]; what exists comes back as it is.
    pub(super) async fn support_add(
        self: &Arc<Self>,
        label: Option<String>,
        name: String,
    ) -> Result<Reply> {
        if self.cfg.service_address.is_some() {
            return Err(Error::bad_request("a service node does not add Support"));
        }
        let link = self.cfg.support_link.trim().to_string();
        if link.is_empty() {
            return Err(Error::new(
                code::NOT_FOUND,
                "this build has no Support contact",
            ));
        }
        if let Some(id) = self.support_link_id()? {
            return Ok(Reply::Linked(self.linked_reply(&id).await?));
        }
        let pending = self
            .db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .pending_all()?
            .into_iter()
            .find(|p| p.username.as_deref() == Some(SUPPORT_NAME));
        if let Some(p) = pending {
            return Ok(Reply::Pending(self.pending_info(&p)));
        }
        let label = label
            .filter(|l| !l.trim().is_empty())
            .unwrap_or_else(|| SUPPORT_LABEL.into());
        Box::pin(self.add_by_address(
            Zeroizing::new(link),
            SUPPORT_NAME,
            SUPPORT_TRUST,
            Some(label),
            name,
        ))
        .await
    }

    /// `support_diag` (D-183): an error report sent live to Support over the link's E2E path; kept nowhere here.
    pub async fn support_diag(&self, report: antenna_proto::contact::DiagReport) -> Result<()> {
        if !report.valid() {
            return Err(Error::bad_request(
                "the report breaks the rules of a content-free report (docs/CONTROL.md §41)",
            ));
        }
        let link = self
            .support_link_id()?
            .ok_or_else(|| Error::new(code::NOT_FOUND, "no Support contact"))?;
        if self.contact_state(&link) != ContactState::Active {
            return Err(Error::new(
                code::NOT_ACCEPTED,
                "Support has not accepted yet",
            ));
        }
        let rt = self.rt(&link)?;
        rt.shared
            .contact_send(&antenna_proto::contact::ContactMsg::Diag(report))
            .await
    }

    /// On a service node (`NodeConfig::service_address`): the permanent address is made once, the requests left from
    /// before a restart are accepted, and the address link is written for the build before the address starts taking
    /// pairings. Returns false on any other node (the caller starts an ordinary `@name`'s address).
    pub(crate) fn service_start(self: &Arc<Self>) -> bool {
        let Some(trust) = self.cfg.service_address else {
            return false;
        };
        // An agent's node has an @name (its address is published); the Support node's address is published nowhere
        let n = match self.own_name() {
            Ok(Some(n)) => n,
            Ok(None) => {
                let n = OwnName {
                    shown: SUPPORT_LABEL.into(),
                    name: SUPPORT_NAME.into(),
                    state: SERVICE_STATE.into(),
                    ek: crypto::random_secret(),
                    secret: crypto::random_secret(),
                    seq: 0,
                    held_until_ms: None,
                    published_seq: 0,
                };
                let saved = self
                    .db
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .own_name_save(&n);
                if let Err(e) = saved {
                    tracing::warn!("service address: {}", e.code);
                    return false;
                }
                n
            }
            Err(e) => {
                tracing::warn!("service address: {}", e.code);
                return false;
            }
        };
        let waiting = self
            .db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .links_in_state(ContactState::Request)
            .unwrap_or_default();
        let me = self.clone();
        tokio::spawn(async move {
            for link in waiting {
                if let Err(e) = me.request_accept(&link, Some(trust)).await {
                    tracing::warn!("service address: accept: {}", e.code);
                }
            }
            // The relay the address listens on goes into the link; tried until the network is up
            let mut wait = std::time::Duration::from_secs(1);
            let relay = loop {
                match me.address_relay(&n).await {
                    Ok(r) => break r,
                    Err(e) => tracing::info!("service address: no relay yet: {}", e.code),
                }
                if me.is_closed() {
                    return;
                }
                tokio::time::sleep(wait).await;
                wait = (wait * 2).min(std::time::Duration::from_secs(60));
            };
            let link = InviteLink {
                endpoint: SigningKey::from_bytes(&n.ek).verifying_key().to_bytes(),
                secret: *n.secret,
                relay: Some(relay),
                direct: Vec::new(),
            }
            .encode();
            let path = me.cfg.data_dir.join(SERVICE_LINK_FILE);
            if let Err(e) = write_link(&path, &link) {
                tracing::warn!("service address: link file: {e}");
            }
            tracing::info!("service address: taking requests at level {trust}");
            me.address_restart();
        });
        true
    }

    /// A message request on a service node is accepted as soon as its frame arrives (D-180), its `@name` first proven
    /// through the directory so the inbox can tell who may write to an agent (D-188).
    pub(super) async fn service_accept(
        self: &Arc<Self>,
        link: &LinkId,
        r: &antenna_proto::contact::ContactRequest,
    ) -> bool {
        let Some(trust) = self.cfg.service_address else {
            return false;
        };
        // The trust change of the accept restarts the link with the new label
        let label = self.service_name(link, r).await;
        let renamed = self
            .db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .rename(link, &label);
        if let Err(e) = renamed {
            tracing::warn!("service address: label: {}", e.code);
        }
        if let Err(e) = self.request_accept(link, Some(trust)).await {
            tracing::warn!("service address: accept: {}", e.code);
        }
        true
    }

    /// The request frame of a person who joined a service node's own link (D-188: the agent's one-time add link).
    /// The link was added at once (D-206), so nothing is accepted here; the person is labelled as a request's sender
    /// would be, once: the label is what the inbox and the replies go by, and the invite's label is the same for
    /// everyone.
    pub(super) async fn service_name_joiner(
        self: &Arc<Self>,
        link: &LinkId,
        r: &antenna_proto::contact::ContactRequest,
    ) {
        if self.cfg.service_address.is_none() {
            return;
        }
        let c = self
            .db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .link_contact(link)
            .ok()
            .flatten();
        let Some(c) = c else { return };
        if c.req_name.is_some() || !matches!(c.via, super::Via::Link | super::Via::Qr) {
            return;
        }
        let label = self.service_name(link, r).await;
        let Ok(row) = self.find_link(&link.to_hex()) else {
            return;
        };
        // The running link carries the label too: `rename` restarts it
        if let Err(e) = Box::pin(self.rename(&row, &label)).await {
            tracing::warn!("service address: label: {}", e.code);
        }
    }

    /// The name a request gives (its `@name` first proven through the directory, so the inbox can tell who may write
    /// to an agent, D-188) stored with the link, and the label it makes: that name, made unique by the link.
    async fn service_name(
        self: &Arc<Self>,
        link: &LinkId,
        r: &antenna_proto::contact::ContactRequest,
    ) -> String {
        let user = self.request_proven_name(link, r).await;
        let _ = self
            .db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .set_request_info(link, Some(&r.name), user.as_deref());
        service_label(&r.name, link)
    }
}

/// The address link, owner-only (`0600`), replaced whole.
fn write_link(path: &std::path::Path, link: &str) -> std::io::Result<()> {
    use std::io::Write;

    use crate::owner_only::OwnerOnly;
    let tmp = path.with_extension("tmp");
    let mut f = std::fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .owner_only()
        .open(&tmp)?;
    f.write_all(format!("{link}\n").as_bytes())?;
    f.sync_all()?;
    std::fs::rename(&tmp, path)
}

/// A service node's label for a person: their name (without control and direction characters, at most 48 characters)
/// and the link's first 8 hex digits, so two people with one name stay two contacts.
pub(crate) fn service_label(name: &str, link: &LinkId) -> String {
    let clean: String = antenna_proto::profile::strip_name(name)
        .chars()
        .take(48)
        .collect();
    let clean = clean.trim();
    let id = &link.to_hex()[..8];
    if clean.is_empty() {
        format!("person {id}")
    } else {
        format!("{clean} {id}")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_service_label_is_the_name_and_the_link() {
        let link = LinkId([0xab; 32]);
        assert_eq!(
            service_label("\u{41c}\u{430}\u{440}\u{438}\u{44f} · iOS 0.1.3", &link),
            "\u{41c}\u{430}\u{440}\u{438}\u{44f} · iOS 0.1.3 abababab"
        );
        assert_eq!(service_label(" \n ", &link), "person abababab");
        assert_eq!(
            service_label(&"\u{44f}".repeat(80), &link).chars().count(),
            48 + 9
        );
    }

    #[test]
    fn the_support_name_is_recognised_in_any_case() {
        assert!(antenna_proto::directory::is_support_name(
            "@Antenna_Support"
        ));
        assert!(antenna_proto::directory::is_support_name("antenna_support"));
        assert!(!antenna_proto::directory::is_support_name(
            "antenna_supports"
        ));
        assert!(!antenna_proto::directory::is_support_name("alice_01"));
    }
}
