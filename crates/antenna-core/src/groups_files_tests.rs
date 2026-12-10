// SPDX-License-Identifier: AGPL-3.0-only
//! The rules of group files (PROTOCOL §28.5, D-172) on three nodes' databases: Alice (the sequencer) has links with Bob
//! and Carol, Bob and Carol have none with each other.

use super::files::{
    MAX_LEVEL, STRANGER_LEVEL, Source, file_level, file_of, is_authors_link, receive_level,
    serve_links, source,
};
use super::tests::{L_AB, L_AC, Net};
use super::*;
use antenna_proto::files::{Manifest, SenderCheck, Verdict};

fn member(db: &Db, g: &GroupId) -> MemberId {
    let (_, grp) = load_group(db.conn(), g).expect("group");
    MemberId(grp.member_id())
}

fn file(id: u8) -> GroupFile {
    GroupFile {
        manifest: Manifest {
            v: 0,
            file_id: [id; 16],
            name: "IMG_0002.MOV".into(),
            mime: "video/quicktime".into(),
            size: 1000,
            blake3: [1; 32],
            blob: [2; 32],
            blob_size: antenna_files::crypt::ciphertext_len(1000),
            sender_check: SenderCheck {
                verdict: Verdict::Clean,
                findings: vec![],
            },
            created_ms: 1,
        },
        secret: [id; 32],
        original: true,
        preview: None,
        dims: Some((1920, 1080)),
        duration_ms: Some(2000),
    }
}

/// A node serves its group files only over the links of the other members of the current epoch: Alice over both,
/// Bob over his one link; after Carol is removed Alice no longer serves Carol, and Carol, out of the group, serves
/// nobody.
#[test]
fn a_group_file_is_served_only_to_the_current_members_links() {
    let mut net = Net::new();
    let g = net.family();
    assert_eq!(serve_links(&net.dbs[0], &g).expect("a"), [L_AB, L_AC]);
    assert_eq!(serve_links(&net.dbs[1], &g).expect("b"), [L_AB]);
    assert_eq!(serve_links(&net.dbs[2], &g).expect("c"), [L_AC]);
    let carol = member(&net.dbs[2], &g);
    let outs = remove(&mut net.dbs[0], &g, &carol).expect("remove");
    net.run(0, outs);
    assert_eq!(serve_links(&net.dbs[0], &g).expect("a"), [L_AB]);
    assert_eq!(serve_links(&net.dbs[1], &g).expect("b"), [L_AB]);
    assert!(
        serve_links(&net.dbs[2], &g).expect("c").is_empty(),
        "a removed member serves the group nothing"
    );
}

/// A member fetches over the link with the author when it has one, otherwise from the sequencer; the sequencer has a
/// link with every member.
#[test]
fn a_member_fetches_from_the_author_or_else_from_the_sequencer() {
    let mut net = Net::new();
    let g = net.family();
    let (alice, bob, carol) = (
        member(&net.dbs[0], &g),
        member(&net.dbs[1], &g),
        member(&net.dbs[2], &g),
    );
    let direct = |link| {
        Some(Source {
            link,
            via_sequencer: false,
        })
    };
    assert_eq!(source(&net.dbs[1], &g, &alice).expect("b"), direct(L_AB));
    assert_eq!(
        source(&net.dbs[1], &g, &carol).expect("b"),
        Some(Source {
            link: L_AB,
            via_sequencer: true
        })
    );
    assert_eq!(source(&net.dbs[0], &g, &bob).expect("a"), direct(L_AB));
    assert_eq!(source(&net.dbs[0], &g, &carol).expect("a"), direct(L_AC));
    // The sequencer passes on only what came over the author's own link
    assert!(is_authors_link(&net.dbs[0], &g, &bob, &L_AB).expect("a"));
    assert!(!is_authors_link(&net.dbs[0], &g, &bob, &L_AC).expect("a"));
    assert!(!is_authors_link(&net.dbs[0], &g, &carol, &L_AB).expect("a"));
}

/// GROUPS.md §3.1: a group file is received at level 3 at most, so an own computer's level 5 (saved by the daemon into
/// the project folder) never applies to it.
#[test]
fn a_group_file_is_never_received_above_level_3() {
    assert_eq!(MAX_LEVEL, 3);
    for (link, want) in [(1, 1), (2, 2), (3, 3), (4, 3), (5, 3)] {
        assert_eq!(file_level(link), want, "link level {link}");
    }
}

/// A file message reads back with its author, its secret and the sender's description; a text is not a file.
#[test]
fn a_group_file_message_reads_back_with_its_secret() {
    let mut net = Net::new();
    let g = net.family();
    let (id, outs) = send_file(&mut net.dbs[1], &g, file(4), false).expect("send");
    net.run(1, outs);
    let bob = member(&net.dbs[1], &g);
    let (author, own, got) = file_of(&net.dbs[2], &g, &id)
        .expect("read")
        .expect("carol has it, through the sequencer");
    assert_eq!((author, own), (bob, false));
    assert_eq!(got, file(4));
    assert!(file_of(&net.dbs[1], &g, &id).expect("read").expect("own").1);
    let (text, outs) = send_text(&mut net.dbs[0], &g, "hi").expect("text");
    net.run(0, outs);
    assert!(file_of(&net.dbs[2], &g, &text).expect("read").is_none());
}

/// GROUPS.md §3.1, D-155: a member who is not this node's contact is a stranger at level 1, whoever passes their file
/// on. Carol has no link with Bob, so his file comes over her link with Alice, the sequencer; it is received at the
/// stranger's level, never at Alice's. Alice's own file over the same link keeps Alice's level (at most 3).
#[test]
fn a_strangers_group_file_arrives_at_the_stranger_level() {
    assert_eq!(STRANGER_LEVEL, 1);
    let mut net = Net::new();
    let g = net.family();
    let (alice, bob) = (member(&net.dbs[0], &g), member(&net.dbs[1], &g));
    let from_bob = source(&net.dbs[2], &g, &bob)
        .expect("carol")
        .expect("through the sequencer");
    let from_alice = source(&net.dbs[2], &g, &alice)
        .expect("carol")
        .expect("over her own link");
    assert_eq!(
        from_bob.link, from_alice.link,
        "one link: Carol's with Alice"
    );
    for level in 1..=5 {
        assert_eq!(
            receive_level(&from_bob, level),
            STRANGER_LEVEL,
            "a stranger's file over a link at level {level}"
        );
        assert_eq!(
            receive_level(&from_alice, level),
            level.min(MAX_LEVEL),
            "the sequencer's own file over a link at level {level}"
        );
    }
}
