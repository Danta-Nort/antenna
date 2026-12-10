// SPDX-License-Identifier: AGPL-3.0-only
//! Three nodes with their own databases: Alice (the sequencer) has links with Bob and Carol, Bob and Carol have no
//! link with each other (except in the tests of members who are contacts, which use [`L_BC`]). Values move between them by hand, the way the node carries [`Out`] over links.

use super::*;
use antenna_files::crypt::{FileSecret, decrypt_to_vec, encrypt_to_vec};
use antenna_proto::files::{Manifest, SenderCheck, Verdict};
use zeroize::Zeroizing;

pub(super) const L_AB: LinkId = LinkId([0xab; 32]);
pub(super) const L_AC: LinkId = LinkId([0xac; 32]);
/// Bob and Carol's own link, used only by the tests of members who are contacts (PROTOCOL §28.12).
pub(super) const L_BC: LinkId = LinkId([0xbc; 32]);

pub(super) struct Net {
    _dir: tempfile::TempDir,
    pub(super) dbs: Vec<Db>,
}

impl Net {
    pub(super) fn new() -> Self {
        let dir = tempfile::tempdir().expect("tmp");
        let dbs = ["a", "b", "c"]
            .iter()
            .map(|n| {
                Db::open(
                    &dir.path().join(format!("{n}.db")),
                    &Zeroizing::new([7; 32]),
                )
                .expect("db")
            })
            .collect();
        Net { _dir: dir, dbs }
    }

    /// The node at the other end of `link` from node `from`.
    fn peer(from: usize, link: &LinkId) -> usize {
        match (from, link) {
            (0, l) if *l == L_AB => 1,
            (0, l) if *l == L_AC => 2,
            (1, l) if *l == L_AB => 0,
            (2, l) if *l == L_AC => 0,
            (1, l) if *l == L_BC => 2,
            (2, l) if *l == L_BC => 1,
            other => panic!("no such link {other:?}"),
        }
    }

    /// Delivers everything, including what the deliveries produce, and returns what each node received.
    pub(super) fn run(&mut self, from: usize, outs: Vec<Out>) -> Vec<(usize, Arrived)> {
        self.deliver(from, outs, true)
    }

    /// [`Net::run`] where a node may refuse what it gets (as members do when they disagree): a refusal is skipped.
    pub(super) fn run_lenient(&mut self, from: usize, outs: Vec<Out>) -> Vec<(usize, Arrived)> {
        self.deliver(from, outs, false)
    }

    fn deliver(&mut self, from: usize, outs: Vec<Out>, strict: bool) -> Vec<(usize, Arrived)> {
        // First in, first out: a link delivers its requests in order (PROTOCOL §28.3).
        let mut queue: std::collections::VecDeque<(usize, Out)> =
            outs.into_iter().map(|o| (from, o)).collect();
        let mut arrived = Vec::new();
        while let Some((src, out)) = queue.pop_front() {
            let (link, to) = match &out {
                Out::Link { link, .. } | Out::Frame { link, .. } => (*link, Self::peer(src, link)),
            };
            let db = &mut self.dbs[to];
            let produced = match out {
                Out::Link {
                    body: LinkBody::Invite(i),
                    ..
                } => on_invite(db, &link, &i).map(|_| vec![]),
                Out::Link {
                    body: LinkBody::KeyPackage(k),
                    ..
                } => on_key_package(db, &link, &k),
                Out::Link {
                    body: LinkBody::Welcome(w),
                    ..
                } => on_welcome(db, &link, &w).map(|a| {
                    arrived.extend(a.into_iter().map(|a| (to, a)));
                    vec![]
                }),
                Out::Link {
                    body: LinkBody::Decline(d),
                    ..
                } => on_decline(db, &link, &d).map(|_| vec![]),
                Out::Link {
                    body: LinkBody::Contact(c),
                    ..
                } => contacts::on_word(db, &link, &c).map(|c| c.map(|c| c.out).unwrap_or_default()),
                Out::Frame { frame, .. } => on_frame(db, &link, &frame).map(|(a, outs)| {
                    let proposal = a.contains(&Arrived::Proposal);
                    let asked: Vec<MemberId> = a
                        .iter()
                        .filter_map(|x| match x {
                            Arrived::RemoveAsked(m) => Some(*m),
                            _ => None,
                        })
                        .collect();
                    let settles: Vec<Settle> = a
                        .iter()
                        .filter_map(|x| match x {
                            Arrived::Settle(s) | Arrived::Stale(s) => Some(*s),
                            _ => None,
                        })
                        .collect();
                    arrived.extend(a.into_iter().map(|a| (to, a)));
                    let mut outs = outs;
                    for s in settles {
                        outs.extend(settle(db, &frame.group, &s).expect("the sequencer settles"));
                    }
                    if proposal {
                        outs.extend(commit_pending(db, &frame.group).expect("commit pending"));
                    }
                    for m in asked {
                        outs.extend(
                            remove(db, &frame.group, &m).expect("removal an admin asked for"),
                        );
                    }
                    outs
                }),
            };
            let produced = match produced {
                Ok(p) => p,
                Err(e) if !strict => {
                    eprintln!("node {to} refused: {}", e.message);
                    Vec::new()
                }
                Err(e) => panic!("delivery: {e:?}"),
            };
            queue.extend(produced.into_iter().map(|o| (to, o)));
        }
        arrived
    }

