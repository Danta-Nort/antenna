// SPDX-License-Identifier: AGPL-3.0-only
//! Reactions to a message (`docs/PROTOCOL.md` §32, `docs/CONTROL.md` §47, D-195).
//!
//! The owner's window asks `react` with a message of the link and one emoji (or none, to take the reaction back); the
//! daemon checks the message is a text or file message of that link, and sends the contact a signed `control` /
//! `react` message from its link-root when the contact's node has `react/0`. Like any message of the history it is
//! queued, put in the contact's mailbox at once (server first, D-181) and resent after a rollback.
//!
//! The receiver keeps one reaction per side per message, the newest by the author's counter `n`, in `reactions`: a
//! table derived from the signed history, only for display. It takes a reaction only from the side's link-root (an
//! agent never reacts for the person, `agentid::check_incoming`), refuses a live one whose message it does not have
//! while it has the reaction's whole past (its parents), and applies nothing from a blocked contact.
//!
//! Reactions are statuses, not lines of the chat: their `control` messages never show in `history`, they never count
//! as unread, never notify and never reach agents (no `inbox`, `history` or event of an agent carries them).

use std::sync::PoisonError;

use antenna_proto::{
    Body, LinkId, MessageId, MessageType,
    control::{ReactionView, ReactionsInfo, code},
    reaction::{ReactBody, valid_emoji},
};
use rusqlite::{Connection, OptionalExtension, params};

use crate::{
    error::{Error, Result},
    events::NodeEvent,
    node::{LinkShared, Session},
    store::LinkRow,
};

/// One row per side per message: the side's newest reaction (`emoji` NULL: taken back) and the counter `n` of the
/// message that set it. Removed with the link's history.
pub(crate) const SCHEMA: &str = "
CREATE TABLE IF NOT EXISTS reactions(
  link_id BLOB NOT NULL,
  ref BLOB NOT NULL,
  mine INTEGER NOT NULL,
  emoji TEXT,
  n INTEGER NOT NULL,
  at_ms INTEGER NOT NULL,
  PRIMARY KEY(link_id, ref, mine)
);
";

/// The message kinds a reaction may go under (PROTOCOL §32): texts and files (photos, videos and voice messages are
/// files).
const REACTABLE: &str = "kind IN ('text', 'file')";

/// Whether `id` is a text or file message of the link's history, either side's. `shown`: also one the owner's window
/// shows (not hidden, as a blocked contact's messages are).
pub(crate) fn reactable(
    conn: &Connection,
    link: &LinkId,
    id: &MessageId,
    shown: bool,
) -> Result<bool> {
    Ok(conn
        .query_row(
            &format!(
                "SELECT 1 FROM messages WHERE link_id = ?1 AND id = ?2 AND {REACTABLE}{}",
                if shown { " AND hidden = 0" } else { "" }
            ),
            params![&link.0[..], &id.0[..]],
            |_| Ok(()),
        )
        .optional()?
        .is_some())
}

/// A live reaction from the contact: its message must be a text or file message of this link. When the receiver does
/// not have it but misses some of the reaction's parents, the message may still come (out of order through a
/// mailbox): taken, and shown once the message is here. With the whole past at hand, an unknown message is refused.
pub(crate) fn check_incoming(
    conn: &Connection,
    link: &LinkId,
    body: &ReactBody,
    parents: &[MessageId],
) -> Result<()> {
    if reactable(conn, link, &body.reference, false)? {
        return Ok(());
    }
    let known = conn
        .query_row(
            "SELECT 1 FROM messages WHERE link_id = ?1 AND id = ?2",
            params![&link.0[..], &body.reference.0[..]],
            |_| Ok(()),
        )
        .optional()?
        .is_some();
    let mut st = conn.prepare("SELECT 1 FROM messages WHERE link_id = ?1 AND id = ?2")?;
    let mut all_parents = true;
    for p in parents {
        if !st.exists(params![&link.0[..], &p.0[..]])? {
            all_parents = false;
            break;
        }
    }
    if known || all_parents {
        return Err(Error::bad_request(
            "react: no text or file message with this ID in the link",
        ));
    }
    Ok(())
}

