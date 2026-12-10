// SPDX-License-Identifier: AGPL-3.0-only
//! A call to a device that sleeps (`docs/PROTOCOL.md` §26.9, D-178; experimental): the store of the `call_ring`
//! messages, the receiving node's rule for whether one rings, and the steps a caller holds until the callee's node is
//! reachable. The node's side (sending, holding, handing over) is `node::call_ring`.
//!
//! The receiving node decides by its own closeness level and the contact's trust level, read when the message
//! arrives, exactly as for a live offer (§26.2, §30.1): blocked hears nothing; limited and level 1 get a missed call
//! without a sound; a message older than [`CALL_RING_FRESH_MS`] (the caller has given up by then) is a missed call; an
//! `end` stops the ringing. Every `call_ring` of the link, sent or received, has a row in `call_rings`, so the phone's
//! notification extension and the app that opens after it decide with the same rows: a ring after its own `end` does
//! not ring, and the app dials the callers whose calls rang in the last minute.

use std::collections::{HashMap, VecDeque};

use antenna_proto::{
    LinkId, MessageId,
    call::{CALL_RING_FRESH_MS, CallMedia, CallRingBody, CallSignal},
    closeness::Closeness,
};
use rusqlite::{Connection, params};

use crate::error::Result;

/// The `call_ring` messages of the links: one row per message, sent (`incoming = 0`) or received. Removed with the
/// link's history.
pub(crate) const SCHEMA: &str = "
CREATE TABLE IF NOT EXISTS call_rings(
  msg_id BLOB PRIMARY KEY,
  link_id BLOB NOT NULL REFERENCES links(link_id) ON DELETE CASCADE,
  incoming INTEGER NOT NULL,
  call BLOB NOT NULL,
  ended INTEGER NOT NULL,
  ts INTEGER NOT NULL,
  at_ms INTEGER NOT NULL,
  rang INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS call_rings_by_call ON call_rings(link_id, call);
";

/// The most steps a caller holds for one call while the callee's node is away (an offer and its trickled
/// candidates are a few dozen); beyond, the call fails as unreachable.
pub(crate) const MAX_HELD_STEPS: usize = 256;

/// Why a `call_ring` did not ring: it is then a missed call, without a sound.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Quiet {
    /// Resent during history verification, not a new delivery.
    NotLive,
    /// Older than [`CALL_RING_FRESH_MS`] when it arrived.
    Stale,
    /// The contact is at trust level 1 here: it cannot make this device ring (§26.2).
    Level,
    /// The receiver keeps the contact at `limited` (§30.1).
    Limited,
    /// The caller's `end` for this call came first.
    Over,
}

/// What the receiving node makes of a `call_ring` (PROTOCOL §26.9).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Verdict {
    /// It rings, as loud as the level allows.
    Ring,
    /// A missed call, shown without a sound.
    Missed(Quiet),
    /// The caller stopped calling: the ringing stops, a missed call is shown.
    Ended,
    /// The contact is blocked: nothing at all (§30.1).
    Hidden,
}

impl Verdict {
    /// The phone may ring for it.
    pub(crate) fn rings(self) -> bool {
        self == Verdict::Ring
    }
}

/// The receiving node's rule (PROTOCOL §26.9): whether a `call_ring` from a contact at `trust` and `level` rings.
pub(crate) fn decide(
    level: Closeness,
    trust: u8,
    body: &CallRingBody,
    live: bool,
    ts: u64,
    now: u64,
    over: bool,
) -> Verdict {
    if level == Closeness::Blocked {
        return Verdict::Hidden;
    }
    if body.end {
        return Verdict::Ended;
    }
    if !live {
        return Verdict::Missed(Quiet::NotLive);
    }
    if over {
        return Verdict::Missed(Quiet::Over);
    }
    if now.saturating_sub(ts) > CALL_RING_FRESH_MS {
        return Verdict::Missed(Quiet::Stale);
    }
    if trust < 2 {
        return Verdict::Missed(Quiet::Level);
    }
    if level == Closeness::Limited {
        return Verdict::Missed(Quiet::Limited);
    }
    Verdict::Ring
}