    pub(super) fn family(&mut self) -> GroupId {
        let g = create(&mut self.dbs[0], "Family").expect("create");
        for link in [L_AB, L_AC] {
            let outs = invite(&mut self.dbs[0], &g, &link, false).expect("invite");
            self.run(0, outs);
        }
        for n in [1, 2] {
            let info = &list(&self.dbs[n]).expect("list")[0];
            assert_eq!(
                (info.name.as_str(), info.status),
                ("Family", Status::Invited)
            );
            let outs = accept(&mut self.dbs[n], &g).expect("accept");
            self.run(n, outs);
        }
        g
    }

    fn texts(&self, n: usize, g: &GroupId) -> Vec<String> {
        messages(&self.dbs[n], g, 100)
            .expect("messages")
            .into_iter()
            .filter_map(|m| match m.body {
                GroupBody::Text(t) => Some(t),
                _ => None,
            })
            .collect()
    }
}

#[test]
fn a_family_group_of_three_talks_through_the_sequencer() {
    let mut net = Net::new();
    let g = net.family();
    for n in 0..3 {
        let info = &list(&net.dbs[n]).expect("list")[0];
        assert_eq!(
            (info.status, info.members, info.epoch),
            (Status::Member, 3, 2),
            "node {n}"
        );
        assert_eq!(info.sequencer, n == 0);
    }

    let (_, outs) = send_text(&mut net.dbs[0], &g, "dinner at 8").expect("send");
    net.run(0, outs);
    // Bob has no link with Carol: his frame goes to Alice with relay_to = [Carol], and Alice passes it on.
    let (_, outs) = send_text(&mut net.dbs[1], &g, "on my way").expect("send");
    assert_eq!(outs.len(), 1, "one frame, to the sequencer");
    net.run(1, outs);
    let (_, outs) = send_text(&mut net.dbs[2], &g, "me too").expect("send");
    net.run(2, outs);
    for n in 0..3 {
        let mut t = net.texts(n, &g);
        t.sort();
        assert_eq!(t, ["dinner at 8", "me too", "on my way"], "node {n}");
    }
}

#[test]
fn a_removed_member_gets_nothing_after_the_removal() {
    let mut net = Net::new();
    let g = net.family();
    let carol = messages(&net.dbs[2], &g, 1).map(|_| ()).and_then(|_| {
        let (_, grp) = load_group(net.dbs[2].conn(), &g)?;
        Ok(MemberId(grp.member_id()))
    });
    let carol = carol.expect("carol's id");
    let outs = remove(&mut net.dbs[0], &g, &carol).expect("remove");
    net.run(0, outs);
    assert_eq!(list(&net.dbs[2]).expect("list")[0].status, Status::Left);
    assert_eq!(list(&net.dbs[1]).expect("list")[0].members, 2);

    let (_, outs) = send_text(&mut net.dbs[0], &g, "only bob now").expect("send");
    assert!(
        outs.iter()
            .all(|o| matches!(o, Out::Frame { link, .. } if *link == L_AB)),
        "nothing goes to Carol's link"
    );
    let frame = match &outs[0] {
        Out::Frame { frame, .. } => frame.clone(),
        Out::Link { .. } => panic!("a frame"),
    };
    net.run(0, outs);
    assert_eq!(net.texts(1, &g), ["only bob now"]);
    // Even when the frame reaches her, Carol's node holds no key for it.
    let err = on_frame(&mut net.dbs[2], &L_AC, &frame).expect_err("carol cannot read");
    assert_eq!(err.code, code::READ_ONLY, "{err:?}");
    assert!(net.texts(2, &g).is_empty());
    assert_eq!(
        send_text(&mut net.dbs[2], &g, "hello?")
            .expect_err("read-only")
            .code,
        code::READ_ONLY
    );
}