/// A side's reaction to `reference` (the contact's: kept only when newer by `n` than the one kept; ours: always the
/// latest the owner chose). Returns true when what is shown changed.
pub(crate) fn apply(
    conn: &Connection,
    link: &LinkId,
    reference: &MessageId,
    mine: bool,
    emoji: Option<&str>,
    n: u64,
    at_ms: u64,
) -> Result<bool> {
    let prev: Option<(Option<String>, i64)> = conn
        .query_row(
            "SELECT emoji, n FROM reactions WHERE link_id = ?1 AND ref = ?2 AND mine = ?3",
            params![&link.0[..], &reference.0[..], mine],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?;
    if let Some((_, prev_n)) = &prev
        && !mine
        && *prev_n >= n as i64
    {
        return Ok(false);
    }
    conn.execute(
        "INSERT INTO reactions(link_id, ref, mine, emoji, n, at_ms) VALUES (?1, ?2, ?3, ?4, ?5, ?6)
         ON CONFLICT(link_id, ref, mine) DO UPDATE SET emoji = excluded.emoji, n = excluded.n, at_ms = excluded.at_ms",
        params![&link.0[..], &reference.0[..], mine, emoji, n as i64, at_ms as i64],
    )?;
    Ok(prev.and_then(|p| p.0).as_deref() != emoji)
}

/// The owner's own reaction to `reference`, if any.
fn mine(conn: &Connection, link: &LinkId, reference: &MessageId) -> Result<Option<String>> {
    Ok(conn
        .query_row(
            "SELECT emoji FROM reactions WHERE link_id = ?1 AND ref = ?2 AND mine = 1",
            params![&link.0[..], &reference.0[..]],
            |r| r.get::<_, Option<String>>(0),
        )
        .optional()?
        .flatten())
}

/// What is under `reference` now: the contact's reaction first, then the owner's.
pub(crate) fn of(
    conn: &Connection,
    link: &LinkId,
    reference: &MessageId,
) -> Result<Vec<ReactionView>> {
    let mut st = conn.prepare_cached(
        "SELECT emoji, mine FROM reactions WHERE link_id = ?1 AND ref = ?2 AND emoji IS NOT NULL ORDER BY mine",
    )?;
    let rows = st.query_map(params![&link.0[..], &reference.0[..]], |r| {
        Ok(ReactionView {
            emoji: r.get(0)?,
            mine: r.get(1)?,
        })
    })?;
    Ok(rows.collect::<std::result::Result<_, _>>()?)
}

/// The link's reactions are rows of its history: they go with it.
pub(crate) fn forget_link(conn: &Connection, link: &LinkId) -> Result<()> {
    conn.execute(
        "DELETE FROM reactions WHERE link_id = ?1",
        params![&link.0[..]],
    )?;
    Ok(())
}

fn parse_id(id: &str) -> Result<MessageId> {
    data_encoding::HEXLOWER_PERMISSIVE
        .decode(id.as_bytes())
        .ok()
        .and_then(|v| <[u8; 32]>::try_from(v).ok())
        .map(MessageId)
        .ok_or_else(|| Error::bad_request("the message ID is 64 hex digits"))
}

impl LinkShared {
    /// The contact's node takes the `react` body (`react/0`, PROTOCOL §32).
    pub(crate) fn peer_supports_react(&self) -> bool {
        self.peer_feat.load(std::sync::atomic::Ordering::SeqCst) & crate::node::FEAT_REACT != 0
    }

    /// The reactions of `reference` as the `react` reply and the `reactions` event carry them.
    pub(crate) fn reactions_info(&self, reference: &MessageId) -> Result<ReactionsInfo> {
        let reactions = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            of(db.conn(), &self.link_id, reference)?
        };
        Ok(ReactionsInfo {
            contact: self.label.clone(),
            link_id: self.link_id.to_hex(),
            id: reference.to_hex(),
            reactions,
        })
    }

    /// Owner subscriptions hear the message's reactions changed (never an agent's).
    pub(crate) fn emit_reactions(&self, reference: &MessageId) {
        match self.reactions_info(reference) {
            Ok(info) => {
                let _ = self.events.send(NodeEvent::Reactions {
                    link: self.link_id,
                    info: Box::new(info),
                });
            }
            Err(e) => tracing::warn!("link {}: reactions: {e}", self.short()),
        }
    }
}

