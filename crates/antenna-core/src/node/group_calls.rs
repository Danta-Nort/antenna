// SPDX-License-Identifier: AGPL-3.0-only
//! What a group call needs from the group (D-202, `docs/proposals/GROUP-CALLS-READY.md`, CONTROL §40; experimental):
//! the current epoch's SFrame keys and the `group` event `epoch` when they change; and the calls themselves (D-210,
//! PROTOCOL §28.11): start, join, leave, the calls of a group, the node's SFU and its join tokens, and the `group`
//! event `call` for every step.
//!
//! Two ways in. The daemon's own call code takes [`Session::group_call_keys`], which holds the SFrame base key
//! (zeroized on drop). The owner's window and the CLI take `group_call_keys` ([`Session::group_call_keys_view`]): the
//! epoch, the members' KIDs and a short check value, never the key. Neither reaches an agent: the command is
//! `Request`-only and the event owner-only (PROTOCOL §28.6).

use std::collections::HashMap;
use std::sync::{Mutex as StdMutex, PoisonError};

use std::sync::Arc;

use antenna_groups::{CallKeys, SframeSuite, calls::KID_EPOCH_BITS};
use antenna_proto::control::{
    GroupCallJoined, GroupCallKeys, GroupCallMember, GroupCallParticipant, GroupCallSfu,
    GroupCallSfuReq, GroupCallStepView, GroupCallView, GroupCallsReply, GroupEventBody,
};
use antenna_proto::group::{GroupId, MemberId};
use antenna_proto::group_call::{CallStep, GroupCall};

use super::groups::GroupWork;
use super::{NodeEvent, Session};
use crate::calls::sfu::Sfu;
use crate::error::{Error, Result};
use crate::groups;
use crate::groups::calls::CallState;
use crate::store::Db;
use antenna_proto::control::code;

fn hex(b: &[u8]) -> String {
    data_encoding::HEXLOWER.encode(b)
}

/// The epoch each group was at when this node last told the owner, so `epoch` comes once per change.
#[derive(Default)]
pub(crate) struct Epochs(StdMutex<HashMap<GroupId, u64>>);

impl Epochs {
    /// Records the group's epoch as read now (`None`: this node is not an active member) and says whether an `epoch`
    /// event is due: only for an epoch other than the one last told. A group this node is out of is forgotten.
    fn note(&self, g: &GroupId, epoch: Option<u64>) -> bool {
        let mut m = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        match epoch {
            Some(e) => m.insert(*g, e) != Some(e),
            None => {
                m.remove(g);
                false
            }
        }
    }
}

/// True for the `group` changes that may come with a new epoch: a commit added or removed someone (`members`), this
/// node joined, or it is out. A role or details change says `members` too; [`Session::group_epoch_check`] tells them
/// apart by the epoch itself.
pub(super) fn may_move_epoch(change: &str) -> bool {
    matches!(change, "members" | "joined" | "left")
}

impl Session {
    /// The call keys of a group's current epoch, with the SFrame base key: for the daemon's own call code only. The
    /// value is good until the next `epoch` event of the group; derive it again then.
    pub(crate) fn group_call_keys(&self, group: &str, suite: Option<u16>) -> Result<CallKeys> {
        let g = self.group_id(group)?;
        let suite = match suite {
            Some(c) => {
                SframeSuite::from_code(c).map_err(|e| Error::new(code::BAD_REQUEST, e.message))?
            }
            None => SframeSuite::DEFAULT,
        };
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        groups::calls::call_keys(&db, &g, suite)
    }

