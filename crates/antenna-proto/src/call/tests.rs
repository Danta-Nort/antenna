// SPDX-License-Identifier: Apache-2.0
//! Tests of the call formats (PROTOCOL §26).

use super::*;
use crate::{from_cbor, to_cbor};

const SDP: &str = "v=0\r\no=- 4611731400430051336 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n\
    a=group:BUNDLE 0 1\r\n\
    m=audio 9 UDP/TLS/RTP/SAVPF 111\r\nc=IN IP4 0.0.0.0\r\na=mid:0\r\n\
    a=fingerprint:sha-256 0F:74:31:25:CB:A2:13:EC:28:6F:6D:2C:61:FF:5D:C2:BC:B9:DB:3D:98:14:8D:1A:BB:EA:33:0C:A4:60:A8:8E\r\n\
    a=setup:actpass\r\n\
    a=candidate:1 1 udp 2130706431 198.51.100.4 50000 typ host\r\n\
    a=candidate:2 1 udp 1694498815 203.0.113.9 51000 typ srflx raddr 198.51.100.4 rport 50000\r\n\
    a=candidate:3 1 udp 16777215 192.0.2.7 52000 typ relay raddr 203.0.113.9 rport 51000\r\n\
    a=end-of-candidates\r\n\
    m=video 9 UDP/TLS/RTP/SAVPF 96\r\nc=IN IP4 0.0.0.0\r\na=mid:1\r\n";

fn ticket() -> RelayTicket {
    RelayTicket {
        urls: vec![
            "turn:relay.example.com:3478?transport=udp".into(),
            "turns:relay.example.com:443?transport=tcp".into(),
        ],
        username: "1790043200:5f2c9a1e".into(),
        credential: "cRvqnd7S1Qe3Hk4mSjmK1M8Y0Xo=".into(),
        expires: 1_790_043_200,
    }
}

fn signal(msg: CallStep) -> CallMessage {
    CallMessage::Signal(CallSignal {
        v: 0,
        call: [7; 16],
        seq: 1,
        ts: 1_790_000_000_000,
        msg,
    })
}

fn get<'a>(v: &'a ciborium::Value, k: &str) -> Option<&'a ciborium::Value> {
    v.as_map()?
        .iter()
        .find(|(kk, _)| kk.as_text() == Some(k))
        .map(|(_, v)| v)
}

#[test]
fn an_offer_round_trips_in_the_wire_shape_of_section_26() {
    let m = signal(CallStep::Offer(CallOffer {
        media: CallMedia::Video,
        sdp: SDP.into(),
        relays: vec![ticket()],
    }));
    assert!(m.valid());
    let bytes = to_cbor(&m).unwrap();
    assert_eq!(from_cbor::<CallMessage>(&bytes).unwrap(), m);
    // {"signal": {"v": 0, "call": bstr(16), "seq": 1, "ts": …, "msg": {"offer": {"media": "video", "sdp", "relays"}}}}
    let v: ciborium::Value = from_cbor(&bytes).unwrap();
    let s = get(&v, "signal").unwrap();
    assert_eq!(get(s, "call").unwrap().as_bytes().unwrap().len(), 16);
    let offer = get(get(s, "msg").unwrap(), "offer").unwrap();
    assert_eq!(get(offer, "media").unwrap().as_text(), Some("video"));
    let t = &get(offer, "relays").unwrap().as_array().unwrap()[0];
    assert_eq!(
        get(t, "expires").unwrap().as_integer().unwrap(),
        1_790_043_200.into()
    );
}

#[test]
fn the_link_request_is_call_with_a_routing_blob() {
    use crate::link::LinkRequest;
    let blob = crate::RoutingBlob {
        v: crate::ProtocolVersion::V1,
        link: crate::LinkId([5; 32]),
        ct: vec![0; 256],
    };
    let r = LinkRequest::Call { blob };
    let bytes = to_cbor(&r).unwrap();
    assert_eq!(from_cbor::<LinkRequest>(&bytes).unwrap(), r);
    let v: ciborium::Value = from_cbor(&bytes).unwrap();
    assert!(get(get(&v, "call").unwrap(), "blob").is_some());
}

#[test]
fn unit_and_small_steps_have_their_wire_names() {
    let v: ciborium::Value = from_cbor(&to_cbor(&signal(CallStep::Ringing)).unwrap()).unwrap();
    assert_eq!(
        get(get(&v, "signal").unwrap(), "msg").unwrap().as_text(),
        Some("ringing")
    );
    let h = signal(CallStep::Hangup(CallHangup {
        reason: HangupReason::NoAnswer,
    }));
    let v: ciborium::Value = from_cbor(&to_cbor(&h).unwrap()).unwrap();
    let hang = get(get(get(&v, "signal").unwrap(), "msg").unwrap(), "hangup").unwrap();
    assert_eq!(get(hang, "reason").unwrap().as_text(), Some("no_answer"));
    let r = CallMessage::RelayRevoke {
        id: "family".into(),
    };
    assert!(r.valid());
    assert_eq!(from_cbor::<CallMessage>(&to_cbor(&r).unwrap()).unwrap(), r);
}

