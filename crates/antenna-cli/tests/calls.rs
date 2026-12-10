// SPDX-License-Identifier: AGPL-3.0-only
//! Calls between two real daemons (PROTOCOL §26, CONTROL §35, D-157): the signalling of a whole call over the link,
//! the rules of the levels (relay only and no ringing presence at 1–2, no ringing at all from 1), and relays shared
//! between contacts. The media itself is the app's (WebRTC); here the SDP and candidates are fixed strings, checked
//! by the daemons as they would check the app's.
#![cfg(unix)]

mod common;

use std::{
    io::{BufRead, BufReader, Write},
    os::unix::net::UnixStream,
    time::{Duration, Instant},
};

use common::*;
use serde_json::{Value, json};

const T: Duration = Duration::from_secs(20);
const SECRET: &str = "5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e";
const SDP: &str = "v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n\
m=audio 9 UDP/TLS/RTP/SAVPF 111\r\nc=IN IP4 0.0.0.0\r\na=mid:0\r\n\
a=fingerprint:sha-256 AB:CD:EF:01\r\n\
a=candidate:1 1 udp 2122260223 192.0.2.10 50000 typ host\r\n\
a=candidate:3 1 udp 41885439 198.51.100.4 49200 typ relay raddr 192.0.2.10 rport 50000\r\n";

fn nodes(root: &std::path::Path, net: Net, names: &[&str]) -> Vec<Node> {
    names
        .iter()
        .map(|n| {
            let mut x = Node::new(root, n, net.clone());
            x.start();
            x.init();
            x
        })
        .collect()
}

/// One owner request (x-control/7) on a fresh connection with a held session: the final line.
fn owner(n: &Node, req: Value) -> Value {
    let held = n.held_session();
    let mut s = UnixStream::connect(n.dir.join("antennad.sock")).unwrap();
    let hello = json!({"hello": {"proto": "x-control/7", "role": "owner", "session": held.token}});
    writeln!(s, "{hello}").unwrap();
    writeln!(s, "{}", json!({ "req": req })).unwrap();
    for l in BufReader::new(s.try_clone().unwrap()).lines() {
        let v: Value = serde_json::from_str(&l.unwrap()).unwrap();
        if v.get("ok").is_some() || v.get("err").is_some() {
            drop(held);
            return v;
        }
    }
    panic!("no reply");
}

fn ok(n: &Node, req: Value) -> Value {
    let r = owner(n, req.clone());
    assert!(r.get("ok").is_some(), "{req} → {r}");
    r["ok"].clone()
}

/// The call starts once the contact's node announced `call/0` (the features exchange of a fresh connection).
fn start_call(a: &Node, contact: &str, media: &str) -> Value {
    let t = Instant::now();
    loop {
        let r = owner(
            a,
            json!({"cmd": "call_start", "contact": contact, "media": media, "sdp": SDP}),
        );
        if r.get("ok").is_some() || r["err"]["code"] != "unknown_command" || t.elapsed() > T {
            return r;
        }
        a.send(contact, "hello");
        std::thread::sleep(Duration::from_millis(300));
    }
}

/// An owner subscription (x-control/7), read with a timeout.
struct Sub {
    lines: BufReader<UnixStream>,
}

impl Sub {
    fn open(n: &Node) -> Self {
        let held = n.held_session();
        let mut s = UnixStream::connect(n.dir.join("antennad.sock")).unwrap();
        s.set_read_timeout(Some(Duration::from_millis(300)))
            .unwrap();
        let hello =
            json!({"hello": {"proto": "x-control/7", "role": "owner", "session": held.token}});
        writeln!(s, "{hello}").unwrap();
        writeln!(s, "{}", json!({"req": {"cmd": "subscribe"}})).unwrap();
        std::mem::forget(held);
        Sub {
            lines: BufReader::new(s),
        }
    }

