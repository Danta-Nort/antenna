// SPDX-License-Identifier: AGPL-3.0-only
//! The phone's Notification Service Extension, stages M3a and M3b of `docs/MAILBOX.md` (D-164; experimental): two real
//! `antennad`, the M1 `antenna-server` in the test process on loopback, and the extension's entry point
//! (`antenna_core::extension::run`) called in the test process on bob's data folder while bob's daemon is stopped, as
//! iOS runs the extension while the app sleeps. bob's device slot is written as the phone app's unlock writes it.
//!
//! What is checked: a text waiting in bob's mailbox is spooled, acknowledged, decrypted and committed by the
//! extension, which says who wrote what; a second run and bob's next start add nothing; while bob's daemon holds the
//! data folder the extension touches nothing; an extension killed after its first durable step loses nothing and
//! delivers once; a blob read twice is one spool entry; a contact at level 2 gets no preview; a file waits in the spool
//! for the app, which processes it when it opens; a contact's new feature list (D-211) waits for the app the same way,
//! and so does a note's change from another own device (D-216).

// Live daemons over the control socket: on Windows the daemon does not start before W1 (D-134, WP-4, WP-5).
#![cfg(unix)]

mod common;

use std::time::{Duration, Instant};

use antenna_core::extension::{
    self, Glance, Notice, NoticeLevel, Outcome, Preview, Report, WakeKind,
};
use common::*;
use serde_json::Value;

/// The M1 server on its own thread and runtime.
struct MbxServer {
    url: String,
    dir: tempfile::TempDir,
    stop: Option<std::sync::mpsc::Sender<()>>,
    thread: Option<std::thread::JoinHandle<()>>,
}

