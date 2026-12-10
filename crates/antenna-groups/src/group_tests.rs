// SPDX-License-Identifier: AGPL-3.0-only
//! Tests that need to step around this crate's own API, to play a member who breaks the rules.

use super::*;
use openmls::prelude::LeafNodeParameters;

fn trio() -> (Group, Group, Group) {
    let mut alice = Group::create(Suite::Classic).expect("create");
    let (bob, kp_b) = Invitee::new(Suite::Classic).expect("bob kp");
    let (carol, kp_c) = Invitee::new(Suite::Classic).expect("carol kp");
    let commit = alice.add(&[&kp_b, &kp_c]).expect("add");
    let welcome = commit.welcome.expect("welcome");
    (
        alice,
        bob.join(&welcome).expect("bob joins"),
        carol.join(&welcome).expect("carol joins"),
    )
}

/// GROUPS.md §6 "A non-sequencer forks the group with its own commit": Bob commits through openmls directly; Alice
/// and Carol refuse the commit and stay in their epoch, and the group still works.
#[test]
fn a_commit_from_a_member_who_is_not_the_sequencer_is_refused() {
    let (mut alice, mut bob, mut carol) = trio();
    let epoch = alice.epoch();
    let bundle = bob
        .group
        .self_update(&bob.provider, &bob.signer, Default::default())
        .expect("bob commits");
    let frame = to_bytes(bundle.commit()).expect("encode");
    for g in [&mut alice, &mut carol] {
        let err = g.receive(&frame).expect_err("refused");
        assert_eq!(err.code, code::NOT_ALLOWED, "{err}");
        assert_eq!(g.epoch(), epoch);
    }
    let msg = alice.encrypt(b"still one group").expect("encrypt");
    assert!(matches!(
        carol.receive(&msg),
        Ok(Received::Application { .. })
    ));
}

/// A member may propose only its own leave or update; a proposal to remove someone else is refused by every member,
/// so the sequencer can never commit it by reference.
#[test]
fn a_proposal_to_remove_another_member_is_refused() {
    let (mut alice, mut bob, mut carol) = trio();
    let carol_leaf = bob
        .leaf_of(&carol.member_id())
        .expect("one leaf")
        .expect("carol's leaf");
    let (frame, _) = bob
        .group
        .propose_remove_member(&bob.provider, &bob.signer, carol_leaf)
        .expect("propose");
    let frame = to_bytes(&frame).expect("encode");
    for g in [&mut alice, &mut carol] {
        let err = g.receive(&frame).expect_err("refused");
        assert_eq!(err.code, code::NOT_ALLOWED, "{err}");
    }
    assert!(
        alice.commit_pending().expect("commit").is_none(),
        "nothing was stored"
    );
}

/// GROUPS.md §6 "A Welcome naming another sequencer": Bob, a member who is not the sequencer, adds Dave through openmls
/// directly. The Welcome names Alice as the sequencer but Bob made it: Dave refuses to join, so he never binds Alice to
/// the link Bob invited him over.
#[test]
fn a_welcome_naming_another_sequencer_is_refused() {
    let (alice, mut bob, _carol) = trio();
    let (dave, kp_d) = Invitee::new(Suite::Classic).expect("dave kp");
    let MlsMessageBodyIn::KeyPackage(kp) = parse(&kp_d).expect("parse") else {
        panic!("not a key package");
    };
    let kp = kp
        .validate(bob.provider.crypto(), ProtocolVersion::Mls10)
        .expect("valid");
    let (_, welcome, _) = bob
        .group
        .add_members(&bob.provider, &bob.signer, &[kp])
        .expect("bob adds on his own");
    let welcome = to_bytes(&welcome).expect("encode");
    assert_eq!(bob.sequencer().expect("sequencer"), alice.member_id());
    let err = dave.join(&welcome).err().expect("refused");
    assert_eq!(err.code, code::NOT_ALLOWED, "{err}");
}

