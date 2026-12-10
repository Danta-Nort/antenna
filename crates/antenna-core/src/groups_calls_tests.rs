// SPDX-License-Identifier: AGPL-3.0-only
//! Group calls (PROTOCOL §28.11, D-210) on the three nodes of `groups_tests`: Alice is the sequencer with links to Bob
//! and Carol, who have no link with each other.

use super::calls::{self, CallState};
use super::tests::{L_AB, L_AC, Net};
use super::*;
use antenna_proto::group_call::{CallStep, GroupCall, MAX_GROUP_CALL};

const SFU: &str = "wss://sfu.example.com";

fn member(net: &Net, n: usize, g: &GroupId) -> MemberId {
    my_member_id(&net.dbs[n], g).expect("id").expect("id")
}

fn now() -> u64 {
    crate::now_ms()
}

fn running_at(net: &Net, n: usize, g: &GroupId) -> Vec<CallState> {
    calls::calls(&net.dbs[n], g, now())
        .expect("calls")
        .into_iter()
        .filter(CallState::running)
        .collect()
}

fn frames(outs: &[Out], link: &LinkId) -> Vec<GroupFrame> {
    outs.iter()
        .filter_map(|o| match o {
            Out::Frame { link: l, frame } if l == link => Some(frame.clone()),
            _ => None,
        })
        .collect()
}

#[test]
fn a_call_starts_rings_everyone_fills_and_ends_when_the_last_one_leaves() {
    let mut net = Net::new();
    let g = net.family();
    let (alice, bob, carol) = (
        member(&net, 0, &g),
        member(&net, 1, &g),
        member(&net, 2, &g),
    );
    // Bob starts: Carol hears of it through Alice, the sequencer (Bob and Carol share no link)
    let (c, _, outs) = calls::start(&mut net.dbs[1], &g, SFU, true, now()).expect("start");
    net.run(1, outs);
    for n in 0..3 {
        let r = running_at(&net, n, &g);
        assert_eq!(r.len(), 1, "node {n}");
        assert_eq!(r[0].call, c.call);
        assert_eq!(r[0].started_by, Some(bob));
        assert_eq!(r[0].sfu.as_deref(), Some(SFU));
        assert!(r[0].video);
        assert_eq!(r[0].participants.len(), 1);
        assert_eq!(r[0].participants[0].member, bob);
        assert_eq!(Some(r[0].participants[0].ctx), c.ctx);
    }
    // A second start while it runs: join that one
    let err = calls::start(&mut net.dbs[2], &g, SFU, false, now()).expect_err("busy");
    assert_eq!(err.code, code::BUSY);

    let (ja, ..) = calls::join(&mut net.dbs[0], &g, &c.call, now())
        .map(|(c, _, id, o)| {
            net.run(0, o);
            (c, id)
        })
        .expect("alice joins");
    let (jc, _, _, outs) = calls::join(&mut net.dbs[2], &g, &c.call, now()).expect("carol joins");
    net.run(2, outs);
    for n in 0..3 {
        let r = running_at(&net, n, &g);
        let who: Vec<MemberId> = r[0].participants.iter().map(|p| p.member).collect();
        assert_eq!(who, vec![bob, alice, carol], "node {n}");
    }
    // Every join has its own context and identity: no two senders share a key in this epoch
    let ctxs = [c.ctx, ja.ctx, jc.ctx];
    assert!(ctxs[0] != ctxs[1] && ctxs[1] != ctxs[2] && ctxs[0] != ctxs[2]);
    assert_ne!(c.sid, ja.sid);

    // Carol rejoins (a reconnect): one entry, a new context
    let (jc2, _, _, outs) = calls::join(&mut net.dbs[2], &g, &c.call, now()).expect("rejoin");
    net.run(2, outs);
    let r = running_at(&net, 0, &g);
    assert_eq!(r[0].participants.len(), 3);
    let carol_now = r[0]
        .participants
        .iter()
        .find(|p| p.member == carol)
        .expect("carol");
    assert_eq!(Some(carol_now.ctx), jc2.ctx);

    for n in [1, 0, 2] {
        let (_, outs) = calls::leave(&mut net.dbs[n], &g, &c.call, now()).expect("leave");
        net.run(n, outs);
    }
    for n in 0..3 {
        assert!(running_at(&net, n, &g).is_empty(), "ended at {n}");
        let all = calls::calls(&net.dbs[n], &g, now()).expect("calls");
        assert_eq!(all.len(), 1, "an ended call is listed as ended");
        assert!(!all[0].running());
    }
    // Ended: nobody joins it, nobody leaves it twice; a new call may start
    assert_eq!(
        calls::join(&mut net.dbs[0], &g, &c.call, now())
            .expect_err("ended")
            .code,
        code::NOT_FOUND
    );
    assert_eq!(
        calls::leave(&mut net.dbs[0], &g, &c.call, now())
            .expect_err("not in it")
            .code,
        code::NOT_FOUND
    );
    calls::start(&mut net.dbs[0], &g, SFU, false, now()).expect("a new call");
    // Call steps are not messages: the conversation shows none of them
    for n in 0..3 {
        assert!(
            messages(&net.dbs[n], &g, 50)
                .expect("messages")
                .iter()
                .all(|m| !matches!(m.body, GroupBody::Call(_))),
            "node {n}"
        );
    }
}

