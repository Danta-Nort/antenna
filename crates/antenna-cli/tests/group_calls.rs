// SPDX-License-Identifier: AGPL-3.0-only
//! A group's call keys over live links (D-202, CONTROL §40; experimental): three real daemons on loopback. Every member
//! of an epoch shows the same key fingerprint and the same KIDs; when Alice removes Carol, Alice and Bob get the
//! `group` event `epoch` and a new fingerprint, and Carol's node cannot produce the new epoch's keys at all. The key
//! itself never leaves the daemon: the reply carries only the fingerprint. Real `antennad` and `antenna`.

// Live daemons over the control socket: on Windows the daemon does not start before W1 (D-134).
#![cfg(unix)]

mod common;

use std::time::{Duration, Instant};

use common::*;
use serde_json::Value;

const T: Duration = Duration::from_secs(60);

fn wait_until(what: &str, mut f: impl FnMut() -> bool) {
    let t = Instant::now();
    while !f() {
        assert!(t.elapsed() < T, "timeout waiting for {what}");
        std::thread::sleep(Duration::from_millis(200));
    }
}

fn group(n: &Node, gid: &str) -> Option<Value> {
    n.json(&["group", "list"])["groups"]
        .as_array()
        .unwrap()
        .iter()
        .find(|g| g["group_id"] == gid)
        .cloned()
}

fn members(n: &Node, gid: &str) -> usize {
    group(n, gid).map_or(0, |g| g["members"].as_array().unwrap().len())
}

fn status(n: &Node, gid: &str) -> String {
    group(n, gid)
        .map(|g| g["status"].as_str().unwrap().to_string())
        .unwrap_or_default()
}

fn family(alice: &Node, bob: &Node, carol: &Node) -> String {
    let g = alice.json(&["group", "create", "Family"]);
    let gid = g["group_id"].as_str().unwrap().to_string();
    for c in ["bob", "carol"] {
        wait_until(&format!("alice invites {c}"), || {
            alice
                .x(&["--json", "group", "invite", &gid, c])
                .status
                .success()
        });
    }
    for n in [bob, carol] {
        wait_until(&format!("{} sees the invitation", n.name), || {
            status(n, &gid) == "invited"
        });
        n.json(&["group", "accept", &gid]);
    }
    for n in [alice, bob, carol] {
        wait_until(&format!("{} sees three members", n.name), || {
            members(n, &gid) == 3
        });
    }
    gid
}

/// `antenna group call-keys`, checked for shape: nothing in it but the public fields, the fingerprint 8 bytes.
fn call_keys(n: &Node, gid: &str) -> Value {
    let k = n.json(&["group", "call-keys", gid]);
    assert_eq!(k["type"], "group_call_keys", "{k}");
    let mut fields: Vec<&str> = k.as_object().unwrap().keys().map(String::as_str).collect();
    fields.sort_unstable();
    assert_eq!(
        fields,
        [
            "epoch",
            "epoch_bits",
            "fingerprint",
            "group_id",
            "index_bits",
            "members",
            "suite",
            "type"
        ],
        "{k}"
    );
    assert_eq!(k["fingerprint"].as_str().unwrap().len(), 16, "{k}");
    assert_eq!(k["suite"], 4);
    assert_eq!(k["epoch_bits"], 4);
    k
}

/// The members as `(member_id, index, kid)`, the part every node must agree on.
fn kids(k: &Value) -> Vec<(String, u64, u64)> {
    k["members"]
        .as_array()
        .unwrap()
        .iter()
        .map(|m| {
            (
                m["member_id"].as_str().unwrap().to_string(),
                m["index"].as_u64().unwrap(),
                m["kid"].as_u64().unwrap(),
            )
        })
        .collect()
}

fn events(n: &Node) -> Proc {
    let mut p = Proc::spawn({
        let mut c = n.cmd();
        c.args(["--json", "events"]);
        c
    });
    p.event("subscribed", T);
    p
}

