// SPDX-License-Identifier: AGPL-3.0-only
//! A file through the mailbox (D-187): the ciphertext goes into the contact's mailbox in pieces as it is sent, so the
//! contact gets the file without the sender being online, as a message (D-181). Two real `antennad` and the M1
//! `antenna-server` in the test process on loopback (plain HTTP only through the debug-only `--test-mailbox-http`, as
//! in `mailbox.rs`).
//!
//! Run: `cargo build -p antennad -p antenna-cli && cargo test -p antenna-cli --test file_mailbox`.

// Live daemons over the control socket (not on Windows before W1, D-134); the file check needs the worker sandbox
// (D-P-12), so on other OSes files never reach "checked".
#![cfg(any(target_os = "linux", target_os = "macos"))]

mod common;

use std::{
    sync::mpsc,
    time::{Duration, Instant},
};

use common::*;
use serde_json::Value;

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

    /// The blobs the server holds, and their bytes.
    fn blobs(&self) -> (usize, u64) {
        let c = rusqlite::Connection::open_with_flags(
            self.dir.path().join(antenna_server::STORE_FILE),
            rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY,
        )
        .unwrap();
        c.query_row(
            "SELECT count(*), coalesce(sum(length(data)), 0) FROM blob",
            [],
            |r| Ok((r.get::<_, i64>(0)? as usize, r.get::<_, i64>(1)? as u64)),
        )
        .unwrap()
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

fn file(n: &Node, id: &str) -> Value {
    n.json(&["files", "pending", "--all"])["files"]
        .as_array()
        .unwrap()
        .iter()
        .find(|f| f["id"] == id)
        .cloned()
        .unwrap_or(Value::Null)
}

/// The owner's test of 2026-12-01: a 1.5 MB photo sat on "Downloading…" because the contact pulled it from the
/// sender's node, which slept. Now bob is away when alice sends; alice's node is gone before bob's comes back; bob
/// still gets the file, from his mailbox, and alice saw it `sent` and on the server, never offered or withdrawn.
/// Negative control (seen failing once): `mbx_file_queue` answering `None` (no pieces put): bob's file stayed
/// `offered`.
#[test]
fn a_file_sent_to_a_contact_who_is_away_comes_from_the_mailbox_with_the_sender_gone() {
    let root = tempfile::tempdir().unwrap();
    let server = MbxServer::start();
    let node = |name: &str| {
        let mut n = Node::new(root.path(), name, Net::Local);
        n.extra_args = vec!["--test-mailbox-http".into()];
        n.start();
        n.init();
        n
    };
    let mut alice = node("alice");
    let mut bob = node("bob");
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
    alice.send("bob", "a photo follows");
    bob.send("alice", "ok");

    // bob's phone sleeps
    bob.stop();
    std::thread::sleep(Duration::from_secs(1));
    let (before, _) = server.blobs();
    // 1.5 MB that no check reads as anything: 21 pieces of 72 KiB
    let data: Vec<u8> = (0..1_500_000u32)
        .map(|i| (i.wrapping_mul(2_654_435_761) >> 13) as u8)
        .collect();
    let src = root.path().join("IMG_2069.dat");
    std::fs::write(&src, &data).unwrap();
    let t = Instant::now();
    let v = alice.json(&["share", "bob", src.to_str().unwrap()]);
    assert_eq!(v["state"], "sent", "{v}");
    assert_eq!(v["mailbox"]["state"], "putting", "{v}");
    assert_eq!(v["mailbox"]["total"], 21, "{v}");
    let id = v["id"].as_str().unwrap().to_string();
    // The offer and the 21 pieces are on the server, without bob
    wait_until("the pieces on the server", T, || {
        server.blobs().0 > before + 21
    });
    let put = t.elapsed();
    let (n, bytes) = server.blobs();
    eprintln!(
        "1.5 MB: {} blob(s), {bytes} bytes on the server in {put:?}",
        n - before
    );
    // Sent is sent: it cannot be called back from the contact's server
    let mut c = alice.cmd();
    c.args(["--json", "files", "withdraw", &id]);
    let out = c.output().unwrap();
    assert_eq!(
        out.status.code(),
        Some(77),
        "{}",
        String::from_utf8_lossy(&out.stdout)
    );
    assert_eq!(last_json(&out.stdout)["error"], "forbidden");

    // alice's node is gone; bob's comes back and has the file from his mailbox
    alice.stop();
    bob.start();
    bob.unlock();
    let t = Instant::now();
    let mut seen = Value::Null;
    wait_until("bob's file checked", Duration::from_secs(90), || {
        seen = file(&bob, &id);
        seen["state"] == "checked"
    });
    eprintln!(
        "bob had the file checked {:?} after his unlock",
        t.elapsed()
    );
    let acc = bob.json(&["files", "accept", &id]);
    assert_eq!(acc["state"], "accepted", "{acc}");
    let saved = std::fs::read(acc["saved_path"].as_str().unwrap()).unwrap();
    assert!(saved == data, "bit-identical");
    assert!(
        bob.log().contains("joined from 21 mailbox piece(s)"),
        "the file came from the mailbox"
    );
}

/// A minimal PDF with one line of text (its xref offsets computed for real).
fn plain_pdf(text: &str) -> Vec<u8> {
    let content = format!("BT /F1 18 Tf 20 150 Td ({text}) Tj ET");
    let objects = [
        "<< /Type /Catalog /Pages 2 0 R >>".to_string(),
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>".into(),
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 400 200] /Contents 4 0 R >>".into(),
        format!(
            "<< /Length {} >>\nstream\n{content}\nendstream",
            content.len()
        ),
    ];
    let mut out = b"%PDF-1.7\n".to_vec();
    let mut offs = Vec::new();
    for (i, o) in objects.iter().enumerate() {
        offs.push(out.len());
        out.extend_from_slice(format!("{} 0 obj\n{o}\nendobj\n", i + 1).as_bytes());
    }
    let xref = out.len();
    out.extend_from_slice(
        format!("xref\n0 {}\n0000000000 65535 f \n", objects.len() + 1).as_bytes(),
    );
    for o in offs {
        out.extend_from_slice(format!("{o:010} 00000 n \n").as_bytes());
    }
    out.extend_from_slice(
        format!(
            "trailer\n<< /Size {} /Root 1 0 R >>\nstartxref\n{xref}\n%%EOF\n",
            objects.len() + 1
        )
        .as_bytes(),
    );
    out
}