/// A `call_ring` that arrived, as the receiving node records it.
#[derive(Debug, Clone, Copy)]
pub(crate) struct Arrived<'a> {
    /// The link.
    pub link: &'a LinkId,
    /// The message.
    pub id: &'a MessageId,
    /// What it says.
    pub body: &'a CallRingBody,
    /// The caller's time.
    pub ts: u64,
    /// Now, this node's clock.
    pub now: u64,
    /// A new delivery (not resent during verification).
    pub live: bool,
    /// How close the owner keeps the caller.
    pub level: Closeness,
    /// The caller's trust level here.
    pub trust: u8,
}

fn i64_of(v: u64) -> i64 {
    i64::try_from(v).unwrap_or(i64::MAX)
}

/// Records a received `call_ring` and decides what it does ([`decide`]); in the receiving transaction.
pub(crate) fn arrive(conn: &Connection, a: &Arrived<'_>) -> Result<Verdict> {
    let over: bool = conn.query_row(
        "SELECT EXISTS(SELECT 1 FROM call_rings WHERE link_id = ?1 AND call = ?2 AND incoming = 1 AND ended = 1)",
        params![&a.link.0[..], &a.body.call[..]],
        |r| r.get(0),
    )?;
    let verdict = decide(a.level, a.trust, a.body, a.live, a.ts, a.now, over);
    conn.execute(
        "INSERT OR IGNORE INTO call_rings(msg_id, link_id, incoming, call, ended, ts, at_ms, rang)
         VALUES (?1, ?2, 1, ?3, ?4, ?5, ?6, ?7)",
        params![
            &a.id.0[..],
            &a.link.0[..],
            &a.body.call[..],
            i64::from(a.body.end),
            i64_of(a.ts),
            i64_of(a.now),
            i64::from(verdict.rings()),
        ],
    )?;
    Ok(verdict)
}

/// Records a `call_ring` this side sent (its queue copy then wakes the contact's phone, MAILBOX §6.4).
pub(crate) fn record_sent(
    conn: &Connection,
    link: &LinkId,
    id: &MessageId,
    body: &CallRingBody,
    now: u64,
) -> Result<()> {
    conn.execute(
        "INSERT OR IGNORE INTO call_rings(msg_id, link_id, incoming, call, ended, ts, at_ms)
         VALUES (?1, ?2, 0, ?3, ?4, ?5, ?5)",
        params![
            &id.0[..],
            &link.0[..],
            &body.call[..],
            i64::from(body.end),
            i64_of(now),
        ],
    )?;
    Ok(())
}

/// The calls that rang here within [`CALL_RING_FRESH_MS`] and were not ended by their callers, with their links: the
/// app that opens dials a caller whose offer has not come through the mailbox (D-201), so it arrives at once.
pub(crate) fn rang_recently(conn: &Connection, now: u64) -> Result<Vec<(LinkId, [u8; 16])>> {
    let since = i64_of(now.saturating_sub(CALL_RING_FRESH_MS));
    let mut st = conn.prepare(
        "SELECT DISTINCT r.link_id, r.call FROM call_rings r
         WHERE r.incoming = 1 AND r.rang = 1 AND r.at_ms >= ?1
           AND NOT EXISTS(SELECT 1 FROM call_rings e
                          WHERE e.link_id = r.link_id AND e.call = r.call AND e.incoming = 1 AND e.ended = 1)",
    )?;
    let rows = st.query_map(params![since], |r| {
        Ok((r.get::<_, Vec<u8>>(0)?, r.get::<_, Vec<u8>>(1)?))
    })?;
    let mut out = Vec::new();
    for r in rows {
        let (link, call) = r?;
        if let (Ok(link), Ok(call)) = (<[u8; 32]>::try_from(link), <[u8; 16]>::try_from(call)) {
            out.push((LinkId(link), call));
        }
    }
    Ok(out)
}

/// A call whose callee's node could not be reached (PROTOCOL §26.9): its steps wait here, in order, while a
/// `call_ring` message rings the callee's phone through its mailbox.
#[derive(Debug)]
pub(crate) struct Held {
    /// The link.
    pub link: LinkId,
    /// As offered.
    pub media: CallMedia,
    /// The steps not handed over yet, oldest first; the offer is first until it is.
    pub steps: VecDeque<CallSignal>,
    /// The offer reached the callee's node.
    pub offer_delivered: bool,
    /// The `call_ring` message went (an `end` follows it if the call ends before the offer is delivered).
    pub rang: bool,
    /// A hand-over is running now.
    pub busy: bool,
    /// The next try, Unix ms.
    pub next_try_ms: u64,
}