    /// The first event of `kind` that `f` accepts within `within`.
    fn wait(&mut self, kind: &str, within: Duration, f: impl Fn(&Value) -> bool) -> Option<Value> {
        let t = Instant::now();
        while t.elapsed() < within {
            let mut l = String::new();
            if let Ok(n) = self.lines.read_line(&mut l)
                && n > 0
                && let Ok(v) = serde_json::from_str::<Value>(&l)
                && v["event"]["kind"] == kind
                && f(&v["event"])
            {
                return Some(v["event"].clone());
            }
        }
        None
    }
}

/// Alice rings Bob (both at 4): Bob's daemon rings with the offer and tells Alice it rings; Bob gets Alice's relay
/// ticket for his ICE servers; the answer, the candidates and the hangup travel over the link and come out as
/// events; the relay's secret appears in neither daemon's replies nor in its log.
#[test]
fn a_call_rings_is_answered_carries_its_candidates_and_ends() {
    let root = tempfile::tempdir().unwrap();
    let ns = nodes(root.path(), Net::Local, &["alice", "bob"]);
    let (a, b) = (&ns[0], &ns[1]);
    pair(a, b, 4);
    let urls = json!([
        "turns:relay.example.net:443?transport=tcp",
        "turn:relay.example.net:3478?transport=udp"
    ]);
    let g = ok(
        a,
        json!({"cmd": "relay_grant_add", "id": "home", "urls": urls, "secret": SECRET}),
    );
    assert!(!g.to_string().contains(SECRET), "{g}");
    let s = ok(a, json!({"cmd": "call_servers", "contact": "bob"}));
    // Relay only at every level (D-189)
    assert_eq!(s["policy"], "relay");
    let srv = s["servers"].as_array().unwrap();
    assert_eq!(srv.len(), 1, "{s}");
    assert_eq!(srv[0]["urls"], urls);
    assert!(!s.to_string().contains(SECRET));

    let mut sa = Sub::open(a);
    let mut sb = Sub::open(b);
    let r = start_call(a, "bob", "video");
    assert!(r.get("ok").is_some(), "{r}");
    let call = r["ok"]["call"].as_str().unwrap().to_string();
    assert_eq!(r["ok"]["phase"], "calling");
    assert_eq!(r["ok"]["direction"], "outgoing");

    let inc = sb
        .wait("call", T, |e| {
            e["call"] == call.as_str() && e["phase"] == "incoming"
        })
        .expect("Bob's device rings");
    assert_eq!(inc["contact"], "alice");
    assert_eq!(inc["media"], "video");
    // Relay only at every level, also at 4 (D-189): no host candidate leaves; the relay one does
    assert_eq!(inc["relay_only"], true);
    let offer = inc["offer_sdp"].as_str().unwrap();
    assert!(
        !offer.contains("typ host") && offer.contains("typ relay"),
        "level 4: relay only: {offer}"
    );
    sa.wait("call", T, |e| {
        e["call"] == call.as_str() && e["phase"] == "ringing"
    })
    .expect("Alice hears it ring");
    // Bob's ICE servers: Alice's ticket from the offer (Bob has no relay of his own)
    let bs = ok(
        b,
        json!({"cmd": "call_servers", "contact": "alice", "call": call}),
    );
    assert_eq!(bs["servers"].as_array().unwrap().len(), 1, "{bs}");
    assert_eq!(bs["servers"][0]["urls"], urls);
    let listed = ok(b, json!({"cmd": "calls"}));
    assert_eq!(listed["calls"][0]["call"], call.as_str());

    let ans = ok(b, json!({"cmd": "call_answer", "call": call, "sdp": SDP}));
    assert_eq!(ans["phase"], "answered");
    let sig = sa
        .wait("call_signal", T, |e| e["call"] == call.as_str())
        .expect("the answer reaches Alice");
    assert!(
        sig["signal"]["answer"]["sdp"]
            .as_str()
            .unwrap()
            .starts_with("v=0")
    );
    sa.wait("call", T, |e| {
        e["call"] == call.as_str() && e["phase"] == "answered"
    })
    .unwrap();

    let cand = json!([{"candidate": "candidate:3 1 udp 41885439 198.51.100.4 49200 typ relay raddr 192.0.2.10 rport 50000", "mid": "0", "index": 0}]);
    ok(
        a,
        json!({"cmd": "call_ice", "call": call, "candidates": cand, "end": true}),
    );
    let ice = sb
        .wait("call_signal", T, |e| {
            e["call"] == call.as_str() && e["signal"]["ice"].is_object()
        })
        .expect("Alice's candidates reach Bob");
    assert_eq!(ice["signal"]["ice"]["candidates"], cand);
    assert_eq!(ice["signal"]["ice"]["end"], true);

    let bye = ok(
        b,
        json!({"cmd": "call_hangup", "call": call, "reason": "ended"}),
    );
    assert_eq!(bye["phase"], "ended");
    let end = sa
        .wait("call", T, |e| {
            e["call"] == call.as_str() && e["phase"] == "ended"
        })
        .expect("Alice learns it ended");
    assert_eq!(end["reason"], "ended");
    assert_eq!(ok(a, json!({"cmd": "calls"}))["calls"], json!([]));
    // An SDP without a fingerprint is refused before anything leaves
    let bad = owner(
        a,
        json!({"cmd": "call_start", "contact": "bob", "media": "audio",
                              "sdp": SDP.replace("a=fingerprint:sha-256 AB:CD:EF:01\r\n", "")}),
    );
    assert_eq!(bad["err"]["code"], "bad_request", "{bad}");
    for n in [a, b] {
        assert!(
            !n.log().contains(SECRET),
            "the relay's secret is not logged"
        );
    }
}