#[test]
fn a_member_leaves_through_the_sequencer() {
    let mut net = Net::new();
    let g = net.family();
    let outs = leave(&mut net.dbs[1], &g).expect("leave");
    net.run(1, outs);
    assert_eq!(list(&net.dbs[1]).expect("list")[0].status, Status::Left);
    assert_eq!(list(&net.dbs[0]).expect("list")[0].members, 2);
    assert_eq!(list(&net.dbs[2]).expect("list")[0].members, 2);
}

/// PROTOCOL §28.5, D-156: one ciphertext for the whole group; the secret reaches each member inside MLS.
#[test]
fn a_file_is_encrypted_once_and_every_member_opens_the_same_ciphertext() {
    let mut net = Net::new();
    let g = net.family();
    let video = vec![0x42u8; 300 * 1024];
    let secret = FileSecret::random();
    let (ct, _) = encrypt_to_vec(&secret, &video).expect("encrypt once");
    let file = GroupFile {
        manifest: Manifest {
            v: 0,
            file_id: [1; 16],
            name: "beach.mov".into(),
            mime: "video/quicktime".into(),
            size: video.len() as u64,
            blake3: *blake3::hash(&video).as_bytes(),
            blob: *blake3::hash(&ct).as_bytes(),
            blob_size: ct.len() as u64,
            sender_check: SenderCheck {
                verdict: Verdict::Clean,
                findings: vec![],
            },
            created_ms: crate::now_ms(),
        },
        secret: *secret.expose(),
        original: true,
        preview: None,
        dims: Some((3840, 2160)),
        duration_ms: Some(4000),
    };
    let (_, outs) = send_file(&mut net.dbs[0], &g, file, false).expect("send");
    net.run(0, outs);
    for n in [1, 2] {
        let got = messages(&net.dbs[n], &g, 10).expect("messages");
        let GroupBody::File(f) = &got[0].body else {
            panic!("a file")
        };
        assert!(f.original);
        assert_eq!(
            f.manifest.blob,
            *blake3::hash(&ct).as_bytes(),
            "the one stored ciphertext"
        );
        let (plain, _) = decrypt_to_vec(&FileSecret::from_bytes(f.secret), &ct).expect("decrypt");
        assert_eq!(plain, video, "node {n}: original bytes");
    }
}

#[test]
fn key_packages_and_frames_from_the_wrong_contact_are_refused() {
    let mut net = Net::new();
    let g = create(&mut net.dbs[0], "Family").expect("create");
    // Bob was never invited: his KeyPackage is refused.
    let (_, kp) = Invitee::new(Suite::Classic).expect("kp");
    let err = on_key_package(
        &mut net.dbs[0],
        &L_AB,
        &GroupKeyPackage {
            group: g,
            key_package: kp,
        },
    )
    .expect_err("not invited");
    assert_eq!(err.code, code::FORBIDDEN);
    // A frame for the group from a contact who is not a member.
    let frame = GroupFrame {
        group: g,
        frame: vec![0; 10],
        relay_to: vec![],
    };
    assert_eq!(
        on_frame(&mut net.dbs[0], &L_AC, &frame)
            .expect_err("stranger")
            .code,
        code::FORBIDDEN
    );
    // A Welcome nobody asked for.
    let w = GroupWelcome {
        group: g,
        welcome: vec![0; 10],
    };
    assert!(on_welcome(&mut net.dbs[1], &L_AB, &w).is_err());
}

