// SPDX-License-Identifier: AGPL-3.0-only
//! Searching the text of the messages (`search`, `docs/CONTROL.md` §45): in every chat or in one contact's, newest first,
//! as Signal's search finds a word in any conversation.
//!
//! The history is in the node's encrypted database and nowhere else, so the search runs here: a scan from the newest
//! message back, comparing Unicode lower case (`\u{451}` finds `\u{401}`, as the notes' search does), never a server's index. One
//! call scans at most [`SCAN_ROWS`] messages and gives a cursor to go on, so a long history never blocks the node.
//! Message requests are left out: they are not chats until the owner accepts them (CONTACTS §6.4).

use std::sync::PoisonError;

use antenna_proto::{
    LinkId,
    control::{SearchHit, SearchResults, code},
};
use rusqlite::params;

use crate::{
    contacts::ContactState,
    error::{Error, Result},
    node::Session,
    store::Db,
};

/// The most messages one call looks through.
pub const SCAN_ROWS: usize = 20_000;
/// Hits a page holds by default, and at most.
pub const DEFAULT_HITS: u32 = 30;
/// The most hits a page may ask for.
pub const MAX_HITS: u32 = 200;
/// The longest query.
pub const MAX_QUERY: usize = 200;

/// A text message as the search reads it.
pub(crate) struct TextRow {
    pub seq: i64,
    pub link: LinkId,
    pub id: [u8; 32],
    pub ts: u64,
    pub incoming: bool,
    pub text: String,
}

impl Db {
    /// Text messages below `before`, newest first, of one link or all; at most `rows` of them.
    pub(crate) fn texts_back(
        &self,
        link: Option<&LinkId>,
        before: i64,
        rows: usize,
    ) -> Result<Vec<TextRow>> {
        let mut st = self.conn().prepare(
            "SELECT seq, link_id, id, ts, direction, body FROM messages
             WHERE kind = 'text' AND seq < ?1 AND (?2 IS NULL OR link_id = ?2)
             ORDER BY seq DESC LIMIT ?3",
        )?;
        let link = link.map(|l| l.0.to_vec());
        let out: Vec<TextRow> = st
            .query_map(params![before, link, rows as i64], |r| {
                let link: Vec<u8> = r.get(1)?;
                let id: Vec<u8> = r.get(2)?;
                Ok((
                    r.get::<_, i64>(0)?,
                    link,
                    id,
                    r.get::<_, i64>(3)?,
                    r.get::<_, String>(4)?,
                    r.get::<_, String>(5)?,
                ))
            })?
            .filter_map(std::result::Result::ok)
            .filter_map(|(seq, link, id, ts, dir, text)| {
                Some(TextRow {
                    seq,
                    link: LinkId(link.try_into().ok()?),
                    id: id.try_into().ok()?,
                    ts: ts.max(0) as u64,
                    incoming: dir == "in",
                    text,
                })
            })
            .collect();
        // What the chat shows (CONTROL §49): the newest text of an edited message, nothing of a deleted one
        let mut shown = Vec::with_capacity(out.len());
        for mut row in out {
            let s = crate::msgactions::link_shown(
                self.conn(),
                &row.link,
                &antenna_proto::MessageId(row.id),
            )?;
            if s.deleted || s.hidden {
                continue;
            }
            if let Some((t, _)) = s.edit {
                row.text = t;
            }
            shown.push(row);
        }
        Ok(shown)
    }
}

/// Whether `text` has `needle` (already in lower case), comparing Unicode lower case.
pub(crate) fn matches(text: &str, needle: &str) -> bool {
    text.to_lowercase().contains(needle)
}

impl Session {
    /// `search`: up to `limit` hits below `before`, newest first; `next_before` goes on where this call stopped.
    pub fn search(
        &self,
        query: &str,
        contact: Option<&str>,
        before: Option<i64>,
        limit: Option<u32>,
    ) -> Result<SearchResults> {
        let q = query.trim();
        if q.is_empty() || q.chars().count() > MAX_QUERY {
            return Err(Error::bad_request(format!(
                "query: 1 to {MAX_QUERY} characters"
            )));
        }
        let needle = q.to_lowercase();
        let limit = limit.unwrap_or(DEFAULT_HITS).clamp(1, MAX_HITS) as usize;
        let only = match contact {
            Some(c) => Some(
                self.find_link(c)
                    .map_err(|_| Error::new(code::NOT_FOUND, format!("no contact {c:?}")))?,
            ),
            None => None,
        };
        let rows = self
            .db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .texts_back(
                only.as_ref().map(|r| &r.link_id),
                before.unwrap_or(i64::MAX),
                SCAN_ROWS,
            )?;
        let scanned_all = rows.len() < SCAN_ROWS;
        let mut labels = std::collections::HashMap::new();
        let mut results = Vec::new();
        let mut last = None;
        for r in rows {
            last = Some(r.seq);
            if self.contact_state(&r.link) == ContactState::Request || !matches(&r.text, &needle) {
                continue;
            }
            let label = labels
                .entry(r.link)
                .or_insert_with(|| self.find_link(&r.link.to_hex()).ok().map(|row| row.label))
                .clone();
            // A link that is gone (revoked) has no chat to open
            let Some(label) = label else { continue };
            results.push(SearchHit {
                contact: label,
                link_id: r.link.to_hex(),
                id: data_encoding::HEXLOWER.encode(&r.id),
                seq: r.seq,
                ts: r.ts,
                direction: if r.incoming { "in" } else { "out" }.into(),
                text: r.text,
            });
            if results.len() == limit {
                return Ok(SearchResults {
                    results,
                    next_before: last,
                });
            }
        }
        Ok(SearchResults {
            results,
            next_before: if scanned_all { None } else { last },
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unicode_lower_case_finds_any_case() {
        // "Yozh" in Cyrillic with the capital and small yo: one finds the other
        assert!(matches(
            "\u{401}\u{436}\u{438}\u{43a} came",
            "\u{451}\u{436}"
        ));
        assert!(matches("Dinner at SEVEN", "seven"));
        assert!(!matches("Dinner at six", "seven"));
    }
}
