// SPDX-License-Identifier: AGPL-3.0-only
//! The rules of PROTOCOL §26.2 that need no network: levels, presence, one call per link, order, limits, timers.

use super::*;

const T0: u64 = 1_790_000_000_000;
const SDP: &str = "v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n\
m=audio 9 UDP/TLS/RTP/SAVPF 111\r\nc=IN IP4 0.0.0.0\r\n\
a=fingerprint:sha-256 AB:CD:EF\r\n\
a=candidate:1 1 udp 2122260223 192.0.2.10 50000 typ host\r\n\
a=candidate:2 1 udp 1686052607 203.0.113.9 50001 typ srflx raddr 192.0.2.10 rport 50000\r\n\
a=candidate:3 1 udp 41885439 198.51.100.4 49200 typ relay raddr 203.0.113.9 rport 50001\r\n";

fn link(b: u8) -> LinkId {
    LinkId([b; 32])
}

fn ticket() -> RelayTicket {
    RelayTicket {
        urls: vec!["turns:t.example.net:443?transport=tcp".into()],
        username: "1790043200:5f2c9a1e0b7d4c33".into(),
        credential: "MZA3N6TRKDqXdn8RR8vvETxeF9s=".into(),
        expires: 1_790_043_200,
    }
}

fn cand(kind: &str) -> CallCandidate {
    CallCandidate {
        candidate: format!("candidate:1 1 udp 1 192.0.2.10 50000 typ {kind}"),
        mid: "0".into(),
        index: Some(0),
    }
}

fn signal(id: [u8; 16], seq: u32, ts: u64, msg: CallStep) -> CallSignal {
    CallSignal {
        v: CALL_VERSION,
        call: id,
        seq,
        ts,
        msg,
    }
}

fn offer(id: [u8; 16], ts: u64) -> CallSignal {
    signal(
        id,
        1,
        ts,
        CallStep::Offer(CallOffer {
            media: CallMedia::Audio,
            sdp: SDP.into(),
            relays: vec![ticket()],
        }),
    )
}

fn sent(out: &[Out]) -> Vec<&CallSignal> {
    out.iter()
        .filter_map(|o| match o {
            Out::Send(_, s) => Some(s),
            _ => None,
        })
        .collect()
}

fn hangup(id: [u8; 16], seq: u32, reason: HangupReason) -> CallSignal {
    signal(id, seq, T0, CallStep::Hangup(CallHangup { reason }))
}

/// Outgoing at level 3: the SDP goes as given with the tickets; the answer and ringing move the phase; at level 2 only
/// relay candidates leave and no ticket goes; the contact's tickets are kept only at level 3 and above.
#[test]
fn levels_decide_candidates_tickets_and_presence() {
    let mut r = Registry::default();
    let out = r
        .start(
            [1; 16],
            link(1),
            3,
            CallMedia::Audio,
            SDP,
            vec![ticket()],
            T0,
        )
        .unwrap();
    let s = sent(&out);
    assert_eq!(s.len(), 1);
    assert_eq!(s[0].seq, 1);
    let CallStep::Offer(o) = &s[0].msg else {
        panic!("{s:?}")
    };
    // Relay only at every level now (DIRECT_MEDIA off, D-189); tickets still go to level 3 and above
    assert!(
        !o.sdp.contains("typ host") && o.relays.len() == 1,
        "{}",
        o.sdp
    );

    let mut r2 = Registry::default();
    let out = r2
        .start(
            [2; 16],
            link(2),
            2,
            CallMedia::Audio,
            SDP,
            vec![ticket()],
            T0,
        )
        .unwrap();
    let CallStep::Offer(o) = &sent(&out)[0].msg else {
        panic!()
    };
    assert!(
        !o.sdp.contains("typ host") && !o.sdp.contains("typ srflx"),
        "{}",
        o.sdp
    );
    assert!(o.sdp.contains("typ relay"));
    assert!(o.relays.is_empty(), "no ticket to a contact at level 2");
    // Trickled candidates at level 2: only relay ones leave; nothing at all when none is left
    let out = r2
        .ice(
            &[2; 16],
            vec![cand("host"), cand("srflx"), cand("relay")],
            false,
            T0,
        )
        .unwrap();
    let CallStep::Ice(i) = &sent(&out)[0].msg else {
        panic!()
    };
    assert_eq!(i.candidates.len(), 1);
    assert_eq!(i.candidates[0].kind(), Some("relay"));
    assert!(
        r2.ice(&[2; 16], vec![cand("host")], false, T0)
            .unwrap()
            .is_empty()
    );

    // Incoming from level 3: rings, sends `ringing`, keeps the caller's tickets
    let mut r3 = Registry::default();
    let out = r3.receive(link(3), 3, offer([3; 16], T0), T0).unwrap();
    assert!(
        sent(&out)
            .iter()
            .any(|s| s.msg == CallStep::Ringing && s.seq == 1)
    );
    let c = r3.get(&[3; 16]).unwrap();
    assert_eq!(c.phase, CallPhase::Incoming);
    assert_eq!(c.their_tickets.len(), 1);
    assert!(c.offer_sdp.is_some());
    // From level 2: rings here, but no presence goes back and the caller's tickets are not used
    let mut r4 = Registry::default();
    let out = r4.receive(link(4), 2, offer([4; 16], T0), T0).unwrap();
    assert!(sent(&out).is_empty(), "{out:?}");
    assert!(r4.get(&[4; 16]).unwrap().their_tickets.is_empty());
    assert!(r4.get(&[4; 16]).unwrap().relay_only);
    // From level 1: refused before anything rings
    let mut r5 = Registry::default();
    assert_eq!(
        r5.receive(link(5), 1, offer([5; 16], T0), T0),
        Err(Refuse::Level)
    );
    assert!(r5.get(&[5; 16]).is_none());
}

