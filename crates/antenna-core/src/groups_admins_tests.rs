// SPDX-License-Identifier: AGPL-3.0-only
//! Several admins (PROTOCOL §28.9, D-197) and read marks (§28.10, D-198) on the three nodes of `groups_tests`: Alice is
//! the sequencer with links to Bob and Carol, who have no link with each other.

use super::marks::State;
use super::tests::{L_AB, L_AC, Net};
use super::*;

const L_STRANGER: LinkId = LinkId([0x5a; 32]);

fn member(net: &Net, n: usize, g: &GroupId) -> MemberId {
    my_member_id(&net.dbs[n], g).expect("id").expect("id")
}

fn is_admin_at(net: &Net, at: usize, g: &GroupId, m: &MemberId) -> bool {
    detail(&net.dbs[at], g)
        .expect("detail")
        .members
        .iter()
        .any(|r| r.id == *m && r.admin)
}

/// The frames of `outs` for one link.
fn frames(outs: &[Out], link: &LinkId) -> Vec<GroupFrame> {
    outs.iter()
        .filter_map(|o| match o {
            Out::Frame { link: l, frame } if l == link => Some(frame.clone()),
            _ => None,
        })
        .collect()
}

#[test]
fn an_admin_the_creator_made_renames_the_group_and_removes_a_member() {
    let mut net = Net::new();
    let g = net.family();
    let (alice, bob, carol) = (
        member(&net, 0, &g),
        member(&net, 1, &g),
        member(&net, 2, &g),
    );
    for n in 0..3 {
        assert!(
            is_admin_at(&net, n, &g, &alice),
            "the creator is an admin at {n}"
        );
        assert!(!is_admin_at(&net, n, &g, &bob));
        let me = detail(&net.dbs[n], &g).expect("detail");
        assert!(me.members.iter().any(|r| r.id == alice && r.creator));
    }
    let (_, outs) =
        send_role(&mut net.dbs[0], &g, &bob, MemberRole::Admin).expect("make bob admin");
    net.run(0, outs);
    for n in 0..3 {
        assert!(is_admin_at(&net, n, &g, &bob), "bob is an admin at {n}");
    }
    assert!(detail(&net.dbs[1], &g).expect("detail").admin);
    assert!(!detail(&net.dbs[2], &g).expect("detail").admin);

    // Bob, not the sequencer, renames: Carol gets it through Alice
    let (_, outs) = send_details(
        &mut net.dbs[1],
        &g,
        GroupDetails {
            name: Some("Family 2".into()),
            photo: None,
            photo_removed: false,
        },
    )
    .expect("rename");
    net.run(1, outs);
    for n in 0..3 {
        assert_eq!(
            list(&net.dbs[n]).expect("list")[0].name,
            "Family 2",
            "node {n}"
        );
    }

    // Bob removes Carol: he asks, Alice commits
    let (_, outs) = send_role(&mut net.dbs[1], &g, &carol, MemberRole::Removed).expect("ask");
    let arrived = net.run(1, outs);
    assert!(
        arrived
            .iter()
            .any(|(n, a)| *n == 0 && *a == Arrived::RemoveAsked(carol)),
        "{arrived:?}"
    );
    assert_eq!(list(&net.dbs[2]).expect("list")[0].status, Status::Left);
    assert_eq!(list(&net.dbs[0]).expect("list")[0].members, 2);
    assert_eq!(list(&net.dbs[1]).expect("list")[0].members, 2);

    // Taken back: Bob is a member again, and can no longer rename
    let (_, outs) = send_role(&mut net.dbs[0], &g, &bob, MemberRole::Member).expect("unmake");
    net.run(0, outs);
    assert!(!is_admin_at(&net, 0, &g, &bob));
    assert!(!is_admin_at(&net, 1, &g, &bob));
    let err = send_details(
        &mut net.dbs[1],
        &g,
        GroupDetails {
            name: Some("Mine".into()),
            photo: None,
            photo_removed: false,
        },
    )
    .expect_err("not an admin");
    assert_eq!(err.code, code::FORBIDDEN);
}

