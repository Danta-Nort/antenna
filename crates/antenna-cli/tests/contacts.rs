// SPDX-License-Identifier: AGPL-3.0-only
//! Adding contacts (D-171, PROTOCOL §29, CONTROL §41; experimental): pairing v2 without a code, invite kinds (a link or
//! a QR the owner shared adds the contact at once, D-206), the v1 fall back, message requests (only by `@name`) and
//! verification after the fact, with real daemons over a local relay (a request is held at level 1, which is relay
//! only).
//!
//! Run: `cargo build -p antennad -p antenna-cli && cargo test -p antenna-cli --test contacts`.

// Live daemons over the control socket: on Windows the daemon does not start before W1 (D-134, WP-4, WP-5).
#![cfg(unix)]

mod common;

use common::*;
use serde_json::Value;

fn nodes(root: &std::path::Path, net: &Net, specs: &[(&str, &[&str])]) -> Vec<Node> {
    specs
        .iter()
        .map(|(n, extra)| {
            let mut x = Node::new(root, n, net.clone());
            x.extra_args = extra.iter().map(|s| s.to_string()).collect();
            x.start();
            x.init();
            x
        })
        .collect()
}

/// `antenna invite --kind <kind> --detach`: the invite's ID and link.
fn invite_kind(a: &Node, kind: &str, trust: u8, label: &str) -> (String, String) {
    let v = a.owner_json(&[
        "invite",
        "--detach",
        "--kind",
        kind,
        "--trust",
        &trust.to_string(),
        "--label",
        label,
    ]);
    assert_eq!(v["type"], "invite_created", "{v}");
    (
        v["id"].as_str().unwrap().to_string(),
        v["link"].as_str().unwrap().to_string(),
    )
}

/// `antenna join` with extra arguments, to the end.
fn join_with(b: &Node, link: &str, trust: u8, label: &str, extra: &[&str]) -> (i32, Value) {
    let mut cmd = b.cmd();
    cmd.args([
        "--json",
        "join",
        link,
        "--trust",
        &trust.to_string(),
        "--label",
        label,
        "--connect-timeout",
        "10s",
        "--no-wait",
        "--password-stdin",
    ]);
    cmd.args(extra);
    let mut p = Proc::spawn(cmd);
    p.write_line(&b.password);
    p.finish(T)
}

/// The invite as `antenna pairing` shows it, once it has an outcome.
fn invite_outcome(a: &Node, id: &str) -> Value {
    let t = std::time::Instant::now();
    loop {
        let v = a.json(&["pairing"]);
        let inv = v["invites"]
            .as_array()
            .unwrap()
            .iter()
            .find(|i| i["id"] == id)
            .cloned()
            .unwrap_or(Value::Null);
        if matches!(inv["phase"].as_str(), Some("linked" | "failed")) || t.elapsed() > T {
            return inv;
        }
        std::thread::sleep(std::time::Duration::from_millis(100));
    }
}

/// A contact as an `x-control/9` client sees it (`state`, `verified`, `via`).
fn facts(n: &Node, label: &str) -> (String, bool, String) {
    let c = n.contact(label);
    (
        c["state"].as_str().unwrap_or("?").to_string(),
        c["verified"].as_bool().unwrap_or(true),
        c["via"].as_str().unwrap_or("?").to_string(),
    )
}

/// PROTOCOL §29, D-206: a `link` invite pairs with v2, no code on either side, and adds the contact at once on both
/// sides: the person who shared the link chose whom to give it, so no message request and no waiting. The inviter
/// takes the invite's level, the joiner its own once the inviter's `accepted` came (the `join` answer waits for it);
/// neither side is verified. Negative control (seen failing once): with `inviter_outcome` making a request of a
/// `link` again, the joiner answered `requested` and the inviter listed a request.
#[test]
fn a_link_invite_adds_the_contact_at_once_on_both_sides() {
    let relay = LocalRelay::start();
    let root = tempfile::tempdir().unwrap();
    let net = Net::LocalRelay(relay.url.clone());
    let ns = nodes(root.path(), &net, &[("alice", &[]), ("bob", &[])]);
    let (a, b) = (&ns[0], &ns[1]);
    let (id, link) = invite_kind(a, "link", 3, "bob");
    let inv = &a.json(&["pairing"])["invites"][0];
    assert_eq!(inv["kind"], "link", "{inv}");
    // Seven days by default
    let left = inv["expires_ms"].as_u64().unwrap() - inv["created_ms"].as_u64().unwrap();
    assert!(left > 6 * 24 * 3600 * 1000, "{inv}");
    let (code, r) = join_with(b, &link, 4, "alice", &["--name", "Bob B."]);
    assert_eq!(code, 0, "{r}");
    assert_eq!(
        (
            r["pair_version"].as_u64(),
            r["state"].as_str(),
            r["verified"].as_bool()
        ),
        (Some(2), Some("active"), Some(false)),
        "{r}"
    );
    // The joiner's own level at once: no relay-only hold while it waits for anyone
    assert_eq!(
        (r["trust"].as_u64(), r["net_mode"].as_str()),
        (Some(4), Some("direct")),
        "{r}"
    );
    assert_eq!(invite_outcome(a, &id)["phase"], "linked");
    assert_eq!(facts(b, "alice"), ("active".into(), false, "link".into()));
    assert_eq!(facts(a, "bob"), ("active".into(), false, "link".into()));
    let c = a.contact("bob");
    assert_eq!(
        (c["trust"].as_u64(), c["net_mode"].as_str()),
        (Some(3), Some("direct"))
    );
    assert!(requests(a).is_empty() && requests(b).is_empty());
    // Both write at once, and each text is an ordinary message: in the chat and the inbox. Right after linking the
    // direct connection may not be up yet, so the send is `delivered` or `queued` (the sender never waits, D-206);
    // never a request or a hold. Arrival is what the checks below wait for.
    let sent = b.send("alice", "hi, it is Bob");
    assert!(
        matches!(sent["status"].as_str(), Some("delivered" | "queued")),
        "{sent}"
    );
    until("bob's text in alice's chat", || {
        (texts(a, "bob", "in") == ["hi, it is Bob"]).then_some(Value::Null)
    });
    assert_eq!(a.inbox().len(), 1);
    a.send("bob", "welcome");
    until("alice's text at bob", || {
        (texts(b, "alice", "in") == ["welcome"]).then_some(Value::Null)
    });
    assert!(requests(a).is_empty() && requests(b).is_empty());
}

/// D-188, D-206: an agent's one-time add link (`antenna-agent new` makes it on a service node) adds the person at
/// once; the agent's node never holds a request, and it still labels the person by the name they give, made unique by
/// the link (the invite's label is the same for everyone, and the agent's inbox goes by the label). Negative control
/// (seen failing once): without `service_name_joiner` the person stayed `invited`.
#[test]
fn an_agents_link_adds_the_person_at_once_by_their_name() {
    let relay = LocalRelay::start();
    let root = tempfile::tempdir().unwrap();
    let net = Net::LocalRelay(relay.url.clone());
    let ns = nodes(
        root.path(),
        &net,
        &[("agent", &["--service-address", "3"]), ("bob", &[])],
    );
    let (agent, b) = (&ns[0], &ns[1]);
    let (_, link) = invite_kind(agent, "link", 3, "invited");
    let (code, r) = join_with(b, &link, 3, "pixel", &["--name", "Bob B."]);
    assert_eq!((code, r["state"].as_str()), (0, Some("active")), "{r}");
    let link_id = r["link_id"].as_str().unwrap().to_string();
    let label = format!("Bob B. {}", &link_id[..8]);
    let c = until("the person labelled by their name", || {
        agent
            .contacts()
            .into_iter()
            .find(|c| c["label"] == label.as_str())
    });
    assert_eq!(
        (c["state"].as_str(), c["via"].as_str(), c["trust"].as_u64()),
        (Some("active"), Some("link"), Some(3)),
        "{c}"
    );
    assert_eq!(agent.contacts().len(), 1);
    b.send("pixel", "hello agent");
    until("the text in the agent's inbox", || {
        agent
            .inbox()
            .into_iter()
            .find(|m| m["text"] == "hello agent")
    });
    assert!(requests(agent).is_empty());
}

/// CONTACTS §4.1, §8: a `qr` invite scanned in person adds the contact at once and both sides are verified.
#[test]
fn a_scanned_qr_invite_is_verified_on_both_sides() {
    let relay = LocalRelay::start();
    let root = tempfile::tempdir().unwrap();
    let net = Net::LocalRelay(relay.url.clone());
    let ns = nodes(root.path(), &net, &[("alice", &[]), ("bob", &[])]);
    let (a, b) = (&ns[0], &ns[1]);
    let (id, link) = invite_kind(a, "qr", 3, "bob");
    let inv = &a.json(&["pairing"])["invites"][0];
    let left = inv["expires_ms"].as_u64().unwrap() - inv["created_ms"].as_u64().unwrap();
    assert!(left <= 600_000, "{inv}");
    let (code, r) = join_with(b, &link, 3, "alice", &["--scanned"]);
    assert_eq!(code, 0, "{r}");
    assert_eq!(r["verified"], true, "{r}");
    assert_eq!(invite_outcome(a, &id)["phase"], "linked");
    let (state, verified, via) = facts(a, "bob");
    assert_eq!(
        (state.as_str(), verified, via.as_str()),
        ("active", true, "qr")
    );
    assert_eq!(a.contact("bob")["trust"], 3);
    let (_, verified, via) = facts(b, "alice");
    assert_eq!((verified, via.as_str()), (true, "qr"));
    // The inviter added the contact at once and tells the joiner so: no request on either side, and the `join`
    // answer already says so
    assert_eq!(r["state"], "active", "{r}");
    assert_eq!(facts(b, "alice").0, "active");
    assert!(requests(a).is_empty());
    // Not scanned (a screenshot sent on): the joiner does not count it as verified
    let (_, link) = invite_kind(a, "qr", 3, "bob2");
    let (code, r) = join_with(b, &link, 3, "alice2", &[]);
    assert_eq!(code, 0, "{r}");
    assert!(!facts(b, "alice2").1);
}

