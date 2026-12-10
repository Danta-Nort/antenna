// SPDX-License-Identifier: AGPL-3.0-only
//! `username_lookup` (CONTROL §41, D-204): who an `@name` is before adding them, for the result the app shows under
//! "Find by username" while the person types (as Telegram's and Signal's search by username do).
//!
//! The person already here comes from this node's own store and the directory is not asked: an ordinary contact or
//! this node's own unanswered add by that **proven** `@name`, or a pending add of them (the same people D-193's
//! `contact_add` gives back). A name only claimed by a contact (`peer_username`, its own word) never matches: anyone can
//! claim any name, and the app would open the impostor's chat. Otherwise the directory is asked and its record checked
//! exactly as `contact_add` checks it, and the person's public profile with it (D-207: their own name, kind and
//! picture, display only). Nothing is added and nothing goes to anyone; the directory counts each as a lookup (free
//! ones, then a light proof of work, DIRECTORY §3).

use std::sync::{Arc, PoisonError};

use antenna_proto::{LinkId, control::UsernameLookupInfo, directory};

use super::{ContactState, directory::check_record, username::bad_name};
use crate::{error::Result, node::Session};

/// What this node already knows about an `@name`.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Known {
    /// The node's own name.
    Own,
    /// A link with the person (active, or this node's add they have not answered yet).
    Link(LinkId),
    /// This node's pending add of the person.
    Pending(String),
}

/// The person `user` (canonical) as this node knows them, or `None`. `links`: each link's state and the `@name` proven
/// for it; `pending`: each pending add's ID and the `@name` it came from.
pub(crate) fn known_here(
    user: &str,
    own: Option<&str>,
    links: impl IntoIterator<Item = ([u8; 32], ContactState, Option<String>)>,
    pending: impl IntoIterator<Item = (String, Option<String>)>,
) -> Option<Known> {
    if own == Some(user) {
        return Some(Known::Own);
    }
    // An incoming request (`Request`) is not a chat yet: `contact_add` accepts it, so the app adds as usual
    let link = links.into_iter().find(|(_, state, name)| {
        name.as_deref() == Some(user)
            && matches!(state, ContactState::Active | ContactState::Requested)
    });
    if let Some((id, _, _)) = link {
        return Some(Known::Link(LinkId(id)));
    }
    pending
        .into_iter()
        .find(|(_, name)| name.as_deref() == Some(user))
        .map(|(id, _)| Known::Pending(id))
}

impl Session {
    /// `username_lookup`.
    pub async fn username_lookup(self: &Arc<Self>, username: &str) -> Result<UsernameLookupInfo> {
        let user = directory::normalize_name(username).map_err(bad_name)?;
        let known = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            let own = db.own_name()?.filter(|n| n.state != "none").map(|n| n.name);
            let links = db
                .link_contacts()?
                .into_iter()
                .map(|(id, c)| (id, c.state, c.req_username));
            let pending = db.pending_all()?.into_iter().map(|p| (p.id, p.username));
            known_here(&user, own.as_deref(), links, pending)
        };
        let mut info = UsernameLookupInfo {
            username: user.clone(),
            found: true,
            ..UsernameLookupInfo::default()
        };
        match known {
            Some(Known::Own) => info.own = true,
            Some(Known::Link(id)) => info.link_id = Some(id.to_hex()),
            Some(Known::Pending(id)) => info.pending = Some(id),
            None => {
                let dir = self.directory()?;
                match dir.lookup(&user).await? {
                    Some(signed) => {
                        let rec = check_record(&signed, &user)?;
                        // Who they say they are, when they show it (D-207): display only, their own word
                        self.stranger_profile(&dir, &rec, &mut info).await;
                    }
                    None => info.found = false,
                }
            }
        }
        Ok(info)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const A: [u8; 32] = [1; 32];
    const B: [u8; 32] = [2; 32];

    fn s(v: &str) -> Option<String> {
        Some(v.to_string())
    }

    #[test]
    fn the_person_here_is_matched_by_the_proven_name_only() {
        let links = || {
            vec![
                (A, ContactState::Active, s("leo_park")),
                (B, ContactState::Requested, s("mia_chen")),
            ]
        };
        assert_eq!(
            known_here("leo_park", None, links(), []),
            Some(Known::Link(LinkId(A)))
        );
        assert_eq!(
            known_here("mia_chen", None, links(), []),
            Some(Known::Link(LinkId(B))),
            "our unanswered add"
        );
        assert_eq!(
            known_here("sam_lee", None, links(), []),
            None,
            "someone else: the directory is asked"
        );
        // A link without a proven name never matches, whatever its label or its own claim says
        assert_eq!(
            known_here("leo_park", None, [(A, ContactState::Active, None)], []),
            None
        );
    }

    #[test]
    fn a_request_to_us_is_not_a_chat_and_own_and_pending_are_said() {
        assert_eq!(
            known_here(
                "leo_park",
                None,
                [(A, ContactState::Request, s("leo_park"))],
                []
            ),
            None
        );
        assert_eq!(
            known_here(
                "leo_park",
                Some("leo_park"),
                [(A, ContactState::Active, s("leo_park"))],
                []
            ),
            Some(Known::Own)
        );
        assert_eq!(
            known_here(
                "leo_park",
                None,
                [],
                [("p1".to_string(), None), ("p2".to_string(), s("leo_park"))]
            ),
            Some(Known::Pending("p2".into()))
        );
    }
}
