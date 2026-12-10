// SPDX-License-Identifier: AGPL-3.0-only
//! A received voice message shows its length and waveform (D-218), between real daemons, in every way one arrives:
//! - described by its sender's window, through the contact's mailbox to a node that saves it at once (the owner's two
//!   phones): the description reaches the contact, and the contact's windows hear the file again with it;
//! - described after the contact already saved it (a contact that saves at once answers before the window's
//!   description comes): still described, and the saved file's record carries it;
//! - described by nobody (a file shared from the CLI, an older sender, a forward), in a chat, a group and Note to Self:
//!   the receiving node's own check reads the length from the container.
//!
//! Run: `cargo build -p antennad -p antenna-cli && cargo test -p antenna-cli --test voice_length`.

// The file check needs the worker sandbox (D-P-12); on other OSes it fails closed and files never reach "checked".
#![cfg(any(target_os = "linux", target_os = "macos"))]

mod common;

use std::{
    io::{BufRead, BufReader, Write},
    path::{Path, PathBuf},
    sync::mpsc,
    time::{Duration, Instant},
};

use common::*;
use serde_json::{Value, json};

/// The length of `voice.m4a` as its container says (2.090667 s, `ffprobe`).
const VOICE_MS: u64 = 2090;

/// The waveform the sender's window describes the voice message with.
const WAVE: &[u8] = &[0, 40, 255, 12, 90, 180, 30];

fn corpus(file: &str) -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../antenna-files/tests/corpus/media")
        .join(file)
}

fn wait_until(what: &str, timeout: Duration, mut f: impl FnMut() -> bool) {
    let t = Instant::now();
    while !f() {
        assert!(t.elapsed() < timeout, "timed out waiting for {what}");
        std::thread::sleep(Duration::from_millis(200));
    }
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

/// One owner request over the control socket in a held owner session, as the window sends it: the reply line.
fn owner_raw(n: &Node, req: Value) -> Value {
    let held = n.held_session();
    let mut s = std::os::unix::net::UnixStream::connect(n.dir.join("antennad.sock")).unwrap();
    let hello = json!({"hello": {"proto": "x-control/9", "role": "owner", "session": held.token}});
    writeln!(s, "{hello}\n{}", json!({ "req": req })).unwrap();
    for l in BufReader::new(s).lines() {
        let v: Value = serde_json::from_str(&l.unwrap()).unwrap();
        if v.get("ok").is_some() || v.get("err").is_some() {
            return v;
        }
    }
    panic!("no reply to {req}");
}

/// What the sending window does after `share_file` (`FilesMixin.sendVoice`): `file_media` with the length and waveform.
fn describe(a: &Node, id: &str) -> Value {
    owner_raw(
        a,
        json!({"cmd": "file_media", "id": id, "width": 0, "height": 0, "duration_ms": VOICE_MS,
               "waveform": WAVE}),
    )
}

/// Shares `voice.m4a` from `a` to `to` as `name`: the file's ID.
fn share_voice(a: &Node, to: &str, root: &Path, name: &str) -> String {
    let p = root.join(name);
    std::fs::copy(corpus("voice.m4a"), &p).unwrap();
    let v = a.json(&["share", to, p.to_str().unwrap()]);
    assert_eq!(v["state"], "sent", "{v}");
    v["id"].as_str().unwrap().to_string()
}

/// The owner's `events` stream (the window's subscription), read on a thread: every line, as JSON.
struct Events {
    rx: mpsc::Receiver<Value>,
    seen: Vec<Value>,
    _p: std::process::Child,
}

impl Events {
    fn open(n: &Node) -> Self {
        let mut c = n.cmd();
        c.args(["--json", "events"])
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::null());
        let mut p = c.spawn().unwrap();
        let out = p.stdout.take().unwrap();
        let (tx, rx) = mpsc::channel();
        std::thread::spawn(move || {
            for l in BufReader::new(out).lines() {
                let Ok(l) = l else { break };
                if let Ok(v) = serde_json::from_str::<Value>(&l)
                    && tx.send(v).is_err()
                {
                    break;
                }
            }
        });
        let mut e = Self {
            rx,
            seen: vec![],
            _p: p,
        };
        e.wait("subscribed", T, |v| v["kind"] == "subscribed");
        e
    }

    fn wait(&mut self, what: &str, timeout: Duration, f: impl Fn(&Value) -> bool) -> Value {
        if let Some(v) = self.seen.iter().find(|v| f(v)) {
            return v.clone();
        }
        let t = Instant::now();
        loop {
            let left = timeout.saturating_sub(t.elapsed());
            match self.rx.recv_timeout(left.max(Duration::from_millis(1))) {
                Ok(v) => {
                    self.seen.push(v.clone());
                    if f(&v) {
                        return v;
                    }
                }
                Err(_) => panic!("timed out waiting for {what}; seen: {:#?}", self.seen),
            }
        }
    }
}