/// CONTACTS §4: a `code` invite refuses v2 (not a failed attempt); the joiner falls back to v1 and the owners compare
/// the code as before; the link is verified on both sides.
#[test]
fn a_code_invite_falls_back_to_v1() {
    let relay = LocalRelay::start();
    let root = tempfile::tempdir().unwrap();
    let net = Net::LocalRelay(relay.url.clone());
    let ns = nodes(root.path(), &net, &[("alice", &[]), ("bob", &[])]);
    let (a, b) = (&ns[0], &ns[1]);
    let p = pair(a, b, 3);
    assert!(!p.sas.is_empty());
    assert_eq!(facts(a, "bob"), ("active".into(), true, "code".into()));
    assert_eq!(facts(b, "alice"), ("active".into(), true, "code".into()));
    // The refused v2 offer was not counted as a failed attempt
    let inv = &a.json(&["pairing"])["invites"][0];
    assert_eq!(inv["attempts"], 0, "{inv}");
}

/// Compatibility: a node without v2 (the test switch `--pairing-v1-only`) pairs with a v2 node both ways, with the
/// code.
#[test]
fn a_v1_only_node_still_pairs_with_the_code() {
    let relay = LocalRelay::start();
    let root = tempfile::tempdir().unwrap();
    let net = Net::LocalRelay(relay.url.clone());
    let ns = nodes(
        root.path(),
        &net,
        &[("alice", &[]), ("old", &["--pairing-v1-only"])],
    );
    let (a, old) = (&ns[0], &ns[1]);
    // An old joiner offers v1 to a `link` invite: the inviter takes v1 and the code flow
    pair_link_with_code(a, old, "old", "alice");
    assert_eq!(facts(a, "old"), ("active".into(), true, "code".into()));
    // A new joiner offers v2 to an old inviter: refused as an unknown version, then v1 with the code
    pair_link_with_code(old, a, "alice2", "old2");
    assert_eq!(facts(a, "old2"), ("active".into(), true, "code".into()));
}

/// `a` makes a `link` invite (with a test daemon's auto confirmation), `b` joins and types the code `a` shows.
fn pair_link_with_code(a: &Node, b: &Node, label_at_a: &str, label_at_b: &str) {
    let mut cmd = a.cmd();
    cmd.args([
        "--json",
        "invite",
        "--kind",
        "link",
        "--trust",
        "3",
        "--label",
        label_at_a,
        "--confirm",
        "--password-stdin",
    ]);
    let mut inv = Proc::spawn(cmd);
    inv.write_line(&a.password);
    let link = inv.event("invite_created", T)["link"]
        .as_str()
        .unwrap()
        .to_string();
    let mut cmd = b.cmd();
    cmd.args([
        "--json",
        "join",
        &link,
        "--trust",
        "3",
        "--label",
        label_at_b,
        "--no-wait",
        "--password-stdin",
    ]);
    let mut j = Proc::spawn(cmd);
    j.write_line(&b.password);
    let sas = inv.event("sas", T)["code"].as_str().unwrap().to_string();
    j.event("need_input", T);
    j.write_line(&sas);
    let (ca, ra) = inv.finish(T);
    let (cb, rb) = j.finish(T);
    assert_eq!((ca, cb), (0, 0), "{ra} {rb}");
    assert_eq!(ra["pair_version"], 1, "{ra}");
    assert_eq!(rb["pair_version"], 1, "{rb}");
}

/// Negative (PROTOCOL §29): a `proceed` with a wrong MAC makes no link on either side and burns the invite.
#[test]
fn a_wrong_proceed_mac_makes_no_link() {
    let relay = LocalRelay::start();
    let root = tempfile::tempdir().unwrap();
    let net = Net::LocalRelay(relay.url.clone());
    let ns = nodes(
        root.path(),
        &net,
        &[
            ("alice", &[]),
            ("mallory", &["--test-pairing-tamper", "proceed_mac"]),
        ],
    );
    let (a, m) = (&ns[0], &ns[1]);
    let (id, link) = invite_kind(a, "link", 3, "mallory");
    let (code, r) = join_with(m, &link, 3, "alice", &[]);
    assert_ne!(code, 0, "{r}");
    let inv = invite_outcome(a, &id);
    assert_eq!(inv["phase"], "failed", "{inv}");
    assert!(a.contacts().is_empty(), "{:?}", a.contacts());
    assert!(m.contacts().is_empty());
}

/// Negative (CONTACTS §4): a v2 M1 presented as v1 (a downgrade of the version field) fails the `psk_mac` check: a
/// failed attempt, the invite lives on, and the honest joiner then pairs.
#[test]
fn a_v2_join_presented_as_v1_fails_the_secret_check() {
    let relay = LocalRelay::start();
    let root = tempfile::tempdir().unwrap();
    let net = Net::LocalRelay(relay.url.clone());
    let ns = nodes(
        root.path(),
        &net,
        &[
            ("alice", &[]),
            ("mallory", &["--test-pairing-tamper", "v2_as_v1"]),
            ("bob", &[]),
        ],
    );
    let (a, m, b) = (&ns[0], &ns[1], &ns[2]);
    let (id, link) = invite_kind(a, "link", 3, "bob");
    let (code, r) = join_with(m, &link, 3, "alice", &[]);
    assert_ne!(code, 0, "{r}");
    let t = std::time::Instant::now();
    let inv = loop {
        let inv = a.json(&["pairing"])["invites"][0].clone();
        if inv["attempts"] == 1 || t.elapsed() > T {
            break inv;
        }
        std::thread::sleep(std::time::Duration::from_millis(100));
    };
    assert_eq!(
        (inv["attempts"].as_u64(), inv["phase"].as_str()),
        (Some(1), Some("waiting")),
        "{inv}"
    );
    let (code, r) = join_with(b, &link, 3, "alice", &[]);
    assert_eq!(code, 0, "{r}");
    assert_eq!(invite_outcome(a, &id)["phase"], "linked");
}

/// Waits until `f` holds (polling every 100 ms, up to `T`), then returns the last value.
fn until(what: &str, mut f: impl FnMut() -> Option<Value>) -> Value {
    let t = std::time::Instant::now();
    loop {
        if let Some(v) = f() {
            return v;
        }
        assert!(t.elapsed() < T, "timed out: {what}");
        std::thread::sleep(std::time::Duration::from_millis(100));
    }
}

fn requests(n: &Node) -> Vec<Value> {
    n.json(&["requests"])["requests"]
        .as_array()
        .cloned()
        .unwrap_or_default()
}

/// The texts of a link's history, by direction (what still waits for acceptance left out).
fn texts(n: &Node, contact: &str, dir: &str) -> Vec<String> {
    n.json(&["history", contact])["messages"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|m| m["direction"] == dir && m["kind"] == "text" && m["status"] != "waiting")
        .map(|m| m["text"].as_str().unwrap().to_string())
        .collect()
}

fn all_outgoing(n: &Node, contact: &str) -> usize {
    n.json(&["history", contact])["messages"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|m| m["direction"] == "out")
        .count()
}

/// The daemon options of a node that finds `@name`s in `dir` (no mailbox: an `@name` is added by the live pairing
/// with its address, PROTOCOL §29.5).
fn dir_args(dir: &DirServer) -> [&str; 3] {
    ["--test-mailbox-http", "--directory", dir.url.as_str()]
}

/// A message request, made the only way there is since D-206: `b` adds `a` by her published `@alice_liddell` (a link
/// or a QR she shared would add `b` at once). Requested at `b` as `alice`, a request at `a`. Returns the request's ID
/// and `b`'s label at `a`.
fn name_request(a: &Node, b: &Node, trust_at_b: u8) -> (String, String) {
    if a.json(&["username"])["name"] != "alice_liddell" {
        a.json(&["username", "set", "alice_liddell"]);
    }
    let v = b.owner_json(&[
        "add",
        "@alice_liddell",
        "--trust",
        &trust_at_b.to_string(),
        "--label",
        "alice",
        "--name",
        "Bob B.",
    ]);
    assert_eq!(
        (v["type"].as_str(), v["state"].as_str()),
        (Some("linked"), Some("requested")),
        "{v}"
    );
    let req = until("the request at alice", || {
        requests(a).into_iter().find(|q| q["name"] == "Bob B.")
    });
    (
        req["id"].as_str().unwrap().to_string(),
        req["contact"].as_str().unwrap().to_string(),
    )
}