/// The calls held by this node, by id.
pub(crate) type HeldCalls = HashMap<[u8; 16], Held>;

#[cfg(test)]
mod tests {
    use super::*;

    const NOW: u64 = 1_800_000_000_000;

    fn ring() -> CallRingBody {
        CallRingBody {
            call: [5; 16],
            media: CallMedia::Audio,
            end: false,
        }
    }

    fn d(level: Closeness, trust: u8, ts: u64) -> Verdict {
        decide(level, trust, &ring(), true, ts, NOW, false)
    }

    /// Negative control (seen failing once): with the freshness check removed, a ring a minute and a millisecond old
    /// rang.
    #[test]
    fn a_fresh_ring_rings_and_a_stale_one_is_a_missed_call() {
        for level in [Closeness::Normal, Closeness::Close, Closeness::Family] {
            assert_eq!(d(level, 2, NOW), Verdict::Ring);
            assert_eq!(d(level, 3, NOW - CALL_RING_FRESH_MS), Verdict::Ring);
            assert_eq!(
                d(level, 3, NOW - CALL_RING_FRESH_MS - 1),
                Verdict::Missed(Quiet::Stale)
            );
        }
        // A caller's clock ahead of ours is not "older"
        assert_eq!(d(Closeness::Normal, 3, NOW + 5_000), Verdict::Ring);
    }

    /// Negative controls (each seen failing once): with the blocked arm removed, a blocked caller's ring rang; with
    /// the limited arm removed, a limited caller's rang.
    #[test]
    fn levels_decide_as_for_a_live_offer() {
        assert_eq!(d(Closeness::Blocked, 5, NOW), Verdict::Hidden);
        assert_eq!(
            d(Closeness::Limited, 5, NOW),
            Verdict::Missed(Quiet::Limited)
        );
        assert_eq!(d(Closeness::Family, 1, NOW), Verdict::Missed(Quiet::Level));
        let end = CallRingBody {
            end: true,
            ..ring()
        };
        assert_eq!(
            decide(Closeness::Family, 3, &end, true, NOW, NOW, false),
            Verdict::Ended
        );
        assert_eq!(
            decide(Closeness::Blocked, 3, &end, true, NOW, NOW, false),
            Verdict::Hidden
        );
        assert_eq!(
            decide(Closeness::Family, 3, &ring(), false, NOW, NOW, false),
            Verdict::Missed(Quiet::NotLive)
        );
        assert_eq!(
            decide(Closeness::Family, 3, &ring(), true, NOW, NOW, true),
            Verdict::Missed(Quiet::Over)
        );
    }

    fn db() -> Connection {
        let c = Connection::open_in_memory().unwrap();
        c.execute_batch("CREATE TABLE links(link_id BLOB PRIMARY KEY);")
            .unwrap();
        c.execute_batch(SCHEMA).unwrap();
        c.execute("INSERT INTO links VALUES (?1)", params![&[1u8; 32][..]])
            .unwrap();
        c
    }

    #[test]
    fn an_end_that_came_first_silences_its_ring_and_the_app_dials_only_what_rang() {
        let c = db();
        let link = LinkId([1; 32]);
        let at = |id: u8, body: &CallRingBody, now: u64| {
            arrive(
                &c,
                &Arrived {
                    link: &link,
                    id: &MessageId([id; 32]),
                    body,
                    ts: now,
                    now,
                    live: true,
                    level: Closeness::Family,
                    trust: 3,
                },
            )
            .unwrap()
        };
        assert_eq!(at(1, &ring(), NOW), Verdict::Ring);
        assert_eq!(
            rang_recently(&c, NOW + 1).unwrap(),
            vec![(link, ring().call)]
        );
        assert!(
            rang_recently(&c, NOW + CALL_RING_FRESH_MS + 1)
                .unwrap()
                .is_empty(),
            "a minute later nobody is dialled"
        );
        let end = CallRingBody {
            end: true,
            ..ring()
        };
        assert_eq!(at(2, &end, NOW + 10), Verdict::Ended);
        assert!(rang_recently(&c, NOW + 11).unwrap().is_empty());
        // The same call's ring again (a copy that came late through another server): over
        assert_eq!(at(3, &ring(), NOW + 12), Verdict::Missed(Quiet::Over));
        // Another call rings
        let other = CallRingBody {
            call: [6; 16],
            ..ring()
        };
        assert_eq!(at(4, &other, NOW + 13), Verdict::Ring);
    }
}