impl MbxServer {
    fn start() -> Self {
        let dir = tempfile::tempdir().unwrap();
        let data = dir.path().to_path_buf();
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

const DEVICE_KEY: [u8; 32] = [0x5a; 32];

/// Fields drop in this order: the daemons stop first, the folders go last.
struct Phone {
    alice: Node,
    bob: Node,
    server: MbxServer,
    /// Levels 1–2 are relay-only.
    _relay: Option<LocalRelay>,
    _root: tempfile::TempDir,
}

fn node(root: &std::path::Path, name: &str, net: Net, args: &[&str]) -> Node {
    let mut n = Node::new(root, name, net);
    n.extra_args = vec!["--test-mailbox-http".into()];
    n.extra_args.extend(args.iter().map(|a| a.to_string()));
    n.start();
    n.init();
    n
}

fn wait_until(what: &str, timeout: Duration, mut f: impl FnMut() -> bool) {
    let t = Instant::now();
    while !f() {
        assert!(t.elapsed() < timeout, "timed out waiting for {what}");
        std::thread::sleep(Duration::from_millis(200));
    }
}

fn link(n: &Node, contact: &str) -> Value {
    let st = n.json(&["mailbox"]);
    st["links"]
        .as_array()
        .unwrap()
        .iter()
        .find(|l| l["contact"] == contact)
        .cloned()
        .unwrap_or_else(|| panic!("{}: no mailbox entry for {contact}: {st}", n.name))
}

/// alice (a computer) and bob (the phone) paired at `trust`, both with their mailbox on the test server; bob's device
/// slot written as the phone app's unlock writes it; bob's daemon stopped, as a sleeping phone.
fn phone(trust: u8) -> Phone {
    phone_with(trust, None)
}

/// [`phone`] where bob keeps alice at a closeness level before his phone sleeps (D-174); at `family`, alice's node has
/// heard that it may wake him.
fn phone_with(trust: u8, level: Option<&str>) -> Phone {
    phone_setup(trust, level, |_, _| {})
}

/// [`phone_with`], with `awake` run while both daemons are still online (a group made, say).
fn phone_setup(trust: u8, level: Option<&str>, awake: impl FnOnce(&Node, &Node)) -> Phone {
    phone_full(trust, level, &[], awake)
}

/// [`phone_with`] where alice's daemon starts with `alice_args`.
fn phone_args(trust: u8, level: Option<&str>, alice_args: &[&str]) -> Phone {
    phone_full(trust, level, alice_args, |_, _| {})
}

fn phone_full(
    trust: u8,
    level: Option<&str>,
    alice_args: &[&str],
    awake: impl FnOnce(&Node, &Node),
) -> Phone {
    let root = tempfile::tempdir().unwrap();
    let server = MbxServer::start();
    let relay = (trust <= 2).then(LocalRelay::start);
    let net = || match &relay {
        Some(r) => Net::LocalRelay(r.url.clone()),
        None => Net::Local,
    };
    let alice = node(root.path(), "alice", net(), alice_args);
    let mut bob = node(root.path(), "bob", net(), &[]);
    for n in [&alice, &bob] {
        n.owner_json(&["mailbox", "on", "--server", &server.url]);
    }
    pair(&alice, &bob, trust);
    for (x, y) in [(&alice, &bob), (&bob, &alice)] {
        wait_until(&format!("{} to know {}'s epoch", x.name, y.name), T, || {
            link(x, &y.name)["announced"] == true
                && link(y, &x.name)["peer_epoch"].as_u64().is_some()
        });
    }
    if let Some(level) = level {
        bob.json(&["close", "alice", level]);
        if level == "family" {
            wait_until("alice to hear she may wake bob", T, || {
                alice.json(&["close", "bob"])["may_ring"] == true
            });
        }
    }
    awake(&alice, &bob);
    bob.stop();
    let ks = antenna_core::keystore::read(&bob.dir).unwrap();
    let root_key = antenna_core::keystore::unlock_bytes(&ks, bob.password.as_bytes()).unwrap();
    antenna_core::keystore::slots::device_set(&bob.dir, &DEVICE_KEY, &root_key, &ks).unwrap();
    Phone {
        _root: root,
        _relay: relay,
        server,
        alice,
        bob,
    }
}

fn cfg(bob: &Node) -> extension::Config {
    extension::Config {
        data_dir: bob.dir.clone(),
        device_key: antenna_core::keystore::slots::DeviceKey::new(zeroize::Zeroizing::new(
            DEVICE_KEY,
        )),
        unlock_key: None,
        preview: Preview::Content,
        deadline: Duration::from_secs(20),
        lock_wait: Duration::ZERO,
        http_loopback: true,
        crash_after_first_step: false,
    }
}

fn done(o: Outcome) -> Report {
    match o {
        Outcome::Done(r) => r,
        o => panic!("the extension did not run: {o:?}"),
    }
}

/// alice writes while bob sleeps; the copy is in bob's mailbox, and so is the summary the send may owe (D-199: it
/// follows the copies in the same pass), so the extension never races it. The night run of 2026-12-02 on the build Mac
/// read the mailbox between the two: one blob was left on the server, and the next run fetched it.
fn send_to_sleeping(p: &Phone, text: &str) {
    let before = p.server.blobs();
    p.alice.json(&["send", "bob", text, "--wait", "0"]);
    wait_until("alice's copy in bob's mailbox", T, || {
        p.server.blobs() > before
    });
    // Settled: no new blob for a second
    let mut last = p.server.blobs();
    let mut since = Instant::now();
    wait_until("alice's pass to settle", T, || {
        let n = p.server.blobs();
        if n != last {
            last = n;
            since = Instant::now();
        }
        since.elapsed() >= Duration::from_secs(1)
    });
}

fn spooled(bob: &Node) -> usize {
    std::fs::read_dir(bob.dir.join("spool"))
        .map(|d| {
            d.flatten()
                .filter(|e| e.file_name().to_string_lossy().ends_with(".cbor"))
                .count()
        })
        .unwrap_or(0)
}

fn texts_in(n: &Node, contact: &str) -> Vec<String> {
    n.json(&["history", contact, "--limit", "500"])["messages"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|m| m["direction"] == "in" && m["kind"] == "text")
        .map(|m| m["text"].as_str().unwrap().to_string())
        .collect()
}

fn text_notices(r: &Report) -> Vec<Notice> {
    r.notices
        .iter()
        .filter(|n| matches!(n.glance, Some(Glance::Text(_))))
        .cloned()
        .collect()
}

#[test]
fn a_sleeping_phone_reads_decrypts_and_commits_a_text_once_and_says_who_wrote_what() {
    let mut p = phone(3);
    send_to_sleeping(&p, "dinner at seven?");
    let r = done(extension::run(&cfg(&p.bob)));
    let n = text_notices(&r);
    assert_eq!(n.len(), 1, "{r:?}");
    assert_eq!(n[0].title.as_deref(), Some("alice"));
    assert_eq!(n[0].glance, Some(Glance::Text("dinner at seven?".into())));
    assert!(n[0].thread.is_some());
    assert!(r.fetched >= 1, "{r:?}");
    // Acknowledged once spooled: the server holds nothing of it any more
    assert_eq!(p.server.blobs(), 0);
    // Again: nothing new
    let again = done(extension::run(&cfg(&p.bob)));
    assert!(again.notices.is_empty() && again.fetched == 0, "{again:?}");
    // bob's app opens: the text is there once, and the spool is empty (what was left is processed at unlock)
    p.bob.start();
    p.bob.unlock();
    assert_eq!(texts_in(&p.bob, "alice"), ["dinner at seven?"]);
    wait_until("the spool to be drained", T, || spooled(&p.bob) == 0);
    // ... and alice sees it delivered once they meet
    wait_until("alice to see it delivered", T, || {
        p.alice.json(&["history", "bob", "--limit", "50"])["messages"]
            .as_array()
            .unwrap()
            .iter()
            .any(|m| m["text"] == "dinner at seven?" && m["status"] == "delivered")
    });
}

/// Negative control (seen failing once): with the data lock not taken, the run went ahead while bob's daemon held the
/// folder.
#[test]
fn while_the_app_holds_the_folder_the_extension_touches_nothing() {
    let p = phone(3);
    send_to_sleeping(&p, "are you there?");
    // A run killed right after spooling: the blob is in the spool and still on the server
    let mut crash = cfg(&p.bob);
    crash.crash_after_first_step = true;
    done(extension::run(&crash));
    assert_eq!(spooled(&p.bob), 1);
    let before = std::fs::read_dir(p.bob.dir.join("spool")).unwrap().count();
    // The app holds the data folder (as bob's daemon or the phone app in the front does)
    let app = antenna_core::data_lock::lock(&p.bob.dir).unwrap();
    assert!(matches!(extension::run(&cfg(&p.bob)), Outcome::Busy));
    assert_eq!(
        std::fs::read_dir(p.bob.dir.join("spool")).unwrap().count(),
        before
    );
    assert!(p.server.blobs() >= 1, "nothing was acknowledged");
    drop(app);
    let r = done(extension::run(&cfg(&p.bob)));
    assert_eq!(text_notices(&r).len(), 1, "{r:?}");
}

/// A kill after the first durable step loses nothing and delivers once. Negative controls (each seen failing once):
/// the `ack` moved before the spool's write (the kill came after the server deleted the blob, which then was nowhere);
/// a random part in the spool entry's name (the blob read again was a second entry).
#[test]
fn an_extension_killed_midway_loses_nothing_and_delivers_once() {
    let mut p = phone(3);
    send_to_sleeping(&p, "call me");
    let mut crash = cfg(&p.bob);
    crash.crash_after_first_step = true;
    // Killed twice at the same place: the blob read twice is one entry
    done(extension::run(&crash));
    done(extension::run(&crash));
    assert_eq!(spooled(&p.bob), 1, "one entry for one blob");
    let r = done(extension::run(&cfg(&p.bob)));
    assert_eq!(text_notices(&r).len(), 1, "{r:?}");
    assert_eq!(p.server.blobs(), 0);
    p.bob.start();
    p.bob.unlock();
    assert_eq!(texts_in(&p.bob, "alice"), ["call me"]);
}

/// D-184: an accepted contact at the default level 2 shows the name and the text, as in any messenger.
#[test]
fn a_level_two_contact_gets_a_preview() {
    let mut p = phone(2);
    send_to_sleeping(&p, "level two says hi");
    let r = done(extension::run(&cfg(&p.bob)));
    let n = text_notices(&r);
    assert_eq!(n.len(), 1, "{r:?}");
    assert_eq!(n[0].title.as_deref(), Some("alice"));
    assert_eq!(n[0].glance, Some(Glance::Text("level two says hi".into())));
    assert!(n[0].thread.is_some());
    p.bob.start();
    p.bob.unlock();
    assert_eq!(texts_in(&p.bob, "alice"), ["level two says hi"]);
}

/// A file needs the app (its check and download): the extension says "Photo" and leaves the blob in the spool, which
/// the app processes when it opens, before it reads the mailbox over the network.
#[test]
fn a_photo_waits_in_the_spool_for_the_app() {
    let mut p = phone(3);
    let png = p.alice.links().join("dot.png");
    std::fs::create_dir_all(png.parent().unwrap()).unwrap();
    // The smallest valid PNG (1×1)
    std::fs::write(
        &png,
        data_encoding::BASE64
            .decode(b"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==")
            .unwrap(),
    )
    .unwrap();
    let before = p.server.blobs();
    p.alice.json(&["share", "bob", png.to_str().unwrap()]);
    wait_until("the offer in bob's mailbox", T, || {
        p.server.blobs() > before
    });
    let r = done(extension::run(&cfg(&p.bob)));
    assert!(
        r.notices
            .iter()
            .any(|n| n.glance == Some(Glance::Photo) && n.title.as_deref() == Some("alice")),
        "{r:?}"
    );
    assert!(r.left >= 1, "the offer waits for the app: {r:?}");
    // Once only: a second run says nothing of it
    let again = done(extension::run(&cfg(&p.bob)));
    assert!(again.notices.is_empty(), "{again:?}");
    p.bob.start();
    p.bob.unlock();
    wait_until("the spool to be drained", T, || spooled(&p.bob) == 0);
    wait_until("bob to have the offer", T, || {
        p.bob.json(&["history", "alice", "--limit", "50"])["messages"]
            .as_array()
            .unwrap()
            .iter()
            .any(|m| m["direction"] == "in" && m["kind"] == "file")
    });
}

/// Closeness on a sleeping phone (PROTOCOL §30.1, D-174): a blocked contact's message is committed and shows nothing
/// at all (the extension then shows an empty notification); a limited contact's is passive. Negative control (seen
/// failing once): with the blocked arm of `notice_for` removed, the run returned a notice.
#[test]
fn a_blocked_contact_shows_nothing_and_a_limited_one_is_quiet() {
    let mut p = phone_with(3, Some("blocked"));
    send_to_sleeping(&p, "it's me again");
    let r = done(extension::run(&cfg(&p.bob)));
    assert!(r.notices.is_empty(), "{r:?}");
    assert_eq!(r.hidden, 1, "{r:?}");
    p.bob.start();
    p.bob.unlock();
    assert!(
        texts_in(&p.bob, "alice").is_empty(),
        "hidden in the history too"
    );
    p.bob.json(&["close", "alice", "limited"]);
    p.bob.stop();
    send_to_sleeping(&p, "quietly");
    let r = done(extension::run(&cfg(&p.bob)));
    let n = text_notices(&r);
    assert_eq!(n.len(), 1, "{r:?}");
    assert_eq!(n[0].level, NoticeLevel::Passive);
}

/// A family member's wake reaches a sleeping phone through its mailbox and rings, with the name even below level 3
/// (the owner chose to be woken by this person) and no text. Negative control (seen failing once): with `Ring`
/// replaced by the closeness level in `notice_for`, the notice was time-sensitive without the name.
#[test]
fn a_family_wake_rings_a_sleeping_phone() {
    let p = phone_with(2, Some("family"));
    let before = p.server.blobs();
    let r = p.alice.json(&["ring", "bob"]);
    assert_eq!(r["type"], "ring_state", "{r}");
    wait_until("alice's wake in bob's mailbox", T, || {
        p.server.blobs() > before
    });
    let r = done(extension::run(&cfg(&p.bob)));
    let rings: Vec<&Notice> = r
        .notices
        .iter()
        .filter(|n| n.level == NoticeLevel::Ring)
        .collect();
    assert_eq!(rings.len(), 1, "{r:?}");
    assert_eq!(rings[0].title.as_deref(), Some("alice"));
    assert_eq!(rings[0].glance, Some(Glance::Wake(WakeKind::Wake)));
}

fn group_of(n: &Node, gid: &str) -> Value {
    n.json(&["group", "list"])["groups"]
        .as_array()
        .unwrap()
        .iter()
        .find(|g| g["group_id"] == gid)
        .cloned()
        .unwrap_or(Value::Null)
}

/// The family group on a sleeping phone: a message in it says who wrote what where ("alice" in "Family", the text,
/// the group's thread), read without keeping anything, so the app still gets it when it opens. Negative control (seen
/// failing once): with the extension's group branch giving nothing to show (as before the fix), the run had no notice
/// and the phone showed the push's own "New message" under the app's name.
#[test]
fn a_group_message_on_a_sleeping_phone_says_who_wrote_what_and_where() {
    let gid = std::cell::RefCell::new(String::new());
    let mut p = phone_setup(2, None, |alice, bob| {
        let g = alice.json(&["group", "create", "Family"])["group_id"]
            .as_str()
            .unwrap()
            .to_string();
        wait_until("alice invites bob", T, || {
            alice
                .x(&["--json", "group", "invite", &g, "bob"])
                .status
                .success()
        });
        wait_until("bob sees the invitation", T, || {
            group_of(bob, &g)["status"] == "invited"
        });
        bob.json(&["group", "accept", &g]);
        for n in [alice, bob] {
            wait_until(&format!("{} is a member", n.name), T, || {
                group_of(n, &g)["status"] == "member"
                    && group_of(n, &g)["members"].as_array().map_or(0, Vec::len) == 2
            });
        }
        // What the group's making left to send settles before bob sleeps
        std::thread::sleep(Duration::from_secs(2));
        *gid.borrow_mut() = g;
    });
    let gid = gid.into_inner();
    let before = p.server.blobs();
    p.alice
        .json(&["group", "send", &gid, "dinner at eight, all of us"]);
    wait_until("alice's frame in bob's mailbox", T, || {
        p.server.blobs() > before
    });
    let r = done(extension::run(&cfg(&p.bob)));
    let n: Vec<&Notice> = r.notices.iter().filter(|n| n.group.is_some()).collect();
    assert_eq!(n.len(), 1, "{r:?}");
    assert_eq!(n[0].title.as_deref(), Some("alice"));
    assert_eq!(n[0].group.as_deref(), Some("Family"));
    assert_eq!(
        n[0].glance,
        Some(Glance::Text("dinner at eight, all of us".into()))
    );
    assert_eq!(n[0].thread.as_ref().map(String::len), Some(16));
    // Nothing of it was kept: the app processes it in order when it opens
    p.bob.start();
    p.bob.unlock();
    wait_until("bob's app to read the group message", T, || {
        p.bob.json(&["group", "messages", &gid, "--limit", "10"])["messages"]
            .as_array()
            .is_some_and(|m| m.iter().any(|m| m["text"] == "dinner at eight, all of us"))
    });
}

/// One owner request on a raw control connection (`x-control/9`, which has `react`): the final line.
fn raw_owner(n: &Node, req: Value) -> Value {
    use std::io::{BufRead, BufReader, Write};
    let held = n.held_session();
    let mut s = std::os::unix::net::UnixStream::connect(n.dir.join("antennad.sock")).unwrap();
    let hello = serde_json::json!({"hello": {"proto": "x-control/9", "role": "owner", "session": held.token}});
    writeln!(s, "{hello}\n{}", serde_json::json!({ "req": req })).unwrap();
    for l in BufReader::new(s.try_clone().unwrap()).lines() {
        let v: Value = serde_json::from_str(&l.unwrap()).unwrap();
        if v.get("ok").is_some() || v.get("err").is_some() {
            return v;
        }
    }
    panic!("no reply");
}

/// D-211 (T-20) where it was reported: a phone that sleeps while its contact's node is updated (reactions now). The
/// new feature list waits in the phone's mailbox with a text behind it. The extension shows the text and leaves the
/// list for the app (it changes what the session may send, which only the app's node acts on); the app takes it when
/// it opens, and a reaction to the contact, refused before the update, goes through. Negative control (seen failing at
/// "bob to take reactions to alice"): the extension committing the frame instead of leaving it, so the list was used
/// up where nothing could act on it.
#[test]
fn a_contacts_new_features_wait_on_a_sleeping_phone_for_the_app() {
    let mut p = phone_args(3, None, &["--test-hide-feature", "react/0"]);
    // Before the update: bob's app is open, alice's node has no reactions, and bob's reaction is refused
    p.bob.start();
    p.bob.unlock();
    let sent = p
        .alice
        .json(&["send", "bob", "before the update", "--wait", "0"]);
    let id = sent["id"].as_str().unwrap().to_string();
    wait_until("alice's text at bob", T, || {
        texts_in(&p.bob, "alice") == ["before the update"]
    });
    let react = |n: &Node| {
        raw_owner(
            n,
            serde_json::json!({"cmd": "react", "contact": "alice", "id": id, "emoji": "👍"}),
        )
    };
    let r = react(&p.bob);
    assert_eq!(r["err"]["code"], "forbidden", "{r}");
    p.bob.stop();

    // alice's node is updated while bob's phone sleeps: it tells its list through bob's mailbox, then writes
    p.alice.stop();
    p.alice.extra_args = vec!["--test-mailbox-http".into()];
    p.alice.start();
    p.alice.unlock();
    wait_until("alice's feature list in bob's mailbox", T * 3, || {
        p.alice
            .log()
            .contains("own features in the contact's mailbox")
    });
    send_to_sleeping(&p, "after the update");

    // The extension: the text is shown once; the list is left for the app, nothing of it shown
    let r = done(extension::run(&cfg(&p.bob)));
    let n = text_notices(&r);
    assert_eq!(n.len(), 1, "{r:?}");
    assert_eq!(n[0].glance, Some(Glance::Text("after the update".into())));
    assert_eq!(r.notices.len(), 1, "the list shows nothing: {r:?}");
    assert!(r.left >= 1, "the list waits for the app: {r:?}");

    // bob's app opens: the spool is processed, the text is there once, and reactions to alice go through
    p.bob.start();
    p.bob.unlock();
    wait_until("the spool to be drained", T, || spooled(&p.bob) == 0);
    assert_eq!(
        texts_in(&p.bob, "alice"),
        ["before the update", "after the update"]
    );
    wait_until("bob to take reactions to alice", T, || {
        react(&p.bob).get("ok").is_some()
    });
}

/// One owner request (x-control/9) on a fresh connection with a held session: the reply's `ok`.
fn owner_ok(n: &Node, req: serde_json::Value) -> serde_json::Value {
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
            assert!(v.get("ok").is_some(), "{req} → {v}");
            return v["ok"].clone();
        }
    }
    panic!("no reply");
}