/// CONTACTS §6: the adder by `@name` writes at once; three messages go with a live request, the fourth waits; the
/// receiver keeps them out of the inbox, chats and agents, sends no receipt and nothing else; Accept delivers the
/// rest, the link takes the chosen levels and turns direct.
#[test]
fn a_request_holds_three_messages_until_accepted() {
    let relay = LocalRelay::start();
    let dir = DirServer::start();
    let root = tempfile::tempdir().unwrap();
    let net = Net::LocalRelay(relay.url.clone());
    let d = dir_args(&dir);
    let ns = nodes(root.path(), &net, &[("alice", &d), ("bob", &d)]);
    let (a, b) = (&ns[0], &ns[1]);
    let tok = a.agent_add("claude", &["--local-level", "0"]);
    let (id, bob) = name_request(a, b, 4);
    let bob = bob.as_str();
    for i in 1..=4 {
        let r = b.send("alice", &format!("hello {i}"));
        assert!(
            matches!(
                r["status"].as_str(),
                Some("waiting" | "queued" | "delivered")
            ),
            "{r}"
        );
    }
    until("three messages kept", || {
        let q = requests(a).into_iter().find(|q| q["id"] == id.as_str())?;
        (q["messages"] == 3).then_some(q)
    });
    // The fourth waits at the adder; the receiver shows nothing of the request anywhere but `requests`
    std::thread::sleep(std::time::Duration::from_millis(1500));
    assert_eq!(texts(b, "alice", "out").len(), 3);
    assert!(a.inbox().is_empty(), "{:?}", a.inbox());
    assert_eq!(
        all_outgoing(a, bob),
        0,
        "no receipt or any other message from the receiver"
    );
    assert!(texts(b, "alice", "in").is_empty());
    let (code, v) = a.agent(&tok, &["contacts"]);
    assert_eq!(code, 0, "{v}");
    assert!(v["contacts"].as_array().unwrap().is_empty(), "{v}");
    let (code, v) = a.agent(&tok, &["inbox"]);
    assert_eq!(code, 0, "{v}");
    assert!(v["messages"].as_array().unwrap().is_empty(), "{v}");
    let (_, v) = a.agent(&tok, &["history", bob]);
    assert_eq!(v["error"], "not_found", "{v}");
    let opened = a.json(&["requests", "open", &id]);
    assert_eq!(opened["type"], "request_messages", "{opened}");
    assert_eq!(opened["messages"].as_array().unwrap().len(), 3, "{opened}");
    // The receiver cannot write before accepting
    let out = a.x(&["--json", "send", bob, "hi"]);
    assert!(!out.status.success());
    assert_eq!(last_json(&out.stdout)["error"], "not_accepted");
    // Accept
    let v = a.owner_json(&["requests", "accept", &id, "--trust", "3"]);
    assert_eq!(
        (v["type"].as_str(), v["state"].as_str()),
        (Some("linked"), Some("active")),
        "{v}"
    );
    until("the adder sees the acceptance", || {
        (facts(b, "alice").0 == "active").then_some(Value::Null)
    });
    until("the fourth message arrives", || {
        (texts(a, bob, "in").len() == 4).then_some(Value::Null)
    });
    let c = a.contact(bob);
    assert_eq!(
        (c["trust"].as_u64(), c["net_mode"].as_str()),
        (Some(3), Some("direct"))
    );
    let c = b.contact("alice");
    assert_eq!(
        (c["trust"].as_u64(), c["net_mode"].as_str()),
        (Some(4), Some("direct"))
    );
    assert_eq!(a.inbox().len(), 4, "the waiting messages appear as new");
    assert!(requests(a).is_empty());
    // Now an ordinary contact both ways
    a.send(bob, "welcome");
    until("the reply", || {
        (texts(b, "alice", "in") == ["welcome"]).then_some(Value::Null)
    });
}

/// CONTACTS §6.4: Decline and Block remove the request and tell the sender nothing.
#[test]
fn decline_and_block_are_silent() {
    let relay = LocalRelay::start();
    let dir = DirServer::start();
    let root = tempfile::tempdir().unwrap();
    let net = Net::LocalRelay(relay.url.clone());
    let d = dir_args(&dir);
    let ns = nodes(
        root.path(),
        &net,
        &[("alice", &d), ("bob", &d), ("carol", &d)],
    );
    let (a, b, c) = (&ns[0], &ns[1], &ns[2]);
    let (id, _) = name_request(a, b, 2);
    b.send("alice", "hi there");
    let v = a.json(&["requests", "decline", &id]);
    assert_eq!(v["requests"].as_array().unwrap().len(), 0, "{v}");
    assert!(a.contacts().is_empty());
    std::thread::sleep(std::time::Duration::from_secs(1));
    assert_eq!(facts(b, "alice").0, "requested", "the sender is not told");
    // Block works the same for a sender without a proven @name (Carol has none)
    let v = c.owner_json(&[
        "add",
        "@alice_liddell",
        "--label",
        "alice",
        "--name",
        "Carol",
    ]);
    assert_eq!(v["state"], "requested", "{v}");
    let q = until("the second request", || {
        requests(a).into_iter().find(|q| q["name"] == "Carol")
    });
    assert!(q["username"].is_null(), "{q}");
    let v = a.json(&["requests", "block", q["id"].as_str().unwrap()]);
    assert_eq!(v["requests"].as_array().unwrap().len(), 0, "{v}");
    assert!(a.contacts().is_empty());
    std::thread::sleep(std::time::Duration::from_secs(1));
    assert_eq!(
        facts(c, "alice").0,
        "requested",
        "the blocked sender is not told"
    );
}

/// Negative (CONTACTS §6.4): an adder by `@name` that ignores its limit still gets only three messages kept.
#[test]
fn a_fourth_message_is_never_kept_by_the_receiver() {
    let relay = LocalRelay::start();
    let dir = DirServer::start();
    let root = tempfile::tempdir().unwrap();
    let net = Net::LocalRelay(relay.url.clone());
    let d = dir_args(&dir);
    let flood = [d[0], d[1], d[2], "--test-pairing-tamper", "request_flood"];
    let ns = nodes(root.path(), &net, &[("alice", &d), ("bob", &flood)]);
    let (a, b) = (&ns[0], &ns[1]);
    let (id, _) = name_request(a, b, 2);
    for i in 1..=5 {
        b.send("alice", &format!("spam {i}"));
    }
    std::thread::sleep(std::time::Duration::from_secs(3));
    let q = requests(a)
        .into_iter()
        .find(|q| q["id"] == id.as_str())
        .unwrap();
    assert_eq!(q["messages"], 3, "{q}");
    let opened = a.json(&["requests", "open", &id]);
    assert_eq!(opened["messages"].as_array().unwrap().len(), 3, "{opened}");
}

/// CONTACTS §4.1: the joiner keeps a pending contact while the inviter is down, can write to it, and pairs once the
/// inviter is back (the invite came back from the store); the link is added at once on both sides (D-206) and what the
/// joiner wrote arrives as an ordinary message.
#[test]
fn a_pending_join_pairs_when_the_inviter_comes_back() {
    let relay = LocalRelay::start();
    let root = tempfile::tempdir().unwrap();
    let net = Net::LocalRelay(relay.url.clone());
    let mut ns = nodes(
        root.path(),
        &net,
        &[
            ("alice", &[]),
            ("bob", &["--test-contacts-retry-ms", "500"]),
        ],
    );
    let (id, link) = invite_kind(&ns[0], "link", 3, "bob");
    ns[0].stop();
    let b = &ns[1];
    let mut cmd = b.cmd();
    cmd.args([
        "--json",
        "join",
        &link,
        "--trust",
        "2",
        "--label",
        "alice",
        "--name",
        "Bob",
        "--connect-timeout",
        "3s",
        "--password-stdin",
    ]);
    let mut p = Proc::spawn(cmd);
    p.write_line(&b.password);
    let (code, r) = p.finish(T);
    assert_eq!((code, r["type"].as_str()), (0, Some("pending")), "{r}");
    let w = b.send("alice", "waiting for you");
    assert_eq!(w["status"], "waiting", "{w}");
    let pending = b.json(&["contacts"]);
    assert_eq!(pending["pending"][0]["contact"], "alice", "{pending}");
    assert_eq!(pending["pending"][0]["waiting"], 1, "{pending}");
    // The inviter restarts: its invite comes back from the store and the pending contact pairs
    ns[0].start();
    ns[0].unlock();
    let (a, b) = (&ns[0], &ns[1]);
    until("the waiting message in alice's chat", || {
        let paired = a.contacts().iter().any(|c| c["label"] == "bob");
        (paired && texts(a, "bob", "in") == ["waiting for you"]).then_some(Value::Null)
    });
    assert_eq!(invite_outcome(a, &id)["phase"], "linked");
    assert_eq!(facts(a, "bob").0, "active");
    until("bob hears he was added", || {
        (facts(b, "alice").0 == "active").then_some(Value::Null)
    });
    assert!(requests(a).is_empty());
    assert!(b.json(&["contacts"])["pending"].is_null());
}

