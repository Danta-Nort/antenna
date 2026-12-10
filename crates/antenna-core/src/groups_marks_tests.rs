// SPDX-License-Identifier: AGPL-3.0-only
//! Per-member delivery marks (D-191) on the three nodes of `groups_tests`: Alice is the sequencer with links to Bob
//! and Carol, who have no link with each other, so Bob's messages reach Carol through Alice.

use super::marks::State;
use super::outbox_tests::{arrive, items, settle};
use super::tests::{L_AB, L_AC, Net};
use super::*;
use antenna_proto::group::GroupItem;

/// Marks of `id` at node `n`: (member, state) in the group's order, and the delivered count of the total.
fn marks_of(
    net: &Net,
    n: usize,
    g: &GroupId,
    id: &MessageId,
) -> (Vec<(MemberId, State)>, (u32, u32)) {
    let m = marks::of_message(&net.dbs[n], g, id)
        .expect("delivery")
        .expect("own");
    (
        m.iter().map(|x| (x.member, x.state)).collect(),
        marks::count(&m),
    )
}

fn member(net: &Net, n: usize, g: &GroupId) -> MemberId {
    my_member_id(&net.dbs[n], g).expect("id").expect("id")
}

fn state(net: &Net, at: usize, g: &GroupId, id: &MessageId, of: &MemberId) -> State {
    marks_of(net, at, g, id)
        .0
        .into_iter()
        .find(|(m, _)| m == of)
        .map(|(_, s)| s)
        .expect("a mark for the member")
}

/// A bare item from node `from` over `link`: its acknowledgement of what it processed, nothing else.
fn ack(net: &Net, from: usize, link: &LinkId) -> GroupItem {
    GroupItem {
        seq: 0,
        from: 0,
        frame: None,
        ack: outbox::in_through(net.dbs[from].conn(), link).expect("through"),
        want: None,
    }
}

/// Every item waiting in `from`'s outbox for `link` arrives at the other end.
fn carry(net: &mut Net, from: usize, to: usize, link: &LinkId) {
    for it in items(net, from, link) {
        arrive(net, to, link, &it);
    }
}

/// The sequencer's message goes to each member over that member's link: each one counts once its own node
/// acknowledged it, by an `ack` or by a direct answer.
#[test]
fn each_member_counts_once_its_own_node_acknowledged_the_message() {
    let mut net = Net::new();
    let g = net.family();
    settle(&net);
    let (bob, carol) = (member(&net, 1, &g), member(&net, 2, &g));
    let (id, _) = send_text(&mut net.dbs[0], &g, "dinner at 8").expect("send");
    let (all, n) = marks_of(&net, 0, &g, &id);
    assert_eq!(n, (0, 2));
    assert!(all.iter().all(|(_, s)| *s == State::Sending));

    // Bob's node has it, but Alice learns that only from his acknowledgement
    carry(&mut net, 0, 1, &L_AB);
    assert_eq!(state(&net, 0, &g, &id, &bob), State::Sending);
    let a = ack(&net, 1, &L_AB);
    arrive(&mut net, 0, &L_AB, &a);
    assert_eq!(state(&net, 0, &g, &id, &bob), State::Delivered);
    assert_eq!(marks_of(&net, 0, &g, &id).1, (1, 2));

    // Carol's node answers the item directly
    let seq = outbox::pending(net.dbs[0].conn(), &L_AC, 10).expect("pending")[0].seq;
    outbox::sent(net.dbs[0].conn(), &L_AC, seq).expect("answered");
    assert_eq!(state(&net, 0, &g, &id, &carol), State::Delivered);
    assert_eq!(marks_of(&net, 0, &g, &id).1, (2, 2));
    // The window is told once per change
    let changed = marks::take_changed(net.dbs[0].conn()).expect("changed");
    assert_eq!(changed, vec![(g, id)]);
    assert!(
        marks::take_changed(net.dbs[0].conn())
            .expect("changed")
            .is_empty()
    );
    // Someone else's message carries no marks here
    let (theirs, _) = send_text(&mut net.dbs[1], &g, "ok").expect("send");
    carry(&mut net, 1, 0, &L_AB);
    assert_eq!(
        marks::of_message(&net.dbs[0], &g, &theirs).expect("delivery"),
        None
    );
}