fn note_text(n: &Node, id: &str) -> Option<String> {
    owner_ok(n, serde_json::json!({"cmd": "notes"}))["notes"]
        .as_array()
        .unwrap()
        .iter()
        .find(|x| x["id"] == id)
        .and_then(|x| x["text"].as_str().map(str::to_string))
}

/// D-216: a note's edit from the owner's computer reaches the sleeping phone as a `note_change`. The extension shows
/// nothing for it and leaves it in the spool for the app (it never commits what nothing there applies); the app applies
/// it when it opens, and the note shows the new words.
#[test]
fn a_notes_change_waits_on_a_sleeping_phone_for_the_app() {
    let id = std::cell::RefCell::new(String::new());
    let mut p = phone_setup(5, None, |a, b| {
        wait_until("bob as alice's own device", T, || {
            owner_ok(a, serde_json::json!({"cmd": "notes"}))["devices"] == 1
        });
        let t = owner_ok(
            a,
            serde_json::json!({"cmd": "note_add", "text": "Buy milk"}),
        );
        let note = t["id"].as_str().unwrap().to_string();
        wait_until("the note on bob", T, || note_text(b, &note).is_some());
        *id.borrow_mut() = note;
    });
    let id = id.into_inner();
    let before = p.server.blobs();
    owner_ok(
        &p.alice,
        serde_json::json!({"cmd": "note_edit", "id": id, "text": "Buy oat milk"}),
    );
    wait_until("the change in bob's mailbox", T, || {
        p.server.blobs() > before
    });
    let mut last = p.server.blobs();
    let mut since = Instant::now();
    wait_until("alice's pass to settle", T, || {
        let n = p.server.blobs();
        if n != last {
            last = n;
            since = Instant::now();
        }
        since.elapsed() >= Duration::from_secs(1)
    });
    let r = done(extension::run(&cfg(&p.bob)));
    assert!(r.notices.is_empty(), "a note's change shows nothing: {r:?}");
    assert!(r.left >= 1, "the change waits for the app: {r:?}");
    p.bob.start();
    p.bob.unlock();
    wait_until("the edit on the phone", T, || {
        note_text(&p.bob, &id).as_deref() == Some("Buy oat milk")
    });
}

