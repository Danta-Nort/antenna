// SPDX-License-Identifier: AGPL-3.0-only
//! The G0 acceptance of GROUPS.md §8: a group of three, messages every way, epoch changes, a removal after which the
//! removed member decrypts nothing, a leave, the sequencer handover, and a stored state that comes back.

use antenna_groups::{Group, Invitee, ProposalKind, Received, Suite, code};

struct Trio {
    alice: Group,
    bob: Group,
    carol: Group,
}

fn trio() -> Trio {
    let mut alice = Group::create(Suite::Classic).expect("create");
    assert!(alice.is_sequencer());
    let (bob, kp_b) = Invitee::new(Suite::Classic).expect("bob kp");
    let (carol, kp_c) = Invitee::new(Suite::Classic).expect("carol kp");
    let (bob_id, carol_id) = (bob.member_id(), carol.member_id());
    let commit = alice.add(&[&kp_b, &kp_c]).expect("add");
    assert_eq!(commit.added, vec![bob_id, carol_id]);
    assert_eq!(commit.epoch, 1);
    let welcome = commit.welcome.expect("welcome");
    let bob = bob.join(&welcome).expect("bob joins");
    let carol = carol.join(&welcome).expect("carol joins");
    Trio { alice, bob, carol }
}

fn text(r: Received) -> Vec<u8> {
    match r {
        Received::Application { data, .. } => data,
        other => panic!("expected application data, got {other:?}"),
    }
}

#[test]
fn three_members_share_one_epoch_and_talk_every_way() {
    let Trio {
        mut alice,
        mut bob,
        mut carol,
    } = trio();
    assert_eq!(alice.id(), bob.id());
    assert_eq!(alice.epoch_authenticator(), bob.epoch_authenticator());
    assert_eq!(alice.epoch_authenticator(), carol.epoch_authenticator());
    assert_eq!(bob.sequencer().expect("seq"), alice.member_id());
    assert_eq!(carol.members(), alice.members());

    let m = alice.encrypt(b"hello from alice").expect("encrypt");
    assert_eq!(text(bob.receive(&m).expect("bob")), b"hello from alice");
    assert_eq!(text(carol.receive(&m).expect("carol")), b"hello from alice");
    let m = bob.encrypt(b"hi, bob here").expect("encrypt");
    match alice.receive(&m).expect("alice") {
        Received::Application { from, epoch, data } => {
            assert_eq!(from, bob.member_id());
            assert_eq!(epoch, 1);
            assert_eq!(data, b"hi, bob here");
        }
        other => panic!("{other:?}"),
    }
    assert_eq!(text(carol.receive(&m).expect("carol")), b"hi, bob here");
}

/// GROUPS.md §6 "A removed member keeps reading or writing": after the removal commit Carol's node knows it is out,
/// and even a copy of her state that never applied the commit cannot decrypt the new epoch.
#[test]
fn a_removed_member_decrypts_nothing_after_the_commit() {
    let Trio {
        mut alice,
        mut bob,
        mut carol,
    } = trio();
    let carol_before_removal = Group::restore(&carol.save().expect("save")).expect("restore");
    let mut carol_ignoring_commit = carol_before_removal;

    let commit = alice.remove(&[carol.member_id()]).expect("remove");
    assert_eq!(commit.removed, vec![carol.member_id()]);
    assert!(commit.welcome.is_none());
    match bob.receive(&commit.frame).expect("bob applies") {
        Received::Commit {
            epoch,
            removed,
            self_removed,
            ..
        } => {
            assert_eq!(epoch, 2);
            assert_eq!(removed, vec![carol.member_id()]);
            assert!(!self_removed);
        }
        other => panic!("{other:?}"),
    }
    match carol.receive(&commit.frame).expect("carol learns") {
        Received::Commit { self_removed, .. } => assert!(self_removed),
        other => panic!("{other:?}"),
    }
    assert!(!carol.is_active());

    let m = alice.encrypt(b"after carol left").expect("encrypt");
    assert_eq!(text(bob.receive(&m).expect("bob")), b"after carol left");
    assert_eq!(
        carol.receive(&m).expect_err("inactive").code,
        code::INACTIVE
    );
    // A copy that never applied the commit has no key for epoch 2: the frame is only held for a commit that never
    // comes to it (PROTOCOL §28.3), and nothing is decrypted
    let err = carol_ignoring_commit
        .receive(&m)
        .expect_err("no key for epoch 2");
    assert_eq!(err.code, code::HOLD, "{err}");
    assert_eq!(
        carol
            .encrypt(b"still here?")
            .expect_err("cannot write")
            .code,
        code::INACTIVE
    );
    // The stale copy still holds epoch 1 keys and writes there; receivers keep epoch 1 for late messages, but not from
    // a member who is gone.
    let stale = carol_ignoring_commit
        .encrypt(b"from the old epoch")
        .expect("old epoch still encrypts locally");
    let err = bob
        .receive(&stale)
        .expect_err("a removed member's write is unknown");
    assert_eq!(err.code, code::NOT_ALLOWED, "{err}");
}