/// CONTACTS §5: both sides show the same code and QR; scanning the other's QR marks the scanning side verified; a
/// wrong value never does; a v1 link shows no code.
#[test]
fn verification_after_the_fact() {
    let relay = LocalRelay::start();
    let root = tempfile::tempdir().unwrap();
    let net = Net::LocalRelay(relay.url.clone());
    let ns = nodes(
        root.path(),
        &net,
        &[("alice", &[]), ("bob", &[]), ("carol", &[])],
    );
    let (a, b, c) = (&ns[0], &ns[1], &ns[2]);
    // A link Alice shared: added at once on both sides, not verified (D-206)
    let (_, link) = invite_kind(a, "link", 3, "bob");
    let (code, r) = join_with(b, &link, 2, "alice", &[]);
    assert_eq!((code, r["state"].as_str()), (0, Some("active")), "{r}");
    let va = a.json(&["verify", "bob", "--code"]);
    let vb = b.json(&["verify", "alice", "--code"]);
    assert_eq!(va["type"], "verify_code", "{va}");
    assert_eq!(
        (va["sas"].as_str().unwrap().len(), va["verified"].as_bool()),
        (6, Some(false))
    );
    assert_eq!(
        (&va["sas"], &va["qr"]),
        (&vb["sas"], &vb["qr"]),
        "the same TH on both sides"
    );
    // A wrong scanned value: refused, not verified
    let qr = va["qr"].as_str().unwrap().to_string();
    let mut wrong = qr.clone();
    let last = wrong.pop().unwrap();
    wrong.push(if last == 'A' { 'B' } else { 'A' });
    let out = b.x(&["--json", "verify", "alice", "--scan", &wrong]);
    assert!(!out.status.success());
    assert_eq!(last_json(&out.stdout)["error"], "sas_mismatch");
    assert!(!facts(b, "alice").1);
    // Bob scans Alice's screen
    let v = b.json(&["verify", "alice", "--scan", &qr]);
    assert_eq!(v["contacts"][0]["verified"], true, "{v}");
    assert!(facts(b, "alice").1);
    assert!(!facts(a, "bob").1, "each side keeps its own mark");
    // Alice compared the codes by voice
    a.json(&["verify", "bob", "--mark", "code"]);
    assert!(facts(a, "bob").1);
    // A v1 link: verified when added, no code to show
    pair(a, c, 3);
    let v = a.json(&["verify", "carol", "--code"]);
    assert!(
        v["sas"].is_null() && v["qr"].is_null() && v["verified"] == true,
        "{v}"
    );
}

/// A local `antenna-server` with the directory role on loopback (plain HTTP: the daemons run with the debug-only
/// `--test-mailbox-http`).
struct DirServer {
    url: String,
    stop: Option<std::sync::mpsc::Sender<()>>,
    thread: Option<std::thread::JoinHandle<()>>,
}

impl DirServer {
    fn start() -> Self {
        Self::start_with(true)
    }

    /// A mailbox server that does not run the directory role (as the production server did on 2026-12-01).
    fn without_directory() -> Self {
        Self::start_with(false)
    }

    fn start_with(directory: bool) -> Self {
        Self::start_at("127.0.0.1:0".parse().unwrap(), directory)
    }

    fn start_at(listen: std::net::SocketAddr, directory: bool) -> Self {
        Self::start_full(listen, directory, None)
    }

    /// The directory with an agent catalog file (`docs/DIRECTORY.md` §10).
    fn with_catalog(catalog: std::path::PathBuf) -> Self {
        Self::start_full("127.0.0.1:0".parse().unwrap(), true, Some(catalog))
    }

    fn start_full(
        listen: std::net::SocketAddr,
        directory: bool,
        catalog: Option<std::path::PathBuf>,
    ) -> Self {
        let (tx, rx) = std::sync::mpsc::channel();
        let (stop_tx, stop_rx) = std::sync::mpsc::channel::<()>();
        let thread = std::thread::spawn(move || {
            let rt = tokio::runtime::Builder::new_multi_thread()
                .worker_threads(2)
                .enable_all()
                .build()
                .unwrap();
            rt.block_on(async move {
                let cfg = antenna_server::Config {
                    listen,
                    directory: directory.then(|| antenna_server::directory::Options {
                        catalog,
                        ..Default::default()
                    }),
                    ..Default::default()
                };
                let server = antenna_server::Server::start(cfg).await.unwrap();
                tx.send(server.addr()).unwrap();
                let _ = tokio::task::spawn_blocking(move || stop_rx.recv()).await;
                server.shutdown().await;
            });
        });
        let addr = rx
            .recv_timeout(std::time::Duration::from_secs(20))
            .expect("directory server");
        Self {
            url: format!("http://{addr}/dir/v1/"),
            stop: Some(stop_tx),
            thread: Some(thread),
        }
    }
}

impl Drop for DirServer {
    fn drop(&mut self) {
        if let Some(s) = self.stop.take() {
            let _ = s.send(());
        }
        if let Some(t) = self.thread.take() {
            let _ = t.join();
        }
    }
}

/// A server that answers but runs no directory is told apart from one that cannot be reached (2026-12-01: the
/// production server ran only the mailbox and push roles, and the phone said "check the internet connection"). Setting
/// a name and adding by name say `directory_not_served`, never "no such name"; a closed port is still
/// `directory_unreachable`.
#[test]
fn a_server_without_a_directory_says_so() {
    let relay = LocalRelay::start();
    let dir = DirServer::without_directory();
    let closed = {
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let a = l.local_addr().unwrap();
        drop(l);
        format!("http://{a}/dir/v1/")
    };
    let root = tempfile::tempdir().unwrap();
    let d = ["--test-mailbox-http", "--directory", dir.url.as_str()];
    let gone = ["--test-mailbox-http", "--directory", closed.as_str()];
    // An @name's address needs a relay before the directory is asked
    let net = Net::LocalRelay(relay.url.clone());
    let ns = nodes(
        root.path(),
        &net,
        &[("alice", &d), ("bob", &gone), ("dave", &d)],
    );
    let (a, b, dv) = (&ns[0], &ns[1], &ns[2]);
    let out = a.x(&["--json", "username", "set", "amigo"]);
    assert_eq!(
        last_json(&out.stdout)["error"],
        "directory_not_served",
        "{out:?}"
    );
    // Kept and shown here, but marked as not confirmed by the directory (it used to look published)
    let v = a.json(&["username"]);
    assert_eq!(
        (
            v["name"].as_str(),
            v["state"].as_str(),
            v["pending"].as_bool()
        ),
        (Some("amigo"), Some("shown"), Some(true)),
        "{v}"
    );
    let out = a.owner(&["add", "@someone", "--name", "Someone"]);
    assert_eq!(
        last_json(&out.stdout)["error"],
        "directory_not_served",
        "not a missing name: {out:?}"
    );
    let out = b.x(&["--json", "username", "set", "amigo"]);
    assert_eq!(
        last_json(&out.stdout)["error"],
        "directory_unreachable",
        "{out:?}"
    );
    // A rename while the directory cannot take it (the owner's @amigo1 → @amigo on the build that pointed at the call
    // relay's name): the node keeps the name chosen last, unconfirmed, never the old one
    let out = b.x(&["--json", "username", "set", "amigo_b2"]);
    assert_eq!(last_json(&out.stdout)["error"], "directory_unreachable");
    let v = b.json(&["username"]);
    assert_eq!(
        (v["name"].as_str(), v["pending"].as_bool()),
        (Some("amigo_b2"), Some(true)),
        "{v}"
    );
    let out = a.x(&["--json", "username", "set", "amigo_last"]);
    assert_eq!(last_json(&out.stdout)["error"], "directory_not_served");
    let v = a.json(&["username"]);
    assert_eq!(
        (v["name"].as_str(), v["pending"].as_bool()),
        (Some("amigo_last"), Some(true)),
        "{v}"
    );

    let out = dv.x(&["--json", "username", "set", "amigo_d"]);
    assert_eq!(last_json(&out.stdout)["error"], "directory_not_served");

    // The server gets the role at the same address
    let addr: std::net::SocketAddr = dir.url["http://".len()..dir.url.len() - "/dir/v1/".len()]
        .parse()
        .unwrap();
    drop(dir);
    let _dir = DirServer::start_at(addr, true);
    // The same name again (what the app's pull-to-refresh sends) publishes at once
    let v = dv.json(&["username", "set", "amigo_d"]);
    assert_eq!(
        (v["state"].as_str(), v["pending"].as_bool()),
        (Some("shown"), None),
        "confirmed: {v}"
    );
    // ...and with no command at all the node publishes its unconfirmed name itself (first retry 30 s after the failure)
    let t = std::time::Instant::now();
    while a.json(&["username"])["pending"] == true {
        assert!(
            t.elapsed() < std::time::Duration::from_secs(60),
            "the node did not publish its name by itself"
        );
        std::thread::sleep(std::time::Duration::from_secs(1));
    }
    let v = a.json(&["username"]);
    assert_eq!(
        (v["name"].as_str(), v["state"].as_str()),
        (Some("amigo_last"), Some("shown")),
        "the name chosen last is the one published: {v}"
    );
    // It is really in the directory: Dave finds it
    let v = dv.owner_json(&["add", "@amigo_last", "--name", "Alice"]);
    assert_eq!(v["state"], "requested", "{v}");
}

