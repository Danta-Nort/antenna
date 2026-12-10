// SPDX-License-Identifier: AGPL-3.0-only
//! Frames that come before what they depend on (PROTOCOL §28.3, D-167) and what a member can make others keep, on the
//! three nodes of `groups_tests`: Alice is the sequencer with links to Bob and Carol, who have no link with each other.

use super::tests::{L_AB, L_AC, Net};
use super::*;

fn member(net: &Net, n: usize, g: &GroupId) -> MemberId {
    my_member_id(&net.dbs[n], g).expect("id").expect("id")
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

fn texts(net: &Net, n: usize, g: &GroupId) -> Vec<String> {
    messages(&net.dbs[n], g, 100)
        .expect("messages")
        .into_iter()
        .filter_map(|m| match m.body {
            GroupBody::Text(t) => Some(t),
            _ => None,
        })
        .collect()
}

/// `count` distinct MLS ciphertexts of epoch `epoch`, made in a throwaway group: they parse as `PrivateMessage`s of
/// that epoch, and no member of any other group can authenticate them.
fn junk(count: usize, epoch: u64) -> Vec<Vec<u8>> {
    let mut x = Group::create(Suite::Classic).expect("throwaway group");
    for _ in 0..epoch {
        x.self_update().expect("epoch up");
    }
    (0..count)
        .map(|i| x.encrypt(format!("junk {i}").as_bytes()).expect("junk"))
        .collect()
}

/// A member (Carol) sends the sequencer bytes that only claim a later epoch, with `relay_to` naming Bob. The sequencer
/// is at the group's newest epoch, so no member can have made them: it refuses them, keeps nothing and passes nothing
/// on. A message it can read still goes on to Bob.
#[test]
fn the_sequencer_passes_on_only_frames_it_could_read() {
    let mut net = Net::new();
    let g = net.family();
    let bob = member(&net, 1, &g);
    let f = GroupFrame {
        group: g,
        frame: junk(1, 40).remove(0),
        relay_to: vec![bob],
    };
    let r = on_frame(&mut net.dbs[0], &L_AC, &f);
    let relayed = r.as_ref().map(|(_, outs)| frames(outs, &L_AB).len());
    assert!(
        r.as_ref().is_err_and(|e| e.code == code::BAD_REQUEST),
        "the sequencer took a frame it could not read (relayed to bob: {relayed:?})"
    );
    assert_eq!(held::count(net.dbs[0].conn(), &g).expect("count"), 0);

    let (_, outs) = send_text(&mut net.dbs[2], &g, "hi bob").expect("carol writes");
    let to_alice = frames(&outs, &L_AC);
    assert_eq!(to_alice[0].relay_to, vec![bob]);
    let (_, relays) = on_frame(&mut net.dbs[0], &L_AC, &to_alice[0]).expect("alice reads it");
    assert_eq!(
        frames(&relays, &L_AB).len(),
        1,
        "a message alice read goes on"
    );
}

/// Junk sent to the sequencer for every member does not reach the members' kept frames, so a genuine frame that
/// overtakes its commit (two paths, PROTOCOL §28.3) is still kept and applies with the commit.
#[test]
fn junk_sent_through_the_sequencer_does_not_block_held_frames() {
    let mut net = Net::new();
    let g = net.family();
    let bob = member(&net, 1, &g);
    for frame in junk(64, 40) {
        let f = GroupFrame {
            group: g,
            frame,
            relay_to: vec![bob],
        };
        if let Ok((_, outs)) = on_frame(&mut net.dbs[0], &L_AC, &f) {
            for r in frames(&outs, &L_AB) {
                let _ = on_frame(&mut net.dbs[1], &L_AB, &r);
            }
        }
    }
    let junk_at_bob = held::count(net.dbs[1].conn(), &g).expect("count");
    // A genuine change: Alice refreshes her keys (a commit) and writes in the new epoch; her message reaches Bob
    // before the commit
    let commit = update_keys(&mut net.dbs[0], &g).expect("commit");
    let (_, text) = send_text(&mut net.dbs[0], &g, "after the commit").expect("text");
    let early = frames(&text, &L_AB);
    let r = on_frame(&mut net.dbs[1], &L_AB, &early[0]);
    assert!(
        junk_at_bob == 0 && r.as_ref().is_ok_and(|(a, _)| *a == vec![Arrived::Held]),
        "bob keeps {junk_at_bob} junk frames passed on by the sequencer; a genuine early frame: {:?}",
        r.err()
    );
    for c in frames(&commit, &L_AB) {
        on_frame(&mut net.dbs[1], &L_AB, &c).expect("commit at bob");
    }
    assert!(texts(&net, 1, &g).contains(&"after the commit".to_owned()));
    assert_eq!(held::count(net.dbs[1].conn(), &g).expect("count"), 0);
}

const L_BC: LinkId = LinkId([0xbc; 32]);

/// Bob and Carol get a link of their own: Carol's frames then come to Bob directly too (PROTOCOL §28.3).
fn link_bob_and_carol(net: &Net, g: &GroupId) {
    let carol = member(net, 2, g);
    bind(net.dbs[1].conn(), g, &carol, Some(&L_BC)).expect("bind");
}

fn bare(g: &GroupId, frame: Vec<u8>) -> GroupFrame {
    GroupFrame {
        group: *g,
        frame,
        relay_to: Vec::new(),
    }
}

/// A member's junk sent directly fills only its own link's share of what Bob keeps: a genuine frame that overtakes its
/// commit on another link is still kept, and the junk is dropped once the epoch it claims comes and it does not apply.
#[test]
fn junk_on_one_link_does_not_block_frames_from_another() {
    let mut net = Net::new();
    let g = net.family();
    link_bob_and_carol(&net, &g);
    let next = epoch_of(&net.dbs[1], &g).expect("epoch") + 1;
    let mut junk = junk(held::MAX_HELD_PER_LINK as usize + 1, next);
    let last = junk.pop().expect("one more");
    for frame in junk {
        assert_eq!(
            on_frame(&mut net.dbs[1], &L_BC, &bare(&g, frame))
                .expect("kept")
                .0,
            vec![Arrived::Held]
        );
    }
    assert_eq!(
        on_frame(&mut net.dbs[1], &L_BC, &bare(&g, last))
            .expect_err("carol's share is full")
            .code,
        code::TOO_LARGE
    );
    let commit = update_keys(&mut net.dbs[0], &g).expect("commit");
    let (_, text) = send_text(&mut net.dbs[0], &g, "after the commit").expect("text");
    let r = on_frame(&mut net.dbs[1], &L_AB, &frames(&text, &L_AB)[0]);
    assert!(
        r.as_ref().is_ok_and(|(a, _)| *a == vec![Arrived::Held]),
        "carol's frames blocked alice's early frame: {:?}",
        r.err()
    );
    for c in frames(&commit, &L_AB) {
        on_frame(&mut net.dbs[1], &L_AB, &c).expect("commit at bob");
    }
    assert!(texts(&net, 1, &g).contains(&"after the commit".to_owned()));
    assert_eq!(held::count(net.dbs[1].conn(), &g).expect("count"), 0);
}

/// A frame that claims an epoch too far past Bob's is not kept, and what was kept leaves after a week, so frames that
/// never apply cannot take the room for good.
#[test]
fn frames_too_far_ahead_or_kept_too_long_are_not_kept() {
    let mut net = Net::new();
    let g = net.family();
    link_bob_and_carol(&net, &g);
    let epoch = epoch_of(&net.dbs[1], &g).expect("epoch");
    let far = junk(1, epoch + held::MAX_HELD_AHEAD + 1).remove(0);
    assert_eq!(
        on_frame(&mut net.dbs[1], &L_BC, &bare(&g, far))
            .expect_err("too far ahead")
            .code,
        code::TOO_LARGE
    );
    // Frames of other links fill the group
    for i in 0..held::MAX_HELD {
        net.dbs[1]
            .conn()
            .execute(
                "INSERT INTO group_pending(group_id, from_link, frame, created_ms) VALUES (?1, ?2, ?3, ?4)",
                params![&g.0[..], &[i as u8; 32][..], &[i as u8][..], crate::now_ms() as i64],
            )
            .expect("plant");
    }
    let near = junk(1, epoch + held::MAX_HELD_AHEAD).remove(0);
    assert_eq!(
        on_frame(&mut net.dbs[1], &L_BC, &bare(&g, near.clone()))
            .expect_err("the group is full")
            .code,
        code::TOO_LARGE
    );
    net.dbs[1]
        .conn()
        .execute(
            "UPDATE group_pending SET created_ms = created_ms - ?2 WHERE group_id = ?1",
            params![&g.0[..], held::MAX_HELD_AGE_MS + 1],
        )
        .expect("a week later");
    assert_eq!(
        on_frame(&mut net.dbs[1], &L_BC, &bare(&g, near))
            .expect("kept")
            .0,
        vec![Arrived::Held]
    );
    assert_eq!(held::count(net.dbs[1].conn(), &g).expect("count"), 1);
}

/// A member's own proposal sent to the sequencer with nobody, or only some members, to pass it on to: the sequencer
/// commits it by reference, so every member needs the proposal to process that commit (RFC 9420 §12.4). The sequencer
/// passes a proposal it will commit on to every current member itself, whatever the list says, so no member can make it
/// commit something another member cannot process.
#[test]
fn a_proposal_reaches_every_member_whatever_its_relay_list() {
    let mut net = Net::new();
    let g = net.family();
    let epoch = |net: &Net, n: usize| epoch_of(&net.dbs[n], &g).expect("epoch");
    assert_eq!((epoch(&net, 1), epoch(&net, 2)), (2, 2));

    // A modified node: a valid update of Bob's own leaf, sent to the sequencer with nobody to pass it on to
    let mut bob = load_group(net.dbs[1].conn(), &g).expect("load").1;
    let proposal = bob.propose_update().expect("propose update");
    save_group(net.dbs[1].conn(), &g, &bob, Status::Member).expect("save");
    let outs = vec![Out::Frame {
        link: L_AB,
        frame: bare(&g, proposal),
    }];
    net.run_lenient(1, outs);
    assert_eq!((epoch(&net, 0), epoch(&net, 1)), (3, 3));

    let (_, outs) = send_text(&mut net.dbs[0], &g, "after bob's update").expect("send");
    net.run_lenient(0, outs);
    assert!(
        epoch(&net, 2) == 3 && texts(&net, 2, &g).contains(&"after bob's update".to_owned()),
        "a proposal bob did not ask the sequencer to pass on left carol behind: carol at epoch {} (alice at {}), \
         {} frame(s) kept, texts {:?}",
        epoch(&net, 2),
        epoch(&net, 0),
        held::count(net.dbs[2].conn(), &g).expect("count"),
        texts(&net, 2, &g),
    );
    assert_eq!(held::count(net.dbs[2].conn(), &g).expect("count"), 0);
}

/// The same for a leave: a member who leaves cannot leave anyone behind by naming nobody to pass its leave on to.
#[test]
fn a_leave_reaches_every_member_whatever_its_relay_list() {
    let mut net = Net::new();
    let g = net.family();
    let mut outs = leave(&mut net.dbs[1], &g).expect("leave");
    for o in &mut outs {
        if let Out::Frame { frame, .. } = o {
            frame.relay_to.clear();
        }
    }
    net.run_lenient(1, outs);
    let (_, outs) = send_text(&mut net.dbs[0], &g, "two of us now").expect("send");
    net.run_lenient(0, outs);
    assert!(
        texts(&net, 2, &g).contains(&"two of us now".to_owned()),
        "bob's leave, not passed on to carol, left her behind: carol at epoch {}, alice at {}, texts {:?}",
        epoch_of(&net.dbs[2], &g).expect("epoch"),
        epoch_of(&net.dbs[0], &g).expect("epoch"),
        texts(&net, 2, &g),
    );
    assert_eq!(list(&net.dbs[2]).expect("list")[0].members, 2);
}
