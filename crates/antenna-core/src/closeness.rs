// SPDX-License-Identifier: AGPL-3.0-only
//! Closeness levels and the wake signal (`docs/PROTOCOL.md` §30, `docs/CONTROL.md` §42, D-174; experimental).
//!
//! The owner keeps a level per contact (`contacts.closeness`); this node enforces it on what the contact sends
//! (`linksync`, `node`): a blocked contact's messages are stored for the signed history and never shown, a limited
//! contact's are silent and its calls never ring, and a wake or an SOS rings only from a contact kept at `family`,
//! within the limits of [`decide`]. The level never leaves the node; the contact learns one bit, "you may wake me"
//! ([`antenna_proto::closeness::ClosenessBody`]), which gives it nothing by itself: the decision is taken here.
//!
//! Every wake of the link, sent or received, has a row in `wakes` (whether it rang, how the owner answered), so the
//! limits hold across restarts and in the phone's notification extension, which decides with the same code.

use antenna_proto::{
    LinkId, MessageId,
    closeness::{
        Closeness, ClosenessBody, SOS_EVERY_MS, WAKE_DISMISS_COOLDOWN_MS, WAKE_FRESH_MS,
        WAKE_WINDOW_MS, WAKES_PER_WINDOW, WakeBody, WakeKind,
    },
    control::{RingInfo, WakeView, code},
};
use rusqlite::{Connection, OptionalExtension, params};

use crate::error::{Error, Result};

/// The wakes of the links: one row per wake message, sent (`incoming = 0`) or received. Removed with the link's history.
pub(crate) const SCHEMA: &str = "
CREATE TABLE IF NOT EXISTS wakes(
  msg_id BLOB PRIMARY KEY,
  link_id BLOB NOT NULL REFERENCES links(link_id) ON DELETE CASCADE,
  incoming INTEGER NOT NULL,
  kind TEXT NOT NULL,
  ref BLOB,
  ts INTEGER NOT NULL,
  at_ms INTEGER NOT NULL,
  rang INTEGER NOT NULL DEFAULT 0,
  answer TEXT,
  answered_ms INTEGER
);
CREATE INDEX IF NOT EXISTS wakes_by_link ON wakes(link_id, incoming, at_ms);
";

/// The `kind` of a wake row in the history the control protocol shows.
pub(crate) const ITEM_KIND: &str = "wake";

/// The owner's answers to a wake that rang (`ring_answer`).
pub(crate) const ANSWERS: &[&str] = &["ok", "dismiss", "answer"];

/// The wake columns of a history row (`w.kind, w.ref, w.rang, w.answer`) as the control protocol shows them.
pub(crate) fn wake_view(
    incoming: bool,
    (kind, reference, rang, answer): (Option<String>, Option<Vec<u8>>, Option<i64>, Option<String>),
) -> Option<WakeView> {
    let kind = kind?;
    Some(WakeView {
        reference: reference.map(|r| data_encoding::HEXLOWER.encode(&r)),
        rang: (incoming && kind != WakeKind::Ok.as_str()).then_some(rang.unwrap_or(0) != 0),
        answer: answer.filter(|_| incoming),
        kind,
    })
}

/// Sets the owner's level for the contact of `link`.
pub(crate) fn set_level(conn: &Connection, link: &LinkId, level: Closeness) -> Result<()> {
    let n = conn.execute(
        "UPDATE contacts SET closeness = ?2 WHERE id = (SELECT contact_id FROM links WHERE link_id = ?1)",
        params![&link.0[..], level.as_str()],
    )?;
    if n == 0 {
        return Err(Error::new(code::NOT_FOUND, "no such contact"));
    }
    Ok(())
}

/// The contact lets this side wake it (its newest `closeness` message).
pub(crate) fn peer_wake(conn: &Connection, link: &LinkId) -> Result<bool> {
    Ok(conn
        .query_row(
            "SELECT peer_wake FROM links WHERE link_id = ?1",
            params![&link.0[..]],
            |r| r.get::<_, i64>(0),
        )
        .optional()?
        .unwrap_or(0)
        != 0)
}