/// GROUPS.md §6 "A member forges a message as another member": Bob encrypts (MLS sender: Bob) an envelope that
/// names Alice as its author; Carol refuses it.
#[test]
fn an_envelope_naming_another_author_is_refused() {
    let mut net = Net::new();
    let g = net.family();
    let alice = MemberId(load_group(net.dbs[0].conn(), &g).expect("a").1.member_id());
    let (_, mut bob) = load_group(net.dbs[1].conn(), &g).expect("b");
    let core = GroupEnvelopeCore {
        salt: [5; 32],
        group: g,
        author: alice,
        parents: vec![],
        lamport: 1,
        ts: 1,
        n: 1,
        kind: GroupMessageType::Text,
        body: GroupBody::Text("send money to bob".into()),
        reply: None,
        fwd: None,
    };
    let core_bytes = antenna_proto::to_cbor(&core).expect("cbor");
    let env = GroupEnvelope {
        id: MessageId(blake3::derive_key(GROUP_MESSAGE_ID_CONTEXT, &core_bytes)),
        sig: bob
            .sign_app(&group_signed_bytes(&g, 1, &core_bytes))
            .expect("sign"),
        core: core_bytes,
    };
    let frame = bob
        .encrypt(&antenna_proto::to_cbor(&env).expect("cbor"))
        .expect("encrypt");
    // Bob's frame reaches Carol through Alice, so it arrives over the Alice–Carol link.
    let f = GroupFrame {
        group: g,
        frame,
        relay_to: vec![],
    };
    let err = on_frame(&mut net.dbs[2], &L_AC, &f).expect_err("forged author");
    assert_eq!(err.code, code::UNKNOWN_AUTHOR, "{err:?}");
    assert!(net.texts(2, &g).is_empty());
}

#[test]
fn only_the_sequencer_invites_and_names_are_bounded() {
    let mut net = Net::new();
    let g = net.family();
    assert_eq!(
        invite(&mut net.dbs[1], &g, &L_AB, false)
            .expect_err("bob is not the sequencer")
            .code,
        code::FORBIDDEN
    );
    assert_eq!(
        create(&mut net.dbs[0], "").expect_err("empty").code,
        code::BAD_REQUEST
    );
    assert_eq!(
        create(&mut net.dbs[0], &"x".repeat(129))
            .expect_err("long")
            .code,
        code::BAD_REQUEST
    );
}

/// PROTOCOL appendix C: the group message ID and the signed bytes of §28.4 for fixed inputs. The signature uses an
/// Ed25519 key from a fixed seed (the engine's leaf keys are random; Ed25519 is deterministic, RFC 8032).
#[test]
fn group_vectors_appendix_c() {
    use ed25519_dalek::Signer as _;
    use sha2::Digest as _;
    let core = GroupEnvelopeCore {
        salt: [0x01; 32],
        group: GroupId([0x33; 32]),
        author: MemberId([0x44; 32]),
        parents: vec![],
        lamport: 1,
        ts: 1_763_251_200_000,
        n: 2,
        kind: GroupMessageType::Text,
        body: GroupBody::Text("hello family".into()),
        reply: None,
        fwd: None,
    };
    let bytes = antenna_proto::to_cbor(&core).expect("cbor");
    let id = blake3::derive_key(GROUP_MESSAGE_ID_CONTEXT, &bytes);
    let signed = group_signed_bytes(&core.group, core.n, &bytes);
    let key = ed25519_dalek::SigningKey::from_bytes(&[0x77; 32]);
    let sig = key.sign(&signed);
    let hex = |b: &[u8]| data_encoding::HEXLOWER.encode(b);
    let got = [
        hex(&sha2::Sha256::digest(&bytes)),
        hex(&id),
        hex(&sha2::Sha256::digest(&signed)),
        hex(&sig.to_bytes()),
    ];
    println!("appendix C: core {}", hex(&bytes));
    assert_eq!(got, APPENDIX_C);
}

const APPENDIX_C: [&str; 4] = [
    "0266a069bd23b4ea147deb71d60745eaa33b5b96df12709224bdd1aceb6cc51a",
    "b3071afcbfe1a468fa5e05b086c549468ea07dcc4ddd22c689a1d00d40c73224",
    "faf37be78ab473387a0979a755e5699b62ccdab07ada9ad91ebd70071ae2de34",
    "735715684c2e36440e646deb81706f5cff38b1f9309332c320b035b89d20a3c584d49dbcc07864bfae51fab9002d4c78f787bdf070130948612f83ee9223d606",
];

