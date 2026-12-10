// SPDX-License-Identifier: AGPL-3.0-only
//! A group's system lines (GROUPS.md §7): who created the group, who was added, who joined, left or was removed, as
//! this node saw each change happen. They are local records, never sent: every member's node writes its own from the
//! MLS commits it applies, so nothing a member says about membership is taken on its word. The conversation shows
//! them between the messages in the order they happened here (`after_seq`: the last stored message at that moment).
//!
//! The admin's changes of the group's name and photo (D-175) are lines too, written when the signed message that carries
//! them is applied; the message itself is not shown in the conversation.
//!
//! A removal is "left" when the member asked to leave first (its leave proposal reached this node, or this node made
//! it), otherwise "removed" by the sequencer, the only member whose commits are applied (D-154).

use antenna_proto::envelope::LinkId;
use antenna_proto::group::{GroupId, MemberId};
use rusqlite::{Connection, OptionalExtension, params};

use super::GroupMessage;
use crate::error::{Error, Result};
use crate::store::Db;

/// What happened.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Change {
    /// This node created the group.
    Created,
    /// The sequencer added a member.
    Added,
    /// This node joined (the Welcome came); `by` is the sequencer who added it.
    Joined,
    /// The sequencer removed a member.
    Removed,
    /// A member left on its own.
    Left,
    /// The admin renamed the group (`detail`: the new name; D-175).
    Renamed,
    /// The admin set a new photo for the group.
    Photo,
    /// The admin removed the group's photo.
    PhotoRemoved,
    /// An admin made the member an admin (D-197).
    AdminAdded,
    /// An admin took the member's admin rights back (D-197).
    AdminRemoved,
    /// A contact's word that it is this member did not hold (PROTOCOL §28.12, D-224): the member stays a stranger;
    /// `member_link` is the contact whose word it was.
    ContactMismatch,
    /// A contact's invitation claimed this group's ID (GROUPS.md §6): never opened; `member_link` is that contact,
    /// `member` is all zeros (no member of the group).
    InviteConflict,
}

impl Change {
    fn as_str(self) -> &'static str {
        match self {
            Change::Created => "created",
            Change::Added => "added",
            Change::Joined => "joined",
            Change::Removed => "removed",
            Change::Left => "left",
            Change::Renamed => "renamed",
            Change::Photo => "photo",
            Change::PhotoRemoved => "photo_removed",
            Change::AdminAdded => "admin_added",
            Change::AdminRemoved => "admin_removed",
            Change::ContactMismatch => "contact_mismatch",
            Change::InviteConflict => "invite_conflict",
        }
    }

    fn parse(s: &str) -> Option<Self> {
        Some(match s {
            "created" => Change::Created,
            "added" => Change::Added,
            "joined" => Change::Joined,
            "removed" => Change::Removed,
            "left" => Change::Left,
            "renamed" => Change::Renamed,
            "photo" => Change::Photo,
            "photo_removed" => Change::PhotoRemoved,
            "admin_added" => Change::AdminAdded,
            "admin_removed" => Change::AdminRemoved,
            "contact_mismatch" => Change::ContactMismatch,
            "invite_conflict" => Change::InviteConflict,
            _ => return None,
        })
    }
}

/// The hidden mark of a member who asked to leave, until the commit that removes it.
const LEAVING: &str = "leaving";

/// One system line.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EventLine {
    /// Its ID: 32 random bytes, only for telling lines apart.
    pub id: [u8; 32],
    /// What happened.
    pub change: Change,
    /// The member it happened to.
    pub member: MemberId,
    /// The link with that member's node when the line was written (kept: a removed member is no longer in
    /// `group_members`, and the line still names the contact).
    pub member_link: Option<LinkId>,
    /// Who did it: the sequencer for `added`, `removed` and `joined`; `None` for `created` and `left`.
    pub by: Option<MemberId>,
    /// The link with that member's node, if any.
    pub by_link: Option<LinkId>,
    /// This node's clock, ms.
    pub ts: u64,
    /// The new name, for `renamed`.
    pub detail: Option<String>,
}

/// A message or a system line, in the order the conversation shows them.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Line {
    /// A member's message.
    Message(GroupMessage),
    /// A system line.
    Event(EventLine),
}

