// SPDX-License-Identifier: AGPL-3.0-only
//! Group call keys (D-202, GROUP-CALLS-READY.md): every member of an epoch derives the same SFrame base key and the
//! same KIDs; another epoch, another group or another purpose gives another key; a member removed by a commit derives
//! nothing of the epochs after it.

use antenna_groups::calls::{EXPORT_NAMESPACE, SFRAME_BASE_KEY_LABEL};
use antenna_groups::{CallKeys, Group, Invitee, Received, SframeSuite, Suite, code};

const GCM: SframeSuite = SframeSuite::Aes128GcmSha256_128;

fn trio() -> (Group, Group, Group) {
    let mut alice = Group::create(Suite::Classic).expect("create");
    let (bob, kp_b) = Invitee::new(Suite::Classic).expect("bob kp");
    let (carol, kp_c) = Invitee::new(Suite::Classic).expect("carol kp");
    let welcome = alice
        .add(&[&kp_b, &kp_c])
        .expect("add")
        .welcome
        .expect("welcome");
    (
        alice,
        bob.join(&welcome).expect("bob joins"),
        carol.join(&welcome).expect("carol joins"),
    )
}

fn keys(g: &Group) -> CallKeys {
    g.call_keys(GCM).expect("call keys")
}

fn assert_same_epoch_keys(gs: &[&Group]) {
    let first = keys(gs[0]);
    for g in &gs[1..] {
        let k = keys(g);
        assert_eq!(k.epoch, first.epoch);
        assert_eq!(k.group_id, first.group_id);
        assert_eq!(k.base_key(), first.base_key(), "one base_key per epoch");
        assert_eq!(
            k.fingerprint().expect("fp"),
            first.fingerprint().expect("fp")
        );
        assert_eq!(k.members, first.members, "the same KIDs everywhere");
        assert_eq!(k.index_bits, first.index_bits);
    }
}

#[test]
fn members_of_one_epoch_derive_one_base_key_and_the_same_kids() {
    let (alice, bob, carol) = trio();
    assert_same_epoch_keys(&[&alice, &bob, &carol]);
    let (a, b, c) = (keys(&alice), keys(&bob), keys(&carol));
    assert_eq!(a.base_key().len(), GCM.nk());
    assert_eq!(a.members.len(), 3);
    assert_eq!(a.index_bits, 2, "three leaves need two bits");
    // Each node encrypts with its own KIDs only, and a KID's key is the same on every node that derives it
    let own: Vec<u32> = [&a, &b, &c].iter().map(|k| k.own_index).collect();
    assert_eq!(own, vec![0, 1, 2]);
    for k in [&a, &b, &c] {
        let mine = k.kid(k.own_index, 0).expect("kid");
        assert!(k.is_own_kid(mine));
        for m in &k.members {
            assert_eq!(k.is_own_kid(m.kid), m.index == k.own_index);
        }
    }
    let bob_kid = b.kid(b.own_index, 0).expect("kid");
    let on_alice = a.sender_keys(bob_kid).expect("alice derives bob's");
    let on_bob = b.sender_keys(bob_kid).expect("bob derives his");
    assert_eq!(*on_alice.key, *on_bob.key);
    assert_eq!(*on_alice.salt, *on_bob.salt);
    let carol_kid = c.kid(c.own_index, 0).expect("kid");
    assert_ne!(*a.sender_keys(carol_kid).expect("carol's").key, *on_bob.key);
    // Nothing secret in Debug
    assert_eq!(format!("{a:?}"), format!("CallKeys(epoch {}, ..)", a.epoch));
}

#[test]
fn every_epoch_change_gives_a_new_key_to_those_who_applied_it() {
    let (mut alice, mut bob, mut carol) = trio();
    let before = keys(&alice);
    let commit = alice.self_update().expect("update");
    // Bob has the commit, Carol not yet: she still holds the old epoch's key, and only that one
    bob.receive(&commit.frame).expect("bob applies");
    assert_eq!(keys(&bob).epoch, before.epoch + 1);
    assert_ne!(keys(&bob).base_key(), before.base_key());
    assert_ne!(
        keys(&bob).fingerprint().expect("fp"),
        before.fingerprint().expect("fp")
    );
    assert_eq!(keys(&carol).base_key(), before.base_key());
    carol.receive(&commit.frame).expect("carol applies");
    assert_same_epoch_keys(&[&alice, &bob, &carol]);
    // The KIDs name the epoch's low bits, so the two epochs' KIDs of one member differ
    assert_ne!(keys(&alice).members[1].kid, before.members[1].kid);
}

