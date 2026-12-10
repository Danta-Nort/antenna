// SPDX-License-Identifier: AGPL-3.0-only
//! Server first (D-181, MAILBOX §9.2): the phone's park first puts what was just sent into the contacts' mailboxes.
//! Two real `antennad` and the M1 `antenna-server` in the test process on loopback (plain HTTP only through the
//! debug-only `--test-mailbox-http`, as in `mailbox.rs`); the phone is the embedded core (`antenna-mobile`) on alice's
//! folder.
//!
//! What is checked: a phone that sends to a contact who is away and goes to the background at once (the park right
//! after the send) leaves the copy on the server, and the contact gets it from there.

// Live daemons over the control socket: on Windows the daemon does not start before W1 (D-134, WP-4, WP-5).
#![cfg(unix)]

mod common;

use std::{
    sync::{Arc, Mutex, mpsc},
    time::{Duration, Instant},
};

use common::*;
use serde_json::{Value, json};

/// The M1 server on its own thread and runtime, its store in a folder of its own.
struct MbxServer {
    url: String,
    dir: tempfile::TempDir,
    stop: Option<mpsc::Sender<()>>,
    thread: Option<std::thread::JoinHandle<()>>,
}

impl MbxServer {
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
                    ..Default::default()
                };
                let server = antenna_server::Server::start(cfg).await.unwrap();
                tx.send(server.addr()).unwrap();
                let _ = tokio::task::spawn_blocking(move || stop_rx.recv()).await;
                server.shutdown().await;
            });
        });
        let addr = rx
            .recv_timeout(Duration::from_secs(20))
            .expect("mailbox server");
        Self {
            url: format!("http://{addr}/"),
            dir,
            stop: Some(stop_tx),
            thread: Some(thread),
        }
    }

    /// The blobs the server holds.
    fn blobs(&self) -> usize {
        let c = rusqlite::Connection::open_with_flags(
            self.dir.path().join(antenna_server::STORE_FILE),
            rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY,
        )
        .unwrap();
        c.query_row("SELECT count(*) FROM blob", [], |r| r.get::<_, i64>(0))
            .unwrap() as usize
    }
}

impl Drop for MbxServer {
    fn drop(&mut self) {
        if let Some(s) = self.stop.take() {
            let _ = s.send(());
        }
        if let Some(t) = self.thread.take() {
            let _ = t.join();
        }
    }
}

fn wait_until(what: &str, timeout: Duration, mut f: impl FnMut() -> bool) {
    let t = Instant::now();
    while !f() {
        assert!(t.elapsed() < timeout, "timed out waiting for {what}");
        std::thread::sleep(Duration::from_millis(100));
    }
}

fn mbx_link(n: &Node, contact: &str) -> Value {
    let st = n.json(&["mailbox"]);
    st["links"]
        .as_array()
        .unwrap()
        .iter()
        .find(|l| l["contact"] == contact)
        .cloned()
        .unwrap_or_else(|| panic!("{}: no mailbox entry for {contact}: {st}", n.name))
}

fn texts(n: &Node, contact: &str) -> Vec<String> {
    n.json(&["history", contact, "--limit", "500"])["messages"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|m| m["direction"] == "in" && m["kind"] == "text")
        .map(|m| m["text"].as_str().unwrap().to_string())
        .collect()
}

/// Fields drop in this order: the daemons stop first, the folders go last.
struct Pair {
    alice: Node,
    bob: Node,
    server: MbxServer,
    _root: tempfile::TempDir,
}

/// alice and bob paired at level 3, both with their mailbox on the test server, each knowing the other's epoch, and
/// connected (a first message each way went directly).
fn pair_up() -> Pair {
    let root = tempfile::tempdir().unwrap();
    let server = MbxServer::start();
    let node = |name: &str| {
        let mut n = Node::new(root.path(), name, Net::Local);
        n.extra_args = vec!["--test-mailbox-http".into()];
        n.start();
        n.init();
        n
    };
    let alice = node("alice");
    let bob = node("bob");
    for n in [&alice, &bob] {
        n.owner_json(&["mailbox", "on", "--server", &server.url]);
    }
    pair(&alice, &bob, 3);
    for (x, y) in [(&alice, &bob), (&bob, &alice)] {
        wait_until(
            &format!("{} to write to {}'s mailbox", x.name, y.name),
            T,
            || {
                let l = mbx_link(x, &y.name);
                l["writes"] == "mailbox" && mbx_link(y, &x.name)["announced"] == true
            },
        );
    }
    alice.send("bob", "hello");
    bob.send("alice", "hi");
    Pair {
        alice,
        bob,
        server,
        _root: root,
    }
}

