// SPDX-License-Identifier: AGPL-3.0-only
//! History a contact's device lost comes back only with the owner's consent (D-164 amended 2026-12-07, PROTOCOL §16.6).
//!
//! **The boundary.** A contact's summary (`sync`) proves which prefix of each author's chain its copy holds: its
//! counter for the author and the chain value at that counter equal this side's copy. This side keeps the longest
//! prefix proven so far, per link and author ([`Held`]). A later summary or `want` that asks for messages **inside**
//! that prefix is a *restore*: the device lost its copy (reset, history file gone, a new phone with the old link keys),
//! or someone holding the link keys without the history (a seized phone's receive store) asks for it. Nothing of a
//! restore is resent until the owner allows it. Messages **above** the prefix were never confirmed by the contact
//! (ordinary catch-up, gaps, a message lost in transit) and flow as before, without a prompt.
//!
//! **One gate, both paths.** A summary's resend (`push`) and a `want` by ID go through the same [`Gate`]: while a
//! request waits, or after it was declined, `chain` + `want` get nothing inside the prefix either. A `want` inside it is
//! served without a prompt only for one message at a place this side knows differs (a divergence it recorded, damage
//! the contact reported: the evidence and repair of PROTOCOL §16), at most [`FREE_PER_DAY`] a day.
//!
//! **The request.** One per link, with its count of messages and span of dates; a new one at most once a day per link
//! (a declined one counts), dropped unanswered after a week. The contact is told nothing: it gets the same answers as
//! before, and nothing is resent. A rekey (both owners typed each other's codes, PROTOCOL §17) is the owners' consent
//! already and lets the link restore freely for [`ALLOW_MS`], as `allow` does.

use std::sync::PoisonError;

use antenna_proto::{LinkId, control::RestoreRequest};
use rusqlite::{Connection, OptionalExtension, params};
use serde::{Deserialize, Serialize};

use crate::{
    error::{Error, Result},
    events::NodeEvent,
    node::LinkShared,
    now_ms,
    store::StoredMsg,
};

/// How long an allowed restore (or a rekey) lets the link restore freely.
pub const ALLOW_MS: u64 = 30 * 60 * 1000;
/// An unanswered request is dropped after this.
pub const PENDING_MS: u64 = 7 * 24 * 3600 * 1000;
/// A new request is raised at most this often per link (a declined one counts).
pub const ASK_EVERY_MS: u64 = 24 * 3600 * 1000;
/// Single messages inside the proven prefix a `want` gets without a prompt per day and link (divergence evidence,
/// repair of a damaged copy).
pub const FREE_PER_DAY: u32 = 8;

/// The longest prefix of each author's chain the contact proved holding: this side's messages and its own.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Held {
    /// This side's messages 1…`mine`.
    pub mine: u64,
    /// The contact's own messages 1…`theirs`.
    pub theirs: u64,
}

impl Held {
    /// The prefix for one author.
    pub fn of(&self, author_is_me: bool) -> u64 {
        if author_is_me { self.mine } else { self.theirs }
    }

    /// Set the prefix for one author.
    pub fn set(&mut self, author_is_me: bool, n: u64) {
        if author_is_me {
            self.mine = n;
        } else {
            self.theirs = n;
        }
    }

    /// Take the longer prefix of each author; `true` when one grew.
    pub fn raise(&mut self, other: Held) -> bool {
        let before = *self;
        self.mine = self.mine.max(other.mine);
        self.theirs = self.theirs.max(other.theirs);
        *self != before
    }
}

/// A range of one author's counters, both ends included.
pub type Span = (u64, u64);

/// A contact's open request (stored as JSON).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Pending {
    /// When it first asked, Unix ms.
    pub at_ms: u64,
    /// This side's messages it asks for.
    #[serde(default)]
    pub mine: Option<Span>,
    /// Its own messages it asks for.
    #[serde(default)]
    pub theirs: Option<Span>,
}

/// What [`Gate::ask`] did.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Asked {
    /// A new request: tell the owner.
    Raised,
    /// The open request covers more now: tell the owner again.
    Grew,
    /// Nothing changed for the owner (already covered, or no new request yet: rate limit, declined).
    Quiet,
}

/// A link's restore gate, as stored (`restore_gate`).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Gate {
    /// What the contact proved holding.
    pub held: Held,
    /// The open request.
    pub pending: Option<Pending>,
    /// When a request was last raised or declined, Unix ms.
    pub asked_ms: u64,
    /// Until when the link restores freely (the owner allowed, or a rekey), Unix ms.
    pub allowed_until: u64,
}

