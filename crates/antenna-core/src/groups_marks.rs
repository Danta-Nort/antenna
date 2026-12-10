// SPDX-License-Identifier: AGPL-3.0-only
//! Per-member delivery marks of this node's own group messages (CONTROL §40, D-191; experimental). Nothing new on
//! the wire: the marks are read from what the group delivery of D-177 and the signed envelopes already carry.
//!
//! When this node sends a text or a file to a group, it records one mark per member it sent the message to: the link
//! the frame went over, its number in that link's outbox, and whether it went to the sequencer to pass on (the star of
//! D-156: a member this node has no link with gets the frame through the sequencer). A member then counts as having
//! the message on either of two pieces of evidence:
//!
//! - **The member's own node acknowledged the frame** on this node's link with it (`acked_ms`): the `ack` of an item
//!   from the contact, which covers every item of this node's numbering up to it, or a direct answer to the item. An
//!   acknowledgement covers only the link it came over and only up to what this node ever sent there (PROTOCOL §28.7),
//!   so a contact who is not the member, or not in the group, can mark nothing of it.
//! - **The member wrote a message that names it as a parent** (`seen_ms`): the parents of a group envelope are the
//!   heads its author's node had (PROTOCOL §28.4), and the envelope is signed by the author's group key and
//!   authenticated by MLS before it is stored, so this is the member's own signed word.
//!
//! - **The member read it** (`read_ms`, D-198): the member's signed `read` message names it (PROTOCOL §28.10). Reading
//!   implies having, so a read member counts as delivered too. Only this node's own message to that member is marked:
//!   a `read` naming anything else marks nothing.
//!
//! For a member reached through the sequencer, the sequencer's acknowledgement says only that the sequencer has the
//! frame and passes it on (`with_admin`): its member's acknowledgement goes to the sequencer, not here. Only a later
//! message of that member names it as delivered. Counting is over the members of the group as it is now: a member
//! removed since never counts, and one added since never got the message (new members get no older history, GROUPS.md
//! §5), so is not counted either.

use antenna_proto::control::code;
use antenna_proto::envelope::{LinkId, MessageId};
use antenna_proto::group::{GroupId, MemberId};
use rusqlite::{Connection, OptionalExtension, params};

use super::{Out, load_group, member_links, members, outbox};
use crate::error::{Error, Result};
use crate::store::Db;

/// Where one member stands with one of this node's messages.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum State {
    /// The member read it (its signed `read` message, D-198).
    Read,
    /// The member's node has it: its acknowledgement, or its own message that names it.
    Delivered,
    /// The sequencer has it and passes it on to the member; the member's node has not said it has it.
    WithAdmin,
    /// On its way: in this node's outbox for the link, or in the contact's mailbox.
    Sending,
}

impl State {
    /// The control protocol's word for it.
    pub fn as_str(self) -> &'static str {
        match self {
            State::Read => "read",
            State::Delivered => "delivered",
            State::WithAdmin => "with_admin",
            State::Sending => "sending",
        }
    }
}

/// One member's mark.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Mark {
    /// The member.
    pub member: MemberId,
    /// Where it stands.
    pub state: State,
    /// When this node learned it was delivered (its own clock, ms).
    pub at: Option<u64>,
    /// When this node learned the member read it (its own clock, ms).
    pub read_at: Option<u64>,
}

/// A member the message went to: over `link` as item `seq`, `relayed` when that link is the sequencer's and the
/// sequencer passes it on.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Recipient {
    /// The member.
    pub member: MemberId,
    /// The link the frame went over.
    pub link: LinkId,
    /// Its number in that link's outbox.
    pub seq: u64,
    /// The frame went to the sequencer to pass on.
    pub relayed: bool,
}

/// Woken when a mark moves, so the node tells the window (the `group` event `delivery`). Process-wide: each node
/// woken looks only at its own database's `changed` flags, so a node that was not concerned finds nothing.
pub static MOVED: tokio::sync::Notify = tokio::sync::Notify::const_new();

