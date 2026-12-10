// SPDX-License-Identifier: AGPL-3.0-only
//! The consent and outcome rules of PROTOCOL §26.8 between two books, steps carried by hand: who may start, who may
//! answer, what stops, the timers, all or nothing after the call, and which files count as a recording.

use super::*;

const T0: u64 = 1_790_000_000_000;
const CALL: [u8; 16] = [9; 16];
const LINK_A: &str = "aa"; // Alice's link to Bob, as Alice's node names it
const LINK_B: &str = "bb"; // Bob's link to Alice

fn id() -> String {
    hex(&CALL)
}

fn av() -> Vec<RecordKind> {
    vec![RecordKind::Audio, RecordKind::Video]
}

fn yes() -> RecordConsent {
    RecordConsent {
        audio: true,
        video: Some(true),
        cannot: false,
    }
}

fn in_call(acts: &[Act]) -> Vec<RecordStep> {
    acts.iter()
        .filter_map(|a| match a {
            Act::InCall(s) => Some(s.clone()),
            _ => None,
        })
        .collect()
}

fn phase(b: &Book) -> RecordPhase {
    b.get(&id())
        .map(|r| r.phase)
        .unwrap_or(RecordPhase::Declined)
}

/// Every in-call step of `acts` from one book arrives at the other.
fn carry(acts: &[Act], to: &mut Book, link: &str, now: u64) -> Vec<Act> {
    let mut out = Vec::new();
    for s in in_call(acts) {
        out.extend(to.receive(&CALL, link, s, true, now).unwrap());
    }
    out
}

/// Every step after the call waiting in `from`'s outbox arrives at `to`.
fn deliver(from: &mut Book, to: &mut Book, link: &str, now: u64) -> Vec<Act> {
    let mut out = Vec::new();
    while let Some(s) = from.next_out(&id()) {
        // As the node does (`rec_after_call`): a stop the step overtook first, then the step
        out.extend(to.stop_overtaken(&CALL, link, &s, now));
        out.extend(to.receive(&CALL, link, s.clone(), true, now).unwrap());
        from.delivered(&id(), &s);
    }
    out
}

fn track(name: &str, size: u64) -> RecordTrack {
    RecordTrack {
        name: name.into(),
        size,
        blake3: [name.len() as u8; 32],
    }
}

/// Alice asks for voice and video, Bob agrees: both record; Bob stops: both stop.
fn recording_pair() -> (Book, Book) {
    let (mut a, mut b) = (Book::default(), Book::default());
    let acts = a.ask(&CALL, LINK_A, av(), T0).unwrap();
    assert_eq!(phase(&a), RecordPhase::Asking);
    carry(&acts, &mut b, LINK_B, T0 + 50);
    assert_eq!(phase(&b), RecordPhase::Asking);
    assert_eq!(b.get(&id()).unwrap().answered, None);
    let acts = b.consent(&id(), yes(), T0 + 3_000).unwrap();
    // Bob's yes alone records nothing at Bob's: he waits for Alice's start
    assert_eq!(phase(&b), RecordPhase::Asking);
    let back = carry(&acts, &mut a, LINK_A, T0 + 3_050);
    assert_eq!(phase(&a), RecordPhase::Recording);
    assert!(back.contains(&Act::MakeDir));
    let fwd = carry(&back, &mut b, LINK_B, T0 + 3_100);
    assert_eq!(phase(&b), RecordPhase::Recording);
    assert!(fwd.contains(&Act::MakeDir));
    (a, b)
}

#[test]
fn everyone_agrees_then_either_side_stops_it_for_both() {
    let (mut a, mut b) = recording_pair();
    let acts = b.stop(&id(), T0 + 60_000).unwrap();
    assert_eq!(phase(&b), RecordPhase::Stopped);
    carry(&acts, &mut a, LINK_A, T0 + 60_050);
    assert_eq!(phase(&a), RecordPhase::Stopped);

    // The other way round: Alice stops
    let (mut a, mut b) = recording_pair();
    let acts = a.stop(&id(), T0 + 60_000).unwrap();
    carry(&acts, &mut b, LINK_B, T0 + 60_050);
    assert_eq!(phase(&b), RecordPhase::Stopped);
    // The end of the call stops it as well
    let (mut a, _) = recording_pair();
    assert_eq!(a.call_ended(&id(), T0 + 9_000), vec![Act::Changed]);
    assert_eq!(phase(&a), RecordPhase::Stopped);
}

