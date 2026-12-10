// SPDX-License-Identifier: AGPL-3.0-only
//! A group's link (D-197, later 2026-12-02, amended 2026-12-07) on the nodes of `groups_tests`: Alice, the creator,
//! and Bob over `L_AB`, the link Bob made by opening Alice's link to join. Nothing joins by itself; the link's group
//! is asked about at once.

use antenna_proto::envelope::LinkId;
use antenna_proto::group::{GroupId, GroupInvite};
use rusqlite::params;

use super::super::tests::{L_AB, Net};
use super::super::{
    LinkBody, Out, Status, accept, create, decline, detail, invite, list, set_flags,
};
use super::{TAKE_FOR_MS, Taken, on_invite, opened_here};
use crate::store::Db;

const NOW: u64 = 1_800_000_000_000;

/// Alice's invitation to `g` over `L_AB`, as her node sends it.
fn invitation(net: &mut Net, g: &GroupId, by_link: bool) -> GroupInvite {
    let outs = invite(&mut net.dbs[0], g, &L_AB, by_link).expect("invite");
    match outs.as_slice() {
        [
            Out::Link {
                body: LinkBody::Invite(i),
                ..
            },
        ] => i.clone(),
        other => panic!("one invitation: {other:?}"),
    }
}

fn status(db: &Db, g: &GroupId) -> Option<Status> {
    list(db)
        .expect("list")
        .into_iter()
        .find(|i| i.id == *g)
        .map(|i| i.status)
}

/// Bob's node made `L_AB` by opening Alice's link at `NOW`.
fn bob_opened_the_link(net: &Net) {
    link_row(&net.dbs[1], &L_AB, "joiner", "link", NOW);
}

/// Bob's node takes Alice's invitation; it never sends anything by itself.
fn take(net: &mut Net, inv: &GroupInvite, opened: Option<u64>) -> Taken {
    on_invite(&mut net.dbs[1], &L_AB, inv, opened, NOW).expect("taken")
}

/// The link's group is asked about at once and waits for Bob's Join; his accept then brings him in.
#[test]
fn the_links_group_is_asked_about_and_joins_only_on_the_owners_accept() {
    let mut net = Net::new();
    bob_opened_the_link(&net);
    let g = create(&mut net.dbs[0], "Family").expect("create");
    let inv = invitation(&mut net, &g, true);
    assert!(inv.by_link);
    assert_eq!(take(&mut net, &inv, Some(NOW - 5_000)), Taken::Asking);
    assert_eq!(status(&net.dbs[1], &g), Some(Status::Invited));
    let d = detail(&net.dbs[1], &g).expect("detail");
    assert!(d.by_link);
    assert_eq!(d.invite_members, 1);
    assert_eq!(
        list(&net.dbs[0]).expect("list")[0].members,
        1,
        "not in by itself"
    );
    // The creator's node tries again: the same question, nothing more
    let again = invitation(&mut net, &g, true);
    assert_eq!(take(&mut net, &again, Some(NOW)), Taken::Asking);
    // Join
    let outs = accept(&mut net.dbs[1], &g).expect("accept");
    net.run(1, outs);
    assert_eq!(status(&net.dbs[1], &g), Some(Status::Member));
    assert_eq!(list(&net.dbs[0]).expect("list")[0].members, 2);
    let d = detail(&net.dbs[1], &g).expect("detail");
    assert!(
        !d.by_link && d.invite_members == 0,
        "only a pending invitation"
    );
}

/// One link, one question: an invitation to any other group of the creator waits in the list, flagged or not, also
/// after the first was declined (its row is gone, the link keeps which group was first).
#[test]
fn another_group_over_the_same_link_waits_in_the_list() {
    let mut net = Net::new();
    bob_opened_the_link(&net);
    let g = create(&mut net.dbs[0], "Family").expect("create");
    let inv = invitation(&mut net, &g, true);
    assert_eq!(take(&mut net, &inv, Some(NOW)), Taken::Asking);
    let other = create(&mut net.dbs[0], "Work").expect("create");
    let flagged = invitation(&mut net, &other, true);
    assert_eq!(take(&mut net, &flagged, Some(NOW)), Taken::Waiting);
    assert!(!detail(&net.dbs[1], &other).expect("detail").by_link);
    let plain = invitation(&mut net, &other, false);
    assert_eq!(take(&mut net, &plain, Some(NOW)), Taken::Waiting);

    // Bob declines both; a third group flagged over the link is still not the first
    for x in [g, other] {
        let outs = decline(&mut net.dbs[1], &x).expect("decline");
        net.run(1, outs);
    }
    let third = create(&mut net.dbs[0], "Club").expect("create");
    let flagged = invitation(&mut net, &third, true);
    assert_eq!(take(&mut net, &flagged, Some(NOW)), Taken::Waiting);
    assert_eq!(status(&net.dbs[1], &third), Some(Status::Invited));
}