impl Drop for Events {
    fn drop(&mut self) {
        let _ = self._p.kill();
        let _ = self._p.wait();
    }
}

/// A `file` event of `id` whose record carries the sender's length and waveform.
fn described_event(v: &Value, id: &str) -> bool {
    v["kind"] == "file"
        && v["file"]["id"] == id
        && v["file"]["media"]["duration_ms"] == VOICE_MS
        && v["file"]["media"]["waveform"] == json!(WAVE)
}

/// The M1 mailbox server on its own thread and runtime (as in `file_mailbox.rs`).
struct MbxServer {
    url: String,
    _dir: tempfile::TempDir,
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
            _dir: dir,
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

/// The owner's report (2026-12-04): a voice message from one phone showed 0:00 and a flat waveform on the other. Both
/// nodes have mailboxes, so the file goes only through the contact's mailbox (D-187) and the sender keeps no offer
/// record; the phone (a phone's check) saves a person's voice message at once. The window's description must still go
/// (it was refused as `not_found`: no offer record), and the phone's windows hear the file with it. Fails on the base
/// commit at "described".
#[test]
fn a_voice_message_through_the_mailbox_keeps_its_length_and_waveform_on_the_phone() {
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
    let alice = node("alice", false);
    let bob = node("bob", true);
    for n in [&alice, &bob] {
        n.owner_json(&["mailbox", "on", "--server", &server.url]);
    }
    pair(&alice, &bob, 3);
    for (x, y) in [(&alice, &bob), (&bob, &alice)] {
        wait_until(
            &format!("{} to write to {}'s mailbox", x.name, y.name),
            T,
            || {
                mbx_link(x, &y.name)["writes"] == "mailbox"
                    && mbx_link(y, &x.name)["announced"] == true
            },
        );
    }
    alice.send("bob", "a voice message follows");
    wait_until("the first message", T, || !bob.inbox().is_empty());
    let mut events = Events::open(&bob);

    let id = share_voice(&alice, "bob", root.path(), "voice-20261204-101500.m4a");
    let d = describe(&alice, &id);
    assert_eq!(d["ok"]["sent"], true, "described: {d}");

    // The phone's window hears the file with its length and waveform, and its saved record keeps them
    events.wait(
        "a file event with the description",
        Duration::from_secs(90),
        |v| described_event(v, &id),
    );
    let mut f = Value::Null;
    wait_until("the voice message saved", Duration::from_secs(90), || {
        f = file(&bob, &id);
        f["state"] == "accepted"
    });
    assert_eq!(f["media"]["duration_ms"], VOICE_MS, "{f}");
    assert_eq!(f["media"]["waveform"], json!(WAVE), "{f}");
}

/// Every file `id` record the node keeps of what it serves (`<data>/quarantine/<link>/out/<id>`).
fn serves(n: &Node, id: &str) -> bool {
    let Ok(rd) = std::fs::read_dir(n.dir.join("quarantine")) else {
        return false;
    };
    rd.flatten().any(|l| l.path().join("out").join(id).exists())
}

/// A contact that saves at once (level 5 here) answers the offer before the sending window describes it; the
/// description still goes, and the contact's saved file gets it, with a `file` event for its windows. On the base
/// commit `file_media` answered `not_found` (the offer record is gone with the contact's answer).
#[test]
fn a_voice_message_described_after_the_contact_saved_it_still_gets_its_length_and_waveform() {
    let root = tempfile::tempdir().unwrap();
    let mut ns: Vec<Node> = ["alice", "bob"]
        .iter()
        .map(|n| {
            let mut x = Node::new(root.path(), n, Net::Local);
            x.start();
            x.init();
            x
        })
        .collect();
    let bob = ns.pop().unwrap();
    let alice = ns.pop().unwrap();
    pair(&alice, &bob, 5);
    alice.send("bob", "hello");
    wait_until("the first message", T, || !bob.inbox().is_empty());
    let mut events = Events::open(&bob);

    let id = share_voice(&alice, "bob", root.path(), "voice-20261204-101600.m4a");
    wait_until("bob saved it", Duration::from_secs(90), || {
        file(&bob, &id)["state"] == "accepted"
    });
    wait_until("alice heard the answer", T, || !serves(&alice, &id));
    let before = file(&bob, &id);
    assert!(
        before["media"]["waveform"].is_null(),
        "nothing described yet: {before}"
    );

    let d = describe(&alice, &id);
    assert_eq!(d["ok"]["sent"], true, "described after the answer: {d}");
    events.wait(
        "a file event of the saved file with the description",
        Duration::from_secs(60),
        |v| described_event(v, &id) && v["file"]["state"] == "accepted",
    );
    let f = file(&bob, &id);
    assert_eq!(f["media"]["waveform"], json!(WAVE), "{f}");
    // A file this node never sent stays unknown
    let none = owner_raw(
        &alice,
        json!({"cmd": "file_media", "id": "00112233445566778899aabbccddeeff", "width": 0, "height": 0,
               "duration_ms": 1000, "waveform": [1]}),
    );
    assert_eq!(none["err"]["code"], "not_found", "{none}");
}

/// A voice message nobody described (shared from the CLI, an older sender, a forward) shows the length the receiving
/// node's own check read from its container: in a chat with a person, in a group, and in Note to Self on the owner's
/// other device. No waveform is invented (the window draws its neutral one). On the base commit `media` was absent.
#[test]
fn a_voice_message_nobody_described_shows_its_length_from_the_file_in_every_chat() {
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
    // carol is alice's other device
    pair(alice, carol, 5);

    // A chat: shared from the CLI, no description
    let id = share_voice(alice, "bob", root.path(), "voice-20261204-101700.m4a");
    let mut f = Value::Null;
    wait_until("bob's copy checked", Duration::from_secs(90), || {
        f = file(bob, &id);
        matches!(f["state"].as_str(), Some("checked" | "accepted"))
    });
    assert_eq!(f["mime"], "audio/mp4", "{f}");
    assert_eq!(f["media"]["duration_ms"], VOICE_MS, "the chat: {f}");
    assert!(f["media"]["waveform"].is_null(), "{f}");

    // A group of alice and bob
    let g = alice.json(&["group", "create", "Voices"]);
    let gid = g["group_id"].as_str().unwrap().to_string();
    wait_until("alice invites bob", T, || {
        alice
            .x(&["--json", "group", "invite", &gid, "bob"])
            .status
            .success()
    });
    let status = |n: &Node| {
        n.json(&["group", "list"])["groups"]
            .as_array()
            .unwrap()
            .iter()
            .find(|g| g["group_id"] == gid.as_str())
            .map(|g| g["status"].as_str().unwrap_or("").to_string())
            .unwrap_or_default()
    };
    wait_until("bob sees the invitation", T, || status(bob) == "invited");
    bob.json(&["group", "accept", &gid]);
    wait_until("both are members", T, || {
        status(alice) == "member" && status(bob) == "member"
    });
    let p = root.path().join("voice-20261204-101800.m4a");
    std::fs::copy(corpus("voice.m4a"), &p).unwrap();
    let s = alice.json(&["group", "send-file", &gid, p.to_str().unwrap()]);
    assert_eq!(s["type"], "group_sent", "{s}");
    let gfile = s["file_id"].as_str().unwrap().to_string();
    wait_until("bob's group copy checked", Duration::from_secs(90), || {
        f = file(bob, &gfile);
        matches!(f["state"].as_str(), Some("checked" | "accepted"))
    });
    assert_eq!(f["media"]["duration_ms"], VOICE_MS, "the group: {f}");

    // Note to Self, on the owner's other device
    wait_until("carol takes notes", T, || {
        owner_raw(alice, json!({"cmd": "notes"}))["ok"]["devices"] == 1
    });
    let p = root.path().join("voice-20261204-101900.m4a");
    std::fs::copy(corpus("voice.m4a"), &p).unwrap();
    let n = owner_raw(
        alice,
        json!({"cmd": "note_file", "path": p.to_str().unwrap()}),
    );
    let note = n["ok"]["id"].as_str().unwrap().to_string();
    let mut on_carol = Value::Null;
    wait_until(
        "the voice note saved on carol",
        Duration::from_secs(90),
        || {
            on_carol = owner_raw(carol, json!({"cmd": "notes"}))["ok"]["notes"]
                .as_array()
                .unwrap()
                .iter()
                .find(|x| x["id"] == note.as_str())
                .cloned()
                .unwrap_or(Value::Null);
            on_carol["file"]["state"] == "saved"
        },
    );
    assert_eq!(
        on_carol["file"]["duration_ms"], VOICE_MS,
        "Note to Self: {on_carol}"
    );
}
