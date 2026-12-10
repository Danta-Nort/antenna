// SPDX-License-Identifier: AGPL-3.0-only
//! The first message to an `@name` through the server (PROTOCOL §29.8, D-190; experimental): two real `antennad` and
//! the `antenna-server` with the mailbox and directory roles in the test process on loopback (plain HTTP only through
//! the debug-only `--test-mailbox-http`).
//!
//! The person's node is down when the adder adds its name and writes "hi": the request and the text go into the
//! name's request inbox at once, so the adder's message leaves the clock (`in_mailbox`). The person's node comes up and
//! finds them there: a message request with the adder's proven `@name` and the text. Accept answers through the
//! adder's mailbox; both sides then have the same security code, still not verified, and the chat goes on through the
//! mailboxes.
//!
//! Run: `cargo build -p antennad -p antenna-cli && cargo test -p antenna-cli --test first_message`.

// Live daemons over the control socket: on Windows the daemon does not start before W1 (D-134, WP-4, WP-5).
#![cfg(unix)]

mod common;

use std::{
    sync::mpsc,
    time::{Duration, Instant},
};

use common::*;
use serde_json::Value;

/// The server with the mailbox and directory roles, its store in a folder of its own.
struct Srv {
    url: String,
    dir: tempfile::TempDir,
    stop: Option<mpsc::Sender<()>>,
    thread: Option<std::thread::JoinHandle<()>>,
}

impl Srv {
    fn start() -> Self {
        let dir = tempfile::tempdir().unwrap();
        let data = dir.path().to_path_buf();
        let (tx, rx) = mpsc::channel();
        let (stop_tx, stop_rx) = mpsc::channel::<()>();
        let thread = std::thread::spawn(move || {
            let rt = tokio::runtime::Builder::new_multi_thread()
                .worker_threads(2)
                .enable_all()
                .build()
                .unwrap();
            rt.block_on(async move {
                let cfg = antenna_server::Config {
                    listen: "127.0.0.1:0".parse().unwrap(),
                    data_dir: Some(data),
                    directory: Some(antenna_server::directory::Options::default()),
                    ..Default::default()
                };
                let server = antenna_server::Server::start(cfg).await.unwrap();
                tx.send(server.addr()).unwrap();
                let _ = tokio::task::spawn_blocking(move || stop_rx.recv()).await;
                server.shutdown().await;
            });
        });
        let addr = rx.recv_timeout(Duration::from_secs(20)).expect("server");
        Self {
            url: format!("http://{addr}/"),
            dir,
            stop: Some(stop_tx),
            thread: Some(thread),
        }
    }

    /// The server's idle expiry of the request inboxes, as after 61 days without a read (MAILBOX §4.7): their read day
    /// moved back and the store's own sweep run over the file the server uses.
    fn expire_inboxes(&self) {
        let path = self.dir.path().join(antenna_server::STORE_FILE);
        let c = rusqlite::Connection::open(&path).unwrap();
        let moved = c
            .execute(
                "UPDATE mailbox SET read_day = read_day - 61 WHERE inbox = 1",
                [],
            )
            .unwrap();
        assert_eq!(moved, 1, "one request inbox on the server");
        drop(c);
        let today = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_secs()
            / 86_400;
        let mut store = antenna_server::store::Store::open(Some(&path)).unwrap();
        let (_, boxes) = store.gc(today, 60).unwrap();
        assert_eq!(
            boxes,
            1,
            "the request inbox, nothing else: today {today}, read days {}",
            rusqlite::Connection::open(&path)
                .unwrap()
                .query_row(
                    "SELECT COALESCE(group_concat(read_day || ':' || inbox), '') FROM mailbox",
                    [],
                    |r| r.get::<_, String>(0)
                )
                .unwrap()
        );
    }

    fn count(&self, sql: &str) -> i64 {
        let c = rusqlite::Connection::open_with_flags(
            self.dir.path().join(antenna_server::STORE_FILE),
            rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY,
        )
        .unwrap();
        c.query_row(sql, [], |r| r.get::<_, i64>(0)).unwrap()
    }
}

impl Drop for Srv {
    fn drop(&mut self) {
        if let Some(s) = self.stop.take() {
            let _ = s.send(());
        }
        if let Some(t) = self.thread.take() {
            let _ = t.join();
        }
    }
}

fn until(what: &str, mut f: impl FnMut() -> Option<Value>) -> Value {
    let t = Instant::now();
    loop {
        if let Some(v) = f() {
            return v;
        }
        assert!(t.elapsed() < T, "timed out: {what}");
        std::thread::sleep(Duration::from_millis(200));
    }
}

fn requests(n: &Node) -> Vec<Value> {
    n.json(&["requests"])["requests"]
        .as_array()
        .cloned()
        .unwrap_or_default()
}

fn history(n: &Node, contact: &str) -> Vec<Value> {
    n.json(&["history", contact])["messages"]
        .as_array()
        .cloned()
        .unwrap_or_default()
}

fn text_status(n: &Node, contact: &str, text: &str) -> Option<String> {
    history(n, contact)
        .into_iter()
        .find(|m| m["text"] == text)
        .map(|m| m["status"].as_str().unwrap_or_default().to_string())
}