#[test]
fn unknown_fields_and_steps_are_refused() {
    let m = signal(CallStep::Ringing);
    let mut v: ciborium::Value = from_cbor(&to_cbor(&m).unwrap()).unwrap();
    if let ciborium::Value::Map(top) = &mut v
        && let ciborium::Value::Map(s) = &mut top[0].1
    {
        s.push((
            ciborium::Value::Text("extra".into()),
            ciborium::Value::Bool(true),
        ));
    }
    assert!(from_cbor::<CallMessage>(&to_cbor(&v).unwrap()).is_err());
    let unknown = ciborium::Value::Map(vec![(
        ciborium::Value::Text("signal".into()),
        ciborium::Value::Map(vec![
            (
                ciborium::Value::Text("v".into()),
                ciborium::Value::Integer(0.into()),
            ),
            (
                ciborium::Value::Text("call".into()),
                ciborium::Value::Bytes(vec![1; 16]),
            ),
            (
                ciborium::Value::Text("seq".into()),
                ciborium::Value::Integer(1.into()),
            ),
            (
                ciborium::Value::Text("ts".into()),
                ciborium::Value::Integer(1.into()),
            ),
            (
                ciborium::Value::Text("msg".into()),
                ciborium::Value::Text("transfer".into()),
            ),
        ]),
    )]);
    assert!(from_cbor::<CallMessage>(&to_cbor(&unknown).unwrap()).is_err());
}

#[test]
fn a_wrong_version_or_a_zero_seq_is_not_valid() {
    let mut m = CallSignal {
        v: 1,
        call: [1; 16],
        seq: 1,
        ts: 0,
        msg: CallStep::Ringing,
    };
    assert!(!m.valid());
    m.v = 0;
    m.seq = 0;
    assert!(!m.valid());
    m.seq = 1;
    assert!(m.valid());
}

#[test]
fn an_sdp_without_dtls_or_with_a_weak_fingerprint_is_refused() {
    assert!(valid_sdp(SDP));
    // No fingerprint: nothing would bind the media to the contact.
    let no_fp: String = SDP
        .lines()
        .filter(|l| !l.starts_with("a=fingerprint"))
        .map(|l| format!("{l}\n"))
        .collect();
    assert!(!valid_sdp(&no_fp));
    assert!(!valid_sdp(&SDP.replace("sha-256", "sha-1")));
    // Plain RTP (no SRTP) or plain SRTP keyed in the SDP (SDES) instead of DTLS.
    assert!(!valid_sdp(
        &SDP.replace("UDP/TLS/RTP/SAVPF 111", "RTP/AVP 111")
    ));
    assert!(!valid_sdp(
        &SDP.replace("UDP/TLS/RTP/SAVPF 96", "RTP/SAVP 96")
    ));
    assert!(!valid_sdp(""));
    assert!(!valid_sdp(&SDP.replacen("v=0", "x=0", 1)));
    let huge = format!("{SDP}{}", "a=x\r\n".repeat(MAX_SDP / 5));
    assert!(!valid_sdp(&huge));
}

#[test]
fn candidates_parse_by_type_and_garbage_does_not() {
    assert_eq!(
        candidate_type("candidate:1 1 udp 2130706431 198.51.100.4 50000 typ host"),
        Some("host")
    );
    assert_eq!(
        candidate_type(
            "a=candidate:3 1 udp 16777215 192.0.2.7 52000 typ relay raddr 203.0.113.9 rport 51000"
        ),
        Some("relay")
    );
    assert_eq!(
        candidate_type("candidate:4 1 tcp 1518280447 198.51.100.4 9 typ host tcptype active"),
        Some("host")
    );
    assert_eq!(
        candidate_type("candidate:1 1 udp 1 198.51.100.4 50000 typ bogus"),
        None
    );
    assert_eq!(
        candidate_type("candidate:1 1 udp x 198.51.100.4 50000 typ host"),
        None
    );
    assert_eq!(
        candidate_type("candidate:1 1 udp 1 198.51.100.4 70000 typ host"),
        None
    );
    assert_eq!(candidate_type("not a candidate"), None);
    let ok = CallCandidate {
        candidate: "candidate:1 1 udp 1 198.51.100.4 50000 typ relay".into(),
        mid: "0".into(),
        index: Some(0),
    };
    assert!(ok.valid());
    assert_eq!(ok.kind(), Some("relay"));
    assert!(
        !CallCandidate {
            mid: String::new(),
            ..ok.clone()
        }
        .valid()
    );
    assert!(
        !CallCandidate {
            mid: "a b".into(),
            ..ok.clone()
        }
        .valid()
    );
    let many = CallIce {
        candidates: vec![ok; MAX_CANDIDATES + 1],
        end: false,
    };
    assert!(!many.valid());
}