/// Levels (SPEC §4): at 2 the offer leaves with relay candidates only, no ringing presence comes back, no ticket
/// goes either way and the app is told to use relays only; a contact at 1 cannot make the device ring at all, and a
/// relay is shared only with a contact at 3 or above.
#[test]
fn low_levels_keep_addresses_presence_and_relays_to_themselves() {
    let root = tempfile::tempdir().unwrap();
    // Levels 1–2 are relay only (SPEC §4): a local relay carries the link
    let relay = LocalRelay::start();
    let ns = nodes(
        root.path(),
        Net::LocalRelay(relay.url.clone()),
        &["alice", "bob"],
    );
    let (a, b) = (&ns[0], &ns[1]);
    pair(a, b, 2);
    ok(
        a,
        json!({"cmd": "relay_grant_add", "id": "home",
                 "urls": ["turns:relay.example.net:443?transport=tcp"], "secret": SECRET}),
    );
    let s = ok(a, json!({"cmd": "call_servers", "contact": "bob"}));
    assert_eq!(s["policy"], "relay");
    let shared = owner(
        a,
        json!({"cmd": "relay_grant_share", "id": "home", "contact": "bob", "scope": "link"}),
    );
    assert_eq!(shared["err"]["code"], "forbidden", "{shared}");

    let mut sa = Sub::open(a);
    let mut sb = Sub::open(b);
    let r = start_call(a, "bob", "audio");
    let call = r["ok"]["call"]
        .as_str()
        .unwrap_or_else(|| panic!("{r}"))
        .to_string();
    let inc = sb
        .wait("call", T, |e| {
            e["call"] == call.as_str() && e["phase"] == "incoming"
        })
        .expect("level 2 rings");
    let offer = inc["offer_sdp"].as_str().unwrap();
    assert!(!offer.contains("typ host"), "{offer}");
    assert!(offer.contains("typ relay"));
    assert_eq!(inc["relay_only"], true);
    // No ticket came with the offer, and Bob's daemon would not hand one out
    let bs = ok(
        b,
        json!({"cmd": "call_servers", "contact": "alice", "call": call}),
    );
    assert_eq!(bs["servers"], json!([]));
    assert!(
        sa.wait("call", Duration::from_secs(3), |e| e["phase"] == "ringing")
            .is_none(),
        "no ringing presence from a contact at level 2"
    );
    // Host candidates trickled at level 2 never leave
    let host = json!([{"candidate": "candidate:1 1 udp 2122260223 192.0.2.10 50000 typ host", "mid": "0"}]);
    ok(
        a,
        json!({"cmd": "call_ice", "call": call, "candidates": host}),
    );
    let relay = json!([{"candidate": "candidate:3 1 udp 41885439 198.51.100.4 49200 typ relay", "mid": "0"}]);
    ok(
        a,
        json!({"cmd": "call_ice", "call": call, "candidates": relay}),
    );
    let ice = sb
        .wait("call_signal", T, |e| e["call"] == call.as_str())
        .expect("relay candidates go");
    assert_eq!(ice["signal"]["ice"]["candidates"], relay);
    ok(
        a,
        json!({"cmd": "call_hangup", "call": call, "reason": "canceled"}),
    );
    sb.wait("call", T, |e| {
        e["call"] == call.as_str() && e["phase"] == "ended"
    })
    .expect("Bob stops ringing");

    // Bob keeps Alice at 1: her call is refused by his daemon, nothing rings
    b.owner_json(&["trust", "alice", "1"]);
    let r = start_call(a, "bob", "audio");
    assert_eq!(r["err"]["code"], "forbidden", "{r}");
    assert!(sb.wait("call", Duration::from_secs(2), |_| true).is_none());
}