#[test]
fn only_the_sequencer_commits_and_members_leave_through_it() {
    let Trio {
        mut alice,
        mut bob,
        mut carol,
    } = trio();
    let (_dave, kp_d) = Invitee::new(Suite::Classic).expect("dave kp");
    assert_eq!(
        bob.add(&[&kp_d])
            .expect_err("bob is not the sequencer")
            .code,
        code::NOT_SEQUENCER
    );
    assert_eq!(
        bob.remove(&[carol.member_id()]).expect_err("nor this").code,
        code::NOT_SEQUENCER
    );

    let p = bob.propose_leave().expect("propose leave");
    match alice.receive(&p).expect("alice stores") {
        Received::Proposal { from, kind } => {
            assert_eq!(from, bob.member_id());
            assert_eq!(kind, ProposalKind::Leave);
        }
        other => panic!("{other:?}"),
    }
    assert!(matches!(carol.receive(&p), Ok(Received::Proposal { .. })));
    let commit = alice
        .commit_pending()
        .expect("commit")
        .expect("one proposal");
    assert_eq!(commit.removed, vec![bob.member_id()]);
    assert!(matches!(
        carol.receive(&commit.frame),
        Ok(Received::Commit { .. })
    ));
    assert!(matches!(
        bob.receive(&commit.frame),
        Ok(Received::Commit {
            self_removed: true,
            ..
        })
    ));
    assert_eq!(alice.members(), carol.members());
    assert_eq!(alice.members().len(), 2);
}

#[test]
fn the_sequencer_role_moves_by_a_commit() {
    let Trio {
        mut alice,
        mut bob,
        mut carol,
    } = trio();
    let commit = alice.hand_over(&bob.member_id()).expect("hand over");
    for g in [&mut bob, &mut carol] {
        match g.receive(&commit.frame).expect("apply") {
            Received::Commit { sequencer, .. } => assert_eq!(sequencer, commit_target(&alice)),
            other => panic!("{other:?}"),
        }
    }
    assert!(bob.is_sequencer());
    assert!(!alice.is_sequencer());
    let (_dave, kp_d) = Invitee::new(Suite::Classic).expect("dave kp");
    assert_eq!(
        alice.add(&[&kp_d]).expect_err("alice handed over").code,
        code::NOT_SEQUENCER
    );
    let c = bob.add(&[&kp_d]).expect("bob adds");
    assert!(matches!(
        alice.receive(&c.frame),
        Ok(Received::Commit { .. })
    ));
    assert!(matches!(
        carol.receive(&c.frame),
        Ok(Received::Commit { .. })
    ));
}

fn commit_target(alice: &Group) -> antenna_groups::MemberId {
    alice.sequencer().expect("sequencer")
}

#[test]
fn a_stored_state_comes_back_and_keeps_talking() {
    let Trio {
        mut alice,
        bob,
        mut carol,
    } = trio();
    let saved = bob.save().expect("save");
    assert_eq!(
        saved,
        bob.save().expect("save again"),
        "the same state encodes to the same bytes"
    );
    drop(bob);
    let mut bob = Group::restore(&saved).expect("restore");
    let m = alice.encrypt(b"are you back?").expect("encrypt");
    assert_eq!(text(bob.receive(&m).expect("bob")), b"are you back?");
    let reply = bob.encrypt(b"yes").expect("encrypt");
    assert_eq!(text(carol.receive(&reply).expect("carol")), b"yes");
    assert_eq!(
        Group::restore(b"\xa0").err().map(|e| e.code),
        Some(code::STATE)
    );
    assert!(
        Invitee::restore(&saved).is_err(),
        "a group state is not an invitee state"
    );
}

#[test]
fn an_invitee_state_survives_until_the_welcome() {
    let mut alice = Group::create(Suite::Classic).expect("create");
    let (bob, kp_b) = Invitee::new(Suite::Classic).expect("kp");
    let bob = Invitee::restore(&bob.save().expect("save")).expect("restore");
    let commit = alice.add(&[&kp_b]).expect("add");
    let mut bob = bob
        .join(&commit.welcome.expect("welcome"))
        .expect("join after restore");
    let m = alice.encrypt(b"welcome").expect("encrypt");
    assert_eq!(text(bob.receive(&m).expect("bob")), b"welcome");
}