#[test]
fn members_share_one_call_key_per_epoch_and_a_removed_member_gets_none_of_the_next() {
    let root = tempfile::tempdir().unwrap();
    let ns: Vec<Node> = ["alice", "bob", "carol"]
        .iter()
        .map(|n| {
            let mut x = Node::new(root.path(), n, Net::Local);
            x.start();
            x.init();
            x
        })
        .collect();
    let (alice, bob, carol) = (&ns[0], &ns[1], &ns[2]);
    pair(alice, bob, 3);
    pair(alice, carol, 3);
    let gid = family(alice, bob, carol);

    // One epoch, one key: the same fingerprint and the same KIDs on all three
    let (a, b, c) = (
        call_keys(alice, &gid),
        call_keys(bob, &gid),
        call_keys(carol, &gid),
    );
    for k in [&b, &c] {
        assert_eq!(k["epoch"], a["epoch"], "{k}");
        assert_eq!(k["fingerprint"], a["fingerprint"], "{k}");
        assert_eq!(kids(k), kids(&a));
    }
    let epoch = a["epoch"].as_u64().unwrap();
    assert_eq!(kids(&a).len(), 3);
    for (n, k) in [(alice, &a), (bob, &b), (carol, &c)] {
        let you: Vec<&Value> = k["members"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|m| m["you"] == true)
            .collect();
        assert_eq!(you.len(), 1, "{}: {k}", n.name);
    }
    // Alice's view names her contacts
    assert!(
        a["members"]
            .as_array()
            .unwrap()
            .iter()
            .any(|m| m["contact"] == "bob"),
        "{a}"
    );
    let human = alice.x(&["group", "call-keys", &gid]);
    let human = String::from_utf8_lossy(&human.stdout);
    assert!(
        human.contains(&format!(
            "key fingerprint {}",
            a["fingerprint"].as_str().unwrap()
        )),
        "{human}"
    );
    // A suite the build does not know is the caller's mistake
    let out = alice.x(&["--json", "group", "call-keys", &gid, "--suite", "61440"]);
    assert!(!out.status.success());
    assert_eq!(last_json(&out.stdout)["error"], "bad_request", "{out:?}");

    // Carol is removed: Alice (who commits) and Bob (who applies the commit) are told the new epoch
    let mut a_ev = events(alice);
    let mut b_ev = events(bob);
    let mut c_ev = events(carol);
    alice.json(&["group", "remove", &gid, "carol"]);
    let next = epoch + 1;
    for (who, ev) in [("alice", &mut a_ev), ("bob", &mut b_ev)] {
        let e = ev.wait_for(&format!("{who}'s epoch event"), T, |v| {
            v["kind"] == "group" && v["change"] == "epoch" && v["group_id"] == gid.as_str()
        });
        assert_eq!(e["epoch"], next, "{who}: {e}");
    }
    wait_until("carol is out", || status(carol, &gid) == "left");
    c_ev.wait_for("carol's left event", T, |v| {
        v["kind"] == "group" && v["change"] == "left" && v["group_id"] == gid.as_str()
    });
    // The negative control of the wait above, set from outside (`ANTENNA_TEST_NC_EPOCH=1`): Carol's node, which is
    // out, must never be told an epoch, so waiting for one fails; seen failing once (D-202)
    if std::env::var_os("ANTENNA_TEST_NC_EPOCH").is_some() {
        c_ev.wait_for(
            "an epoch event on the removed node",
            Duration::from_secs(5),
            |v| v["kind"] == "group" && v["change"] == "epoch",
        );
    }
    let (a2, b2) = (call_keys(alice, &gid), call_keys(bob, &gid));
    assert_eq!(a2["epoch"], next);
    assert_eq!(b2["fingerprint"], a2["fingerprint"]);
    assert_ne!(
        a2["fingerprint"], a["fingerprint"],
        "a new epoch, a new key"
    );
    assert_eq!(kids(&a2).len(), 2);
    assert_eq!(kids(&b2), kids(&a2));
    // Carol's node holds no key of the new epoch: it refuses, and her output carries no fingerprint at all
    let out = carol.x(&["--json", "group", "call-keys", &gid]);
    assert!(!out.status.success(), "{out:?}");
    assert_eq!(last_json(&out.stdout)["error"], "read_only", "{out:?}");
    let all = format!(
        "{}{}",
        String::from_utf8_lossy(&out.stdout),
        String::from_utf8_lossy(&out.stderr)
    );
    assert!(!all.contains(a2["fingerprint"].as_str().unwrap()), "{all}");
    assert!(!all.contains(a["fingerprint"].as_str().unwrap()), "{all}");
    // One epoch event per change: a later message marks the end of what each subscription saw
    alice.json(&["group", "send", &gid, "after"]);
    for (who, ev) in [("alice", &mut a_ev), ("bob", &mut b_ev)] {
        ev.wait_for(&format!("{who}'s message event"), T, |v| {
            v["kind"] == "group" && v["change"] == "message" && v["message"]["text"] == "after"
        });
        let n = ev
            .seen
            .iter()
            .filter(|v| v["change"] == "epoch" && v["group_id"] == gid.as_str())
            .count();
        assert_eq!(n, 1, "{who}: {:?}", ev.seen);
    }
    // The removed node learns it is out (`left`) and nothing about the epochs after
    assert!(
        !c_ev
            .seen
            .iter()
            .any(|v| v["change"] == "epoch" && v["epoch"] == next),
        "{:?}",
        c_ev.seen
    );
}