impl Session {
    /// `react` (CONTROL §47): the owner's reaction under a message of the link, replaced or taken back.
    pub async fn react(
        &self,
        contact: &str,
        id: &str,
        emoji: Option<String>,
    ) -> Result<ReactionsInfo> {
        if let Some(e) = &emoji
            && !valid_emoji(e)
        {
            return Err(Error::bad_request("a reaction is one emoji"));
        }
        let id = parse_id(id)?;
        let row: LinkRow = self.find_link(contact)?;
        if self.link_held(&row.link_id) {
            return Err(Error::new(
                code::NOT_ACCEPTED,
                "this contact is not added yet: reactions come after the request is accepted",
            ));
        }
        let rt = self.rt(&row.link_id)?;
        // TESTS ONLY (debug builds): a sender that skips its own checks, so the test sees the receiver's rules hold
        let anyway = self.cfg.pairing_tamper == crate::pairing::Tamper::ReactAnyway;
        let current = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            if !anyway && !reactable(db.conn(), &row.link_id, &id, true)? {
                return Err(Error::new(
                    code::NOT_FOUND,
                    "no text, photo or file with this ID in the chat",
                ));
            }
            mine(db.conn(), &row.link_id, &id)?
        };
        rt.shared
            .learn_features(std::time::Duration::from_secs(3))
            .await;
        if !anyway && !rt.shared.peer_supports_react() {
            return Err(Error::new(
                code::FORBIDDEN,
                "the contact's Antenna does not take reactions yet: it needs an update",
            ));
        }
        // The same reaction again changes nothing and sends nothing
        if current == emoji && !anyway {
            return rt.shared.reactions_info(&id);
        }
        let sh = rt.shared.clone();
        let body = Body::React(ReactBody {
            reference: id,
            emoji: emoji.clone(),
        });
        let appended = tokio::task::spawn_blocking(move || sh.append(MessageType::Control, body))
            .await
            .map_err(|e| Error::internal(format!("react: {e}")))??;
        {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            let n: i64 = db.conn().query_row(
                "SELECT n FROM messages WHERE id = ?1",
                params![&appended.id.0[..]],
                |r| r.get(0),
            )?;
            apply(
                db.conn(),
                &row.link_id,
                &id,
                true,
                emoji.as_deref(),
                n.max(0) as u64,
                crate::now_ms(),
            )?;
        }
        rt.shared.want_dial();
        rt.shared.kick.notify_one();
        rt.shared.emit_reactions(&id);
        rt.shared.reactions_info(&id)
    }

    /// The reactions under the messages of an owner's history page (CONTROL §47).
    pub(crate) fn fill_reactions(
        &self,
        link: &LinkId,
        items: &mut [antenna_proto::control::HistoryItem],
    ) -> Result<()> {
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        for it in items.iter_mut() {
            if it.kind != "text" && it.kind != "file" {
                continue;
            }
            let Ok(id) = parse_id(&it.id) else { continue };
            it.reactions = of(db.conn(), link, &id)?;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn db() -> Connection {
        let c = Connection::open_in_memory().unwrap();
        c.execute_batch(
            "CREATE TABLE messages(seq INTEGER PRIMARY KEY, id BLOB, link_id BLOB, kind TEXT,
               hidden INTEGER NOT NULL DEFAULT 0);",
        )
        .unwrap();
        c.execute_batch(SCHEMA).unwrap();
        c
    }

    const L: LinkId = LinkId([1; 32]);

    fn ins(c: &Connection, id: u8, link: &LinkId, kind: &str, hidden: bool) {
        c.execute(
            "INSERT INTO messages(id, link_id, kind, hidden) VALUES (?1, ?2, ?3, ?4)",
            params![vec![id; 32], &link.0[..], kind, hidden],
        )
        .unwrap();
    }

    fn body(r: u8) -> ReactBody {
        ReactBody {
            reference: MessageId([r; 32]),
            emoji: Some("\u{1F44D}".into()),
        }
    }

    /// Negative control (seen failing once): with the "whole past at hand" rule removed, a reaction to a message of
    /// another link was taken.
    #[test]
    fn a_reaction_goes_only_under_a_text_or_file_of_this_link() {
        let c = db();
        ins(&c, 1, &L, "text", false);
        ins(&c, 2, &L, "file", true);
        ins(&c, 3, &L, "control", false);
        ins(&c, 4, &LinkId([9; 32]), "text", false);
        let past = [MessageId([1; 32])];
        assert!(check_incoming(&c, &L, &body(1), &past).is_ok());
        assert!(
            check_incoming(&c, &L, &body(2), &past).is_ok(),
            "a hidden file still counts"
        );
        let refused = |r: u8, parents: &[MessageId]| {
            check_incoming(&c, &L, &body(r), parents).map_err(|e| e.code)
        };
        assert_eq!(
            refused(3, &past),
            Err(code::BAD_REQUEST),
            "a control message"
        );
        assert_eq!(
            refused(4, &past),
            Err(code::BAD_REQUEST),
            "another link's message"
        );
        assert_eq!(
            refused(7, &past),
            Err(code::BAD_REQUEST),
            "unknown, the past at hand"
        );
        assert_eq!(
            refused(7, &[]),
            Err(code::BAD_REQUEST),
            "unknown, no parents to miss"
        );
        // A missing parent: the message may still come through the mailbox
        assert!(check_incoming(&c, &L, &body(7), &[MessageId([8; 32])]).is_ok());
        // A control message is never reactable, whatever is missing
        assert_eq!(refused(3, &[MessageId([8; 32])]), Err(code::BAD_REQUEST));
        // The owner reacts only to what the chat shows
        assert!(reactable(&c, &L, &MessageId([1; 32]), true).unwrap());
        assert!(!reactable(&c, &L, &MessageId([2; 32]), true).unwrap());
    }

    #[test]
    fn one_reaction_per_side_the_newest_wins() {
        let c = db();
        let r = MessageId([1; 32]);
        assert!(apply(&c, &L, &r, false, Some("\u{2764}\u{FE0F}"), 5, 1).unwrap());
        // Replaced by a newer one; an older one (a resend after it) changes nothing
        assert!(apply(&c, &L, &r, false, Some("\u{1F44D}"), 6, 2).unwrap());
        assert!(!apply(&c, &L, &r, false, Some("\u{1F622}"), 4, 3).unwrap());
        assert!(
            !apply(&c, &L, &r, false, Some("\u{1F44D}"), 7, 3).unwrap(),
            "the same again"
        );
        // Ours is kept apart: the same emoji twice is two people
        assert!(apply(&c, &L, &r, true, Some("\u{1F44D}"), 1, 4).unwrap());
        assert_eq!(
            of(&c, &L, &r).unwrap(),
            vec![
                ReactionView {
                    emoji: "\u{1F44D}".into(),
                    mine: false
                },
                ReactionView {
                    emoji: "\u{1F44D}".into(),
                    mine: true
                }
            ]
        );
        // Taken back
        assert!(apply(&c, &L, &r, false, None, 8, 5).unwrap());
        assert!(apply(&c, &L, &r, true, None, 2, 5).unwrap());
        assert!(of(&c, &L, &r).unwrap().is_empty());
        forget_link(&c, &L).unwrap();
        assert!(mine(&c, &L, &r).unwrap().is_none());
    }
}
