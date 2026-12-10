// SPDX-License-Identifier: AGPL-3.0-only
//! Group delivery through the members' links and their mailboxes (PROTOCOL §28.7, D-177; GROUPS.md §2.4 and stage
//! G2; experimental). No I/O here: the node carries the items.
//!
//! **The outbox.** Every frame a group operation sends to a member's link is written here in the same transaction as
//! the MLS state that made it, under the next number of that link (`group_links.out_next`), and stays until the
//! contact acknowledges it: a direct `ok`/`duplicate`, or an `ack` the contact sends later with an item of its own. A
//! frame kept 30 days is dropped (the mailbox never keeps a blob longer either, D-160); the receiver then learns from
//! `from` that it will never come. A restart loses nothing: the frames are in the database, not in a task's memory.
//!
//! **The inbox.** An item from a contact is stored before anything is answered or acknowledged (`group_in`, in the
//! transaction that also moved the link's ratchet when it came from the mailbox), and processed strictly in the
//! contact's numbering: item n+1 waits for item n, whichever path brought each. So the same frame through the mailbox
//! and directly is processed once, and a commit never overtakes the frames before it on that link. An item that must
//! wait for its own group (its held frames are at their bound) holds up only that group's later items: the other
//! groups' items on the link go on and are kept as numbers until the ones before them are done, so the `ack` still
//! counts only items processed in order (D-167 as amended 2026-12-07). Bounded per link ([`MAX_IN`]); a full buffer is
//! a temporary refusal, the item stays with the sender.
//!
//! **The sequencer's commits** are kept 30 days by the epoch each one opens, to resend to a member that asks
//! (`want`), the "resend on request" of GROUPS.md §2.4; with them the members' proposals each commit names, resent
//! before it. A link's `want` for a group is answered at most once per [`WANT_ANSWER_MS`], and a frame still waiting in
//! that link's outbox is not queued again.

use antenna_proto::control::code;
use antenna_proto::envelope::LinkId;
use antenna_proto::group::{GroupFrame, GroupId, GroupItem};
use rusqlite::{Connection, OptionalExtension, params};

use crate::error::{Error, Result};

/// How long an unacknowledged frame and a kept commit live: the mailbox's own ceiling (D-160).
pub const KEEP_MS: u64 = 30 * 24 * 3600 * 1000;
/// The most items of one link stored and not yet processed.
pub const MAX_IN: i64 = 512;
/// The most commits the sequencer keeps per group.
pub const MAX_COMMITS: i64 = 256;
/// The most members' proposals the sequencer keeps per group and epoch.
pub const MAX_PROPOSALS: i64 = 64;
/// The least time between two answers to one member link's `want` for one group: half the asking side's own pause
/// (ten minutes), so an honest member is always answered, and a member that asks with every item is not.
pub const WANT_ANSWER_MS: u64 = 5 * 60 * 1000;

/// An outbox row as stored: number, frame, feature, mailbox epoch.
type RawRow = (i64, Vec<u8>, Option<String>, Option<i64>);

/// One frame in the outbox.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OutRow {
    /// Its number on the link.
    pub seq: u64,
    /// The frame.
    pub frame: GroupFrame,
    /// A feature the contact must list for it to go.
    pub need: Option<String>,
    /// The contact's mailbox epoch that holds a copy.
    pub mbx_epoch: Option<u32>,
}

fn u(v: i64, what: &str) -> Result<u64> {
    u64::try_from(v).map_err(|_| Error::internal(format!("db: {what}")))
}

fn i(v: u64) -> i64 {
    i64::try_from(v).unwrap_or(i64::MAX)
}

/// Writes a frame for `link` under its next number. Returns the number.
pub fn enqueue(
    conn: &Connection,
    link: &LinkId,
    frame: &GroupFrame,
    need: Option<&str>,
) -> Result<u64> {
    conn.execute(
        "INSERT INTO group_links(link_id, out_next) VALUES (?1, 1) ON CONFLICT(link_id) DO NOTHING",
        params![&link.0[..]],
    )?;
    let seq: i64 = conn.query_row(
        "SELECT out_next FROM group_links WHERE link_id = ?1",
        params![&link.0[..]],
        |r| r.get(0),
    )?;
    conn.execute(
        "UPDATE group_links SET out_next = out_next + 1 WHERE link_id = ?1",
        params![&link.0[..]],
    )?;
    conn.execute(
        "INSERT INTO group_out(link_id, seq, group_id, frame, need, created_ms) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
        params![
            &link.0[..],
            seq,
            &frame.group.0[..],
            antenna_proto::to_cbor(frame)?,
            need,
            i(crate::now_ms())
        ],
    )?;
    u(seq, "group out seq")
}