/// Negative control of the admin check: Carol, a member but no admin, writes a `role` herself (her node's own check
/// bypassed, as a modified node would). Alice refuses it and stores nothing; Bob stays a member.
#[test]
fn a_role_from_a_member_who_is_not_an_admin_is_refused() {
    let mut net = Net::new();
    let g = net.family();
    let bob = member(&net, 1, &g);
    let err = send_role(&mut net.dbs[2], &g, &bob, MemberRole::Admin).expect_err("own check");
    assert_eq!(err.code, code::FORBIDDEN);
    let (_, outs) = send(
        &mut net.dbs[2],
        &g,
        GroupMessageType::Role,
        GroupBody::Role(GroupRole {
            member: bob,
            role: MemberRole::Admin,
        }),
        None,
    )
    .expect("forged");
    let f = frames(&outs, &L_AC);
    assert_eq!(f.len(), 1);
    let err = on_frame(&mut net.dbs[0], &L_AC, &f[0]).expect_err("refused");
    assert_eq!(err.code, code::FORBIDDEN, "{err:?}");
    assert!(!is_admin_at(&net, 0, &g, &bob));

    // A forged removal is refused the same way: Carol cannot have Bob removed
    let (_, outs) = send(
        &mut net.dbs[2],
        &g,
        GroupMessageType::Role,
        GroupBody::Role(GroupRole {
            member: bob,
            role: MemberRole::Removed,
        }),
        None,
    )
    .expect("forged");
    let err = on_frame(&mut net.dbs[0], &L_AC, &frames(&outs, &L_AC)[0]).expect_err("refused");
    assert_eq!(err.code, code::FORBIDDEN);
    assert_eq!(list(&net.dbs[0]).expect("list")[0].members, 3);
}

#[test]
fn the_creator_stays_an_admin() {
    let mut net = Net::new();
    let g = net.family();
    let (alice, bob) = (member(&net, 0, &g), member(&net, 1, &g));
    let (_, outs) = send_role(&mut net.dbs[0], &g, &bob, MemberRole::Admin).expect("admin");
    net.run(0, outs);
    for role in [MemberRole::Member, MemberRole::Removed] {
        let err = send_role(&mut net.dbs[1], &g, &alice, role).expect_err("creator");
        assert_eq!(err.code, code::BAD_REQUEST);
        // Written anyway by a modified node: refused at Alice
        let (_, outs) = send(
            &mut net.dbs[1],
            &g,
            GroupMessageType::Role,
            GroupBody::Role(GroupRole {
                member: alice,
                role,
            }),
            None,
        )
        .expect("forged");
        let err = on_frame(&mut net.dbs[0], &L_AB, &frames(&outs, &L_AB)[0]).expect_err("refused");
        assert_eq!(err.code, code::BAD_REQUEST);
    }
    assert!(is_admin_at(&net, 0, &g, &alice));
}

#[test]
fn a_member_reads_and_the_author_sees_who_read_it() {
    let mut net = Net::new();
    let g = net.family();
    let (bob, carol) = (member(&net, 1, &g), member(&net, 2, &g));
    let (id, outs) = send_text(&mut net.dbs[0], &g, "dinner at 8").expect("send");
    net.run(0, outs);
    let (_, outs) = send_read(&mut net.dbs[1], &g, &id)
        .expect("read")
        .expect("something to tell");
    net.run(1, outs);
    let m = marks::of_message(&net.dbs[0], &g, &id)
        .expect("marks")
        .expect("own");
    let st = |who: &MemberId| m.iter().find(|x| x.member == *who).expect("mark").clone();
    assert_eq!(st(&bob).state, State::Read);
    assert!(st(&bob).read_at.is_some());
    assert_ne!(st(&carol).state, State::Read);
    assert_eq!(marks::Counts::of(&m).read, 1);
    // Told once: the same again says nothing
    assert!(
        send_read(&mut net.dbs[1], &g, &id)
            .expect("again")
            .is_none()
    );
    // A read is not a message of the conversation, and not a head of the next one
    assert!(
        messages(&net.dbs[0], &g, 100)
            .expect("messages")
            .iter()
            .all(|x| matches!(x.body, GroupBody::Text(_)))
    );
    let (next, outs) = send_text(&mut net.dbs[1], &g, "ok").expect("send");
    net.run(1, outs);
    let stored = message_by_id(&net.dbs[1], &g, &next)
        .expect("get")
        .expect("stored");
    assert_eq!(stored.author, bob);
    // Carol reads too: everyone
    let (_, outs) = send_read(&mut net.dbs[2], &g, &next)
        .expect("read")
        .expect("tell");
    net.run(2, outs);
    let m = marks::of_message(&net.dbs[0], &g, &id)
        .expect("marks")
        .expect("own");
    assert_eq!(
        marks::Counts::of(&m),
        marks::Counts {
            delivered: 2,
            read: 2,
            recipients: 2
        }
    );
}