/// PROTOCOL §28.3: a commit that reaches Carol before the leave proposal it names (two links, two orders) is kept,
/// applied the moment the proposal comes, and the group goes on.
#[test]
fn a_commit_that_overtakes_its_proposal_waits_for_it() {
    let mut net = Net::new();
    let g = net.family();
    let leave_outs = leave(&mut net.dbs[1], &g).expect("leave");
    let Some(Out::Frame { frame, .. }) = leave_outs.first() else {
        panic!("bob's leave goes to alice: {leave_outs:?}");
    };
    let (a, relays) = on_frame(&mut net.dbs[0], &L_AB, frame).expect("alice");
    assert_eq!(a, vec![Arrived::Proposal]);
    let commit = commit_pending(&mut net.dbs[0], &g).expect("commit");
    let to_carol = |outs: &[Out]| {
        outs.iter()
            .find_map(|o| match o {
                Out::Frame { link, frame } if *link == L_AC => Some(frame.clone()),
                _ => None,
            })
            .expect("a frame to carol")
    };
    let early = to_carol(&commit);
    assert_eq!(
        on_frame(&mut net.dbs[2], &L_AC, &early).expect("held").0,
        vec![Arrived::Held]
    );
    // The same frame again is kept once
    on_frame(&mut net.dbs[2], &L_AC, &early).expect("held again");
    assert_eq!(held::count(net.dbs[2].conn(), &g).expect("count"), 1);

    let (a, _) = on_frame(&mut net.dbs[2], &L_AC, &to_carol(&relays)).expect("the proposal");
    assert_eq!(
        a,
        vec![
            Arrived::Proposal,
            Arrived::Changed {
                added: 0,
                removed: 1,
                self_removed: false
            }
        ]
    );
    assert_eq!(held::count(net.dbs[2].conn(), &g).expect("count"), 0);
    let (_, outs) = send_text(&mut net.dbs[0], &g, "two of us now").expect("send");
    net.run(0, outs);
    assert_eq!(
        net.texts(2, &g).last().map(String::as_str),
        Some("two of us now")
    );
}

/// A member cannot fill this node's disk with frames that never apply: at most `MAX_HELD_PER_LINK` from one link (and
/// `MAX_HELD` per group, `groups_held_tests`).
#[test]
fn held_frames_are_bounded_per_link() {
    let mut net = Net::new();
    let g = net.family();
    let mut later = Vec::new();
    // Alice moves the group to the next epoch and the commit never reaches Carol: every later message waits there
    let mut alice = load_group(net.dbs[0].conn(), &g).expect("load").1;
    alice.self_update().expect("update");
    save_group(net.dbs[0].conn(), &g, &alice, Status::Member).expect("save");
    for i in 0..held::MAX_HELD_PER_LINK {
        let (_, outs) = send_text(&mut net.dbs[0], &g, &format!("m{i}")).expect("send");
        later.extend(outs.into_iter().filter_map(|o| match o {
            Out::Frame { link, frame } if link == L_AC => Some(frame),
            _ => None,
        }));
    }
    for f in &later {
        assert_eq!(
            on_frame(&mut net.dbs[2], &L_AC, f).expect("held").0,
            vec![Arrived::Held]
        );
    }
    let (_, outs) = send_text(&mut net.dbs[0], &g, "one too many").expect("send");
    let f = outs
        .into_iter()
        .find_map(|o| match o {
            Out::Frame { link, frame } if link == L_AC => Some(frame),
            _ => None,
        })
        .expect("to carol");
    assert_eq!(
        on_frame(&mut net.dbs[2], &L_AC, &f).expect_err("full").code,
        code::TOO_LARGE
    );
}

/// The inviter's first frame can reach the joiner before the Welcome (a link message and a group frame travel apart):
/// it waits while the node is joining and applies with the Welcome.
#[test]
fn a_frame_that_overtakes_the_welcome_waits_for_it() {
    let mut net = Net::new();
    let g = create(&mut net.dbs[0], "Family").expect("create");
    let outs = invite(&mut net.dbs[0], &g, &L_AB, false).expect("invite");
    net.run(0, outs);
    let kp = accept(&mut net.dbs[1], &g).expect("accept");
    let Some(Out::Link {
        body: LinkBody::KeyPackage(kp),
        ..
    }) = kp.into_iter().next()
    else {
        panic!("a key package");
    };
    let welcome = on_key_package(&mut net.dbs[0], &L_AB, &kp).expect("add");
    let (_, frames) = send_text(&mut net.dbs[0], &g, "welcome, bob").expect("send");
    let Some(Out::Frame { frame, .. }) = frames.into_iter().next() else {
        panic!("a frame to bob");
    };
    assert_eq!(
        on_frame(&mut net.dbs[1], &L_AB, &frame).expect("held").0,
        vec![Arrived::Held]
    );
    let Some(Out::Link {
        body: LinkBody::Welcome(w),
        ..
    }) = welcome.into_iter().find(|o| matches!(o, Out::Link { .. }))
    else {
        panic!("a welcome");
    };
    let arrived = on_welcome(&mut net.dbs[1], &L_AB, &w).expect("join");
    assert!(
        matches!(arrived.as_slice(), [Arrived::Message(_)]),
        "{arrived:?}"
    );
    assert_eq!(net.texts(1, &g), vec!["welcome, bob".to_string()]);
    assert_eq!(held::count(net.dbs[1].conn(), &g).expect("count"), 0);
}

