// SPDX-License-Identifier: AGPL-3.0-only
//! A quiet pair stays quiet through the mailboxes (D-199): the history summary that answers reading a contact's
//! messages goes once per real read, and never in answer to what the reading itself made the contact put again. Two
//! real `antennad` and the M1 `antenna-server` in the test process on loopback (plain HTTP only through the
//! debug-only `--test-mailbox-http`, as in `mailbox.rs`).
//!
//! Run: `cargo build -p antennad -p antenna-cli && cargo test -p antenna-cli --test mailbox_quiet`.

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

/// The M1 server on its own thread and runtime, its store in memory.
struct MbxServer {
    url: String,
    stop: Option<mpsc::Sender<()>>,
    thread: Option<std::thread::JoinHandle<()>>,
}

impl MbxServer {
    fn start() -> Self {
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
            stop: Some(stop_tx),
            thread: Some(thread),
        }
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

/// The log lines of a summary put into the contact's mailbox and of one read from this side's (D-146).
const PUT_LINE: &str = "history summary in the contact's mailbox";
const GOT_LINE: &str = "history summary from the mailbox";

fn count(n: &Node, line: &str) -> usize {
    n.log().matches(line).count()
}

fn texts(n: &Node, contact: &str, direction: &str) -> Vec<String> {
    n.json(&["history", contact, "--limit", "500"])["messages"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|m| m["direction"] == direction && m["kind"] == "text")
        .map(|m| m["text"].as_str().unwrap().to_string())
        .collect()
}

fn node(root: &std::path::Path, relay: &LocalRelay, name: &str, phone: bool) -> Node {
    let mut n = Node::new(root, name, Net::LocalRelay(relay.url.clone()));
    n.extra_args = vec!["--test-mailbox-http".into()];
    if phone {
        n.extra_args.push("--test-phone-check".into());
    }
    n.hold_person_files = false;
    n.start();
    n.init();
    n
}

/// Nobody writes for `secs`: how many summaries each side put and read meanwhile. Every few seconds the counts so far
/// are printed, so a failing run shows the cadence.
fn idle(a: &Node, b: &Node, secs: u64) -> [usize; 4] {
    let base = [
        count(a, PUT_LINE),
        count(a, GOT_LINE),
        count(b, PUT_LINE),
        count(b, GOT_LINE),
    ];
    let now = || {
        [
            count(a, PUT_LINE) - base[0],
            count(a, GOT_LINE) - base[1],
            count(b, PUT_LINE) - base[2],
            count(b, GOT_LINE) - base[3],
        ]
    };
    for s in 0..secs {
        std::thread::sleep(Duration::from_secs(1));
        if s % 5 == 4 {
            let c = now();
            println!(
                "{}s: {} put {}, read {}; {} put {}, read {}",
                s + 1,
                a.name,
                c[0],
                c[1],
                b.name,
                c[2],
                c[3]
            );
        }
    }
    now()
}

/// Both sides added each other with a code; one message, then nobody writes. `trust_a`, `trust_b`: the level at which
/// each side keeps the other.
fn one_message_then_quiet(trust_a: u8, trust_b: u8) {
    let relay = LocalRelay::start();
    let root = tempfile::tempdir().unwrap();
    let server = MbxServer::start();
    let a = node(root.path(), &relay, "alice", false);
    let b = node(root.path(), &relay, "bob", true);
    for n in [&a, &b] {
        n.owner_json(&["mailbox", "on", "--server", &server.url]);
    }
    pair(&a, &b, 2);
    if trust_a != 2 {
        a.owner_json(&["trust", "bob", &trust_a.to_string()]);
    }
    if trust_b != 2 {
        b.owner_json(&["trust", "alice", &trust_b.to_string()]);
    }
    wait_until("alice to write to bob's mailbox", T, || {
        let st = a.json(&["mailbox"]);
        st["links"]
            .as_array()
            .unwrap()
            .iter()
            .any(|l| l["contact"] == "bob" && l["writes"] == "mailbox")
    });
    a.json(&["send", "bob", "dinner at seven?", "--wait", "0"]);
    wait_until("bob to read it", T, || {
        texts(&b, "alice", "in") == ["dinner at seven?"]
    });
    // What the read itself answers with (at most one summary) settles first
    std::thread::sleep(Duration::from_secs(3));
    let c = idle(&a, &b, 20);
    assert!(
        c.iter().all(|&n| n <= 1),
        "summaries while nobody writes (alice put, read; bob put, read): {c:?}\nalice:\n{}\nbob:\n{}",
        a.log(),
        b.log()
    );
}

#[test]
fn a_quiet_pair_at_level_two_puts_no_summaries() {
    one_message_then_quiet(2, 2);
}

#[test]
fn a_quiet_pair_at_level_three_puts_no_summaries() {
    one_message_then_quiet(3, 3);
}

#[test]
fn a_quiet_pair_at_levels_two_and_three_puts_no_summaries() {
    one_message_then_quiet(3, 2);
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

fn corpus(file: &str) -> std::path::PathBuf {
    std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../antenna-files/tests/corpus/media")
        .join(file)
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

/// The night e2e of 2026-12-02: the phone (`bob`) added the computer by its link without a code, the computer added it
/// at level 3 at once (D-206), and the computer wrote and sent a photo and a PDF at once. After that nobody writes: the
/// summaries stop.
#[test]
fn a_phone_added_by_link_stays_quiet_after_a_text_a_photo_and_a_pdf() {
    let relay = LocalRelay::start();
    let root = tempfile::tempdir().unwrap();
    let server = MbxServer::start();
    let alice = node(root.path(), &relay, "alice", false);
    let bob = node(root.path(), &relay, "bob", true);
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
    alice.send("bob", "a photo and a contract follow");
    let jpg = std::fs::read(corpus("poster.jpg")).unwrap();
    let pdf = plain_pdf("Contract 7");
    let mut sent = Vec::new();
    for (name, data) in [("IMG_0001.JPG", &jpg), ("contract.pdf", &pdf)] {
        let src = root.path().join(name);
        std::fs::write(&src, data).unwrap();
        let v = alice.json(&["share", "bob", src.to_str().unwrap()]);
        assert_eq!(v["state"], "sent", "{name}: {v}");
        sent.push(v["id"].as_str().unwrap().to_string());
    }
    for id in &sent {
        wait_until(&format!("{id} saved"), Duration::from_secs(90), || {
            file(&bob, id)["state"] == "accepted"
        });
    }
    wait_until("bob to have alice's text", T, || {
        texts(&bob, "alice", "in") == ["a photo and a contract follow"]
    });
    std::thread::sleep(Duration::from_secs(3));
    let c = idle(&alice, &bob, 20);
    assert!(
        c.iter().all(|&n| n <= 1),
        "summaries while nobody writes (alice put, read; bob put, read): {c:?}\nalice:\n{}\nbob:\n{}",
        alice.log(),
        bob.log()
    );
}

/// A file goes into the contact's mailbox in pieces (D-187), each its own blob read on its own long-poll wake. A piece
/// is not a history message: the summary that answers reading follows the file's offer, not every piece, or a phone
/// receiving a photo puts a summary into the sender's mailbox every few hundred milliseconds for as long as the pieces
/// keep coming (the night e2e of 2026-12-02: one from the phone about every 0.6 s for 20 s). Negative control (seen
/// failing): every blob read counted as owing a summary, as before, gave 3 to 4 on loopback.
#[test]
fn a_file_through_the_mailbox_is_answered_with_one_summary_not_one_per_piece() {
    let relay = LocalRelay::start();
    let root = tempfile::tempdir().unwrap();
    let server = MbxServer::start();
    let a = node(root.path(), &relay, "alice", false);
    let b = node(root.path(), &relay, "bob", true);
    for n in [&a, &b] {
        n.owner_json(&["mailbox", "on", "--server", &server.url]);
    }
    pair(&a, &b, 3);
    for (x, y) in [(&a, &b), (&b, &a)] {
        wait_until(
            &format!("{} to write to {}'s mailbox", x.name, y.name),
            T,
            || {
                let st = x.json(&["mailbox"]);
                st["links"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .any(|l| l["contact"] == y.name.as_str() && l["writes"] == "mailbox")
            },
        );
    }
    std::thread::sleep(Duration::from_secs(3));
    let put = count(&b, PUT_LINE);
    // 2.5 MB: about 35 pieces of 72 KB
    let data: Vec<u8> = (0..2_500_000u32)
        .map(|i| (i.wrapping_mul(2_654_435_761) >> 13) as u8)
        .collect();
    let src = root.path().join("archive.bin");
    std::fs::write(&src, &data).unwrap();
    let v = a.json(&["share", "bob", src.to_str().unwrap()]);
    assert_eq!(v["state"], "sent", "{v}");
    assert!(
        !v["mailbox"].is_null(),
        "the file goes through the mailbox: {v}"
    );
    wait_until("bob to join the pieces", Duration::from_secs(90), || {
        b.log().contains(" mailbox piece(s)")
    });
    std::thread::sleep(Duration::from_secs(3));
    let puts = count(&b, PUT_LINE) - put;
    println!("bob put {puts} summaries for one file of about 35 pieces");
    assert!(
        puts <= 1,
        "bob answered the pieces with {puts} summaries\nbob:\n{}",
        b.log()
    );
}