/// A frame's claimed epoch is the sender's epoch, read without the group's keys; anything but a ciphertext is refused.
#[test]
fn the_claimed_epoch_is_read_from_a_ciphertext_only() {
    let (mut alice, _bob, _carol) = trio();
    alice.self_update().expect("update");
    let frame = alice.encrypt(b"hi").expect("encrypt");
    assert_eq!(Group::claimed_epoch(&frame), Ok(alice.epoch()));
    let (_, kp) = Invitee::new(Suite::Classic).expect("kp");
    assert_eq!(
        Group::claimed_epoch(&kp).map_err(|e| e.code),
        Err(code::MALFORMED)
    );
}

/// An Update proposal of `member`'s own leaf whose credential names `as_id`, with its own signature key: what a
/// modified node can send, since openmls does not check that an Update keeps the leaf's identity.
fn propose_renamed(member: &mut Group, as_id: &MemberId) -> Vec<u8> {
    let params = LeafNodeParameters::builder()
        .with_credential_with_key(credential(as_id, &member.signer))
        .build();
    let (frame, _) = member
        .group
        .propose_self_update(&member.provider, &member.signer, params)
        .expect("propose a renamed leaf");
    to_bytes(&frame).expect("encode")
}

/// Processes and stores a proposal through openmls directly, past this crate's rules: a node that breaks them.
fn store_unchecked(g: &mut Group, frame: &[u8]) {
    let MlsMessageBodyIn::PrivateMessage(m) = parse(frame).expect("parse") else {
        panic!("not a ciphertext");
    };
    let processed = g
        .group
        .process_message(&g.provider, ProtocolMessage::from(m))
        .expect("process");
    let ProcessedMessageContent::ProposalMessage(queued) = processed.into_content() else {
        panic!("not a proposal");
    };
    g.group
        .store_pending_proposal(g.provider.storage(), *queued)
        .expect("store");
}

/// A KeyPackage of a fresh signature key under `id`, as a modified sequencer or invitee can make one.
fn key_package_as(id: &MemberId) -> KeyPackage {
    let provider = provider::new();
    let signer = GroupSigner::generate(
        provider.crypto(),
        Suite::Classic.ciphersuite().signature_algorithm(),
    )
    .expect("key");
    KeyPackage::builder()
        .leaf_node_capabilities(capabilities(Suite::Classic))
        .build(
            Suite::Classic.ciphersuite(),
            &provider,
            &signer,
            credential(id, &signer),
        )
        .expect("key package")
        .key_package()
        .clone()
}

/// The sequencer commits `kps` through openmls directly, past this crate's sender-side checks, and merges it.
fn add_unchecked(seq: &mut Group, kps: &[KeyPackage]) -> (Vec<u8>, Vec<u8>) {
    let (commit, welcome, _) = seq
        .group
        .add_members(&seq.provider, &seq.signer, kps)
        .expect("add");
    seq.group
        .merge_pending_commit(&seq.provider)
        .expect("merge");
    (
        to_bytes(&commit).expect("encode"),
        to_bytes(&welcome).expect("encode"),
    )
}

fn app_bytes(text: &[u8]) -> Vec<u8> {
    let mut bytes = APP_LABEL_PREFIX.to_vec();
    bytes.extend_from_slice(text);
    bytes
}

/// `g` refuses `frame` as against the rules, and its epoch and members stay as they were.
fn assert_refused(g: &mut Group, frame: &[u8]) {
    let (epoch, members) = (g.epoch(), g.members());
    let got = g.receive(frame);
    assert_eq!(
        got.as_ref().map_err(|e| e.code),
        Err(code::NOT_ALLOWED),
        "refused as against the rules: {got:?}"
    );
    assert_eq!(g.epoch(), epoch, "the epoch did not change");
    assert_eq!(g.members(), members, "the tree did not change");
}