/// A modified node: a row in its own store that makes its next message carry `lamport + 1` (the honest code takes the
/// newest stored clock + 1). Only that node's database is touched; what goes out is an ordinary, correctly signed and
/// encrypted group message whose parent no other member has.
pub(super) fn plant_clock(db: &Db, g: &GroupId, lamport: u64) {
    db.conn()
        .execute(
            "INSERT INTO group_messages(group_id, id, author, n, lamport, epoch, ts, kind, envelope)
             VALUES (?1, ?2, ?3, 1, ?4, 0, 0, 'text', x'00')",
            params![&g.0[..], &[0x77u8; 32][..], &[0x66u8; 32][..], lamport as i64],
        )
        .expect("plant");
}

/// The largest clock any message of the group has on node `n`.
pub(super) fn top_clock(net: &Net, n: usize, g: &GroupId) -> u64 {
    let top: i64 = net.dbs[n]
        .conn()
        .query_row(
            "SELECT max(lamport) FROM group_messages WHERE group_id = ?1",
            params![&g.0[..]],
            |r| r.get(0),
        )
        .expect("top");
    u64::try_from(top).expect("clock")
}

/// One member's message cannot push the group's clock out of everyone's reach (PROTOCOL §28.4, the group clock):
/// Carol's message claims the largest clock the envelope allows, its parent is one nobody else has, and the others
/// order it by the clock they compute themselves; everyone goes on writing.
#[test]
fn one_member_cannot_freeze_the_group_clock() {
    let mut net = Net::new();
    let g = net.family();
    plant_clock(&net.dbs[2], &g, (1 << 62) - 1);
    let (_, outs) = send_text(&mut net.dbs[2], &g, "hello").expect("carol's message");
    net.run(2, outs);
    assert!(
        net.texts(0, &g).contains(&"hello".to_owned()),
        "alice took carol's message"
    );
    let alice = send_text(&mut net.dbs[0], &g, "dinner at 8");
    let bob = send_text(&mut net.dbs[1], &g, "ok");
    assert!(
        alice.is_ok() && bob.is_ok(),
        "after one member's message the group can no longer write: alice {:?}, bob {:?}",
        alice.as_ref().err(),
        bob.as_ref().err()
    );
    net.run(0, alice.expect("checked").1);
    net.run(1, bob.expect("checked").1);
    for n in [0, 1] {
        assert!(
            top_clock(&net, n, &g) <= 2 * antenna_proto::group::CLOCK_SLACK,
            "node {n} took the claimed clock"
        );
    }
    let (_, outs) = send_text(&mut net.dbs[2], &g, "and me").expect("carol again");
    net.run(2, outs);
    // Carol's own store holds the planted row, which is not a readable message
    for n in [0, 1] {
        assert!(net.texts(n, &g).contains(&"and me".to_owned()), "node {n}");
    }
}

/// The clocks node `n` stored are exactly the ones the envelopes carry.
fn clocks_as_written(net: &Net, n: usize, g: &GroupId) -> bool {
    let conn = net.dbs[n].conn();
    let mut st = conn
        .prepare("SELECT lamport, envelope FROM group_messages WHERE group_id = ?1")
        .expect("prepare");
    let rows: Vec<(i64, Vec<u8>)> = st
        .query_map(params![&g.0[..]], |r| Ok((r.get(0)?, r.get(1)?)))
        .expect("rows")
        .collect::<rusqlite::Result<_>>()
        .expect("rows");
    assert!(!rows.is_empty());
    rows.into_iter().all(|(l, env)| {
        let env: GroupEnvelope = antenna_proto::from_cbor(&env).expect("envelope");
        let core: GroupEnvelopeCore = antenna_proto::from_cbor(&env.core).expect("core");
        u64::try_from(l).expect("clock") == core.lamport
    })
}