/// Negative controls of the read marks: a read over the link of a contact who is not a member, and a read a member
/// wrote before its removal, mark nothing.
#[test]
fn a_forged_read_marks_nothing() {
    let mut net = Net::new();
    let g = net.family();
    let carol = member(&net, 2, &g);
    let (id, outs) = send_text(&mut net.dbs[0], &g, "hello").expect("send");
    net.run(0, outs);

    // Bob's read, replayed by a contact of Alice who is not in the group
    let (_, outs) = send_read(&mut net.dbs[1], &g, &id)
        .expect("read")
        .expect("tell");
    let f = frames(&outs, &L_AB);
    let err = on_frame(&mut net.dbs[0], &L_STRANGER, &f[0]).expect_err("not a member");
    assert_eq!(err.code, code::FORBIDDEN);
    let m = marks::of_message(&net.dbs[0], &g, &id)
        .expect("marks")
        .expect("own");
    assert_eq!(marks::Counts::of(&m).read, 0);

    // Carol writes a read, then is removed before it arrives: it counts for nothing
    let (_, outs) = send_read(&mut net.dbs[2], &g, &id)
        .expect("read")
        .expect("tell");
    let late = frames(&outs, &L_AC);
    let outs = remove(&mut net.dbs[0], &g, &carol).expect("remove");
    net.run(0, outs);
    let _ = on_frame(&mut net.dbs[0], &L_AC, &late[0]);
    let m = marks::of_message(&net.dbs[0], &g, &id)
        .expect("marks")
        .expect("own");
    assert!(
        m.iter().all(|x| x.member != carol),
        "a removed member is not counted"
    );
    let read: Option<i64> = net.dbs[0]
        .conn()
        .query_row(
            "SELECT read_ms FROM group_marks WHERE msg_id = ?1 AND member_id = ?2",
            params![&id.0[..], &carol.0[..]],
            |r| r.get(0),
        )
        .expect("row");
    assert_eq!(read, None, "the removed member's read was not applied");
}

#[test]
fn a_blocked_group_leaves_and_refuses_its_invitations() {
    let mut net = Net::new();
    let g = net.family();
    let outs = set_flags(&mut net.dbs[2], &g, None, Some(true)).expect("block");
    net.run(2, outs);
    assert_eq!(list(&net.dbs[2]).expect("list")[0].status, Status::Left);
    assert_eq!(flags(&net.dbs[2], &g).expect("flags"), (true, true));
    assert_eq!(list(&net.dbs[0]).expect("list")[0].members, 2);
    let inv = GroupInvite {
        group: g,
        name: "Family".into(),
        suite: 3,
        members: 2,
        by_link: false,
    };
    assert_eq!(
        on_invite(&mut net.dbs[2], &L_AC, &inv).expect("refused quietly"),
        Invited::Known
    );

    // An invitation blocked before it was answered: declined, kept, refused again
    let mut net = Net::new();
    let g = create(&mut net.dbs[0], "Neighbours").expect("create");
    let outs = invite(&mut net.dbs[0], &g, &L_AB, false).expect("invite");
    net.run(0, outs);
    let outs = set_flags(&mut net.dbs[1], &g, None, Some(true)).expect("block");
    assert_eq!(outs.len(), 1, "the inviter is told");
    net.run(1, outs);
    let again = GroupInvite {
        group: g,
        name: "Neighbours".into(),
        suite: 3,
        members: 1,
        by_link: false,
    };
    assert_eq!(
        on_invite(&mut net.dbs[1], &L_AB, &again).expect("refused"),
        Invited::Known
    );
    assert_eq!(list(&net.dbs[1]).expect("list")[0].status, Status::Left);
    // Mute alone changes nothing else
    let outs = set_flags(&mut net.dbs[0], &g, Some(true), None).expect("mute");
    assert!(outs.is_empty());
    assert_eq!(flags(&net.dbs[0], &g).expect("flags"), (true, false));
}