/// A shared relay (PROTOCOL §26.5): Alice shares her relay with Bob (level 4); his node gets the grant over the link,
/// mints its own tickets from it for his calls, and lists it without the secret; unshared, it is gone.
#[test]
fn a_shared_relay_mints_tickets_on_the_contacts_node_until_unshared() {
    let root = tempfile::tempdir().unwrap();
    let ns = nodes(root.path(), Net::Local, &["alice", "bob"]);
    let (a, b) = (&ns[0], &ns[1]);
    pair(a, b, 4);
    a.send("bob", "hello");
    ok(
        a,
        json!({"cmd": "relay_grant_add", "id": "family",
                 "urls": ["turns:relay.example.net:443?transport=tcp"], "secret": SECRET}),
    );
    let t = Instant::now();
    loop {
        let r = ok(
            a,
            json!({"cmd": "relay_grant_share", "id": "family", "contact": "bob", "scope": "any"}),
        );
        if r["own"][0]["shared"][0]["delivered"] == true {
            break;
        }
        assert!(t.elapsed() < T, "the grant reaches Bob's node: {r}");
        std::thread::sleep(Duration::from_millis(500));
    }
    let got = ok(b, json!({"cmd": "relay_grants"}));
    assert_eq!(got["received"][0]["id"], "family");
    assert_eq!(got["received"][0]["from"], "alice");
    assert!(!got.to_string().contains(SECRET), "{got}");
    let s = ok(b, json!({"cmd": "call_servers", "contact": "alice"}));
    let srv = &s["servers"][0];
    assert_eq!(srv["urls"][0], "turns:relay.example.net:443?transport=tcp");
    let user = srv["username"].as_str().unwrap();
    assert!(
        user.split_once(':')
            .is_some_and(|(exp, label)| exp.parse::<u64>().is_ok() && label.len() == 16)
    );

    ok(
        a,
        json!({"cmd": "relay_grant_unshare", "id": "family", "contact": "bob"}),
    );
    let t = Instant::now();
    while ok(b, json!({"cmd": "relay_grants"}))["received"] != json!([]) {
        assert!(t.elapsed() < T, "Bob's node forgets the relay");
        std::thread::sleep(Duration::from_millis(300));
    }
    assert_eq!(
        ok(b, json!({"cmd": "call_servers", "contact": "alice"}))["servers"],
        json!([])
    );
    for n in [a, b] {
        assert!(!n.log().contains(SECRET));
    }
}