/// Negative control: with the asked side's own-yes check removed from `receive_start`, Bob would record on Alice's
/// word alone, and this test fails.
#[test]
fn a_start_without_this_sides_yes_records_nothing_and_says_stop() {
    let (mut a, mut b) = (Book::default(), Book::default());
    let acts = a.ask(&CALL, LINK_A, av(), T0).unwrap();
    carry(&acts, &mut b, LINK_B, T0 + 50);
    // A (modified) Alice starts without Bob's answer
    let acts = b
        .receive(&CALL, LINK_B, RecordStep::Start, true, T0 + 100)
        .unwrap();
    assert_ne!(phase(&b), RecordPhase::Recording);
    assert!(!acts.contains(&Act::MakeDir));
    assert_eq!(in_call(&acts), vec![RecordStep::Stop]);

    // And after Bob said no: a start changes nothing
    let (mut a, mut b) = (Book::default(), Book::default());
    let acts = a.ask(&CALL, LINK_A, av(), T0).unwrap();
    carry(&acts, &mut b, LINK_B, T0 + 50);
    b.consent(&id(), RecordConsent::no(), T0 + 60).unwrap();
    let acts = b
        .receive(&CALL, LINK_B, RecordStep::Start, true, T0 + 100)
        .unwrap();
    assert_eq!(phase(&b), RecordPhase::Declined);
    assert!(acts.is_empty());
}

/// The asking side starts only on a consent that covers every asked kind.
#[test]
fn a_partial_or_device_no_declines_and_never_starts() {
    for (c, reason) in [
        (
            RecordConsent {
                audio: true,
                video: Some(false),
                cannot: false,
            },
            RecordReason::ContactDeclined,
        ),
        (
            RecordConsent {
                audio: true,
                video: None,
                cannot: false,
            },
            RecordReason::ContactDeclined,
        ),
        (
            RecordConsent {
                audio: false,
                video: None,
                cannot: true,
            },
            RecordReason::ContactCannot,
        ),
    ] {
        let mut a = Book::default();
        a.ask(&CALL, LINK_A, av(), T0).unwrap();
        let acts = a
            .receive(&CALL, LINK_A, RecordStep::Consent(c), true, T0 + 10)
            .unwrap();
        assert!(in_call(&acts).is_empty(), "{c:?}");
        assert_eq!(phase(&a), RecordPhase::Declined);
        assert_eq!(a.get(&id()).unwrap().reason, Some(reason));
    }
}

/// Negative control: without the `by_me` filter in `receive_consent`, Bob's "consent" to his own question would start
/// Alice's recording, and this test fails.
#[test]
fn a_consent_from_the_side_that_asked_is_ignored() {
    let (mut a, mut b) = (Book::default(), Book::default());
    // Bob asks Alice
    let acts = b.ask(&CALL, LINK_B, av(), T0).unwrap();
    carry(&acts, &mut a, LINK_A, T0 + 50);
    assert_eq!(phase(&a), RecordPhase::Asking);
    // Bob then sends a "consent" as if Alice had agreed
    let acts = a
        .receive(&CALL, LINK_A, RecordStep::Consent(yes()), true, T0 + 60)
        .unwrap();
    assert!(acts.is_empty());
    let r = a.get(&id()).unwrap();
    assert_eq!(r.phase, RecordPhase::Asking);
    assert_eq!(r.answered, None);
    // A start from Bob now still records nothing at Alice's: she has not answered
    let acts = a
        .receive(&CALL, LINK_A, RecordStep::Start, true, T0 + 70)
        .unwrap();
    assert_ne!(phase(&a), RecordPhase::Recording);
    assert!(!acts.contains(&Act::MakeDir));
}

#[test]
fn no_answer_in_a_minute_is_a_no_on_both_sides() {
    let (mut a, mut b) = (Book::default(), Book::default());
    let acts = a.ask(&CALL, LINK_A, av(), T0).unwrap();
    carry(&acts, &mut b, LINK_B, T0);
    assert!(b.tick(T0 + ASK_MS - 1).is_empty());
    let t = b.tick(T0 + ASK_MS);
    assert_eq!(t.len(), 1);
    assert_eq!(
        in_call(&t[0].1),
        vec![RecordStep::Consent(RecordConsent::no())]
    );
    assert_eq!(phase(&b), RecordPhase::Declined);
    assert_eq!(b.get(&id()).unwrap().reason, Some(RecordReason::NoAnswer));
    // Alice gives up a little later even if Bob's "no" is lost, and tells Bob
    assert!(a.tick(T0 + ASK_MS).is_empty());
    let t = a.tick(T0 + ASK_MS + ASK_GRACE_MS);
    assert_eq!(in_call(&t[0].1), vec![RecordStep::Stop]);
    assert_eq!(phase(&a), RecordPhase::Declined);
    // Nothing was ever recorded: no folder was made, so none is deleted
    assert!(!t[0].1.contains(&Act::MakeDir));
}