/// The link's frames still waiting, oldest first, at most `limit`.
pub fn pending(conn: &Connection, link: &LinkId, limit: u32) -> Result<Vec<OutRow>> {
    let mut st = conn.prepare(
        "SELECT seq, frame, need, mbx_epoch FROM group_out WHERE link_id = ?1 ORDER BY seq LIMIT ?2",
    )?;
    let rows: Vec<RawRow> = st
        .query_map(params![&link.0[..], limit], |r| {
            Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?))
        })?
        .collect::<rusqlite::Result<_>>()?;
    rows.into_iter()
        .map(|(seq, f, need, e)| {
            Ok(OutRow {
                seq: u(seq, "group out seq")?,
                frame: antenna_proto::from_cbor(&f)?,
                need,
                mbx_epoch: e.and_then(|e| u32::try_from(e).ok()),
            })
        })
        .collect()
}

/// The lowest number the link's outbox still keeps (what `from` tells the contact), or the next one when empty.
pub fn lowest(conn: &Connection, link: &LinkId) -> Result<u64> {
    let r: Option<i64> = conn.query_row(
        "SELECT coalesce((SELECT min(seq) FROM group_out WHERE link_id = ?1),
                         (SELECT out_next FROM group_links WHERE link_id = ?1))",
        params![&link.0[..]],
        |r| r.get(0),
    )?;
    u(r.unwrap_or(1), "group out lowest")
}

/// What becomes of an outbox frame for one contact.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Fate {
    /// It goes.
    Send,
    /// The contact's node lacks the feature the frame needs: it never gets it (D-175: an older member ignores the
    /// group's new details because it never receives them, rather than refusing an unknown body).
    Drop,
    /// The contact's features are not known yet.
    Wait,
}

/// [`Fate`] of a frame that needs `need`, for a contact whose features are `known`, with `has` asking for one.
pub fn fate(need: Option<&str>, known: bool, has: impl Fn(&str) -> bool) -> Fate {
    match need {
        None => Fate::Send,
        Some(_) if !known => Fate::Wait,
        Some(f) if has(f) => Fate::Send,
        Some(_) => Fate::Drop,
    }
}

/// A frame reached the contact (or was refused for good): it leaves the outbox. The contact's direct answer counts as
/// its delivery mark (D-191): an item is stored before it is answered, so `ok`/`duplicate` means its node has it. The
/// caller does not say which answer came: a refusal for good of one of this node's own items (malformed, or a database
/// failure at the contact) counts too, a limit D-191 states.
pub fn sent(conn: &Connection, link: &LinkId, seq: u64) -> Result<()> {
    super::marks::answered(conn, link, seq)?;
    conn.execute(
        "DELETE FROM group_out WHERE link_id = ?1 AND seq = ?2",
        params![&link.0[..], i(seq)],
    )?;
    Ok(())
}

/// The contact acknowledged everything up to `through`. Returns how many frames left the outbox.
pub fn acked(conn: &Connection, link: &LinkId, through: u64) -> Result<usize> {
    if through == 0 {
        return Ok(0);
    }
    super::marks::acked(conn, link, through)?;
    Ok(conn.execute(
        "DELETE FROM group_out WHERE link_id = ?1 AND seq <= ?2",
        params![&link.0[..], i(through)],
    )?)
}

/// A copy of the frame is in the contact's mailbox of `epoch`.
pub fn set_put(conn: &Connection, link: &LinkId, seq: u64, epoch: u32) -> Result<()> {
    conn.execute(
        "UPDATE group_out SET mbx_epoch = ?3 WHERE link_id = ?1 AND seq = ?2",
        params![&link.0[..], i(seq), epoch],
    )?;
    Ok(())
}

