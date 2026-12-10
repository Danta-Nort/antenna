// SPDX-License-Identifier: AGPL-3.0-only
//! The group clock (PROTOCOL §28.4): the `lamport` a member stores and orders a group message by is the one it computes
//! from the parents it has ([`antenna_proto::group::receive_clock`]), not the author's word alone, so one member's
//! message cannot push the clock out of everyone's reach. Its own next message takes 1 + the newest stored clock
//! ([`antenna_proto::group::send_clock`]). Changes to the same thing (a member's role, the group's details) are
//! ordered by that clock, then the sequencer's first, then the larger message ID ([`Order`]), the same at every member
//! that has the same messages.
//!
//! Stores of older builds kept the author's `lamport` as it came; [`repair`] recomputes them once, so a group whose
//! clock one member pushed to the bound writes again after the update.

use std::collections::HashMap;

use antenna_proto::envelope::MessageId;
use antenna_proto::group::{
    GroupBody, GroupEnvelope, GroupEnvelopeCore, GroupId, MemberId, MemberRole, ParentClocks,
    receive_clock,
};
use rusqlite::{Connection, OptionalExtension, params};

use crate::error::{Error, Result};

/// The `meta` key that says the stored clocks were recomputed ([`repair`]).
const REPAIRED: &str = "group_clock_bound";

fn clock_of(l: i64) -> Result<u64> {
    u64::try_from(l).map_err(|_| Error::internal("db: group clock"))
}

/// The largest clock of any message of the group this node has, 0 for none.
fn top(conn: &Connection, g: &GroupId) -> Result<u64> {
    let top: Option<i64> = conn.query_row(
        "SELECT max(lamport) FROM group_messages WHERE group_id = ?1",
        params![&g.0[..]],
        |r| r.get(0),
    )?;
    top.map_or(Ok(0), clock_of)
}

/// What this node has of `parents`: `stored` gives a parent's stored clock, `top` the largest clock of the group here
/// (asked only when a parent is missing).
fn parent_clocks(
    parents: &[MessageId],
    mut stored: impl FnMut(&MessageId) -> Result<Option<u64>>,
    top: impl FnOnce() -> Result<u64>,
) -> Result<ParentClocks> {
    let mut known = 0;
    let mut missing = false;
    for p in parents {
        match stored(p)? {
            Some(c) => known = known.max(c),
            None => missing = true,
        }
    }
    Ok(if missing {
        ParentClocks::Missing { known, top: top()? }
    } else {
        ParentClocks::All(known)
    })
}

/// The clock this node orders a received message by (before it is stored).
pub(super) fn received(conn: &Connection, g: &GroupId, core: &GroupEnvelopeCore) -> Result<u64> {
    let parents = parent_clocks(
        &core.parents,
        |p| {
            conn.query_row(
                "SELECT lamport FROM group_messages WHERE group_id = ?1 AND id = ?2",
                params![&g.0[..], &p.0[..]],
                |r| r.get::<_, i64>(0),
            )
            .optional()?
            .map(clock_of)
            .transpose()
        },
        || top(conn, g),
    )?;
    let clock = receive_clock(core.lamport, parents);
    if clock < core.lamport {
        // Contact data stays out of the log: only the numbers
        tracing::warn!(
            claimed = core.lamport,
            clock,
            "group message: clock past its parents, ordered by the bounded clock"
        );
    }
    Ok(clock)
}

/// The place of a change among the changes to the same thing (a member's role, the group's details): the bounded clock,
/// then the sequencer's change before another admin's, then the larger message ID. Two changes written at once on the
/// same parents get the same clock; the rest decides it the same way at every member.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub(super) struct Order {
    clock: u64,
    by_sequencer: bool,
    id: [u8; 32],
}

impl Order {
    /// The order of the message `id` by `author` with the clock this node stored for it.
    pub(super) fn of(
        clock: u64,
        author: &MemberId,
        sequencer: Option<&MemberId>,
        id: &MessageId,
    ) -> Order {
        Order {
            clock,
            by_sequencer: sequencer == Some(author),
            id: id.0,
        }
    }

    /// The bounded clock, as stored.
    pub(super) fn clock(&self) -> i64 {
        i64::try_from(self.clock).unwrap_or(i64::MAX)
    }
}

/// What a role or details message changes.
#[derive(Debug, Clone, Copy)]
pub(super) enum Target<'a> {
    /// The role of this member (`admin` or `member`; a removal is not a role that holds).
    Role(&'a MemberId),
    /// The group's name and photo.
    Details,
}

