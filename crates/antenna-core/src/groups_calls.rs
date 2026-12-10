// SPDX-License-Identifier: AGPL-3.0-only
//! A group's calls (D-202, D-210, `docs/proposals/GROUP-CALLS-READY.md`, PROTOCOL §28.11; experimental).
//!
//! The keys: the SFrame keys of the current MLS epoch (RFC 9605 §5.2, `antenna_groups::calls`) read from the stored
//! group state. Nothing is stored or sent: the keys are derived again from the epoch's exporter whenever they are asked
//! for, so they live only as long as the caller keeps them.
//!
//! The calls: a `call` group message starts, joins or leaves a call. Nothing else is stored: who is in which call is
//! read again from the stored `call` messages of the last [`CALL_STALE_MS`], so a node that restarts mid-call knows the
//! same as before, and a member removed from the group drops out of its calls with the commit.

use std::collections::BTreeMap;

use antenna_groups::{CallKeys, SframeSuite};
use antenna_proto::MessageId;
use antenna_proto::control::code;
use antenna_proto::group::{
    GroupBody, GroupEnvelope, GroupEnvelopeCore, GroupId, GroupMessageType, MemberId,
};
use antenna_proto::group_call::{
    CALL_ID_LEN, CALL_STALE_MS, CallStep, FEATURE_GROUPS_CALL, GroupCall, MAX_CTX, MAX_GROUP_CALL,
};
use rusqlite::params;

use super::{Out, Status, engine, load_group, members, row, send};
use crate::error::{Error, Result};
use crate::store::Db;

/// The call keys of the group's current epoch. `read_only` when this node left or was removed (it holds no key of
/// the epochs after), `forbidden` before it joined, `not_found` for an unknown group.
pub fn call_keys(db: &Db, g: &GroupId, suite: SframeSuite) -> Result<CallKeys> {
    let (_, group) = load_group(db.conn(), g)?;
    group.call_keys(suite).map_err(engine)
}

/// The group's current epoch when this node is an active member of it, otherwise `None`.
pub fn active_epoch(db: &Db, g: &GroupId) -> Result<Option<u64>> {
    match row(db.conn(), g)? {
        Some(r) if r.status == Status::Member => {
            let (_, group) = load_group(db.conn(), g)?;
            Ok(group.is_active().then(|| group.epoch()))
        }
        _ => Ok(None),
    }
}

/// The SFrame key (`sframe_key`, RFC 9605 §4.4.2) of one participant's KID in the group's current epoch: the member at
/// leaf `index` with KID context `ctx` (D-202, D-210). For the media stack in the process that holds the MLS state
/// only (D-203): the phone's frame cryptor gets it in process, never over the control socket. `bad_request` when the
/// group is no longer at `epoch` (the caller's view is stale: it reads the call again), `not_found` for an index that
/// is no member's in this epoch, `read_only` once this node is out.
pub fn frame_key(
    db: &Db,
    g: &GroupId,
    epoch: u64,
    index: u32,
    ctx: u64,
    suite: SframeSuite,
) -> Result<zeroize::Zeroizing<Vec<u8>>> {
    let keys = call_keys(db, g, suite)?;
    if keys.epoch != epoch {
        return Err(Error::new(
            code::BAD_REQUEST,
            format!("the group is at epoch {} now", keys.epoch),
        ));
    }
    if !keys.members.iter().any(|m| m.index == index) {
        return Err(Error::new(
            code::NOT_FOUND,
            "no member at that leaf in this epoch",
        ));
    }
    if ctx > MAX_CTX {
        return Err(Error::bad_request("a KID context is at most 31 bits"));
    }
    let kid = keys.kid(index, ctx).map_err(engine)?;
    Ok(keys.sender_keys(kid).map_err(engine)?.key)
}

/// The members' MLS leaf indices in the group's current epoch; empty when this node is not an active member. Read
/// through the call keys, whose base key is dropped (and zeroized) at once.
pub fn leaf_indices(db: &Db, g: &GroupId) -> Result<Vec<(MemberId, u32)>> {
    if active_epoch(db, g)?.is_none() {
        return Ok(Vec::new());
    }
    let keys = call_keys(db, g, SframeSuite::DEFAULT)?;
    Ok(keys
        .members
        .iter()
        .map(|m| (MemberId(m.member), m.index))
        .collect())
}

/// One participant of a group call, as its last `start` or `join` named it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Participant {
    /// The member.
    pub member: MemberId,
    /// Its SFU identity for this join.
    pub sid: String,
    /// Its KID context for this join (RFC 9605 §5.2).
    pub ctx: u64,
    /// When it joined (the author's clock, never later than this node's).
    pub joined_ms: u64,
}

