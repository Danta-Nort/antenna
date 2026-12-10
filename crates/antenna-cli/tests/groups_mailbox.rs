// SPDX-License-Identifier: AGPL-3.0-only
//! Group conversations through the mailboxes (PROTOCOL §28.7, D-177, GROUPS.md stage G2; experimental): three real
//! daemons and the M1 mailbox server on loopback, with no two daemons online at the same time once the group is made.
//!
//! Alice (the sequencer) has links with Bob and Carol; Bob and Carol have none with each other. Bob falls asleep;
//! Alice writes alone, Carol reads it alone and answers alone, Alice passes Carol's answer on alone, removes Carol and
//! writes again, then Bob wakes alone and catches up across the removal's epoch in order; Carol wakes alone, learns
//! she is out and reads nothing written after. When Alice and Bob finally meet, nothing arrives twice and Alice's
//! outbox is empty.

// Live daemons over the control socket: on Windows the daemon does not start before W1 (D-134).
#![cfg(unix)]

mod common;

use std::{
    net::SocketAddr,
    time::{Duration, Instant},
};

use common::*;
use serde_json::Value;

const T: Duration = Duration::from_secs(90);

/// The M1 server on its own thread and runtime (as in `tests/mailbox.rs`).
struct MbxServer {
    url: String,
    stop: Option<std::sync::mpsc::Sender<()>>,
    thread: Option<std::thread::JoinHandle<()>>,
}

impl MbxServer {
    fn start() -> Self {
        let listen: SocketAddr = "127.0.0.1:0".parse().unwrap();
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
                    ..Default::default()
                };
                let server = antenna_server::Server::start(cfg).await.unwrap();
                tx.send(server.addr()).unwrap();
                let _ = tokio::task::spawn_blocking(move || stop_rx.recv()).await;
                server.shutdown().await;
            });
        });
        let addr: SocketAddr = rx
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

fn restart(n: &mut Node) {
    n.start();
    n.unlock();
}

fn wait_until(what: &str, mut f: impl FnMut() -> bool) {
    let t = Instant::now();
    while !f() {
        assert!(t.elapsed() < T, "timed out waiting for {what}");
        std::thread::sleep(Duration::from_millis(250));
    }
}

fn mailbox_link(n: &Node, contact: &str) -> Value {
    n.json(&["mailbox"])["links"]
        .as_array()
        .unwrap()
        .iter()
        .find(|l| l["contact"] == contact)
        .cloned()
        .unwrap_or(Value::Null)
}

/// Both sides announced an epoch and applied the other's.
fn wait_epochs(a: &Node, b: &Node) {
    for (x, y) in [(a, b), (b, a)] {
        wait_until(&format!("{} to know {}'s mailbox", x.name, y.name), || {
            let l = mailbox_link(x, &y.name);
            l["announced"] == true && mailbox_link(y, &x.name)["peer_epoch"].as_u64().is_some()
        });
    }
}

fn group(n: &Node, gid: &str) -> Value {
    n.json(&["group", "list"])["groups"]
        .as_array()
        .unwrap()
        .iter()
        .find(|g| g["group_id"] == gid)
        .cloned()
        .unwrap_or(Value::Null)
}

fn count(v: &Value, field: &str) -> u64 {
    v[field].as_u64().unwrap_or(0)
}

fn texts(n: &Node, gid: &str) -> Vec<String> {
    n.json(&["group", "messages", gid, "--limit", "100"])["messages"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|m| m["text"].as_str().map(str::to_string))
        .collect()
}

fn members(n: &Node, gid: &str) -> usize {
    group(n, gid)["members"].as_array().map_or(0, Vec::len)
}

