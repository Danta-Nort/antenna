// SPDX-License-Identifier: AGPL-3.0-only
//! Relay grants a node holds (`docs/PROTOCOL.md` §26.5): the owner's own relays and relays contacts shared with it.
//! Kept in the node's encrypted store (`meta`, like the device records), never in the history or the logs: nothing
//! here derives `Debug`, and the control replies carry no secret.

use std::collections::BTreeMap;

use antenna_proto::{
    call::{GrantScope, MAX_TICKETS, RelayGrant, RelayTicket},
    control::{RelayGrantInfo, RelayGrantShared, code},
};
use serde::{Deserialize, Serialize};

use super::mint_ticket;
use crate::{
    error::{Error, Result},
    store::Db,
};

const META_GRANTS: &str = "relay_grants";

/// An own relay.
#[derive(Clone, Serialize, Deserialize)]
pub(crate) struct OwnGrant {
    /// Revision: grows when the URLs or the secret change.
    pub rev: u64,
    /// TURN URLs.
    pub urls: Vec<String>,
    /// The relay's secret.
    pub secret: String,
    /// The contacts it is shared with, by link (hex).
    #[serde(default)]
    pub shared: BTreeMap<String, Shared>,
}

/// A contact an own relay is shared with.
#[derive(Clone, Serialize, Deserialize)]
pub(crate) struct Shared {
    /// Its scope there.
    pub scope: GrantScope,
    /// The revision the contact's node took (`ok`); below `rev`, it is sent again at the next connection.
    pub delivered: u64,
}

/// What the node keeps.
#[derive(Clone, Default, Serialize, Deserialize)]
pub(crate) struct Grants {
    /// Own relays by ID.
    #[serde(default)]
    pub own: BTreeMap<String, OwnGrant>,
    /// Shared by contacts: link (hex) → grant ID → grant.
    #[serde(default)]
    pub received: BTreeMap<String, BTreeMap<String, RelayGrant>>,
}

impl Grants {
    /// From the store.
    pub(crate) fn load(db: &Db) -> Result<Self> {
        match db.meta_get(META_GRANTS)? {
            None => Ok(Self::default()),
            Some(s) => serde_json::from_str(&s)
                .map_err(|e| Error::internal(format!("relay grants in the database: {e}"))),
        }
    }

    /// To the store.
    pub(crate) fn save(&self, db: &Db) -> Result<()> {
        let s = serde_json::to_string(self)
            .map_err(|e| Error::internal(format!("relay grants: {e}")))?;
        db.meta_set(META_GRANTS, &s)
    }

    /// The owner adds an own relay, or replaces its URLs and secret (a new revision for every contact it is shared
    /// with).
    pub(crate) fn add_own(&mut self, id: &str, urls: Vec<String>, secret: String) -> Result<()> {
        let probe = RelayGrant {
            id: id.to_string(),
            rev: 1,
            urls: urls.clone(),
            secret: secret.clone(),
            scope: GrantScope::Any,
            until: None,
        };
        if !probe.valid() {
            return Err(Error::bad_request(
                "a relay needs an ID of a-z, 0-9 and -, 1 to 8 turn:/turns: URLs and its secret as 32 to 128 \
                 lowercase hex characters (antenna-relay grant add)",
            ));
        }
        match self.own.get_mut(id) {
            Some(g) => {
                g.rev = g.rev.saturating_add(1);
                g.urls = urls;
                g.secret = secret;
            }
            None => {
                self.own.insert(
                    id.to_string(),
                    OwnGrant {
                        rev: 1,
                        urls,
                        secret,
                        shared: BTreeMap::new(),
                    },
                );
            }
        }
        Ok(())
    }

    /// The grant message for a contact an own relay is shared with.
    pub(crate) fn message_for(&self, id: &str, link: &str) -> Option<RelayGrant> {
        let g = self.own.get(id)?;
        let s = g.shared.get(link)?;
        Some(RelayGrant {
            id: id.to_string(),
            rev: g.rev,
            urls: g.urls.clone(),
            secret: g.secret.clone(),
            scope: s.scope,
            until: None,
        })
    }