/// A new contact added by @name and written to at once while the other phone sleeps (2026-12-01).
#[test]
fn the_first_message_to_a_name_waits_on_the_server_not_on_the_phone() {
    let relay = LocalRelay::start();
    let srv = Srv::start();
    let root = tempfile::tempdir().unwrap();
    let dir_url = format!("{}dir/v1/", srv.url);
    let node = |name: &str| {
        let mut n = Node::new(root.path(), name, Net::LocalRelay(relay.url.clone()));
        n.extra_args = vec![
            "--test-mailbox-http".into(),
            "--directory".into(),
            dir_url.clone(),
        ];
        n.start();
        n.init();
        n.owner_json(&["mailbox", "on", "--server", &srv.url]);
        n
    };
    let mut alice = node("alice");
    let bob = node("bob");
    alice.json(&["username", "set", "alice_liddell"]);
    bob.json(&["username", "set", "bob_builder"]);
    // Alice's card is in the directory (her inbox is on the server), then her node goes down
    until("alice's address card", || {
        (srv.count("SELECT count(*) FROM dir_card WHERE name = 'alice_liddell'") == 1)
            .then_some(Value::Null)
    });
    alice.stop();
    let inbox_before = srv.count("SELECT count(*) FROM blob");

    // Bob adds @alice_liddell and writes at once: both go into her inbox now
    let v = bob.owner_json(&["add", "@alice_liddell", "--name", "Bob"]);
    assert_eq!(v["type"], "pending", "{v}");
    // The reply is the server's tick and the text's ID in the request, not "waits for acceptance" (D-190)
    let sent = bob.send("@alice_liddell", "hi");
    assert_eq!(sent["status"], "in_mailbox", "{sent}");
    assert!(
        sent["id"]
            .as_str()
            .unwrap_or_default()
            .starts_with("request-"),
        "{sent}"
    );
    let status = until("the first text on the server", || {
        text_status(&bob, "@alice_liddell", "hi")
            .filter(|s| s == "in_mailbox")
            .map(Value::String)
    });
    assert_eq!(
        status, "in_mailbox",
        "the clock is gone while alice's node is down"
    );
    assert!(
        srv.count("SELECT count(*) FROM blob") >= inbox_before + 2,
        "the request and the text wait on the server"
    );

    // Alice's node comes up: the request is there, with Bob's proven name and the text
    alice.start();
    alice.unlock();
    let q = until("the request at alice", || {
        requests(&alice)
            .into_iter()
            .find(|q| q["username"] == "bob_builder")
    });
    assert_eq!(
        (q["name"].as_str(), q["via"].as_str()),
        (Some("Bob"), Some("username")),
        "{q}"
    );
    let id = q["id"].as_str().unwrap().to_string();
    let open = alice.json(&["requests", "open", &id]);
    let msgs: Vec<&str> = open["messages"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|m| m["text"].as_str())
        .collect();
    assert_eq!(msgs, vec!["hi"], "{open}");

    // Accept with the command the list prints: the answer goes through Bob's mailbox and makes his link
    let out = alice.x(&["requests"]);
    assert!(out.status.success(), "{out:?}");
    let listed = String::from_utf8_lossy(&out.stdout).to_string();
    let hint = listed
        .split('`')
        .find(|c| c.starts_with("antenna ") && c.contains("accept|decline|block"))
        .unwrap_or_else(|| panic!("no command in {listed:?}"));
    let mut args: Vec<&str> = hint
        .split_whitespace()
        .skip(1)
        .map(|w| {
            if w == "accept|decline|block" {
                "accept"
            } else {
                w
            }
        })
        .collect();
    assert_eq!(args.last(), Some(&id.as_str()), "{hint}");
    args.push("--password-stdin");
    let out = alice.x_stdin(&args, &format!("{}\n", alice.password));
    assert!(out.status.success(), "`{hint}` as printed: {out:?}");
    until("bob's link is made", || {
        let c = bob.contact("@alice_liddell");
        (c["state"] == "active").then_some(c)
    });
    // What the request carried goes again as the link's own message (D-206) and is delivered as one
    until("the first text delivered", || {
        text_status(&bob, "@alice_liddell", "hi")
            .filter(|s| s == "delivered")
            .map(Value::String)
    });
    // The window asks for the person chat by name: the first text is there too, once, not only in the plain history
    let chat = bob.json(&["history", "@alice_liddell", "--person"]);
    let his: Vec<&Value> = chat["messages"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|m| m["text"] == "hi")
        .collect();
    assert_eq!(his.len(), 1, "{chat}");
    assert_eq!(his[0]["status"], "delivered", "{chat}");
    let c = bob.contact("@alice_liddell");
    assert_eq!(
        c["verified"], false,
        "a key from the directory is not verified"
    );
    assert_eq!(c["via"], "username");

    // The chat goes on through the mailboxes, both ways
    let alice_label = alice
        .contacts()
        .into_iter()
        .find(|c| c["state"] == "active")
        .map(|c| c["label"].as_str().unwrap_or_default().to_string())
        .expect("bob at alice");
    bob.send("@alice_liddell", "how are you?");
    until("bob's second text at alice", || {
        history(&alice, &alice_label)
            .into_iter()
            .find(|m| m["direction"] == "in" && m["text"] == "how are you?")
    });
    alice.send(&alice_label, "fine, thanks");
    until("alice's answer at bob", || {
        history(&bob, "@alice_liddell")
            .into_iter()
            .find(|m| m["direction"] == "in" && m["text"] == "fine, thanks")
    });
    // The same security code on both sides once Bob's nonce came, and neither side verified
    let va = until("alice's code", || {
        let out = alice.x(&["--json", "verify", &alice_label, "--code"]);
        out.status
            .success()
            .then(|| last_json(&out.stdout))
            .filter(|v| v["sas"].is_string())
    });
    let vb = bob.json(&["verify", "@alice_liddell", "--code"]);
    assert_eq!(
        (&va["sas"], &va["qr"]),
        (&vb["sas"], &vb["qr"]),
        "the same TH"
    );
    assert_eq!(
        (va["verified"].as_bool(), vb["verified"].as_bool()),
        (Some(false), Some(false))
    );
}

