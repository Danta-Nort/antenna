// SPDX-License-Identifier: AGPL-3.0-only
//! Several admins and removal by an admin (PROTOCOL §28.9, D-197; experimental), and the group's creator.
//!
//! The sequencer (D-154) is always an admin: it is the group's creator until a handover exists, and only it commits.
//! Other members become admins through a signed `role` message of an admin; every member checks the author when it
//! applies the message, keeps the newest role per member by the group clock it computed (PROTOCOL §28.4), and writes
//! its own system line. An admin that is not the sequencer removes a member by asking the sequencer with a `role`
//! message `removed`: the sequencer commits the removal when it applies the message, and nobody's membership changes
//! before that commit.

use antenna_proto::control::code;
use antenna_proto::envelope::LinkId;
use antenna_proto::group::{GroupBody, GroupEnvelopeCore, GroupId, MemberId, MemberRole};
use rusqlite::{Connection, OptionalExtension, params};

use super::clock::{Change, Target};
use super::events::{self, Change as Event};
use crate::error::{Error, Result};

fn forbidden() -> Error {
    Error::new(code::FORBIDDEN, "only the group's admins do that")
}

/// True when `member` is an admin of the group: the sequencer, or a member an admin made one.
pub(super) fn is_admin(
    conn: &Connection,
    g: &GroupId,
    member: &MemberId,
    sequencer: Option<&MemberId>,
) -> Result<bool> {
    if sequencer == Some(member) {
        return Ok(true);
    }
    let admin: Option<bool> = conn
        .query_row(
            "SELECT admin FROM group_admins WHERE group_id = ?1 AND member_id = ?2",
            params![&g.0[..], &member.0[..]],
            |r| r.get(0),
        )
        .optional()?;
    Ok(admin == Some(true))
}

/// The members other than the sequencer that an admin made admins.
pub(super) fn made_admins(conn: &Connection, g: &GroupId) -> Result<Vec<MemberId>> {
    let mut st =
        conn.prepare("SELECT member_id FROM group_admins WHERE group_id = ?1 AND admin = 1")?;
    let rows: Vec<Vec<u8>> = st
        .query_map(params![&g.0[..]], |r| r.get(0))?
        .collect::<rusqlite::Result<_>>()?;
    rows.into_iter()
        .map(|b| {
            Ok(MemberId(b.try_into().map_err(|_| {
                Error::internal("db: group admin is not 32 bytes")
            })?))
        })
        .collect()
}

/// A `details` or `role` message is an admin's (PROTOCOL §28.8, §28.9), and a `role` names a current member and does
/// not take the sequencer's rights away. Checked when the message is applied, before anything is stored.
pub(super) fn authorize(
    conn: &Connection,
    g: &GroupId,
    core: &GroupEnvelopeCore,
    sequencer: Option<&MemberId>,
    current: &[MemberId],
) -> Result<()> {
    match &core.body {
        GroupBody::Details(_) => {
            if !is_admin(conn, g, &core.author, sequencer)? {
                return Err(Error::new(
                    code::FORBIDDEN,
                    "only the group's admins change its name and photo",
                ));
            }
        }
        GroupBody::Role(r) => {
            if !is_admin(conn, g, &core.author, sequencer)? {
                return Err(forbidden());
            }
            if !current.contains(&r.member) {
                return Err(Error::new(code::BAD_REQUEST, "not a member of the group"));
            }
            if sequencer == Some(&r.member) && r.role != MemberRole::Admin {
                return Err(Error::new(
                    code::BAD_REQUEST,
                    "the group's creator is always an admin",
                ));
            }
        }
        _ => {}
    }
    Ok(())
}

/// What the sequencer settles after another admin's change ([`super::settle`]): the role it set, or the name.
pub(super) fn to_settle(body: &GroupBody) -> Option<super::Settle> {
    match body {
        GroupBody::Role(r) if r.role != MemberRole::Removed => Some(super::Settle::Role(r.member)),
        GroupBody::Details(d) if d.name.is_some() => Some(super::Settle::Name),
        _ => None,
    }
}