fn blob32(v: Option<Vec<u8>>, what: &str) -> Result<Option<[u8; 32]>> {
    v.map(|b| {
        b.try_into()
            .map_err(|_| Error::internal(format!("db: {what} is not 32 bytes")))
    })
    .transpose()
}

/// Writes a line after the messages stored so far.
pub(super) fn record(
    conn: &Connection,
    g: &GroupId,
    change: Change,
    member: &MemberId,
    member_link: Option<&LinkId>,
    by: Option<&MemberId>,
    by_link: Option<&LinkId>,
) -> Result<()> {
    insert(
        conn,
        g,
        change.as_str(),
        member,
        member_link,
        by,
        by_link,
        None,
    )
}

/// A contact's invitation over `from` claimed this group's ID: one line per contact, however often it repeats.
pub(super) fn record_claim(conn: &Connection, g: &GroupId, from: &LinkId) -> Result<()> {
    let kind = Change::InviteConflict.as_str();
    let seen = conn
        .query_row(
            "SELECT 1 FROM group_events WHERE group_id = ?1 AND kind = ?2 AND member_link = ?3",
            params![&g.0[..], kind, &from.0[..]],
            |_| Ok(()),
        )
        .optional()?
        .is_some();
    if !seen {
        record(
            conn,
            g,
            Change::InviteConflict,
            &MemberId([0; 32]),
            Some(from),
            None,
            None,
        )?;
    }
    Ok(())
}

/// The contacts whose invitations claimed this group's ID, oldest first.
pub fn claims(conn: &Connection, g: &GroupId) -> Result<Vec<LinkId>> {
    let mut st = conn.prepare(
        "SELECT member_link FROM group_events WHERE group_id = ?1 AND kind = ?2 AND member_link IS NOT NULL
         ORDER BY seq ASC",
    )?;
    let rows: Vec<Vec<u8>> = st
        .query_map(params![&g.0[..], Change::InviteConflict.as_str()], |r| {
            r.get(0)
        })?
        .collect::<rusqlite::Result<_>>()?;
    rows.into_iter()
        .map(|b| blob32(Some(b), "link id").map(|l| LinkId(l.unwrap_or_default())))
        .collect()
}

/// The admin `member` changed the group's details (D-175): a line per change, `detail` the new name for a rename.
pub(super) fn record_details(
    conn: &Connection,
    g: &GroupId,
    change: Change,
    member: &MemberId,
    member_link: Option<&LinkId>,
    detail: Option<&str>,
) -> Result<()> {
    insert(
        conn,
        g,
        change.as_str(),
        member,
        member_link,
        None,
        None,
        detail,
    )
}

#[allow(
    clippy::too_many_arguments,
    reason = "one row of group_events, its columns named at the call"
)]
fn insert(
    conn: &Connection,
    g: &GroupId,
    kind: &str,
    member: &MemberId,
    member_link: Option<&LinkId>,
    by: Option<&MemberId>,
    by_link: Option<&LinkId>,
    detail: Option<&str>,
) -> Result<()> {
    conn.execute(
        "INSERT INTO group_events(group_id, id, after_seq, ts, kind, member, member_link, actor, actor_link, detail)
         VALUES (?1, ?2, (SELECT coalesce(max(seq), 0) FROM group_messages WHERE group_id = ?1), ?3, ?4, ?5, ?6, ?7, ?8,
         ?9)",
        params![
            &g.0[..],
            &antenna_files::crypt::random_bytes::<32>()[..],
            crate::now_ms() as i64,
            kind,
            &member.0[..],
            member_link.map(|l| l.0.to_vec()),
            by.map(|m| m.0.to_vec()),
            by_link.map(|l| l.0.to_vec()),
            detail,
        ],
    )?;
    Ok(())
}

/// A member asked to leave: its removal, when the sequencer commits it, is "left", not "removed".
pub(super) fn mark_leaving(conn: &Connection, g: &GroupId, member: &MemberId) -> Result<()> {
    let marked = conn
        .query_row(
            "SELECT 1 FROM group_events WHERE group_id = ?1 AND kind = ?2 AND member = ?3",
            params![&g.0[..], LEAVING, &member.0[..]],
            |_| Ok(()),
        )
        .optional()?
        .is_some();
    if !marked {
        insert(conn, g, LEAVING, member, None, None, None, None)?;
    }
    Ok(())
}