/// What the app hears from the embedded core: (connection, line).
type Heard = mpsc::Receiver<(i64, Option<Vec<u8>>)>;

/// The next JSON line of connection `id`.
fn line(rx: &Heard, id: i64) -> Value {
    loop {
        let (from, b) = rx.recv_timeout(T).expect("the core's answer");
        if from != id {
            continue;
        }
        let b = b.expect("the connection ended");
        return serde_json::from_slice(&b).unwrap();
    }
}

fn phone_hello(core: &antenna_mobile::Core, rx: &Heard, session: Option<&str>) -> i64 {
    let id = core.open();
    let mut hello =
        json!({"hello": {"proto": antenna_proto::control::CONTROL_PROTO, "role": "owner"}});
    if let Some(t) = session {
        hello["hello"]["session"] = json!(t);
    }
    core.write(id, format!("{hello}\n").into_bytes());
    let ok = line(rx, id);
    assert!(ok.get("hello_ok").is_some(), "{ok}");
    id
}

fn phone_req(core: &antenna_mobile::Core, rx: &Heard, id: i64, req: Value) -> Value {
    core.write(id, format!("{}\n", json!({ "req": req })).into_bytes());
    loop {
        let v = line(rx, id);
        if v.get("ok").is_some() || v.get("err").is_some() {
            return v;
        }
    }
}

/// alice's folder opened by the phone's embedded core, unlocked, with the window's held session: the core, what it
/// says, and the app's connection.
fn phone_core(alice: &Node, links: &std::path::Path) -> (antenna_mobile::Core, Heard, i64) {
    let (tx, rx) = mpsc::channel();
    let tx = Mutex::new(tx);
    let sink: antenna_mobile::Sink = Arc::new(move |id, b| {
        let _ = tx.lock().unwrap().send((id, b));
    });
    let core = antenna_mobile::Core::start(
        antenna_mobile::Config {
            data_dir: alice.dir.clone(),
            links_dir: links.to_path_buf(),
            relay: "disabled".into(),
            bind_ip: Some([127, 0, 0, 1].into()),
            device_key: Some(antenna_core::keystore::slots::DeviceKey::new(
                zeroize::Zeroizing::new([7u8; 32]),
            )),
            pin_secret: Default::default(),
            unlock_key: Default::default(),
            test_mailbox_http: true,
        },
        sink,
    )
    .unwrap();
    let first = phone_hello(&core, &rx, None);
    let r = phone_req(
        &core,
        &rx,
        first,
        json!({"cmd": "unlock", "password": alice.password}),
    );
    assert!(r.get("ok").is_some(), "{r}");
    // The window's held session (as the app holds one)
    let hold = phone_hello(&core, &rx, None);
    let login = json!({"req": {"cmd": "login", "password": alice.password, "hold": true}});
    core.write(hold, format!("{login}\n").into_bytes());
    let token = loop {
        let v = line(&rx, hold);
        assert!(v.get("err").is_none(), "held login: {v}");
        if v["event"]["kind"] == "session" {
            break v["event"]["token"].as_str().unwrap().to_string();
        }
    };
    let app = phone_hello(&core, &rx, Some(&token));
    (core, rx, app)
}

/// One request on a connection of its own in the app's held session (the control protocol takes one request per
/// connection, CONTROL §2): its final line.
fn phone_ask(core: &antenna_mobile::Core, rx: &Heard, token: &str, req: Value) -> Value {
    let id = phone_hello(core, rx, Some(token));
    phone_req(core, rx, id, req)
}