/// The contact's `closeness` message (live or resent, already checked): kept when newer than the one kept, by the
/// author's counter. Returns true when what this side may do changed.
pub(crate) fn apply_peer(
    conn: &Connection,
    link: &LinkId,
    body: &ClosenessBody,
    n: u64,
) -> Result<bool> {
    let prev: Option<(i64, i64)> = conn
        .query_row(
            "SELECT peer_wake, peer_wake_n FROM links WHERE link_id = ?1",
            params![&link.0[..]],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?;
    let Some((wake, kept_n)) = prev else {
        return Ok(false);
    };
    let n = i64::try_from(n).unwrap_or(i64::MAX);
    if kept_n >= n {
        return Ok(false);
    }
    conn.execute(
        "UPDATE links SET peer_wake = ?2, peer_wake_n = ?3 WHERE link_id = ?1",
        params![&link.0[..], i64::from(body.wake), n],
    )?;
    Ok((wake != 0) != body.wake)
}

/// The bit this side last announced to the contact; `None` when it never did (the contact reads that as false).
pub(crate) fn told(conn: &Connection, link: &LinkId) -> Result<Option<bool>> {
    Ok(conn
        .query_row(
            "SELECT wake_told FROM links WHERE link_id = ?1",
            params![&link.0[..]],
            |r| r.get::<_, Option<i64>>(0),
        )
        .optional()?
        .flatten()
        .map(|v| v != 0))
}

/// Records the bit announced to the contact (`None`: announce again at the next chance).
pub(crate) fn set_told(conn: &Connection, link: &LinkId, wake: Option<bool>) -> Result<()> {
    conn.execute(
        "UPDATE links SET wake_told = ?2 WHERE link_id = ?1",
        params![&link.0[..], wake.map(i64::from)],
    )?;
    Ok(())
}

/// This side shows the contact its presence (PROTOCOL §30.1, SPEC §4): online through a kept connection, "ringing" on
/// a call, an agent's streaming reply (the typing indicator) and `read_*` receipts. From trust level 3, as SPEC §4
/// has it, or from closeness `close` / `family` whatever the trust level; never to `blocked` or `limited`, whatever the
/// trust level. The trust level alone still decides addresses (relay only at 1–2): presence here goes over the relay.
pub(crate) fn shares_presence(trust: u8, level: Closeness) -> bool {
    match level {
        Closeness::Blocked | Closeness::Limited => false,
        Closeness::Close | Closeness::Family => true,
        Closeness::Normal => trust >= 3,
    }
}

/// Marks a stored message of a blocked contact: never shown, never counted unread (PROTOCOL §30.1).
pub(crate) fn hide(conn: &Connection, id: &MessageId) -> Result<()> {
    conn.execute(
        "UPDATE messages SET hidden = 1, read = 1 WHERE id = ?1",
        params![&id.0[..]],
    )?;
    Ok(())
}

/// Why a wake did not ring: it is then an ordinary item of the chat.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Quiet {
    /// An answer, not a signal.
    Answer,
    /// The receiver does not keep the sender at `family`.
    NotFamily,
    /// Resent during history verification, not a new delivery.
    NotLive,
    /// Older than [`WAKE_FRESH_MS`] when it arrived: a missed wake.
    Stale,
    /// A wake within [`WAKE_DISMISS_COOLDOWN_MS`] after the owner dismissed one.
    Dismissed,
    /// [`WAKES_PER_WINDOW`] wakes already rang within [`WAKE_WINDOW_MS`].
    Hourly,
    /// An SOS rang within [`SOS_EVERY_MS`].
    SosRecent,
}

/// What rang from a contact recently (its received wakes).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct Past {
    /// When the wakes (kind `wake`) that rang within the window arrived.
    pub rang_wakes: Vec<u64>,
    /// When the owner last dismissed a wake of the contact.
    pub dismissed_ms: Option<u64>,
    /// When the last SOS that rang arrived.
    pub sos_rang_ms: Option<u64>,
}