/// CONTACTS §7: a published @name is an address. Adding by name makes a request at the other side with the adder's
/// proven @name; a claimed name that the directory does not confirm is shown without it; hide and remove take the
/// name out of the directory.
#[test]
fn usernames_add_people_by_name() {
    let relay = LocalRelay::start();
    let dir = DirServer::start();
    let root = tempfile::tempdir().unwrap();
    let net = Net::LocalRelay(relay.url.clone());
    let d = ["--test-mailbox-http", "--directory", dir.url.as_str()];
    let forged = [
        "--test-mailbox-http",
        "--directory",
        dir.url.as_str(),
        "--test-pairing-tamper",
        "forged_proof",
    ];
    let ns = nodes(
        root.path(),
        &net,
        &[
            ("alice", &d),
            ("bob", &d),
            ("carol", &d),
            ("mallory", &forged),
        ],
    );
    let (a, b, c, m) = (&ns[0], &ns[1], &ns[2], &ns[3]);
    assert_eq!(a.json(&["username"])["state"], "none");
    let v = a.json(&["username", "set", "Alice_Liddell"]);
    assert_eq!(
        (v["name"].as_str(), v["state"].as_str()),
        (Some("Alice_Liddell"), Some("shown")),
        "{v}"
    );
    b.json(&["username", "set", "bob_builder"]);
    // A name someone has is refused; a bad one too
    let out = c.x(&["--json", "username", "set", "alice_liddell"]);
    assert_eq!(last_json(&out.stdout)["error"], "name_taken");
    // ...and not kept here as if it were Carol's (the window shows the daemon's name in Settings)
    let v = c.json(&["username"]);
    assert_eq!(
        (v["state"].as_str(), v["name"].as_str()),
        (Some("none"), None),
        "a refused name is not kept: {v}"
    );
    let out = c.x(&["--json", "username", "set", "x"]);
    assert_eq!(last_json(&out.stdout)["error"], "bad_name");
    // Bob adds @alice_liddell: a request with Bob's proven name
    let v = b.owner_json(&["add", "@alice_liddell", "--name", "Bob"]);
    assert_eq!(
        (v["type"].as_str(), v["state"].as_str()),
        (Some("linked"), Some("requested")),
        "{v}"
    );
    assert_eq!(b.contact("@alice_liddell")["username"], "alice_liddell");
    assert_eq!(
        b.contact("@alice_liddell")["verified"],
        false,
        "a key from the directory is not verified"
    );
    let q = until("the request with the proven name", || {
        requests(a)
            .into_iter()
            .find(|q| q["username"] == "bob_builder")
    });
    assert_eq!(
        (q["name"].as_str(), q["via"].as_str()),
        (Some("Bob"), Some("username")),
        "{q}"
    );
    b.send("@alice_liddell", "hi, it is Bob");
    // Mallory (named "mallory_1") claims Alice's own name with her own key: shown without a name
    m.json(&["username", "set", "mallory_1"]);
    m.owner_json(&["add", "alice_liddell", "--name", "Mallory"]);
    let q = until("mallory's request", || {
        requests(a).into_iter().find(|q| q["name"] == "Mallory")
    });
    std::thread::sleep(std::time::Duration::from_secs(2));
    let q2 = requests(a)
        .into_iter()
        .find(|x| x["id"] == q["id"])
        .unwrap();
    assert!(
        q2["username"].is_null(),
        "a forged proof shows no @name: {q2}"
    );
    // Unknown names
    let out = c.owner(&["add", "@nobody_here"]);
    assert_eq!(last_json(&out.stdout)["error"], "not_found");
    // Accept Bob: an ordinary contact that shows his name
    let id = requests(a)
        .into_iter()
        .find(|q| q["username"] == "bob_builder")
        .unwrap()["id"]
        .as_str()
        .unwrap()
        .to_string();
    a.owner_json(&["requests", "accept", &id]);
    until("bob is accepted", || {
        (facts(b, "@alice_liddell").0 == "active").then_some(Value::Null)
    });
    // Hide: no longer found
    let v = a.json(&["username", "hide"]);
    assert_eq!(v["state"], "hidden", "{v}");
    let out = c.owner(&["add", "alice_liddell"]);
    assert_eq!(last_json(&out.stdout)["error"], "not_found");
    let v = a.json(&["username", "remove"]);
    assert_eq!(v["state"], "none", "{v}");
    assert!(v["held_until_ms"].as_u64().is_some(), "{v}");
}

/// CONTACTS §6.2 with the window's addressing: a text to the person added by `@name` is held like an unaddressed one
/// (three go with a live request, the rest wait), never refused, and the waiting ones show in the adder's history as
/// `waiting`.
#[test]
fn person_addressed_text_waits_like_plain_text() {
    let relay = LocalRelay::start();
    let dir = DirServer::start();
    let root = tempfile::tempdir().unwrap();
    let net = Net::LocalRelay(relay.url.clone());
    let d = dir_args(&dir);
    let ns = nodes(root.path(), &net, &[("alice", &d), ("bob", &d)]);
    let (a, b) = (&ns[0], &ns[1]);
    let (id, bob) = name_request(a, b, 2);
    let mut statuses = Vec::new();
    for i in 1..=5 {
        let r = b.json(&["send", "--to", "person", "alice", &format!("to you {i}")]);
        statuses.push(r["status"].as_str().unwrap().to_string());
    }
    assert!(statuses[3..].iter().all(|s| s == "waiting"), "{statuses:?}");
    until("three kept", || {
        let q = requests(a).into_iter().find(|q| q["id"] == id.as_str())?;
        (q["messages"] == 3).then_some(q)
    });
    let h = b.json(&["history", "alice"]);
    let waiting: Vec<&Value> = h["messages"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|m| m["status"] == "waiting")
        .collect();
    assert_eq!(waiting.len(), 2, "{h}");
    assert!(
        waiting[0]["id"].as_str().unwrap().starts_with("waiting-"),
        "{h}"
    );
    a.owner_json(&["requests", "accept", &id]);
    until("all five arrive once", || {
        (texts(a, &bob, "in").len() == 5).then_some(Value::Null)
    });
    std::thread::sleep(std::time::Duration::from_secs(1));
    assert_eq!(texts(a, &bob, "in").len(), 5);
    let h = b.json(&["history", "alice"]);
    assert!(
        h["messages"]
            .as_array()
            .unwrap()
            .iter()
            .all(|m| m["status"] != "waiting"),
        "{h}"
    );
}

/// CONTACTS §4.1, §6.2: the adder writes to a pending contact by its ID, reads those messages as its history, and
/// they move into the link's history once paired; the inviter of the link added the contact at once (D-206) and shows
/// them once.
#[test]
fn messages_to_a_pending_contact_arrive_once() {
    let relay = LocalRelay::start();
    let root = tempfile::tempdir().unwrap();
    let net = Net::LocalRelay(relay.url.clone());
    let mut ns = nodes(
        root.path(),
        &net,
        &[
            ("alice", &[]),
            ("bob", &["--test-contacts-retry-ms", "500"]),
        ],
    );
    let (_, link) = invite_kind(&ns[0], "link", 3, "bob");
    ns[0].stop();
    let b = &ns[1];
    let mut cmd = b.cmd();
    cmd.args([
        "--json",
        "join",
        &link,
        "--trust",
        "2",
        "--label",
        "alice",
        "--name",
        "Bob",
        "--connect-timeout",
        "3s",
        "--password-stdin",
    ]);
    let mut p = Proc::spawn(cmd);
    p.write_line(&b.password);
    let (code, r) = p.finish(T);
    assert_eq!((code, r["type"].as_str()), (0, Some("pending")), "{r}");
    let pid = r["id"].as_str().unwrap().to_string();
    for t in ["first", "second"] {
        let w = b.json(&["send", &pid, t]);
        assert_eq!(w["status"], "waiting", "{w}");
    }
    let h = b.json(&["history", &pid]);
    assert_eq!(h["contact"], "alice", "{h}");
    let got: Vec<&str> = h["messages"]
        .as_array()
        .unwrap()
        .iter()
        .map(|m| m["text"].as_str().unwrap())
        .collect();
    assert_eq!(got, ["first", "second"], "{h}");
    ns[0].start();
    ns[0].unlock();
    let (a, b) = (&ns[0], &ns[1]);
    // The adder's chat now holds them as sent messages of the link
    until("moved into the link's history", || {
        (texts(b, "alice", "out") == ["first", "second"]).then_some(Value::Null)
    });
    until("both messages in alice's chat", || {
        (texts(a, "bob", "in").len() == 2).then_some(Value::Null)
    });
    assert!(requests(a).is_empty());
    std::thread::sleep(std::time::Duration::from_secs(2));
    assert_eq!(
        texts(a, "bob", "in"),
        ["first", "second"],
        "in the chat once"
    );
    assert_eq!(texts(b, "alice", "out"), ["first", "second"]);
}