/// Drops outbox frames and kept commits older than [`KEEP_MS`]. Returns how many frames were dropped.
pub fn expire(conn: &Connection, now_ms: u64) -> Result<usize> {
    let before = i(now_ms.saturating_sub(KEEP_MS));
    conn.execute(
        "DELETE FROM group_commits WHERE created_ms < ?1",
        params![before],
    )?;
    conn.execute(
        "DELETE FROM group_proposals WHERE created_ms < ?1",
        params![before],
    )?;
    conn.execute(
        "DELETE FROM group_wants WHERE answered_ms < ?1",
        params![before],
    )?;
    Ok(conn.execute(
        "DELETE FROM group_out WHERE created_ms < ?1",
        params![before],
    )?)
}

/// Drops the link's whole outbox (the contact's node cannot take group frames, or the link is gone).
pub fn drop_link(conn: &Connection, link: &LinkId) -> Result<usize> {
    Ok(conn.execute(
        "DELETE FROM group_out WHERE link_id = ?1",
        params![&link.0[..]],
    )?)
}

fn link_ids(conn: &Connection, sql: &str) -> Result<Vec<LinkId>> {
    let mut st = conn.prepare(sql)?;
    let ids: Vec<Vec<u8>> = st
        .query_map([], |r| r.get(0))?
        .collect::<rusqlite::Result<_>>()?;
    ids.into_iter()
        .map(|v| {
            Ok(LinkId(v.try_into().map_err(|_| {
                Error::internal("db: link id is not 32 bytes")
            })?))
        })
        .collect()
}

/// Links with frames in the outbox.
pub fn links_out(conn: &Connection) -> Result<Vec<LinkId>> {
    link_ids(conn, "SELECT DISTINCT link_id FROM group_out")
}

/// Links with stored items not processed yet.
pub fn links_in(conn: &Connection) -> Result<Vec<LinkId>> {
    link_ids(conn, "SELECT DISTINCT link_id FROM group_in")
}

/// How many of the contact's items this node processed in order: the `ack` it gives.
pub fn in_through(conn: &Connection, link: &LinkId) -> Result<u64> {
    let r: Option<i64> = conn
        .query_row(
            "SELECT in_through FROM group_links WHERE link_id = ?1",
            params![&link.0[..]],
            |r| r.get(0),
        )
        .optional()?;
    u(r.unwrap_or(0), "group in_through")
}

/// The acknowledgement this node last gave the contact, and the one it owes now.
pub fn ack_due(conn: &Connection, link: &LinkId) -> Result<(u64, u64)> {
    let r: Option<(i64, i64)> = conn
        .query_row(
            "SELECT ack_told, in_through FROM group_links WHERE link_id = ?1",
            params![&link.0[..]],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?;
    let (told, through) = r.unwrap_or((0, 0));
    Ok((u(told, "ack_told")?, u(through, "in_through")?))
}

/// The contact was told `ack`.
pub fn set_ack_told(conn: &Connection, link: &LinkId, ack: u64) -> Result<()> {
    conn.execute(
        "UPDATE group_links SET ack_told = max(ack_told, ?2) WHERE link_id = ?1",
        params![&link.0[..], i(ack)],
    )?;
    Ok(())
}

/// What became of an incoming item.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Taken {
    /// Stored, to process in order.
    New,
    /// Already processed or stored (it came the other way too), or it carries no frame.
    Duplicate,
    /// The link's buffer is full: not stored, the sender keeps it and tries later.
    Full,
}

