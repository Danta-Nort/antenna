// SPDX-License-Identifier: AGPL-3.0-only
//! Offline mailboxes, stage M2 of `docs/MAILBOX.md` (D-144; experimental): two real `antennad` and the M1
//! `antenna-server` in the test process on loopback, like the local relay of D-36. The daemons reach it over plain
//! HTTP only because of the debug-only `--test-mailbox-http`.
//!
//! What is checked: messages written while the recipient is offline arrive through its mailbox in both directions,
//! without duplicates when the sides meet directly later; a server that loses everything loses no message, and the
//! recipient replaces the lost mailbox with a new epoch; a rotation deletes the old mailbox once the contact writes to
//! the new one; at levels 1–2 a node writes only to servers of its own or that its owner trusts (MAILBOX §4.10); a
//! contact a node keeps at level 1 cannot tell it online from off, because its link sleeps (MAILBOX §9.5, D-145); two
//! sides that keep each other at level 1 and never meet directly verify their copies and empty their queues through the
//! mailboxes (MAILBOX §17, D-146); a
//! message with a copy in the contact's mailbox is `in_mailbox` for `x-control/8` clients and `queued` for older ones
//! (D-147).

// Live daemons over the control socket: on Windows the daemon does not start before W1 (D-134, WP-4, WP-5).
#![cfg(unix)]

mod common;

use std::{
    net::SocketAddr,
    time::{Duration, Instant},
};

use common::*;
use serde_json::Value;

/// The M1 server on its own thread and runtime, at a fixed loopback port so a fresh one can take its place.
struct MbxServer {
    url: String,
    addr: SocketAddr,
    /// Where the server keeps its store; `None` keeps it in memory, so a restart wipes it.
    data_dir: Option<std::path::PathBuf>,
    stop: Option<std::sync::mpsc::Sender<()>>,
    thread: Option<std::thread::JoinHandle<()>>,
}

impl MbxServer {
    fn start() -> Self {
        Self::start_at("127.0.0.1:0".parse().unwrap(), None)
    }

    /// A server whose store is on disk: [`Self::pause`] and [`Self::resume`] take it away and bring it back intact.
    fn start_on_disk(dir: &std::path::Path) -> Self {
        Self::start_at("127.0.0.1:0".parse().unwrap(), Some(dir.to_path_buf()))
    }

    fn start_at(listen: SocketAddr, data_dir: Option<std::path::PathBuf>) -> Self {
        let dir = data_dir.clone();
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
                    data_dir: dir,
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
            addr,
            data_dir,
            stop: Some(stop_tx),
            thread: Some(thread),
        }
    }

    /// Everything the server held is gone (a wiped disk, a new server under the same name).
    fn wipe(&mut self) {
        self.shutdown();
        let fresh = Self::start_at(self.addr, None);
        assert_eq!(fresh.url, self.url);
        *self = fresh;
    }

    /// The server is unreachable (connections refused) until [`Self::resume`]; a store on disk keeps its blobs.
    fn pause(&mut self) {
        self.shutdown();
    }

    fn resume(&mut self) {
        let fresh = Self::start_at(self.addr, self.data_dir.clone());
        assert_eq!(fresh.url, self.url);
        *self = fresh;
    }

    fn shutdown(&mut self) {
        if let Some(s) = self.stop.take() {
            let _ = s.send(());
        }
        if let Some(t) = self.thread.take() {
            let _ = t.join();
        }
    }
}

impl Drop for MbxServer {
    fn drop(&mut self) {
        self.shutdown();
    }
}

/// The sizes of every blob a server keeps on disk, as stored: the sealed outer layer of MAILBOX §4.5 around the padded
/// e2e frame.
fn stored_sizes(dir: &std::path::Path) -> Vec<usize> {
    let c = rusqlite::Connection::open_with_flags(
        dir.join(antenna_server::STORE_FILE),
        rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY,
    )
    .unwrap();
    let mut q = c
        .prepare("SELECT length(data) FROM blob ORDER BY box, seq")
        .unwrap();
    q.query_map([], |r| r.get::<_, i64>(0))
        .unwrap()
        .map(|n| usize::try_from(n.unwrap()).unwrap())
        .collect()
}

fn node(root: &std::path::Path, name: &str, net: Net) -> Node {
    node_args(root, name, net, &[])
}