/// The owner's "Read receipts" switch (D-200) in a group: a reader switched off tells nothing; an author switched off
/// takes no read and shows none, also one taken before.
#[test]
fn the_read_receipts_switch_holds_in_groups() {
    let mut net = Net::new();
    let g = net.family();
    let bob = member(&net, 1, &g);
    let (id, outs) = send_text(&mut net.dbs[0], &g, "dinner").expect("send");
    net.run(0, outs);
    net.dbs[1].meta_set("read_receipts", "off").expect("off");
    assert!(
        send_read(&mut net.dbs[1], &g, &id).expect("read").is_none(),
        "bob is off"
    );
    net.dbs[1].meta_set("read_receipts", "on").expect("on");
    assert!(
        send_read(&mut net.dbs[1], &g, &id)
            .expect("again")
            .is_none(),
        "read while off stays untold"
    );

    let (id2, outs) = send_text(&mut net.dbs[0], &g, "lunch").expect("send");
    net.run(0, outs);
    let (_, outs) = send_read(&mut net.dbs[1], &g, &id2)
        .expect("read")
        .expect("told");
    net.run(1, outs);
    let read_of = |net: &Net, id: &MessageId| {
        let m = marks::of_message(&net.dbs[0], &g, id)
            .expect("marks")
            .expect("own");
        m.iter().find(|x| x.member == bob).expect("bob").read_at
    };
    assert!(read_of(&net, &id2).is_some());
    net.dbs[0].meta_set("read_receipts", "off").expect("off");
    assert!(read_of(&net, &id2).is_none(), "hidden while off");
    let (id3, outs) = send_text(&mut net.dbs[0], &g, "tea").expect("send");
    net.run(0, outs);
    let (_, outs) = send_read(&mut net.dbs[1], &g, &id3)
        .expect("read")
        .expect("told");
    net.run(1, outs);
    net.dbs[0].meta_set("read_receipts", "on").expect("on");
    assert!(read_of(&net, &id2).is_some(), "shown again");
    assert!(
        read_of(&net, &id3).is_none(),
        "a read that came while off was not taken"
    );
}

/// An admin cannot keep its role by claiming a far-off clock (PROTOCOL §28.4, §28.9): Bob's own `role` with the largest
/// clock the envelope allows is ordered by the clock each member computes, and the creator's later change wins at every
/// node.
#[test]
fn the_creator_takes_back_an_admin_who_pushed_the_clock() {
    let mut net = Net::new();
    let g = net.family();
    let bob = member(&net, 1, &g);
    let (_, outs) = send_role(&mut net.dbs[0], &g, &bob, MemberRole::Admin).expect("admin");
    net.run(0, outs);
    super::tests::plant_clock(&net.dbs[1], &g, (1 << 62) - 1);
    let (_, outs) = send_role(&mut net.dbs[1], &g, &bob, MemberRole::Admin).expect("bob again");
    net.run(1, outs);
    let r = send_role(&mut net.dbs[0], &g, &bob, MemberRole::Member);
    assert!(
        r.is_ok(),
        "the creator cannot take bob's admin role back: {:?}",
        r.as_ref().err()
    );
    net.run(0, r.expect("checked").1);
    for n in 0..3 {
        assert!(
            !is_admin_at(&net, n, &g, &bob),
            "bob is still an admin at node {n}"
        );
    }
}