/// The receiving node's rule (PROTOCOL §30.3): whether a wake from a contact kept at `level` rings.
pub(crate) fn decide(
    level: Closeness,
    kind: WakeKind,
    live: bool,
    ts: u64,
    now: u64,
    past: &Past,
) -> std::result::Result<(), Quiet> {
    if !kind.rings() {
        return Err(Quiet::Answer);
    }
    if level != Closeness::Family {
        return Err(Quiet::NotFamily);
    }
    if !live {
        return Err(Quiet::NotLive);
    }
    if now.saturating_sub(ts) > WAKE_FRESH_MS {
        return Err(Quiet::Stale);
    }
    match kind {
        WakeKind::Sos => {
            if past
                .sos_rang_ms
                .is_some_and(|t| now.saturating_sub(t) < SOS_EVERY_MS)
            {
                return Err(Quiet::SosRecent);
            }
        }
        _ => {
            if past
                .dismissed_ms
                .is_some_and(|t| now.saturating_sub(t) < WAKE_DISMISS_COOLDOWN_MS)
            {
                return Err(Quiet::Dismissed);
            }
            let in_window = past
                .rang_wakes
                .iter()
                .filter(|t| now.saturating_sub(**t) < WAKE_WINDOW_MS)
                .count();
            if in_window >= WAKES_PER_WINDOW {
                return Err(Quiet::Hourly);
            }
        }
    }
    Ok(())
}

/// What rang from the contact of `link` recently.
pub(crate) fn past(conn: &Connection, link: &LinkId, now: u64) -> Result<Past> {
    let since = i64::try_from(now.saturating_sub(WAKE_WINDOW_MS)).unwrap_or(0);
    let mut st = conn.prepare(
        "SELECT kind, at_ms, rang, answer, answered_ms FROM wakes
         WHERE link_id = ?1 AND incoming = 1 AND (at_ms >= ?2 OR answered_ms >= ?2)",
    )?;
    let rows = st.query_map(params![&link.0[..], since], |r| {
        Ok((
            r.get::<_, String>(0)?,
            r.get::<_, i64>(1)?,
            r.get::<_, i64>(2)?,
            r.get::<_, Option<String>>(3)?,
            r.get::<_, Option<i64>>(4)?,
        ))
    })?;
    let mut p = Past::default();
    for r in rows {
        let (kind, at, rang, answer, answered) = r?;
        let at = u64::try_from(at).unwrap_or(0);
        if rang != 0 && kind == WakeKind::Wake.as_str() {
            p.rang_wakes.push(at);
        }
        if rang != 0 && kind == WakeKind::Sos.as_str() {
            p.sos_rang_ms = p.sos_rang_ms.max(Some(at));
        }
        if answer.as_deref() == Some("dismiss") && kind == WakeKind::Wake.as_str() {
            let t = answered.and_then(|a| u64::try_from(a).ok()).unwrap_or(at);
            p.dismissed_ms = p.dismissed_ms.max(Some(t));
        }
    }
    Ok(p)
}

/// A wake message that arrived, as the receiving node records it.
#[derive(Debug, Clone, Copy)]
pub(crate) struct Arrived<'a> {
    /// The link.
    pub link: &'a LinkId,
    /// The message.
    pub id: &'a MessageId,
    /// What it says.
    pub body: &'a WakeBody,
    /// The sender's time.
    pub ts: u64,
    /// Now, this node's clock.
    pub now: u64,
    /// A new delivery (not resent during verification).
    pub live: bool,
    /// How close the owner keeps the sender.
    pub level: Closeness,
}

/// Records a received wake and decides whether it rings ([`decide`]); in the receiving transaction.
pub(crate) fn arrive(conn: &Connection, a: &Arrived<'_>) -> Result<std::result::Result<(), Quiet>> {
    let p = past(conn, a.link, a.now)?;
    let verdict = decide(a.level, a.body.kind, a.live, a.ts, a.now, &p);
    conn.execute(
        "INSERT OR IGNORE INTO wakes(msg_id, link_id, incoming, kind, ref, ts, at_ms, rang)
         VALUES (?1, ?2, 1, ?3, ?4, ?5, ?6, ?7)",
        params![
            &a.id.0[..],
            &a.link.0[..],
            a.body.kind.as_str(),
            a.body.reference.as_ref().map(|r| r.0.to_vec()),
            i64::try_from(a.ts).unwrap_or(i64::MAX),
            i64::try_from(a.now).unwrap_or(i64::MAX),
            i64::from(verdict.is_ok()),
        ],
    )?;
    Ok(verdict)
}

/// Records a wake this side sent.
pub(crate) fn record_sent(
    conn: &Connection,
    link: &LinkId,
    id: &MessageId,
    body: &WakeBody,
    now: u64,
) -> Result<()> {
    let now = i64::try_from(now).unwrap_or(i64::MAX);
    conn.execute(
        "INSERT OR IGNORE INTO wakes(msg_id, link_id, incoming, kind, ref, ts, at_ms)
         VALUES (?1, ?2, 0, ?3, ?4, ?5, ?5)",
        params![
            &id.0[..],
            &link.0[..],
            body.kind.as_str(),
            body.reference.as_ref().map(|r| r.0.to_vec()),
            now,
        ],
    )?;
    Ok(())
}