/// D-165 as built (2026-12-02), the field report of the rig iPhone: a PDF a person sends through the mailbox while the
/// phone sleeps, and the sender is gone when it wakes, is saved on the phone without an accept and unopened (a phone's
/// check takes no PDF: `--test-phone-check`), at level 3 and from the owner's own computer at level 5, whose own rules
/// used to hold the unchecked file. Negative control (seen failing once): without the standing word for an unopened
/// file (`OwnerForce::persons_file_unopened`), the accept was refused and the PDF stayed `checked`.
#[test]
fn a_persons_pdf_through_the_mailbox_is_saved_on_a_phone_without_an_accept() {
    for level in [3u8, 5] {
        let root = tempfile::tempdir().unwrap();
        let server = MbxServer::start();
        let node = |name: &str, phone: bool| {
            let mut n = Node::new(root.path(), name, Net::Local);
            n.extra_args = vec!["--test-mailbox-http".into()];
            if phone {
                n.extra_args.push("--test-phone-check".into());
            }
            // The rule under test: no hold for a person's files
            n.hold_person_files = false;
            n.start();
            n.init();
            n
        };
        let mut alice = node("alice", false);
        let mut bob = node("bob", true);
        for n in [&alice, &bob] {
            n.owner_json(&["mailbox", "on", "--server", &server.url]);
        }
        pair(&alice, &bob, level);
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
        alice.send("bob", "the contract follows");
        bob.send("alice", "ok");

        bob.stop();
        std::thread::sleep(Duration::from_secs(1));
        let (before, _) = server.blobs();
        let data = plain_pdf("Contract 42");
        let src = root.path().join("contract.pdf");
        std::fs::write(&src, &data).unwrap();
        let v = alice.json(&["share", "bob", src.to_str().unwrap()]);
        assert_eq!(v["state"], "sent", "{v}");
        let id = v["id"].as_str().unwrap().to_string();
        // The offer and the PDF's one piece are on the server, without bob
        wait_until("the piece on the server", T, || {
            server.blobs().0 > before + 1
        });
        alice.stop();
        bob.start();
        bob.unlock();
        let mut seen = Value::Null;
        wait_until(
            &format!("level {level}: the PDF saved by itself"),
            Duration::from_secs(90),
            || {
                seen = file(&bob, &id);
                seen["state"] == "accepted"
            },
        );
        let saved = std::fs::read(seen["saved_path"].as_str().unwrap()).unwrap();
        assert!(saved == data, "level {level}: bit-identical");
        assert_eq!(
            seen["verdict"], "failed",
            "never opened: no check ran: {seen}"
        );
    }
}