impl Gate {
    /// The link's gate (all zero when none is stored: a link from before this gate starts with nothing proven).
    pub fn load(conn: &Connection, link: &LinkId) -> Result<Gate> {
        let row = conn
            .query_row(
                "SELECT held_mine, held_theirs, pending, asked_ms, allowed_until FROM restore_gate
                 WHERE link_id = ?1",
                params![&link.0[..]],
                |r| {
                    Ok((
                        r.get::<_, i64>(0)?,
                        r.get::<_, i64>(1)?,
                        r.get::<_, Option<String>>(2)?,
                        r.get::<_, i64>(3)?,
                        r.get::<_, i64>(4)?,
                    ))
                },
            )
            .optional()?;
        let Some((mine, theirs, pending, asked, until)) = row else {
            return Ok(Gate::default());
        };
        let u = |v: i64| u64::try_from(v).unwrap_or(0);
        Ok(Gate {
            held: Held {
                mine: u(mine),
                theirs: u(theirs),
            },
            pending: pending.and_then(|p| serde_json::from_str(&p).ok()),
            asked_ms: u(asked),
            allowed_until: u(until),
        })
    }

    /// Store the gate.
    pub fn save(&self, conn: &Connection, link: &LinkId) -> Result<()> {
        let i = |v: u64| i64::try_from(v).unwrap_or(i64::MAX);
        let pending = match &self.pending {
            Some(p) => Some(serde_json::to_string(p).map_err(|e| Error::internal(e.to_string()))?),
            None => None,
        };
        conn.execute(
            "INSERT INTO restore_gate(link_id, held_mine, held_theirs, pending, asked_ms, allowed_until)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6)
             ON CONFLICT(link_id) DO UPDATE SET held_mine = ?2, held_theirs = ?3, pending = ?4, asked_ms = ?5,
               allowed_until = ?6",
            params![
                &link.0[..],
                i(self.held.mine),
                i(self.held.theirs),
                pending,
                i(self.asked_ms),
                i(self.allowed_until)
            ],
        )?;
        Ok(())
    }

    /// The owner allowed (or a rekey happened) less than [`ALLOW_MS`] ago.
    pub fn allowed(&self, now: u64) -> bool {
        now < self.allowed_until
    }

    /// Drop a request older than [`PENDING_MS`]; `true` when one went.
    pub fn expire(&mut self, now: u64) -> bool {
        if self
            .pending
            .as_ref()
            .is_some_and(|p| now.saturating_sub(p.at_ms) >= PENDING_MS)
        {
            self.pending = None;
            return true;
        }
        false
    }

    /// The contact asks for `span` of one author's messages inside the proven prefix.
    pub fn ask(&mut self, now: u64, author_is_me: bool, span: Span) -> Asked {
        self.expire(now);
        let raised = if self.pending.is_some() {
            false
        } else if now.saturating_sub(self.asked_ms) < ASK_EVERY_MS {
            return Asked::Quiet;
        } else {
            self.asked_ms = now;
            self.pending = Some(Pending {
                at_ms: now,
                ..Pending::default()
            });
            true
        };
        let Some(p) = &mut self.pending else {
            return Asked::Quiet;
        };
        let slot = if author_is_me {
            &mut p.mine
        } else {
            &mut p.theirs
        };
        let merged = match *slot {
            Some((a, b)) => (a.min(span.0), b.max(span.1)),
            None => span,
        };
        let grew = *slot != Some(merged);
        *slot = Some(merged);
        if raised {
            Asked::Raised
        } else if grew {
            Asked::Grew
        } else {
            Asked::Quiet
        }
    }

    /// The owner allows: the request goes and the link restores freely for [`ALLOW_MS`].
    pub fn allow(&mut self, now: u64) {
        self.pending = None;
        self.allowed_until = now.saturating_add(ALLOW_MS);
    }

    /// The owner declines: the request goes, and a new one comes no sooner than [`ASK_EVERY_MS`].
    pub fn decline(&mut self, now: u64) {
        self.pending = None;
        self.asked_ms = now;
        self.allowed_until = 0;
    }
}