// The phone locked (D-164, amended 2026-12-06): the store split in two files, the history under a key only the unlock
// slot gives (the keychain's unlock key, available while the phone is unlocked), the device slot holding the receive
// store's keys only.

const UNLOCK_KEY: [u8; 32] = [0x3c; 32];

/// bob's store split and his slots written as the app's first unlock after the update does it.
fn split(p: &Phone) {
    use antenna_core::keystore::{self, slots};
    let ks = keystore::read(&p.bob.dir).unwrap();
    let root = keystore::unlock_bytes(&ks, p.bob.password.as_bytes()).unwrap();
    antenna_core::store::split::migrate(&p.bob.dir, &root.db_key(), &root.history_key()).unwrap();
    slots::device_set_receive(&p.bob.dir, &DEVICE_KEY, &root, &ks).unwrap();
    slots::unlock_set(&p.bob.dir, &UNLOCK_KEY, &root, &ks).unwrap();
}

/// The extension's run while the phone is unlocked (its keychain gives the unlock key).
fn cfg_unlocked(bob: &Node) -> extension::Config {
    extension::Config {
        unlock_key: Some(antenna_core::keystore::slots::DeviceKey::new(
            zeroize::Zeroizing::new(UNLOCK_KEY),
        )),
        ..cfg(bob)
    }
}