fn moved(n: usize) {
    if n > 0 {
        MOVED.notify_waiters();
    }
}

fn i(v: u64) -> i64 {
    i64::try_from(v).unwrap_or(i64::MAX)
}

fn now() -> i64 {
    i(crate::now_ms())
}

/// Records the members message `id` went to (in the transaction that sent it).
pub fn record(conn: &Connection, g: &GroupId, id: &MessageId, to: &[Recipient]) -> Result<()> {
    for r in to {
        conn.execute(
            "INSERT OR IGNORE INTO group_marks(group_id, msg_id, member_id, link_id, seq, relayed)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
            params![
                &g.0[..],
                &id.0[..],
                &r.member.0[..],
                &r.link.0[..],
                i(r.seq),
                r.relayed
            ],
        )?;
    }
    Ok(())
}

/// Writes the frames of one of this node's messages to their links' outboxes (as `groups::persist`) and records which
/// member each one is for: the members bound to the frame's link, and the ones it names in `relay_to` for the
/// sequencer to pass on. In the caller's transaction, the one that sent the message.
pub(super) fn persist(
    conn: &Connection,
    g: &GroupId,
    id: &MessageId,
    me: &MemberId,
    outs: &[Out],
) -> Result<()> {
    let links = member_links(conn, g)?;
    let mut to = Vec::new();
    for o in outs {
        let Out::Frame { link, frame } = o else {
            continue;
        };
        let seq = outbox::enqueue(conn, link, frame, None)?;
        for (m, l) in &links {
            if l.as_ref() == Some(link) && m != me && !frame.relay_to.contains(m) {
                to.push(Recipient {
                    member: *m,
                    link: *link,
                    seq,
                    relayed: false,
                });
            }
        }
        to.extend(frame.relay_to.iter().map(|m| Recipient {
            member: *m,
            link: *link,
            seq,
            relayed: true,
        }));
    }
    record(conn, g, id, &to)
}

/// The contact over `link` acknowledged this node's items up to `through` (already bounded by what was sent there).
pub fn acked(conn: &Connection, link: &LinkId, through: u64) -> Result<()> {
    if through == 0 {
        return Ok(());
    }
    moved(conn.execute(
        "UPDATE group_marks SET acked_ms = ?3, changed = 1
         WHERE link_id = ?1 AND seq <= ?2 AND acked_ms IS NULL",
        params![&link.0[..], i(through), now()],
    )?);
    Ok(())
}

/// The contact over `link` answered item `seq` directly.
pub fn answered(conn: &Connection, link: &LinkId, seq: u64) -> Result<()> {
    moved(conn.execute(
        "UPDATE group_marks SET acked_ms = ?3, changed = 1
         WHERE link_id = ?1 AND seq = ?2 AND acked_ms IS NULL",
        params![&link.0[..], i(seq), now()],
    )?);
    Ok(())
}

/// A message of `author` was stored (signed and authenticated): every one of this node's messages it names as a parent
/// is with that member.
pub fn parents(
    conn: &Connection,
    g: &GroupId,
    author: &MemberId,
    parents: &[MessageId],
) -> Result<()> {
    for p in parents {
        moved(conn.execute(
            "UPDATE group_marks SET seen_ms = ?4, changed = 1
             WHERE group_id = ?1 AND msg_id = ?2 AND member_id = ?3 AND seen_ms IS NULL",
            params![&g.0[..], &p.0[..], &author.0[..], now()],
        )?);
    }
    Ok(())
}

/// A member's read mark arrived (its signed `read` message, PROTOCOL §28.10): this node's messages among `ids` that went
/// to that member are read by it, and so delivered. Anything else named marks nothing.
pub fn read(conn: &Connection, g: &GroupId, reader: &MemberId, ids: &[MessageId]) -> Result<()> {
    // Switched off (D-200): members' reads are not taken; the signed message stays in the group's history
    if !crate::profile::receipts_on(conn) {
        return Ok(());
    }
    for id in ids {
        moved(conn.execute(
            "UPDATE group_marks SET read_ms = ?4, seen_ms = coalesce(seen_ms, ?4), changed = 1
             WHERE group_id = ?1 AND msg_id = ?2 AND member_id = ?3 AND read_ms IS NULL",
            params![&g.0[..], &id.0[..], &reader.0[..], now()],
        )?);
    }
    Ok(())
}