const DEVICE_KEY: [u8; 32] = [0x5a; 32];

/// The blobs the server holds settle: no new one for a second.
fn settle(srv: &Srv) {
    let mut last = srv.count("SELECT count(*) FROM blob");
    let mut since = Instant::now();
    until("the server to settle", || {
        let n = srv.count("SELECT count(*) FROM blob");
        if n != last {
            last = n;
            since = Instant::now();
        }
        (since.elapsed() >= Duration::from_secs(1)).then_some(Value::Null)
    });
}

/// The adder's phone sleeps while the person accepts (the incident of 2026-12-02: a request to an agent accepted at
/// once, the adder's texts waiting for hours). When the phone wakes, through its Notification Service Extension
/// (`through_extension`: the extension reads the answer first and leaves it in the spool, the app processes the spool
/// when it opens) or with the app alone, the add completes, and the chat goes on through the person's mailbox (server
/// only, D-189): a text written while the person's node is down waits on the server, not on the phone.
fn the_adder_wakes_after_the_accept(through_extension: bool) {
    let relay = LocalRelay::start();
    let srv = Srv::start();
    let root = tempfile::tempdir().unwrap();
    let dir_url = format!("{}dir/v1/", srv.url);
    let node = |name: &str| {
        let mut n = Node::new(root.path(), name, Net::LocalRelay(relay.url.clone()));
        n.extra_args = vec![
            "--test-mailbox-http".into(),
            "--directory".into(),
            dir_url.clone(),
        ];
        n.start();
        n.init();
        n.owner_json(&["mailbox", "on", "--server", &srv.url]);
        n
    };
    let mut alice = node("alice");
    let mut bob = node("bob");
    alice.json(&["username", "set", "alice_liddell"]);
    bob.json(&["username", "set", "bob_builder"]);
    until("alice's address card", || {
        (srv.count("SELECT count(*) FROM dir_card WHERE name = 'alice_liddell'") == 1)
            .then_some(Value::Null)
    });

    // Bob adds her name and writes, then his phone sleeps
    let v = bob.owner_json(&["add", "@alice_liddell", "--name", "Bob"]);
    assert_eq!(v["type"], "pending", "{v}");
    assert_eq!(bob.send("@alice_liddell", "hi")["status"], "in_mailbox");
    bob.stop();
    if through_extension {
        let ks = antenna_core::keystore::read(&bob.dir).unwrap();
        let root_key = antenna_core::keystore::unlock_bytes(&ks, bob.password.as_bytes()).unwrap();
        antenna_core::keystore::slots::device_set(&bob.dir, &DEVICE_KEY, &root_key, &ks).unwrap();
    }

    // Alice accepts while Bob sleeps: her answer, and what her link sends after it, wait in Bob's mailbox
    let q = until("the request at alice", || {
        requests(&alice)
            .into_iter()
            .find(|q| q["username"] == "bob_builder")
    });
    let id = q["id"].as_str().unwrap().to_string();
    let out = alice.x_stdin(
        &["requests", "accept", &id, "--password-stdin"],
        &format!("{}\n", alice.password),
    );
    assert!(out.status.success(), "{out:?}");
    until("alice's answer in bob's mailbox", || {
        alice
            .log()
            .contains("the answer is in the adder's mailbox")
            .then_some(Value::Null)
    });
    settle(&srv);

    if through_extension {
        let cfg = antenna_core::extension::Config {
            data_dir: bob.dir.clone(),
            device_key: antenna_core::keystore::slots::DeviceKey::new(zeroize::Zeroizing::new(
                DEVICE_KEY,
            )),
            unlock_key: None,
            preview: antenna_core::extension::Preview::Content,
            deadline: Duration::from_secs(20),
            lock_wait: Duration::ZERO,
            http_loopback: true,
            crash_after_first_step: false,
        };
        match antenna_core::extension::run(&cfg) {
            antenna_core::extension::Outcome::Done(r) => {
                assert!(r.fetched >= 1, "the extension read the answer: {r:?}")
            }
            o => panic!("the extension did not run: {o:?}"),
        }
    }

    // The phone wakes: the add completes, and the first text is delivered
    bob.start();
    bob.unlock();
    until("bob's link is made", || {
        let c = bob.contact("@alice_liddell");
        (c["state"] == "active").then_some(c)
    });
    until("the first text delivered", || {
        text_status(&bob, "@alice_liddell", "hi")
            .filter(|s| s == "delivered")
            .map(Value::String)
    });
    let alice_label = alice
        .contacts()
        .into_iter()
        .find(|c| c["state"] == "active")
        .map(|c| c["label"].as_str().unwrap_or_default().to_string())
        .expect("bob at alice");
    // Bob knows Alice's mailbox: the link is server only
    until("bob to know alice's mailbox", || {
        let st = bob.json(&["mailbox"]);
        st["links"]
            .as_array()
            .unwrap()
            .iter()
            .find(|l| l["contact"] == "@alice_liddell" && l["peer_epoch"].is_u64())
            .cloned()
    });

    // Alice's node goes down; Bob's next text waits on the server, and reaches her when she is back
    alice.stop();
    bob.send("@alice_liddell", "are you there?");
    until("bob's text in alice's mailbox", || {
        text_status(&bob, "@alice_liddell", "are you there?")
            .filter(|s| s == "in_mailbox")
            .map(Value::String)
    });
    alice.start();
    alice.unlock();
    until("bob's text at alice", || {
        history(&alice, &alice_label)
            .into_iter()
            .find(|m| m["direction"] == "in" && m["text"] == "are you there?")
    });
    // And back, through Bob's mailbox of the link
    alice.send(&alice_label, "yes");
    until("alice's answer at bob", || {
        history(&bob, "@alice_liddell")
            .into_iter()
            .find(|m| m["direction"] == "in" && m["text"] == "yes")
    });
}

