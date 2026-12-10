// SPDX-License-Identifier: AGPL-3.0-only
//! What the owner's commands and the window read about a group: who is in it (and over which link), who orders it,
//! how many frames wait (held here, or unacknowledged in the outboxes), and one message by its ID.

use antenna_groups::Group;
use antenna_proto::envelope::{LinkId, MessageId};
use antenna_proto::group::{GroupEnvelope, GroupEnvelopeCore, GroupId, MemberId};
use rusqlite::{OptionalExtension, params};

use super::{GroupInfo, GroupMessage, Status, admins, contact_links, engine, list, not_found, row};
use crate::error::{Error, Result};
use crate::store::Db;

/// A member as this node knows it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MemberRow {
    /// Member ID.
    pub id: MemberId,
    /// The link with that member's node, if this node has one.
    pub link: Option<LinkId>,
    /// This node.
    pub you: bool,
    /// The member orders membership changes.
    pub sequencer: bool,
    /// The member is an admin (the sequencer, or made one, D-197).
    pub admin: bool,
    /// The member created the group (as this node knows it; the sequencer when it does not, D-197).
    pub creator: bool,
}

/// A group with its members.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Detail {
    /// The list entry.
    pub info: GroupInfo,
    /// The link the invitation came over (for an invited or joining node).
    pub via_link: Option<LinkId>,
    /// Members of the current epoch (empty before joining and after leaving).
    pub members: Vec<MemberRow>,
    /// Frames waiting for an earlier one.
    pub held: u32,
    /// This node's frames of the group not acknowledged yet, and how many of them have a mailbox copy (D-177).
    pub waiting: (u32, u32),
    /// This node is an admin (D-197).
    pub admin: bool,
    /// The owner muted the group.
    pub muted: bool,
    /// The owner blocked the group.
    pub blocked: bool,
    /// Other contacts whose invitations claimed this group's ID (GROUPS.md §6), never opened.
    pub claims: Vec<LinkId>,
    /// A pending invitation that came as the group of a link this node opened (D-197 as amended 2026-12-07).
    pub by_link: bool,
    /// The member count a pending invitation states (the inviter's word), 0 otherwise.
    pub invite_members: u32,
}

/// One group in detail.
pub fn detail(db: &Db, g: &GroupId) -> Result<Detail> {
    let conn = db.conn();
    let r = row(conn, g)?.ok_or_else(not_found)?;
    let info = list(db)?
        .into_iter()
        .find(|i| i.id == *g)
        .ok_or_else(not_found)?;
    let mut members = Vec::new();
    if let (Status::Member, Some(state)) = (r.status, r.state.as_deref()) {
        let group = Group::restore(state).map_err(engine)?;
        let me = group.member_id();
        let seq = group.sequencer().ok();
        let seq_id = seq.map(MemberId);
        let creator = admins::creator(conn, g)?.or(seq_id);
        let links = contact_links(conn, g)?;
        for id in group.members() {
            let m = MemberId(id);
            members.push(MemberRow {
                id: m,
                link: links.iter().find(|(m, _)| m.0 == id).and_then(|(_, l)| *l),
                you: id == me,
                sequencer: Some(id) == seq,
                admin: admins::is_admin(conn, g, &m, seq_id.as_ref())?,
                creator: creator == Some(m),
            });
        }
    }
    let held = u32::try_from(super::held::count(conn, g)?).unwrap_or(u32::MAX);
    let admin = members.iter().any(|m| m.you && m.admin);
    let (muted, blocked, by_link, invite_members): (bool, bool, bool, i64) = conn.query_row(
        "SELECT muted, blocked, by_link, invite_members FROM groups WHERE group_id = ?1",
        params![&g.0[..]],
        |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
    )?;
    let pending = r.status == Status::Invited;
    let (w, m): (i64, i64) = conn.query_row(
        "SELECT count(*), count(mbx_epoch) FROM group_out WHERE group_id = ?1",
        params![&g.0[..]],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )?;
    Ok(Detail {
        info,
        via_link: r.via_link,
        members,
        held,
        waiting: (
            u32::try_from(w).unwrap_or(u32::MAX),
            u32::try_from(m).unwrap_or(u32::MAX),
        ),
        admin,
        muted,
        blocked,
        claims: super::events::claims(conn, g)?,
        by_link: pending && by_link,
        invite_members: if pending {
            u32::try_from(invite_members).unwrap_or(0)
        } else {
            0
        },
    })
}

/// One stored message of a group.
pub fn message_by_id(db: &Db, g: &GroupId, id: &MessageId) -> Result<Option<GroupMessage>> {
    let conn = db.conn();
    let Some(bytes) = conn
        .query_row(
            "SELECT envelope FROM group_messages WHERE group_id = ?1 AND id = ?2",
            params![&g.0[..], &id.0[..]],
            |r| r.get::<_, Vec<u8>>(0),
        )
        .optional()?
    else {
        return Ok(None);
    };
    let r = row(conn, g)?.ok_or_else(not_found)?;
    let me = match r.state.as_deref() {
        Some(s) if matches!(r.status, Status::Member | Status::Left) => {
            Some(Group::restore(s).map_err(engine)?.member_id())
        }
        _ => None,
    };
    let env: GroupEnvelope = antenna_proto::from_cbor(&bytes)?;
    let core: GroupEnvelopeCore = antenna_proto::from_cbor(&env.core)?;
    if core.group != *g {
        return Err(Error::internal("db: group message of another group"));
    }
    Ok(Some(GroupMessage {
        id: env.id,
        author: core.author,
        own: Some(core.author.0) == me,
        ts: core.ts,
        body: core.body,
        reply: core.reply,
        fwd: core.fwd == Some(true),
    }))
}