/// A role change names the change it replaces among its parents (PROTOCOL §28.4): a member whose clock for that change
/// is far ahead of the creator's (clocks differ between members when someone forged parents) still orders the creator's
/// change after it.
#[test]
fn a_role_change_comes_after_the_one_it_replaces_wherever_clocks_differ() {
    let mut net = Net::new();
    let g = net.family();
    let bob = member(&net, 1, &g);
    let (grant, outs) = send_role(&mut net.dbs[0], &g, &bob, MemberRole::Admin).expect("admin");
    net.run(0, outs);
    let (_, outs) = send_text(&mut net.dbs[0], &g, "welcome, admin").expect("text");
    net.run(0, outs);
    // Carol's clock for the grant is far ahead of Alice's
    let far = 1_i64 << 40;
    let conn = net.dbs[2].conn();
    conn.execute(
        "UPDATE group_messages SET lamport = ?3 WHERE group_id = ?1 AND id = ?2",
        params![&g.0[..], &grant.0[..], far],
    )
    .expect("carol's clock");
    conn.execute(
        "UPDATE group_admins SET lamport = ?2 WHERE group_id = ?1",
        params![&g.0[..], far],
    )
    .expect("carol's role clock");
    let (demote, outs) = send_role(&mut net.dbs[0], &g, &bob, MemberRole::Member).expect("back");
    net.run(0, outs);
    for n in 0..3 {
        assert!(
            !is_admin_at(&net, n, &g, &bob),
            "bob is still an admin at node {n}"
        );
    }
    let env: Vec<u8> = net.dbs[2]
        .conn()
        .query_row(
            "SELECT envelope FROM group_messages WHERE group_id = ?1 AND id = ?2",
            params![&g.0[..], &demote.0[..]],
            |r| r.get(0),
        )
        .expect("stored at carol");
    let env: GroupEnvelope = antenna_proto::from_cbor(&env).expect("envelope");
    let core: GroupEnvelopeCore = antenna_proto::from_cbor(&env.core).expect("core");
    assert!(core.parents.contains(&grant), "the grant is a parent");
    assert_eq!(core.parents.len(), 2, "with the newest message");
}

fn admins_at(net: &Net, at: usize, g: &GroupId) -> Vec<MemberId> {
    let mut v: Vec<MemberId> = detail(&net.dbs[at], g)
        .expect("detail")
        .members
        .iter()
        .filter(|r| r.admin)
        .map(|r| r.id)
        .collect();
    v.sort_by_key(|m| m.0);
    v
}

/// Two admins take each other's rights back at the same moment, each before hearing of the other's change, and the
/// sequencer gets the two in either order: every member ends with the same admins, and a rename after it holds
/// everywhere or nowhere.
#[test]
fn admins_who_take_each_other_back_at_once_end_with_the_same_admins_everywhere() {
    for bob_first in [true, false] {
        let mut net = Net::new();
        let g = net.family();
        let (bob, carol) = (member(&net, 1, &g), member(&net, 2, &g));
        for m in [bob, carol] {
            let (_, outs) = send_role(&mut net.dbs[0], &g, &m, MemberRole::Admin).expect("admin");
            net.run(0, outs);
        }
        let (_, from_bob) =
            send_role(&mut net.dbs[1], &g, &carol, MemberRole::Member).expect("bob takes back");
        let (_, from_carol) =
            send_role(&mut net.dbs[2], &g, &bob, MemberRole::Member).expect("carol takes back");
        // Each goes to Alice, who passes it on to the other: Bob and Carol each have their own change first
        let order = if bob_first {
            [(1, from_bob), (2, from_carol)]
        } else {
            [(2, from_carol), (1, from_bob)]
        };
        for (n, outs) in order {
            net.run_lenient(n, outs);
        }
        let at_alice = admins_at(&net, 0, &g);
        for n in 1..3 {
            assert_eq!(
                admins_at(&net, n, &g),
                at_alice,
                "node {n} has other admins than the sequencer (bob first at alice: {bob_first})"
            );
        }
        // Whoever is an admin on their own node renames; the name ends the same everywhere
        for (n, name) in [(1, "Bob's family"), (2, "Carol's family")] {
            if detail(&net.dbs[n], &g).expect("detail").admin {
                let (_, outs) = send_details(
                    &mut net.dbs[n],
                    &g,
                    GroupDetails {
                        name: Some(name.into()),
                        photo: None,
                        photo_removed: false,
                    },
                )
                .expect("rename");
                net.run_lenient(n, outs);
            }
        }
        let name = list(&net.dbs[0]).expect("list")[0].name.clone();
        for n in 1..3 {
            assert_eq!(
                list(&net.dbs[n]).expect("list")[0].name,
                name,
                "node {n} (bob first at alice: {bob_first})"
            );
        }
    }
}