/// The request as the owner sees it: how many messages, from when to when.
pub fn info(
    conn: &Connection,
    link: &LinkId,
    own: &[u8; 32],
    peer: &[u8; 32],
    p: &Pending,
) -> Result<RestoreRequest> {
    let (mut count, mut from, mut to) = (0u64, u64::MAX, 0u64);
    for (author, span) in [(own, p.mine), (peer, p.theirs)] {
        let Some((a, b)) = span else { continue };
        let (n, lo, hi): (i64, Option<i64>, Option<i64>) = conn.query_row(
            "SELECT count(*), min(ts), max(ts) FROM messages WHERE link_id = ?1 AND author = ?2 AND n >= ?3
               AND n <= ?4",
            params![
                &link.0[..],
                &author[..],
                i64::try_from(a).unwrap_or(i64::MAX),
                i64::try_from(b).unwrap_or(i64::MAX)
            ],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )?;
        count += u64::try_from(n).unwrap_or(0);
        if let Some(lo) = lo {
            from = from.min(u64::try_from(lo).unwrap_or(0));
        }
        if let Some(hi) = hi {
            to = to.max(u64::try_from(hi).unwrap_or(0));
        }
    }
    Ok(RestoreRequest {
        count,
        from_ms: if from == u64::MAX { 0 } else { from },
        to_ms: to,
        at_ms: p.at_ms,
        expires_ms: p.at_ms.saturating_add(PENDING_MS),
    })
}

/// A `want`'s messages split by the gate.
#[derive(Debug, Default)]
pub struct WantSplit {
    /// Resent now.
    pub serve: Vec<StoredMsg>,
    /// A restore: held until the owner allows.
    pub restore: Vec<StoredMsg>,
    /// One free message was used.
    pub free_used: bool,
}

/// Split the messages a `want` names. Outside the proven prefix: always served. Inside it: all while restoring is
/// allowed; otherwise a single message at a place in `differs` (author, n), if `free_left`; the rest is a restore.
/// A message without a counter (`n = 0`, written before counters) counts as inside once anything is proven.
pub fn split_want(
    msgs: Vec<StoredMsg>,
    own: &[u8; 32],
    held: Held,
    allowed: bool,
    differs: &[([u8; 32], u64)],
    free_left: bool,
) -> WantSplit {
    let mut out = WantSplit::default();
    let mut inside = Vec::new();
    for m in msgs {
        let had = held.of(m.author == *own);
        if had > 0 && m.n <= had {
            inside.push(m);
        } else {
            out.serve.push(m);
        }
    }
    if allowed {
        out.serve.extend(inside);
        return out;
    }
    if let [m] = inside.as_slice()
        && free_left
        && differs.iter().any(|(a, n)| *a == m.author && *n == m.n)
    {
        out.serve.extend(inside);
        out.free_used = true;
        return out;
    }
    out.restore = inside;
    out
}

/// The hull of the counters of `msgs` written by `author`.
fn span_of(msgs: &[StoredMsg], author: &[u8; 32]) -> Option<Span> {
    msgs.iter()
        .filter(|m| m.author == *author)
        .fold(None, |s, m| match s {
            None => Some((m.n.max(1), m.n.max(1))),
            Some((a, b)) => Some((a.min(m.n.max(1)), b.max(m.n.max(1)))),
        })
}

impl LinkShared {
    /// The open request, as the owner sees it (`contacts`); `None` when there is none or it expired.
    pub(crate) fn restore_request(&self) -> Option<RestoreRequest> {
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        let mut g = Gate::load(db.conn(), &self.link_id).ok()?;
        g.expire(now_ms());
        let p = g.pending?;
        info(
            db.conn(),
            &self.link_id,
            &self.own_root,
            &self.peer_root,
            &p,
        )
        .ok()
    }

    /// Tell the owner's windows about the request (`None`: it went).
    pub(crate) fn emit_restore(&self, request: Option<RestoreRequest>) {
        let _ = self.events.send(NodeEvent::Restore {
            link: self.link_id,
            contact: self.label.clone(),
            request: request.map(Box::new),
        });
    }