/// Takes an item from the contact over `link`: its acknowledgement of this node's outbox, the sender's `from`, and its
/// frame into the inbox. Returns what became of the frame and how many own frames the `ack` released. Runs inside
/// the caller's transaction (for an item from the mailbox, the one that moved the link's ratchet).
pub fn take_in(conn: &Connection, link: &LinkId, item: &GroupItem) -> Result<(Taken, usize)> {
    if !item.valid() {
        return Err(Error::new(code::BAD_REQUEST, "group item out of bounds"));
    }
    // The contact cannot acknowledge more than this node ever sent it
    let next: Option<i64> = conn
        .query_row(
            "SELECT out_next FROM group_links WHERE link_id = ?1",
            params![&link.0[..]],
            |r| r.get(0),
        )
        .optional()?;
    let sent_max = u(next.unwrap_or(1), "out_next")?.saturating_sub(1);
    let released = acked(conn, link, item.ack.min(sent_max))?;
    conn.execute(
        "INSERT INTO group_links(link_id) VALUES (?1) ON CONFLICT(link_id) DO NOTHING",
        params![&link.0[..]],
    )?;
    let through = in_through(conn, link)?;
    // What is below `from` the sender gave up on: stop waiting for it
    if item.from > through.saturating_add(1) {
        let skip_to = item.from - 1;
        conn.execute(
            "UPDATE group_links SET in_through = ?2 WHERE link_id = ?1",
            params![&link.0[..], i(skip_to)],
        )?;
        conn.execute(
            "DELETE FROM group_in WHERE link_id = ?1 AND seq <= ?2",
            params![&link.0[..], i(skip_to)],
        )?;
        tracing::info!(
            "group: link {}: items up to {skip_to} expired at the sender, not waited for",
            &link.to_hex()[..8]
        );
        advance(conn, link)?;
    }
    let Some(frame) = &item.frame else {
        return Ok((Taken::Duplicate, released));
    };
    let through = in_through(conn, link)?;
    let stored = conn
        .query_row(
            "SELECT 1 FROM group_in WHERE link_id = ?1 AND seq = ?2",
            params![&link.0[..], i(item.seq)],
            |_| Ok(()),
        )
        .optional()?
        .is_some();
    if item.seq <= through || stored {
        return Ok((Taken::Duplicate, released));
    }
    let count: i64 = conn.query_row(
        "SELECT count(*) FROM group_in WHERE link_id = ?1",
        params![&link.0[..]],
        |r| r.get(0),
    )?;
    if count >= MAX_IN {
        return Ok((Taken::Full, released));
    }
    conn.execute(
        "INSERT INTO group_in(link_id, seq, frame, created_ms) VALUES (?1, ?2, ?3, ?4)",
        params![
            &link.0[..],
            i(item.seq),
            antenna_proto::to_cbor(frame)?,
            i(crate::now_ms())
        ],
    )?;
    Ok((Taken::New, released))
}

/// The contact's next item to process after `after` in its numbering: stored, not processed yet, with every item before
/// it stored (a missing one may be of any group, so nothing past it goes), and not one that `waits` says must wait.
/// `waits` is how one group's items wait behind its own item that cannot be processed yet while the other groups' items
/// on the link go on (D-167 as amended 2026-12-07); with nothing waiting this is strictly the contact's order.
pub fn next_in(
    conn: &Connection,
    link: &LinkId,
    after: u64,
    waits: impl Fn(&GroupFrame) -> bool,
) -> Result<Option<(u64, GroupFrame)>> {
    let through = in_through(conn, link)?;
    let rows: Vec<(i64, bool)> = {
        let mut st = conn.prepare(
            "SELECT seq, done FROM group_in WHERE link_id = ?1 AND seq > ?2 ORDER BY seq",
        )?;
        st.query_map(params![&link.0[..], i(through)], |r| {
            Ok((r.get(0)?, r.get::<_, i64>(1)? != 0))
        })?
        .collect::<rusqlite::Result<_>>()?
    };
    let mut expect = through.saturating_add(1);
    for (seq, done) in rows {
        let seq = u(seq, "group in seq")?;
        if seq != expect {
            return Ok(None);
        }
        expect = expect.saturating_add(1);
        if done || seq <= after {
            continue;
        }
        let f: Vec<u8> = conn.query_row(
            "SELECT frame FROM group_in WHERE link_id = ?1 AND seq = ?2",
            params![&link.0[..], i(seq)],
            |r| r.get(0),
        )?;
        let frame: GroupFrame = antenna_proto::from_cbor(&f)?;
        if waits(&frame) {
            continue;
        }
        return Ok(Some((seq, frame)));
    }
    Ok(None)
}

/// Item `seq` was processed or refused for good. The next one in order moves `in_through` (the `ack` this node gives)
/// past it and past every later item already processed ahead of it; one processed ahead of an earlier item that waits
/// is kept as a number only, so the same item from the other path is a duplicate.
pub fn done_in(conn: &Connection, link: &LinkId, seq: u64) -> Result<()> {
    let through = in_through(conn, link)?;
    if seq > through.saturating_add(1) {
        conn.execute(
            "UPDATE group_in SET done = 1, frame = x'' WHERE link_id = ?1 AND seq = ?2",
            params![&link.0[..], i(seq)],
        )?;
        return Ok(());
    }
    conn.execute(
        "DELETE FROM group_in WHERE link_id = ?1 AND seq = ?2",
        params![&link.0[..], i(seq)],
    )?;
    conn.execute(
        "UPDATE group_links SET in_through = max(in_through, ?2) WHERE link_id = ?1",
        params![&link.0[..], i(seq)],
    )?;
    advance(conn, link)
}