/// A pending contact can be cancelled: it stops trying, its messages go, and the inviter never sees a request.
#[test]
fn a_pending_contact_can_be_cancelled() {
    let relay = LocalRelay::start();
    let root = tempfile::tempdir().unwrap();
    let net = Net::LocalRelay(relay.url.clone());
    let mut ns = nodes(
        root.path(),
        &net,
        &[
            ("alice", &[]),
            ("bob", &["--test-contacts-retry-ms", "500"]),
        ],
    );
    let (_, link) = invite_kind(&ns[0], "link", 3, "bob");
    ns[0].stop();
    let b = &ns[1];
    let mut cmd = b.cmd();
    cmd.args([
        "--json",
        "join",
        &link,
        "--trust",
        "2",
        "--label",
        "alice",
        "--connect-timeout",
        "3s",
        "--password-stdin",
    ]);
    let mut p = Proc::spawn(cmd);
    p.write_line(&b.password);
    let (_, r) = p.finish(T);
    let pid = r["id"].as_str().unwrap().to_string();
    b.json(&["send", &pid, "never sent"]);
    let v = b.json(&["pending", "cancel", &pid]);
    assert!(v["pending"].is_null(), "{v}");
    let out = b.x(&["--json", "history", &pid]);
    assert_eq!(last_json(&out.stdout)["error"], "not_found");
    ns[0].start();
    ns[0].unlock();
    std::thread::sleep(std::time::Duration::from_secs(4));
    assert!(requests(&ns[0]).is_empty());
    assert!(ns[1].contacts().is_empty());
}

/// D-193 (the owner's report: "Message requests · 2" while both people were already contacts): two people who add
/// each other by @name keep ONE link; the second add accepts the waiting request instead of making a new link, and
/// neither side is left with a request from a contact.
#[test]
fn two_people_who_add_each_other_keep_one_link_and_no_request() {
    let relay = LocalRelay::start();
    let dir = DirServer::start();
    let root = tempfile::tempdir().unwrap();
    let net = Net::LocalRelay(relay.url.clone());
    let d = [
        "--test-mailbox-http",
        "--directory",
        dir.url.as_str(),
        "--test-contacts-retry-ms",
        "200",
    ];
    let ns = nodes(root.path(), &net, &[("alice", &d), ("bob", &d)]);
    let (a, b) = (&ns[0], &ns[1]);
    a.json(&["username", "set", "alice_liddell"]);
    b.json(&["username", "set", "bob_builder"]);
    // Bob adds Alice: a request at Alice with Bob's proven name
    b.owner_json(&["add", "@alice_liddell", "--name", "Bob"]);
    until("Bob's request at Alice, proven", || {
        requests(a)
            .into_iter()
            .find(|q| q["username"] == "bob_builder")
    });
    // Alice adds Bob too, as people do: his request is accepted, no second link
    let v = a.owner_json(&["add", "@bob_builder", "--name", "Alice"]);
    assert_eq!(v["type"], "linked", "{v}");
    until("one active contact on each side", || {
        let ca = a.contacts();
        let cb = b.contacts();
        (ca.len() == 1 && cb.len() == 1 && ca[0]["state"] == "active" && cb[0]["state"] == "active")
            .then_some(Value::Null)
    });
    assert!(requests(a).is_empty() && requests(b).is_empty());
    // And again later: adding someone who is a contact gives the contact back
    let again = b.owner_json(&["add", "@alice_liddell", "--name", "Bob"]);
    assert_eq!(again["link_id"], b.contacts()[0]["link_id"], "{again}");
    assert_eq!(b.contacts().len(), 1);
}

/// One owner request (x-control/9) on a fresh connection with a held session: the final line, `{ok}` or `{err}`.
fn owner_req(n: &Node, req: serde_json::Value) -> Value {
    use std::io::{BufRead, BufReader, Write};
    let held = n.held_session();
    let mut s = std::os::unix::net::UnixStream::connect(n.dir.join("antennad.sock")).unwrap();
    let hello = serde_json::json!({"hello": {"proto": "x-control/9", "role": "owner", "session": held.token}});
    writeln!(s, "{hello}").unwrap();
    writeln!(s, "{}", serde_json::json!({ "req": req })).unwrap();
    for l in BufReader::new(s.try_clone().unwrap()).lines() {
        let v: Value = serde_json::from_str(&l.unwrap()).unwrap();
        if v.get("ok").is_some() || v.get("err").is_some() {
            drop(held);
            return v;
        }
    }
    panic!("no reply");
}

fn lookup(n: &Node, name: &str) -> Value {
    owner_req(
        n,
        serde_json::json!({"cmd": "username_lookup", "username": name}),
    )
}

/// `username_lookup` (D-204): an @name is found or not before anyone is added, in canonical form; looking up sends the
/// person nothing; the person already here comes back by link without asking the directory (D-193); the own name is
/// said; a directory that cannot be reached is an error, never "no one has it".
#[test]
fn a_name_is_looked_up_before_adding_and_a_contact_comes_back_by_link() {
    let relay = LocalRelay::start();
    let dir = DirServer::start();
    let root = tempfile::tempdir().unwrap();
    let net = Net::LocalRelay(relay.url.clone());
    let d = ["--test-mailbox-http", "--directory", dir.url.as_str()];
    let ns = nodes(root.path(), &net, &[("alice", &d), ("bob", &d)]);
    let (a, b) = (&ns[0], &ns[1]);
    a.json(&["username", "set", "Alice_Liddell"]);
    b.json(&["username", "set", "bob_builder"]);

    let v = lookup(b, "@Alice_Liddell");
    assert_eq!(v["ok"]["type"], "username_lookup", "{v}");
    assert_eq!(
        (v["ok"]["username"].as_str(), v["ok"]["found"].as_bool()),
        (Some("alice_liddell"), Some(true)),
        "{v}"
    );
    assert!(
        v["ok"]["link_id"].is_null() && v["ok"]["own"].is_null(),
        "{v}"
    );
    let v = lookup(b, "nobody_here");
    assert_eq!(v["ok"]["found"], false, "{v}");
    assert_eq!(lookup(b, "x")["err"]["code"], "bad_name");
    let v = lookup(b, "BOB_builder");
    assert_eq!(
        (v["ok"]["found"].as_bool(), v["ok"]["own"].as_bool()),
        (Some(true), Some(true)),
        "{v}"
    );
    // Looking up is not adding: nothing reached Alice
    std::thread::sleep(std::time::Duration::from_secs(2));
    assert!(requests(a).is_empty(), "a lookup sends nothing");
    assert!(b.contacts().is_empty());

    let added = b.owner_json(&["add", "@alice_liddell", "--name", "Bob"]);
    assert_eq!(added["type"], "linked", "{added}");
    // The directory goes away: the person already here still comes back, from this node's own store
    drop(dir);
    let v = lookup(b, "alice_liddell");
    assert_eq!(
        (v["ok"]["found"].as_bool(), v["ok"]["link_id"].as_str()),
        (Some(true), added["link_id"].as_str()),
        "{v}"
    );
    let v = lookup(b, "sam_lee_01");
    assert_eq!(
        v["err"]["code"], "directory_unreachable",
        "not \"no one has it\": {v}"
    );
}

/// `username_lookup` until `ok` satisfies `f` (the profile goes to the directory in the background), at most 30 s.
fn lookup_until(n: &Node, name: &str, what: &str, f: impl Fn(&Value) -> bool) -> Value {
    let end = std::time::Instant::now() + std::time::Duration::from_secs(30);
    loop {
        let v = lookup(n, name);
        if f(&v["ok"]) {
            return v["ok"].clone();
        }
        assert!(std::time::Instant::now() < end, "{what}: {v}");
        std::thread::sleep(std::time::Duration::from_millis(800));
    }
}

/// A 600×400 PNG with a text chunk: the picture must come out of the directory without it.
fn png_with_text(dir: &std::path::Path) -> std::path::PathBuf {
    let (w, h) = (600u32, 400u32);
    let mut px = Vec::with_capacity((w * h * 3) as usize);
    for y in 0..h {
        for x in 0..w {
            px.extend_from_slice(&[(x * 255 / w) as u8, (y * 255 / h) as u8, 90]);
        }
    }
    let mut out = Vec::new();
    {
        let mut enc = png::Encoder::new(&mut out, w, h);
        enc.set_color(png::ColorType::Rgb);
        enc.set_depth(png::BitDepth::Eight);
        enc.add_text_chunk("Comment".into(), "SECRET-PLACE 48.85N".into())
            .unwrap();
        let mut wr = enc.write_header().unwrap();
        wr.write_image_data(&px).unwrap();
    }
    let path = dir.join("me.png");
    std::fs::write(&path, &out).unwrap();
    path
}