    /// `group_call_keys`: the public part of [`Session::group_call_keys`].
    pub(crate) fn group_call_keys_view(
        &self,
        group: &str,
        suite: Option<u16>,
    ) -> Result<GroupCallKeys> {
        let keys = self.group_call_keys(group, suite)?;
        let fingerprint = keys
            .fingerprint()
            .map_err(|e| Error::internal(format!("call keys: {}", e.code)))?;
        let gid = GroupId(
            keys.group_id
                .as_slice()
                .try_into()
                .map_err(|_| Error::internal("call keys: group id"))?,
        );
        let links = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            groups::members_of(&db, &gid)?
        };
        let own = keys
            .members
            .iter()
            .find(|m| m.index == keys.own_index)
            .map(|m| m.member);
        let members = keys
            .members
            .iter()
            .map(|m| {
                let link = links
                    .iter()
                    .find(|(id, _)| *id == MemberId(m.member))
                    .and_then(|(_, l)| *l);
                GroupCallMember {
                    member_id: hex(&m.member),
                    contact: link.as_ref().and_then(|l| self.member_label(l)),
                    link_id: link.as_ref().map(|l| l.to_hex()),
                    you: Some(m.member) == own,
                    index: m.index,
                    kid: m.kid,
                }
            })
            .collect();
        Ok(GroupCallKeys {
            group_id: hex(&keys.group_id),
            epoch: keys.epoch,
            suite: keys.suite.code(),
            epoch_bits: KID_EPOCH_BITS,
            index_bits: keys.index_bits,
            fingerprint: hex(&fingerprint),
            members,
        })
    }

    /// The epochs of the groups this node is in when the session starts: an `epoch` event then means a change.
    pub(super) fn group_epochs_seed(&self) {
        let list = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            groups::list(&db)
        };
        let Ok(list) = list else { return };
        let mut m = self
            .groups
            .epochs
            .0
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        for g in list {
            if g.status == groups::Status::Member {
                m.insert(g.id, g.epoch);
            }
        }
    }

    /// Sends the `group` event `epoch` when the group's epoch is not the one last told; forgets a group this node is
    /// out of (its `left` event already says that every key of the group is gone).
    pub(super) fn group_epoch_check(&self, g: &GroupId) {
        let epoch = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            groups::calls::active_epoch(&db, g)
        };
        let epoch = match epoch {
            Ok(e) => e,
            Err(e) => {
                tracing::warn!("group: the epoch was not read: {}", e.code);
                return;
            }
        };
        if self.groups.epochs.note(g, epoch) {
            let _ = self.events.send(NodeEvent::Group(Box::new(GroupEventBody {
                group_id: hex(&g.0),
                change: "epoch".into(),
                message: None,
                delivery: None,
                epoch,
                call: None,
                call_step: None,
            })));
        }
    }
}

/// A group call as the owner sees it: participants with their contacts and, when this node holds the group's epoch,
/// their leaf indices (what a device needs to derive their keys, D-202).
pub(super) fn call_view(db: &Db, g: &GroupId, s: &CallState) -> Result<GroupCallView> {
    let links = groups::members_of(db, g)?;
    let me = groups::my_member_id(db, g)?;
    let indices = groups::calls::leaf_indices(db, g)?;
    let participants = s
        .participants
        .iter()
        .map(|p| {
            let link = links
                .iter()
                .find(|(m, _)| *m == p.member)
                .and_then(|(_, l)| *l);
            GroupCallParticipant {
                member_id: hex(&p.member.0),
                contact: link.as_ref().and_then(|l| db.link(l).ok().map(|r| r.label)),
                link_id: link.as_ref().map(|l| l.to_hex()),
                you: Some(p.member) == me,
                sid: p.sid.clone(),
                ctx: p.ctx,
                index: indices
                    .iter()
                    .find(|(m, _)| *m == p.member)
                    .map(|(_, i)| *i),
                joined_at: p.joined_ms,
            }
        })
        .collect();
    Ok(GroupCallView {
        group_id: hex(&g.0),
        call_id: hex(&s.call),
        started_by: s.started_by.map(|m| hex(&m.0)),
        started_at: s.started_ms,
        video: s.video,
        sfu: s.sfu.clone(),
        room: GroupCall::room(&s.call),
        running: s.running(),
        participants,
    })
}

/// The `group` event `call` for one step of a call (this node's or a member's), with the call as it is after it.
pub(super) fn call_event(
    db: &Db,
    g: &GroupId,
    author: &MemberId,
    c: &GroupCall,
    now: u64,
) -> Result<GroupEventBody> {
    let state = groups::calls::calls(db, g, now)?
        .into_iter()
        .find(|s| s.call == c.call)
        .unwrap_or(CallState {
            call: c.call,
            started_by: None,
            started_ms: now,
            last_ms: now,
            video: c.video,
            sfu: None,
            participants: Vec::new(),
        });
    let link = groups::members_of(db, g)?
        .into_iter()
        .find(|(m, _)| m == author)
        .and_then(|(_, l)| l);
    let me = groups::my_member_id(db, g)?;
    Ok(GroupEventBody {
        group_id: hex(&g.0),
        change: "call".into(),
        message: None,
        delivery: None,
        epoch: None,
        call: Some(call_view(db, g, &state)?),
        call_step: Some(GroupCallStepView {
            step: match c.step {
                CallStep::Start => "start",
                CallStep::Join => "join",
                CallStep::Leave => "leave",
            }
            .into(),
            member_id: hex(&author.0),
            contact: link.as_ref().and_then(|l| db.link(l).ok().map(|r| r.label)),
            you: Some(*author) == me,
        }),
    })
}