fn corpus(file: &str) -> std::path::PathBuf {
    std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../antenna-files/tests/corpus/media")
        .join(file)
}

/// How the phone and the computer became contacts.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Added {
    /// A code both sides typed (`pair`): active at once.
    ByCode,
    /// The phone joined the computer's link without a code (D-171), as in the night e2e; the computer added it at once
    /// at level 3 (D-206), and the phone is `requested` until it hears so.
    ByLink,
}

/// The phone (`bob`) joins alice's `link` invite with no code: both sides active at once (D-206).
fn add_by_link(alice: &Node, bob: &Node) {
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
        "3",
        "--label",
        "alice",
        "--connect-timeout",
        "10s",
        "--no-wait",
        "--password-stdin",
    ]);
    let mut p = Proc::spawn(cmd);
    p.write_line(&bob.password);
    let (code, r) = p.finish(T);
    assert_eq!(code, 0, "{r}");
    assert_eq!(r["state"], "active", "{r}");
    assert_eq!(alice.contact("bob")["state"], "active");
    assert_eq!(alice.contact("bob")["trust"], 3);
}

/// The night e2e of 2026-12-02 on the iPhone simulator: a JPEG and a PDF a contact at level 3 sends through the
/// mailbox, the sender seeing them "delivered", never showed in the phone's app, not even as offered. Here the phone
/// is `--test-phone-check` (a phone's check: pictures in process, nothing else) and the person's files are not held
/// (the rule of D-165 as built), with the phone's app in the front when the files are sent, or away with the sender
/// gone before it comes back. The phone's owner sees each file through `file` events and in its file list: the photo
/// checked clean and saved, the PDF saved unopened.
fn a_photo_and_a_pdf_reach_a_phone_through_the_mailbox(added: Added, online: bool) {
    let relay = LocalRelay::start();
    let root = tempfile::tempdir().unwrap();
    let server = MbxServer::start();
    let node = |name: &str, phone: bool| {
        let mut n = Node::new(root.path(), name, Net::LocalRelay(relay.url.clone()));
        n.extra_args = vec!["--test-mailbox-http".into()];
        if phone {
            n.extra_args.push("--test-phone-check".into());
        }
        n.hold_person_files = false;
        n.start();
        n.init();
        n
    };
    let mut alice = node("alice", false);
    let mut bob = node("bob", true);
    for n in [&alice, &bob] {
        n.owner_json(&["mailbox", "on", "--server", &server.url]);
    }
    match added {
        Added::ByCode => {
            pair(&alice, &bob, 3);
        }
        Added::ByLink => add_by_link(&alice, &bob),
    }
    // The computer writes at once, as the e2e's driver does
    alice.send("bob", "a photo and a contract follow");
    // The phone's app is open on the chat (a subscription), or the phone is away once both mailboxes are known
    let subscribe = |n: &Node| {
        let mut p = Proc::spawn({
            let mut c = n.cmd();
            c.args(["--json", "events"]);
            c
        });
        p.event("subscribed", T);
        p
    };
    let mut events = online.then(|| subscribe(&bob));
    if added == Added::ByCode {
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
    }
    if !online {
        bob.stop();
        std::thread::sleep(Duration::from_secs(1));
    }
    let (before, _) = server.blobs();
    let jpg = std::fs::read(corpus("poster.jpg")).unwrap();
    let pdf = plain_pdf("Contract 7");
    let mut sent = Vec::new();
    for (name, data) in [("IMG_0001.JPG", &jpg), ("contract.pdf", &pdf)] {
        let src = root.path().join(name);
        std::fs::write(&src, data).unwrap();
        let v = alice.json(&["share", "bob", src.to_str().unwrap()]);
        assert_eq!(v["state"], "sent", "{name}: {v}");
        if added == Added::ByCode {
            assert!(
                !v["mailbox"].is_null(),
                "{name} goes through the mailbox: {v}"
            );
        }
        sent.push((name, data.clone(), v["id"].as_str().unwrap().to_string()));
    }
    if !online {
        // Both offers and their one piece each are on the server, without bob
        wait_until("alice's files in bob's mailbox", T, || {
            server.blobs().0 >= before + 4
        });
        alice.stop();
        bob.start();
        bob.unlock();
    }
    for (name, data, id) in &sent {
        // What the open app hears: the file's own event, saved by itself (a phone that comes back may have it saved
        // before the app subscribes: its list says so)
        if let Some(events) = events.as_mut() {
            events.wait_for(
                &format!("{name}: a `file` event saved"),
                Duration::from_secs(90),
                |v| {
                    v["kind"] == "file"
                        && v["file"]["id"] == id.as_str()
                        && v["file"]["state"] == "accepted"
                },
            );
        }
        // What the app finds when it lists the files
        let mut f = Value::Null;
        wait_until(&format!("{name} saved"), Duration::from_secs(90), || {
            f = file(&bob, id);
            f["state"] == "accepted"
        });
        let saved = std::fs::read(f["saved_path"].as_str().unwrap()).unwrap();
        assert!(&saved == data, "{name}: bit-identical");
    }
    let photo = file(&bob, &sent[0].2);
    assert_eq!(photo["verdict"], "clean", "the photo checked: {photo}");
    let doc = file(&bob, &sent[1].2);
    assert_eq!(doc["verdict"], "failed", "the PDF never opened: {doc}");
    // The chat has both: the offers are in bob's history
    let files_in_history = bob.json(&["history", "alice", "--limit", "50"])["messages"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|m| m["direction"] == "in" && m["kind"] == "file")
        .count();
    assert_eq!(files_in_history, 2);
    if added == Added::ByCode {
        assert!(
            bob.log().contains("joined from 1 mailbox piece(s)"),
            "the files came from the mailbox"
        );
    }
    // And the text that came first reached the open app as a message
    if let Some(events) = &events {
        assert!(
            events
                .seen
                .iter()
                .any(|v| v["kind"] == "message" && v["message"]["direction"] == "in"),
            "the app heard alice's text: {:?}",
            events.seen
        );
    }
}