#[test]
fn relay_only_keeps_relay_candidates_and_drops_the_device_addresses() {
    let out = relay_only_sdp(SDP);
    assert!(out.contains("typ relay"));
    assert!(!out.contains("typ host"));
    assert!(!out.contains("typ srflx"));
    assert!(!out.contains("198.51.100.4 50000"));
    assert!(out.contains("a=end-of-candidates\r\n"));
    assert!(out.contains("a=fingerprint:sha-256"));
    assert!(valid_sdp(&out));
    // Negative control: the unfiltered SDP does carry the host address.
    assert!(SDP.contains("198.51.100.4 50000 typ host"));
}

#[test]
fn turn_urls_are_checked() {
    for ok in [
        "turn:relay.example.com:3478?transport=udp",
        "turns:relay.example.com:443?transport=tcp",
        "turns:relay.example.com",
        "turn:192.0.2.7:3478",
        "turn:[2001:db8::7]:3478?transport=udp",
    ] {
        assert!(valid_turn_url(ok), "{ok}");
    }
    for bad in [
        "stun:relay.example.com",
        "turns:relay.example.com:443?transport=udp",
        "turn:relay.example.com:0",
        "turn:relay.example.com:99999",
        "turn:relay example.com",
        "turn:",
        "turn:relay.example.com?transport=sctp",
        "https://relay.example.com",
    ] {
        assert!(!valid_turn_url(bad), "{bad}");
    }
    assert!(!valid_turn_url(&format!(
        "turn:{}.com",
        "a".repeat(MAX_URL)
    )));
}

#[test]
fn a_ticket_must_carry_the_expiry_it_names_and_never_prints_its_credential() {
    let t = ticket();
    assert!(t.valid());
    assert!(
        !RelayTicket {
            expires: 1,
            ..t.clone()
        }
        .valid()
    );
    assert!(
        !RelayTicket {
            username: "nolabel".into(),
            ..t.clone()
        }
        .valid()
    );
    assert!(
        !RelayTicket {
            urls: vec!["stun:x.example".into()],
            ..t.clone()
        }
        .valid()
    );
    assert!(!format!("{t:?}").contains(&t.credential));
    let too_many = CallOffer {
        media: CallMedia::Audio,
        sdp: SDP.into(),
        relays: vec![t; MAX_TICKETS + 1],
    };
    assert!(!CallStep::Offer(too_many).valid());
}

#[test]
fn a_grant_has_a_hex_secret_that_never_prints() {
    let g = RelayGrant {
        id: "family".into(),
        rev: 2,
        urls: ticket().urls,
        secret: "9f".repeat(32),
        scope: GrantScope::Any,
        until: None,
    };
    assert!(CallMessage::RelayGrant(g.clone()).valid());
    assert!(!format!("{g:?}").contains(&g.secret));
    let back: CallMessage =
        from_cbor(&to_cbor(&CallMessage::RelayGrant(g.clone())).unwrap()).unwrap();
    assert_eq!(back, CallMessage::RelayGrant(g.clone()));
    assert!(
        !RelayGrant {
            secret: "9F".repeat(32),
            ..g.clone()
        }
        .valid()
    );
    assert!(
        !RelayGrant {
            secret: "ab".repeat(8),
            ..g.clone()
        }
        .valid()
    );
    assert!(
        !RelayGrant {
            urls: vec![],
            ..g.clone()
        }
        .valid()
    );
    assert!(
        !RelayGrant {
            id: "Family".into(),
            ..g.clone()
        }
        .valid()
    );
    assert!(
        !RelayGrant {
            id: "x".repeat(MAX_GRANT_ID + 1),
            ..g
        }
        .valid()
    );
}

#[test]
fn a_call_record_has_a_duration_only_when_answered() {
    let r = CallLogBody {
        call: [3; 16],
        media: CallMedia::Audio,
        outcome: CallOutcome::Answered,
        secs: 754,
    };
    assert!(r.valid());
    let v: ciborium::Value = from_cbor(&to_cbor(&r).unwrap()).unwrap();
    assert_eq!(get(&v, "outcome").unwrap().as_text(), Some("answered"));
    assert_eq!(from_cbor::<CallLogBody>(&to_cbor(&r).unwrap()).unwrap(), r);
    let missed = CallLogBody {
        outcome: CallOutcome::Missed,
        secs: 0,
        ..r
    };
    assert!(missed.valid());
    // No "secs" on the wire for a missed call.
    let v: ciborium::Value = from_cbor(&to_cbor(&missed).unwrap()).unwrap();
    assert!(get(&v, "secs").is_none());
    assert!(!CallLogBody { secs: 5, ..missed }.valid());
    assert!(
        !CallLogBody {
            secs: CallLogBody::MAX_SECS + 1,
            ..r
        }
        .valid()
    );
}