/// Moves `in_through` past the items already processed ahead of the earlier ones.
fn advance(conn: &Connection, link: &LinkId) -> Result<()> {
    let mut through = in_through(conn, link)?;
    loop {
        let next = through.saturating_add(1);
        let done = conn
            .query_row(
                "SELECT 1 FROM group_in WHERE link_id = ?1 AND seq = ?2 AND done = 1",
                params![&link.0[..], i(next)],
                |_| Ok(()),
            )
            .optional()?
            .is_some();
        if !done {
            break;
        }
        through = next;
    }
    conn.execute(
        "DELETE FROM group_in WHERE link_id = ?1 AND seq <= ?2",
        params![&link.0[..], i(through)],
    )?;
    conn.execute(
        "UPDATE group_links SET in_through = max(in_through, ?2) WHERE link_id = ?1",
        params![&link.0[..], i(through)],
    )?;
    Ok(())
}

/// The sequencer keeps its commit that opens `epoch`.
pub fn keep_commit(conn: &Connection, g: &GroupId, epoch: u64, frame: &[u8]) -> Result<()> {
    conn.execute(
        "INSERT OR REPLACE INTO group_commits(group_id, epoch, frame, created_ms) VALUES (?1, ?2, ?3, ?4)",
        params![&g.0[..], i(epoch), frame, i(crate::now_ms())],
    )?;
    conn.execute(
        "DELETE FROM group_commits WHERE group_id = ?1 AND epoch <= (SELECT max(epoch) FROM group_commits
         WHERE group_id = ?1) - ?2",
        params![&g.0[..], MAX_COMMITS],
    )?;
    // A proposal goes with the commit that opens the epoch after its own: none left for the oldest kept commit
    conn.execute(
        "DELETE FROM group_proposals WHERE group_id = ?1 AND epoch < (SELECT min(epoch) FROM group_commits
         WHERE group_id = ?1) - 1",
        params![&g.0[..]],
    )?;
    Ok(())
}

/// The kept commits that open `from` and later epochs, in order, with the epoch each opens.
pub fn commits_from(conn: &Connection, g: &GroupId, from: u64) -> Result<Vec<(u64, Vec<u8>)>> {
    let mut st = conn.prepare(
        "SELECT epoch, frame FROM group_commits WHERE group_id = ?1 AND epoch >= ?2 ORDER BY epoch",
    )?;
    let rows: Vec<(i64, Vec<u8>)> = st
        .query_map(params![&g.0[..], i(from)], |r| Ok((r.get(0)?, r.get(1)?)))?
        .collect::<rusqlite::Result<_>>()?;
    rows.into_iter()
        .map(|(e, f)| Ok((u(e, "group commit epoch")?, f)))
        .collect()
}

/// The sequencer keeps a member's proposal of `epoch` it passed on: the commit that opens the next epoch names it, and
/// a member that lacks it cannot process that commit. The same bytes are kept once; at most [`MAX_PROPOSALS`] per epoch
/// (the sequencer commits each one at once, so honest members make one or two).
pub fn keep_proposal(conn: &Connection, g: &GroupId, epoch: u64, frame: &[u8]) -> Result<()> {
    let (count, same): (i64, i64) = conn.query_row(
        "SELECT count(*), coalesce(sum(frame = ?3), 0) FROM group_proposals WHERE group_id = ?1 AND epoch = ?2",
        params![&g.0[..], i(epoch), frame],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )?;
    if same > 0 || count >= MAX_PROPOSALS {
        return Ok(());
    }
    conn.execute(
        "INSERT INTO group_proposals(group_id, epoch, frame, created_ms) VALUES (?1, ?2, ?3, ?4)",
        params![&g.0[..], i(epoch), frame, i(crate::now_ms())],
    )?;
    Ok(())
}

/// The kept proposals of `epoch`, in the order they came.
pub fn proposals_of(conn: &Connection, g: &GroupId, epoch: u64) -> Result<Vec<Vec<u8>>> {
    let mut st = conn.prepare(
        "SELECT frame FROM group_proposals WHERE group_id = ?1 AND epoch = ?2 ORDER BY rowid",
    )?;
    Ok(st
        .query_map(params![&g.0[..], i(epoch)], |r| r.get(0))?
        .collect::<rusqlite::Result<_>>()?)
}

