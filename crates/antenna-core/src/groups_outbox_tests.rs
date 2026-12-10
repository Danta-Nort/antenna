// SPDX-License-Identifier: AGPL-3.0-only
//! Group delivery through the outboxes (D-177): the same three nodes as `groups_tests`, with frames carried as the
//! node carries them, from a link's outbox to the contact's inbox, acknowledged afterwards.

use super::tests::{L_AB, L_AC, Net};
use super::*;
use antenna_proto::group::GroupItem;

/// Everything the earlier direct deliveries left in the outboxes counts as acknowledged.
pub(super) fn settle(net: &Net) {
    for db in &net.dbs {
        db.conn()
            .execute("DELETE FROM group_out", [])
            .expect("clear");
    }
}

/// The items of `from`'s outbox for `link`, as the node would send them.
pub(super) fn items(net: &Net, from: usize, link: &LinkId) -> Vec<GroupItem> {
    let c = net.dbs[from].conn();
    let ack = outbox::in_through(c, link).expect("through");
    let low = outbox::lowest(c, link).expect("lowest");
    outbox::pending(c, link, 1000)
        .expect("pending")
        .into_iter()
        .map(|r| GroupItem {
            seq: r.seq,
            from: low.min(r.seq),
            frame: Some(r.frame),
            ack,
            want: None,
        })
        .collect()
}

/// What the node does when an item arrives: store it, then process what is next in the sender's order.
pub(super) fn arrive(net: &mut Net, to: usize, link: &LinkId, item: &GroupItem) {
    let db = &mut net.dbs[to];
    {
        let tx = db.tx().expect("tx");
        outbox::take_in(&tx, link, item).expect("take");
        tx.commit().expect("commit");
    }
    drain(db, link);
}