/// A leaf's identity never changes (D-229): Bob's Update naming Carol's member ID is refused by every member, so
/// nobody stores it and no member's signature or MLS sender can be taken over.
#[test]
fn an_update_naming_another_members_id_is_refused() {
    let (mut alice, mut bob, mut carol) = trio();
    let carol_id = carol.member_id();
    let proposal = propose_renamed(&mut bob, &carol_id);
    assert_refused(&mut alice, &proposal);
    assert_refused(&mut carol, &proposal);
    assert!(
        alice.commit_pending().expect("commit").is_none(),
        "nothing was stored"
    );
    let bytes = app_bytes(b"msg-sig: from carol");
    let real = carol.sign_app(&bytes).expect("sign");
    assert_eq!(alice.verify_app(&carol_id, &bytes, &real), Ok(()));
    let forged = bob.sign_app(&bytes).expect("sign");
    assert!(alice.verify_app(&carol_id, &bytes, &forged).is_err());
}

/// The sequencer's member ID cannot be taken by an Update either: Bob stays a member who is not the sequencer, so
/// his own commit removing Alice is refused.
#[test]
fn an_update_naming_the_sequencers_id_is_refused() {
    let (mut alice, mut bob, mut carol) = trio();
    let alice_id = alice.member_id();
    let proposal = propose_renamed(&mut bob, &alice_id);
    assert_refused(&mut alice, &proposal);
    assert_refused(&mut carol, &proposal);
    assert!(
        alice.commit_pending().expect("commit").is_none(),
        "nothing was stored"
    );
    let (commit, _, _) = bob
        .group
        .remove_members(&bob.provider, &bob.signer, &[LeafNodeIndex::new(0)])
        .expect("bob commits a removal");
    assert_refused(&mut carol, &to_bytes(&commit).expect("encode"));
    assert_eq!(carol.sequencer(), Ok(alice_id));
}

/// A sequencer that commits a renaming Update anyway (stored past the rules): members check every committed Update
/// before merging and refuse the commit.
#[test]
fn a_commit_of_an_update_naming_another_id_is_refused() {
    let (mut alice, mut bob, mut carol) = trio();
    let carol_id = carol.member_id();
    let proposal = propose_renamed(&mut bob, &carol_id);
    store_unchecked(&mut alice, &proposal);
    store_unchecked(&mut carol, &proposal);
    let (commit, _, _) = alice
        .group
        .commit_to_pending_proposals(&alice.provider, &alice.signer)
        .expect("commit");
    alice
        .group
        .merge_pending_commit(&alice.provider)
        .expect("merge");
    assert_refused(&mut carol, &to_bytes(&commit).expect("encode"));
}

/// The sequencer's own commit whose UpdatePath leaf names Carol's ID is refused: the committer's leaf keeps its
/// identity too, and Carol's signature still verifies as hers.
#[test]
fn a_commit_whose_update_path_renames_the_committer_is_refused() {
    let (mut alice, mut bob, carol) = trio();
    let carol_id = carol.member_id();
    let params = LeafNodeParameters::builder()
        .with_credential_with_key(credential(&carol_id, &alice.signer))
        .build();
    let bundle = alice
        .group
        .self_update(&alice.provider, &alice.signer, params)
        .expect("commit a renamed leaf");
    assert_refused(&mut bob, &to_bytes(bundle.commit()).expect("encode"));
    let bytes = app_bytes(b"msg-sig: from carol");
    let real = carol.sign_app(&bytes).expect("sign");
    assert_eq!(bob.verify_app(&carol_id, &bytes, &real), Ok(()));
}

/// An Add of a KeyPackage under a member ID already in the group is refused by the receiver, not only by an honest
/// sequencer.
#[test]
fn a_commit_adding_an_id_already_in_the_group_is_refused() {
    let (mut alice, mut bob, carol) = trio();
    let (commit, _) = add_unchecked(&mut alice, &[key_package_as(&carol.member_id())]);
    assert_refused(&mut bob, &commit);
}

/// Two Adds under one new member ID in one commit are refused.
#[test]
fn a_commit_adding_one_id_twice_is_refused() {
    let (mut alice, mut bob, _carol) = trio();
    let dave_id = new_member_id(&alice.provider).expect("id");
    let (commit, _) = add_unchecked(
        &mut alice,
        &[key_package_as(&dave_id), key_package_as(&dave_id)],
    );
    assert_refused(&mut bob, &commit);
}