/// A `role` or `details` message [`authorize`] refused because its author is no longer an admin here, from an admin
/// this node took back (an author that never was one gets no answer): what the sequencer settles instead of only
/// refusing it. The author wrote it before it learned it was taken back, and members that had it first applied it.
pub(super) fn stale(
    conn: &Connection,
    g: &GroupId,
    core: &GroupEnvelopeCore,
    sequencer: Option<&MemberId>,
    current: &[MemberId],
) -> Result<Option<super::Settle>> {
    if is_admin(conn, g, &core.author, sequencer)? {
        return Ok(None);
    }
    let taken_back: Option<bool> = conn
        .query_row(
            "SELECT admin FROM group_admins WHERE group_id = ?1 AND member_id = ?2",
            params![&g.0[..], &core.author.0[..]],
            |r| r.get(0),
        )
        .optional()?;
    if taken_back != Some(false) {
        return Ok(None);
    }
    Ok(to_settle(&core.body).filter(|s| match s {
        super::Settle::Role(m) => current.contains(m) && sequencer != Some(m),
        super::Settle::Name => true,
    }))
}

/// Applies a stored `role` message: per member, the newest by the group clock this node computed wins, then the
/// sequencer's, then the larger message ID (PROTOCOL §28.4, [`Order`](super::clock::Order)); a late older one changes
/// nothing. Returns the member to remove when the message asks for a removal (only the sequencer acts on it).
pub(super) fn apply(
    conn: &Connection,
    g: &GroupId,
    core: &GroupEnvelopeCore,
    change: &Change<'_>,
    links: &[(MemberId, Option<LinkId>)],
) -> Result<Option<MemberId>> {
    let GroupBody::Role(r) = &core.body else {
        return Ok(None);
    };
    let admin = match r.role {
        MemberRole::Removed => return Ok(Some(r.member)),
        MemberRole::Admin => true,
        MemberRole::Member => false,
    };
    let last: Option<(i64, bool)> = conn
        .query_row(
            "SELECT lamport, admin FROM group_admins WHERE group_id = ?1 AND member_id = ?2",
            params![&g.0[..], &r.member.0[..]],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .optional()?;
    if !change.wins(conn, g, Target::Role(&r.member))? {
        return Ok(None);
    }
    let lamport = change.order.clock();
    conn.execute(
        "INSERT INTO group_admins(group_id, member_id, admin, lamport) VALUES (?1, ?2, ?3, ?4)
         ON CONFLICT(group_id, member_id) DO UPDATE SET admin = excluded.admin, lamport = excluded.lamport",
        params![&g.0[..], &r.member.0[..], admin, lamport],
    )?;
    // A line only when the role changes: a repeated grant says nothing new
    if last.map(|(_, a)| a) != Some(admin) && (admin || last.is_some()) {
        let link_of = |m: &MemberId| links.iter().find(|(id, _)| id == m).and_then(|(_, l)| *l);
        events::record(
            conn,
            g,
            if admin {
                Event::AdminAdded
            } else {
                Event::AdminRemoved
            },
            &r.member,
            link_of(&r.member).as_ref(),
            Some(&core.author),
            link_of(&core.author).as_ref(),
        )?;
    }
    Ok(None)
}

/// Removed members lose their role with their membership.
pub(super) fn forget(conn: &Connection, g: &GroupId, removed: &[MemberId]) -> Result<()> {
    for m in removed {
        conn.execute(
            "DELETE FROM group_admins WHERE group_id = ?1 AND member_id = ?2",
            params![&g.0[..], &m.0[..]],
        )?;
    }
    Ok(())
}

/// The group's creator as this node knows it: the member that created it here, or the sequencer that added this node.
/// `None` for a group joined before the creator was kept (the caller shows the sequencer).
pub(super) fn creator(conn: &Connection, g: &GroupId) -> Result<Option<MemberId>> {
    let c: Option<Option<Vec<u8>>> = conn
        .query_row(
            "SELECT creator FROM groups WHERE group_id = ?1",
            params![&g.0[..]],
            |r| r.get(0),
        )
        .optional()?;
    c.flatten()
        .map(|b| {
            Ok(MemberId(b.try_into().map_err(|_| {
                Error::internal("db: group creator is not 32 bytes")
            })?))
        })
        .transpose()
}

/// Keeps the group's creator (at creation, and when the Welcome names the sequencer that added this node).
pub(super) fn set_creator(conn: &Connection, g: &GroupId, m: &MemberId) -> Result<()> {
    conn.execute(
        "UPDATE groups SET creator = ?2 WHERE group_id = ?1 AND creator IS NULL",
        params![&g.0[..], &m.0[..]],
    )?;
    Ok(())
}