#[test]
fn a_contact_below_the_level_floor_is_answered_no_without_a_question() {
    let mut b = Book::default();
    let acts = b
        .receive(
            &CALL,
            LINK_B,
            RecordStep::Ask(RecordAsk { kinds: av() }),
            false,
            T0,
        )
        .unwrap();
    assert_eq!(
        in_call(&acts),
        vec![RecordStep::Consent(RecordConsent::no())]
    );
    assert!(b.get(&id()).is_none());
}

#[test]
fn asks_are_one_at_a_time_and_at_most_three_per_call() {
    let mut a = Book::default();
    a.ask(&CALL, LINK_A, av(), T0).unwrap();
    assert_eq!(
        a.ask(&CALL, LINK_A, av(), T0 + 1).unwrap_err().code,
        code::BUSY
    );
    // A repeated ask from the contact while one is open is dropped
    let mut b = Book::default();
    let ask = || RecordStep::Ask(RecordAsk { kinds: av() });
    b.receive(&CALL, LINK_B, ask(), true, T0).unwrap();
    assert!(
        b.receive(&CALL, LINK_B, ask(), true, T0 + 1)
            .unwrap()
            .is_empty()
    );
    for n in 1..MAX_ASKS {
        b.consent(&id(), RecordConsent::no(), T0 + 2 + u64::from(n))
            .unwrap();
        assert_eq!(
            b.receive(&CALL, LINK_B, ask(), true, T0 + 10 + u64::from(n))
                .unwrap(),
            vec![Act::Changed]
        );
    }
    b.consent(&id(), RecordConsent::no(), T0 + 20).unwrap();
    assert!(
        b.receive(&CALL, LINK_B, ask(), true, T0 + 30)
            .unwrap()
            .is_empty()
    );
    assert_eq!(phase(&b), RecordPhase::Declined);
}

#[test]
fn a_stop_before_everyone_agreed_withdraws_the_ask() {
    let (mut a, mut b) = (Book::default(), Book::default());
    let acts = a.ask(&CALL, LINK_A, av(), T0).unwrap();
    carry(&acts, &mut b, LINK_B, T0);
    let acts = a.stop(&id(), T0 + 5).unwrap();
    carry(&acts, &mut b, LINK_B, T0 + 6);
    assert_eq!(phase(&b), RecordPhase::Declined);
    assert_eq!(b.get(&id()).unwrap().reason, Some(RecordReason::Withdrawn));
    // The asked side may withdraw its yes before the start
    let (mut a, mut b) = (Book::default(), Book::default());
    let acts = a.ask(&CALL, LINK_A, av(), T0).unwrap();
    carry(&acts, &mut b, LINK_B, T0);
    b.consent(&id(), yes(), T0 + 1).unwrap();
    let acts = b.stop(&id(), T0 + 2).unwrap();
    carry(&acts, &mut a, LINK_A, T0 + 3);
    assert_eq!(phase(&a), RecordPhase::Declined);
    assert_eq!(
        a.get(&id()).unwrap().reason,
        Some(RecordReason::ContactDeclined)
    );
}