fn node_args(root: &std::path::Path, name: &str, net: Net, args: &[&str]) -> Node {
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

fn mailbox_on(n: &Node, servers: &[&str], trusted: &[&str]) -> Value {
    let mut a = vec!["mailbox", "on"];
    for s in servers {
        a.extend(["--server", s]);
    }
    for t in trusted {
        a.extend(["--trust", t]);
    }
    n.owner_json(&a)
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

/// Both sides announced an epoch and applied the other's.
fn wait_epochs(a: &Node, b: &Node, epoch: u64) {
    for (x, y) in [(a, b), (b, a)] {
        wait_until(
            &format!("{} to know {}'s epoch {epoch}", x.name, y.name),
            T,
            || {
                let l = link(x, &y.name);
                l["epoch"].as_u64() >= Some(epoch)
                    && l["announced"] == true
                    && link(y, &x.name)["peer_epoch"].as_u64() >= Some(epoch)
            },
        );
    }
}

/// How many of the node's queued messages to the contact have a copy in its mailbox.
fn in_mailbox(n: &Node, contact: &str) -> u64 {
    link(n, contact)["in_mailbox"].as_u64().unwrap()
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

fn send_offline(n: &Node, to: &str, text: &str) {
    n.json(&["send", to, text, "--wait", "0"]);
}

fn restart(n: &mut Node) {
    n.start();
    n.unlock();
}

#[test]
fn messages_wait_in_the_mailbox_both_ways_and_arrive_once() {
    let root = tempfile::tempdir().unwrap();
    let server = MbxServer::start();
    let mut a = node(root.path(), "alice", Net::Local);
    let mut b = node(root.path(), "bob", Net::Local);
    pair(&a, &b, 3);

    // Off by default: nothing is listed, nothing announced
    assert_eq!(a.json(&["mailbox"])["enabled"], false);
    assert_eq!(link(&a, "bob")["peer_feature"], false);
    mailbox_on(&a, &[&server.url], &[]);
    mailbox_on(&b, &[&server.url], &[]);
    wait_epochs(&a, &b, 0);
    assert_eq!(link(&a, "bob")["writes"], "mailbox", "{}", link(&a, "bob"));

    // bob is offline: alice's messages go into bob's mailbox and stay in her queue. Counted by their statuses: her
    // announcement may still have its copy there too, when bob stopped before he read it and answered with the
    // summary that releases it (D-146)
    b.stop();
    for t in [
        "while you were away 1",
        "while you were away 2",
        "while you were away 3",
    ] {
        send_offline(&a, "bob", t);
    }
    wait_until("alice's copies in bob's mailbox", T, || {
        out_statuses(&a, "bob") == ["in_mailbox"; 3]
    });
    // ... and alice goes offline too: bob can get them only from the server
    a.stop();
    restart(&mut b);
    wait_until("bob to read his mailbox", T, || {
        texts(&b, "alice", "in").len() == 3
    });
    assert_eq!(
        texts(&b, "alice", "in"),
        [
            "while you were away 1",
            "while you were away 2",
            "while you were away 3"
        ]
    );
    // The count is of blobs: a history summary alice wrote with her messages is one too (D-146)
    wait_until("bob's mailbox to count them", T, || {
        link(&b, "alice")["received"].as_u64() >= Some(3)
    });

    // The other way: alice is offline, bob writes, bob leaves, alice reads
    send_offline(&b, "alice", "got them, thanks");
    send_offline(&b, "alice", "and one more");
    wait_until("bob's copies in alice's mailbox", T, || {
        link(&b, "alice")["in_mailbox"] == 2
    });
    b.stop();
    restart(&mut a);
    wait_until("alice to read her mailbox", T, || {
        texts(&a, "bob", "in").len() == 2
    });
    assert_eq!(texts(&a, "bob", "in"), ["got them, thanks", "and one more"]);

    // Both online: the queues deliver directly, and the copies the mailboxes already gave are duplicates, not new
    // messages (MAILBOX §4.8 item 3)
    restart(&mut b);
    wait_until("both queues to empty", T, || {
        link(&a, "bob")["in_mailbox"] == 0 && link(&b, "alice")["in_mailbox"] == 0
    });
    a.send("bob", "now we are both here");
    wait_until("the direct message", T, || {
        texts(&b, "alice", "in").len() == 4
    });
    assert_eq!(texts(&b, "alice", "in")[..3], texts(&a, "bob", "out")[..3]);
    assert_eq!(texts(&a, "bob", "in"), ["got them, thanks", "and one more"]);
    let out = texts(&a, "bob", "out");
    let inb = texts(&b, "alice", "in");
    assert_eq!(out, inb, "every message exactly once on both sides");
    // Announcements are service messages: not in the history, not in the inbox
    assert!(
        !a.json(&["history", "bob", "--limit", "500"])
            .to_string()
            .contains("mailbox epoch"),
    );

    // alice turns hers off: bob is told she has no mailbox, and his messages to her wait in his queue
    a.json(&["mailbox", "off"]);
    wait_until("bob to learn alice has no mailbox", T, || {
        let l = link(&b, "alice");
        l["peer_epoch"] == 1 && l["peer_servers"] == 0 && l["writes"] != "mailbox"
    });
}

#[test]
fn a_wiped_server_loses_nothing_and_the_lost_mailbox_is_replaced() {
    let root = tempfile::tempdir().unwrap();
    let mut server = MbxServer::start();
    let mut a = node(root.path(), "alice", Net::Local);
    let mut b = node(root.path(), "bob", Net::Local);
    pair(&a, &b, 3);
    mailbox_on(&a, &[&server.url], &[]);
    mailbox_on(&b, &[&server.url], &[]);
    wait_epochs(&a, &b, 0);

    // A queued announcement may still have its copy there: bob's summary that releases it can be on its way (D-146)
    let queued = in_mailbox(&a, "bob");
    b.stop();
    send_offline(&a, "bob", "written before the server lost everything");
    wait_until("the copy on the server", T, || {
        in_mailbox(&a, "bob") == queued + 1
    });
    server.wipe();
    a.stop();
    // bob finds his mailbox gone, and nothing in it: the server was the only one that lost the message
    restart(&mut b);
    wait_until("bob to replace his lost mailbox", T, || {
        link(&b, "alice")["epoch"] == 1
    });
    std::thread::sleep(Duration::from_secs(2));
    assert!(texts(&b, "alice", "in").is_empty());

    // alice comes back: her queue still has the message. bob's mailbox is gone (the server answers `unknown`) and his
    // new announcement waits in his queue for alice's lost mailbox, so both sides deliver directly, the only way left
    // (D-189), until each has the other's new epoch; her lost mailbox is replaced too
    restart(&mut a);
    wait_until("the message after all", T, || {
        texts(&b, "alice", "in").len() == 1
    });
    assert_eq!(
        texts(&b, "alice", "in"),
        ["written before the server lost everything"]
    );
    wait_epochs(&a, &b, 1);

    // The new mailboxes work: bob offline again, alice writes, leaves, bob reads it from the server
    let queued = in_mailbox(&a, "bob");
    b.stop();
    send_offline(&a, "bob", "into the new mailbox");
    wait_until("the copy in bob's new mailbox", T, || {
        in_mailbox(&a, "bob") == queued + 1
    });
    a.stop();
    restart(&mut b);
    wait_until("bob to read the new mailbox", T, || {
        texts(&b, "alice", "in").len() == 2
    });
    assert_eq!(
        texts(&b, "alice", "in"),
        [
            "written before the server lost everything",
            "into the new mailbox"
        ]
    );
}

#[test]
fn a_rotation_deletes_the_old_mailbox_once_the_new_one_is_used() {
    let root = tempfile::tempdir().unwrap();
    let server = MbxServer::start();
    let mut a = node(root.path(), "alice", Net::Local);
    let mut b = node(root.path(), "bob", Net::Local);
    pair(&a, &b, 3);
    mailbox_on(&a, &[&server.url], &[]);
    mailbox_on(&b, &[&server.url], &[]);
    wait_epochs(&a, &b, 0);

    let r = a.json(&["mailbox", "rotate", "bob"]);
    let l = r["links"].as_array().unwrap()[0].clone();
    assert_eq!(
        (l["epoch"].as_u64(), l["old_epochs"].as_u64()),
        (Some(1), Some(1)),
        "{r}"
    );
    wait_until("bob to apply alice's epoch 1", T, || {
        link(&b, "alice")["peer_epoch"] == 1
    });
    // Older or repeated announcements change nothing: bob writes to epoch 1
    a.stop();
    send_offline(&b, "alice", "to your new mailbox");
    wait_until("bob's copy", T, || link(&b, "alice")["in_mailbox"] == 1);
    b.stop();
    restart(&mut a);
    wait_until("alice to read epoch 1", T, || {
        texts(&a, "bob", "in").len() == 1
    });
    // The old mailbox is empty and the contact uses the new one: it goes, on the server and here (MAILBOX §4.3 (a))
    wait_until("epoch 0 to be deleted", T, || {
        let l = link(&a, "bob");
        // At least bob's message; a summary of his is a blob too (D-146)
        l["old_epochs"] == 0 && l["received"].as_u64() >= Some(1) && l["epoch"] == 1
    });
    assert!(a.log().contains("mailbox epoch 0 deleted"), "{}", a.log());
}

#[test]
fn at_trust_two_only_own_or_trusted_servers_are_written_to() {
    let root = tempfile::tempdir().unwrap();
    let relay = LocalRelay::start();
    let ours = MbxServer::start();
    let theirs = MbxServer::start();
    let mut a = node(root.path(), "alice", Net::LocalRelay(relay.url.clone()));
    let mut b = node(root.path(), "bob", Net::LocalRelay(relay.url.clone()));
    pair(&a, &b, 2);
    mailbox_on(&a, &[&ours.url], &[]);
    mailbox_on(&b, &[&theirs.url], &[]);
    // At levels 1–2 turning the mailbox on does not connect (presence): the next connection tells the contact. Each
    // side's announcement then goes directly: neither may write to the other's server, so neither link is server only
    // (D-189), and with server only on as soon as bob's mailbox was known, alice's announcement never left
    a.send("bob", "hello");
    wait_epochs(&a, &b, 0);

    // bob's server is neither alice's nor trusted by her: writing there would show it alice's address (§4.10), and
    // there is no forwarding yet, so her messages go directly, as to a contact without a mailbox, and wait in her own
    // queue while he is offline
    assert_eq!(link(&a, "bob")["writes"], "outbox", "{}", link(&a, "bob"));
    b.stop();
    send_offline(&a, "bob", "kept in my queue");
    std::thread::sleep(Duration::from_secs(8));
    assert_eq!(link(&a, "bob")["in_mailbox"], 0, "{}", link(&a, "bob"));

    // Once alice's owner trusts that server, the same message goes there
    mailbox_on(&a, &[], &[&theirs.url]);
    assert_eq!(link(&a, "bob")["writes"], "mailbox");
    wait_until("the copy on the trusted server", T, || {
        link(&a, "bob")["in_mailbox"] == 1
    });
    // alice goes offline: bob can get it only from the trusted server
    a.stop();
    restart(&mut b);
    wait_until("bob to read it", T, || texts(&b, "alice", "in").len() == 2);
    assert_eq!(texts(&b, "alice", "in"), ["hello", "kept in my queue"]);
}

/// What a contact can see of a node after writing to it: the presence its own node shows, the status of the message
/// it sent, how it writes, and how long the send took to put its copy into the node's mailbox. Since D-189 a send never
/// dials, so that time is the server's, whatever the state of the node.
fn probe(b: &Node, to: &str, text: &str) -> (Value, Duration) {
    let before = link(b, to)["in_mailbox"].as_u64().unwrap();
    let t = Instant::now();
    send_offline(b, to, text);
    wait_until(&format!("{}'s copy of {text:?}", b.name), T, || {
        link(b, to)["in_mailbox"].as_u64() == Some(before + 1)
    });
    let took = t.elapsed();
    (seen_by(b, to), took)
}

/// The one direct probe a contact's owner still has (D-189): `antenna verify` dials the node. What it answers and how
/// long it took; a dial that meets a closed endpoint times out (3 s in the tests) and falls back to the mailbox.
fn verify_probe(b: &Node, to: &str) -> (Value, Duration) {
    let t = Instant::now();
    let v = b.json(&["verify", to]);
    (v["status"]["state"].clone(), t.elapsed())
}

fn seen_by(b: &Node, to: &str) -> Value {
    let contacts = b.json(&["contacts"]);
    let c = contacts["contacts"]
        .as_array()
        .unwrap()
        .iter()
        .find(|c| c["label"] == to)
        .cloned()
        .unwrap();
    let h = b.json(&["history", to, "--limit", "500"]);
    let last = h["messages"]
        .as_array()
        .unwrap()
        .iter()
        .rfind(|m| m["direction"] == "out" && m["kind"] == "text")
        .cloned()
        .unwrap();
    let l = link(b, to);
    serde_json::json!({
        "presence": c["presence"],
        "connected": c["connected"],
        "status": last["status"],
        "writes": l["writes"],
        "peer_epoch": l["peer_epoch"],
    })
}

/// MAILBOX §9.5 under D-189: a contact alice keeps at level 1 cannot learn from what it sees, nor from how long
/// anything takes, whether her node is up. A send no longer dials, so its timing is the server's both ways (and no
/// message goes over the link); the dial bob's owner can still make (`antenna verify`) meets a closed endpoint while
/// alice is up and times out exactly as when she is off. Negative control (seen failing): `sleepy()` returning false
/// with the wait for "alice's link to fall asleep" left out; bob's verify then reached alice in 21 ms.
#[test]
fn a_level_one_contact_cannot_tell_online_from_offline() {
    let root = tempfile::tempdir().unwrap();
    let relay = LocalRelay::start();
    let server = MbxServer::start();
    let net = || Net::LocalRelay(relay.url.clone());
    // A shorter idle close (D-33) so the test does not wait 30 s for alice's link to fall asleep after the meeting
    let quick = ["--presence-idle-ms", "3000"];
    let mut a = node_args(root.path(), "alice", net(), &quick);
    let b = node_args(root.path(), "bob", net(), &quick);
    pair(&a, &b, 1);
    // bob keeps alice at 3: his node tracks her presence, the most a contact's node shows
    b.owner_json(&["trust", "alice", "3"]);
    mailbox_on(&a, &[&server.url], &[]);
    mailbox_on(&b, &[&server.url], &[]);
    a.send("bob", "hello");
    wait_epochs(&a, &b, 0);
    // bob can write to alice's mailbox, so alice's link sleeps: no endpoint, no relay connection
    wait_until("alice's link to fall asleep", T, || {
        link(&a, "bob")["sleeping"] == true
    });
    assert_eq!(link(&b, "alice")["sleeping"], false, "level 3 never sleeps");
    let mark = b.log().len();

    // alice is online: bob's message goes into her mailbox at once, with no dial before it
    let (online, took_online) = probe(&b, "alice", "are you there?");
    // A direct probe meets nothing: the dial times out, as it does for a node that is off
    let (verified_online, dial_online) = verify_probe(&b, "alice");
    assert!(
        dial_online >= Duration::from_millis(2500),
        "bob's dial reached alice's sleeping node: {dial_online:?} {verified_online}"
    );
    wait_until("alice to read it from her mailbox", T, || {
        texts(&a, "bob", "in") == ["are you there?"]
    });
    // Reading her mailbox does not wake alice's link: bob does not learn when she read it
    std::thread::sleep(Duration::from_secs(4));
    assert_eq!(link(&a, "bob")["sleeping"], true);
    assert_eq!(
        seen_by(&b, "alice"),
        online,
        "bob saw alice read her mailbox"
    );

    // alice is off: bob sees exactly the same
    a.stop();
    let (offline, took_offline) = probe(&b, "alice", "are you there now?");
    let (verified_offline, dial_offline) = verify_probe(&b, "alice");
    assert_eq!(online, offline, "bob can tell alice online from off");
    assert_eq!(
        verified_online, verified_offline,
        "bob's verify tells alice online from off"
    );
    assert!(verified_online.is_string(), "{verified_online}");
    assert_eq!(online["presence"], "offline", "{online}");
    // A copy in the contact's mailbox, as an `x-control/8` client sees it (D-147)
    assert_eq!(online["status"], "in_mailbox", "{online}");
    // The send waits on nothing of alice's either way: well under the 3 s a dial takes in the tests (D-189) ...
    for took in [took_online, took_offline] {
        assert!(took < Duration::from_secs(2), "{took:?}");
    }
    // ... and the one dial there is times out both ways, not a refusal and not an answer
    assert!(
        dial_offline >= Duration::from_millis(2500),
        "{dial_offline:?}"
    );
    assert!(
        !b.log()[mark..].contains("message(s) directly"),
        "bob delivered over the link"
    );

    // alice comes back asleep and reads the second one from her mailbox too
    restart(&mut a);
    wait_until("alice to read the second one", T, || {
        texts(&a, "bob", "in").len() == 2
    });
    assert_eq!(link(&a, "bob")["sleeping"], true);

    // Her own message goes through bob's mailbox too and names his as parents: his queue empties without duplicates,
    // and her link never wakes for it
    send_offline(&a, "bob", "I was here");
    wait_until("bob's queue to empty", T, || {
        link(&b, "alice")["in_mailbox"] == 0
    });
    wait_until("bob's messages to show delivered", T, || {
        out_statuses(&b, "alice").iter().all(|s| s == "delivered")
    });
    assert_eq!(
        texts(&a, "bob", "in"),
        ["are you there?", "are you there now?"]
    );
    wait_until("bob to read alice's message", T, || {
        texts(&b, "alice", "in") == ["hello", "I was here"]
    });
    assert_eq!(link(&a, "bob")["sleeping"], true, "alice's link woke");
}

/// The statuses of a node's own text messages to a contact, oldest first.
fn out_statuses(n: &Node, to: &str) -> Vec<String> {
    n.json(&["history", to, "--limit", "500"])["messages"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|m| m["direction"] == "out" && m["kind"] == "text")
        .map(|m| m["status"].as_str().unwrap().to_string())
        .collect()
}

/// Waits until both links sleep. A link sleeps only once its mailbox announcement has left its queue (MAILBOX §9.5),
/// and since D-189 an announcement that went through the contact's mailbox (the second of the two right after
/// pairing) leaves only when the contact's history shows it has it: a message of the contact naming it. At level 1
/// reading writes nothing back (D-145), so whichever side is still awake has its contact write once more; the message
/// goes through the mailbox and dials nothing. Other queued `control` messages (a name, a closeness bit) and queued
/// texts do not keep a link awake under D-189.
fn both_asleep(a: &Node, b: &Node) {
    let t = Instant::now();
    let mut nudged = Instant::now();
    loop {
        let (sa, sb) = (link(a, &b.name), link(b, &a.name));
        if sa["sleeping"] == true && sb["sleeping"] == true {
            return;
        }
        assert!(
            t.elapsed() < T,
            "timed out waiting for both links to fall asleep: {} {sa} {} {sb}",
            a.name,
            b.name
        );
        if nudged.elapsed() > Duration::from_secs(4) {
            for (awake, contact, st) in [(a, b, &sa), (b, a, &sb)] {
                if st["sleeping"] != true {
                    eprintln!("{} is awake: {} writes", awake.name, contact.name);
                    send_offline(contact, &awake.name, "still there?");
                }
            }
            nudged = Instant::now();
        }
        std::thread::sleep(Duration::from_millis(200));
    }
}

#[test]
fn two_sides_that_both_sleep_verify_and_deliver_through_the_mailboxes() {
    let root = tempfile::tempdir().unwrap();
    let relay = LocalRelay::start();
    let server = MbxServer::start();
    let net = || Net::LocalRelay(relay.url.clone());
    let quick = ["--presence-idle-ms", "3000"];
    let a = node_args(root.path(), "alice", net(), &quick);
    let b = node_args(root.path(), "bob", net(), &quick);
    pair(&a, &b, 1);
    mailbox_on(&a, &[&server.url], &[]);
    mailbox_on(&b, &[&server.url], &[]);
    // One meeting while neither sleeps yet: alice does not know bob's mailbox, so her message and her announcement go
    // over it; bob's announcement then goes through her mailbox (D-189)
    a.send("bob", "hello");
    wait_epochs(&a, &b, 0);
    both_asleep(&a, &b);
    // What each side wrote before the relay goes (`hello`, and whatever `both_asleep` had them write)
    let (a_before, b_before) = (texts(&a, "bob", "out"), texts(&b, "alice", "out"));
    let with = |before: &[String], new: [&str; 3]| -> Vec<String> {
        before
            .iter()
            .cloned()
            .chain(new.iter().map(|t| t.to_string()))
            .collect()
    };
    // From here on they cannot meet at all: at level 1 a link goes only through the relay, and the relay is gone
    drop(relay);
    // Since D-189 a message waits in the queue, with its copy in the contact's mailbox, until the contact names it
    let queued = link(&a, "bob")["in_mailbox"].as_u64().unwrap();
    for t in ["a1", "a2", "a3"] {
        send_offline(&a, "bob", t);
    }
    wait_until("alice's copies in bob's mailbox", T, || {
        link(&a, "bob")["in_mailbox"].as_u64() == Some(queued + 3)
    });
    wait_until("bob to read them", T, || {
        texts(&b, "alice", "in") == with(&a_before, ["a1", "a2", "a3"])
    });
    // Reading at level 1 writes nothing back (D-145): alice's mailbox gets no summary from bob's reading
    let alice_got = link(&a, "bob")["received"].as_u64().unwrap();
    std::thread::sleep(Duration::from_secs(5));
    assert_eq!(
        link(&a, "bob")["received"].as_u64().unwrap(),
        alice_got,
        "bob wrote to alice's mailbox when he read his"
    );
    assert_eq!(
        out_statuses(&a, "bob")[a_before.len()..],
        ["in_mailbox", "in_mailbox", "in_mailbox"]
    );
    // bob writes a burst: his summary goes with it, and every one of alice's messages leaves her queue, not only the
    // one his first message names as a parent
    for t in ["b1", "b2", "b3"] {
        send_offline(&b, "alice", t);
    }
    wait_until("alice to read bob's burst", T, || {
        texts(&a, "bob", "in") == with(&b_before, ["b1", "b2", "b3"])
    });
    wait_until("all of alice's messages delivered", T, || {
        out_statuses(&a, "bob").iter().all(|s| s == "delivered")
    });
    assert_eq!(link(&a, "bob")["in_mailbox"], 0, "{}", link(&a, "bob"));
    assert!(
        out_statuses(&b, "alice")[b_before.len()..]
            .iter()
            .all(|s| s == "in_mailbox"),
        "{:?}",
        out_statuses(&b, "alice")
    );
    // alice verifies: her summary goes into bob's mailbox, and his whole burst leaves his queue
    let v = a.json(&["verify", "bob"]);
    assert_ne!(v["status"]["state"], "diverged", "{v}");
    wait_until("all of bob's messages delivered", T, || {
        out_statuses(&b, "alice").iter().all(|s| s == "delivered")
    });
    assert_eq!(link(&b, "alice")["in_mailbox"], 0, "{}", link(&b, "alice"));
    // Every message exactly once on both sides, and both links asleep again once their own dials are over
    assert_eq!(texts(&a, "bob", "out"), texts(&b, "alice", "in"));
    assert_eq!(texts(&b, "alice", "out"), texts(&a, "bob", "in"));
    wait_until("both links asleep", T, || {
        link(&a, "bob")["sleeping"] == true && link(&b, "alice")["sleeping"] == true
    });
    for n in [&a, &b] {
        assert!(
            n.log().contains("history summary from the mailbox"),
            "{}: {}",
            n.name,
            n.log()
        );
    }
}

#[test]
fn at_level_three_reading_the_mailbox_answers_with_a_summary() {
    let root = tempfile::tempdir().unwrap();
    let server = MbxServer::start();
    let mut a = node(root.path(), "alice", Net::Local);
    let mut b = node(root.path(), "bob", Net::Local);
    pair(&a, &b, 3);
    mailbox_on(&a, &[&server.url], &[]);
    mailbox_on(&b, &[&server.url], &[]);
    wait_epochs(&a, &b, 0);
    // alice's announcement may still wait for bob's summary, with its copy in his mailbox (D-146, D-189)
    let queued = in_mailbox(&a, "bob");
    b.stop();
    for t in ["first of two", "second of two"] {
        send_offline(&a, "bob", t);
    }
    wait_until("alice's copies in bob's mailbox", T, || {
        in_mailbox(&a, "bob") == queued + 2
    });
    a.stop();
    // bob reads them and writes nothing; at level 3 his node answers with a summary into alice's mailbox. His log may
    // hold an earlier one already (for alice's announcement, read before he stopped): stopping him on that line would
    // leave alice's queue full
    let bob_put = count(&b.log(), PUT_LINE);
    restart(&mut b);
    wait_until("bob to read them", T, || {
        texts(&b, "alice", "in") == ["first of two", "second of two"]
    });
    wait_until("bob's summary", T, || count(&b.log(), PUT_LINE) > bob_put);
    b.stop();
    // alice comes back to a contact that is gone: the summary alone empties her queue, both messages, not only the
    // last one
    restart(&mut a);
    wait_until("alice's queue to empty", T, || {
        link(&a, "bob")["in_mailbox"] == 0
    });
    assert_eq!(out_statuses(&a, "bob"), ["delivered", "delivered"]);
}

/// D-199: at level 2 the receiver's fetch answers with a summary, so the sender's message shows "delivered" though the
/// contact writes nothing back (it stayed "in_mailbox" until the contact's next own action). Negative control (not
/// run yet): `mbx_receipts_on` reduced to the presence levels (`shares_presence()`) should leave it "in_mailbox".
#[test]
fn at_level_two_reading_the_mailbox_shows_delivered_at_once() {
    let root = tempfile::tempdir().unwrap();
    let relay = LocalRelay::start();
    let server = MbxServer::start();
    let a = node(root.path(), "alice", Net::LocalRelay(relay.url.clone()));
    let b = node(root.path(), "bob", Net::LocalRelay(relay.url.clone()));
    // Both turn it on before they meet, as a phone does: the announcements go with the pairing
    mailbox_on(&a, &[&server.url], &[]);
    mailbox_on(&b, &[&server.url], &[]);
    pair(&a, &b, 2);
    wait_until("alice to write to bob's mailbox", T, || {
        link(&a, "bob")["writes"] == "mailbox"
    });
    send_offline(&a, "bob", "dinner at seven?");
    wait_until("bob to read it", T, || {
        texts(&b, "alice", "in") == ["dinner at seven?"]
    });
    let read = Instant::now();
    wait_until("alice's second tick", T, || {
        out_statuses(&a, "bob") == ["delivered"]
    });
    let took = read.elapsed();
    println!("delivered {took:?} after bob had it");
    assert!(took < Duration::from_millis(2500), "{took:?}");
    assert!(
        texts(&b, "alice", "out").is_empty(),
        "bob wrote nothing back"
    );
}

/// The log lines of a summary put into the contact's mailbox and of one read from this side's (D-146).
const PUT_LINE: &str = "history summary in the contact's mailbox";
const GOT_LINE: &str = "history summary from the mailbox";

fn count(log: &str, line: &str) -> usize {
    log.matches(line).count()
}

#[test]
fn a_summary_that_comes_late_through_another_server_is_not_a_rollback() {
    let root = tempfile::tempdir().unwrap();
    let (d1, d2) = (root.path().join("server-1"), root.path().join("server-2"));
    let mut s1 = MbxServer::start_on_disk(&d1);
    let mut s2 = MbxServer::start_on_disk(&d2);
    let mut a = node(root.path(), "alice", Net::Local);
    let mut b = node(root.path(), "bob", Net::Local);
    pair(&a, &b, 3);
    mailbox_on(&a, &[&s1.url, &s2.url], &[]);
    mailbox_on(&b, &[&s1.url, &s2.url], &[]);
    wait_epochs(&a, &b, 0);
    a.send("bob", "hello");
    assert_eq!(b.send("alice", "b1")["status"], "delivered");
    a.stop();
    // The first of alice's servers is away: bob's summary, which counts one message of his, lands on the second. The
    // logs already hold summaries from the exchange above (each side answers a read with one at level 3, D-199), so
    // the test counts the lines instead of looking for one
    s1.pause();
    let bob_put = count(&b.log(), PUT_LINE);
    b.json(&["verify", "alice"]);
    wait_until("bob's summary", T, || count(&b.log(), PUT_LINE) > bob_put);
    // The second is away and the first is back: bob's later messages land on the first
    s2.pause();
    let summary = stored_sizes(&d2);
    s1.resume();
    for t in ["b2", "b3"] {
        send_offline(&b, "alice", t);
    }
    wait_until("bob's copies in alice's mailbox", T, || {
        link(&b, "alice")["in_mailbox"] == 2
    });
    let texts_sizes = stored_sizes(&d1);
    // The server cannot tell the summary from a message by its size: both are the 1 KB bucket of SPEC §7 under the
    // same outer layer (version byte, 32-byte salt, 16-byte tag)
    println!("stored sizes: summary {summary:?}, two short texts {texts_sizes:?}");
    assert_eq!(summary, [1024 + 49], "the summary's bucket");
    assert_eq!(texts_sizes, [1024 + 49, 1024 + 49], "a short text's bucket");
    b.stop();
    // alice reads the later messages first and the earlier summary only after them
    let alice_got = count(&a.log(), GOT_LINE);
    restart(&mut a);
    wait_until("alice to read b2 and b3", T, || {
        texts(&a, "bob", "in") == ["b1", "b2", "b3"]
    });
    assert_eq!(count(&a.log(), GOT_LINE), alice_got, "{}", a.log());
    s2.resume();
    // The second server's reader may be in its backoff (up to a minute)
    wait_until(
        "alice to read bob's summary",
        Duration::from_secs(90),
        || count(&a.log(), GOT_LINE) > alice_got,
    );
    // Three of bob's messages here, one in his summary: through a mailbox that is ordering, not bob's rollback
    let h = a.contact("bob")["history"].clone();
    assert_ne!(h["state"], "peer_rolled_back", "{h}");
    // ... and delivery goes on: alice's next message reaches bob's mailbox and bob reads it
    send_offline(&a, "bob", "after the late summary");
    wait_until("alice's copy in bob's mailbox", T, || {
        link(&a, "bob")["in_mailbox"] == 1
    });
    a.stop();
    restart(&mut b);
    wait_until("bob to read it", T, || {
        texts(&b, "alice", "in") == ["hello", "after the late summary"]
    });
}

/// An owner subscription of the given control protocol version over a raw connection: every event line it gets.
struct RawEvents {
    _held: Held,
    _s: std::os::unix::net::UnixStream,
    lines: std::sync::Arc<std::sync::Mutex<Vec<Value>>>,
}

impl RawEvents {
    fn start(n: &Node, proto: &str) -> Self {
        use std::io::{BufRead, BufReader, Write};
        let held = n.held_session();
        let mut s = std::os::unix::net::UnixStream::connect(n.dir.join("antennad.sock")).unwrap();
        let hello =
            serde_json::json!({"hello": {"proto": proto, "role": "owner", "session": held.token}});
        writeln!(
            s,
            "{hello}\n{}",
            serde_json::json!({"req": {"cmd": "subscribe"}})
        )
        .unwrap();
        let lines = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
        let (r, l2) = (BufReader::new(s.try_clone().unwrap()), lines.clone());
        std::thread::spawn(move || {
            for l in r.lines().map_while(Result::ok) {
                l2.lock()
                    .unwrap()
                    .push(serde_json::from_str(&l).unwrap_or(Value::String(l)));
            }
        });
        let e = Self {
            _held: held,
            _s: s,
            lines,
        };
        wait_until(&format!("the {proto} subscription"), T, || {
            e.seen().iter().any(|v| v["event"]["kind"] == "subscribed")
        });
        e
    }

    fn seen(&self) -> Vec<Value> {
        self.lines.lock().unwrap().clone()
    }
}

/// One owner request on a raw connection of the given control protocol version: the final line.
fn raw_owner(n: &Node, proto: &str, req: Value) -> Value {
    use std::io::{BufRead, BufReader, Write};
    let held = n.held_session();
    let mut s = std::os::unix::net::UnixStream::connect(n.dir.join("antennad.sock")).unwrap();
    let hello =
        serde_json::json!({"hello": {"proto": proto, "role": "owner", "session": held.token}});
    writeln!(s, "{hello}\n{}", serde_json::json!({ "req": req })).unwrap();
    for l in BufReader::new(s.try_clone().unwrap()).lines() {
        let v: Value = serde_json::from_str(&l.unwrap()).unwrap();
        if v.get("ok").is_some() || v.get("err").is_some() {
            return v;
        }
    }
    panic!("no reply");
}

/// The status of one outgoing message in a `history` reply line.
fn status_in(reply: &Value, id: &str) -> String {
    let ms = &reply["ok"]["messages"];
    let m = ms.as_array().unwrap().iter().find(|m| m["id"] == id);
    m.unwrap_or_else(|| panic!("no {id} in {reply}"))["status"]
        .as_str()
        .unwrap()
        .to_string()
}

/// D-147: a queued message whose copy waits in the contact's mailbox is `in_mailbox` for an `x-control/8` client, in
/// the history, the chats and as a `message_status` event; an `x-control/7` client reads `queued` there and never gets
/// the event. Once the contact takes it, it is `delivered` for both.
#[test]
fn a_copy_in_the_contacts_mailbox_is_in_mailbox_from_control_v8() {
    let root = tempfile::tempdir().unwrap();
    let server = MbxServer::start();
    let a = node(root.path(), "alice", Net::Local);
    let mut b = node(root.path(), "bob", Net::Local);
    pair(&a, &b, 3);
    mailbox_on(&a, &[&server.url], &[]);
    mailbox_on(&b, &[&server.url], &[]);
    wait_epochs(&a, &b, 0);

    // The CLI speaks the newest version, x-control/8
    let mut ev8 = Proc::spawn({
        let mut c = a.cmd();
        c.args(["--json", "events"]);
        c
    });
    ev8.event("subscribed", T);
    let ev7 = RawEvents::start(&a, "x-control/7");

    b.stop();
    let id = a.json(&["send", "bob", "waits on the server", "--wait", "0"])["id"]
        .as_str()
        .unwrap()
        .to_string();
    ev8.wait_for("in_mailbox for x-control/8", T, |e| {
        e["kind"] == "message_status" && e["id"] == id.as_str() && e["status"] == "in_mailbox"
    });
    let history = |proto: &str| {
        raw_owner(
            &a,
            proto,
            serde_json::json!({"cmd": "history", "contact": "bob"}),
        )
    };
    assert_eq!(status_in(&history("x-control/8"), &id), "in_mailbox");
    assert_eq!(
        status_in(&history("x-control/7"), &id),
        "queued",
        "a v7 client does not know in_mailbox"
    );
    assert_eq!(status_in(&history("x-control/5"), &id), "queued");
    let cli: Vec<Value> = a.json(&["history", "bob"])["messages"]
        .as_array()
        .unwrap()
        .clone();
    assert!(
        cli.iter()
            .any(|m| m["id"] == id.as_str() && m["status"] == "in_mailbox"),
        "{cli:?}"
    );
    let chats = |proto: &str| {
        let r = raw_owner(
            &a,
            proto,
            serde_json::json!({"cmd": "chats", "contact": "bob"}),
        );
        r["ok"]["chats"][0]["last"]["status"]
            .as_str()
            .map(str::to_string)
    };
    assert_eq!(chats("x-control/8").as_deref(), Some("in_mailbox"));
    assert_eq!(chats("x-control/7").as_deref(), Some("queued"));
    // The v7 subscription saw the message (as queued), never the new status
    wait_until("the v7 subscription to see the message", T, || {
        ev7.seen()
            .iter()
            .any(|v| v["event"]["kind"] == "message" && v["event"]["message"]["id"] == id.as_str())
    });
    let seen7 = serde_json::to_string(&ev7.seen()).unwrap();
    assert!(!seen7.contains("in_mailbox"), "{seen7}");

    // bob comes back: delivered, for both versions
    restart(&mut b);
    ev8.wait_for("delivered", T, |e| {
        e["kind"] == "message_status" && e["id"] == id.as_str() && e["status"] == "delivered"
    });
    wait_until("delivered for the v7 subscription", T, || {
        ev7.seen()
            .iter()
            .any(|v| v["event"]["kind"] == "message_status" && v["event"]["status"] == "delivered")
    });
    assert_eq!(status_in(&history("x-control/8"), &id), "delivered");
    assert!(
        !serde_json::to_string(&ev7.seen())
            .unwrap()
            .contains("in_mailbox")
    );
}

/// D-211 (T-20): a contact whose node was updated while the two never connected (server only, D-189) tells its new
/// feature list through the mailbox. Before, the list cached at pairing stayed for good and a reaction to the updated
/// contact was refused as "needs an update". Here the two are never up at the same time after the update, so the
/// mailbox is the only way. Negative control (seen failing at "alice to take reactions to bob"): `on_mbx_features`
/// that ignores the list.
#[test]
fn an_update_reaches_the_contact_through_the_mailbox_without_a_connection() {
    let root = tempfile::tempdir().unwrap();
    let server = MbxServer::start();
    let mut a = node(root.path(), "alice", Net::Local);
    let mut b = node_args(
        root.path(),
        "bob",
        Net::Local,
        &["--test-hide-feature", "react/0"],
    );
    pair(&a, &b, 3);
    mailbox_on(&a, &[&server.url], &[]);
    mailbox_on(&b, &[&server.url], &[]);
    wait_epochs(&a, &b, 0);
    let sent = b.json(&["send", "alice", "before the update", "--wait", "0"]);
    let id = sent["id"].as_str().unwrap().to_string();
    wait_until("bob's text at alice", T, || {
        texts(&a, "bob", "in") == ["before the update"]
    });
    let react = |n: &Node| {
        raw_owner(
            n,
            "x-control/9",
            serde_json::json!({"cmd": "react", "contact": "bob", "id": id, "emoji": "👍"}),
        )
    };
    let r = react(&a);
    assert_eq!(r["err"]["code"], "forbidden", "{r}");

    // bob's node is updated (reactions now) while alice is off: nothing can connect the two
    a.stop();
    b.stop();
    b.extra_args = vec!["--test-mailbox-http".into()];
    restart(&mut b);
    wait_until("bob's feature list in alice's mailbox", T * 3, || {
        b.log().contains("own features in the contact's mailbox")
    });
    b.stop();
    restart(&mut a);
    wait_until("alice to take reactions to bob", T * 3, || {
        react(&a).get("ok").is_some()
    });
}