/// A whole call: offer, ringing, answer, candidates both ways, renegotiation, hangup.
#[test]
fn a_call_from_offer_to_hangup() {
    let (a, b) = (link(1), link(2));
    let mut caller = Registry::default();
    let mut callee = Registry::default();
    let id = [7; 16];
    let o = caller
        .start(id, a, 4, CallMedia::Video, SDP, Vec::new(), T0)
        .unwrap();
    let off = sent(&o)[0].clone();
    let rung = callee.receive(b, 4, off, T0).unwrap();
    let ringing = sent(&rung)[0].clone();
    let out = caller.receive(a, 4, ringing, T0).unwrap();
    assert_eq!(out, vec![Out::Changed(id)]);
    assert_eq!(caller.get(&id).unwrap().phase, CallPhase::Ringing);

    let ans = callee.answer(&id, SDP, vec![ticket()], T0 + 3_000).unwrap();
    assert_eq!(callee.get(&id).unwrap().phase, CallPhase::Answered);
    assert!(callee.get(&id).unwrap().offer_sdp.is_none());
    let ans = sent(&ans)[0].clone();
    assert_eq!(ans.seq, 2);
    let out = caller.receive(a, 4, ans, T0 + 3_100).unwrap();
    assert!(matches!(
        &out[0],
        Out::Signal(_, CallSignalBody::Answer { .. })
    ));
    assert_eq!(caller.get(&id).unwrap().phase, CallPhase::Answered);
    assert_eq!(caller.get(&id).unwrap().their_tickets.len(), 1);
    // Both sides show the same 4 emoji, from the two fingerprints (§26.10)
    let emoji = callee
        .get(&id)
        .unwrap()
        .emoji
        .clone()
        .expect("the callee's emoji");
    assert_eq!(emoji.len(), 4);
    assert_eq!(caller.get(&id).unwrap().emoji.as_ref(), Some(&emoji));

    let ice = caller
        .ice(&id, vec![cand("host")], true, T0 + 3_200)
        .unwrap();
    let out = callee
        .receive(b, 4, sent(&ice)[0].clone(), T0 + 3_300)
        .unwrap();
    assert!(matches!(
        &out[0],
        Out::Signal(_, CallSignalBody::Ice { end: true, .. })
    ));

    let re = callee
        .renegotiate(&id, SdpKind::Offer, SDP, T0 + 9_000)
        .unwrap();
    let out = caller
        .receive(a, 4, sent(&re)[0].clone(), T0 + 9_000)
        .unwrap();
    assert!(matches!(
        &out[0],
        Out::Signal(
            _,
            CallSignalBody::Renegotiate {
                kind: SdpKind::Offer,
                ..
            }
        )
    ));

    let bye = caller
        .hangup(&id, HangupReason::Ended, T0 + 60_000)
        .unwrap();
    assert_eq!(caller.get(&id).unwrap().phase, CallPhase::Ended);
    callee
        .receive(b, 4, sent(&bye)[0].clone(), T0 + 60_000)
        .unwrap();
    let c = callee.get(&id).unwrap();
    assert_eq!(
        (c.phase, c.reason),
        (CallPhase::Ended, Some(HangupReason::Ended))
    );
    assert_eq!(callee.live().count(), 0);
    // Late steps of the ended call are dropped quietly
    assert_eq!(
        callee.receive(b, 4, hangup(id, 9, HangupReason::Ended), T0 + 61_000),
        Ok(Vec::new())
    );
}