#[test]
fn a_call_takes_at_most_four_people() {
    assert_eq!(MAX_GROUP_CALL, 4);
    let p = |b: u8| calls::Participant {
        member: MemberId([b; 32]),
        sid: format!("{b:016x}"),
        ctx: u64::from(b),
        joined_ms: 0,
    };
    let mut s = CallState {
        call: [1; 16],
        started_by: Some(MemberId([1; 32])),
        started_ms: 0,
        last_ms: 0,
        video: false,
        sfu: Some(SFU.into()),
        participants: (1..=3).map(p).collect(),
    };
    let fifth = MemberId([9; 32]);
    assert!(!calls::full(&s, &fifth), "three in it: a fourth comes in");
    s.participants.push(p(4));
    assert!(calls::full(&s, &fifth), "four in it: a fifth is refused");
    assert!(
        !calls::full(&s, &MemberId([4; 32])),
        "one of the four rejoins"
    );
}

#[test]
fn only_a_member_starts_or_joins_and_a_removed_member_drops_out_of_the_call() {
    let mut net = Net::new();
    let g = net.family();
    let carol = member(&net, 2, &g);
    let (c, _, outs) = calls::start(&mut net.dbs[0], &g, SFU, false, now()).expect("start");
    net.run(0, outs);
    let (_, _, _, outs) = calls::join(&mut net.dbs[2], &g, &c.call, now()).expect("carol joins");
    net.run(2, outs);
    assert_eq!(running_at(&net, 0, &g)[0].participants.len(), 2);

    // Alice removes Carol: Carol is out of the call on every remaining node, and her node can neither join nor start
    let outs = remove(&mut net.dbs[0], &g, &carol).expect("remove");
    net.run(0, outs);
    for n in [0, 1] {
        let r = running_at(&net, n, &g);
        assert!(
            r.iter()
                .all(|s| s.participants.iter().all(|p| p.member != carol)),
            "node {n}: {r:?}"
        );
    }
    assert_eq!(
        calls::join(&mut net.dbs[2], &g, &c.call, now())
            .expect_err("removed")
            .code,
        code::READ_ONLY
    );
    assert_eq!(
        calls::start(&mut net.dbs[2], &g, SFU, false, now())
            .expect_err("removed")
            .code,
        code::READ_ONLY
    );
}

/// The membership check on arrival: Carol writes a join in the epoch she still holds; Alice, the sequencer, takes it
/// and passes it on to Bob, but Bob gets the pass-on only after Alice's commit that removed Carol (the frames of two
/// paths cross). Bob can still read the frame (MLS keeps a few past epochs); the group's own rule refuses a message
/// from a member removed since its epoch (`forbidden`), so nothing is stored and Carol is not in the call.
#[test]
fn a_step_from_someone_removed_since_is_refused() {
    let mut net = Net::new();
    let g = net.family();
    let carol = member(&net, 2, &g);
    let (c, _, outs) = calls::start(&mut net.dbs[0], &g, SFU, false, now()).expect("start");
    net.run(0, outs);
    let (_, outs) = send(
        &mut net.dbs[2],
        &g,
        GroupMessageType::Call,
        GroupBody::Call(GroupCall {
            call: c.call,
            step: CallStep::Join,
            sfu: None,
            sid: Some("00112233aabbccdd".into()),
            ctx: Some(9),
            video: false,
        }),
        None,
    )
    .expect("written");
    let to_alice = frames(&outs, &L_AC);
    assert_eq!(to_alice.len(), 1);
    let (_, passed_on) = on_frame(&mut net.dbs[0], &L_AC, &to_alice[0]).expect("alice takes it");
    let to_bob = frames(&passed_on, &L_AB);
    assert_eq!(to_bob.len(), 1, "alice passes Carol's frame on to Bob");
    let outs = remove(&mut net.dbs[0], &g, &carol).expect("remove");
    net.run(0, outs);
    assert_eq!(
        list(&net.dbs[1]).expect("list")[0].members,
        2,
        "bob applied the removal"
    );
    let err = on_frame(&mut net.dbs[1], &L_AB, &to_bob[0]).expect_err("refused");
    assert_eq!(err.code, code::FORBIDDEN, "{err:?}");
    let r = calls::calls(&net.dbs[1], &g, now()).expect("calls");
    assert!(r[0].participants.iter().all(|p| p.member != carol), "{r:?}");
}