impl Session {
    /// `group_call_sfu`: sets or removes the node's SFU, or says whether one is set. The URL, key and secret go into
    /// the encrypted store and are never returned.
    pub(crate) fn group_call_sfu(&self, r: GroupCallSfuReq) -> Result<GroupCallSfu> {
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        match (r.url, r.key, r.secret, r.remove) {
            (None, None, None, true) => Sfu::remove(&db)?,
            (Some(url), Some(key), Some(secret), false) => {
                Sfu::new(&url, &key, &secret)?.save(&db)?
            }
            (None, None, None, false) => {}
            _ => {
                return Err(Error::bad_request(
                    "give the SFU's url, key and secret together, or remove: true alone",
                ));
            }
        }
        Ok(GroupCallSfu {
            sfu: Sfu::load(&db)?.is_some(),
        })
    }

    /// The node's SFU, `unavailable` without one.
    fn group_call_sfu_needed(&self) -> Result<Sfu> {
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        Sfu::load(&db)?.ok_or_else(|| {
            Error::new(
                code::UNAVAILABLE,
                "this device has no server for group calls (group_call_sfu)",
            )
        })
    }

    /// `group_call_start`: a new call of the group on this node's SFU; the members' devices ring.
    pub(crate) fn group_call_start(
        self: &Arc<Self>,
        group: &str,
        video: bool,
    ) -> Result<GroupCallJoined> {
        let g = self.group_id(group)?;
        let sfu = self.group_call_sfu_needed()?;
        let now = crate::now_ms();
        let (c, outs, joined) = {
            let mut db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            let (c, _, outs) = groups::calls::start(&mut db, &g, &sfu.url, video, now)?;
            let joined = self.group_call_joined(&db, &g, &c, &sfu, now)?;
            (c, outs, joined)
        };
        self.group_out(outs);
        self.group_call_event_own(&g, &c, now);
        let mut joined = joined;
        joined.ice_servers = self.group_call_relays(now);
        Ok(joined)
    }

    /// `group_call_join`: joins a running call; this node's SFU must be the call's.
    pub(crate) fn group_call_join(
        self: &Arc<Self>,
        group: &str,
        call: &str,
    ) -> Result<GroupCallJoined> {
        let g = self.group_id(group)?;
        let id = groups::calls::call_id(call)?;
        let sfu = self.group_call_sfu_needed()?;
        let now = crate::now_ms();
        let (c, outs, joined) = {
            let mut db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            let running = groups::calls::running(&db, &g, &id, now)?
                .ok_or_else(|| Error::new(code::NOT_FOUND, "no such call running in this group"))?;
            // A token of another SFU would be refused there: say so before anything goes to the members
            if running.sfu.as_deref() != Some(sfu.url.as_str()) {
                return Err(Error::new(
                    code::UNAVAILABLE,
                    "this call runs on a server for group calls this device has no access to",
                ));
            }
            let (c, _, _, outs) = groups::calls::join(&mut db, &g, &id, now)?;
            let joined = self.group_call_joined(&db, &g, &c, &sfu, now)?;
            (c, outs, joined)
        };
        self.group_out(outs);
        self.group_call_event_own(&g, &c, now);
        let mut joined = joined;
        joined.ice_servers = self.group_call_relays(now);
        Ok(joined)
    }

    /// `group_call_leave`.
    pub(crate) fn group_call_leave(self: &Arc<Self>, group: &str, call: &str) -> Result<()> {
        let g = self.group_id(group)?;
        let id = groups::calls::call_id(call)?;
        let now = crate::now_ms();
        let outs = {
            let mut db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            groups::calls::leave(&mut db, &g, &id, now)?.1
        };
        self.group_out(outs);
        let c = GroupCall {
            call: id,
            step: CallStep::Leave,
            sfu: None,
            sid: None,
            ctx: None,
            video: false,
        };
        self.group_call_event_own(&g, &c, now);
        Ok(())
    }