/// A group call this node knows of.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CallState {
    /// The call's ID.
    pub call: [u8; CALL_ID_LEN],
    /// Who started it; `None` while only joins of it have arrived (a `start` comes later on another path).
    pub started_by: Option<MemberId>,
    /// When it started (the starter's clock, never later than this node's).
    pub started_ms: u64,
    /// Its last step.
    pub last_ms: u64,
    /// A video call.
    pub video: bool,
    /// The SFU every participant connects to (from the `start`).
    pub sfu: Option<String>,
    /// Who is in it now, in the order they came; only current members of the group.
    pub participants: Vec<Participant>,
}

impl CallState {
    /// The call is running: started, someone in it.
    pub fn running(&self) -> bool {
        self.sfu.is_some() && !self.participants.is_empty()
    }
}

/// The calls of the group with a step in the last [`CALL_STALE_MS`] before `now` (Unix ms), oldest start first,
/// folded from the stored `call` messages in the group's order. Ended calls are included (`running() == false`).
pub fn calls(db: &Db, g: &GroupId, now: u64) -> Result<Vec<CallState>> {
    let conn = db.conn();
    let current = match row(conn, g)? {
        Some(r) if r.status == Status::Member => {
            let (_, group) = load_group(conn, g)?;
            if group.is_active() {
                members(&group)
            } else {
                Vec::new()
            }
        }
        _ => Vec::new(),
    };
    let since = now.saturating_sub(CALL_STALE_MS);
    let mut st = conn.prepare(
        "SELECT envelope FROM group_messages WHERE group_id = ?1 AND kind = 'call' AND ts >= ?2
         ORDER BY lamport ASC, seq ASC",
    )?;
    let envs: Vec<Vec<u8>> = st
        .query_map(
            params![&g.0[..], i64::try_from(since).unwrap_or(i64::MAX)],
            |r| r.get(0),
        )?
        .collect::<rusqlite::Result<_>>()?;
    let mut by_id: BTreeMap<[u8; CALL_ID_LEN], CallState> = BTreeMap::new();
    for e in envs {
        let env: GroupEnvelope = antenna_proto::from_cbor(&e)?;
        let core: GroupEnvelopeCore = antenna_proto::from_cbor(&env.core)?;
        let GroupBody::Call(c) = core.body else {
            continue;
        };
        let ts = core.ts.min(now);
        let s = by_id.entry(c.call).or_insert_with(|| CallState {
            call: c.call,
            started_by: None,
            started_ms: ts,
            last_ms: ts,
            video: false,
            sfu: None,
            participants: Vec::new(),
        });
        s.last_ms = s.last_ms.max(ts);
        s.participants.retain(|p| p.member != core.author);
        match c.step {
            CallStep::Start => {
                // The first start of a call ID counts; another member's "start" of the same ID is a join
                if s.started_by.is_none() {
                    s.started_by = Some(core.author);
                    s.started_ms = ts;
                    s.video = c.video;
                    s.sfu = c.sfu.clone();
                }
            }
            CallStep::Join | CallStep::Leave => {}
        }
        if let (CallStep::Start | CallStep::Join, Some(sid), Some(ctx)) = (c.step, c.sid, c.ctx) {
            s.participants.push(Participant {
                member: core.author,
                sid,
                ctx,
                joined_ms: ts,
            });
        }
    }
    let mut out: Vec<CallState> = by_id
        .into_values()
        .map(|mut s| {
            // A member removed from the group is out of its calls (it holds no key of the epochs after)
            s.participants.retain(|p| current.contains(&p.member));
            s
        })
        .collect();
    out.sort_by_key(|s| (s.started_ms, s.call));
    Ok(out)
}

/// The running call of the group with this ID.
pub fn running(
    db: &Db,
    g: &GroupId,
    call: &[u8; CALL_ID_LEN],
    now: u64,
) -> Result<Option<CallState>> {
    Ok(calls(db, g, now)?
        .into_iter()
        .find(|s| &s.call == call && s.running()))
}

/// The call already holds [`MAX_GROUP_CALL`] people other than `me` (a rejoin of `me` takes no new place).
pub fn full(state: &CallState, me: &MemberId) -> bool {
    state
        .participants
        .iter()
        .filter(|p| p.member != *me)
        .count()
        >= MAX_GROUP_CALL
}

/// A fresh KID context for one join: random, 1…[`MAX_CTX`].
pub fn fresh_ctx() -> u64 {
    let r = u64::from(u32::from_le_bytes(antenna_files::crypt::random_bytes::<4>())) & MAX_CTX;
    r.max(1)
}