/// An honest sequencer given two KeyPackages under one ID adds neither.
#[test]
fn the_sequencer_does_not_add_one_id_twice() {
    let (mut alice, _bob, _carol) = trio();
    let dave_id = new_member_id(&alice.provider).expect("id");
    let kp = |id| to_bytes(&MlsMessageOut::from(key_package_as(id))).expect("encode");
    let (a, b) = (kp(&dave_id), kp(&dave_id));
    let (epoch, members) = (alice.epoch(), alice.members());
    let err = alice.add(&[&a, &b]).expect_err("refused");
    assert_eq!(err.code, code::NOT_ALLOWED, "{err}");
    assert_eq!((alice.epoch(), alice.members()), (epoch, members));
    let (_dave, kp_d) = Invitee::new(Suite::Classic).expect("dave kp");
    alice.add(&[&kp_d]).expect("an honest add still works");
}

/// A joiner refuses a Welcome whose tree holds one member ID on two leaves.
#[test]
fn a_welcome_whose_tree_holds_one_id_twice_is_refused() {
    let (mut alice, _bob, carol) = trio();
    let (dave, kp_d) = Invitee::new(Suite::Classic).expect("dave kp");
    let MlsMessageBodyIn::KeyPackage(kp) = parse(&kp_d).expect("parse") else {
        panic!("not a key package");
    };
    let kp = kp
        .validate(alice.provider.crypto(), ProtocolVersion::Mls10)
        .expect("valid");
    let (_, welcome) = add_unchecked(&mut alice, &[key_package_as(&carol.member_id()), kp]);
    let err = dave.join(&welcome).err().expect("refused");
    assert_eq!(err.code, code::NOT_ALLOWED, "{err}");
}

/// Where a tree holds one ID on two leaves anyway (a state from before the rule), the ID resolves to no leaf: no
/// signature verifies for it and no command acts on it, rather than the first leaf winning.
#[test]
fn an_id_on_two_leaves_resolves_to_none() {
    let (mut alice, _bob, carol) = trio();
    let carol_id = carol.member_id();
    add_unchecked(&mut alice, &[key_package_as(&carol_id)]);
    let bytes = app_bytes(b"msg-sig: from carol");
    let real = carol.sign_app(&bytes).expect("sign");
    assert_eq!(
        alice
            .verify_app(&carol_id, &bytes, &real)
            .map_err(|e| e.code),
        Err(code::NOT_ALLOWED)
    );
    for err in [
        alice.remove(&[carol_id]).expect_err("refused"),
        alice.hand_over(&carol_id).expect_err("refused"),
    ] {
        assert_eq!(err.code, code::NOT_ALLOWED, "{err}");
    }
}

/// A renaming Update in the sequencer's store (put there past the rules, or kept from an older build) is dropped,
/// never committed.
#[test]
fn the_sequencer_never_commits_a_stored_renaming_update() {
    let (mut alice, mut bob, carol) = trio();
    let proposal = propose_renamed(&mut bob, &carol.member_id());
    store_unchecked(&mut alice, &proposal);
    let (epoch, members) = (alice.epoch(), alice.members());
    assert!(
        alice.commit_pending().expect("commit").is_none(),
        "the renaming update was dropped"
    );
    assert_eq!((alice.epoch(), alice.members()), (epoch, members));
}

/// The honest path stays: a member's Update of its own keys under its own ID is committed and applied everywhere.
#[test]
fn an_update_keeping_the_identity_is_committed_everywhere() {
    let (mut alice, mut bob, mut carol) = trio();
    let proposal = bob.propose_update().expect("propose");
    assert!(matches!(
        alice.receive(&proposal),
        Ok(Received::Proposal {
            kind: ProposalKind::Update,
            ..
        })
    ));
    carol.receive(&proposal).expect("carol stores it");
    let commit = alice.commit_pending().expect("commit").expect("one commit");
    for g in [&mut bob, &mut carol] {
        assert!(matches!(
            g.receive(&commit.frame),
            Ok(Received::Commit { .. })
        ));
    }
    assert_eq!(bob.epoch(), alice.epoch());
    let members = alice.members();
    assert_eq!(bob.members(), members);
    assert_eq!(carol.members(), members);
}
