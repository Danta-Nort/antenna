// SPDX-License-Identifier: AGPL-3.0-only
//! The system lines on three nodes (the harness of `groups_tests.rs`: Alice is the sequencer with links to Bob and
//! Carol, who have no link with each other).

use super::super::tests::{L_AB, L_AC, Net};
use super::super::*;
use super::{Change, Line, timeline};

/// Each line as (change, member is this node, member's link, by is set).
fn lines(net: &Net, n: usize, g: &GroupId) -> Vec<(Change, bool, Option<LinkId>, bool)> {
    let me = my_member_id(&net.dbs[n], g).expect("me").expect("a member");
    timeline(&net.dbs[n], g, 100)
        .expect("timeline")
        .into_iter()
        .filter_map(|l| match l {
            Line::Event(e) => Some((e.change, e.member == me, e.member_link, e.by.is_some())),
            Line::Message(_) => None,
        })
        .collect()
}

fn texts_and_lines(net: &Net, n: usize, g: &GroupId) -> Vec<String> {
    timeline(&net.dbs[n], g, 100)
        .expect("timeline")
        .into_iter()
        .map(|l| match l {
            Line::Event(e) => format!("{:?}", e.change),
            Line::Message(m) => match m.body {
                GroupBody::Text(t) => t,
                GroupBody::File(_) => "file".into(),
                GroupBody::Details(_) => "details".into(),
                GroupBody::Role(_) => "role".into(),
                GroupBody::Read(_) => "read".into(),
                GroupBody::Call(_) => "call".into(),
                GroupBody::Edit(_) => "edit".into(),
                GroupBody::Delete(_) => "delete".into(),
            },
        })
        .collect()
}

fn member_of(net: &Net, n: usize, g: &GroupId) -> MemberId {
    my_member_id(&net.dbs[n], g).expect("id").expect("member")
}

#[test]
fn every_node_writes_its_own_lines_of_the_family_group() {
    let mut net = Net::new();
    let g = net.family();
    use Change::*;
    // Alice created the group and added both; she knows their links
    assert_eq!(
        lines(&net, 0, &g),
        [
            (Created, true, None, false),
            (Added, false, Some(L_AB), true),
            (Added, false, Some(L_AC), true),
        ]
    );
    // Bob joined (added by Alice), then saw Alice's commit add Carol, whom he has no link with
    assert_eq!(
        lines(&net, 1, &g),
        [(Joined, true, None, true), (Added, false, None, true)]
    );
    assert_eq!(lines(&net, 2, &g), [(Joined, true, None, true)]);
    // The joiner's line names the inviter's link as who added it
    let joined = timeline(&net.dbs[1], &g, 10).expect("timeline");
    match &joined[0] {
        Line::Event(e) => assert_eq!(e.by_link, Some(L_AB)),
        Line::Message(_) => panic!("a line first"),
    }
}

#[test]
fn a_member_who_asked_to_leave_left_and_one_the_sequencer_removed_was_removed() {
    let mut net = Net::new();
    let g = net.family();
    let bob = member_of(&net, 1, &g);
    // Bob's leave proposal alone shows nothing anywhere: only the sequencer's commit makes it a line
    let outs = leave(&mut net.dbs[1], &g).expect("leave");
    assert!(
        !lines(&net, 1, &g).iter().any(|l| l.0 == Change::Left),
        "not left before the commit"
    );
    net.run(1, outs);
    use Change::*;
    assert_eq!(
        lines(&net, 0, &g).last(),
        Some(&(Left, false, Some(L_AB), false))
    );
    assert_eq!(lines(&net, 2, &g).last(), Some(&(Left, false, None, false)));
    assert_eq!(
        timeline(&net.dbs[1], &g, 10)
            .expect("bob's history stays readable")
            .into_iter()
            .filter_map(|l| match l {
                Line::Event(e) => Some((e.change, e.member == bob)),
                Line::Message(_) => None,
            })
            .next_back(),
        Some((Left, true))
    );

    // Carol never asked: her removal is "removed", by Alice, everywhere it is seen
    let carol = member_of(&net, 2, &g);
    let outs = remove(&mut net.dbs[0], &g, &carol).expect("remove");
    net.run(0, outs);
    assert_eq!(
        lines(&net, 0, &g).last(),
        Some(&(Removed, false, Some(L_AC), true))
    );
    assert_eq!(
        lines(&net, 2, &g).last(),
        Some(&(Removed, true, None, true))
    );
}

#[test]
fn lines_sit_between_the_messages_they_happened_between() {
    let mut net = Net::new();
    let g = net.family();
    let (_, outs) = send_text(&mut net.dbs[0], &g, "hello").expect("send");
    net.run(0, outs);
    let carol = member_of(&net, 2, &g);
    let outs = remove(&mut net.dbs[0], &g, &carol).expect("remove");
    net.run(0, outs);
    let (_, outs) = send_text(&mut net.dbs[0], &g, "just us").expect("send");
    net.run(0, outs);
    assert_eq!(
        texts_and_lines(&net, 1, &g),
        ["Joined", "Added", "hello", "Removed", "just us"]
    );
    // A window of the last message only: the lines older than it stay out, the newer ones stay in order
    let last: Vec<String> = timeline(&net.dbs[1], &g, 1)
        .expect("timeline")
        .into_iter()
        .map(|l| match l {
            Line::Event(e) => format!("{:?}", e.change),
            Line::Message(_) => "msg".into(),
        })
        .collect();
    assert_eq!(last, ["Removed", "msg"]);
}