/// Both choose "send": the files are announced first, then the choice; both reach `sending`, and only the announced
/// files count as the recording. Negative control: with `settle` taking this side's "send" as enough, Alice is
/// `sending` before Bob chose, and this test fails.
/// The contact stops and chooses at once: its `tracks` and `decide` (outside the call's order) arrive before its `stop`
/// (in it). This side takes them as the stop and keeps them; it never drops them as late, which left the recording
/// waiting for a choice that had come (found on an iPhone, 2026-12-04). Negative control: with `stop_overtaken` doing
/// nothing, Bob's `theirs` stays empty and this test fails.
#[test]
fn a_choice_that_overtakes_the_contacts_stop_is_kept() {
    let (mut a, mut b) = recording_pair();
    let stop = a.stop(&id(), T0 + 30_000).unwrap();
    let ta = vec![track("video.mov", 20 << 20), track("timing.json", 600)];
    a.decide(&id(), RecordChoice::Send, ta, T0 + 30_100)
        .unwrap();
    // The steps after the call arrive first; Bob still records
    assert_eq!(phase(&b), RecordPhase::Recording);
    let acts = deliver(&mut a, &mut b, LINK_B, T0 + 30_200);
    assert!(acts.contains(&Act::Changed));
    assert_eq!(phase(&b), RecordPhase::Stopped, "taken as Alice's stop");
    assert_eq!(b.get(&id()).unwrap().theirs, Some(RecordChoice::Send));
    // The stop that comes later changes nothing
    carry(&stop, &mut b, LINK_B, T0 + 30_400);
    assert_eq!(phase(&b), RecordPhase::Stopped);
    assert_eq!(b.get(&id()).unwrap().theirs, Some(RecordChoice::Send));
    // Bob sends too: the outcome is "send" on both sides
    b.decide(
        &id(),
        RecordChoice::Send,
        vec![track("audio.m4a", 1 << 20)],
        T0 + 40_000,
    )
    .unwrap();
    assert_eq!(phase(&b), RecordPhase::Sending);
    deliver(&mut b, &mut a, LINK_A, T0 + 40_100);
    assert_eq!(phase(&a), RecordPhase::Sending);
}

/// The overtaken stop holds even when the step that carried it is refused (here files larger than the recording could
/// be): this device's recording stops, and the refusal goes back to the contact.
#[test]
fn an_overtaken_stop_holds_when_its_step_is_refused() {
    let (_, mut b) = recording_pair();
    let huge = RecordStep::Tracks(vec![track("video.mov", u64::MAX / 2)]);
    let acts = b.stop_overtaken(&CALL, LINK_B, &huge, T0 + 10_000);
    assert!(acts.contains(&Act::Changed), "{acts:?}");
    assert_eq!(phase(&b), RecordPhase::Stopped);
    assert!(b.receive(&CALL, LINK_B, huge, true, T0 + 10_000).is_err());
    assert_eq!(phase(&b), RecordPhase::Stopped);
    // Another link's contact stops nothing here
    let (_, mut b) = recording_pair();
    let step = RecordStep::Decide(RecordChoice::Send);
    assert!(
        b.stop_overtaken(&CALL, LINK_A, &step, T0 + 10_000)
            .is_empty()
    );
    assert_eq!(phase(&b), RecordPhase::Recording);
}

#[test]
fn everyone_sends_then_only_announced_files_are_the_recording() {
    let (mut a, mut b) = recording_pair();
    let acts = a.stop(&id(), T0 + 63_100).unwrap();
    carry(&acts, &mut b, LINK_B, T0 + 63_100);
    let ta = vec![track("video.mov", 40 << 20), track("timing.json", 900)];
    let tb = vec![track("audio.m4a", 1 << 20)];
    let acts = a
        .decide(&id(), RecordChoice::Send, ta.clone(), T0 + 70_000)
        .unwrap();
    assert!(acts.contains(&Act::Deliver));
    assert_eq!(phase(&a), RecordPhase::Stopped);
    deliver(&mut a, &mut b, LINK_B, T0 + 70_100);
    assert_eq!(b.get(&id()).unwrap().theirs, Some(RecordChoice::Send));
    assert_eq!(phase(&b), RecordPhase::Stopped);
    b.decide(&id(), RecordChoice::Send, tb.clone(), T0 + 80_000)
        .unwrap();
    assert_eq!(phase(&b), RecordPhase::Sending);
    // Bob offers only after his own steps were delivered
    assert!(b.to_offer().is_empty());
    deliver(&mut b, &mut a, LINK_A, T0 + 80_100);
    assert_eq!(phase(&a), RecordPhase::Sending);
    assert_eq!(b.to_offer().len(), 1);
    assert_eq!(a.to_offer()[0].2, ta);

    // Bob's node takes Alice's announced files, nothing else
    let v = &ta[0];
    assert_eq!(
        b.track_match(LINK_B, v.size, &v.blake3),
        Some(TrackMatch::Take {
            call: id(),
            name: "video.mov".into()
        })
    );
    assert_eq!(b.track_match(LINK_B, v.size + 1, &v.blake3), None);
    assert_eq!(b.track_match(LINK_B, v.size, &[0; 32]), None);
    assert_eq!(b.track_match(LINK_A, v.size, &v.blake3), None);
    assert!(b.track_received(&id(), "video.mov", "f1"));
    // A file is taken once
    assert_eq!(b.track_match(LINK_B, v.size, &v.blake3), None);
    assert!(!b.get(&id()).unwrap().complete());
    b.track_received(&id(), "timing.json", "f2");
    b.offered(&id(), BTreeMap::new());
    assert!(b.get(&id()).unwrap().complete());
}