/// The phone's extension read the answer first; the app processes it from the spool.
#[test]
fn a_phone_finishes_the_add_from_the_answer_its_extension_read() {
    the_adder_wakes_after_the_accept(true);
}

/// The app alone reads the answer after a sleep.
#[test]
fn an_adder_offline_at_the_accept_finishes_the_add_when_it_starts() {
    the_adder_wakes_after_the_accept(false);
}

/// The new texts in the node's inbox (what an agent reads: history messages, never a request's carried texts); read
/// once, so the caller keeps what it saw.
fn inbox_texts(n: &Node) -> Vec<String> {
    n.json(&["inbox"])["messages"]
        .as_array()
        .cloned()
        .unwrap_or_default()
        .into_iter()
        .filter_map(|m| m["text"].as_str().map(str::to_string))
        .collect()
}

/// The incident of 2026-12-02: a person added an agent by `@name` from a phone; the agent's node (a service node,
/// D-180, D-185) accepted at once, and the texts the request carried never reached the agent: a request's texts were
/// kept apart from the history (only the owner's `requests open` shows them), and an agent reads the history. Every
/// text the adder writes, before and after the accept, reaches the agent's inbox as an ordinary message (D-206).
/// Negative control (seen failing once): without `carried_into_waiting` the first text never reached the inbox.
#[test]
fn every_text_to_an_agent_added_by_name_reaches_it() {
    agent_gets_every_text(&[]);
}

/// The agent's answer is lost on its way to the adder (`drop_answer`, debug builds: as if the adder's phone dropped
/// it); the adder, still pending, puts its request again with the pending contacts' backoff, the agent's node answers
/// again, and every text arrives without anyone doing anything (D-206). Negative control (seen failing once): without
/// `async_again` the adder stayed pending.
#[test]
fn a_lost_answer_heals_by_itself() {
    agent_gets_every_text(&["--test-pairing-tamper", "drop_answer"]);
}

/// The two daemons' own lines, without the test's polling.
fn logs(agent: &Node, bob: &Node) -> String {
    let tail = |n: &Node| {
        let l: Vec<String> = n
            .log()
            .lines()
            .filter(|l| !l.contains("Request::inbox") && !l.contains("Request::contacts"))
            .map(str::to_string)
            .collect();
        l[l.len().saturating_sub(60)..].join("\n")
    };
    format!("--- agent ---\n{}\n--- bob ---\n{}", tail(agent), tail(bob))
}