/// The owner's words of 2026-12-01: "I wrote, and in that same second minimised the app, and everything arrived".
/// Negative control (seen failing once): `Node::park` without `flush_mailbox_copies`: the park closed the session before the copy
/// went, nothing was on the server and bob never got the text.
#[test]
fn a_phone_that_sends_and_goes_to_the_background_at_once_leaves_the_message_on_the_server() {
    let mut p = pair_up();
    // bob is away (his phone sleeps); alice's computer node hands its folder to the phone's embedded core
    p.bob.stop();
    p.alice.stop();
    std::thread::sleep(Duration::from_secs(1));
    let before = p.server.blobs();
    let links = tempfile::tempdir().unwrap();
    let (core, rx, app) = phone_core(&p.alice, links.path());
    // Let the unlocked node settle its own queue (nothing of alice's waits), then send and go to the background
    std::thread::sleep(Duration::from_secs(2));
    let r = phone_req(
        &core,
        &rx,
        app,
        json!({"cmd": "send", "contact": "bob", "text": "on my way", "wait_ms": 0}),
    );
    assert!(r.get("ok").is_some(), "{r}");
    let t = Instant::now();
    let parked = core.park();
    let took = t.elapsed();
    assert_ne!(parked, antenna_mobile::Parked::Nothing);
    assert!(
        p.server.blobs() > before,
        "the copy was on the server when the park returned ({took:?})"
    );
    eprintln!("park with the flush took {took:?}");
    core.stop();
    // bob's phone opens: the text comes from his mailbox, alice's node being gone
    p.bob.start();
    p.bob.unlock();
    wait_until("bob to read the text from his mailbox", T, || {
        texts(&p.bob, "alice").iter().any(|t| t == "on my way")
    });
}

/// T-14 (an iPhone ended with `0xdead10cc`): the park's flush can hang on a mailbox server that takes the connection
/// and never answers, longer than iOS gives the app. When the background task expires, the release stops the flush:
/// the park closes the database and gives the data folder's lock up within about 2 s, so the extension's path can
/// take it. Negative control (seen failing once): `Node::park_within` without the `hurry` arm: the park waited for the
/// hung copy and the release had to close the database under it (`Forced`).
#[test]
fn a_park_held_by_a_hung_mailbox_server_still_releases_at_expiry() {
    let Pair {
        alice,
        mut bob,
        server,
        _root,
    } = pair_up();
    bob.stop();
    let mut alice = alice;
    alice.stop();
    // The mailbox server goes, and on its port a server takes every connection and never answers
    let addr = server
        .url
        .trim_start_matches("http://")
        .trim_end_matches('/')
        .to_string();
    drop(server);
    let hole = std::net::TcpListener::bind(&addr).expect("the server's port again");
    std::thread::spawn(move || {
        let mut held = Vec::new();
        for c in hole.incoming().flatten() {
            held.push(c);
        }
    });
    let links = tempfile::tempdir().unwrap();
    let (core, rx, app) = phone_core(&alice, links.path());
    let r = phone_req(
        &core,
        &rx,
        app,
        json!({"cmd": "send", "contact": "bob", "text": "stuck on the way", "wait_ms": 0}),
    );
    assert!(r.get("ok").is_some(), "{r}");
    // The copy is on its way to the server that never answers
    std::thread::sleep(Duration::from_millis(500));
    std::thread::scope(|s| {
        let parking = s.spawn(|| {
            let t = Instant::now();
            (core.park_within(Duration::from_secs(60)), t.elapsed())
        });
        std::thread::sleep(Duration::from_secs(1));
        let t = Instant::now();
        let released = core.release_now();
        let took = t.elapsed();
        assert!(
            matches!(
                released,
                antenna_mobile::Parked::Nothing | antenna_mobile::Parked::Parked
            ),
            "the park itself finished, nothing closed under it: {released:?}"
        );
        assert!(took < Duration::from_secs(3), "{took:?}");
        // The extension's path takes the folder now
        drop(antenna_core::data_lock::lock(&alice.dir).expect("the data folder's lock is free"));
        let (parked, park_took) = parking.join().unwrap();
        assert_eq!(parked, antenna_mobile::Parked::Parked);
        assert!(park_took < Duration::from_secs(5), "{park_took:?}");
    });
    // The app comes back: the node opens again
    core.resume().unwrap();
    let again = phone_hello(&core, &rx, None);
    let r = phone_req(&core, &rx, again, json!({"cmd": "status"}));
    assert_eq!(r["ok"]["state"], "unlocked", "{r}");
    core.stop();
}