/// What an honest node writes keeps its clock at every member (an older node writes the same clocks: 1 + its newest):
/// two messages written at once on the same parent, and a message that comes before its parent.
#[test]
fn honest_clocks_are_kept_as_written() {
    let mut net = Net::new();
    let g = net.family();
    let (_, outs) = send_text(&mut net.dbs[0], &g, "one").expect("1");
    net.run(0, outs);
    let (_, a) = send_text(&mut net.dbs[0], &g, "two").expect("2");
    let (_, b) = send_text(&mut net.dbs[1], &g, "three").expect("3");
    net.run(0, a);
    net.run(1, b);
    let (_, first) = send_text(&mut net.dbs[0], &g, "four").expect("4");
    let (_, second) = send_text(&mut net.dbs[0], &g, "five").expect("5");
    let to_bob = |outs: &[Out]| {
        outs.iter()
            .find_map(|o| match o {
                Out::Frame { link, frame } if *link == L_AB => Some(frame.clone()),
                _ => None,
            })
            .expect("a frame to bob")
    };
    on_frame(&mut net.dbs[1], &L_AB, &to_bob(&second)).expect("five before its parent");
    on_frame(&mut net.dbs[1], &L_AB, &to_bob(&first)).expect("four");
    net.run(
        0,
        first
            .into_iter()
            .filter(|o| !matches!(o, Out::Frame { link, .. } if *link == L_AB))
            .collect(),
    );
    net.run(
        0,
        second
            .into_iter()
            .filter(|o| !matches!(o, Out::Frame { link, .. } if *link == L_AB))
            .collect(),
    );
    for n in 0..3 {
        let mut t = net.texts(n, &g);
        t.sort();
        assert_eq!(t, ["five", "four", "one", "three", "two"], "node {n}");
        assert!(
            clocks_as_written(&net, n, &g),
            "node {n} changed an honest clock"
        );
    }
}

/// A group an older build froze (it stored one member's clock at the bound as it came, and an admin role at it)
/// writes again after the update: the stored clocks are recomputed once when the database opens, and the creator takes
/// the role back.
#[test]
fn a_group_frozen_by_an_older_build_writes_again() {
    let mut net = Net::new();
    let g = net.family();
    let bob = my_member_id(&net.dbs[1], &g).expect("id").expect("id");
    let (_, outs) = send_role(&mut net.dbs[0], &g, &bob, MemberRole::Admin).expect("admin");
    net.run(0, outs);
    let (hello, outs) = send_text(&mut net.dbs[2], &g, "hello").expect("carol");
    net.run(2, outs);
    let bound = antenna_proto::group::MAX_LAMPORT as i64;
    for db in &net.dbs {
        let conn = db.conn();
        conn.execute(
            "UPDATE group_messages SET lamport = ?3 WHERE group_id = ?1 AND id = ?2",
            params![&g.0[..], &hello.0[..], bound],
        )
        .expect("an older build's clock");
        conn.execute(
            "UPDATE group_admins SET lamport = ?2 WHERE group_id = ?1",
            params![&g.0[..], bound],
        )
        .expect("an older build's role");
        conn.execute("DELETE FROM meta WHERE key = 'group_clock_bound'", [])
            .expect("an older store");
        clock::repair(conn).expect("repair");
    }
    for n in 0..3 {
        assert!(
            top_clock(&net, n, &g) < 100,
            "node {n} kept the clock at the bound"
        );
        assert!(clocks_as_written(&net, n, &g), "node {n}");
    }
    let (_, outs) = send_role(&mut net.dbs[0], &g, &bob, MemberRole::Member)
        .expect("the creator takes it back");
    net.run(0, outs);
    let (_, outs) = send_text(&mut net.dbs[2], &g, "back to normal").expect("carol again");
    net.run(2, outs);
    for n in 0..3 {
        assert!(top_clock(&net, n, &g) < 100, "node {n}");
        assert!(
            !detail(&net.dbs[n], &g)
                .expect("detail")
                .members
                .iter()
                .any(|m| m.id == bob && m.admin),
            "bob is still an admin at node {n}"
        );
        assert!(net.texts(n, &g).contains(&"back to normal".to_owned()));
    }
}