type RawMark = (Vec<u8>, bool, Option<i64>, Option<i64>, Option<i64>);

fn state_of(relayed: bool, acked: Option<i64>, seen: Option<i64>) -> (State, Option<u64>) {
    let at = |v: Option<i64>| v.and_then(|v| u64::try_from(v).ok());
    match (seen, acked) {
        (Some(s), Some(a)) if !relayed => (State::Delivered, at(Some(s.min(a)))),
        (Some(s), _) => (State::Delivered, at(Some(s))),
        (None, Some(a)) if !relayed => (State::Delivered, at(Some(a))),
        (None, Some(_)) => (State::WithAdmin, None),
        (None, None) => (State::Sending, None),
    }
}

/// The marks of message `id` for the members in `current` (the group as it is now), in `current`'s order. A member
/// the message never went to (added since, or this node itself) has none.
pub fn status(
    conn: &Connection,
    g: &GroupId,
    id: &MessageId,
    current: &[MemberId],
) -> Result<Vec<Mark>> {
    let mut st = conn.prepare(
        "SELECT member_id, relayed, acked_ms, seen_ms, read_ms FROM group_marks WHERE group_id = ?1 AND msg_id = ?2",
    )?;
    let rows: Vec<RawMark> = st
        .query_map(params![&g.0[..], &id.0[..]], |r| {
            Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?))
        })?
        .collect::<rusqlite::Result<_>>()?;
    // Switched off (D-200): no read mark is shown, also one taken before
    let receipts = crate::profile::receipts_on(conn);
    let mut out = Vec::new();
    for m in current {
        if let Some((_, relayed, acked, seen, read)) =
            rows.iter().find(|(id, ..)| id[..] == m.0[..])
        {
            let (state, at) = state_of(*relayed, *acked, *seen);
            let read_at = read
                .filter(|_| receipts)
                .and_then(|v| u64::try_from(v).ok());
            out.push(Mark {
                member: *m,
                state: if read_at.is_some() {
                    State::Read
                } else {
                    state
                },
                at,
                read_at,
            });
        }
    }
    Ok(out)
}

/// How many of the marks are delivered (read ones included), and how many there are.
pub fn count(marks: &[Mark]) -> (u32, u32) {
    let n = |v: usize| u32::try_from(v).unwrap_or(u32::MAX);
    (
        n(marks
            .iter()
            .filter(|m| matches!(m.state, State::Delivered | State::Read))
            .count()),
        n(marks.len()),
    )
}

/// How many of the marks are read.
pub fn read_count(marks: &[Mark]) -> u32 {
    u32::try_from(marks.iter().filter(|m| m.state == State::Read).count()).unwrap_or(u32::MAX)
}

/// The messages whose marks moved since the last call; their flags are cleared.
pub fn take_changed(conn: &Connection) -> Result<Vec<(GroupId, MessageId)>> {
    let mut st =
        conn.prepare("SELECT DISTINCT group_id, msg_id FROM group_marks WHERE changed = 1")?;
    let rows: Vec<(Vec<u8>, Vec<u8>)> = st
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
        .collect::<rusqlite::Result<_>>()?;
    conn.execute("UPDATE group_marks SET changed = 0 WHERE changed = 1", [])?;
    rows.into_iter()
        .map(|(g, m)| {
            let bad = |_| Error::internal("db: group mark id is not 32 bytes");
            Ok((
                GroupId(g.try_into().map_err(bad)?),
                MessageId(m.try_into().map_err(bad)?),
            ))
        })
        .collect()
}