/// A fresh SFU identity for one join: 8 random bytes in hex.
pub fn fresh_sid() -> String {
    data_encoding::HEXLOWER.encode(&antenna_files::crypt::random_bytes::<8>())
}

fn must_be_member(db: &Db, g: &GroupId) -> Result<MemberId> {
    match row(db.conn(), g)? {
        Some(r) if r.status == Status::Member => {
            let (_, group) = load_group(db.conn(), g)?;
            if !group.is_active() {
                return Err(Error::new(code::READ_ONLY, "not a member any more"));
            }
            Ok(MemberId(group.member_id()))
        }
        Some(r) if r.status == Status::Left => {
            Err(Error::new(code::READ_ONLY, "not a member any more"))
        }
        Some(_) => Err(Error::new(
            code::FORBIDDEN,
            "not a member of this group yet",
        )),
        None => Err(Error::new(code::NOT_FOUND, "no such group")),
    }
}

/// This node starts a call of the group on `sfu` (PROTOCOL §28.11): only an active member, and only while no call of
/// the group is running (`busy`: join that one). The frame goes only to members whose node lists `groups-call/1`.
pub fn start(
    db: &mut Db,
    g: &GroupId,
    sfu: &str,
    video: bool,
    now: u64,
) -> Result<(GroupCall, MessageId, Vec<Out>)> {
    must_be_member(db, g)?;
    if calls(db, g, now)?.iter().any(CallState::running) {
        return Err(Error::new(
            code::BUSY,
            "a call of this group is running: join it",
        ));
    }
    let call = GroupCall {
        call: antenna_files::crypt::random_bytes::<CALL_ID_LEN>(),
        step: CallStep::Start,
        sfu: Some(sfu.to_owned()),
        sid: Some(fresh_sid()),
        ctx: Some(fresh_ctx()),
        video,
    };
    if !call.valid() {
        return Err(Error::bad_request(
            "the SFU's URL must be wss:// with a host name (and an optional port and path)",
        ));
    }
    let (id, out) = step(db, g, &call)?;
    Ok((call, id, out))
}

/// This node joins a running call of the group (again, with a new identity and context after a reconnect): only an
/// active member, only a running call (`not_found`), at most [`MAX_GROUP_CALL`] participants (`busy`).
pub fn join(
    db: &mut Db,
    g: &GroupId,
    call: &[u8; CALL_ID_LEN],
    now: u64,
) -> Result<(GroupCall, CallState, MessageId, Vec<Out>)> {
    let me = must_be_member(db, g)?;
    let state = running(db, g, call, now)?
        .ok_or_else(|| Error::new(code::NOT_FOUND, "no such call running in this group"))?;
    if full(&state, &me) {
        return Err(Error::new(
            code::BUSY,
            format!("a group call takes at most {MAX_GROUP_CALL} people"),
        ));
    }
    let c = GroupCall {
        call: *call,
        step: CallStep::Join,
        sfu: None,
        sid: Some(fresh_sid()),
        ctx: Some(fresh_ctx()),
        video: false,
    };
    let (id, out) = step(db, g, &c)?;
    Ok((c, state, id, out))
}

/// This node leaves a call of the group. `not_found` when it is not in a call of that ID.
pub fn leave(
    db: &mut Db,
    g: &GroupId,
    call: &[u8; CALL_ID_LEN],
    now: u64,
) -> Result<(MessageId, Vec<Out>)> {
    let me = must_be_member(db, g)?;
    let inside = calls(db, g, now)?
        .iter()
        .any(|s| &s.call == call && s.participants.iter().any(|p| p.member == me));
    if !inside {
        return Err(Error::new(
            code::NOT_FOUND,
            "this device is not in that call",
        ));
    }
    step(
        db,
        g,
        &GroupCall {
            call: *call,
            step: CallStep::Leave,
            sfu: None,
            sid: None,
            ctx: None,
            video: false,
        },
    )
}

fn step(db: &mut Db, g: &GroupId, c: &GroupCall) -> Result<(MessageId, Vec<Out>)> {
    send(
        db,
        g,
        GroupMessageType::Call,
        GroupBody::Call(c.clone()),
        Some(FEATURE_GROUPS_CALL),
    )
}

/// Parses a call ID given in hex.
pub fn call_id(s: &str) -> Result<[u8; CALL_ID_LEN]> {
    data_encoding::HEXLOWER_PERMISSIVE
        .decode(s.trim().as_bytes())
        .ok()
        .and_then(|b| <[u8; CALL_ID_LEN]>::try_from(b).ok())
        .ok_or_else(|| Error::bad_request("a call ID is 32 hex characters"))
}