/// When this side may send its next wake and its next SOS (Unix ms, 0: now): the receiver's hourly count and SOS
/// spacing applied to this side's own sends. A dismissal is the receiver's to know; its rule decides anyway.
pub(crate) fn next_times(conn: &Connection, link: &LinkId, now: u64) -> Result<(u64, u64)> {
    let since = i64::try_from(now.saturating_sub(WAKE_WINDOW_MS)).unwrap_or(0);
    let mut st = conn.prepare(
        "SELECT kind, at_ms FROM wakes WHERE link_id = ?1 AND incoming = 0 AND at_ms >= ?2 ORDER BY at_ms",
    )?;
    let rows = st.query_map(params![&link.0[..], since], |r| {
        Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)?))
    })?;
    let mut wakes = Vec::new();
    let mut last_sos = None;
    for r in rows {
        let (kind, at) = r?;
        let at = u64::try_from(at).unwrap_or(0);
        match WakeKind::parse(&kind) {
            Some(WakeKind::Wake) => wakes.push(at),
            Some(WakeKind::Sos) => last_sos = Some(at),
            _ => {}
        }
    }
    let next_wake = if wakes.len() >= WAKES_PER_WINDOW {
        // The oldest of the last three leaves the window first
        wakes[wakes.len() - WAKES_PER_WINDOW] + WAKE_WINDOW_MS
    } else {
        0
    };
    let next_sos = last_sos
        .map(|t| t + SOS_EVERY_MS)
        .filter(|t| *t > now)
        .unwrap_or(0);
    Ok((if next_wake > now { next_wake } else { 0 }, next_sos))
}

/// The contact's wakes that rang here, are not answered and are at most [`WAKE_FRESH_MS`] old, oldest first.
pub(crate) fn ringing(
    conn: &Connection,
    link: &LinkId,
    contact: &str,
    now: u64,
) -> Result<Vec<RingInfo>> {
    let since = i64::try_from(now.saturating_sub(WAKE_FRESH_MS)).unwrap_or(0);
    let mut st = conn.prepare(
        "SELECT msg_id, kind, ts, at_ms FROM wakes
         WHERE link_id = ?1 AND incoming = 1 AND rang = 1 AND answer IS NULL AND at_ms >= ?2 ORDER BY at_ms",
    )?;
    let rows = st.query_map(params![&link.0[..], since], |r| {
        Ok((
            r.get::<_, Vec<u8>>(0)?,
            r.get::<_, String>(1)?,
            r.get::<_, i64>(2)?,
            r.get::<_, i64>(3)?,
        ))
    })?;
    let mut out = Vec::new();
    for r in rows {
        let (id, kind, ts, at) = r?;
        out.push(RingInfo {
            id: data_encoding::HEXLOWER.encode(&id),
            contact: contact.to_string(),
            link_id: link.to_hex(),
            kind,
            ts: u64::try_from(ts).unwrap_or(0),
            received_ms: u64::try_from(at).unwrap_or(0),
        });
    }
    Ok(out)
}

/// The owner's answer to a wake that rang here. Returns the wake's kind; `not_found` for one that did not ring here.
pub(crate) fn answer(
    conn: &Connection,
    link: &LinkId,
    id: &MessageId,
    answer: &str,
    now: u64,
) -> Result<WakeKind> {
    let kind: Option<String> = conn
        .query_row(
            "SELECT kind FROM wakes WHERE msg_id = ?1 AND link_id = ?2 AND incoming = 1 AND rang = 1",
            params![&id.0[..], &link.0[..]],
            |r| r.get(0),
        )
        .optional()?;
    let kind = kind.as_deref().and_then(WakeKind::parse).ok_or_else(|| {
        Error::new(
            code::NOT_FOUND,
            "no wake from this contact rang here with this ID",
        )
    })?;
    conn.execute(
        "UPDATE wakes SET answer = ?2, answered_ms = ?3 WHERE msg_id = ?1",
        params![&id.0[..], answer, i64::try_from(now).unwrap_or(i64::MAX)],
    )?;
    Ok(kind)
}