/// The receiving side checks what a modified node would not: a step with fields its kind must not carry is refused
/// before anything is stored.
#[test]
fn a_malformed_step_is_refused() {
    let mut net = Net::new();
    let g = net.family();
    let err = send(
        &mut net.dbs[1],
        &g,
        GroupMessageType::Call,
        GroupBody::Call(GroupCall {
            call: [1; 16],
            step: CallStep::Leave,
            sfu: Some(SFU.into()),
            sid: None,
            ctx: None,
            video: false,
        }),
        None,
    )
    .expect_err("own check");
    assert_eq!(err.code, code::BAD_REQUEST);
}

/// The key a phone's frame cryptor gets in process (D-203, D-210): every member derives the same key for one
/// participant's KID; another context (another join) or another member is another key; a stale epoch, a leaf nobody
/// holds and a node that is out get none.
#[test]
fn every_member_derives_the_same_frame_key_for_one_join_and_no_other() {
    use antenna_groups::SframeSuite;
    let mut net = Net::new();
    let g = net.family();
    let keys = calls::call_keys(&net.dbs[0], &g, SframeSuite::DEFAULT).expect("keys");
    let epoch = keys.epoch;
    let bob_at = keys
        .members
        .iter()
        .find(|m| MemberId(m.member) == member(&net, 1, &g))
        .expect("bob")
        .index;
    let key = |n: usize, index: u32, ctx: u64| {
        calls::frame_key(&net.dbs[n], &g, epoch, index, ctx, SframeSuite::DEFAULT).expect("key")
    };
    let k = key(0, bob_at, 77);
    assert_eq!(k.len(), 16, "AES-128-GCM");
    for n in [1, 2] {
        assert_eq!(*key(n, bob_at, 77), *k, "node {n}");
    }
    assert_ne!(*key(0, bob_at, 78), *k, "another join");
    let alice_at = keys
        .members
        .iter()
        .find(|m| m.index != bob_at)
        .expect("other")
        .index;
    assert_ne!(*key(0, alice_at, 77), *k, "another member");
    // RFC 9605's own derivation for that KID
    let kid = keys.kid(bob_at, 77).expect("kid");
    assert_eq!(*keys.sender_keys(kid).expect("sender").key, *k);

    let stale = calls::frame_key(&net.dbs[0], &g, epoch + 1, bob_at, 77, SframeSuite::DEFAULT);
    assert_eq!(stale.expect_err("stale").code, code::BAD_REQUEST);
    let nobody = calls::frame_key(&net.dbs[0], &g, epoch, 63, 77, SframeSuite::DEFAULT);
    assert_eq!(nobody.expect_err("no leaf").code, code::NOT_FOUND);

    // Carol is removed: the others move to a new epoch and a new key; Carol's node gets none of it
    let carol = member(&net, 2, &g);
    let outs = remove(&mut net.dbs[0], &g, &carol).expect("remove");
    net.run(0, outs);
    let next = calls::call_keys(&net.dbs[0], &g, SframeSuite::DEFAULT)
        .expect("keys")
        .epoch;
    assert!(next > epoch);
    let k2 =
        calls::frame_key(&net.dbs[0], &g, next, bob_at, 77, SframeSuite::DEFAULT).expect("new");
    assert_ne!(*k2, *k, "a new epoch, a new key");
    let out = calls::frame_key(&net.dbs[2], &g, next, bob_at, 77, SframeSuite::DEFAULT);
    assert_eq!(out.expect_err("out").code, code::READ_ONLY);
}