const SFU: &str = "wss://sfu.example.com";
const SFU_KEY: &str = "APIantennatest";
const SFU_SECRET: &str = "0123456789abcdef0123456789abcdef0123";

fn set_sfu(n: &Node, url: &str) {
    let out = n.x_stdin(
        &[
            "--json",
            "group",
            "call-server",
            "--url",
            url,
            "--key",
            SFU_KEY,
            "--secret-file",
            "-",
        ],
        &format!("{SFU_SECRET}\n"),
    );
    assert!(out.status.success(), "{out:?}");
    let v = last_json(&out.stdout);
    assert_eq!(v["type"], "group_call_sfu", "{v}");
    assert_eq!(v["sfu"], true, "{v}");
    // Only whether one is set: never its URL, key or secret
    let text = String::from_utf8_lossy(&out.stdout).to_string();
    for absent in [url, SFU_KEY] {
        assert!(!text.contains(absent), "{text}");
    }
    assert!(
        !String::from_utf8_lossy(&out.stdout).contains(SFU_SECRET),
        "the secret never comes back"
    );
}

/// The claims of a join token (the middle part of the JWT).
fn claims(token: &str) -> Value {
    let body = token.split('.').nth(1).expect("a JWT");
    serde_json::from_slice(
        &data_encoding::BASE64URL_NOPAD
            .decode(body.as_bytes())
            .expect("base64url"),
    )
    .expect("claims")
}

fn participants(n: &Node, gid: &str) -> Vec<String> {
    let v = n.json(&["group", "calls", gid]);
    v["calls"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|c| c["running"] == true)
        .flat_map(|c| c["participants"].as_array().unwrap().clone())
        .map(|p| p["member_id"].as_str().unwrap().to_string())
        .collect()
}