/// The directory profile (D-207): someone who looks an @name up sees the owner's own name and picture before adding
/// them, a photo only as the looking node made it again; a change of name or picture follows; turned off, the profile
/// is taken down and the name is still found; looking up sends the owner nothing.
#[test]
fn a_name_shows_its_owners_name_and_picture_unless_turned_off() {
    let relay = LocalRelay::start();
    let dir = DirServer::start();
    let root = tempfile::tempdir().unwrap();
    let net = Net::LocalRelay(relay.url.clone());
    let d = ["--test-mailbox-http", "--directory", dir.url.as_str()];
    let ns = nodes(root.path(), &net, &[("alice", &d), ("bob", &d)]);
    let (a, b) = (&ns[0], &ns[1]);
    let v = owner_req(
        a,
        serde_json::json!({"cmd": "profile_name_set", "name": "Alice Liddell"}),
    );
    assert!(v["ok"].is_object(), "{v}");
    a.json(&["picture", "set", "set1/fox"]);
    let v = a.json(&["username", "set", "Alice_Liddell"]);
    assert_eq!(v["profile_shared"], true, "on by default: {v}");

    let ok = lookup_until(b, "@alice_liddell", "the name and the drawn picture", |o| {
        o["display"] == "Alice Liddell" && o["drawn"] == "set1/fox"
    });
    assert_eq!(
        (ok["found"].as_bool(), ok["kind"].as_str()),
        (Some(true), Some("person")),
        "{ok}"
    );
    assert!(
        ok["picture_base64"].is_null() && ok["link_id"].is_null(),
        "{ok}"
    );

    // A photo replaces the drawn picture; Bob's daemon hands over only the JPEG it made from the pixels
    let photo = png_with_text(root.path());
    a.json(&["picture", "photo", photo.to_str().unwrap()]);
    let ok = lookup_until(b, "alice_liddell", "the photo", |o| {
        o["picture_base64"].is_string()
    });
    assert!(ok["drawn"].is_null(), "{ok}");
    let jpeg = data_encoding::BASE64
        .decode(ok["picture_base64"].as_str().unwrap().as_bytes())
        .unwrap();
    assert_eq!(&jpeg[..3], &[0xff, 0xd8, 0xff], "a JPEG");
    assert!(!jpeg.windows(6).any(|w| w == b"SECRET"), "no metadata text");
    assert!(jpeg.len() <= 64 * 1024, "{}", jpeg.len());

    // A new name follows
    owner_req(
        a,
        serde_json::json!({"cmd": "profile_name_set", "name": "Alice L."}),
    );
    lookup_until(b, "alice_liddell", "the new name", |o| {
        o["display"] == "Alice L."
    });

    // Off: taken down at once; the name is still found, as its @name only
    let v = owner_req(
        a,
        serde_json::json!({"cmd": "username_profile", "shared": false}),
    );
    assert_eq!(
        (
            v["ok"]["type"].as_str(),
            v["ok"]["profile_shared"].as_bool()
        ),
        (Some("username"), Some(false)),
        "{v}"
    );
    let ok = lookup(b, "alice_liddell")["ok"].clone();
    assert_eq!(ok["found"], true, "{ok}");
    for f in ["display", "kind", "drawn", "picture_base64"] {
        assert!(ok[f].is_null(), "{f}: {ok}");
    }
    assert_eq!(a.json(&["username"])["profile_shared"], false);
    // On again: back
    let v = a.json(&["username", "profile", "on"]);
    assert_eq!(v["profile_shared"], true, "{v}");
    lookup_until(b, "alice_liddell", "the profile back", |o| {
        o["display"] == "Alice L."
    });
    assert!(requests(a).is_empty(), "a lookup sends nothing");
}

/// `antenna invite --kind qr --short --detach`: the invite's ID, its whole link and the short code's text.
fn invite_short(a: &Node, label: &str) -> (String, String, String) {
    let v = a.owner_json(&[
        "invite", "--detach", "--kind", "qr", "--short", "--trust", "3", "--label", label,
    ]);
    assert_eq!(v["type"], "invite_created", "{v}");
    let s = |k: &str| v[k].as_str().unwrap_or_default().to_string();
    (s("id"), s("link"), s("qr"))
}

/// A closed loopback port as a directory URL: nothing answers there.
fn closed_directory() -> String {
    let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let a = l.local_addr().unwrap();
    drop(l);
    format!("http://{a}/dir/v1/")
}

/// One plain HTTP/1.1 exchange on loopback: the answer's status and body.
fn http(addr: &str, req: &str) -> (u16, Vec<u8>) {
    use std::io::{Read, Write};
    let mut s = std::net::TcpStream::connect(addr).unwrap();
    s.write_all(req.as_bytes()).unwrap();
    let mut all = Vec::new();
    s.read_to_end(&mut all).unwrap();
    let split = all.windows(4).position(|w| w == b"\r\n\r\n").unwrap();
    let head = String::from_utf8_lossy(&all[..split]).to_string();
    let status = head.split(' ').nth(1).unwrap().parse().unwrap();
    (status, all[split + 4..].to_vec())
}

/// What the honest directory serves for a short code: the signed record's bytes.
fn record_of(dir: &DirServer, qr: &str) -> Vec<u8> {
    let short =
        antenna_proto::short_invite::ShortLink::parse_body(qr.split_once('#').unwrap().1).unwrap();
    let host = &dir.url["http://".len()..dir.url.len() - "/dir/v1/".len()];
    let id = antenna_proto::short_invite::id_text(&short.id);
    let (status, body) = http(
        host,
        &format!("GET /dir/v1/qr/{id} HTTP/1.1\r\nhost: {host}\r\nconnection: close\r\n\r\n"),
    );
    assert_eq!(status, 200);
    body
}

/// A directory that lies: every request gets the same `200` answer, whatever was asked.
struct LyingDirectory {
    url: String,
    stop: std::sync::Arc<std::sync::atomic::AtomicBool>,
    thread: Option<std::thread::JoinHandle<()>>,
}

impl LyingDirectory {
    fn start(body: Vec<u8>) -> Self {
        use std::io::{Read, Write};
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        l.set_nonblocking(true).unwrap();
        let url = format!("http://{}/dir/v1/", l.local_addr().unwrap());
        let stop = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        let st = stop.clone();
        let thread = std::thread::spawn(move || {
            while !st.load(std::sync::atomic::Ordering::Relaxed) {
                let Ok((mut s, _)) = l.accept() else {
                    std::thread::sleep(std::time::Duration::from_millis(20));
                    continue;
                };
                let _ = s.set_nonblocking(false);
                let _ = s.set_read_timeout(Some(std::time::Duration::from_secs(5)));
                let mut req = Vec::new();
                let mut buf = [0u8; 1024];
                while !req.windows(4).any(|w| w == b"\r\n\r\n") {
                    match s.read(&mut buf) {
                        Ok(0) | Err(_) => break,
                        Ok(n) => req.extend_from_slice(&buf[..n]),
                    }
                }
                let head = format!(
                    "HTTP/1.1 200 OK\r\ncontent-type: application/cbor\r\ncontent-length: {}\r\nconnection: close\r\n\r\n",
                    body.len()
                );
                let _ = s.write_all(head.as_bytes());
                let _ = s.write_all(&body);
            }
        });
        Self {
            url,
            stop,
            thread: Some(thread),
        }
    }
}

impl Drop for LyingDirectory {
    fn drop(&mut self) {
        self.stop.store(true, std::sync::atomic::Ordering::Relaxed);
        if let Some(t) = self.thread.take() {
            let _ = t.join();
        }
    }
}

/// The short code with one character of its fingerprint `F` changed (still valid base32).
fn tampered(qr: &str) -> String {
    let mut c: Vec<char> = qr.chars().collect();
    let i = c.len() - 3;
    c[i] = if c[i] == 'A' { 'B' } else { 'A' };
    c.into_iter().collect()
}