#[cfg(test)]
mod tests {
    use super::*;

    const NOW: u64 = 10_000_000_000;
    const MIN: u64 = 60_000;

    fn ok(level: Closeness, kind: WakeKind, past: &Past) -> std::result::Result<(), Quiet> {
        decide(level, kind, true, NOW, NOW, past)
    }

    /// The rule as a table; its negative controls run against real daemons (`tests/closeness.rs`, the presence tests).
    #[test]
    fn presence_comes_from_trust_or_closeness() {
        for trust in 1..=5 {
            assert!(shares_presence(trust, Closeness::Close), "{trust}");
            assert!(shares_presence(trust, Closeness::Family), "{trust}");
            assert!(!shares_presence(trust, Closeness::Limited), "{trust}");
            assert!(!shares_presence(trust, Closeness::Blocked), "{trust}");
            assert_eq!(
                shares_presence(trust, Closeness::Normal),
                trust >= 3,
                "{trust}"
            );
        }
    }

    #[test]
    fn only_family_rings() {
        let p = Past::default();
        assert_eq!(ok(Closeness::Family, WakeKind::Wake, &p), Ok(()));
        assert_eq!(ok(Closeness::Family, WakeKind::Sos, &p), Ok(()));
        for level in [
            Closeness::Blocked,
            Closeness::Limited,
            Closeness::Normal,
            Closeness::Close,
        ] {
            assert_eq!(ok(level, WakeKind::Wake, &p), Err(Quiet::NotFamily));
            assert_eq!(ok(level, WakeKind::Sos, &p), Err(Quiet::NotFamily));
        }
        assert_eq!(ok(Closeness::Family, WakeKind::Ok, &p), Err(Quiet::Answer));
    }

    #[test]
    fn resent_or_late_wakes_do_not_ring() {
        let p = Past::default();
        assert_eq!(
            decide(Closeness::Family, WakeKind::Wake, false, NOW, NOW, &p),
            Err(Quiet::NotLive)
        );
        assert_eq!(
            decide(
                Closeness::Family,
                WakeKind::Sos,
                true,
                NOW - 5 * MIN - 1,
                NOW,
                &p
            ),
            Err(Quiet::Stale)
        );
        assert_eq!(
            decide(
                Closeness::Family,
                WakeKind::Sos,
                true,
                NOW - 5 * MIN,
                NOW,
                &p
            ),
            Ok(())
        );
        // A sender's clock ahead of ours is not "late"
        assert_eq!(
            decide(Closeness::Family, WakeKind::Wake, true, NOW + MIN, NOW, &p),
            Ok(())
        );
    }

    #[test]
    fn three_wakes_an_hour() {
        let mut p = Past {
            rang_wakes: vec![NOW - 50 * MIN, NOW - 20 * MIN],
            ..Past::default()
        };
        assert_eq!(ok(Closeness::Family, WakeKind::Wake, &p), Ok(()));
        p.rang_wakes.push(NOW - MIN);
        assert_eq!(
            ok(Closeness::Family, WakeKind::Wake, &p),
            Err(Quiet::Hourly)
        );
        // The SOS is not counted against the wakes
        assert_eq!(ok(Closeness::Family, WakeKind::Sos, &p), Ok(()));
        // One left the window
        p.rang_wakes[0] = NOW - 61 * MIN;
        assert_eq!(ok(Closeness::Family, WakeKind::Wake, &p), Ok(()));
    }

    #[test]
    fn ten_minutes_after_a_dismissal() {
        let mut p = Past {
            dismissed_ms: Some(NOW - 9 * MIN),
            ..Past::default()
        };
        assert_eq!(
            ok(Closeness::Family, WakeKind::Wake, &p),
            Err(Quiet::Dismissed)
        );
        assert_eq!(ok(Closeness::Family, WakeKind::Sos, &p), Ok(()));
        p.dismissed_ms = Some(NOW - 10 * MIN);
        assert_eq!(ok(Closeness::Family, WakeKind::Wake, &p), Ok(()));
    }

    #[test]
    fn one_sos_per_two_minutes() {
        let mut p = Past {
            sos_rang_ms: Some(NOW - MIN),
            ..Past::default()
        };
        assert_eq!(
            ok(Closeness::Family, WakeKind::Sos, &p),
            Err(Quiet::SosRecent)
        );
        assert_eq!(ok(Closeness::Family, WakeKind::Wake, &p), Ok(()));
        p.sos_rang_ms = Some(NOW - 2 * MIN);
        assert_eq!(ok(Closeness::Family, WakeKind::Sos, &p), Ok(()));
    }