    /// The gate over a `want`: what to resend now. A restore inside the proven prefix waits for the owner (the
    /// request is raised or grows); the contact is told nothing.
    pub(crate) fn restore_gate_want(&self, msgs: Vec<StoredMsg>) -> Vec<StoredMsg> {
        let now = now_ms();
        let (split, asked) = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            let mut g = match Gate::load(db.conn(), &self.link_id) {
                Ok(g) => g,
                Err(e) => {
                    tracing::warn!("link {}: restore gate: {e}", self.short());
                    return vec![];
                }
            };
            let mut h = self.hist.lock().unwrap_or_else(PoisonError::into_inner);
            let mut differs = Vec::new();
            if let Some(c) = &h.conflict {
                let author = if c.author_is_me {
                    self.own_root
                } else {
                    self.peer_root
                };
                differs.push((author, c.n));
            }
            if let Some(p) = &h.peer_damage {
                differs.push((p.author, p.n));
            }
            let day = now / (24 * 3600 * 1000);
            if h.restore_free.0 != day {
                h.restore_free = (day, 0);
            }
            let free_left = h.restore_free.1 < FREE_PER_DAY;
            let split = split_want(
                msgs,
                &self.own_root,
                g.held,
                g.allowed(now),
                &differs,
                free_left,
            );
            if split.free_used {
                h.restore_free.1 += 1;
            }
            drop(h);
            let mut asked = Asked::Quiet;
            for (author, is_me) in [(self.own_root, true), (self.peer_root, false)] {
                if let Some(span) = span_of(&split.restore, &author) {
                    asked = match (asked, g.ask(now, is_me, span)) {
                        (Asked::Raised, _) | (_, Asked::Raised) => Asked::Raised,
                        (Asked::Grew, _) | (_, Asked::Grew) => Asked::Grew,
                        _ => Asked::Quiet,
                    };
                }
            }
            let mut info_now = None;
            if !split.restore.is_empty() {
                if let Err(e) = g.save(db.conn(), &self.link_id) {
                    tracing::warn!("link {}: restore gate: {e}", self.short());
                }
                if asked != Asked::Quiet
                    && let Some(p) = &g.pending
                {
                    info_now =
                        info(db.conn(), &self.link_id, &self.own_root, &self.peer_root, p).ok();
                }
            }
            (split, info_now)
        };
        if !split.restore.is_empty() {
            tracing::warn!(
                "link {}: the contact asks for {} message(s) it had confirmed holding: held for the owner",
                self.short(),
                split.restore.len()
            );
        }
        if let Some(r) = asked {
            self.emit_restore(Some(r));
        }
        split.serve
    }

    /// The gate over a summary's resend (inside the caller's DB lock): what the contact had proved holding grows;
    /// a restore moves into `push` while restoring is allowed, otherwise it raises or grows the request. Returns the
    /// request to tell the owner about, if it is new or grew. `restore` is what `compare` found inside the prefix.
    pub(crate) fn restore_gate_summary(
        &self,
        conn: &Connection,
        gate: &mut Gate,
        restore: &mut Vec<([u8; 32], u64, u64)>,
        push: &mut Vec<([u8; 32], u64, u64)>,
    ) -> Option<RestoreRequest> {
        if restore.is_empty() {
            return None;
        }
        let now = now_ms();
        if gate.allowed(now) {
            let mut all = std::mem::take(restore);
            all.append(push);
            *push = all;
            return None;
        }
        let mut asked = Asked::Quiet;
        for (author, from, to) in restore.iter() {
            asked = match (asked, gate.ask(now, *author == self.own_root, (*from, *to))) {
                (Asked::Raised, _) | (_, Asked::Raised) => Asked::Raised,
                (Asked::Grew, _) | (_, Asked::Grew) => Asked::Grew,
                _ => Asked::Quiet,
            };
        }
        tracing::warn!(
            "link {}: the contact's summary asks for messages it had confirmed holding: held for the owner",
            self.short()
        );
        if asked == Asked::Quiet {
            return None;
        }
        let p = gate.pending.as_ref()?;
        info(conn, &self.link_id, &self.own_root, &self.peer_root, p).ok()
    }

    /// A rekey: both owners typed each other's codes (PROTOCOL §17), which is their consent to restore what the
    /// rolled-back side lost.
    pub(crate) fn restore_allow_after_rekey(&self) {
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        let r = Gate::load(db.conn(), &self.link_id).and_then(|mut g| {
            g.allowed_until = now_ms().saturating_add(ALLOW_MS);
            g.save(db.conn(), &self.link_id)
        });
        if let Err(e) = r {
            tracing::warn!("link {}: restore gate: {e}", self.short());
        }
    }

    /// The owner's answer (`restore_answer`). Allowing verifies the link again at once, which resends what the
    /// summary asked for; a `want` asked again within [`ALLOW_MS`] is served.
    pub(crate) fn restore_answer(&self, allow: bool) -> Result<()> {
        let now = now_ms();
        {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            let mut g = Gate::load(db.conn(), &self.link_id)?;
            g.expire(now);
            if g.pending.is_none() {
                return Err(Error::bad_request(
                    "there is no restore request from this contact",
                ));
            }
            if allow {
                g.allow(now);
            } else {
                g.decline(now);
            }
            g.save(db.conn(), &self.link_id)?;
        }
        self.emit_restore(None);
        if allow {
            tracing::info!("link {}: the owner allowed a restore", self.short());
            self.hist
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .synced_conn = None;
            self.sync_requested
                .store(true, std::sync::atomic::Ordering::SeqCst);
            self.kick.notify_one();
        } else {
            tracing::info!("link {}: the owner declined a restore", self.short());
        }
        Ok(())
    }
}