/// A `link` invite of alice's at 3 joined by bob at `trust_at_bob` (the app's default 2), as the phone app adds a
/// contact by link (D-171): added at once on both sides (D-206), bob `requested` until alice's `accepted` comes.
fn pair_by_link(trust_at_bob: u8) -> Pair {
    let p = link_pair(trust_at_bob, &[]);
    for (x, y) in [(&p.alice, &p.bob), (&p.bob, &p.alice)] {
        wait_until(
            &format!("{} to write to {}'s mailbox", x.name, y.name),
            T,
            || {
                let l = mbx_link(x, &y.name);
                l["writes"] == "mailbox" && mbx_link(y, &x.name)["announced"] == true
            },
        );
    }
    p.alice.send("bob", "hello");
    p
}

/// bob joins alice's `link` invite at `trust_at_bob`: alice adds him at once (D-206); alice's node runs with
/// `alice_args` too.
fn link_pair(trust_at_bob: u8, alice_args: &[&str]) -> Pair {
    let root = tempfile::tempdir().unwrap();
    let server = MbxServer::start();
    let relay = Box::leak(Box::new(LocalRelay::start()));
    let node = |name: &str, extra: &[&str]| {
        let mut n = Node::new(root.path(), name, Net::LocalRelay(relay.url.clone()));
        n.extra_args = vec!["--test-mailbox-http".into()];
        n.extra_args.extend(extra.iter().map(|a| a.to_string()));
        n.start();
        n.init();
        n
    };
    let alice = node("alice", alice_args);
    let bob = node("bob", &[]);
    for n in [&alice, &bob] {
        n.owner_json(&["mailbox", "on", "--server", &server.url]);
    }
    let v = alice.owner_json(&[
        "invite", "--detach", "--kind", "link", "--trust", "3", "--label", "bob",
    ]);
    let link = v["link"].as_str().unwrap().to_string();
    let mut cmd = bob.cmd();
    cmd.args([
        "--json",
        "join",
        &link,
        "--trust",
        &trust_at_bob.to_string(),
        "--label",
        "alice",
        "--connect-timeout",
        "10s",
        "--no-wait",
        "--password-stdin",
        "--name",
        "Bob B.",
    ]);
    let mut proc = Proc::spawn(cmd);
    proc.write_line(&bob.password);
    let (code, r) = proc.finish(T);
    assert_eq!(code, 0, "{r}");
    assert_eq!(alice.contact("bob")["state"], "active");
    assert!(
        alice.json(&["requests"])["requests"]
            .as_array()
            .is_none_or(|a| a.is_empty())
    );
    Pair {
        alice,
        bob,
        server,
        _root: root,
    }
}

/// The night e2e of 2026-12-02 (03:07 UTC): photos a computer node sends to a phone through the mailbox never showed:
/// the phone's `files` stayed empty. Here the phone is the real embedded core (`antenna_mobile`, its in-process check)
/// on bob's folder; alice, a computer node at trust 3, sends a JPEG through bob's mailbox and goes away. The file must
/// be listed on the phone, in its history, and saved by itself (a person's photo, D-165 as built).
#[test]
fn a_computers_photo_through_the_mailbox_shows_on_the_phones_core() {
    photo_to_the_phones_core(pair_up());
}

/// The same, with the contact added as the phone app adds one: bob joins alice's link (added at once, D-206).
#[test]
fn a_computers_photo_through_the_mailbox_shows_on_the_phones_core_after_a_link() {
    photo_to_the_phones_core(pair_by_link(2));
}