    /// The own grants a contact has not taken in their current revision.
    pub(crate) fn undelivered(&self, link: &str) -> Vec<RelayGrant> {
        self.own
            .iter()
            .filter(|(_, g)| g.shared.get(link).is_some_and(|s| s.delivered < g.rev))
            .filter_map(|(id, _)| self.message_for(id, link))
            .collect()
    }

    /// A contact's grant: a newer revision replaces an older one; an older or equal one changes nothing.
    pub(crate) fn receive(&mut self, link: &str, g: RelayGrant) {
        let from = self.received.entry(link.to_string()).or_default();
        if from.get(&g.id).is_none_or(|old| old.rev < g.rev) {
            from.insert(g.id.clone(), g);
        }
    }

    /// A contact takes a grant back.
    pub(crate) fn revoke(&mut self, link: &str, id: &str) {
        if let Some(from) = self.received.get_mut(link) {
            from.remove(id);
            if from.is_empty() {
                self.received.remove(link);
            }
        }
    }

    /// A link is gone: its grants are forgotten and no own relay is shared with it any more.
    pub(crate) fn link_gone(&mut self, link: &str) {
        self.received.remove(link);
        for g in self.own.values_mut() {
            g.shared.remove(link);
        }
    }

    /// Tickets for this node's side of a call with the contact on `link`: every own relay, and relays contacts at
    /// level 3 or above shared (`any`, or `link` when shared by this very contact), unexpired; at most
    /// [`MAX_TICKETS`], own relays first. `level_of` gives a link's trust level here: a relay of a contact at level
    /// 1–2 is never used, since its operator would see this device's address (PROTOCOL §26.2).
    pub(crate) fn tickets(
        &self,
        link: &str,
        now_secs: u64,
        level_of: impl Fn(&str) -> u8,
    ) -> Vec<RelayTicket> {
        let own = self.own.iter().map(|(id, g)| RelayGrant {
            id: id.clone(),
            rev: g.rev,
            urls: g.urls.clone(),
            secret: g.secret.clone(),
            scope: GrantScope::Any,
            until: None,
        });
        let shared = self
            .received
            .iter()
            .filter(|(from, _)| level_of(from) >= 3)
            .flat_map(|(from, gs)| {
                gs.values()
                    .filter(move |g| g.scope == GrantScope::Any || from.as_str() == link)
                    .cloned()
            });
        own.chain(shared)
            .filter_map(|g| mint_ticket(&g, now_secs).ok())
            .take(MAX_TICKETS)
            .collect()
    }

    /// The `relay_grants` reply: no secrets. `label_of` names a link.
    pub(crate) fn info(
        &self,
        label_of: impl Fn(&str) -> String,
    ) -> (Vec<RelayGrantInfo>, Vec<RelayGrantInfo>) {
        let own = self
            .own
            .iter()
            .map(|(id, g)| RelayGrantInfo {
                id: id.clone(),
                from: None,
                urls: g.urls.clone(),
                rev: g.rev,
                scope: None,
                shared: g
                    .shared
                    .iter()
                    .map(|(link, s)| RelayGrantShared {
                        contact: label_of(link),
                        link_id: link.clone(),
                        scope: s.scope,
                        delivered: s.delivered >= g.rev,
                    })
                    .collect(),
            })
            .collect();
        let received = self
            .received
            .iter()
            .flat_map(|(link, gs)| {
                let from = label_of(link);
                gs.values().map(move |g| RelayGrantInfo {
                    id: g.id.clone(),
                    from: Some(from.clone()),
                    urls: g.urls.clone(),
                    rev: g.rev,
                    scope: Some(g.scope),
                    shared: Vec::new(),
                })
            })
            .collect();
        (own, received)
    }
}