/// An agent (`--service-address 3`) with the name `pixel_bugs`, its node run with `agent_args` too; bob adds it by
/// name and writes before and after his link is made.
fn agent_gets_every_text(agent_args: &[&str]) {
    let relay = LocalRelay::start();
    let srv = Srv::start();
    let root = tempfile::tempdir().unwrap();
    let dir_url = format!("{}dir/v1/", srv.url);
    let node = |name: &str, service: bool| {
        let mut n = Node::new(root.path(), name, Net::LocalRelay(relay.url.clone()));
        n.extra_args = vec![
            "--test-mailbox-http".into(),
            "--directory".into(),
            dir_url.clone(),
        ];
        if service {
            n.extra_args
                .extend(["--service-address".into(), "3".into()]);
            n.extra_args
                .extend(agent_args.iter().map(|a| a.to_string()));
        }
        n.extra_args
            .extend(["--test-contacts-retry-ms".into(), "300".into()]);
        n.start();
        n.init();
        n.owner_json(&["mailbox", "on", "--server", &srv.url]);
        n
    };
    let agent = node("agent", true);
    let bob = node("bob", false);
    agent.json(&["username", "set", "pixel_bugs"]);
    until("the agent's address card", || {
        (srv.count("SELECT count(*) FROM dir_card WHERE name = 'pixel_bugs'") == 1)
            .then_some(Value::Null)
    });
    let v = bob.owner_json(&["add", "@pixel_bugs", "--name", "Bob"]);
    assert_eq!(v["type"], "pending", "{v}");
    bob.send("@pixel_bugs", "one");
    bob.send("@pixel_bugs", "two");
    let t0 = Instant::now();
    while !bob
        .contacts()
        .iter()
        .any(|c| c["label"] == "@pixel_bugs" && c["state"] == "active")
    {
        assert!(
            t0.elapsed() < T,
            "bob's link is not made\n{}",
            logs(&agent, &bob)
        );
        std::thread::sleep(Duration::from_millis(300));
    }
    bob.send("@pixel_bugs", "three");
    let mut seen: Vec<String> = vec![];
    let t0 = Instant::now();
    while !["one", "two", "three"]
        .iter()
        .all(|t| seen.iter().any(|x| x == t))
    {
        if t0.elapsed() > T {
            panic!(
                "the agent's inbox has {seen:?}\nbob's chat: {:?}\n{}",
                history(&bob, "@pixel_bugs"),
                logs(&agent, &bob)
            );
        }
        seen.extend(inbox_texts(&agent));
        std::thread::sleep(Duration::from_millis(300));
    }
    // Each once: in the agent's inbox, and in the owner's chat, where the copy the request carried went
    let label = agent
        .contacts()
        .into_iter()
        .find(|c| c["state"] == "active")
        .map(|c| c["label"].as_str().unwrap_or_default().to_string())
        .expect("bob at the agent");
    let shown = history(&agent, &label);
    for t in ["one", "two", "three"] {
        assert_eq!(seen.iter().filter(|x| *x == t).count(), 1, "{seen:?}");
        let n = shown
            .iter()
            .filter(|m| m["direction"] == "in" && m["text"] == t)
            .count();
        assert_eq!(n, 1, "{t:?} once in the chat: {shown:?}");
    }
}

/// Agents receive at once (D-206): every mailbox of an agent's node is in an open long poll at the same time, so a
/// message from any contact wakes it within the server's latency. The node polls one mailbox per `get` here
/// (`--test-mailbox-get-boxes 1`, debug builds: narrower than a release's 64) and has three on the server (its request
/// inbox and two contacts' links): before, one poll took turns over them and a message to another mailbox waited for
/// the end of the poll (up to 25 s). Negative control (seen failing once): with `POLLS` at 1 a contact's message took
/// more than the bound below.
#[test]
fn an_agent_hears_every_contact_at_once() {
    let relay = LocalRelay::start();
    let srv = Srv::start();
    let root = tempfile::tempdir().unwrap();
    let dir_url = format!("{}dir/v1/", srv.url);
    let node = |name: &str, agent: bool| {
        let mut n = Node::new(root.path(), name, Net::LocalRelay(relay.url.clone()));
        n.extra_args = vec![
            "--test-mailbox-http".into(),
            "--directory".into(),
            dir_url.clone(),
        ];
        if agent {
            n.extra_args.extend(
                ["--service-address", "3", "--test-mailbox-get-boxes", "1"].map(String::from),
            );
        }
        n.start();
        n.init();
        n.owner_json(&["mailbox", "on", "--server", &srv.url]);
        n
    };
    let agent = node("agent", true);
    agent.json(&["username", "set", "pixel_bugs"]);
    until("the agent's address card", || {
        (srv.count("SELECT count(*) FROM dir_card WHERE name = 'pixel_bugs'") == 1)
            .then_some(Value::Null)
    });
    let people = [node("bob", false), node("carol", false)];
    for p in &people {
        p.owner_json(&["add", "@pixel_bugs", "--name", &p.name]);
        until("the link is made", || {
            p.contacts()
                .into_iter()
                .find(|c| c["label"] == "@pixel_bugs" && c["state"] == "active")
        });
    }
    // Both links settle (announcements, summaries), and the agent's inbox is read
    std::thread::sleep(Duration::from_secs(3));
    inbox_texts(&agent);
    for round in 0..2 {
        for p in &people {
            let text = format!("from {} {round}", p.name);
            let wait = agent
                .cmd()
                .args(["--json", "inbox", "--wait", "--timeout", "30s"])
                .stdout(std::process::Stdio::piped())
                .spawn()
                .unwrap();
            // The waiting `inbox` is in place (it only watches the history; the mailbox reader runs anyway)
            std::thread::sleep(Duration::from_millis(500));
            let t = Instant::now();
            p.send("@pixel_bugs", &text);
            let out = wait.wait_with_output().unwrap();
            let took = t.elapsed();
            let got = String::from_utf8_lossy(&out.stdout).to_string();
            assert!(got.contains(&text), "{text:?} in {got}");
            eprintln!("send → the agent's inbox: {:?} ({text})", took);
            assert!(
                took < Duration::from_secs(5),
                "{text:?} took {took:?}: a mailbox waited for another one's poll"
            );
        }
    }
}