/// Group calls over live links (D-210, PROTOCOL §28.11): Bob starts a call and both other devices ring (Carol, who has
/// no link with Bob, through Alice); Alice and Carol join with tokens for the call's room only; everyone sees the same
/// three participants; when the last one leaves the call is over. A device without a server, or with another server
/// than the call's, is told so before anything goes out; the token and the server's secret never appear in an event.
#[test]
fn a_group_call_rings_fills_and_ends_over_live_links() {
    let root = tempfile::tempdir().unwrap();
    let ns: Vec<Node> = ["alice", "bob", "carol"]
        .iter()
        .map(|n| {
            let mut x = Node::new(root.path(), n, Net::Local);
            x.start();
            x.init();
            x
        })
        .collect();
    let (alice, bob, carol) = (&ns[0], &ns[1], &ns[2]);
    pair(alice, bob, 3);
    pair(alice, carol, 3);
    let gid = family(alice, bob, carol);

    // No server for group calls yet: nothing is sent
    let out = bob.x(&["--json", "group", "call-start", &gid]);
    assert!(!out.status.success());
    assert_eq!(last_json(&out.stdout)["error"], "unavailable", "{out:?}");
    assert!(participants(alice, &gid).is_empty());
    assert_eq!(bob.json(&["group", "call-server"])["sfu"], false);
    for n in [alice, bob, carol] {
        set_sfu(n, SFU);
    }

    let mut a_ev = events(alice);
    let mut c_ev = events(carol);
    let started = bob.json(&["group", "call-start", &gid, "--video"]);
    assert_eq!(started["type"], "group_call", "{started}");
    let call = started["call"]["call_id"].as_str().unwrap().to_string();
    assert_eq!(started["call"]["room"], call.as_str());
    assert_eq!(started["call"]["sfu"], SFU);
    assert_eq!(started["call"]["video"], true);
    let lk = LiveKit::start();
    if let Some(lk) = &lk {
        lk.accepts(started["token"].as_str().unwrap());
    }
    let c = claims(started["token"].as_str().unwrap());
    assert_eq!(c["iss"], SFU_KEY);
    assert_eq!(c["sub"], started["identity"]);
    assert_eq!(c["video"]["room"], call.as_str());
    assert!(
        c.get("name").is_none() && c.get("metadata").is_none(),
        "{c}"
    );
    for (who, ev) in [("alice", &mut a_ev), ("carol", &mut c_ev)] {
        let e = ev.wait_for(&format!("{who} rings"), T, |v| {
            v["kind"] == "group" && v["change"] == "call" && v["group_id"] == gid.as_str()
        });
        assert_eq!(e["call_step"]["step"], "start", "{who}: {e}");
        assert_eq!(e["call_step"]["you"], false);
        assert_eq!(e["call"]["call_id"], call.as_str());
        assert!(!e.to_string().contains(started["token"].as_str().unwrap()));
    }
    // Alice sees Bob by his name; Carol, who has no link with him, by his member ID
    let ring = a_ev
        .seen
        .iter()
        .rev()
        .find(|v| v["change"] == "call")
        .cloned()
        .unwrap();
    assert_eq!(ring["call_step"]["contact"], "bob", "{ring}");

    // A second start while it runs: join that one
    let out = alice.x(&["--json", "group", "call-start", &gid]);
    assert_eq!(last_json(&out.stdout)["error"], "busy", "{out:?}");

    // Alice has a relay of her own: her join brings TURN tickets for reaching the SFU when UDP is blocked
    let out = alice.x_stdin(
        &[
            "--json",
            "call-relay",
            "add",
            "home",
            "--url",
            "turns:relay.example.com:443?transport=tcp",
            "--secret-file",
            "-",
        ],
        &format!("{}\n", "9f".repeat(32)),
    );
    assert!(out.status.success(), "{out:?}");
    assert!(
        started.get("ice_servers").is_none(),
        "bob has no relay: {started}"
    );
    let ja = alice.json(&["group", "call-join", &gid, &call]);
    let ice = ja["ice_servers"].as_array().expect("tickets");
    assert_eq!(ice.len(), 1, "{ja}");
    assert_eq!(
        ice[0]["urls"][0],
        "turns:relay.example.com:443?transport=tcp"
    );
    assert!(ice[0]["username"].as_str().unwrap().contains(':'));
    if let Some(lk) = &lk {
        lk.accepts(ja["token"].as_str().unwrap());
        lk.forwards_ciphertext(
            started["token"].as_str().unwrap(),
            ja["token"].as_str().unwrap(),
        );
    }
    wait_until("carol hears alice joined", || {
        participants(carol, &gid).len() == 2
    });
    let jc = carol.json(&["group", "call-join", &gid, &call]);
    for n in [alice, bob, carol] {
        wait_until(&format!("{} sees three in the call", n.name), || {
            participants(n, &gid).len() == 3
        });
    }
    let ctxs = [&started["ctx"], &ja["ctx"], &jc["ctx"]];
    assert!(
        ctxs[0] != ctxs[1] && ctxs[1] != ctxs[2] && ctxs[0] != ctxs[2],
        "{ctxs:?}"
    );
    assert_eq!(
        claims(jc["token"].as_str().unwrap())["video"]["room"],
        call.as_str()
    );
    // Each participant comes with its leaf index, for its keys (D-202)
    let v = carol.json(&["group", "calls", &gid]);
    for p in v["calls"][0]["participants"].as_array().unwrap() {
        assert!(p["index"].is_u64(), "{p}");
        assert!(p["sid"].as_str().unwrap().len() == 16, "{p}");
    }
    let human = String::from_utf8_lossy(&alice.x(&["group", "calls", &gid]).stdout).to_string();
    assert!(
        human.contains(&call) && human.contains("you") && human.contains("bob"),
        "{human}"
    );

    // Leaving: the last one ends it everywhere
    for n in [bob, alice, carol] {
        let v = n.json(&["group", "call-leave", &gid, &call]);
        assert_eq!(v["state"], "left", "{v}");
    }
    for n in [alice, bob, carol] {
        wait_until(&format!("{} sees the call over", n.name), || {
            participants(n, &gid).is_empty()
        });
    }
    let out = alice.x(&["--json", "group", "call-join", &gid, &call]);
    assert_eq!(last_json(&out.stdout)["error"], "not_found", "{out:?}");

    // A device whose server is not the call's is told so, and nothing goes out
    bob.json(&["group", "call-start", &gid]);
    wait_until("carol sees bob's second call", || {
        participants(carol, &gid).len() == 1
    });
    set_sfu(carol, "wss://other.example.com");
    let call2 = bob.json(&["group", "calls", &gid])["calls"]
        .as_array()
        .unwrap()
        .iter()
        .find(|c| c["running"] == true)
        .unwrap()["call_id"]
        .as_str()
        .unwrap()
        .to_string();
    let out = carol.x(&["--json", "group", "call-join", &gid, &call2]);
    assert_eq!(last_json(&out.stdout)["error"], "unavailable", "{out:?}");
    std::thread::sleep(Duration::from_secs(1));
    assert_eq!(participants(alice, &gid).len(), 1);
    // The secret of the server is in no event either
    for ev in [&a_ev, &c_ev] {
        assert!(ev.seen.iter().all(|v| !v.to_string().contains(SFU_SECRET)));
    }
}