/// While the phone is locked, the extension reads a new text and says who wrote what, as before; but nothing it holds
/// opens the history (the earlier messages): the device slot gives only the receive store's keys, and with them the
/// history's file does not open and the receive store has no message. The text waits in the spool, unkept. The first
/// run with the phone unlocked commits it into the history, without a second notification, and the spool is empty.
/// Negative control (seen failing once): with the device slot sealing the root key as before the split, the history
/// opened with what the slot gave.
#[test]
fn the_extension_cannot_open_the_history_while_the_phone_is_locked() {
    use antenna_core::{
        keystore::{self, slots},
        store::Db,
    };
    let mut p = phone_setup(3, None, |alice, bob| {
        alice.json(&["send", "bob", "an earlier message"]);
        wait_until("bob to have the earlier message", T, || {
            texts_in(bob, "alice") == ["an earlier message"]
        });
    });
    split(&p);
    send_to_sleeping(&p, "dinner at seven?");

    let r = done(extension::run(&cfg(&p.bob)));
    let n = text_notices(&r);
    assert_eq!(n.len(), 1, "{r:?}");
    assert_eq!(n[0].title.as_deref(), Some("alice"));
    assert_eq!(n[0].glance, Some(Glance::Text("dinner at seven?".into())));
    assert_eq!(p.server.blobs(), 0, "acknowledged once spooled");
    assert_eq!(spooled(&p.bob), 1, "not kept: it waits in the spool");

    // What an "after first unlock" extraction holds: the device key, the files. None of it opens the history
    let ks = keystore::read(&p.bob.dir).unwrap();
    let slots::DeviceOpened::Receive(keys) =
        slots::device_open_any(&p.bob.dir, &DEVICE_KEY, &ks).unwrap()
    else {
        panic!("the device slot of a split store holds no root key");
    };
    for k in [&keys.db, &keys.state, &keys.fingerprint] {
        assert!(
            Db::open_split(&p.bob.dir, &keys.db, k).is_err(),
            "a key from the device slot opened the history"
        );
    }
    // The root key does (the owner's password here): the earlier message is there, in the history
    let root = keystore::unlock_bytes(&ks, p.bob.password.as_bytes()).unwrap();
    let full = Db::open_split(&p.bob.dir, &root.db_key(), &root.history_key()).unwrap();
    let earlier: i64 = full
        .conn()
        .query_row(
            "SELECT count(*) FROM history.messages WHERE body = 'an earlier message'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(earlier, 1);
    drop(full);
    let receive = Db::open_receive(&p.bob.dir, &keys.db).unwrap();
    let n: i64 = receive
        .conn()
        .query_row(
            "SELECT count(*) FROM main.sqlite_master WHERE name = 'messages'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(n, 0, "no message table in the receive store");
    drop(receive);

    // Again while locked: the waiting blob is not read again and not notified again
    let again = done(extension::run(&cfg(&p.bob)));
    assert!(again.notices.is_empty(), "{again:?}");
    assert_eq!(spooled(&p.bob), 1);

    // The phone unlocked: the next run commits it, says nothing again, and the spool is empty
    let unlocked = done(extension::run(&cfg_unlocked(&p.bob)));
    assert!(unlocked.notices.is_empty(), "{unlocked:?}");
    assert_eq!(spooled(&p.bob), 0);
    p.bob.start();
    p.bob.unlock();
    assert_eq!(
        texts_in(&p.bob, "alice"),
        ["an earlier message", "dinner at seven?"]
    );
}

/// A group message on a locked phone says who wrote what where, as on an unlocked one: the group's frame is read in a
/// rolled-back savepoint against the history's tables as empty temporary tables, and the group, its members and the
/// author's link are the receive store's.
#[test]
fn a_group_message_on_a_locked_phone_says_who_wrote_what_and_where() {
    let gid = std::cell::RefCell::new(String::new());
    let mut p = phone_setup(2, None, |alice, bob| {
        let g = alice.json(&["group", "create", "Family"])["group_id"]
            .as_str()
            .unwrap()
            .to_string();
        wait_until("alice invites bob", T, || {
            alice
                .x(&["--json", "group", "invite", &g, "bob"])
                .status
                .success()
        });
        wait_until("bob sees the invitation", T, || {
            group_of(bob, &g)["status"] == "invited"
        });
        bob.json(&["group", "accept", &g]);
        for n in [alice, bob] {
            wait_until(&format!("{} is a member", n.name), T, || {
                group_of(n, &g)["status"] == "member"
                    && group_of(n, &g)["members"].as_array().map_or(0, Vec::len) == 2
            });
        }
        std::thread::sleep(Duration::from_secs(2));
        *gid.borrow_mut() = g;
    });
    split(&p);
    let gid = gid.into_inner();
    let before = p.server.blobs();
    p.alice
        .json(&["group", "send", &gid, "dinner at eight, all of us"]);
    wait_until("alice's frame in bob's mailbox", T, || {
        p.server.blobs() > before
    });
    let r = done(extension::run(&cfg(&p.bob)));
    let n: Vec<&Notice> = r.notices.iter().filter(|n| n.group.is_some()).collect();
    assert_eq!(n.len(), 1, "{r:?}");
    assert_eq!(n[0].title.as_deref(), Some("alice"));
    assert_eq!(n[0].group.as_deref(), Some("Family"));
    assert_eq!(
        n[0].glance,
        Some(Glance::Text("dinner at eight, all of us".into()))
    );
    p.bob.start();
    p.bob.unlock();
    wait_until("bob's app to read the group message", T, || {
        p.bob.json(&["group", "messages", &gid, "--limit", "10"])["messages"]
            .as_array()
            .is_some_and(|m| m.iter().any(|m| m["text"] == "dinner at eight, all of us"))
    });
}

/// A family member's wake rings a locked phone as an unlocked one: the wake is read, its ring decided, and all of it
/// rolled back; the ring's notice names the wake by its message ID.
#[test]
fn a_family_wake_rings_a_locked_phone() {
    let p = phone_with(2, Some("family"));
    split(&p);
    let before = p.server.blobs();
    let r = p.alice.json(&["ring", "bob"]);
    assert_eq!(r["type"], "ring_state", "{r}");
    wait_until("alice's wake in bob's mailbox", T, || {
        p.server.blobs() > before
    });
    let r = done(extension::run(&cfg(&p.bob)));
    let rings: Vec<&Notice> = r
        .notices
        .iter()
        .filter(|n| n.level == NoticeLevel::Ring)
        .collect();
    assert_eq!(rings.len(), 1, "{r:?}");
    assert_eq!(rings[0].title.as_deref(), Some("alice"));
    assert_eq!(rings[0].id.as_ref().map(String::len), Some(64));
}

/// The worst night (D-164 as amended 2026-12-06): 300 texts wait while the phone is locked. Each run of the extension
/// takes one `get` of the mailboxes (at most 64 blobs a mailbox, as before), reads only what it spooled, each blob from
/// the ratchet as committed (nothing is committed, so nothing is replayed), and stays within the extension's 20 s; the
/// runs together notify every text once. A run with nothing new reads nothing again. Prints the times; with
/// ANTENNA_NSE_PROBE (the `nse_probe` example's binary) the first run is that process under `/usr/bin/time -l` on a Mac,
/// which prints the extension's peak memory footprint.
#[test]
fn three_hundred_texts_on_a_locked_phone_fit_the_extensions_time() {
    let p = phone(3);
    split(&p);
    let before = p.server.blobs();
    for i in 0..300 {
        p.alice.json(&[
            "send",
            "bob",
            &format!("text {i} of the night"),
            "--wait",
            "0",
        ]);
    }
    wait_until(
        "the 300 copies in bob's mailbox",
        Duration::from_secs(300),
        || p.server.blobs() >= before + 300,
    );
    let mut texts: Vec<String> = vec![];
    let mut runs = vec![];
    if let Some(probe) = std::env::var_os("ANTENNA_NSE_PROBE") {
        let key = DEVICE_KEY
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect::<String>();
        let t = Instant::now();
        let out = std::process::Command::new("/usr/bin/time")
            .arg("-l")
            .arg(&probe)
            .arg(&p.bob.dir)
            .arg(&key)
            .output()
            .unwrap();
        runs.push(t.elapsed());
        let err = String::from_utf8_lossy(&out.stderr);
        for line in err.lines().filter(|l| {
            l.contains("peak memory footprint") || l.contains("maximum resident set size")
        }) {
            eprintln!("nse_probe: {}", line.trim());
        }
        let report: Value = serde_json::from_slice(&out.stdout).unwrap();
        texts.extend(
            report["notices"]
                .as_array()
                .unwrap()
                .iter()
                .filter(|n| n["kind"] == "text")
                .map(|n| n["text"].as_str().unwrap_or("").to_string()),
        );
    }
    for _ in 0..20 {
        if p.server.blobs() == 0 && !runs.is_empty() {
            break;
        }
        let t = Instant::now();
        let r = done(extension::run(&cfg(&p.bob)));
        runs.push(t.elapsed());
        texts.extend(text_notices(&r).into_iter().filter_map(|n| match n.glance {
            Some(Glance::Text(t)) => Some(t),
            _ => None,
        }));
    }
    let locked = texts.len();
    assert!(
        spooled(&p.bob) >= 300,
        "all of them wait in the spool, none kept"
    );
    let slowest = runs.iter().max().copied().unwrap_or_default();
    assert!(slowest < Duration::from_secs(20), "{runs:?}");
    let t = Instant::now();
    let again = done(extension::run(&cfg(&p.bob)));
    let idle = t.elapsed();
    assert!(again.notices.is_empty(), "{again:?}");
    eprintln!(
        "300 texts on a locked phone: {} runs, the slowest {slowest:?}, all {:?}; a run with nothing new {idle:?}",
        runs.len(),
        runs.iter().sum::<Duration>()
    );
    // The phone unlocked: the runs commit them all, and notify only what no locked run decided (a contact's
    // per-minute limit held some back), so every text is notified exactly once
    let mut unlocked_runs = vec![];
    for _ in 0..5 {
        let t = Instant::now();
        let r = done(extension::run(&cfg_unlocked(&p.bob)));
        unlocked_runs.push(t.elapsed());
        texts.extend(text_notices(&r).into_iter().filter_map(|n| match n.glance {
            Some(Glance::Text(t)) => Some(t),
            _ => None,
        }));
        if spooled(&p.bob) <= 1 {
            break;
        }
    }
    let mut unique = texts.clone();
    unique.sort();
    unique.dedup();
    assert_eq!(unique.len(), 300, "every text notified");
    assert_eq!(texts.len(), 300, "and once");
    eprintln!(
        "{locked} notified while locked, {} at the unlock; the unlocked runs: {unlocked_runs:?}",
        300 - locked
    );
}

/// The commits of bob's split store so far, from his log: (both files, the receive store alone, the history alone).
fn commits(bob: &Node) -> (usize, usize, usize) {
    let log = bob.log();
    (
        log.matches("store commit: both files").count(),
        log.matches("store commit: the receive store").count(),
        log.matches("store commit: the history").count(),
    )
}

/// Waits until bob's store has made no commit for 2 s (at most 30 s), and returns what it made since `from`.
fn settled(bob: &Node, from: (usize, usize, usize)) -> (usize, usize, usize) {
    let mut last = commits(bob);
    let mut since = Instant::now();
    let t = Instant::now();
    while since.elapsed() < Duration::from_secs(2) && t.elapsed() < Duration::from_secs(30) {
        std::thread::sleep(Duration::from_millis(200));
        let now = commits(bob);
        if now != last {
            last = now;
            since = Instant::now();
        }
    }
    (last.0 - from.0, last.1 - from.1, last.2 - from.2)
}

/// A measurement (D-164 as amended 2026-12-06): how many commits each kind of message makes on a phone's split store,
/// and which file each writes. bob's daemon runs on the split store with its commits logged; each flow is run, then
/// counted once the store is quiet. Run by hand:
/// `cargo test -p antenna-cli --test extension -- --ignored --nocapture commits_per_message`.
#[test]
#[ignore = "a measurement, run by hand"]
fn commits_per_message_on_a_split_store() {
    let gid = std::cell::RefCell::new(String::new());
    let mut p = phone_setup(3, None, |alice, bob| {
        let g = alice.json(&["group", "create", "Family"])["group_id"]
            .as_str()
            .unwrap()
            .to_string();
        wait_until("alice invites bob", T, || {
            alice
                .x(&["--json", "group", "invite", &g, "bob"])
                .status
                .success()
        });
        wait_until("bob sees the invitation", T, || {
            group_of(bob, &g)["status"] == "invited"
        });
        bob.json(&["group", "accept", &g]);
        for n in [alice, bob] {
            wait_until(&format!("{} is a member", n.name), T, || {
                group_of(n, &g)["status"] == "member"
            });
        }
        std::thread::sleep(Duration::from_secs(2));
        *gid.borrow_mut() = g;
    });
    let gid = gid.into_inner();
    split(&p);
    p.bob.extra_env.push((
        "ANTENNAD_LOG".into(),
        "warn,antenna_core=debug,antenna_core::store::split=trace,antennad=info".into(),
    ));
    p.bob.start();
    p.bob.unlock();
    let idle = settled(&p.bob, commits(&p.bob));
    let mut rows = vec![("(the open, until quiet)", idle)];

    let from = commits(&p.bob);
    p.alice
        .json(&["send", "bob", "a text to count", "--wait", "0"]);
    wait_until("bob to have the text", T, || {
        texts_in(&p.bob, "alice")
            .iter()
            .any(|t| t == "a text to count")
    });
    rows.push(("a 1:1 text received", settled(&p.bob, from)));

    let from = commits(&p.bob);
    p.bob
        .json(&["send", "alice", "a reply to count", "--wait", "0"]);
    wait_until("alice to have the reply", T, || {
        texts_in(&p.alice, "bob")
            .iter()
            .any(|t| t == "a reply to count")
    });
    rows.push(("a 1:1 text sent", settled(&p.bob, from)));

    let from = commits(&p.bob);
    p.alice
        .json(&["group", "send", &gid, "a group text to count"]);
    wait_until("bob to have the group text", T, || {
        p.bob.json(&["group", "messages", &gid, "--limit", "10"])["messages"]
            .as_array()
            .is_some_and(|m| m.iter().any(|m| m["text"] == "a group text to count"))
    });
    rows.push(("a group text received", settled(&p.bob, from)));

    let seq = p.bob.json(&["history", "alice", "--limit", "50"])["messages"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|m| m["seq"].as_i64())
        .max()
        .unwrap();
    let from = commits(&p.bob);
    let r = raw_owner(
        &p.bob,
        serde_json::json!({"cmd": "mark_read", "contact": "alice", "up_to_seq": seq}),
    );
    assert!(r.get("ok").is_some(), "{r}");
    rows.push(("a read mark", settled(&p.bob, from)));

    let png = p.alice.links().join("dot.png");
    std::fs::create_dir_all(png.parent().unwrap()).unwrap();
    std::fs::write(
        &png,
        data_encoding::BASE64
            .decode(b"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==")
            .unwrap(),
    )
    .unwrap();
    let from = commits(&p.bob);
    p.alice.json(&["share", "bob", png.to_str().unwrap()]);
    wait_until("bob to have the file's offer", T, || {
        p.bob.json(&["history", "alice", "--limit", "50"])["messages"]
            .as_array()
            .is_some_and(|m| m.iter().any(|m| m["kind"] == "file"))
    });
    rows.push(("a file received (a 1×1 picture)", settled(&p.bob, from)));

    eprintln!("commits on bob's split store (both files / the receive store / the history):");
    for (what, (b, r, h)) in &rows {
        eprintln!("  {what}: {b} / {r} / {h}");
    }
    for l in p.bob.log().lines().filter(|l| l.contains("store commit:")) {
        eprintln!("    {}", l.split("store commit: ").nth(1).unwrap_or(""));
    }
}

/// A 1:1 text on a phone's split store costs one commit over both files (the ratchet and the message together), and
/// the mailbox's cursor goes in one commit with its count; one sent, one commit over both files. Each commit there
/// waits for its own `fsync`s (D-164 as amended 2026-12-06). Negative control (seen failing once): the cursor and its
/// count in two commits.
#[test]
fn a_text_on_a_split_store_is_one_commit_over_both_files() {
    let mut p = phone(3);
    split(&p);
    p.bob.extra_env.push((
        "ANTENNAD_LOG".into(),
        "warn,antenna_core=debug,antenna_core::store::split=trace,antennad=info".into(),
    ));
    p.bob.start();
    p.bob.unlock();
    settled(&p.bob, commits(&p.bob));
    let commit_lines = |from: usize| -> Vec<String> {
        p.bob.log()[from..]
            .lines()
            .filter_map(|l| l.split("store commit: ").nth(1).map(str::to_string))
            .collect()
    };
    let mark = p.bob.log().len();
    p.alice
        .json(&["send", "bob", "a text to count", "--wait", "0"]);
    wait_until("bob to have the text", T, || {
        texts_in(&p.bob, "alice")
            .iter()
            .any(|t| t == "a text to count")
    });
    settled(&p.bob, commits(&p.bob));
    let got = commit_lines(mark);
    let both: Vec<&String> = got.iter().filter(|l| l.starts_with("both files")).collect();
    assert_eq!(both.len(), 1, "received: {got:?}");
    assert!(
        both[0].contains("messages") && both[0].contains("sig_session"),
        "{got:?}"
    );
    // The cursor and then its count, each a commit of its own
    assert!(
        !got.windows(2)
            .any(|w| w[0] == "the receive store (mbx_boxes)"
                && w[1] == "the receive store (mbx_epochs)"),
        "the cursor and its count apart: {got:?}"
    );
    let mark = p.bob.log().len();
    p.bob
        .json(&["send", "alice", "a reply to count", "--wait", "0"]);
    wait_until("alice to have the reply", T, || {
        texts_in(&p.alice, "bob")
            .iter()
            .any(|t| t == "a reply to count")
    });
    settled(&p.bob, commits(&p.bob));
    let got = commit_lines(mark);
    let both: Vec<&String> = got.iter().filter(|l| l.starts_with("both files")).collect();
    assert_eq!(both.len(), 1, "sent: {got:?}");
    assert!(
        both[0].contains("outbox") && both[0].contains("messages"),
        "{got:?}"
    );
    eprintln!("a text sent: {got:?}");
}