    /// `group_calls`.
    pub(crate) fn group_calls(&self, group: &str) -> Result<GroupCallsReply> {
        let g = self.group_id(group)?;
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        let calls = groups::calls::calls(&db, &g, crate::now_ms())?
            .iter()
            .map(|s| call_view(&db, &g, s))
            .collect::<Result<_>>()?;
        Ok(GroupCallsReply {
            group_id: hex(&g.0),
            calls,
        })
    }

    fn group_call_joined(
        &self,
        db: &Db,
        g: &GroupId,
        c: &GroupCall,
        sfu: &Sfu,
        now: u64,
    ) -> Result<GroupCallJoined> {
        let (Some(sid), Some(ctx)) = (c.sid.clone(), c.ctx) else {
            return Err(Error::internal("a join without its identity"));
        };
        let state = groups::calls::running(db, g, &c.call, now)?
            .ok_or_else(|| Error::internal("the call just joined is not running"))?;
        let (token, token_expires) = sfu.token(&GroupCall::room(&c.call), &sid, now / 1000)?;
        Ok(GroupCallJoined {
            call: call_view(db, g, &state)?,
            identity: sid,
            ctx,
            token,
            token_expires,
            ice_servers: Vec::new(),
        })
    }

    /// TURN tickets to reach the SFU through a relay: this node's own relays and those shared for any call by contacts
    /// at level 3 or above (no contact's link-scoped grant: the SFU is not that contact's call).
    fn group_call_relays(&self, now: u64) -> Vec<antenna_proto::call::RelayTicket> {
        match self.grants() {
            Ok(g) => g.tickets("", now / 1000, |h| self.level_of_hex(h)),
            Err(e) => {
                tracing::warn!("group call: no relay tickets: {}", e.code);
                Vec::new()
            }
        }
    }

    fn group_call_event_own(&self, g: &GroupId, c: &GroupCall, now: u64) {
        let e = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            groups::my_member_id(&db, g)
                .and_then(|me| me.ok_or_else(|| Error::internal("no member ID")))
                .and_then(|me| call_event(&db, g, &me, c, now))
        };
        match e {
            Ok(e) => {
                let _ = self.events.send(NodeEvent::Group(Box::new(e)));
            }
            Err(e) => tracing::warn!("group call: no event: {}", e.code),
        }
    }
}

impl super::Node {
    /// The SFrame key of one group-call participant's KID in the group's current epoch (D-202, D-210): for the media
    /// stack that runs in this same process (the phone app's frame cryptor, D-203). The control socket has no
    /// command for it, and `antennad` never calls it. The caller keeps the key only as long as the epoch lasts.
    pub async fn group_call_frame_key(
        &self,
        group: &str,
        epoch: u64,
        index: u32,
        ctx: u64,
    ) -> Result<zeroize::Zeroizing<Vec<u8>>> {
        let s = self.session().await?;
        let g = s.group_id(group)?;
        let db = s.db.lock().unwrap_or_else(PoisonError::into_inner);
        groups::calls::frame_key(&db, &g, epoch, index, ctx, SframeSuite::DEFAULT)
    }
}

/// Asks the session to check a group's epoch after a `group` event that may have moved it.
pub(super) fn after_event(
    tx: &tokio::sync::mpsc::UnboundedSender<GroupWork>,
    g: &GroupId,
    change: &str,
) {
    if may_move_epoch(change) {
        let _ = tx.send(GroupWork::Epoch(*g));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// One `epoch` event per epoch: a `members` event from a role change reads the same epoch and tells nothing.
    #[test]
    fn an_epoch_is_told_once_and_a_group_left_is_forgotten() {
        let e = Epochs::default();
        let (g, h) = (GroupId([1; 32]), GroupId([2; 32]));
        assert!(e.note(&g, Some(1)), "first seen");
        assert!(!e.note(&g, Some(1)), "the same epoch again");
        assert!(e.note(&g, Some(2)), "a commit");
        assert!(e.note(&h, Some(2)), "groups are apart");
        assert!(!e.note(&g, None), "out: nothing told");
        assert!(
            e.note(&g, Some(2)),
            "forgotten, so told again after a rejoin"
        );
    }

    #[test]
    fn only_membership_changes_ask_for_the_check() {
        for c in ["members", "joined", "left"] {
            assert!(may_move_epoch(c), "{c}");
        }
        for c in [
            "message", "delivery", "details", "invited", "declined", "epoch",
        ] {
            assert!(!may_move_epoch(c), "{c}");
        }
    }
}