fn photo_to_the_phones_core(mut p: Pair) {
    // bob's phone: his folder in the embedded core, as the app runs it
    p.bob.stop();
    std::thread::sleep(Duration::from_secs(1));
    let links = tempfile::tempdir().unwrap();
    let (core, rx, _app) = phone_core(&p.bob, links.path());
    // The app's held session, for one request per connection
    let hold = phone_hello(&core, &rx, None);
    let login = json!({"req": {"cmd": "login", "password": p.bob.password, "hold": true}});
    core.write(hold, format!("{login}\n").into_bytes());
    let token = loop {
        let v = line(&rx, hold);
        assert!(v.get("err").is_none(), "held login: {v}");
        if v["event"]["kind"] == "session" {
            break v["event"]["token"].as_str().unwrap().to_string();
        }
    };
    let jpeg = std::fs::read(
        std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../antenna-files/tests/corpus/media/poster.jpg"),
    )
    .unwrap();
    let files = tempfile::tempdir().unwrap();
    let src = files.path().join("night.jpg");
    std::fs::write(&src, &jpeg).unwrap();
    let v = p.alice.json(&["share", "bob", src.to_str().unwrap()]);
    assert_eq!(v["state"], "sent", "{v}");
    let id = v["id"].as_str().unwrap().to_string();
    // The phone lists it and saves it by itself (a person's photo, D-165 as built)
    let mut seen = Value::Null;
    let t = Instant::now();
    while t.elapsed() < Duration::from_secs(60) {
        let r = phone_ask(
            &core,
            &rx,
            &token,
            json!({"cmd": "files_pending", "all": true}),
        );
        if let Some(f) = r["ok"]["files"]
            .as_array()
            .and_then(|a| a.iter().find(|f| f["id"] == id.as_str()))
        {
            seen = f.clone();
            if seen["state"] == "accepted" {
                break;
            }
        }
        std::thread::sleep(Duration::from_millis(300));
    }
    assert_eq!(seen["state"], "accepted", "the phone's record: {seen}");
    let h = phone_ask(
        &core,
        &rx,
        &token,
        json!({"cmd": "history", "contact": "alice", "limit": 50}),
    );
    assert!(
        h["ok"]["messages"]
            .as_array()
            .unwrap()
            .iter()
            .any(|m| m["kind"] == "file" && m["direction"] == "in"),
        "the offer is in the phone's history: {h}"
    );
}

/// The night e2e of 2026-12-02 (05:34 UTC): the phone joined the peer's link (then a message request), the peer
/// accepted at 3 and sent two photos at once; they never showed, and the chat stayed empty. The `accepted` frame goes
/// only over a live connection, and with the phone's link asleep it came late: until then everything the contact sent
/// was taken as a message request's (stored, nothing to the chat or the file pipeline), and those photos were lost
/// for good. The peer now adds the phone at once (D-206) and sends the same frame right after the pairing. Here
/// alice's node never sends it (`drop_accepted`, debug builds): bob must take her first message as her acceptance
/// (D-171, later 2026-12-02), keep one link to her, and get her photo. Negative control (seen failing once): without
/// the `contact_wrote_while_requested` check in `linksync`, bob stayed `requested` and the photo was never offered.
#[test]
fn a_contacts_photo_comes_in_even_when_its_accept_never_arrives() {
    let p = link_pair(2, &["--test-pairing-tamper", "drop_accepted"]);
    let files = tempfile::tempdir().unwrap();
    let src = files.path().join("night.jpg");
    std::fs::copy(
        std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../antenna-files/tests/corpus/media/poster.jpg"),
        &src,
    )
    .unwrap();
    p.alice.send("bob", "two photos follow");
    let v = p.alice.json(&["share", "bob", src.to_str().unwrap()]);
    assert_eq!(v["state"], "sent", "{v}");
    let id = v["id"].as_str().unwrap().to_string();
    // In and checked: a computer's daemon keeps a level-2 contact's photo for its owner (`checked`); the phone's core
    // saves it by itself (`accepted`, `photo_to_the_phones_core`)
    let mut seen = Value::Null;
    let t0 = Instant::now();
    while seen["state"] != "checked" && seen["state"] != "accepted" {
        assert!(
            t0.elapsed() < Duration::from_secs(60),
            "bob has not alice's photo: {seen}\nbob's contacts: {:?}\nbob's files: {}\nbob's chat: {:?}",
            p.bob.contacts(),
            p.bob.json(&["files", "pending", "--all"]),
            texts(&p.bob, "alice")
        );
        seen = p.bob.json(&["files", "pending", "--all"])["files"]
            .as_array()
            .and_then(|a| a.iter().find(|f| f["id"] == id.as_str()).cloned())
            .unwrap_or(Value::Null);
        std::thread::sleep(Duration::from_millis(300));
    }
    let contacts = p.bob.json(&["contacts"])["contacts"]
        .as_array()
        .unwrap()
        .clone();
    let alices: Vec<&Value> = contacts.iter().filter(|c| c["label"] == "alice").collect();
    assert_eq!(alices.len(), 1, "one link to alice: {contacts:?}");
    assert_eq!(
        alices[0]["state"], "active",
        "her message was her acceptance: {:?}",
        alices[0]
    );
    assert!(
        texts(&p.bob, "alice")
            .iter()
            .any(|t| t == "two photos follow"),
        "her text is in the chat"
    );
}