#[test]
fn one_dont_send_discards_on_every_device_and_deletes_the_folder() {
    let (mut a, mut b) = recording_pair();
    let acts = a.stop(&id(), T0 + 10_000).unwrap();
    carry(&acts, &mut b, LINK_B, T0 + 10_000);
    a.decide(
        &id(),
        RecordChoice::Send,
        vec![track("video.mov", 9)],
        T0 + 11_000,
    )
    .unwrap();
    deliver(&mut a, &mut b, LINK_B, T0 + 11_000);
    let acts = b
        .decide(&id(), RecordChoice::Discard, vec![], T0 + 12_000)
        .unwrap();
    assert!(acts.contains(&Act::DeleteDir));
    assert_eq!(phase(&b), RecordPhase::Discarded);
    let acts = deliver(&mut b, &mut a, LINK_A, T0 + 12_100);
    assert!(acts.contains(&Act::DeleteDir));
    assert_eq!(phase(&a), RecordPhase::Discarded);
    assert_eq!(
        a.get(&id()).unwrap().reason,
        Some(RecordReason::ContactDiscarded)
    );
    // Nothing is offered, and an announced file arriving anyway is refused
    assert!(a.to_offer().is_empty() && b.to_offer().is_empty());
    assert_eq!(
        b.track_match(LINK_B, 9, &track("video.mov", 9).blake3),
        Some(TrackMatch::Refuse)
    );
    // "discard" is final: a later "send" changes nothing, and the info offers no folder
    b.decide(&id(), RecordChoice::Send, vec![], T0 + 13_000)
        .unwrap();
    assert_eq!(phase(&b), RecordPhase::Discarded);
    assert_eq!(
        b.get(&id()).unwrap().info("alice", Some("/r".into())).dir,
        None
    );
}

#[test]
fn a_late_send_for_a_discarded_recording_is_answered_discard_again() {
    let (mut a, mut b) = recording_pair();
    a.stop(&id(), T0 + 10_000).unwrap();
    b.call_ended(&id(), T0 + 10_000);
    b.decide(&id(), RecordChoice::Discard, vec![], T0 + 11_000)
        .unwrap();
    while let Some(s) = b.next_out(&id()) {
        b.delivered(&id(), &s); // lost on the way
    }
    a.decide(&id(), RecordChoice::Send, vec![], T0 + 12_000)
        .unwrap();
    let acts = deliver(&mut a, &mut b, LINK_B, T0 + 12_100);
    assert_eq!(acts, vec![Act::Deliver]);
    deliver(&mut b, &mut a, LINK_A, T0 + 12_200);
    assert_eq!(phase(&a), RecordPhase::Discarded);
}

#[test]
fn send_can_become_dont_send_until_the_outcome_and_a_late_take_back_discards_both() {
    let (mut a, mut b) = recording_pair();
    a.stop(&id(), T0 + 10_000).unwrap();
    b.call_ended(&id(), T0 + 10_000);
    a.decide(&id(), RecordChoice::Send, vec![], T0 + 11_000)
        .unwrap();
    let acts = a
        .decide(&id(), RecordChoice::Discard, vec![], T0 + 11_500)
        .unwrap();
    assert!(acts.contains(&Act::DeleteDir));
    // Bob had already got Alice's "send" and sent his own: he is `sending` when her "discard" arrives
    b.receive(&CALL, LINK_B, RecordStep::Tracks(vec![]), true, T0 + 11_100)
        .unwrap();
    b.receive(
        &CALL,
        LINK_B,
        RecordStep::Decide(RecordChoice::Send),
        true,
        T0 + 11_100,
    )
    .unwrap();
    b.decide(&id(), RecordChoice::Send, vec![], T0 + 11_200)
        .unwrap();
    assert_eq!(phase(&b), RecordPhase::Sending);
    let acts = b
        .receive(
            &CALL,
            LINK_B,
            RecordStep::Decide(RecordChoice::Discard),
            true,
            T0 + 11_600,
        )
        .unwrap();
    assert!(acts.contains(&Act::DeleteDir));
    assert_eq!(phase(&b), RecordPhase::Discarded);
}

