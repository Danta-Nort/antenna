// SPDX-License-Identifier: AGPL-3.0-only
//! Members who are contacts (PROTOCOL §28.12, GROUPS.md §2.3 step 3, D-224) on three nodes' databases: Alice (the
//! sequencer) has links with Bob and Carol; Bob and Carol, members through Alice, also have their own link [`L_BC`].

use super::contacts::{self, Outcome};
use super::files::{
    MAX_LEVEL, STRANGER_LEVEL, Source, author_link, receive_level, serve_links, source,
};
use super::tests::{L_AB, L_AC, L_BC, Net};
use super::*;
use antenna_proto::group::GroupContact;
use antenna_proto::picture::PicturePhoto;

fn member(db: &Db, g: &GroupId) -> MemberId {
    let (_, grp) = load_group(db.conn(), g).expect("group");
    MemberId(grp.member_id())
}

/// Carol's hello over her link with Bob, and everything it sets off.
fn recognise(net: &mut Net, g: &GroupId) {
    let hello = contacts::hello(&mut net.dbs[2], g, &L_BC)
        .expect("hello")
        .expect("a first hello");
    net.run(2, vec![hello]);
}

fn contact_of(db: &Db, g: &GroupId, m: &MemberId) -> Option<LinkId> {
    contacts_of(db, g)
        .expect("contacts")
        .into_iter()
        .find(|(id, _)| id == m)
        .and_then(|(_, l)| l)
}

/// GROUPS.md §2.3 step 3: Bob and Carol are contacts. Before they tell each other, each is a stranger to the other
/// (level 1, through the sequencer). After Carol's hello, Bob's reply and Carol's confirmation over their own link, each
/// knows the other as that contact: files come over that link at its level, are served over it, and carry the
/// contact's name. Frames still travel through the sequencer.
#[test]
fn members_who_are_contacts_recognise_each_other_over_their_own_link() {
    let mut net = Net::new();
    let g = net.family();
    let (bob, carol) = (member(&net.dbs[1], &g), member(&net.dbs[2], &g));
    let stranger = Source {
        link: L_AC,
        via_sequencer: true,
    };
    assert_eq!(
        source(&net.dbs[2], &g, &bob).expect("carol"),
        Some(stranger)
    );
    assert_eq!(receive_level(&stranger, 3), STRANGER_LEVEL);
    assert_eq!(contact_of(&net.dbs[2], &g, &bob), None);

    recognise(&mut net, &g);
    let own = |link| {
        Some(Source {
            link,
            via_sequencer: false,
        })
    };
    assert_eq!(source(&net.dbs[2], &g, &bob).expect("carol"), own(L_BC));
    assert_eq!(source(&net.dbs[1], &g, &carol).expect("bob"), own(L_BC));
    let from_bob = source(&net.dbs[2], &g, &bob).expect("carol").expect("own");
    for level in 1..=5 {
        assert_eq!(receive_level(&from_bob, level), level.min(MAX_LEVEL));
    }
    assert_eq!(contact_of(&net.dbs[2], &g, &bob), Some(L_BC));
    assert_eq!(contact_of(&net.dbs[1], &g, &carol), Some(L_BC));
    assert!(serve_links(&net.dbs[1], &g).expect("bob").contains(&L_BC));
    assert!(serve_links(&net.dbs[2], &g).expect("carol").contains(&L_BC));
    // Frames still travel the star: nothing is bound to their link
    assert!(
        members_of(&net.dbs[2], &g)
            .expect("members")
            .iter()
            .all(|(_, l)| l.as_ref() != Some(&L_BC))
    );
    let (_, outs) = send_text(&mut net.dbs[2], &g, "hi").expect("text");
    assert!(
        outs.iter()
            .all(|o| matches!(o, Out::Frame { link, .. } if *link == L_AC))
    );
    net.run(2, outs);
    // Once is enough
    assert!(
        contacts::hello(&mut net.dbs[2], &g, &L_BC)
            .expect("hello")
            .is_none()
    );
    // A removed member is nobody's contact in the group any more
    let outs = remove(&mut net.dbs[0], &g, &carol).expect("remove");
    net.run(0, outs);
    assert_eq!(contact_of(&net.dbs[1], &g, &carol), None);
    assert!(!serve_links(&net.dbs[1], &g).expect("bob").contains(&L_BC));
}

