// SPDX-License-Identifier: AGPL-3.0-only
//! What the store keeps about adding contacts (schema 20, D-171): per link, how it was made, whether it is verified
//! and where it stands as a message request.

use std::collections::HashMap;

use antenna_proto::LinkId;
use rusqlite::{OptionalExtension, params};

use super::{ContactState, Via};
use crate::{error::Result, store::Db};

/// A link's contact facts.
#[derive(Debug, Clone)]
pub struct LinkContact {
    /// Pairing version.
    pub pair_version: u16,
    /// How the link was made.
    pub via: Via,
    /// The keys were verified.
    pub verified: bool,
    /// Where the contact stands.
    pub state: ContactState,
    /// The level a request takes once accepted.
    pub accept_trust: Option<u8>,
    /// The name the adder gave in its request frame (receiver side).
    pub req_name: Option<String>,
    /// The `@name` the adder proved (receiver side, CONTACTS §6.3).
    pub req_username: Option<String>,
    /// The pairing transcript hash `TH`.
    pub th: [u8; 32],
    /// Contact label.
    pub label: String,
    /// When the link was made, Unix ms.
    pub created_ms: u64,
}

const COLS: &str =
    "l.link_id, l.pair_version, l.via, l.key_verified, l.contact_state, l.accept_trust, l.req_name,
    l.req_username, l.transcript_hash, c.label, l.created_ms";

fn row(r: &rusqlite::Row<'_>) -> rusqlite::Result<(Vec<u8>, RawContact)> {
    Ok((
        r.get(0)?,
        RawContact {
            pair_version: r.get(1)?,
            via: r.get(2)?,
            verified: r.get(3)?,
            state: r.get(4)?,
            accept_trust: r.get(5)?,
            req_name: r.get(6)?,
            req_username: r.get(7)?,
            th: r.get(8)?,
            label: r.get(9)?,
            created_ms: r.get(10)?,
        },
    ))
}

struct RawContact {
    pair_version: u16,
    via: String,
    verified: bool,
    state: String,
    accept_trust: Option<u8>,
    req_name: Option<String>,
    req_username: Option<String>,
    th: Vec<u8>,
    label: String,
    created_ms: i64,
}

impl RawContact {
    fn parse(self) -> Result<LinkContact> {
        Ok(LinkContact {
            pair_version: self.pair_version,
            via: Via::parse(&self.via)?,
            verified: self.verified,
            state: ContactState::parse(&self.state)?,
            accept_trust: self.accept_trust,
            req_name: self.req_name,
            req_username: self.req_username,
            th: self
                .th
                .try_into()
                .map_err(|_| crate::error::Error::internal("db: TH is not 32 bytes"))?,
            label: self.label,
            created_ms: self.created_ms.max(0) as u64,
        })
    }
}

impl Db {
    /// One link's contact facts.
    pub fn link_contact(&self, link: &LinkId) -> Result<Option<LinkContact>> {
        let r = self
            .conn()
            .query_row(
                &format!(
                    "SELECT {COLS} FROM links l JOIN contacts c ON c.id = l.contact_id WHERE l.link_id = ?1"
                ),
                params![&link.0[..]],
                row,
            )
            .optional()?;
        r.map(|(_, c)| c.parse()).transpose()
    }

    /// Every link's contact facts, by link ID.
    pub fn link_contacts(&self) -> Result<HashMap<[u8; 32], LinkContact>> {
        let mut st = self.conn().prepare(&format!(
            "SELECT {COLS} FROM links l JOIN contacts c ON c.id = l.contact_id WHERE l.state = 'active'"
        ))?;
        let rows = st.query_map([], row)?;
        let mut out = HashMap::new();
        for r in rows {
            let (id, c) = r?;
            if let Ok(id) = <[u8; 32]>::try_from(id) {
                out.insert(id, c.parse()?);
            }
        }
        Ok(out)
    }

    /// Links in one state.
    pub fn links_in_state(&self, state: ContactState) -> Result<Vec<LinkId>> {
        let mut st = self
            .conn()
            .prepare("SELECT link_id FROM links WHERE contact_state = ?1 AND state = 'active'")?;
        let rows = st.query_map(params![state.as_str()], |r| r.get::<_, Vec<u8>>(0))?;
        let mut out = Vec::new();
        for r in rows {
            if let Ok(id) = <[u8; 32]>::try_from(r?) {
                out.push(LinkId(id));
            }
        }
        Ok(out)
    }

    /// Moves a link to another state.
    pub fn set_contact_state(&self, link: &LinkId, state: ContactState) -> Result<()> {
        self.conn().execute(
            "UPDATE links SET contact_state = ?2 WHERE link_id = ?1",
            params![&link.0[..], state.as_str()],
        )?;
        Ok(())
    }

    /// Marks a link's keys verified (CONTACTS §5): each side keeps its own mark.
    pub fn set_key_verified(&self, link: &LinkId) -> Result<()> {
        self.conn().execute(
            "UPDATE links SET key_verified = 1 WHERE link_id = ?1",
            params![&link.0[..]],
        )?;
        Ok(())
    }

    /// What the adder's request frame said (receiver side). The name is the sender's own word: it is kept without the
    /// characters a shown name never holds (D-185's rule: control characters, direction overrides and isolates), so a
    /// request cannot reorder the text around it (`"Mom\u{202E}"`) in the list, a notification or the chat header.
    pub fn set_request_info(
        &self,
        link: &LinkId,
        name: Option<&str>,
        username: Option<&str>,
    ) -> Result<()> {
        let name = name.map(antenna_proto::profile::strip_name);
        self.conn().execute(
            "UPDATE links SET req_name = ?2, req_username = ?3 WHERE link_id = ?1",
            params![&link.0[..], name, username],
        )?;
        Ok(())
    }

    /// The level a request takes once accepted.
    pub fn set_accept_trust(&self, link: &LinkId, trust: u8) -> Result<()> {
        self.conn().execute(
            "UPDATE links SET accept_trust = ?2 WHERE link_id = ?1",
            params![&link.0[..], trust],
        )?;
        Ok(())
    }

    /// Links with messages waiting.
    pub fn waiting_links(&self) -> Result<Vec<LinkId>> {
        let mut st = self
            .conn()
            .prepare("SELECT DISTINCT link_id FROM waiting_messages WHERE link_id IS NOT NULL")?;
        let rows = st.query_map([], |r| r.get::<_, Vec<u8>>(0))?;
        let mut out = Vec::new();
        for r in rows {
            if let Ok(id) = <[u8; 32]>::try_from(r?) {
                out.push(LinkId(id));
            }
        }
        Ok(out)
    }

    /// A blocked `@name`: the address invite refuses its pairings silently (CONTACTS §6.4).
    pub fn block_username(&self, name: &str, now_ms: u64) -> Result<()> {
        self.conn().execute(
            "INSERT OR IGNORE INTO blocked_names(name, created_ms) VALUES (?1, ?2)",
            params![name, now_ms as i64],
        )?;
        Ok(())
    }

    /// Whether an `@name` is blocked.
    pub fn username_blocked(&self, name: &str) -> Result<bool> {
        Ok(self
            .conn()
            .query_row(
                "SELECT 1 FROM blocked_names WHERE name = ?1",
                params![name],
                |_| Ok(()),
            )
            .optional()?
            .is_some())
    }
}