/// A node of the test's server: relay, directory and mailbox; `service` makes it an agent (`--service-address 3`).
fn srv_node(
    root: &std::path::Path,
    relay: &LocalRelay,
    srv: &Srv,
    name: &str,
    service: bool,
) -> Node {
    let mut n = Node::new(root, name, Net::LocalRelay(relay.url.clone()));
    n.extra_args = vec![
        "--test-mailbox-http".into(),
        "--directory".into(),
        format!("{}dir/v1/", srv.url),
        "--test-contacts-retry-ms".into(),
        "300".into(),
    ];
    if service {
        n.extra_args
            .extend(["--service-address".into(), "3".into()]);
    }
    n.start();
    n.init();
    n.owner_json(&["mailbox", "on", "--server", &srv.url]);
    n
}

/// D-206 (agents and service accounts have no requests): a person adds an agent by its `@name` and the contact is
/// active at once on both sides. The agent's node accepts the request as soon as it reads it, so its owner is never
/// told of a request (no `contact_request` event, nothing left in `requests`), and the adder's link is made within
/// seconds without anyone doing anything.
#[test]
fn an_agent_added_by_name_is_a_contact_at_once_and_never_a_request() {
    let relay = LocalRelay::start();
    let srv = Srv::start();
    let root = tempfile::tempdir().unwrap();
    let agent = srv_node(root.path(), &relay, &srv, "agent", true);
    let bob = srv_node(root.path(), &relay, &srv, "bob", false);
    agent.json(&["username", "set", "pixel_bugs"]);
    until("the agent's address card", || {
        (srv.count("SELECT count(*) FROM dir_card WHERE name = 'pixel_bugs'") == 1)
            .then_some(Value::Null)
    });
    let mut events = Proc::spawn({
        let mut c = agent.cmd();
        c.args(["--json", "events"]);
        c
    });
    events.event("subscribed", T);
    let t0 = Instant::now();
    let v = bob.owner_json(&["add", "@pixel_bugs", "--name", "Bob"]);
    assert_eq!(v["type"], "pending", "{v}");
    // The agent may answer before this text is sealed into the request (loopback: well under a second); the text then
    // goes as the link's first message instead. Either way it leaves at once
    let sent = bob.send("@pixel_bugs", "hi agent");
    assert!(
        matches!(
            sent["status"].as_str(),
            Some("in_mailbox" | "waiting" | "delivered")
        ),
        "{sent}"
    );
    until("bob's contact active", || {
        bob.contacts()
            .into_iter()
            .find(|c| c["label"] == "@pixel_bugs" && c["state"] == "active")
    });
    let took = t0.elapsed();
    eprintln!("add @agent → active on the adder: {took:?}");
    assert!(took < Duration::from_secs(10), "{took:?}");
    events.wait_for("the agent's contact active", T, |v| {
        v["kind"] == "contact_state" && v["state"] == "active"
    });
    let c = agent.contacts();
    assert_eq!(c.len(), 1, "{c:?}");
    assert_eq!(c[0]["state"], "active", "{c:?}");
    assert!(requests(&agent).is_empty());
    until("the text in the agent's inbox", || {
        inbox_texts(&agent)
            .into_iter()
            .find(|t| t == "hi agent")
            .map(Value::String)
    });
    until("the text delivered on bob's side", || {
        text_status(&bob, "@pixel_bugs", "hi agent")
            .filter(|s| s == "delivered")
            .map(Value::String)
    });
    assert!(
        !events.seen.iter().any(|v| v["kind"] == "contact_request"),
        "the agent's owner was told of a request: {:?}",
        events.seen
    );
}

/// D-206 as read for an agent that adds a person: the agent never waits (its texts go into the person's request inbox
/// at once, `in_mailbox`) and never holds a request itself; the person still gets a message request, because consent
/// to an unknown sender is the person's, and "I am an agent" is the sender's own word, which no node can check. Once
/// the person accepts, the texts are an ordinary chat on both sides.
#[test]
fn an_agent_that_adds_a_person_never_waits_and_the_person_still_decides() {
    let relay = LocalRelay::start();
    let srv = Srv::start();
    let root = tempfile::tempdir().unwrap();
    let agent = srv_node(root.path(), &relay, &srv, "agent", true);
    let alice = srv_node(root.path(), &relay, &srv, "alice", false);
    agent.json(&["username", "set", "pixel_bugs"]);
    alice.json(&["username", "set", "alice_liddell"]);
    until("alice's address card", || {
        (srv.count("SELECT count(*) FROM dir_card WHERE name = 'alice_liddell'") == 1)
            .then_some(Value::Null)
    });
    let v = agent.owner_json(&["add", "@alice_liddell", "--name", "Pixel"]);
    assert_eq!(v["type"], "pending", "{v}");
    for t in ["one", "two"] {
        let sent = agent.send("@alice_liddell", t);
        assert_eq!(
            sent["status"], "in_mailbox",
            "the agent never waits: {sent}"
        );
    }
    let q = until("the request at alice, with the agent's proven name", || {
        requests(&alice)
            .into_iter()
            .find(|q| q["username"] == "pixel_bugs" && q["messages"] == 2)
    });
    let id = q["id"].as_str().unwrap().to_string();
    // Nothing of it in alice's chats until she decides; nothing waits as a request on the agent's side
    assert!(alice.contacts().iter().all(|c| c["state"] != "active"));
    assert!(requests(&agent).is_empty());
    let out = alice.x_stdin(
        &["requests", "accept", &id, "--password-stdin"],
        &format!("{}\n", alice.password),
    );
    assert!(out.status.success(), "{out:?}");
    until("the agent's link is made", || {
        agent
            .contacts()
            .into_iter()
            .find(|c| c["label"] == "@alice_liddell" && c["state"] == "active")
    });
    let label = alice
        .contacts()
        .into_iter()
        .find(|c| c["state"] == "active")
        .map(|c| c["label"].as_str().unwrap_or_default().to_string())
        .expect("the agent at alice");
    until("both texts once in alice's chat", || {
        let got: Vec<String> = history(&alice, &label)
            .into_iter()
            .filter(|m| m["direction"] == "in" && m["kind"] == "text")
            .filter_map(|m| m["text"].as_str().map(str::to_string))
            .collect();
        (got == ["one", "two"]).then_some(Value::Null)
    });
}