#[test]
fn a_group_works_through_mailboxes_with_no_two_members_online_together() {
    let root = tempfile::tempdir().unwrap();
    let server = MbxServer::start();
    let mut alice = node(root.path(), "alice");
    let mut bob = node(root.path(), "bob");
    let mut carol = node(root.path(), "carol");
    pair(&alice, &bob, 3);
    pair(&alice, &carol, 3);
    for n in [&alice, &bob, &carol] {
        n.owner_json(&["mailbox", "on", "--server", &server.url]);
    }
    wait_epochs(&alice, &bob);
    wait_epochs(&alice, &carol);

    let gid = alice.json(&["group", "create", "Family"])["group_id"]
        .as_str()
        .unwrap()
        .to_string();
    for c in ["bob", "carol"] {
        wait_until(&format!("alice invites {c}"), || {
            alice
                .x(&["--json", "group", "invite", &gid, c])
                .status
                .success()
        });
    }
    for n in [&bob, &carol] {
        wait_until(&format!("{} sees the invitation", n.name), || {
            group(n, &gid)["status"] == "invited"
        });
        n.json(&["group", "accept", &gid]);
    }
    for n in [&alice, &bob, &carol] {
        wait_until(&format!("{} has three members", n.name), || {
            group(n, &gid)["status"] == "member" && members(n, &gid) == 3
        });
    }
    wait_until("alice's outbox to empty while everyone is online", || {
        count(&group(&alice, &gid), "waiting") == 0
    });

    // Bob falls asleep for the rest of the story; Carol too. From here no two daemons are online together.
    bob.stop();
    carol.stop();
    alice.json(&["group", "send", &gid, "a1: dinner at 8"]);
    wait_until("alice's frame in both mailboxes", || {
        count(&group(&alice, &gid), "in_mailbox") == 2
    });
    alice.stop();

    restart(&mut carol);
    wait_until("carol to read alice's message alone", || {
        texts(&carol, &gid) == ["a1: dinner at 8"]
    });
    carol.json(&["group", "send", &gid, "c1: I'll bring dessert"]);
    // Her frame for Bob goes to Alice, who has the link with him (D-156)
    wait_until("carol's frame in alice's mailbox", || {
        count(&group(&carol, &gid), "in_mailbox") == 1
    });
    // The acknowledgement after reading (level 3) also goes into Alice's mailbox
    std::thread::sleep(Duration::from_secs(3));
    carol.stop();

    restart(&mut alice);
    wait_until("alice to read carol's answer alone", || {
        texts(&alice, &gid).contains(&"c1: I'll bring dessert".to_string())
    });
    alice.json(&["group", "remove", &gid, "carol"]);
    alice.json(&["group", "send", &gid, "a2: just the two of us"]);
    // To Bob: a1, Carol's c1 passed on, the commit and a2; to Carol: the commit (a1 was acknowledged by her)
    wait_until("alice's frames in the mailboxes", || {
        let g = group(&alice, &gid);
        count(&g, "waiting") == 5 && count(&g, "in_mailbox") == 5
    });
    let epoch = group(&alice, &gid)["epoch"].as_u64().unwrap();
    alice.stop();

    restart(&mut bob);
    wait_until("bob to catch up alone, in order", || {
        texts(&bob, &gid).len() == 3
    });
    assert_eq!(
        texts(&bob, &gid),
        [
            "a1: dinner at 8",
            "c1: I'll bring dessert",
            "a2: just the two of us"
        ]
    );
    let g = group(&bob, &gid);
    assert_eq!(g["epoch"].as_u64(), Some(epoch), "{g}");
    assert_eq!(members(&bob, &gid), 2);
    std::thread::sleep(Duration::from_secs(3));
    bob.stop();

    restart(&mut carol);
    wait_until("carol to learn she is out", || {
        group(&carol, &gid)["status"] == "left"
    });
    std::thread::sleep(Duration::from_secs(3));
    assert_eq!(
        texts(&carol, &gid),
        ["a1: dinner at 8", "c1: I'll bring dessert"],
        "nothing written after her removal reaches her"
    );
    std::thread::sleep(Duration::from_secs(2));
    carol.stop();

    // Alice and Bob meet: the acknowledgements in Alice's mailbox empty her outbox, and nothing arrives twice
    restart(&mut alice);
    restart(&mut bob);
    wait_until("alice's outbox to empty", || {
        count(&group(&alice, &gid), "waiting") == 0
    });
    bob.json(&["group", "send", &gid, "b1: see you"]);
    wait_until("bob's message directly", || {
        texts(&alice, &gid).contains(&"b1: see you".to_string())
    });
    assert_eq!(texts(&bob, &gid).len(), 4, "{:?}", texts(&bob, &gid));
    assert_eq!(texts(&alice, &gid), texts(&bob, &gid));
}