/// A real LiveKit server on loopback when `ANTENNA_TEST_LIVEKIT` names its binary (packaging/sfu/README.md: the release
/// checked against its published checksum); without it the checks that need one are skipped (no download in tests).
struct LiveKit {
    child: std::process::Child,
    port: u16,
    _dir: tempfile::TempDir,
}

impl Drop for LiveKit {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

impl LiveKit {
    fn start() -> Option<LiveKit> {
        let bin = std::env::var("ANTENNA_TEST_LIVEKIT").ok()?;
        let dir = tempfile::tempdir().unwrap();
        let port = {
            let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
            l.local_addr().unwrap().port()
        };
        let cfg = dir.path().join("livekit.yaml");
        std::fs::write(
            &cfg,
            format!(
                "port: {port}\nbind_addresses: [\"127.0.0.1\"]\nrtc:\n  udp_port: {}\n  tcp_port: {}\n  use_external_ip: false\n  node_ip: 127.0.0.1\n  enable_loopback_candidate: true\nkeys:\n  {SFU_KEY}: {SFU_SECRET}\nroom:\n  auto_create: true\n  max_participants: 4\nlogging:\n  level: warn\n",
                port + 1,
                port + 2
            ),
        )
        .unwrap();
        let child = std::process::Command::new(bin)
            .arg("--config")
            .arg(&cfg)
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .spawn()
            .expect("livekit-server");
        Some(LiveKit {
            child,
            port,
            _dir: dir,
        })
    }

    fn validate(&self, token: &str) -> String {
        use std::io::{Read, Write};
        let t0 = Instant::now();
        loop {
            if let Ok(mut c) = std::net::TcpStream::connect(("127.0.0.1", self.port)) {
                write!(
                    c,
                    "GET /rtc/validate?access_token={token} HTTP/1.0\r\nHost: 127.0.0.1\r\n\r\n"
                )
                .unwrap();
                let mut r = String::new();
                let _ = c.read_to_string(&mut r);
                return r;
            }
            assert!(t0.elapsed() < T, "livekit did not start");
            std::thread::sleep(Duration::from_millis(100));
        }
    }

    /// The daemon's token is accepted; with one character of its signature changed, refused.
    fn accepts(&self, token: &str) {
        let ok = self.validate(token);
        assert!(ok.contains(" 200 ") && ok.contains("success"), "{ok}");
        let mut bad = token.to_string();
        let last = bad.pop().unwrap();
        bad.push(if last == 'A' { 'B' } else { 'A' });
        let refused = self.validate(&bad);
        assert!(refused.contains(" 401 "), "{refused}");
    }

    /// With `ANTENNA_TEST_SFU_CHECK` naming the built `tools/sfu-check`: the two participants' tokens publish and
    /// subscribe pre-encrypted frames through this LiveKit, which must forward them unchanged and never see the
    /// plaintext.
    fn forwards_ciphertext(&self, publisher: &str, subscriber: &str) {
        let Ok(check) = std::env::var("ANTENNA_TEST_SFU_CHECK") else {
            return;
        };
        let dir = tempfile::tempdir().unwrap();
        let (p, s) = (dir.path().join("pub"), dir.path().join("sub"));
        std::fs::write(&p, publisher).unwrap();
        std::fs::write(&s, subscriber).unwrap();
        let out = std::process::Command::new(check)
            .args(["forward", "--url", &format!("ws://127.0.0.1:{}", self.port)])
            .arg("--pub-token-file")
            .arg(&p)
            .arg("--sub-token-file")
            .arg(&s)
            .output()
            .unwrap();
        let text = String::from_utf8_lossy(&out.stdout);
        assert!(out.status.success() && text.contains("PASS"), "{text}");
        assert!(text.contains("with the plaintext 0"), "{text}");
    }
}