#[test]
fn garbage_and_oversized_frames_are_refused_before_mls() {
    let Trio { mut alice, .. } = trio();
    assert_eq!(alice.receive(b"").expect_err("empty").code, code::MALFORMED);
    assert_eq!(
        alice.receive(&[0u8; 64]).expect_err("zeros").code,
        code::MALFORMED
    );
    let big = vec![1u8; antenna_groups::MAX_FRAME + 1];
    assert_eq!(
        alice.receive(&big).expect_err("too big").code,
        code::MALFORMED
    );
    let (_x, kp) = Invitee::new(Suite::Classic).expect("kp");
    assert_eq!(
        alice
            .receive(&kp)
            .expect_err("a KeyPackage is not a group frame")
            .code,
        code::MALFORMED
    );
}

/// Sizes and timings for docs/STACK.md (G0): run with `--nocapture` to see them.
#[test]
fn sizes_of_frames_for_3_and_50_members() {
    for n in [3usize, 50] {
        let t = std::time::Instant::now();
        let mut alice = Group::create(Suite::Classic).expect("create");
        let mut invitees = Vec::new();
        let mut kps = Vec::new();
        for _ in 1..n {
            let (inv, kp) = Invitee::new(Suite::Classic).expect("kp");
            invitees.push(inv);
            kps.push(kp);
        }
        let refs: Vec<&[u8]> = kps.iter().map(Vec::as_slice).collect();
        let add = alice.add(&refs).expect("add");
        let welcome = add.welcome.clone().expect("welcome");
        let mut members: Vec<Group> = invitees
            .into_iter()
            .map(|i| i.join(&welcome).expect("join"))
            .collect();
        let setup = t.elapsed();
        let victim = members[0].member_id();
        let t = std::time::Instant::now();
        let removal = alice.remove(&[victim]).expect("remove");
        let commit_time = t.elapsed();
        for m in members.iter_mut().skip(1) {
            m.receive(&removal.frame).expect("apply");
        }
        let msg = alice.encrypt(&[b'x'; 100]).expect("encrypt");
        let state = alice.save().expect("save");
        println!(
            "G0 n={n}: key package {} B, add commit {} B, welcome {} B, remove commit {} B, 100-byte text {} B, \
             sequencer state {} B; create+add+join {:?}, remove commit {:?}",
            kps[0].len(),
            add.frame.len(),
            welcome.len(),
            removal.frame.len(),
            msg.len(),
            state.len(),
            setup,
            commit_time
        );
    }
}

/// The group envelope signature (PROTOCOL §28.4): a member's signature verifies under its leaf key only, and the key
/// signs nothing outside the `x/group/` label.
#[test]
fn envelope_signatures_bind_the_author() {
    let Trio { alice, bob, carol } = trio();
    let bytes = b"x/group/v1/msg-sig example";
    let sig = alice.sign_app(bytes).expect("sign");
    bob.verify_app(&alice.member_id(), bytes, &sig)
        .expect("verifies as alice");
    assert_eq!(
        bob.verify_app(&carol.member_id(), bytes, &sig)
            .expect_err("not carol")
            .code,
        code::NOT_ALLOWED
    );
    let mut other = bytes.to_vec();
    other.push(b'!');
    assert!(carol.verify_app(&alice.member_id(), &other, &sig).is_err());
    assert_eq!(
        alice.sign_app(b"MLS 1.0 anything").expect_err("label").code,
        code::NOT_ALLOWED
    );
}

/// PROTOCOL §28.3: a commit that names a proposal this member has not seen, and a frame of a later epoch, are `hold`:
/// nothing changes, and once the missing frame arrives the held ones apply in order.
#[test]
fn frames_that_overtake_their_cause_are_held_and_apply_later() {
    let Trio {
        mut alice,
        mut bob,
        mut carol,
    } = trio();
    let leave = bob.propose_leave().expect("propose leave");
    assert!(matches!(
        alice.receive(&leave),
        Ok(Received::Proposal { .. })
    ));
    let commit = alice
        .commit_pending()
        .expect("commit")
        .expect("one proposal");
    let after = alice.encrypt(b"after the leave").expect("encrypt");

    // Carol gets the commit and the next epoch's message before Bob's proposal
    let epoch = carol.epoch();
    let held = carol.receive(&commit.frame).expect_err("held");
    assert_eq!(held.code, code::HOLD, "{held}");
    let held = carol.receive(&after).expect_err("held");
    assert_eq!(held.code, code::HOLD, "{held}");
    assert_eq!(carol.epoch(), epoch, "nothing changed");

    assert!(matches!(
        carol.receive(&leave),
        Ok(Received::Proposal { .. })
    ));
    assert!(matches!(
        carol.receive(&commit.frame),
        Ok(Received::Commit { .. })
    ));
    assert_eq!(
        text(carol.receive(&after).expect("now")),
        b"after the leave"
    );
    assert_eq!(carol.members(), alice.members());
}