impl Target<'_> {
    /// What `body` changes, if it is such a change.
    pub(super) fn of(body: &GroupBody) -> Option<Target<'_>> {
        match body {
            GroupBody::Role(r) if r.role != MemberRole::Removed => Some(Target::Role(&r.member)),
            GroupBody::Details(_) => Some(Target::Details),
            _ => None,
        }
    }

    fn about(&self, body: &GroupBody) -> bool {
        match (self, body) {
            (Target::Role(m), GroupBody::Role(r)) => {
                r.member == **m && r.role != MemberRole::Removed
            }
            (Target::Details, GroupBody::Details(_)) => true,
            _ => false,
        }
    }
}

/// The change that holds now for `target`, other than `except` (a message being applied): among the stored messages
/// about it with the clock the role or details row keeps, the greatest, with its parents. A row of an older build whose
/// message is not found counts as the smallest change of its clock, with no message. `None` before any change.
fn holding(
    conn: &Connection,
    g: &GroupId,
    target: Target<'_>,
    except: Option<&MessageId>,
    sequencer: Option<&MemberId>,
) -> Result<Option<Holding>> {
    let (kind, clock): (&str, Option<i64>) = match target {
        Target::Role(m) => (
            "role",
            conn.query_row(
                "SELECT lamport FROM group_admins WHERE group_id = ?1 AND member_id = ?2",
                params![&g.0[..], &m.0[..]],
                |r| r.get(0),
            )
            .optional()?,
        ),
        Target::Details => (
            "details",
            Some(conn.query_row(
                "SELECT details_lamport FROM groups WHERE group_id = ?1",
                params![&g.0[..]],
                |r| r.get(0),
            )?)
            .filter(|l| *l > 0),
        ),
    };
    let Some(clock) = clock else {
        return Ok(None);
    };
    let mut st = conn.prepare(
        "SELECT envelope FROM group_messages WHERE group_id = ?1 AND kind = ?2 AND lamport = ?3",
    )?;
    let rows: Vec<Vec<u8>> = st
        .query_map(params![&g.0[..], kind, clock], |r| r.get(0))?
        .collect::<rusqlite::Result<_>>()?;
    let clock = clock_of(clock)?;
    let mut best = Holding {
        order: Order {
            clock,
            by_sequencer: false,
            id: [0; 32],
        },
        id: None,
        parents: Vec::new(),
    };
    for env in rows {
        let Ok((id, core)) = decode(&env) else {
            continue;
        };
        if Some(&id) != except && target.about(&core.body) {
            let order = Order::of(clock, &core.author, sequencer, &id);
            if order > best.order {
                best = Holding {
                    order,
                    id: Some(id),
                    parents: core.parents,
                };
            }
        }
    }
    Ok(Some(best))
}

/// The change that holds for a target ([`holding`]).
struct Holding {
    order: Order,
    id: Option<MessageId>,
    parents: Vec<MessageId>,
}

/// The stored change a new message with `body` replaces, to name among its parents: every member that has that change
/// then orders the new one after it by the clock alone, even where clocks differ between members (§28.4).
pub(super) fn replaces(
    conn: &Connection,
    g: &GroupId,
    body: &GroupBody,
    sequencer: Option<&MemberId>,
) -> Result<Option<MessageId>> {
    let Some(target) = Target::of(body) else {
        return Ok(None);
    };
    Ok(holding(conn, g, target, None, sequencer)?.and_then(|h| h.id))
}

/// A role or details message being applied: its ID, its parents, its [`Order`], and the group's sequencer.
pub(super) struct Change<'a> {
    /// The message.
    pub(super) id: &'a MessageId,
    /// The messages it names as its parents.
    pub(super) parents: &'a [MessageId],
    /// Its place among the changes to the same thing.
    pub(super) order: Order,
    /// The group's sequencer when the message is applied.
    pub(super) sequencer: Option<&'a MemberId>,
}