#[test]
fn a_photo_and_a_pdf_reach_a_phone_in_the_front_through_the_mailbox() {
    a_photo_and_a_pdf_reach_a_phone_through_the_mailbox(Added::ByCode, true);
}

#[test]
fn a_photo_and_a_pdf_reach_a_phone_that_was_away_through_the_mailbox() {
    a_photo_and_a_pdf_reach_a_phone_through_the_mailbox(Added::ByCode, false);
}

#[test]
fn a_photo_and_a_pdf_reach_a_phone_that_added_the_computer_by_its_link() {
    a_photo_and_a_pdf_reach_a_phone_through_the_mailbox(Added::ByLink, true);
}

/// The night e2e's failure, made certain: what the contact sends after adding the phone can reach the phone before the
/// contact's `accepted` frame does (the frame waits for its own retry, the queue goes on the first connection). The
/// phone, still `requested`, stored the text and the file offers and held them: no message event, no file record, the
/// pieces refused for good, and nothing brought them back once the acceptance arrived. A message from the contact on a
/// `requested` link means the contact accepted (an honest contact cannot write before, CONTACTS §6.2), so the phone
/// takes it as the acceptance and then the message as any contact's. Here the computer adds the phone at once by its
/// link (D-206) and its `accepted` never goes (`drop_accepted`, debug builds), so only that rule brings the phone in:
/// first with the computer's mailbox announcement, then the queue of a phone that was away.
#[test]
fn what_the_contact_sends_before_its_acceptance_arrives_reaches_the_phone() {
    let relay = LocalRelay::start();
    let root = tempfile::tempdir().unwrap();
    let server = MbxServer::start();
    let node = |name: &str, phone: bool| {
        let mut n = Node::new(root.path(), name, Net::LocalRelay(relay.url.clone()));
        n.extra_args = vec!["--test-mailbox-http".into()];
        if phone {
            n.extra_args.push("--test-phone-check".into());
        } else {
            n.extra_args
                .extend(["--test-pairing-tamper".into(), "drop_accepted".into()]);
        }
        n.hold_person_files = false;
        n.start();
        n.init();
        n
    };
    let alice = node("alice", false);
    let mut bob = node("bob", true);
    for n in [&alice, &bob] {
        n.owner_json(&["mailbox", "on", "--server", &server.url]);
    }
    // The phone joins by the link and goes away; the computer added it at once, and its `accepted` frame is lost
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
        "3",
        "--label",
        "alice",
        "--connect-timeout",
        "10s",
        "--no-wait",
        "--password-stdin",
    ]);
    let mut p = Proc::spawn(cmd);
    p.write_line(&bob.password);
    let (code, r) = p.finish(T);
    assert_eq!(code, 0, "{r}");
    assert_eq!(alice.contact("bob")["state"], "active");
    // The frame never comes: what alice's link sends first (her mailbox announcement) is her acceptance
    wait_until(
        "the phone takes alice's first message as her acceptance",
        T,
        || bob.contact("alice")["state"] == "active",
    );
    bob.stop();
    // The computer writes and sends a photo and a PDF: they wait in its queue (the phone has no mailbox it knows)
    alice.send("bob", "welcome, a photo and a contract follow");
    let jpg = std::fs::read(corpus("poster.jpg")).unwrap();
    let pdf = plain_pdf("Contract 9");
    let mut sent = Vec::new();
    for (name, data) in [("IMG_0002.JPG", &jpg), ("contract.pdf", &pdf)] {
        let src = root.path().join(name);
        std::fs::write(&src, data).unwrap();
        let v = alice.json(&["share", "bob", src.to_str().unwrap()]);
        assert_eq!(v["state"], "sent", "{name}: {v}");
        sent.push((name, data.clone(), v["id"].as_str().unwrap().to_string()));
    }
    // The phone is back and writes: its connection carries the computer's queue at once
    bob.start();
    bob.unlock();
    let mut events = Proc::spawn({
        let mut c = bob.cmd();
        c.args(["--json", "events"]);
        c
    });
    events.event("subscribed", T);
    bob.json(&["send", "alice", "back again", "--wait", "0"]);
    for (name, data, id) in &sent {
        let t = Instant::now();
        let f = loop {
            let f = file(&bob, id);
            if f["state"] == "accepted" {
                break f;
            }
            assert!(
                t.elapsed() < Duration::from_secs(90),
                "{name} not saved: {f}; bob's contact: {}; bob's history: {}; bob's log:\n{}",
                bob.contact("alice"),
                bob.json(&["history", "alice", "--limit", "50"]),
                bob.log()
            );
            std::thread::sleep(Duration::from_millis(200));
        };
        let saved = std::fs::read(f["saved_path"].as_str().unwrap()).unwrap();
        assert!(&saved == data, "{name}: bit-identical");
    }
    assert_eq!(bob.contact("alice")["state"], "active");
    // The computer's text reached the open app as a message
    events.wait_for("alice's text as a message", T, |v| {
        v["kind"] == "message"
            && v["message"]["direction"] == "in"
            && v["message"]["text"] == "welcome, a photo and a contract follow"
    });
}
