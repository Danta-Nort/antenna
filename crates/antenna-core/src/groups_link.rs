// SPDX-License-Identifier: AGPL-3.0-only
//! A group's link (D-197, later 2026-12-02, amended 2026-12-07; PROTOCOL §28.2; experimental with `groups-link/1`).
//!
//! The group's creator shares a link to join: an ordinary one-person contact invite that remembers the group. A shared
//! invite makes the contact at once on both sides (D-206), and the creator's node then invites the person to that group
//! with `by_link` set. The link does not carry the group, so which group it was for is only the creator's word, and any
//! shared invite (a profile code, a personal link) would do as well. So the invitation never joins by itself: it waits
//! for the owner like any other, and when it is the link's group the window asks at once "Join group X?" with the
//! group's name and member count, one tap, as Telegram and WhatsApp group links do. What marks it as the link's
//! (`groups.by_link`), failing closed to an ordinary invitation in the list:
//! - the link was made by this node opening a shared `link` or `qr` invite (the joiner's side: never a link this
//!   node's owner invited with, never an `@name` contact), at most [`TAKE_FOR_MS`] ago, and the contact is not blocked;
//! - the group is the first one a flagged invitation named over this link (`links.join_group`, kept where the owner's
//!   decline cannot reset it): one link, one question, and an invitation to any other group waits in the list;
//! - the invitation was offered at all ([`super::on_invite`]): a group this node is in, left or blocked is never
//!   reopened by it, and another contact's invitation to a known group ID is only a claim the owner sees.

use antenna_proto::envelope::LinkId;
use antenna_proto::group::GroupInvite;
use rusqlite::{Connection, OptionalExtension, params};

use crate::contacts::Via;
use crate::error::Result;
use crate::store::{Db, PairRole};

/// How long after the link was made its group's invitation is still asked about at once: the creator's node invites
/// within seconds of the pairing and tries again for 10 minutes; a day leaves room for a node that went offline
/// between the two. Later, the invitation waits in the list as any other.
pub const TAKE_FOR_MS: u64 = 24 * 60 * 60 * 1000;

/// What became of a contact's invitation.
#[derive(Debug, PartialEq, Eq)]
pub enum Taken {
    /// Not offered: a group this node is in, left or blocked.
    NotShown,
    /// Another contact's invitation claims the ID of a group this node knows: shown as a conflict, never opened
    /// ([`super::Invited::Claimed`]).
    Claimed,
    /// Offered to the owner, who accepts or declines it.
    Waiting,
    /// Offered to the owner as the group of the link this node opened: the window asks "Join group X?" at once.
    Asking,
}

/// When this node made `link` by opening a shared `link` or `qr` invite: when the link was made (ms). `None` for a
/// link this node invited with, an `@name` contact or a v1 code.
pub fn opened_here(conn: &Connection, link: &LinkId) -> Result<Option<u64>> {
    let r: Option<(String, String, i64)> = conn
        .query_row(
            "SELECT role, via, created_ms FROM links WHERE link_id = ?1",
            params![&link.0[..]],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .optional()?;
    Ok(r.and_then(|(role, via, ms)| {
        let shared = matches!(Via::parse(&via), Ok(Via::Link | Via::Qr));
        (role == PairRole::Joiner.as_str() && shared).then(|| u64::try_from(ms).unwrap_or(0))
    }))
}

/// A contact's invitation arrived over `from`: stored as [`super::on_invite`] does, and marked as the link's group when
/// it is the group of the link this node opened. It never joins by itself. `opened_ms`: [`opened_here`] for `from`,
/// `None` when the contact is blocked.
pub fn on_invite(
    db: &mut Db,
    from: &LinkId,
    inv: &GroupInvite,
    opened_ms: Option<u64>,
    now_ms: u64,
) -> Result<Taken> {
    match super::on_invite(db, from, inv)? {
        super::Invited::Offered => {}
        super::Invited::Known => return Ok(Taken::NotShown),
        super::Invited::Claimed => return Ok(Taken::Claimed),
    }
    let Some(opened) = opened_ms.filter(|_| inv.by_link) else {
        return Ok(Taken::Waiting);
    };
    if now_ms.saturating_sub(opened) > TAKE_FOR_MS {
        return Ok(Taken::Waiting);
    }
    // One link, one question: the first flagged group is kept with the link, where declining (which deletes the
    // group's row) cannot make a later one the first
    let tx = db.tx()?;
    let first: Option<Option<Vec<u8>>> = tx
        .query_row(
            "SELECT join_group FROM links WHERE link_id = ?1",
            params![&from.0[..]],
            |r| r.get(0),
        )
        .optional()?;
    let ours = match first {
        None => false,
        Some(None) => {
            tx.execute(
                "UPDATE links SET join_group = ?2 WHERE link_id = ?1",
                params![&from.0[..], &inv.group.0[..]],
            )?;
            true
        }
        Some(Some(g)) => g == inv.group.0,
    };
    if ours {
        tx.execute(
            "UPDATE groups SET by_link = 1 WHERE group_id = ?1",
            params![&inv.group.0[..]],
        )?;
    }
    tx.commit()?;
    Ok(if ours { Taken::Asking } else { Taken::Waiting })
}

#[cfg(test)]
#[path = "groups_link_tests.rs"]
mod tests;