impl<'a> Change<'a> {
    /// The message `id` by `author` with `parents`, stored with the clock `clock`.
    pub(super) fn new(
        clock: u64,
        author: &MemberId,
        sequencer: Option<&'a MemberId>,
        id: &'a MessageId,
        parents: &'a [MessageId],
    ) -> Change<'a> {
        Change {
            id,
            parents,
            order: Order::of(clock, author, sequencer, id),
            sequencer,
        }
    }

    /// True when this change comes after the one that holds now for `target` (or none holds yet). A change that names
    /// the holding one among its parents replaces it, and one the holding change names never does, whatever the clocks
    /// say: at the clock's bound (§28.4) a chain of changes gets equal clocks, and the tie must not undo the newer.
    pub(super) fn wins(&self, conn: &Connection, g: &GroupId, target: Target<'_>) -> Result<bool> {
        Ok(
            holding(conn, g, target, Some(self.id), self.sequencer)?.is_none_or(|h| {
                if h.id.is_some_and(|id| self.parents.contains(&id)) {
                    true
                } else if h.parents.contains(self.id) {
                    false
                } else {
                    self.order > h.order
                }
            }),
        )
    }
}

fn decode(env: &[u8]) -> Result<(MessageId, GroupEnvelopeCore)> {
    let env: GroupEnvelope = antenna_proto::from_cbor(env)?;
    let core = antenna_proto::from_cbor(&env.core)?;
    Ok((env.id, core))
}

/// Recomputes every stored group clock once, in arrival order and by the rule a message gets on arrival now, and keeps
/// the clocks of the roles and details at most the newest message's. Stores of older builds kept the author's
/// `lamport` as it came: a group one member pushed to the bound could not write any more. For honest messages the
/// recomputed clock is the one they carry, so nothing else changes.
pub(crate) fn repair(conn: &Connection) -> Result<()> {
    let done = conn
        .query_row(
            "SELECT 1 FROM meta WHERE key = ?1",
            params![REPAIRED],
            |_| Ok(()),
        )
        .optional()?
        .is_some();
    if done {
        return Ok(());
    }
    let tx = conn.unchecked_transaction()?;
    let groups: Vec<Vec<u8>> = tx
        .prepare("SELECT DISTINCT group_id FROM group_messages")?
        .query_map([], |r| r.get(0))?
        .collect::<rusqlite::Result<_>>()?;
    for g in groups {
        repair_group(&tx, &g)?;
    }
    tx.execute(
        "INSERT INTO meta(key, value) VALUES (?1, 1)",
        params![REPAIRED],
    )?;
    tx.commit()?;
    Ok(())
}

/// A stored group message, for [`repair`].
struct Stored {
    seq: i64,
    id: Vec<u8>,
    clock: i64,
    read: bool,
    envelope: Vec<u8>,
}

fn repair_group(conn: &Connection, g: &[u8]) -> Result<()> {
    let rows: Vec<Stored> = conn
        .prepare(
            "SELECT seq, id, lamport, kind, envelope FROM group_messages WHERE group_id = ?1 ORDER BY seq ASC",
        )?
        .query_map(params![g], |r| {
            Ok(Stored {
                seq: r.get(0)?,
                id: r.get(1)?,
                clock: r.get(2)?,
                read: r.get::<_, String>(3)? == "read",
                envelope: r.get(4)?,
            })
        })?
        .collect::<rusqlite::Result<_>>()?;
    let mut clocks: HashMap<Vec<u8>, u64> = HashMap::new();
    let (mut top, mut top_shown) = (0u64, 0u64);
    for row in rows {
        let stored = clock_of(row.clock)?;
        let clock = match decode(&row.envelope) {
            Ok((_, core)) => {
                let parents = parent_clocks(
                    &core.parents,
                    |p| Ok(clocks.get(&p.0[..]).copied()),
                    || Ok(top),
                )?;
                receive_clock(core.lamport, parents)
            }
            // Not readable: ordered as a message whose parents are all missing
            Err(_) => receive_clock(stored, ParentClocks::Missing { known: 0, top }),
        };
        if clock != stored {
            conn.execute(
                "UPDATE group_messages SET lamport = ?2 WHERE seq = ?1",
                params![row.seq, i64::try_from(clock).unwrap_or(i64::MAX)],
            )?;
        }
        clocks.insert(row.id, clock);
        top = top.max(clock);
        if !row.read {
            top_shown = top_shown.max(clock);
        }
    }
    // A role or details row an older build took at the author's clock: the next change (1 + the newest clock that is
    // not a read mark, as a message is written) must be able to pass it
    let cap = i64::try_from(top_shown).unwrap_or(i64::MAX);
    conn.execute(
        "UPDATE group_admins SET lamport = ?2 WHERE group_id = ?1 AND lamport > ?2",
        params![g, cap],
    )?;
    conn.execute(
        "UPDATE groups SET details_lamport = ?2 WHERE group_id = ?1 AND details_lamport > ?2",
        params![g, cap],
    )?;
    Ok(())
}