/// No own relay of that ID.
pub(crate) fn no_such_grant() -> Error {
    Error::new(
        code::NOT_FOUND,
        "no own relay of that ID (relay_grants lists them)",
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    const NOW: u64 = 1_790_000_000;

    fn secret(c: char) -> String {
        c.to_string().repeat(64)
    }

    fn grant(id: &str, rev: u64, scope: GrantScope, until: Option<u64>) -> RelayGrant {
        RelayGrant {
            id: id.into(),
            rev,
            urls: vec![format!("turns:{id}.example.net:443?transport=tcp")],
            secret: secret('a'),
            scope,
            until,
        }
    }

    /// Own relays: a bad secret or URL is refused; a change makes a new revision every sharing contact gets again.
    #[test]
    fn own_relays_and_revisions() {
        let mut g = Grants::default();
        assert!(
            g.add_own("home", vec!["https://x.example.net/".into()], secret('a'))
                .is_err()
        );
        assert!(
            g.add_own(
                "home",
                vec!["turns:t.example.net:443?transport=tcp".into()],
                "short".into()
            )
            .is_err()
        );
        assert!(
            g.add_own(
                "Home!",
                vec!["turns:t.example.net:443?transport=tcp".into()],
                secret('a')
            )
            .is_err()
        );
        g.add_own(
            "home",
            vec!["turns:t.example.net:443?transport=tcp".into()],
            secret('a'),
        )
        .unwrap();
        g.own.get_mut("home").unwrap().shared.insert(
            "bb".into(),
            Shared {
                scope: GrantScope::Link,
                delivered: 1,
            },
        );
        assert!(g.undelivered("bb").is_empty());
        g.add_own(
            "home",
            vec!["turns:t2.example.org:443?transport=tcp".into()],
            secret('b'),
        )
        .unwrap();
        let u = g.undelivered("bb");
        assert_eq!(u.len(), 1);
        assert_eq!((u[0].rev, u[0].scope), (2, GrantScope::Link));
        assert_eq!(u[0].urls[0], "turns:t2.example.org:443?transport=tcp");
    }

    /// Received grants: newer revisions replace older ones, a revoke forgets; tickets come from own relays and from
    /// contacts at level 3 or above within the scope, never past a grant's end, at most four.
    #[test]
    fn tickets_follow_levels_scopes_and_ends() {
        let mut g = Grants::default();
        g.receive("c3", grant("fam", 2, GrantScope::Any, None));
        g.receive("c3", grant("fam", 1, GrantScope::Any, None));
        assert_eq!(g.received["c3"]["fam"].rev, 2);
        g.receive("c3", grant("onlyc3", 1, GrantScope::Link, None));
        g.receive("c2", grant("low", 1, GrantScope::Any, None));
        g.receive("c4", grant("old", 1, GrantScope::Any, Some(NOW - 1)));
        let level = |l: &str| match l {
            "c2" => 2,
            _ => 4,
        };
        let user = |t: &RelayTicket| t.urls[0].clone();
        // A call with another contact: the shared relay only (scope any); not the level-2 one, not the ended one
        let t: Vec<String> = g.tickets("c9", NOW, level).iter().map(user).collect();
        assert_eq!(t, vec!["turns:fam.example.net:443?transport=tcp"]);
        // A call with c3 itself: its link-scoped relay too
        assert_eq!(g.tickets("c3", NOW, level).len(), 2);
        // Own relays first; at most four
        for i in 0..5 {
            g.add_own(
                &format!("own{i}"),
                vec![format!("turns:o{i}.example.net:443?transport=tcp")],
                secret('c'),
            )
            .unwrap();
        }
        let t = g.tickets("c3", NOW, level);
        assert_eq!(t.len(), MAX_TICKETS);
        assert!(t.iter().all(|x| x.urls[0].starts_with("turns:o")));
        // Every ticket is a valid one with its own label
        assert!(t.iter().all(RelayTicket::valid));
        assert_ne!(t[0].username, t[1].username);
        g.revoke("c3", "fam");
        g.link_gone("c3");
        assert!(!g.received.contains_key("c3"));
    }

    /// The reply and the stored form: the reply has no secret; the store keeps it (it is the encrypted database).
    #[test]
    fn the_reply_has_no_secret() {
        let mut g = Grants::default();
        g.add_own(
            "home",
            vec!["turns:t.example.net:443?transport=tcp".into()],
            secret('d'),
        )
        .unwrap();
        g.receive("c3", grant("fam", 1, GrantScope::Any, None));
        let (own, received) = g.info(|l| format!("contact-{l}"));
        let j = serde_json::to_string(&(own, received)).unwrap();
        assert!(
            !j.contains(&secret('d')) && !j.contains(&secret('a')),
            "{j}"
        );
        assert!(j.contains("contact-c3"));
    }
}
