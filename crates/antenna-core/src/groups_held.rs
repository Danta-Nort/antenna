// SPDX-License-Identifier: AGPL-3.0-only
//! Group frames that came before what they depend on (PROTOCOL §28.3): a commit that names a member's proposal which
//! went over another link and has not arrived yet, or a frame of an epoch this node has not reached. MLS refuses both
//! and changes nothing; this keeps them and offers them again, in arrival order, each time the group changes, so a
//! member never has to ask for a frame again because two links delivered out of order.
//!
//! Bounded, since nothing kept can be checked before it applies: at most [`MAX_HELD_PER_LINK`] frames from one link and
//! [`MAX_HELD`] per group (a member cannot fill the disk, nor take the room other members' frames need), of an epoch at
//! most [`MAX_HELD_AHEAD`] past this node's, each one a frame whose sender was a member with a link when it came, kept
//! at most [`MAX_HELD_AGE_MS`]. Past a bound the frame is refused `too_large`, which is temporary: an item of the
//! contact's numbering waits and comes again (D-177). A frame that fails for any other reason when offered again is
//! dropped. The sequencer keeps nothing: it is at the group's newest epoch, so a frame it cannot apply yet is no
//! member's (see `frame_in`).

use antenna_groups::Group;
use antenna_proto::control::code;
use antenna_proto::envelope::LinkId;
use antenna_proto::group::GroupId;
use rusqlite::{Connection, params};

use super::{Arrived, apply, member_links};
use crate::error::{Error, Result};

/// The most frames kept per group.
pub(crate) const MAX_HELD: i64 = 64;

/// The most frames kept from one link of a group: one member's frames never take all the room.
pub(crate) const MAX_HELD_PER_LINK: i64 = 16;

/// How many epochs past this node's a kept frame may claim. A member that missed more commits gets the later frames
/// again once it caught up (their items wait); a frame claiming an epoch within reach is dropped when that epoch comes
/// and it does not apply.
pub(crate) const MAX_HELD_AHEAD: u64 = 8;

/// How long a frame is kept. A member asks the sequencer for the missing commits (`want`) as soon as it keeps a frame,
/// so an honest frame waits far less than a week.
pub(crate) const MAX_HELD_AGE_MS: i64 = 7 * 24 * 60 * 60 * 1000;

/// Keeps a frame from the link `from` for later; the same bytes twice are kept once. `epoch` is this node's epoch of
/// the group (`None` while joining, before the Welcome).
pub(super) fn keep(
    conn: &Connection,
    g: &GroupId,
    from: &LinkId,
    frame: &[u8],
    epoch: Option<u64>,
) -> Result<()> {
    expire(conn, g)?;
    let (count, of_link, same): (i64, i64, i64) = conn.query_row(
        "SELECT count(*), coalesce(sum(from_link = ?2), 0), coalesce(sum(frame = ?3), 0)
         FROM group_pending WHERE group_id = ?1",
        params![&g.0[..], &from.0[..], frame],
        |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
    )?;
    if same > 0 {
        return Ok(());
    }
    if let Some(epoch) = epoch {
        let claimed = Group::claimed_epoch(frame).map_err(super::engine)?;
        if claimed > epoch.saturating_add(MAX_HELD_AHEAD) {
            return Err(Error::new(
                code::TOO_LARGE,
                "a group frame of an epoch too far past this node's",
            ));
        }
    }
    if of_link >= MAX_HELD_PER_LINK || count >= MAX_HELD {
        return Err(Error::new(
            code::TOO_LARGE,
            "too many group frames are waiting for an earlier one",
        ));
    }
    conn.execute(
        "INSERT INTO group_pending(group_id, from_link, frame, created_ms) VALUES (?1, ?2, ?3, ?4)",
        params![&g.0[..], &from.0[..], frame, crate::now_ms() as i64],
    )?;
    Ok(())
}

/// Drops the group's frames kept longer than [`MAX_HELD_AGE_MS`].
fn expire(conn: &Connection, g: &GroupId) -> Result<()> {
    let n = conn.execute(
        "DELETE FROM group_pending WHERE group_id = ?1 AND created_ms < ?2",
        params![
            &g.0[..],
            (crate::now_ms() as i64).saturating_sub(MAX_HELD_AGE_MS)
        ],
    )?;
    if n > 0 {
        tracing::debug!("group: {n} held frames expired");
    }
    Ok(())
}

/// Offers the kept frames again after the group changed, until a pass applies none of them.
pub(super) fn replay(
    conn: &Connection,
    g: &GroupId,
    group: &mut Group,
    arrived: &mut Vec<Arrived>,
) -> Result<()> {
    expire(conn, g)?;
    loop {
        let held: Vec<(i64, Vec<u8>, Vec<u8>)> = {
            let mut st = conn.prepare(
                "SELECT seq, from_link, frame FROM group_pending WHERE group_id = ?1 ORDER BY seq",
            )?;
            st.query_map(params![&g.0[..]], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
                .collect::<rusqlite::Result<_>>()?
        };
        // A frame kept while joining was taken before membership could be checked: only a member's link counts
        let links = member_links(conn, g)?;
        let mut progress = false;
        for (seq, from, frame) in held {
            if !group.is_active() {
                break;
            }
            let member = links
                .iter()
                .any(|(_, l)| l.as_ref().is_some_and(|l| l.0[..] == from[..]));
            let outcome = if member {
                apply(conn, g, group, &frame)
            } else {
                Err(Error::new(
                    code::FORBIDDEN,
                    "group frame from a contact who is not a member",
                ))
            };
            if matches!(outcome, Ok(None)) {
                continue;
            }
            conn.execute("DELETE FROM group_pending WHERE seq = ?1", params![seq])?;
            match outcome {
                Ok(Some(a)) => {
                    arrived.extend(a);
                    progress = true;
                }
                Err(e) => tracing::debug!("group: a held frame is dropped: {}", e.code),
                Ok(None) => {}
            }
        }
        if !progress || !group.is_active() {
            return Ok(());
        }
    }
}

/// How many frames of the group are waiting.
pub(crate) fn count(conn: &Connection, g: &GroupId) -> Result<i64> {
    Ok(conn.query_row(
        "SELECT count(*) FROM group_pending WHERE group_id = ?1",
        params![&g.0[..]],
        |r| r.get(0),
    )?)
}