/// Whether the frame still waits in the link's outbox (sent, not acknowledged yet).
pub fn waiting(conn: &Connection, link: &LinkId, frame: &GroupFrame) -> Result<bool> {
    Ok(conn
        .query_row(
            "SELECT 1 FROM group_out WHERE link_id = ?1 AND group_id = ?2 AND frame = ?3",
            params![
                &link.0[..],
                &frame.group.0[..],
                antenna_proto::to_cbor(frame)?
            ],
            |_| Ok(()),
        )
        .optional()?
        .is_some())
}

/// Whether the sequencer answers the link's `want` for the group at `now_ms`: at most once per [`WANT_ANSWER_MS`]. The
/// answer is recorded when it is due.
pub fn want_due(conn: &Connection, g: &GroupId, link: &LinkId, now_ms: u64) -> Result<bool> {
    let last: Option<i64> = conn
        .query_row(
            "SELECT answered_ms FROM group_wants WHERE group_id = ?1 AND link_id = ?2",
            params![&g.0[..], &link.0[..]],
            |r| r.get(0),
        )
        .optional()?;
    if last.is_some_and(|t| i(now_ms) < t.saturating_add(i(WANT_ANSWER_MS)) && i(now_ms) >= t) {
        return Ok(false);
    }
    conn.execute(
        "INSERT INTO group_wants(group_id, link_id, answered_ms) VALUES (?1, ?2, ?3)
         ON CONFLICT(group_id, link_id) DO UPDATE SET answered_ms = excluded.answered_ms",
        params![&g.0[..], &link.0[..], i(now_ms)],
    )?;
    Ok(true)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::store::Db;
    use zeroize::Zeroizing;

    fn db() -> (tempfile::TempDir, Db) {
        let dir = tempfile::tempdir().expect("tmp");
        let db = Db::open(&dir.path().join("t.db"), &Zeroizing::new([3; 32])).expect("db");
        (dir, db)
    }

    fn frame(b: u8) -> GroupFrame {
        GroupFrame {
            group: GroupId([1; 32]),
            frame: vec![b; 4],
            relay_to: vec![],
        }
    }

    fn item(seq: u64, from: u64, ack: u64) -> GroupItem {
        GroupItem {
            seq,
            from,
            frame: (seq > 0).then(|| frame(seq as u8)),
            ack,
            want: None,
        }
    }

    #[test]
    fn the_outbox_numbers_without_reuse_and_keeps_frames_until_acknowledged() {
        let (_d, db) = db();
        let c = db.conn();
        let l = LinkId([5; 32]);
        assert_eq!(lowest(c, &l).unwrap(), 1);
        for b in 1..=3 {
            assert_eq!(enqueue(c, &l, &frame(b), None).unwrap(), u64::from(b));
        }
        assert_eq!(pending(c, &l, 10).unwrap().len(), 3);
        sent(c, &l, 1).unwrap();
        assert_eq!(lowest(c, &l).unwrap(), 2);
        // An acknowledgement of more than was ever sent releases only what was sent
        let (_, released) = take_in(c, &l, &item(0, 0, 99)).unwrap();
        assert_eq!(released, 2);
        assert!(pending(c, &l, 10).unwrap().is_empty());
        // Numbers are not reused after the outbox emptied
        assert_eq!(enqueue(c, &l, &frame(9), None).unwrap(), 4);
        assert_eq!(lowest(c, &l).unwrap(), 4);
    }

    #[test]
    fn items_are_processed_once_and_in_the_senders_order() {
        let (_d, db) = db();
        let c = db.conn();
        let l = LinkId([6; 32]);
        // 2 comes before 1 (the mailbox and the direct path raced): 2 waits
        assert_eq!(take_in(c, &l, &item(2, 1, 0)).unwrap().0, Taken::New);
        assert_eq!(next_in(c, &l, 0, |_| false).unwrap(), None);
        assert_eq!(take_in(c, &l, &item(1, 1, 0)).unwrap().0, Taken::New);
        let (s, f) = next_in(c, &l, 0, |_| false).unwrap().unwrap();
        assert_eq!((s, f.frame[0]), (1, 1));
        done_in(c, &l, 1).unwrap();
        // The same item the other way is a duplicate, processed or not
        assert_eq!(take_in(c, &l, &item(1, 1, 0)).unwrap().0, Taken::Duplicate);
        assert_eq!(take_in(c, &l, &item(2, 1, 0)).unwrap().0, Taken::Duplicate);
        let (s, _) = next_in(c, &l, 0, |_| false).unwrap().unwrap();
        done_in(c, &l, s).unwrap();
        assert_eq!(in_through(c, &l).unwrap(), 2);
        assert_eq!(ack_due(c, &l).unwrap(), (0, 2));
        // The sender expired 3 and 4: `from` 5 stops the wait for them
        assert_eq!(take_in(c, &l, &item(6, 5, 0)).unwrap().0, Taken::New);
        assert_eq!(next_in(c, &l, 0, |_| false).unwrap(), None);
        assert_eq!(take_in(c, &l, &item(5, 5, 0)).unwrap().0, Taken::New);
        assert_eq!(
            next_in(c, &l, 0, |_| false).unwrap().map(|(s, _)| s),
            Some(5)
        );
    }

    /// One group's item that waits holds up that group's later items only; another group's item goes ahead, is kept as a
    /// number (a second copy is a duplicate), and the acknowledgement moves past it only once the earlier one is done.
    #[test]
    fn an_item_of_another_group_goes_past_one_that_waits() {
        let (_d, db) = db();
        let c = db.conn();
        let l = LinkId([8; 32]);
        let of = |seq: u64, g: u8| GroupItem {
            seq,
            from: 1,
            frame: Some(GroupFrame {
                group: GroupId([g; 32]),
                frame: vec![seq as u8; 4],
                relay_to: vec![],
            }),
            ack: 0,
            want: None,
        };
        for it in [of(1, 1), of(2, 1), of(3, 2), of(5, 2)] {
            assert_eq!(take_in(c, &l, &it).unwrap().0, Taken::New);
        }
        let waits = |f: &GroupFrame| f.group == GroupId([1; 32]);
        // Item 1 of group 1 waits: group 1's item 2 waits behind it, group 2's item 3 goes; 5 waits for the missing 4
        let (s, f) = next_in(c, &l, 1, waits).unwrap().unwrap();
        assert_eq!((s, f.group), (3, GroupId([2; 32])));
        done_in(c, &l, 3).unwrap();
        assert_eq!(next_in(c, &l, 3, waits).unwrap(), None);
        assert_eq!(
            in_through(c, &l).unwrap(),
            0,
            "nothing acknowledged past a waiting item"
        );
        assert_eq!(take_in(c, &l, &of(3, 2)).unwrap().0, Taken::Duplicate);
        // Group 1 goes on: 1 and 2 done, the acknowledgement moves past 3 too
        for seq in [1, 2] {
            assert_eq!(
                next_in(c, &l, 0, |_| false).unwrap().map(|(s, _)| s),
                Some(seq)
            );
            done_in(c, &l, seq).unwrap();
        }
        assert_eq!(in_through(c, &l).unwrap(), 3);
        assert_eq!(next_in(c, &l, 0, |_| false).unwrap(), None);
        assert_eq!(take_in(c, &l, &of(4, 1)).unwrap().0, Taken::New);
        assert_eq!(
            next_in(c, &l, 0, |_| false).unwrap().map(|(s, _)| s),
            Some(4)
        );
    }

    #[test]
    fn a_frame_that_needs_a_feature_goes_only_to_a_node_that_lists_it() {
        let d = Some(antenna_proto::group::FEATURE_GROUPS_DETAILS);
        assert_eq!(fate(None, false, |_| false), Fate::Send);
        assert_eq!(fate(d, false, |_| true), Fate::Wait, "not known: wait");
        assert_eq!(fate(d, true, |_| false), Fate::Drop, "an older node");
        assert_eq!(
            fate(d, true, |f| f
                == antenna_proto::group::FEATURE_GROUPS_DETAILS),
            Fate::Send
        );
    }

    #[test]
    fn a_full_buffer_takes_nothing_more() {
        let (_d, db) = db();
        let c = db.conn();
        let l = LinkId([7; 32]);
        // Item 1 never comes: the rest wait, up to the bound
        for s in 2..(2 + MAX_IN as u64) {
            assert_eq!(take_in(c, &l, &item(s, 1, 0)).unwrap().0, Taken::New);
        }
        assert_eq!(
            take_in(c, &l, &item(2 + MAX_IN as u64, 1, 0)).unwrap().0,
            Taken::Full
        );
    }
}