/// One call per link: a second offer gets `hangup{busy}`; at glare the lower ID wins on both sides.
#[test]
fn one_call_per_link_and_glare() {
    let a = link(1);
    let mut r = Registry::default();
    r.receive(a, 4, offer([5; 16], T0), T0).unwrap();
    let out = r.receive(a, 4, offer([6; 16], T0), T0).unwrap();
    let s = sent(&out);
    assert_eq!(s.len(), 1);
    assert_eq!(s[0].call, [6; 16]);
    assert_eq!(
        s[0].msg,
        CallStep::Hangup(CallHangup {
            reason: HangupReason::Busy
        })
    );
    assert_eq!(r.live().count(), 1);
    // The app cannot start a second call with the same contact
    let e = r
        .start([8; 16], a, 4, CallMedia::Audio, SDP, Vec::new(), T0)
        .unwrap_err();
    assert_eq!(e.code, code::BUSY);

    // Glare: this side offered [9], the contact offered [3] at once: [3] wins, this side's [9] ends
    let mut g = Registry::default();
    g.start([9; 16], a, 4, CallMedia::Audio, SDP, Vec::new(), T0)
        .unwrap();
    let out = g.receive(a, 4, offer([3; 16], T0), T0).unwrap();
    assert!(out.contains(&Out::Changed([9; 16])));
    assert_eq!(g.get(&[9; 16]).unwrap().phase, CallPhase::Ended);
    assert_eq!(g.get(&[3; 16]).unwrap().phase, CallPhase::Incoming);
    // The other side holds [3] and gets offer [9]: busy, its own call stays
    let mut h = Registry::default();
    h.start([3; 16], a, 4, CallMedia::Audio, SDP, Vec::new(), T0)
        .unwrap();
    let out = h.receive(a, 4, offer([9; 16], T0), T0).unwrap();
    assert_eq!(sent(&out)[0].call, [9; 16]);
    assert_eq!(h.get(&[3; 16]).unwrap().phase, CallPhase::Calling);
}

/// At most [`MAX_CALLS`] at once; at most [`OFFERS_PER_MINUTE`] offers from one contact per minute.
#[test]
fn limits() {
    let mut r = Registry::default();
    for i in 0..MAX_CALLS as u8 {
        r.receive(link(i), 4, offer([i + 1; 16], T0), T0).unwrap();
    }
    let out = r.receive(link(100), 4, offer([200; 16], T0), T0).unwrap();
    assert!(matches!(
        sent(&out)[0].msg,
        CallStep::Hangup(CallHangup {
            reason: HangupReason::Busy
        })
    ));
    let e = r
        .start(
            [201; 16],
            link(101),
            4,
            CallMedia::Audio,
            SDP,
            Vec::new(),
            T0,
        )
        .unwrap_err();
    assert_eq!(e.code, code::BUSY);

    let mut q = Registry::default();
    let l = link(9);
    for i in 0..OFFERS_PER_MINUTE as u8 {
        let id = [i + 10; 16];
        q.receive(l, 4, offer(id, T0), T0).unwrap();
        q.hangup(&id, HangupReason::Declined, T0).unwrap();
    }
    assert_eq!(
        q.receive(l, 4, offer([99; 16], T0), T0 + 1_000),
        Err(Refuse::RateLimited)
    );
    // A minute later the contact may ring again
    assert!(
        q.receive(l, 4, offer([98; 16], T0 + 61_000), T0 + 61_000)
            .is_ok()
    );
}