    fn db() -> Connection {
        let c = Connection::open_in_memory().unwrap();
        c.execute_batch(
            "CREATE TABLE links(link_id BLOB PRIMARY KEY, peer_wake INTEGER NOT NULL DEFAULT 0,
               peer_wake_n INTEGER NOT NULL DEFAULT 0, wake_told INTEGER);
             INSERT INTO links(link_id) VALUES (x'0101010101010101010101010101010101010101010101010101010101010101');",
        )
        .unwrap();
        c.execute_batch(SCHEMA).unwrap();
        c
    }

    #[test]
    fn the_receivers_record_enforces_the_limits() {
        let c = db();
        let link = LinkId([1; 32]);
        let wake = WakeBody {
            kind: WakeKind::Wake,
            reference: None,
        };
        let arrive_at = |i: u8, now: u64| {
            arrive(
                &c,
                &Arrived {
                    link: &link,
                    id: &MessageId([i; 32]),
                    body: &wake,
                    ts: now,
                    now,
                    live: true,
                    level: Closeness::Family,
                },
            )
            .unwrap()
        };
        assert_eq!(arrive_at(1, NOW), Ok(()));
        assert_eq!(arrive_at(2, NOW + MIN), Ok(()));
        assert_eq!(arrive_at(3, NOW + 2 * MIN), Ok(()));
        assert_eq!(arrive_at(4, NOW + 3 * MIN), Err(Quiet::Hourly));
        // A dismissal of a wake that rang starts the ten minutes
        answer(&c, &link, &MessageId([1; 32]), "dismiss", NOW + 61 * MIN).unwrap();
        assert_eq!(arrive_at(5, NOW + 62 * MIN), Err(Quiet::Dismissed));
        assert_eq!(arrive_at(6, NOW + 72 * MIN), Ok(()));
        // Only a wake that rang can be answered
        let e = answer(&c, &link, &MessageId([4; 32]), "ok", NOW + 73 * MIN).unwrap_err();
        assert_eq!(e.code, code::NOT_FOUND);
        let r = ringing(&c, &link, "mum", NOW + 73 * MIN).unwrap();
        assert_eq!(
            r.iter().map(|x| x.id.clone()).collect::<Vec<_>>(),
            vec![data_encoding::HEXLOWER.encode(&[6; 32])]
        );
    }

    #[test]
    fn the_senders_own_count() {
        let c = db();
        let link = LinkId([1; 32]);
        let send = |i: u8, kind, at| {
            record_sent(
                &c,
                &link,
                &MessageId([i; 32]),
                &WakeBody {
                    kind,
                    reference: None,
                },
                at,
            )
            .unwrap()
        };
        assert_eq!(next_times(&c, &link, NOW).unwrap(), (0, 0));
        send(1, WakeKind::Wake, NOW);
        send(2, WakeKind::Wake, NOW + MIN);
        send(3, WakeKind::Sos, NOW + MIN);
        assert_eq!(
            next_times(&c, &link, NOW + MIN).unwrap(),
            (0, NOW + 3 * MIN)
        );
        send(4, WakeKind::Wake, NOW + 2 * MIN);
        assert_eq!(
            next_times(&c, &link, NOW + 2 * MIN).unwrap(),
            (NOW + 60 * MIN, NOW + 3 * MIN)
        );
        assert_eq!(next_times(&c, &link, NOW + 61 * MIN).unwrap(), (0, 0));
    }

    #[test]
    fn the_newest_closeness_message_wins() {
        let c = db();
        let link = LinkId([1; 32]);
        assert!(!peer_wake(&c, &link).unwrap());
        assert!(apply_peer(&c, &link, &ClosenessBody { wake: true }, 5).unwrap());
        assert!(peer_wake(&c, &link).unwrap());
        // An older one (resent out of order) changes nothing
        assert!(!apply_peer(&c, &link, &ClosenessBody { wake: false }, 4).unwrap());
        assert!(peer_wake(&c, &link).unwrap());
        assert!(apply_peer(&c, &link, &ClosenessBody { wake: false }, 6).unwrap());
        assert!(!peer_wake(&c, &link).unwrap());
    }
}