/// Without the flag, over a link this node did not open, a blocked contact (`None`) or too long after the link was
/// made, the invitation is an ordinary one in the list.
#[test]
fn only_a_flagged_invitation_over_a_link_this_node_opened_lately_is_asked_about() {
    for (flag, opened) in [
        (false, Some(NOW)),
        (true, None),
        (true, Some(NOW - TAKE_FOR_MS - 1)),
    ] {
        let mut net = Net::new();
        bob_opened_the_link(&net);
        let g = create(&mut net.dbs[0], "Family").expect("create");
        let inv = invitation(&mut net, &g, flag);
        assert_eq!(
            take(&mut net, &inv, opened),
            Taken::Waiting,
            "{flag} {opened:?}"
        );
        assert_eq!(status(&net.dbs[1], &g), Some(Status::Invited));
        assert!(!detail(&net.dbs[1], &g).expect("detail").by_link);
    }
    // No link row at all (the link is gone): an ordinary invitation
    let mut net = Net::new();
    let g = create(&mut net.dbs[0], "Family").expect("create");
    let inv = invitation(&mut net, &g, true);
    assert_eq!(take(&mut net, &inv, Some(NOW)), Taken::Waiting);
}

/// A group the person blocked (or left) stays out: its link does not reopen it.
#[test]
fn a_blocked_group_is_not_reopened_by_its_link() {
    let mut net = Net::new();
    bob_opened_the_link(&net);
    let g = create(&mut net.dbs[0], "Family").expect("create");
    let inv = invitation(&mut net, &g, true);
    assert_eq!(take(&mut net, &inv, Some(NOW)), Taken::Asking);
    let outs = set_flags(&mut net.dbs[1], &g, None, Some(true)).expect("block");
    net.run(1, outs);
    assert_eq!(status(&net.dbs[1], &g), Some(Status::Left));
    let again = invitation(&mut net, &g, true);
    assert_eq!(take(&mut net, &again, Some(NOW)), Taken::NotShown);
    assert_eq!(status(&net.dbs[1], &g), Some(Status::Left));
}

/// A link row of the given side and way it was made (only the columns `opened_here` reads matter).
fn link_row(db: &Db, link: &LinkId, role: &str, via: &str, created_ms: u64) {
    let conn = db.conn();
    conn.execute(
        "INSERT INTO contacts(label, trust, created_ms) VALUES (?1, 2, 0)",
        params![format!("{role}-{via}-{}", link.0[0])],
    )
    .expect("contact");
    let contact = conn.last_insert_rowid();
    conn.execute(
        "INSERT INTO links(link_id, contact_id, role, net_mode, state, created_ms, transcript_hash, pairing_kx,
           local_secret, peer_endpoint, peer_addrs, root_ed25519_seed, root_ed25519_pk, root_mldsa_seed, root_mldsa_vk,
           peer_root_ed25519, peer_root_mldsa, sig_local_addr, sig_remote_addr, via)
         VALUES (?1, ?2, ?3, 'auto', 'active', ?4, x'00', '', x'00', x'00', x'00', x'00', x'00', x'00', x'00', x'00',
           x'00', '', '', ?5)",
        params![&link.0[..], contact, role, created_ms as i64, via],
    )
    .expect("link");
}

#[test]
fn a_link_is_opened_here_only_on_the_joiners_side_of_a_shared_invite() {
    let net = Net::new();
    let db = &net.dbs[1];
    let cases = [
        ("joiner", "link", true),
        ("joiner", "qr", true),
        ("inviter", "link", false),
        ("inviter", "qr", false),
        ("joiner", "username", false),
        ("joiner", "code", false),
    ];
    for (i, (role, via, opened)) in cases.iter().enumerate() {
        let link = LinkId([u8::try_from(i).expect("few") + 1; 32]);
        link_row(db, &link, role, via, NOW);
        assert_eq!(
            opened_here(db.conn(), &link).expect("read"),
            opened.then_some(NOW),
            "{role} through {via}"
        );
    }
    assert_eq!(
        opened_here(db.conn(), &LinkId([0xee; 32])).expect("read"),
        None
    );
}