#[test]
fn another_group_or_another_suite_gives_another_key() {
    let (alice, _, _) = trio();
    let (other, _, _) = trio();
    assert_eq!(alice.epoch(), other.epoch());
    assert_ne!(keys(&alice).base_key(), keys(&other).base_key());
    let a = keys(&alice);
    let b = alice
        .call_keys(SframeSuite::Aes128CtrHmacSha256_80)
        .expect("ctr");
    assert_eq!(b.base_key().len(), 48);
    assert_ne!(
        &b.base_key()[..16],
        a.base_key(),
        "Nk is part of the exporter input"
    );
    assert_ne!(a.fingerprint().expect("fp"), b.fingerprint().expect("fp"));
}

#[test]
fn a_removed_member_cannot_derive_the_next_epochs_key() {
    let (mut alice, mut bob, mut carol) = trio();
    let old = keys(&carol);
    let commit = alice.remove(&[carol.member_id()]).expect("remove");
    bob.receive(&commit.frame).expect("bob applies");
    match carol.receive(&commit.frame).expect("carol learns") {
        Received::Commit { self_removed, .. } => assert!(self_removed),
        other => panic!("{other:?}"),
    }
    let new = keys(&alice);
    assert_eq!(new.epoch, old.epoch + 1);
    assert_same_epoch_keys(&[&alice, &bob]);
    assert_eq!(new.members.len(), 2);
    assert!(!new.members.iter().any(|m| m.member == carol.member_id()));
    // Carol is out: no key of the new epoch, and no secret of any kind from the exporter
    let err = carol.call_keys(GCM).expect_err("removed");
    assert_eq!(err.code, code::INACTIVE, "{err}");
    let err = carol
        .export_secret("antenna/test", b"", 32)
        .expect_err("removed");
    assert_eq!(err.code, code::INACTIVE, "{err}");
    assert_ne!(old.base_key(), new.base_key());
    // Whatever KID Carol would use, its key in the new epoch is not one she can compute
    let carol_old_kid = old.kid(old.own_index, 0).expect("kid");
    assert_ne!(
        *new.sender_keys(carol_old_kid).expect("derive").key,
        *old.sender_keys(carol_old_kid).expect("derive").key
    );
}

#[test]
fn the_exporter_takes_only_this_applications_labels_and_binds_group_and_epoch() {
    let (mut alice, mut bob, _) = trio();
    for label in [
        SFRAME_BASE_KEY_LABEL,
        "MLS 1.0 exporter",
        "",
        "antenna",
        "Antenna/x",
    ] {
        let err = alice.export_secret(label, b"", 16).expect_err(label);
        assert_eq!(err.code, code::NOT_ALLOWED, "{label}: {err}");
    }
    let long = format!("{EXPORT_NAMESPACE}{}", "x".repeat(250));
    assert!(alice.export_secret(&long, b"", 16).is_err());
    assert!(alice.export_secret("antenna/x", b"", 0).is_err());
    assert!(alice.export_secret("antenna/x", b"", 65).is_err());

    let a = alice.export_secret("antenna/test", b"ctx", 32).expect("a");
    assert_eq!(a.len(), 32);
    assert_eq!(
        *a,
        *bob.export_secret("antenna/test", b"ctx", 32).expect("b")
    );
    assert_ne!(
        *a,
        *alice
            .export_secret("antenna/test2", b"ctx", 32)
            .expect("label")
    );
    assert_ne!(
        *a,
        *alice
            .export_secret("antenna/test", b"ctz", 32)
            .expect("context")
    );
    // Not the SFrame base key, whatever the caller passes
    assert_ne!(&a[..16], keys(&alice).base_key());
    let commit = alice.self_update().expect("update");
    bob.receive(&commit.frame).expect("bob applies");
    let next = alice
        .export_secret("antenna/test", b"ctx", 32)
        .expect("next");
    assert_ne!(*a, *next);
    assert_eq!(
        *next,
        *bob.export_secret("antenna/test", b"ctx", 32).expect("b")
    );
}

#[test]
fn a_restored_state_derives_the_same_keys() {
    let (alice, bob, _) = trio();
    let saved = bob.save().expect("save");
    let back = Group::restore(&saved).expect("restore");
    assert_eq!(keys(&back).base_key(), keys(&alice).base_key());
    assert_eq!(keys(&back).own_index, keys(&bob).own_index);
}

#[test]
fn a_blank_leaf_keeps_the_indices_after_it() {
    let (mut alice, mut bob, mut carol) = trio();
    let commit = alice.remove(&[bob.member_id()]).expect("remove bob");
    carol.receive(&commit.frame).expect("carol applies");
    bob.receive(&commit.frame).expect("bob learns");
    let k = keys(&carol);
    assert_eq!(
        k.own_index, 2,
        "carol keeps leaf 2 after bob's leaf 1 is blank"
    );
    assert_eq!(
        k.index_bits, 2,
        "the width is three leaves, not two members"
    );
    assert_eq!(
        k.members.iter().map(|m| m.index).collect::<Vec<_>>(),
        vec![0, 2]
    );
    assert_same_epoch_keys(&[&alice, &carol]);
}
