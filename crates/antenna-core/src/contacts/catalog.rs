// SPDX-License-Identifier: AGPL-3.0-only
//! The agent catalog of this node's directory (`docs/CONTROL.md` §48, `docs/DIRECTORY.md` §10; experimental): fetched
//! through the directory client (the same server, pins and `directory_allowed` rules as a name's lookup), kept in
//! memory for [`CATALOG_TTL`]. A failed fetch gives the last copy, or `unavailable` when there is none.
//!
//! The catalog also decides which `@names` `contact_add` takes without the owner's password (D-205): only names of a
//! catalog this daemon fetched itself from its own directory, at a level of at most [`CATALOG_TRUST`] (relay only, no
//! presence), and only within an owner session. Nothing the client says can widen it. The one other name is a personal
//! assistant the catalog's `assistant_factory` has just made: an `@name` that arrived in a text from the factory's
//! contact (its proven `@name` is the catalog's factory) within [`FACTORY_MENTION_WINDOW`].

use std::sync::{Arc, Mutex as StdMutex, PoisonError};
use std::time::{Duration, Instant};

use antenna_proto::LinkId;
use antenna_proto::catalog::Catalog;
use antenna_proto::control::code;
use antenna_proto::directory::normalize_name;

use super::ContactState;
use crate::error::{Error, Result};
use crate::node::Session;
use crate::store::HistoryFilter;

/// How long a fetched catalog is used before it is fetched again.
pub const CATALOG_TTL: Duration = Duration::from_secs(10 * 60);

/// The highest level a catalog agent is added at without the password: relay only, no presence (the Support
/// contact's level, D-180).
pub const CATALOG_TRUST: u8 = antenna_proto::directory::SUPPORT_TRUST;

/// How long an `@name` the assistant factory sent is added without the password (D-205, amended 2026-12-02): the app
/// adds the new assistant at once, so a few minutes cover a slow phone; after that it is any other name.
pub const FACTORY_MENTION_WINDOW: Duration = Duration::from_secs(10 * 60);

/// How many of the factory chat's latest messages are looked at for the name.
const FACTORY_MESSAGES: u32 = 20;

/// The last catalog fetched and when.
#[derive(Default)]
pub(crate) struct CatalogCache(StdMutex<Option<(Instant, Arc<Catalog>)>>);

impl CatalogCache {
    fn get(&self) -> Option<(Instant, Arc<Catalog>)> {
        self.0
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone()
    }

    fn put(&self, c: Catalog) -> Arc<Catalog> {
        let c = Arc::new(c);
        *self.0.lock().unwrap_or_else(PoisonError::into_inner) = Some((Instant::now(), c.clone()));
        c
    }
}

impl Session {
    /// The catalog: from memory while it is fresh, else fetched; a failed fetch gives the last copy or `unavailable`.
    pub async fn agent_catalog(self: &Arc<Self>) -> Result<Arc<Catalog>> {
        let last = self.contacts.catalog.get();
        if let Some((at, c)) = &last
            && at.elapsed() < CATALOG_TTL
        {
            return Ok(c.clone());
        }
        let fetched = match self.directory() {
            Ok(d) => d.catalog().await,
            Err(e) => Err(e),
        };
        match (fetched, last) {
            (Ok(c), _) => Ok(self.contacts.catalog.put(c)),
            (Err(e), Some((_, c))) => {
                tracing::info!("catalog: fetch failed ({}); the last copy is used", e.code);
                Ok(c)
            }
            (Err(e), None) => Err(Error::new(
                code::UNAVAILABLE,
                format!(
                    "the agent catalog could not be fetched ({}); try again with a connection",
                    e.code
                ),
            )),
        }
    }

    /// `contact_add` of `username` at `trust` takes no password (D-205): the name is in the catalog this daemon
    /// fetched from its own directory, or the catalog's factory has just named it (D-205 amended, D-208), and the
    /// level is at most [`CATALOG_TRUST`]. Any failure to know says no.
    pub async fn catalog_add_without_password(self: &Arc<Self>, username: &str, trust: u8) -> bool {
        if !(1..=CATALOG_TRUST).contains(&trust) || self.cfg.service_address.is_some() {
            return false;
        }
        match self.agent_catalog().await {
            Ok(c) => c.contains(username) || self.factory_mentioned(&c, username).unwrap_or(false),
            Err(_) => false,
        }
    }

    /// `username` arrived as an `@name` in a text from the catalog's assistant factory within
    /// [`FACTORY_MENTION_WINDOW`]: an incoming message on an active contact whose proven `@name` (the one it was added
    /// by, checked through the directory) is the catalog's `assistant_factory`. What the messages say is read here, in
    /// the daemon; the client only names the contact it wants.
    fn factory_mentioned(&self, c: &Catalog, username: &str) -> Result<bool> {
        let (Some(factory), Ok(name)) = (c.assistant_factory.as_deref(), normalize_name(username))
        else {
            return Ok(false);
        };
        if name == factory {
            return Ok(false);
        }
        let since = crate::now_ms().saturating_sub(FACTORY_MENTION_WINDOW.as_millis() as u64);
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        let links: Vec<LinkId> = db
            .link_contacts()?
            .into_iter()
            .filter(|(_, m)| {
                m.state == ContactState::Active && m.req_username.as_deref() == Some(factory)
            })
            .map(|(id, _)| LinkId(id))
            .collect();
        let filter = HistoryFilter {
            chat: None,
            messages_only: true,
        };
        for link in links {
            let (rows, _) = db.history_in(&link, 0, None, FACTORY_MESSAGES, &filter)?;
            if rows.iter().any(|r| {
                r.incoming && r.kind == "text" && r.local_ms >= since && mentions(&r.body, &name)
            }) {
                return Ok(true);
            }
        }
        Ok(false)
    }
}

/// `text` has the token `@name` (any case): an `@` not right after a letter, digit or `_` (not an e-mail address),
/// then exactly the name, then no further letter, digit or `_`.
pub(crate) fn mentions(text: &str, name: &str) -> bool {
    let word = |b: u8| b.is_ascii_alphanumeric() || b == b'_';
    let t = text.as_bytes();
    let n = name.as_bytes();
    t.iter().enumerate().any(|(i, &b)| {
        b == b'@'
            && (i == 0 || !word(t[i - 1]))
            && t.len() >= i + 1 + n.len()
            && t[i + 1..i + 1 + n.len()].eq_ignore_ascii_case(n)
            && t.get(i + 1 + n.len()).is_none_or(|&b| !word(b))
    })
}

#[cfg(test)]
mod tests {
    use super::mentions;

    #[test]
    fn a_mention_is_the_whole_at_name_token() {
        let ready = "\u{413}\u{43e}\u{442}\u{43e}\u{432}\u{43e}: \u{2014} @pa_0a1b2c3d4e";
        assert!(mentions(ready, "pa_0a1b2c3d4e"));
        assert!(mentions("@PA_0A1B2C3D4E.", "pa_0a1b2c3d4e"));
        assert!(mentions("(@pa_0a1b2c3d4e)", "pa_0a1b2c3d4e"));
        // Not the token: a longer name, a name without @, an e-mail address, a prefix
        assert!(!mentions("@pa_0a1b2c3d4e5", "pa_0a1b2c3d4e"));
        assert!(!mentions("pa_0a1b2c3d4e", "pa_0a1b2c3d4e"));
        assert!(!mentions("me@pa_0a1b2c3d4e", "pa_0a1b2c3d4e"));
        assert!(!mentions("@pa_0a1b", "pa_0a1b2c3d4e"));
        assert!(!mentions("", "pa_0a1b2c3d4e"));
    }
}