/// Bob has no link with Carol: his message goes to Alice to pass on. Alice's acknowledgement says only that she has it
/// and passes it on; Carol counts once a message of hers, signed and authenticated, names Bob's as its parent.
#[test]
fn a_member_reached_through_the_admin_counts_once_their_own_message_names_it() {
    let mut net = Net::new();
    let g = net.family();
    settle(&net);
    let (alice, carol) = (member(&net, 0, &g), member(&net, 2, &g));
    let (id, _) = send_text(&mut net.dbs[1], &g, "who's coming?").expect("send");
    assert_eq!(state(&net, 1, &g, &id, &carol), State::Sending);

    carry(&mut net, 1, 0, &L_AB);
    let a = ack(&net, 0, &L_AB);
    arrive(&mut net, 1, &L_AB, &a);
    assert_eq!(state(&net, 1, &g, &id, &alice), State::Delivered);
    assert_eq!(
        state(&net, 1, &g, &id, &carol),
        State::WithAdmin,
        "the admin's acknowledgement is not Carol's"
    );
    assert_eq!(marks_of(&net, 1, &g, &id).1, (1, 2));

    // Alice passes it on; Carol answers in the group; her reply comes to Bob through Alice
    carry(&mut net, 0, 2, &L_AC);
    send_text(&mut net.dbs[2], &g, "me!").expect("reply");
    carry(&mut net, 2, 0, &L_AC);
    carry(&mut net, 0, 1, &L_AB);
    assert_eq!(state(&net, 1, &g, &id, &carol), State::Delivered);
    assert_eq!(marks_of(&net, 1, &g, &id).1, (2, 2));
}

/// An acknowledgement from a contact who is not the member (here a contact in no group with this message, whose link
/// carried other frames) marks nothing: it covers only its own link.
#[test]
fn a_forged_acknowledgement_from_a_non_member_marks_nothing() {
    let mut net = Net::new();
    let g = net.family();
    settle(&net);
    let (bob, carol) = (member(&net, 1, &g), member(&net, 2, &g));
    let (id, _) = send_text(&mut net.dbs[0], &g, "photos tonight").expect("send");

    // Dave is Alice's contact but not in the group; her link with him carried ten frames of something else. He
    // acknowledges all of them, and more: none of it is Bob's or Carol's
    let dave = LinkId([0xad; 32]);
    let other = GroupFrame {
        group: GroupId([0xee; 32]),
        frame: vec![1; 8],
        relay_to: Vec::new(),
    };
    for _ in 0..10 {
        outbox::enqueue(net.dbs[0].conn(), &dave, &other, None).expect("enqueue");
    }
    {
        let tx = net.dbs[0].tx().expect("tx");
        let forged = GroupItem {
            seq: 0,
            from: 0,
            frame: None,
            ack: 1000,
            want: None,
        };
        outbox::take_in(&tx, &dave, &forged).expect("take");
        tx.commit().expect("commit");
    }
    assert_eq!(state(&net, 0, &g, &id, &bob), State::Sending);
    assert_eq!(state(&net, 0, &g, &id, &carol), State::Sending);
    assert_eq!(marks_of(&net, 0, &g, &id).1, (0, 2));
}

/// GROUPS.md §6: a member removed since never counts, delivered or not.
#[test]
fn a_removed_member_never_counts() {
    let mut net = Net::new();
    let g = net.family();
    settle(&net);
    let (bob, carol) = (member(&net, 1, &g), member(&net, 2, &g));
    let (id, _) = send_text(&mut net.dbs[0], &g, "photos tonight").expect("send");
    // Carol has it, then is removed
    carry(&mut net, 0, 2, &L_AC);
    let a = ack(&net, 2, &L_AC);
    arrive(&mut net, 0, &L_AC, &a);
    assert_eq!(marks_of(&net, 0, &g, &id).1, (1, 2));
    remove(&mut net.dbs[0], &g, &carol).expect("remove");
    let (left, n) = marks_of(&net, 0, &g, &id);
    assert_eq!(n, (0, 1));
    assert_eq!(left, vec![(bob, State::Sending)]);
}