/// `add` by `@name` that waits out the inbox's per-prefix write limit (every node of the test writes from 127.0.0.1;
/// a real stranger spreads over prefixes).
fn add_name(n: &Node, name: &str, shown: &str) -> Value {
    let t = Instant::now();
    loop {
        let out = n.owner(&["add", name, "--name", shown]);
        let v = last_json(&out.stdout);
        if out.status.success() {
            return v;
        }
        assert!(
            v.to_string().contains("rate_limited") && t.elapsed() < Duration::from_secs(300),
            "add {name}: {out:?}"
        );
        std::thread::sleep(Duration::from_secs(5));
    }
}

/// CONTACTS §4.1 as amended 2026-12-05: a stranger who knows only the `@name` adds it, cancels its own pending add and
/// adds again until the requests waiting for the owner are full (each add is a fresh identity). A real person's
/// request must still reach the owner: one with a proven `@name` comes into the list past the cap at once, one
/// without a name is held back (the owner sees how many) and comes in, with its text, when the owner declines one of
/// the stranger's. Nothing that decrypts is acknowledged and dropped for the cap. Its name loses the direction
/// characters (D-185's rule). The person's node is narrowed to 3 waiting requests (`--test-max-requests`, debug
/// builds) so the run stays within the server's 10 inbox writes a minute from one address.
#[test]
fn a_stranger_cannot_crowd_out_new_message_requests() {
    let relay = LocalRelay::start();
    let srv = Srv::start();
    let root = tempfile::tempdir().unwrap();
    let node = |name: &str, extra: &[&str]| {
        let mut n = Node::new(root.path(), name, Net::LocalRelay(relay.url.clone()));
        n.extra_args = vec![
            "--test-mailbox-http".into(),
            "--directory".into(),
            format!("{}dir/v1/", srv.url),
        ];
        n.extra_args.extend(extra.iter().map(|s| s.to_string()));
        n.start();
        n.init();
        n.owner_json(&["mailbox", "on", "--server", &srv.url]);
        n
    };
    const CAP: usize = 3;
    let alice = node("alice", &["--test-max-requests", "3"]);
    let mallory = node("mallory", &[]);
    let carol = node("carol", &[]);
    let dave = node("dave", &[]);
    alice.json(&["username", "set", "alice_crowded"]);
    carol.json(&["username", "set", "carol_friend"]);
    until("alice's address card", || {
        (srv.count("SELECT count(*) FROM dir_card WHERE name = 'alice_crowded'") == 1)
            .then_some(Value::Null)
    });
    let held = |n: &Node| n.json(&["requests"])["held"].as_u64().unwrap_or(0);

    // The stranger fills the list: add, wait until alice holds the request, cancel the pending add, again
    for i in 0..CAP {
        let v = add_name(&mallory, "@alice_crowded", "Mallory");
        assert_eq!(v["type"], "pending", "add {i}: {v}");
        until("the stranger's request at alice", || {
            (requests(&alice).len() > i).then_some(Value::Null)
        });
        let out = mallory.x(&["pending", "cancel", "@alice_crowded"]);
        assert!(out.status.success(), "cancel {i}: {out:?}");
    }
    assert_eq!(requests(&alice).len(), CAP);

    // A person with a proven @name: past the cap, into the list at once
    let v = add_name(&carol, "@alice_crowded", "Carol");
    assert_eq!(v["type"], "pending", "{v}");
    let sent = carol.send("@alice_crowded", "hi alice, it's carol from school");
    assert_eq!(sent["status"], "in_mailbox", "{sent}");
    let t = Instant::now();
    let carols = loop {
        let found = requests(&alice)
            .into_iter()
            .find(|q| q["username"] == "carol_friend");
        if found.is_some() || t.elapsed() > Duration::from_secs(90) {
            break found;
        }
        std::thread::sleep(Duration::from_millis(300));
    };
    assert!(
        carols.is_some(),
        "a real person's request never reached the owner after a stranger filled the list: alice lists {} \
         requests, holds back {}, the server keeps {} blobs; alice's log says \"one dropped\" {} time(s)",
        requests(&alice).len(),
        held(&alice),
        srv.count("SELECT count(*) FROM blob"),
        alice.log().matches("one dropped").count()
    );

    // A person without an @name: held back, counted, not listed
    let v = add_name(&dave, "@alice_crowded", "Dave\u{202E}");
    assert_eq!(v["type"], "pending", "{v}");
    let sent = dave.send("@alice_crowded", "hello from dave");
    assert_eq!(sent["status"], "in_mailbox", "{sent}");
    until("dave's request held back at alice", || {
        (held(&alice) == 1).then_some(Value::Null)
    });
    assert!(
        requests(&alice).iter().all(|q| q["name"] != "Dave"),
        "held back, not listed"
    );

    // The owner declines one of the stranger's: dave's request comes in, with its text and a clean name
    let first = requests(&alice)
        .into_iter()
        .find(|q| q["name"] == "Mallory")
        .expect("a stranger's request");
    let out = alice.x(&["requests", "decline", first["id"].as_str().unwrap()]);
    assert!(out.status.success(), "{out:?}");
    let q = until("dave's request in the list, with his text", || {
        requests(&alice)
            .into_iter()
            .find(|q| q["name"] == "Dave" && q["messages"] == 1)
    });
    assert_eq!(held(&alice), 0, "nothing held back any more");
    let open = alice.json(&["requests", "open", q["id"].as_str().unwrap()]);
    assert_eq!(open["messages"][0]["text"], "hello from dave", "{open}");
}