/// PROTOCOL §29.9 (D-192): a `qr` invite as a short code of 78 characters (version 6 at level H). Scanned through
/// the directory it pairs exactly like the whole link, verified on both sides; a directory that cannot be reached, a
/// code it has no record for, a record of another invite and a code whose fingerprint was changed are each refused
/// before anything is contacted: no contact, no pending contact, the invite untouched.
#[test]
fn a_short_qr_code_pairs_verified_and_refuses_what_does_not_match() {
    let relay = LocalRelay::start();
    let dir = DirServer::start();
    let root = tempfile::tempdir().unwrap();
    let net = Net::LocalRelay(relay.url.clone());
    let d = ["--test-mailbox-http", "--directory", dir.url.as_str()];
    let closed = closed_directory();
    let gone = ["--test-mailbox-http", "--directory", closed.as_str()];
    let ns = nodes(
        root.path(),
        &net,
        &[("alice", &d), ("bob", &d), ("carol", &gone)],
    );
    let (a, b, c) = (&ns[0], &ns[1], &ns[2]);
    let (id, link, qr) = invite_short(a, "bob");
    assert_eq!(qr.len(), 78, "{qr}");
    assert!(qr.starts_with("HTTPS://ANTENNA.CONTACT/#"), "{qr}");
    assert!(link.starts_with("https://antenna.contact/#") && link.len() > 150);
    // A `qr` invite without --short has no short code, and a link invite cannot have one
    let (_, _, none) = invite_kind_short_free(a);
    assert!(none.is_empty());
    let out = a.owner(&["invite", "--detach", "--kind", "link", "--short"]);
    assert_eq!(last_json(&out.stdout)["error"], "bad_request", "{out:?}");

    // No way to the directory: refused in words, never paired unverified
    let (code, r) = join_with(c, &qr, 3, "alice", &["--scanned"]);
    assert_ne!(code, 0);
    assert_eq!(r["error"], "qr_unreachable", "{r}");
    assert!(c.contacts().is_empty());
    // A code the directory has no record of
    let (code, r) = join_with(b, &tampered(&qr), 3, "alice", &["--scanned"]);
    assert_ne!(code, 0);
    assert_eq!(r["error"], "qr_expired", "{r}");

    // Directories that lie, each to a node of its own
    let (_, _, other) = invite_short(a, "other");
    let swap = LyingDirectory::start(record_of(&dir, &other));
    let real = LyingDirectory::start(record_of(&dir, &qr));
    let swap_args = ["--test-mailbox-http", "--directory", swap.url.as_str()];
    let real_args = ["--test-mailbox-http", "--directory", real.url.as_str()];
    let root2 = tempfile::tempdir().unwrap();
    let liars = nodes(
        root2.path(),
        &net,
        &[("dave", &swap_args), ("erin", &real_args)],
    );
    // The record of another invite (another key, honestly signed) for this code
    let (_, r) = join_with(&liars[0], &qr, 3, "alice", &["--scanned"]);
    assert_eq!(r["error"], "qr_mismatch", "{r}");
    assert!(liars[0].contacts().is_empty());
    // A changed fingerprint answered with the real record
    let (_, r) = join_with(&liars[1], &tampered(&qr), 3, "alice", &["--scanned"]);
    assert_eq!(r["error"], "qr_mismatch", "{r}");
    assert!(liars[1].contacts().is_empty());

    // Nothing reached the invite
    let inv = a.json(&["pairing"])["invites"]
        .as_array()
        .unwrap()
        .iter()
        .find(|i| i["id"] == id.as_str())
        .cloned()
        .unwrap();
    assert_eq!(
        (inv["phase"].as_str(), inv["attempts"].as_u64()),
        (Some("waiting"), Some(0)),
        "{inv}"
    );

    // The real code through the honest directory: added at once and verified on both sides, as with the whole link
    let (code, r) = join_with(b, &qr, 3, "alice", &["--scanned"]);
    assert_eq!(code, 0, "{r}");
    assert_eq!(r["verified"], true, "{r}");
    assert_eq!(invite_outcome(a, &id)["phase"], "linked");
    assert_eq!(facts(a, "bob"), ("active".into(), true, "qr".into()));
    let (_, verified, via) = facts(b, "alice");
    assert_eq!((verified, via.as_str()), (true, "qr"));
    // Used: the same code again finds the invite burned (its record may still be served until it expires)
    let (code, r) = join_with(&liars[1], &qr, 3, "alice2", &["--scanned"]);
    assert_ne!(code, 0, "{r}");
    assert!(liars[1].contacts().is_empty());
}

/// A `qr` invite made without `--short`: no short code.
fn invite_kind_short_free(a: &Node) -> (String, String, String) {
    let v = a.owner_json(&[
        "invite", "--detach", "--kind", "qr", "--trust", "3", "--label", "plain",
    ]);
    let s = |k: &str| v[k].as_str().unwrap_or_default().to_string();
    (s("id"), s("link"), s("qr"))
}

/// A report through Support: a new contact's picture showed only after the app was opened again. The picture is
/// refused while the link is a request (CONTACTS §6.2), so both sides send it again the moment the request is
/// accepted, as they do the name.
#[test]
fn pictures_come_when_a_request_is_accepted() {
    let relay = LocalRelay::start();
    let dir = DirServer::start();
    let root = tempfile::tempdir().unwrap();
    let net = Net::LocalRelay(relay.url.clone());
    let d = dir_args(&dir);
    let ns = nodes(root.path(), &net, &[("alice", &d), ("bob", &d)]);
    let (a, b) = (&ns[0], &ns[1]);
    a.json(&["picture", "set", "set1/fox"]);
    b.json(&["picture", "set", "set1/owl"]);
    let (id, bob) = name_request(a, b, 3);
    a.owner_json(&["requests", "accept", &id, "--trust", "3"]);
    let drawn = |n: &Node, contact: &str| -> Option<Value> {
        n.json(&["picture"])["pictures"]
            .as_array()?
            .iter()
            .find(|p| p["contact"] == contact && p["agent"].is_null())
            .map(|p| p["drawn"].clone())
    };
    until("alice's fox at bob", || {
        drawn(b, "alice").filter(|d| d == "set1/fox")
    });
    until("bob's owl at alice", || {
        drawn(a, &bob).filter(|d| d == "set1/owl")
    });
}

/// One owner request (x-control/9) on a fresh connection, with a held session or without one: the final line.
fn owner_line(n: &Node, with_session: bool, req: Value) -> Value {
    use std::io::{BufRead, BufReader, Write};
    let held = with_session.then(|| n.held_session());
    let mut s = std::os::unix::net::UnixStream::connect(n.dir.join("antennad.sock")).unwrap();
    let hello = match &held {
        Some(h) => {
            serde_json::json!({"hello": {"proto": "x-control/9", "role": "owner", "session": h.token}})
        }
        None => serde_json::json!({"hello": {"proto": "x-control/9", "role": "owner"}}),
    };
    writeln!(s, "{hello}").unwrap();
    writeln!(s, "{}", serde_json::json!({ "req": req })).unwrap();
    for l in BufReader::new(s.try_clone().unwrap()).lines() {
        let v: Value = serde_json::from_str(&l.unwrap()).unwrap();
        if v.get("ok").is_some() || v.get("err").is_some() {
            return v;
        }
    }
    panic!("no reply");
}

/// The agent catalog (CONTROL §48, D-205): the daemon fetches it from its own directory; an agent of it is added by
/// `@name` at level 2 or lower within an owner session with no password, and the assistant factory too; a name that is
/// not in the catalog, a higher level, or no session still take the password.
#[test]
fn catalog_agents_are_added_without_a_password() {
    let relay = LocalRelay::start();
    let root = tempfile::tempdir().unwrap();
    let file = root.path().join("catalog.json");
    std::fs::write(
        &file,
        r#"{"v": 1,
            "categories": [{"id": "help", "title": {"en": "Helpers"}}],
            "agents": [{"at": "demo_helper", "category": "help", "kind": "agent", "name": {"en": "Demo helper"},
                        "line": {"en": "One plain line"}, "icon": "set1/owl"},
                       {"at": "demo_private", "category": "help", "kind": "assistant", "name": {"en": "Mine"},
                        "listed": false}],
            "assistant_factory": "demo_factory"}"#,
    )
    .unwrap();
    let dir = DirServer::with_catalog(file);
    let net = Net::LocalRelay(relay.url.clone());
    let d = ["--test-mailbox-http", "--directory", dir.url.as_str()];
    let ns = nodes(
        root.path(),
        &net,
        &[("alice", &d), ("helper", &d), ("other", &d)],
    );
    let (a, h, o) = (&ns[0], &ns[1], &ns[2]);
    h.json(&["username", "set", "demo_helper"]);
    o.json(&["username", "set", "demo_other"]);

    // The catalog as the directory serves it, for people and for scripts
    let v = a.json(&["agents", "catalog"]);
    assert_eq!(v["type"], "agent_catalog", "{v}");
    assert_eq!(v["catalog"]["agents"][0]["at"], "demo_helper", "{v}");
    assert_eq!(v["catalog"]["assistant_factory"], "demo_factory", "{v}");
    let out = a.x(&["agent", "catalog"]);
    let text = String::from_utf8_lossy(&out.stdout);
    assert!(
        text.contains("Helpers") && text.contains("@demo_helper  Demo helper: One plain line"),
        "{text}"
    );
    assert!(text.contains("[not listed]"), "{text}");

    // Not in the catalog: the password, as for any @name
    let r = owner_line(
        a,
        true,
        serde_json::json!({"cmd": "contact_add", "username": "demo_other", "trust": 2, "password": ""}),
    );
    assert_eq!(r["err"]["code"], "wrong_password", "{r}");
    assert!(a.contacts().iter().all(|c| c["username"] != "demo_other"));
    // In the catalog but at level 3: the password
    let r = owner_line(
        a,
        true,
        serde_json::json!({"cmd": "contact_add", "username": "demo_helper", "trust": 3, "password": ""}),
    );
    assert_eq!(r["err"]["code"], "wrong_password", "{r}");
    // In the catalog, but without an owner session: the password
    let r = owner_line(
        a,
        false,
        serde_json::json!({"cmd": "contact_add", "username": "demo_helper", "trust": 2, "password": ""}),
    );
    assert_eq!(r["err"]["code"], "wrong_password", "{r}");
    // In the catalog, level 2, an owner session: added with no password
    let r = owner_line(
        a,
        true,
        serde_json::json!({"cmd": "contact_add", "username": "@Demo_Helper", "trust": 2, "password": "",
            "label": "Demo helper"}),
    );
    assert_eq!(r["ok"]["type"], "linked", "{r}");
    assert_eq!(r["ok"]["state"], "requested", "{r}");
    assert_eq!(a.contact("Demo helper")["username"], "demo_helper");
    // The factory is in the catalog too: past the password, then the directory has no one by that name
    let r = owner_line(
        a,
        true,
        serde_json::json!({"cmd": "contact_add", "username": "demo_factory", "trust": 2, "password": ""}),
    );
    assert_eq!(r["err"]["code"], "not_found", "{r}");
    // A name not in the catalog with the password still works as before
    let v = a.owner_json(&["add", "@demo_other", "--name", "Alice"]);
    assert_eq!(v["state"], "requested", "{v}");
}