#[test]
fn no_choice_in_seven_days_discards_and_tells_the_contact() {
    let (mut a, _) = recording_pair();
    a.stop(&id(), T0 + 10_000).unwrap();
    assert!(a.tick(T0 + 10_000 + DECIDE_MS - 1).is_empty());
    let t = a.tick(T0 + 10_000 + DECIDE_MS);
    assert!(t[0].1.contains(&Act::DeleteDir));
    assert_eq!(phase(&a), RecordPhase::Discarded);
    assert_eq!(a.get(&id()).unwrap().reason, Some(RecordReason::Expired));
    assert_eq!(
        a.next_out(&id()),
        Some(RecordStep::Decide(RecordChoice::Discard))
    );
    // Remembered for a while (a late "send" gets its answer), then forgotten once the contact was told
    a.delivered(&id(), &RecordStep::Decide(RecordChoice::Discard));
    a.tick(T0 + 10_000 + DECIDE_MS + DISCARDED_KEEP_MS);
    assert!(a.get(&id()).is_none());
}

#[test]
fn announced_files_are_bounded_by_how_long_it_recorded_and_send_needs_them() {
    let (mut a, mut b) = recording_pair();
    a.stop(&id(), T0 + 3_050 + 60_000).unwrap(); // a minute here
    b.call_ended(&id(), T0 + 63_100);
    let big = vec![track("video.mov", max_track_size(60 + START_SKEW_SECS) + 1)];
    assert_eq!(
        a.receive(&CALL, LINK_A, RecordStep::Tracks(big), true, T0 + 70_000),
        Err(Refuse::Malformed)
    );
    let fits = vec![track("video.mov", max_track_size(60))];
    assert!(
        a.receive(&CALL, LINK_A, RecordStep::Tracks(fits), true, T0 + 70_000)
            .is_ok()
    );
    let mut c = Book::default();
    c.ask(&CALL, LINK_A, av(), T0).unwrap();
    c.receive(&CALL, LINK_A, RecordStep::Consent(yes()), true, T0 + 1)
        .unwrap();
    c.call_ended(&id(), T0 + 2);
    assert_eq!(
        c.receive(
            &CALL,
            LINK_A,
            RecordStep::Decide(RecordChoice::Send),
            true,
            T0 + 3
        ),
        Err(Refuse::Malformed)
    );
}

#[test]
fn another_links_contact_cannot_touch_a_recording() {
    let (mut a, _) = recording_pair();
    assert_eq!(
        a.receive(&CALL, "cc", RecordStep::Stop, true, T0 + 5_000),
        Err(Refuse::Malformed)
    );
    assert_eq!(phase(&a), RecordPhase::Recording);
}

#[test]
fn a_restart_stops_a_recording_and_ends_an_open_ask() {
    let (mut a, _) = recording_pair();
    let mut c = Book::default();
    c.ask(&CALL, LINK_A, av(), T0).unwrap();
    a.restore(T0 + 99);
    c.restore(T0 + 99);
    assert_eq!(phase(&a), RecordPhase::Stopped);
    assert_eq!(phase(&c), RecordPhase::Declined);
    // Survives the store's JSON
    let back: Book = serde_json::from_str(&serde_json::to_string(&a).unwrap()).unwrap();
    assert_eq!(back, a);
}

#[test]
fn the_folder_and_files_are_shown_only_while_they_exist() {
    let (mut a, _) = recording_pair();
    let r = a.get(&id()).unwrap().info("bob", Some("/rec".into()));
    assert_eq!(r.dir.as_deref(), Some("/rec"));
    assert_eq!(r.phase, RecordPhase::Recording);
    a.stop(&id(), T0 + 9_000).unwrap();
    let r = a.get(&id()).unwrap().info("bob", Some("/rec".into()));
    assert_eq!(r.until_ms, Some(T0 + 9_000 + DECIDE_MS));
    // Declined: no folder
    let mut c = Book::default();
    c.ask(&CALL, LINK_A, av(), T0).unwrap();
    c.stop(&id(), T0 + 1).unwrap();
    assert_eq!(
        c.get(&id()).unwrap().info("bob", Some("/rec".into())).dir,
        None
    );
}