/// The commit removed `member`: a line "left" when it asked to leave, "removed" by `by` otherwise.
pub(super) fn record_removal(
    conn: &Connection,
    g: &GroupId,
    member: &MemberId,
    member_link: Option<&LinkId>,
    by: &MemberId,
    by_link: Option<&LinkId>,
) -> Result<()> {
    let asked = conn.execute(
        "DELETE FROM group_events WHERE group_id = ?1 AND kind = ?2 AND member = ?3",
        params![&g.0[..], LEAVING, &member.0[..]],
    )? > 0;
    if asked {
        record(conn, g, Change::Left, member, member_link, None, None)
    } else {
        record(
            conn,
            g,
            Change::Removed,
            member,
            member_link,
            Some(by),
            by_link,
        )
    }
}

/// The system lines with `after_seq >= from`, oldest first, each with its `after_seq`.
fn lines_from(conn: &Connection, g: &GroupId, from: i64) -> Result<Vec<(i64, EventLine)>> {
    let mut st = conn.prepare(
        "SELECT after_seq, id, kind, member, member_link, actor, actor_link, ts, detail FROM group_events
         WHERE group_id = ?1 AND after_seq >= ?2 AND kind != ?3 ORDER BY seq ASC",
    )?;
    let rows = st.query_map(params![&g.0[..], from, LEAVING], |r| {
        Ok((
            r.get::<_, i64>(0)?,
            r.get::<_, Vec<u8>>(1)?,
            r.get::<_, String>(2)?,
            r.get::<_, Vec<u8>>(3)?,
            r.get::<_, Option<Vec<u8>>>(4)?,
            r.get::<_, Option<Vec<u8>>>(5)?,
            r.get::<_, Option<Vec<u8>>>(6)?,
            r.get::<_, i64>(7)?,
            r.get::<_, Option<String>>(8)?,
        ))
    })?;
    let mut out = Vec::new();
    for row in rows {
        let (after, id, kind, member, member_link, by, by_link, ts, detail) = row?;
        // A kind from a newer build of this node is skipped, not an error: the history stays readable.
        let Some(change) = Change::parse(&kind) else {
            continue;
        };
        out.push((
            after,
            EventLine {
                id: blob32(Some(id), "event id")?.unwrap_or_default(),
                change,
                member: MemberId(blob32(Some(member), "member id")?.unwrap_or_default()),
                member_link: blob32(member_link, "link id")?.map(LinkId),
                by: blob32(by, "member id")?.map(MemberId),
                by_link: blob32(by_link, "link id")?.map(LinkId),
                ts: u64::try_from(ts).unwrap_or(0),
                detail,
            },
        ));
    }
    Ok(out)
}

/// The conversation: the latest `limit` messages (as [`super::messages`] returns them) with the system lines among
/// them. When older messages were left out, so are the lines before the last of them; with every message returned,
/// every line is.
pub fn timeline(db: &Db, g: &GroupId, limit: u32) -> Result<Vec<Line>> {
    let conn = db.conn();
    let messages = super::messages_with_seq(conn, g, limit)?;
    let total: i64 = conn.query_row(
        "SELECT count(*) FROM group_messages WHERE group_id = ?1 AND kind NOT IN ('details', 'call')",
        params![&g.0[..]],
        |r| r.get(0),
    )?;
    let all = i64::try_from(messages.len()).unwrap_or(i64::MAX) >= total;
    // From the message stored just before the oldest one returned: the lines between the two are shown too
    let from = match messages.first() {
        Some((seq, _)) if !all => conn.query_row(
            "SELECT coalesce(max(seq), 0) FROM group_messages WHERE group_id = ?1 AND seq < ?2
             AND kind NOT IN ('details', 'call')",
            params![&g.0[..], seq],
            |r| r.get::<_, i64>(0),
        )?,
        _ => 0,
    };
    let mut lines = lines_from(conn, g, from)?.into_iter().peekable();
    let mut out = Vec::with_capacity(messages.len());
    for (seq, m) in messages {
        // Lines written before this message was stored come first
        while let Some((after, _)) = lines.peek() {
            if *after >= seq {
                break;
            }
            if let Some((_, l)) = lines.next() {
                out.push(Line::Event(l));
            }
        }
        out.push(Line::Message(m));
    }
    out.extend(lines.map(|(_, l)| Line::Event(l)));
    Ok(out)
}

#[cfg(test)]
#[path = "groups_events_tests.rs"]
mod tests;
