// SPDX-License-Identifier: AGPL-3.0-only
//! Invitations to a group ID this node already knows (PROTOCOL §28.2, GROUPS.md §6): on the three nodes of
//! `groups_tests`, Carol plays a contact of Bob's who learned the ID of Alice's group and invites Bob to a group of her
//! own under that ID, over their own link.

use super::tests::{L_AB, L_BC, Net};
use super::*;

/// Carol's invitation to Bob, over their link, claiming the ID and the name of Alice's group.
fn squat(net: &mut Net, g: &GroupId) -> Result<Invited> {
    on_invite(
        &mut net.dbs[1],
        &L_BC,
        &GroupInvite {
            group: *g,
            name: "Family".into(),
            suite: Suite::Classic.code(),
            members: 1,
            by_link: false,
        },
    )
}

fn lines(net: &Net, n: usize, g: &GroupId) -> Vec<events::EventLine> {
    events::timeline(&net.dbs[n], g, 100)
        .expect("timeline")
        .into_iter()
        .filter_map(|l| match l {
            events::Line::Event(e) => Some(e),
            events::Line::Message(_) => None,
        })
        .collect()
}

/// A pending invitation stays the first inviter's: a second one to the same ID from another contact neither replaces
/// it (the KeyPackage would go to that contact) nor disappears; it is kept as a conflict the owner sees.
#[test]
fn a_second_invitation_to_a_known_group_id_is_not_dropped() {
    let mut net = Net::new();
    let g = create(&mut net.dbs[0], "Family").expect("create");
    let outs = invite(&mut net.dbs[0], &g, &L_AB, false).expect("invite");
    net.run(0, outs);

    assert_eq!(
        squat(&mut net, &g).expect("carol's invitation"),
        Invited::Claimed
    );
    let d = detail(&net.dbs[1], &g).expect("detail");
    assert_eq!(d.info.status, Status::Invited);
    assert_eq!(d.via_link, Some(L_AB), "the first invitation stays Alice's");
    assert_eq!(d.claims, vec![L_BC], "the second inviter is shown");
    assert_eq!(d.info.name, "Family");
    // The same contact again: still one claim
    squat(&mut net, &g).expect("carol's invitation again");
    assert_eq!(detail(&net.dbs[1], &g).expect("detail").claims, vec![L_BC]);

    // Accepted: the KeyPackage goes to Alice, and Bob joins her group
    let outs = accept(&mut net.dbs[1], &g).expect("accept");
    assert!(
        outs.iter()
            .all(|o| matches!(o, Out::Link { link, .. } if *link == L_AB)),
        "{outs:?}"
    );
    net.run(1, outs);
    assert_eq!(
        detail(&net.dbs[1], &g).expect("detail").info.status,
        Status::Member
    );

    // The line stays in the conversation once joined; the same contact claiming the group again adds none
    let after = lines(&net, 1, &g);
    assert!(
        after
            .iter()
            .any(|e| e.change == events::Change::InviteConflict && e.member_link == Some(L_BC)),
        "{after:?}"
    );
    squat(&mut net, &g).expect("carol's invitation again");
    assert_eq!(lines(&net, 1, &g).len(), after.len());

    // A member who never had the claim pending: it is shown in the conversation, never dropped silently
    let mut net = Net::new();
    let g = net.family();
    let before = lines(&net, 1, &g).len();
    assert_eq!(
        squat(&mut net, &g).expect("carol's invitation"),
        Invited::Claimed
    );
    assert_eq!(
        detail(&net.dbs[1], &g).expect("detail").info.status,
        Status::Member
    );
    let now = lines(&net, 1, &g);
    assert_eq!(now.len(), before + 1, "the claim is shown");
    assert_eq!(
        now.last().map(|e| e.change),
        Some(events::Change::InviteConflict)
    );

    // Alice's own invitation again (a retry) is still not a claim
    let outs = invite(&mut net.dbs[0], &g, &L_AB, false).expect("invite again");
    net.run(0, outs);
    assert_eq!(lines(&net, 1, &g).len(), before + 1);
}