/// What the node's drain does (`Session::group_drain`): items in the sender's order; an item whose group must wait
/// holds up that group's later items of later epochs only; a pass that applied something past a waiting item runs
/// again.
fn drain(db: &mut Db, link: &LinkId) {
    loop {
        let mut waiting: Vec<(GroupId, Option<u64>)> = Vec::new();
        let mut after = 0;
        let mut again = false;
        while let Some((seq, f)) =
            outbox::next_in(db.conn(), link, after, |f| waits(&waiting, f)).expect("next")
        {
            after = seq;
            match on_item_frame(db, link, seq, &f) {
                Ok((a, _)) => {
                    if a.contains(&Arrived::Proposal) {
                        commit_pending(db, &f.group).expect("commit pending");
                    }
                    again |= !waiting.is_empty();
                }
                Err(e) if e.code == code::TOO_LARGE => {
                    let epoch = epoch_of(db, &f.group).ok();
                    waiting.retain(|(g, _)| *g != f.group);
                    waiting.push((f.group, epoch));
                }
                Err(e) if temporary(&e) => return,
                Err(_) => {}
            }
        }
        if !again {
            return;
        }
    }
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

fn epoch(net: &Net, n: usize) -> u64 {
    list(&net.dbs[n]).expect("list")[0].epoch
}

/// GROUPS.md §8 G2: a member back after several epochs catches up, whatever order its items arrive in, and the
/// sender's outbox empties only once the member acknowledges.
#[test]
fn a_member_asleep_through_three_epochs_catches_up_in_order() {
    let mut net = Net::new();
    let g = net.family();
    settle(&net);
    assert_eq!(epoch(&net, 1), 2);

    // Bob sleeps. Alice writes, refreshes the keys three times, and Carol writes in between (through Alice, who has
    // the only link with Bob)
    send_text(&mut net.dbs[0], &g, "t1").expect("send");
    update_keys(&mut net.dbs[0], &g).expect("update");
    send_text(&mut net.dbs[2], &g, "t2").expect("send");
    for it in items(&net, 2, &L_AC) {
        arrive(&mut net, 0, &L_AC, &it);
    }
    update_keys(&mut net.dbs[0], &g).expect("update");
    send_text(&mut net.dbs[0], &g, "t3").expect("send");
    update_keys(&mut net.dbs[0], &g).expect("update");
    send_text(&mut net.dbs[0], &g, "t4").expect("send");
    assert_eq!(epoch(&net, 0), 5);

    // Bob wakes: his mailbox hands the items over in any order (here last first); each waits for the one before
    let waiting = items(&net, 0, &L_AB);
    assert_eq!(
        waiting.len(),
        7,
        "t1, a commit, t2, a commit, t3, a commit, t4"
    );
    for it in waiting.iter().rev() {
        arrive(&mut net, 1, &L_AB, it);
    }
    assert_eq!(texts(&net, 1, &g), ["t1", "t2", "t3", "t4"]);
    assert_eq!(epoch(&net, 1), 5);
    // The same items again (the direct path after the mailbox) change nothing
    for it in &waiting {
        let tx = net.dbs[1].tx().expect("tx");
        assert_eq!(
            outbox::take_in(&tx, &L_AB, it).expect("take").0,
            outbox::Taken::Duplicate
        );
    }
    assert_eq!(texts(&net, 1, &g).len(), 4);

    // Alice still keeps them until Bob's acknowledgement comes with an item of his
    assert_eq!(
        outbox::pending(net.dbs[0].conn(), &L_AB, 100)
            .expect("p")
            .len(),
        7
    );
    let ack = GroupItem {
        seq: 0,
        from: 0,
        frame: None,
        ack: outbox::in_through(net.dbs[1].conn(), &L_AB).expect("through"),
        want: None,
    };
    arrive(&mut net, 0, &L_AB, &ack);
    assert!(
        outbox::pending(net.dbs[0].conn(), &L_AB, 100)
            .expect("p")
            .is_empty()
    );
}

/// GROUPS.md §2.4: commits are kept by the sequencer and resent on request.
#[test]
fn the_sequencer_resends_the_commits_a_member_lacks() {
    let mut net = Net::new();
    let g = net.family();
    settle(&net);
    update_keys(&mut net.dbs[0], &g).expect("update");
    // The commit to Bob is lost (an expired mailbox blob, a restored database): it leaves Alice's outbox unseen
    net.dbs[0]
        .conn()
        .execute("DELETE FROM group_out", [])
        .expect("lose");
    send_text(&mut net.dbs[0], &g, "after the update").expect("send");
    let it = items(&net, 0, &L_AB);
    for i in &it {
        arrive(&mut net, 1, &L_AB, i);
    }
    // The message is of an epoch Bob has not reached: it waits
    assert!(texts(&net, 1, &g).is_empty());
    assert_eq!(detail(&net.dbs[1], &g).expect("detail").held, 1);

    let want = antenna_proto::group::GroupWant {
        group: g,
        epoch: epoch(&net, 1) + 1,
    };
    let outs = on_want(&mut net.dbs[0], &L_AB, &want).expect("want");
    assert_eq!(outs.len(), 1, "the one commit Bob lacks");
    for i in items(&net, 0, &L_AB) {
        arrive(&mut net, 1, &L_AB, &i);
    }
    assert_eq!(texts(&net, 1, &g), ["after the update"]);
    assert_eq!(epoch(&net, 1), epoch(&net, 0));

    // Only a current member's link is answered
    let carol = my_member_id(&net.dbs[2], &g).expect("id").expect("id");
    remove(&mut net.dbs[0], &g, &carol).expect("remove");
    assert_eq!(
        on_want(&mut net.dbs[0], &L_AC, &want)
            .expect_err("not a member")
            .code,
        code::FORBIDDEN
    );
}

/// GROUPS.md §6 "a removed member keeps reading": after the commit that removes Carol, nothing of the group is
/// written for her link any more, so her mailbox gets no new item (and what she might get she cannot decrypt,
/// `a_removed_member_gets_nothing_after_the_removal`).
#[test]
fn after_a_removal_nothing_new_is_queued_for_the_removed_members_link() {
    let mut net = Net::new();
    let g = net.family();
    settle(&net);
    let carol = my_member_id(&net.dbs[2], &g).expect("id").expect("id");
    remove(&mut net.dbs[0], &g, &carol).expect("remove");
    // The commit itself goes to her, so her node learns it is out
    let to_carol = |net: &Net| {
        outbox::pending(net.dbs[0].conn(), &L_AC, 100)
            .expect("p")
            .len()
    };
    assert_eq!(to_carol(&net), 1);
    send_text(&mut net.dbs[0], &g, "only bob now").expect("send");
    update_keys(&mut net.dbs[0], &g).expect("update");
    assert_eq!(to_carol(&net), 1, "nothing after the removal");
    assert_eq!(
        outbox::pending(net.dbs[0].conn(), &L_AB, 100)
            .expect("p")
            .len(),
        3
    );
    for it in items(&net, 0, &L_AC) {
        arrive(&mut net, 2, &L_AC, &it);
    }
    assert_eq!(list(&net.dbs[2]).expect("list")[0].status, Status::Left);
}

/// The frames of `outs` for one link.
fn frames_to(outs: Vec<Out>, link: &LinkId) -> (Vec<GroupFrame>, Vec<Out>) {
    let (mine, rest): (Vec<Out>, Vec<Out>) = outs
        .into_iter()
        .partition(|o| matches!(o, Out::Frame { link: l, .. } if l == link));
    let mine = mine
        .into_iter()
        .filter_map(|o| match o {
            Out::Frame { frame, .. } => Some(frame),
            Out::Link { .. } => None,
        })
        .collect();
    (mine, rest)
}

/// Frames stored at node `to` as the contact's items over `link`, numbered from `first`, then processed as the node
/// does.
fn arrive_numbered(net: &mut Net, to: usize, link: &LinkId, first: u64, frames: &[GroupFrame]) {
    for (n, frame) in frames.iter().enumerate() {
        let item = GroupItem {
            seq: first + n as u64,
            from: 1,
            frame: Some(frame.clone()),
            ack: 0,
            want: None,
        };
        let tx = net.dbs[to].tx().expect("tx");
        outbox::take_in(&tx, link, &item).expect("take in");
        tx.commit().expect("commit");
    }
    drain(&mut net.dbs[to], link);
}

/// A second group of Alice's with Carol, joined normally: its items share the link A–C with the family's.
fn book_club(net: &mut Net) -> GroupId {
    let h = create(&mut net.dbs[0], "Book club").expect("create");
    let outs = invite(&mut net.dbs[0], &h, &L_AC, false).expect("invite");
    net.run(0, outs);
    let outs = accept(&mut net.dbs[2], &h).expect("accept");
    net.run(2, outs);
    h
}

/// Items of one link are numbered across all groups (PROTOCOL §28.7). A proposal that a member did not ask the
/// sequencer to pass on to Carol must not leave her family group waiting, and a group that waits must not hold up the
/// sequencer's other groups on the same link.
#[test]
fn a_proposal_left_out_of_the_relay_list_does_not_stop_other_groups() {
    let mut net = Net::new();
    let g = net.family();
    let h = book_club(&mut net);
    settle(&net);

    let mut bob = load_group(net.dbs[1].conn(), &g).expect("load").1;
    let proposal = bob.propose_update().expect("propose update");
    save_group(net.dbs[1].conn(), &g, &bob, Status::Member).expect("save");
    let f = GroupFrame {
        group: g,
        frame: proposal,
        relay_to: Vec::new(),
    };
    // Alice's frames to Carol travel as items of L_AC; the rest is delivered at once
    let mut to_carol = Vec::new();
    let mut take = |net: &mut Net, outs: Vec<Out>| {
        let (mine, rest) = frames_to(outs, &L_AC);
        to_carol.extend(mine);
        net.run_lenient(0, rest);
    };
    let (_, relays) = on_frame(&mut net.dbs[0], &L_AB, &f).expect("alice takes the proposal");
    take(&mut net, relays);
    let commit = commit_pending(&mut net.dbs[0], &g).expect("commit");
    take(&mut net, commit);
    for i in 0..20 {
        let (_, outs) = send_text(&mut net.dbs[0], &g, &format!("family {i}")).expect("send");
        take(&mut net, outs);
    }
    let (_, outs) = send_text(&mut net.dbs[0], &h, "book club tonight").expect("send");
    take(&mut net, outs);

    arrive_numbered(&mut net, 2, &L_AC, 1, &to_carol);
    assert!(
        texts(&net, 2, &h).contains(&"book club tonight".to_owned()),
        "wedged in the family group, carol stops receiving alice's other group: {} of {} items processed, {} family \
         frames kept, texts there {:?}",
        outbox::in_through(net.dbs[2].conn(), &L_AC).expect("through"),
        to_carol.len(),
        held::count(net.dbs[2].conn(), &g).expect("count"),
        texts(&net, 2, &h),
    );
    assert_eq!(texts(&net, 2, &g).len(), 20);
}

/// `want` costs the sequencer what it resends: one member asking again and again for the same epochs does not queue
/// the same commits again (PROTOCOL §28.7).
#[test]
fn repeated_wants_do_not_queue_the_same_commits_again() {
    let mut net = Net::new();
    let g = net.family();
    for _ in 0..40 {
        let outs = update_keys(&mut net.dbs[0], &g).expect("update");
        net.run(0, outs);
    }
    settle(&net);
    let want = antenna_proto::group::GroupWant { group: g, epoch: 0 };
    let mut queued = 0;
    for _ in 0..50 {
        queued += on_want(&mut net.dbs[0], &L_AC, &want).expect("want").len();
    }
    let waiting = outbox::pending(net.dbs[0].conn(), &L_AC, 100_000).expect("pending");
    let bytes: usize = waiting.iter().map(|r| r.frame.frame.len()).sum();
    // Every commit the sequencer keeps at most once: the group's epochs since it was made
    let kept = epoch_of(&net.dbs[0], &g).expect("epoch");
    assert!(
        waiting.len() as u64 <= kept,
        "50 identical wants made the sequencer queue {queued} commit frames for one member ({} outbox rows, {bytes} \
         bytes waiting on that link)",
        waiting.len(),
    );
}

/// A group that must wait on a link (here Carol lost the commit that opens the family's next epoch, and more of its
/// frames came than she keeps) holds up only its own items: the book club's item behind them goes on, and once the
/// commit comes again on `want` the family's items apply, all of them and in order.
#[test]
fn a_group_waiting_on_a_link_does_not_stop_the_other_groups_on_it() {
    let mut net = Net::new();
    let g = net.family();
    let h = book_club(&mut net);
    settle(&net);
    let carol_was = epoch_of(&net.dbs[2], &g).expect("epoch");

    let mut to_carol = Vec::new();
    let mut take = |net: &mut Net, outs: Vec<Out>| {
        let (mine, rest) = frames_to(outs, &L_AC);
        to_carol.extend(mine);
        net.run_lenient(0, rest);
    };
    // The commit to Carol is lost (an expired mailbox blob): it leaves Alice's outbox unseen
    let (lost, rest) = frames_to(update_keys(&mut net.dbs[0], &g).expect("update"), &L_AC);
    net.run(0, rest);
    assert_eq!(lost.len(), 1);
    settle(&net);
    let count = held::MAX_HELD_PER_LINK as usize + 4;
    for i in 0..count {
        let (_, outs) = send_text(&mut net.dbs[0], &g, &format!("family {i}")).expect("send");
        take(&mut net, outs);
    }
    let (_, outs) = send_text(&mut net.dbs[0], &h, "book club tonight").expect("send");
    take(&mut net, outs);

    arrive_numbered(&mut net, 2, &L_AC, 1, &to_carol);
    assert!(
        texts(&net, 2, &h).contains(&"book club tonight".to_owned()),
        "one group waiting held up another on the link: {} of {} items processed, {} family frames kept",
        outbox::in_through(net.dbs[2].conn(), &L_AC).expect("through"),
        to_carol.len(),
        held::count(net.dbs[2].conn(), &g).expect("count"),
    );
    assert!(texts(&net, 2, &g).is_empty());
    assert_eq!(
        outbox::in_through(net.dbs[2].conn(), &L_AC).expect("through"),
        held::MAX_HELD_PER_LINK as u64,
        "nothing acknowledged past the item that waits"
    );

    // Carol asks for the commit; it comes as the link's next item and goes past the family's waiting items
    let want = antenna_proto::group::GroupWant {
        group: g,
        epoch: carol_was + 1,
    };
    let (again, _) = frames_to(on_want(&mut net.dbs[0], &L_AC, &want).expect("want"), &L_AC);
    assert_eq!(again, lost);
    arrive_numbered(&mut net, 2, &L_AC, to_carol.len() as u64 + 1, &again);
    let expected: Vec<String> = (0..count).map(|i| format!("family {i}")).collect();
    assert_eq!(texts(&net, 2, &g), expected);
    assert_eq!(epoch_of(&net.dbs[2], &g).expect("epoch"), carol_was + 1);
    assert_eq!(
        outbox::in_through(net.dbs[2].conn(), &L_AC).expect("through"),
        to_carol.len() as u64 + 1
    );
}

/// A member that lacks a proposal a commit names (the sequencer passed it on, and it was lost on the way) gets it
/// again with the commit when it asks: `want` resends the proposals each commit names, before the commit.
#[test]
fn a_want_resends_the_proposals_a_commit_names() {
    let mut net = Net::new();
    let g = net.family();
    settle(&net);
    let leave_outs = leave(&mut net.dbs[1], &g).expect("leave");
    let Some(Out::Frame { frame, .. }) = leave_outs.first() else {
        panic!("bob's leave goes to alice: {leave_outs:?}");
    };
    // The proposal Alice passes on to Carol is lost; her commit reaches Carol, who keeps it
    let (passed, _) = on_frame(&mut net.dbs[0], &L_AB, frame).expect("alice takes the leave");
    assert_eq!(passed, vec![Arrived::Proposal]);
    let (commit, _) = frames_to(commit_pending(&mut net.dbs[0], &g).expect("commit"), &L_AC);
    assert_eq!(
        on_frame(&mut net.dbs[2], &L_AC, &commit[0])
            .expect("held")
            .0,
        vec![Arrived::Held]
    );
    settle(&net);

    let want = antenna_proto::group::GroupWant {
        group: g,
        epoch: epoch_of(&net.dbs[2], &g).expect("epoch") + 1,
    };
    let outs = on_want(&mut net.dbs[0], &L_AC, &want).expect("want");
    assert_eq!(outs.len(), 2, "the proposal, then the commit: {outs:?}");
    net.run_lenient(0, outs);
    assert_eq!(list(&net.dbs[2]).expect("list")[0].members, 2);
    assert_eq!(
        epoch_of(&net.dbs[2], &g).expect("epoch"),
        epoch_of(&net.dbs[0], &g).expect("epoch")
    );
    assert_eq!(held::count(net.dbs[2].conn(), &g).expect("count"), 0);
}

/// The sequencer answers one member link's `want` for a group at most once per five minutes, and never queues again a
/// frame that still waits in that link's outbox.
#[test]
fn a_want_is_answered_once_per_window_and_never_twice_for_a_waiting_frame() {
    let mut net = Net::new();
    let g = net.family();
    settle(&net);
    update_keys(&mut net.dbs[0], &g).expect("update");
    settle(&net);
    let want = antenna_proto::group::GroupWant {
        group: g,
        epoch: epoch_of(&net.dbs[0], &g).expect("epoch"),
    };
    let t = crate::now_ms();
    let ask = |net: &mut Net, at: u64| {
        on_want_at(&mut net.dbs[0], &L_AC, &want, at)
            .expect("want")
            .len()
    };
    assert_eq!(ask(&mut net, t), 1, "the commit carol lacks");
    settle(&net);
    assert_eq!(
        ask(&mut net, t + 60_000),
        0,
        "asked again within the window"
    );
    assert_eq!(
        ask(&mut net, t + outbox::WANT_ANSWER_MS),
        1,
        "past the window"
    );
    // Past the next window, but the commit still waits in the outbox: nothing new
    assert_eq!(
        ask(&mut net, t + 2 * outbox::WANT_ANSWER_MS),
        0,
        "a commit still waiting is queued again"
    );
    assert_eq!(
        outbox::pending(net.dbs[0].conn(), &L_AC, 100)
            .expect("pending")
            .len(),
        1
    );
}
