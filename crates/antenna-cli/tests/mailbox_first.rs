// SPDX-License-Identifier: AGPL-3.0-only
//! A link learns the other side's mailbox without waiting for message traffic (D-162, MAILBOX §4.4): two real
//! `antennad` and the M1 `antenna-server` in the test process on loopback, reached over plain HTTP only because of the
//! debug-only `--test-mailbox-http` (as in `mailbox.rs`).
//!
//! What is checked: a node that goes offline right after pairing, before a single message, still gets a message
//! written to it then, through its mailbox (the announcement goes out before the pairing answers); a mailbox turned on
//! while the contact is offline reaches the contact when it is back, and the contact then writes to it (the
//! announcement waits in the queue, and every new connection exchanges `features` again).

// Live daemons over the control socket: on Windows the daemon does not start before W1 (D-134, WP-4, WP-5).
#![cfg(unix)]

mod common;

use std::time::{Duration, Instant};

use common::*;
use serde_json::Value;

/// The M1 server on its own thread and runtime, in memory, on a free loopback port.
struct MbxServer {
    url: String,
    stop: Option<std::sync::mpsc::Sender<()>>,
    thread: Option<std::thread::JoinHandle<()>>,
}

impl MbxServer {
    fn start() -> Self {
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

fn node(root: &std::path::Path, name: &str) -> Node {
    let mut n = Node::new(root, name, Net::Local);
    n.extra_args = vec!["--test-mailbox-http".into()];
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

fn mailbox_on(n: &Node, server: &str) -> Value {
    n.owner_json(&["mailbox", "on", "--server", server])
}

/// The node's mailbox state for one contact.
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

fn texts(n: &Node, contact: &str) -> Vec<String> {
    n.json(&["history", contact, "--limit", "500"])["messages"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|m| m["direction"] == "in" && m["kind"] == "text")
        .map(|m| m["text"].as_str().unwrap().to_string())
        .collect()
}

/// The status of the outgoing message `text`.
fn status(n: &Node, contact: &str, text: &str) -> String {
    n.json(&["history", contact, "--limit", "500"])["messages"]
        .as_array()
        .unwrap()
        .iter()
        .find(|m| m["direction"] == "out" && m["text"] == text)
        .map(|m| m["status"].as_str().unwrap_or_default().to_string())
        .unwrap_or_default()
}

fn send_offline(n: &Node, to: &str, text: &str) {
    n.json(&["send", to, text, "--wait", "0"]);
}

fn restart(n: &mut Node) {
    n.start();
    n.unlock();
}

/// `alice` writes to `bob` while he is offline; she goes offline too and he, back, gets it from the server alone.
fn through_the_mailbox_only(alice: &mut Node, bob: &mut Node, text: &str) {
    send_offline(alice, "bob", text);
    // This message's own status, not the link's count: an announcement of alice's that is still queued has a copy
    // there too
    wait_until("alice's copy in bob's mailbox", T, || {
        status(alice, "bob", text) == "in_mailbox"
    });
    alice.stop();
    restart(bob);
    wait_until("bob to read his mailbox", T, || {
        texts(bob, "alice") == [text]
    });
}

/// Negative control (seen failing): `start_paired_link` without `mbx_after_pairing`: alice never learns bob's mailbox
/// and her message only waits in her queue.
#[test]
fn a_node_that_goes_offline_right_after_pairing_gets_messages_through_its_mailbox() {
    let root = tempfile::tempdir().unwrap();
    let server = MbxServer::start();
    let mut alice = node(root.path(), "alice");
    let mut bob = node(root.path(), "bob");
    // Both turn it on before they ever meet, as a phone does when its node is created
    mailbox_on(&alice, &server.url);
    mailbox_on(&bob, &server.url);
    pair(&alice, &bob, 3);
    // bob goes to sleep the moment the pairing answers: no message, no other connection
    bob.stop();
    let l = link(&alice, "bob");
    assert_eq!(l["peer_feature"], true, "{l}");
    assert_eq!(
        l["peer_servers"], 1,
        "bob's announcement came with the pairing: {l}"
    );
    assert_eq!(l["writes"], "mailbox", "{l}");
    through_the_mailbox_only(&mut alice, &mut bob, "welcome to the family chat");
}

/// Negative control (seen failing): a `features` exchange that keeps what it learned at pairing
/// (`set_peer_features` ignoring a list once one is known): alice never learns that bob turned his mailbox on.
#[test]
fn a_mailbox_turned_on_while_the_contact_is_offline_reaches_it_when_it_is_back() {
    let root = tempfile::tempdir().unwrap();
    let server = MbxServer::start();
    let mut alice = node(root.path(), "alice");
    let mut bob = node(root.path(), "bob");
    mailbox_on(&alice, &server.url);
    pair(&alice, &bob, 3);
    assert_eq!(link(&alice, "bob")["peer_feature"], false, "bob's is off");
    // alice is away when bob turns his on: his announcement waits for her
    alice.stop();
    mailbox_on(&bob, &server.url);
    restart(&mut alice);
    wait_until("alice to learn bob's mailbox on reconnecting", T, || {
        let l = link(&alice, "bob");
        l["peer_feature"] == true && l["writes"] == "mailbox"
    });
    bob.stop();
    through_the_mailbox_only(&mut alice, &mut bob, "you turned it on, here it is");
}