/// Order: a repeat is dropped, a gap waits for the missing step and then plays both; a gap that never fills fails
/// the call after [`GAP_WAIT_MS`] with `hangup{failed}` to the contact.
#[test]
fn order_repeats_and_gaps() {
    let a = link(1);
    let id = [4; 16];
    let mut r = Registry::default();
    r.start(id, a, 4, CallMedia::Audio, SDP, Vec::new(), T0)
        .unwrap();
    let ice = |seq| {
        signal(
            id,
            seq,
            T0,
            CallStep::Ice(CallIce {
                candidates: vec![cand("host")],
                end: false,
            }),
        )
    };
    // Step 2 before step 1: held
    assert!(r.receive(a, 4, ice(2), T0).unwrap().is_empty());
    // Step 1 (ringing) arrives: both play, in order
    let out = r
        .receive(a, 4, signal(id, 1, T0, CallStep::Ringing), T0 + 100)
        .unwrap();
    assert_eq!(out.len(), 2, "{out:?}");
    assert_eq!(out[0], Out::Changed(id));
    assert!(matches!(out[1], Out::Signal(_, CallSignalBody::Ice { .. })));
    // A repeat of step 2 is dropped
    assert!(r.receive(a, 4, ice(2), T0 + 200).unwrap().is_empty());
    // Step 4 without 3: waits, then the call fails
    assert!(r.receive(a, 4, ice(4), T0 + 300).unwrap().is_empty());
    assert!(r.tick(T0 + 300 + GAP_WAIT_MS - 1).is_empty());
    let out = r.tick(T0 + 300 + GAP_WAIT_MS);
    assert!(matches!(
        sent(&out)[0].msg,
        CallStep::Hangup(CallHangup {
            reason: HangupReason::Failed
        })
    ));
    assert_eq!(r.get(&id).unwrap().reason, Some(HangupReason::Failed));
}

/// Steps that overtake their offer on the way (the caller's first candidates over the internet) wait for it and play
/// right after it, in order, so the call has no gap; they are forgotten after [`EARLY_KEEP_MS`] when no offer comes,
/// a contact of another link cannot add to them, and too many unknown calls are refused.
#[test]
fn steps_before_the_offer_wait_for_it() {
    let a = link(1);
    let id = [6; 16];
    let ice = |id, seq| {
        signal(
            id,
            seq,
            T0,
            CallStep::Ice(CallIce {
                candidates: vec![cand("host")],
                end: false,
            }),
        )
    };
    let mut r = Registry::default();
    // Steps 3 and 2 come first: nothing to play yet
    assert!(r.receive(a, 3, ice(id, 3), T0).unwrap().is_empty());
    assert!(r.receive(a, 3, ice(id, 2), T0 + 10).unwrap().is_empty());
    // Another link's step for the same id is not added to them
    assert!(
        r.receive(link(2), 3, ice(id, 4), T0 + 15)
            .unwrap()
            .is_empty()
    );
    // The offer: it rings, then both candidate steps play, and the call waits for step 4 with no gap
    let out = r.receive(a, 3, offer(id, T0), T0 + 20).unwrap();
    let signals = out
        .iter()
        .filter(|o| matches!(o, Out::Signal(_, CallSignalBody::Ice { .. })))
        .count();
    assert_eq!(signals, 2, "{out:?}");
    let changed = out.iter().position(|o| *o == Out::Changed(id)).unwrap();
    let first_ice = out
        .iter()
        .position(|o| matches!(o, Out::Signal(..)))
        .unwrap();
    assert!(
        changed < first_ice,
        "the app learns of the call before its candidates: {out:?}"
    );
    assert!(
        r.tick(T0 + 20 + GAP_WAIT_MS + 1).is_empty(),
        "no gap: the call keeps ringing"
    );
    assert_eq!(r.get(&id).unwrap().phase, CallPhase::Incoming);
    assert_eq!(r.receive(a, 3, ice(id, 4), T0 + 30).unwrap().len(), 1);

    // No offer ever: the held steps are forgotten
    let lost = [7; 16];
    assert!(r.receive(a, 3, ice(lost, 2), T0).unwrap().is_empty());
    assert!(r.early.contains_key(&lost));
    let _ = r.tick(T0 + EARLY_KEEP_MS - 1);
    assert!(r.early.contains_key(&lost));
    let _ = r.tick(T0 + EARLY_KEEP_MS);
    assert!(
        !r.early.contains_key(&lost),
        "forgotten after EARLY_KEEP_MS"
    );

    // Too many unknown calls with held steps: refused
    let mut f = Registry::default();
    for i in 0..MAX_EARLY_CALLS {
        let n = u8::try_from(i).unwrap();
        assert!(f.receive(a, 3, ice([100 + n; 16], 2), T0).is_ok());
    }
    assert_eq!(
        f.receive(a, 3, ice([200; 16], 2), T0).unwrap_err(),
        Refuse::RateLimited
    );
    // Below level 2 nothing is held
    let mut g = Registry::default();
    assert!(g.receive(a, 1, ice(id, 2), T0).unwrap().is_empty());
    assert!(g.early.is_empty());
}