/// A word that does not hold leaves the member a stranger, with one system line: a signature made for another link,
/// a member already bound to another link (Alice, the sequencer), and this node's own member.
#[test]
fn a_contacts_word_that_does_not_hold_leaves_the_member_a_stranger() {
    let mut net = Net::new();
    let g = net.family();
    let (alice, bob, carol) = (
        member(&net.dbs[0], &g),
        member(&net.dbs[1], &g),
        member(&net.dbs[2], &g),
    );
    // Carol's real word for her link with Bob, shown on another link of Bob's: the tag is that link's, the signature
    // is not
    let Some(Out::Link {
        body: LinkBody::Contact(real),
        ..
    }) = contacts::hello(&mut net.dbs[2], &g, &L_BC).expect("hello")
    else {
        panic!("a hello")
    };
    let other = LinkId([0xbd; 32]);
    let moved = GroupContact {
        tag: contacts::tag(&g, &other),
        ..real.clone()
    };
    let c = contacts::on_word(&mut net.dbs[1], &other, &moved)
        .expect("word")
        .expect("bob's group");
    assert_eq!(c.outcome, Outcome::Mismatch);
    assert!(c.out.is_empty(), "no answer to a word that did not hold");
    assert_eq!(contact_of(&net.dbs[1], &g, &carol), None);
    // A word claiming the sequencer, bound at Bob to his link with Alice
    let forged = GroupContact {
        member: alice,
        ..real.clone()
    };
    let c = contacts::on_word(&mut net.dbs[1], &L_BC, &forged)
        .expect("word")
        .expect("bob's group");
    assert_eq!(c.outcome, Outcome::Mismatch);
    // A word naming Bob's own member
    let mine = GroupContact {
        member: bob,
        ..real.clone()
    };
    let c = contacts::on_word(&mut net.dbs[1], &L_BC, &mine)
        .expect("word")
        .expect("bob's group");
    assert_eq!(c.outcome, Outcome::Mismatch);
    assert_eq!(
        source(&net.dbs[1], &g, &carol)
            .expect("bob")
            .map(|s| s.via_sequencer),
        Some(true)
    );
    let lines: Vec<_> = events::timeline(&net.dbs[1], &g, 100)
        .expect("lines")
        .into_iter()
        .filter(
            |l| matches!(l, events::Line::Event(e) if e.change == events::Change::ContactMismatch),
        )
        .collect();
    assert_eq!(lines.len(), 2, "one line per contact and group: {lines:?}");
    // A word on a link bound in the group is not a contact's word to check: Alice is known already
    let c = contacts::on_word(
        &mut net.dbs[1],
        &L_AB,
        &GroupContact {
            tag: contacts::tag(&g, &L_AB),
            ..real
        },
    )
    .expect("word")
    .expect("bob's group");
    assert_eq!(c.outcome, Outcome::Ignored);
    // A tag of no group of this node's: nothing
    let none = GroupContact {
        tag: [9; 32],
        member: carol,
        sig: vec![1; 64],
        step: GroupContact::HELLO,
    };
    assert!(
        contacts::on_word(&mut net.dbs[1], &L_BC, &none)
            .expect("word")
            .is_none()
    );
    let _ = L_AC;
}

/// D-224: the group's photo is checked at the level of the admin who set it. Carol, made an admin by Alice, sets a
/// photo: at Bob it is a stranger's (no link) until Bob and Carol recognise each other, never Alice's; Alice's own
/// photo keeps Alice's link.
#[test]
fn a_group_photo_is_checked_at_its_admins_level_not_the_sequencers() {
    let mut net = Net::new();
    let g = net.family();
    let (alice, carol) = (member(&net.dbs[0], &g), member(&net.dbs[2], &g));
    let (_, outs) = send_role(&mut net.dbs[0], &g, &carol, MemberRole::Admin).expect("admin");
    net.run(0, outs);
    let photo = |net: &mut Net, n: usize, b: u8| {
        let (_, outs) = send_details(
            &mut net.dbs[n],
            &g,
            GroupDetails {
                name: None,
                photo: Some(PicturePhoto {
                    mime: "image/jpeg".into(),
                    data: vec![b; 64],
                }),
                photo_removed: false,
            },
        )
        .expect("photo");
        net.run(n, outs);
    };
    photo(&mut net, 2, 1);
    let p = details::photo(net.dbs[1].conn(), &g)
        .expect("photo")
        .expect("carol's photo at bob");
    assert_eq!(p.author, Some(carol));
    assert_eq!(
        author_link(&net.dbs[1], &g, p.author.as_ref()).expect("link"),
        None,
        "a stranger admin's photo is a stranger's, not the sequencer's"
    );
    recognise(&mut net, &g);
    assert_eq!(
        author_link(&net.dbs[1], &g, p.author.as_ref()).expect("link"),
        Some(L_BC)
    );
    photo(&mut net, 0, 2);
    let p = details::photo(net.dbs[1].conn(), &g)
        .expect("photo")
        .expect("alice's photo at bob");
    assert_eq!(p.author, Some(alice));
    assert_eq!(
        author_link(&net.dbs[1], &g, p.author.as_ref()).expect("link"),
        Some(L_AB)
    );
    assert_eq!(author_link(&net.dbs[1], &g, None).expect("link"), None);
}