/// This node's member ID in the group and the other members of the group as it is now.
fn current(conn: &Connection, g: &GroupId) -> Result<(MemberId, Vec<MemberId>)> {
    let (_, group) = load_group(conn, g)?;
    let me = MemberId(group.member_id());
    Ok((
        me,
        members(&group).into_iter().filter(|m| *m != me).collect(),
    ))
}

/// The marks of one of this node's texts or files, over the members of the group as it is now. `None`: the message
/// is not this node's, or not a text or a file of the group.
pub fn of_message(db: &Db, g: &GroupId, id: &MessageId) -> Result<Option<Vec<Mark>>> {
    let conn = db.conn();
    let (me, now) = current(conn, g)?;
    let author: Option<Vec<u8>> = conn
        .query_row(
            "SELECT author FROM group_messages WHERE group_id = ?1 AND id = ?2 AND kind IN ('text', 'file')",
            params![&g.0[..], &id.0[..]],
            |r| r.get(0),
        )
        .optional()?;
    if author.as_deref() != Some(&me.0[..]) {
        return Ok(None);
    }
    status(conn, g, id, &now).map(Some)
}

/// [`count`] and [`read_count`] of each of `ids` that has marks (this node's texts and files sent to at least one
/// member who is still in the group), reading the group's state once.
pub fn counts(db: &Db, g: &GroupId, ids: &[MessageId]) -> Result<Vec<(MessageId, Counts)>> {
    let conn = db.conn();
    let (_, now) = current(conn, g)?;
    let mut out = Vec::new();
    for id in ids {
        let m = status(conn, g, id, &now)?;
        if !m.is_empty() {
            out.push((*id, Counts::of(&m)));
        }
    }
    Ok(out)
}

/// A message's counts: delivered (read included), read, and members it went to.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Counts {
    /// Delivered, read ones included.
    pub delivered: u32,
    /// Read.
    pub read: u32,
    /// Members it went to who are still in the group.
    pub recipients: u32,
}

impl Counts {
    /// The counts of these marks.
    pub fn of(marks: &[Mark]) -> Self {
        let (delivered, recipients) = count(marks);
        Counts {
            delivered,
            read: read_count(marks),
            recipients,
        }
    }
}

/// One of this node's texts or files in the group: by its ID or a unique prefix of at least 8 hex characters, or the
/// latest one when `prefix` is `None`.
pub fn own_message(db: &Db, g: &GroupId, prefix: Option<&str>) -> Result<MessageId> {
    let conn = db.conn();
    let (me, _) = current(conn, g)?;
    let mut st = conn.prepare(
        "SELECT id FROM group_messages WHERE group_id = ?1 AND author = ?2 AND kind IN ('text', 'file')
         ORDER BY lamport DESC, seq DESC",
    )?;
    let ids: Vec<Vec<u8>> = st
        .query_map(params![&g.0[..], &me.0[..]], |r| r.get(0))?
        .collect::<rusqlite::Result<_>>()?;
    let hex = |b: &[u8]| data_encoding::HEXLOWER.encode(b);
    let found: Vec<&Vec<u8>> = match prefix {
        None => ids.iter().take(1).collect(),
        Some(p) => {
            let p = p.trim().to_ascii_lowercase();
            if p.len() < 8 || !p.bytes().all(|c| c.is_ascii_hexdigit()) {
                return Err(Error::new(
                    code::BAD_REQUEST,
                    "a message is named by its ID (hex, at least 8 characters)",
                ));
            }
            ids.iter().filter(|id| hex(id).starts_with(&p)).collect()
        }
    };
    match found.as_slice() {
        [one] => {
            Ok(MessageId(one.as_slice().try_into().map_err(|_| {
                Error::internal("db: message id is not 32 bytes")
            })?))
        }
        [] => Err(Error::new(
            code::NOT_FOUND,
            "no such message of yours in this group",
        )),
        _ => Err(Error::new(
            code::BAD_REQUEST,
            "more than one of your messages starts with that: give more characters",
        )),
    }
}