/// Ringing ends: the caller sends `no_answer` after [`RING_MS`]; the callee stops ringing a little later on its own;
/// an offer that arrives after its ring time is a missed call that never rings.
#[test]
fn ring_timeouts_and_missed_calls() {
    let a = link(1);
    let mut caller = Registry::default();
    caller
        .start([1; 16], a, 4, CallMedia::Audio, SDP, Vec::new(), T0)
        .unwrap();
    assert!(caller.tick(T0 + RING_MS - 1).is_empty());
    let out = caller.tick(T0 + RING_MS);
    assert!(matches!(
        sent(&out)[0].msg,
        CallStep::Hangup(CallHangup {
            reason: HangupReason::NoAnswer
        })
    ));

    let mut callee = Registry::default();
    callee.receive(a, 4, offer([2; 16], T0), T0).unwrap();
    assert!(callee.tick(T0 + RING_MS).is_empty());
    let out = callee.tick(T0 + RING_MS + RING_GRACE_MS);
    assert_eq!(out, vec![Out::Changed([2; 16])], "ends here without a word");
    assert_eq!(
        callee.get(&[2; 16]).unwrap().reason,
        Some(HangupReason::NoAnswer)
    );

    let mut late = Registry::default();
    let out = late
        .receive(a, 4, offer([3; 16], T0), T0 + RING_MS + 1)
        .unwrap();
    assert!(sent(&out).is_empty(), "no ringing for a missed call");
    let c = late.get(&[3; 16]).unwrap();
    assert_eq!(
        (c.phase, c.reason),
        (CallPhase::Ended, Some(HangupReason::NoAnswer))
    );
    // Ended calls are forgotten after a while
    late.tick(T0 + RING_MS + 1 + ENDED_KEEP_MS);
    assert!(late.get(&[3; 16]).is_none());
}

/// What a contact cannot do: an answer to its own call, an offer inside a call, a renegotiation before the answer,
/// an SDP without a fingerprint; the app cannot send one either.
#[test]
fn malformed_steps_are_refused() {
    let a = link(1);
    let mut r = Registry::default();
    r.receive(a, 4, offer([1; 16], T0), T0).unwrap();
    let answer = signal(
        [1; 16],
        2,
        T0,
        CallStep::Answer(CallAnswer {
            sdp: SDP.into(),
            relays: Vec::new(),
        }),
    );
    assert_eq!(r.receive(a, 4, answer, T0), Err(Refuse::Malformed));

    let mut o = Registry::default();
    o.start([2; 16], a, 4, CallMedia::Audio, SDP, Vec::new(), T0)
        .unwrap();
    let re = signal(
        [2; 16],
        1,
        T0,
        CallStep::Renegotiate(CallRenegotiate {
            kind: SdpKind::Offer,
            sdp: SDP.into(),
        }),
    );
    assert_eq!(o.receive(a, 4, re, T0), Err(Refuse::Malformed));

    let mut bad = offer([3; 16], T0);
    if let CallStep::Offer(ref mut x) = bad.msg {
        x.sdp = SDP.replace("a=fingerprint:sha-256 AB:CD:EF\r\n", "");
    }
    assert_eq!(
        Registry::default().receive(a, 4, bad, T0),
        Err(Refuse::Malformed)
    );
    let mut second = offer([4; 16], T0);
    second.seq = 2;
    assert_eq!(
        Registry::default().receive(a, 4, second, T0),
        Err(Refuse::Malformed)
    );

    let no_fp = SDP.replace("a=fingerprint:sha-256 AB:CD:EF\r\n", "");
    let e = Registry::default()
        .start([5; 16], a, 4, CallMedia::Audio, &no_fp, Vec::new(), T0)
        .unwrap_err();
    assert_eq!(e.code, code::BAD_REQUEST);
}

/// A revoked link ends its call here without a step to the contact.
#[test]
fn a_revoked_link_ends_its_call() {
    let a = link(1);
    let mut r = Registry::default();
    r.receive(a, 4, offer([1; 16], T0), T0).unwrap();
    assert_eq!(r.link_gone(&a, T0 + 1), vec![Out::Changed([1; 16])]);
    assert_eq!(r.live().count(), 0);
}