/// The server drops a request inbox nobody read for 60 days (a phone switched off that long). The person's node, when
/// it comes back, finds its inbox gone, makes a new one and publishes its card again; an adder who took the old card
/// meanwhile is told the inbox is gone, fetches the card again and puts the request into the new inbox, so the request
/// and its text reach the person. Negative control: without the new inbox, the request never arrived.
#[test]
fn a_request_inbox_the_server_dropped_is_made_again_and_requests_reach_it() {
    let relay = LocalRelay::start();
    let srv = Srv::start();
    let root = tempfile::tempdir().unwrap();
    let mut alice = srv_node(root.path(), &relay, &srv, "alice", false);
    // Bob looks the card up again at most every 2 s: every look is a directory lookup, and the directory's budget is
    // shared by everything on loopback
    let mut bob = Node::new(root.path(), "bob", Net::LocalRelay(relay.url.clone()));
    bob.extra_args = vec![
        "--test-mailbox-http".into(),
        "--directory".into(),
        format!("{}dir/v1/", srv.url),
        "--test-contacts-retry-ms".into(),
        "2000".into(),
    ];
    bob.start();
    bob.init();
    bob.owner_json(&["mailbox", "on", "--server", &srv.url]);
    // Only Alice has a name, so hers is the one request inbox on the server
    alice.json(&["username", "set", "alice_liddell"]);
    until("alice's address card", || {
        (srv.count("SELECT count(*) FROM dir_card WHERE name = 'alice_liddell'") == 1)
            .then_some(Value::Null)
    });
    let card_seq = srv.count("SELECT seq FROM dir_card WHERE name = 'alice_liddell'");

    // Alice's phone is off longer than the server keeps an unread mailbox
    alice.stop();
    srv.expire_inboxes();
    assert_eq!(srv.count("SELECT count(*) FROM mailbox WHERE inbox = 1"), 0);

    // Bob adds her by the card the directory still serves, and writes: the old inbox takes nothing now
    let v = bob.owner_json(&["add", "@alice_liddell", "--name", "Bob"]);
    assert_eq!(v["type"], "pending", "{v}");
    bob.json(&["send", "@alice_liddell", "hi"]);

    // Alice comes back: a new inbox and the card again. Her first read of the lost inbox is a long poll the server
    // answers when it ends (25 s), so this waits longer than the usual step
    alice.start();
    alice.unlock();
    let t = Instant::now();
    while srv.count("SELECT count(*) FROM mailbox WHERE inbox = 1") != 1 {
        assert!(t.elapsed() < 3 * T, "timed out: a new request inbox");
        std::thread::sleep(Duration::from_millis(200));
    }
    until("the card with the new inbox", || {
        (srv.count("SELECT seq FROM dir_card WHERE name = 'alice_liddell'") > card_seq)
            .then_some(Value::Null)
    });

    // Bob's request finds the new inbox, with its text
    let q = until("bob's request at alice", || {
        requests(&alice).into_iter().find(|q| q["name"] == "Bob")
    });
    let id = q["id"].as_str().unwrap().to_string();
    // The text is the request's next item: it may come a moment after the request
    let open = until("bob's text in the request", || {
        let open = alice.json(&["requests", "open", &id]);
        open["messages"]
            .as_array()
            .is_some_and(|m| !m.is_empty())
            .then_some(open)
    });
    let msgs: Vec<&str> = open["messages"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|m| m["text"].as_str())
        .collect();
    assert_eq!(msgs, vec!["hi"], "{open}");
    until("bob's text on the server", || {
        text_status(&bob, "@alice_liddell", "hi")
            .filter(|s| s == "in_mailbox")
            .map(Value::String)
    });
}
