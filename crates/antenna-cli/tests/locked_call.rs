// SPDX-License-Identifier: AGPL-3.0-only
//! A call answered on a locked phone (D-217 with D-164 as amended 2026-12-06): one real `antennad` for the contact, the
//! M1 `antenna-server` in the test process on loopback, and the phone as the embedded core (`antenna-mobile`) on a
//! split store opened from its device slot without the unlock key, so its call runs on the receive store alone.
//!
//! What is checked: a text that came before the call and waited for the history is in the chat once the phone is
//! unlocked, however many turns the call took in between (each turn is a step of the link's ratchet, and the ratchet
//! keeps only a few old receiving chains).

// Live daemons over the control socket: on Windows the daemon does not start before W1 (D-134, WP-4, WP-5).
#![cfg(unix)]

mod common;

use std::{
    io::{BufRead, BufReader, Write},
    os::unix::net::UnixStream,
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

const DEVICE_KEY: [u8; 32] = [0x5a; 32];
const UNLOCK_KEY: [u8; 32] = [0x3c; 32];
const SDP: &str = "v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n\
m=audio 9 UDP/TLS/RTP/SAVPF 111\r\nc=IN IP4 0.0.0.0\r\na=mid:0\r\n\
a=fingerprint:sha-256 AB:CD:EF:01\r\n\
a=candidate:3 1 udp 41885439 198.51.100.4 49200 typ relay raddr 192.0.2.10 rport 50000\r\n";

fn wait_until(what: &str, timeout: Duration, mut f: impl FnMut() -> bool) {
    let t = Instant::now();
    while !f() {
        assert!(t.elapsed() < timeout, "timed out waiting for {what}");
        std::thread::sleep(Duration::from_millis(200));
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

fn texts_in(n: &Node, contact: &str) -> Vec<String> {
    n.json(&["history", contact, "--limit", "500"])["messages"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|m| m["direction"] == "in" && m["kind"] == "text")
        .map(|m| m["text"].as_str().unwrap().to_string())
        .collect()
}

fn spooled(n: &Node) -> usize {
    std::fs::read_dir(n.dir.join("spool"))
        .map(|d| {
            d.flatten()
                .filter(|e| e.file_name().to_string_lossy().ends_with(".cbor"))
                .count()
        })
        .unwrap_or(0)
}

/// One owner request (x-control/7) on a fresh connection in the held session `held`: the final line, which must be
/// `ok`.
fn ok(n: &Node, held: &Held, req: Value) -> Value {
    let mut s = UnixStream::connect(n.dir.join("antennad.sock")).unwrap();
    let hello = json!({"hello": {"proto": "x-control/7", "role": "owner", "session": held.token}});
    writeln!(s, "{hello}").unwrap();
    writeln!(s, "{}", json!({ "req": req })).unwrap();
    for l in BufReader::new(s).lines() {
        let v: Value = serde_json::from_str(&l.unwrap()).unwrap();
        if v.get("ok").is_some() || v.get("err").is_some() {
            assert!(v.get("ok").is_some(), "{req} → {v}");
            return v["ok"].clone();
        }
    }
    panic!("no reply to {req}");
}

/// An owner subscription of a daemon, read with a timeout.
struct Sub {
    lines: BufReader<UnixStream>,
    part: Vec<u8>,
}

impl Sub {
    fn open(n: &Node) -> Self {
        let held = n.held_session();
        let mut s = UnixStream::connect(n.dir.join("antennad.sock")).unwrap();
        let hello =
            json!({"hello": {"proto": "x-control/7", "role": "owner", "session": held.token}});
        writeln!(s, "{hello}").unwrap();
        writeln!(s, "{}", json!({"req": {"cmd": "subscribe"}})).unwrap();
        std::mem::forget(held);
        s.set_read_timeout(Some(Duration::from_millis(300)))
            .unwrap();
        let mut sub = Sub {
            lines: BufReader::new(s),
            part: Vec::new(),
        };
        assert!(
            sub.wait("subscribed", T, |_| true).is_some(),
            "{}: no answer to subscribe",
            n.name
        );
        sub
    }

    /// The first event of `kind` that `f` accepts within `within`.
    fn wait(&mut self, kind: &str, within: Duration, f: impl Fn(&Value) -> bool) -> Option<Value> {
        let t = Instant::now();
        while t.elapsed() < within {
            match self.lines.read_until(b'\n', &mut self.part) {
                Ok(n) if n > 0 && self.part.ends_with(b"\n") => {
                    let v: Option<Value> = serde_json::from_slice(&self.part).ok();
                    self.part.clear();
                    if let Some(v) = v
                        && v["event"]["kind"] == kind
                        && f(&v["event"])
                    {
                        return Some(v["event"].clone());
                    }
                }
                Ok(0) => panic!("the daemon closed the subscription"),
                _ => {}
            }
        }
        None
    }
}

/// What the test hears from the phone's embedded core: (connection, line).
type Heard = mpsc::Receiver<(i64, Option<Vec<u8>>)>;

/// The phone's app: its embedded core and what it says, by connection, kept until a connection asks for them.
struct App {
    core: antenna_mobile::Core,
    rx: Heard,
    kept: Vec<(i64, Value)>,
}

impl App {
    /// The core on `n`'s folder with the device key and no unlock key: the phone is locked.
    fn locked(n: &Node) -> Self {
        let (tx, rx) = mpsc::channel();
        let tx = Mutex::new(tx);
        let sink: antenna_mobile::Sink = Arc::new(move |id, b| {
            let _ = tx.lock().unwrap().send((id, b));
        });
        let core = antenna_mobile::Core::start(
            antenna_mobile::Config {
                data_dir: n.dir.clone(),
                links_dir: n.links(),
                relay: "disabled".into(),
                bind_ip: Some([127, 0, 0, 1].into()),
                device_key: Some(antenna_core::keystore::slots::DeviceKey::new(
                    zeroize::Zeroizing::new(DEVICE_KEY),
                )),
                pin_secret: Default::default(),
                unlock_key: Default::default(),
                test_mailbox_http: true,
            },
            sink,
        )
        .unwrap();
        App {
            core,
            rx,
            kept: vec![],
        }
    }

    /// The next JSON line of connection `id` within `within`.
    fn line_within(&mut self, id: i64, within: Duration) -> Option<Value> {
        if let Some(i) = self.kept.iter().position(|(c, _)| *c == id) {
            return Some(self.kept.remove(i).1);
        }
        let until = Instant::now() + within;
        loop {
            let left = until.checked_duration_since(Instant::now())?;
            let (from, b) = self.rx.recv_timeout(left).ok()?;
            let Some(b) = b else { continue };
            let Ok(v) = serde_json::from_slice::<Value>(&b) else {
                continue;
            };
            if from == id {
                return Some(v);
            }
            self.kept.push((from, v));
        }
    }

    fn line(&mut self, id: i64) -> Value {
        self.line_within(id, T)
            .unwrap_or_else(|| panic!("no line on connection {id}"))
    }

    fn hello(&mut self, session: Option<&str>) -> i64 {
        let id = self.core.open();
        let mut hello =
            json!({"hello": {"proto": antenna_proto::control::CONTROL_PROTO, "role": "owner"}});
        if let Some(t) = session {
            hello["hello"]["session"] = json!(t);
        }
        self.core.write(id, format!("{hello}\n").into_bytes());
        let ok = self.line(id);
        assert!(ok.get("hello_ok").is_some(), "{ok}");
        id
    }

    fn send(&self, id: i64, req: &Value) {
        self.core
            .write(id, format!("{}\n", json!({ "req": req })).into_bytes());
    }

    /// One request on a connection of its own in session `token`: its final line, which must be `ok`.
    fn ok(&mut self, token: &str, req: Value) -> Value {
        let id = self.hello(Some(token));
        self.send(id, &req);
        loop {
            let v = self.line(id);
            if v.get("err").is_some() {
                panic!("{req} → {v}");
            }
            if v.get("ok").is_some() {
                self.core.close(id);
                return v["ok"].clone();
            }
        }
    }

    /// The call's session (`req`, a `call_session` request) on the locked phone and its subscription: the connection
    /// that holds it, its token, the subscription's connection.
    fn call_session(&mut self, req: Value) -> (i64, String, i64) {
        let call_conn = self.hello(None);
        self.send(call_conn, &req);
        let token = loop {
            let v = self.line(call_conn);
            assert!(v.get("err").is_none(), "call_session: {v}");
            if v["event"]["kind"] == "session" {
                break v["event"]["token"].as_str().unwrap().to_string();
            }
        };
        let st = self.ok(&token, json!({"cmd": "status"}));
        assert_eq!(st["history_after_call"], true, "{st}");
        let sub = self.hello(Some(&token));
        self.send(sub, &json!({"cmd": "subscribe"}));
        self.wait(sub, "subscribed", T, |_| true)
            .expect("the call's subscription");
        (call_conn, token, sub)
    }

    /// The first event of `kind` on connection `id` that `f` accepts within `within`.
    fn wait(
        &mut self,
        id: i64,
        kind: &str,
        within: Duration,
        f: impl Fn(&Value) -> bool,
    ) -> Option<Value> {
        let until = Instant::now() + within;
        loop {
            let left = until.checked_duration_since(Instant::now())?;
            let v = self.line_within(id, left)?;
            if v["event"]["kind"] == kind && f(&v["event"]) {
                return Some(v["event"].clone());
            }
        }
    }
}

/// A relay candidate of turn `i` (each one new, so none is taken for a repeat).
fn candidate(i: usize) -> Value {
    json!([{"candidate": format!("candidate:{i} 1 udp 41885439 198.51.100.4 {} typ relay raddr 192.0.2.10 rport 50000", 49200 + i), "mid": "0", "index": 0}])
}

/// alice (a computer) and bob (the phone) paired at level 3, both with their mailbox on the test server; bob has
/// alice's first text. Then bob's app unlocked once since the update (the store split, both slots written) and closed.
struct Phone {
    alice: Node,
    bob: Node,
    server: MbxServer,
    _root: tempfile::TempDir,
}

fn locked_phone() -> Phone {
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
    let mut bob = node("bob");
    for n in [&alice, &bob] {
        n.owner_json(&["mailbox", "on", "--server", &server.url]);
    }
    pair(&alice, &bob, 3);
    for (x, y) in [(&alice, &bob), (&bob, &alice)] {
        wait_until(&format!("{} to know {}'s epoch", x.name, y.name), T, || {
            mbx_link(x, &y.name)["announced"] == true
                && mbx_link(y, &x.name)["peer_epoch"].as_u64().is_some()
        });
    }
    // alice's node knows bob's features (a call needs `call/0`, the ring `call-ring/0`)
    alice.send("bob", "hello");
    wait_until("bob to have alice's hello", T, || {
        texts_in(&bob, "alice") == ["hello"]
    });
    bob.stop();
    {
        use antenna_core::keystore::{self, slots};
        let ks = keystore::read(&bob.dir).unwrap();
        let root_key = keystore::unlock_bytes(&ks, bob.password.as_bytes()).unwrap();
        antenna_core::store::split::migrate(&bob.dir, &root_key.db_key(), &root_key.history_key())
            .unwrap();
        slots::device_set_receive(&bob.dir, &DEVICE_KEY, &root_key, &ks).unwrap();
        slots::unlock_set(&bob.dir, &UNLOCK_KEY, &root_key, &ks).unwrap();
    }
    Phone {
        alice,
        bob,
        server,
        _root: root,
    }
}

/// alice writes `text` to bob, whose node is away: it lands in bob's mailbox.
fn write_to_bob(p: &Phone, text: &str) {
    let before = p.server.blobs();
    p.alice.json(&["send", "bob", text, "--wait", "0"]);
    wait_until("alice's text in bob's mailbox", T, || {
        p.server.blobs() > before
    });
}

/// The contact writes, then calls; the person answers on the lock screen and the call goes back and forth for ten
/// turns, each a step of the link's ratchet, before it ends. The phone unlocks (here: the app opened with the
/// password) while the contact is offline, so nothing can be sent again: the text that waited through the call is in
/// the chat, and nothing is left waiting.
#[test]
fn a_text_that_waited_through_a_locked_call_is_in_the_chat_after_the_unlock() {
    const TURNS: usize = 10;
    let mut p = locked_phone();
    write_to_bob(&p, "call me when you can");

    // The call's VoIP push starts the app with the phone locked: a session for the call only, on the receive store
    let mut app = App::locked(&p.bob);
    let (call_conn, token, sub) = app.call_session(json!({"cmd": "call_session"}));
    // The text is read into the spool and waits for the history
    wait_until("the text read from bob's mailbox", T, || {
        p.server.blobs() == 0
    });

    let mut sa = Sub::open(&p.alice);
    let held = p.alice.held_session();
    let r = ok(
        &p.alice,
        &held,
        json!({"cmd": "call_start", "contact": "bob", "media": "audio", "sdp": SDP}),
    );
    let call = r["call"].as_str().unwrap().to_string();
    app.wait(sub, "call", T, |e| {
        e["call"] == call.as_str() && e["phase"] == "incoming"
    })
    .expect("the locked phone rings with alice's offer");
    let ans = app.ok(
        &token,
        json!({"cmd": "call_answer", "call": call, "sdp": SDP}),
    );
    assert_eq!(ans["phase"], "answered");
    sa.wait("call", T, |e| {
        e["call"] == call.as_str() && e["phase"] == "answered"
    })
    .expect("alice's call is answered");
    // Back and forth: each side's candidates after the other's, so every turn is a new receiving chain at bob's
    for i in 0..TURNS {
        ok(
            &p.alice,
            &held,
            json!({"cmd": "call_ice", "call": call, "candidates": candidate(2 * i), "end": false}),
        );
        app.wait(sub, "call_signal", T, |e| {
            e["call"] == call.as_str() && e["signal"]["ice"]["candidates"] == candidate(2 * i)
        })
        .unwrap_or_else(|| panic!("turn {i}: alice's candidates reach the locked phone"));
        app.ok(
            &token,
            json!({"cmd": "call_ice", "call": call, "candidates": candidate(2 * i + 1), "end": false}),
        );
        sa.wait("call_signal", T, |e| {
            e["call"] == call.as_str() && e["signal"]["ice"]["candidates"] == candidate(2 * i + 1)
        })
        .unwrap_or_else(|| panic!("turn {i}: the phone's candidates reach alice"));
    }
    app.ok(
        &token,
        json!({"cmd": "call_hangup", "call": call, "reason": "ended"}),
    );
    sa.wait("call", T, |e| {
        e["call"] == call.as_str() && e["phase"] == "ended"
    })
    .expect("alice learns the call ended");
    // The call is over: iOS ends the app; alice's computer goes offline, so nothing of hers can come again
    app.core.close(sub);
    app.core.close(call_conn);
    drop(app);
    drop(held);
    p.alice.stop();

    // The person unlocks the phone and opens the app: the history opens, and the text is in the chat
    p.bob.start();
    p.bob.unlock();
    wait_until(
        "the text that waited through the call in bob's chat",
        T,
        || texts_in(&p.bob, "alice").contains(&"call me when you can".to_string()),
    );
    assert_eq!(
        texts_in(&p.bob, "alice"),
        ["hello", "call me when you can"],
        "once, after the earlier one"
    );
    assert_eq!(spooled(&p.bob), 0, "nothing is left in the spool");
}

/// The phone's extension on bob's folder while the phone is locked (no unlock key), as the app's own read for a call's
/// VoIP push runs it before the call's session opens.
fn extension_cfg(bob: &Node) -> antenna_core::extension::Config {
    antenna_core::extension::Config {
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
    }
}

/// While the call's session holds the data folder, the phone's extension cannot run for a text that comes meanwhile
/// (it shows only the push's "New message"): the session tells the text's notification once, with the contact's name
/// and the text, as the extension would have, and the app posts it. A text the extension already showed (the read for
/// the call's push) is not told again. Negative control (seen failing once): with the shown mark not checked, the text
/// shown before the call was told again.
#[test]
fn a_text_read_during_a_locked_call_is_notified_once_with_its_name_and_text() {
    use antenna_core::extension::{self, Glance, Outcome};
    let mut p = locked_phone();
    // The call's push: the app's own read of the mailboxes shows what waited, and leaves it marked as shown
    write_to_bob(&p, "before the call");
    let Outcome::Done(r) = extension::run(&extension_cfg(&p.bob)) else {
        panic!("the extension did not run");
    };
    let shown: Vec<_> = r
        .notices
        .iter()
        .filter_map(|n| match &n.glance {
            Some(Glance::Text(t)) => Some(t.clone()),
            _ => None,
        })
        .collect();
    assert_eq!(shown, ["before the call"], "{r:?}");

    // The call's session, with what the owner lets a notification show
    let mut app = App::locked(&p.bob);
    let (call_conn, token, sub) =
        app.call_session(json!({"cmd": "call_session", "preview": "content"}));
    // The session took the text from the spool; the extension showed it already, so it is not told again
    assert_eq!(
        app.wait(sub, "notice", Duration::from_secs(3), |_| true),
        None,
        "the text shown before the call is told again"
    );
    let mut sa = Sub::open(&p.alice);
    let held = p.alice.held_session();
    let r = ok(
        &p.alice,
        &held,
        json!({"cmd": "call_start", "contact": "bob", "media": "audio", "sdp": SDP}),
    );
    let call = r["call"].as_str().unwrap().to_string();
    app.wait(sub, "call", T, |e| {
        e["call"] == call.as_str() && e["phase"] == "incoming"
    })
    .expect("the locked phone rings with alice's offer");
    app.ok(
        &token,
        json!({"cmd": "call_answer", "call": call, "sdp": SDP}),
    );
    sa.wait("call", T, |e| {
        e["call"] == call.as_str() && e["phase"] == "answered"
    })
    .expect("alice's call is answered");

    // alice writes during the call (the session reads it from the mailbox at once)
    p.alice
        .json(&["send", "bob", "during the call", "--wait", "0"]);
    let n = app
        .wait(sub, "notice", T, |_| true)
        .expect("the text read during the call is told");
    assert_eq!(n["notice"]["title"], "alice", "{n}");
    assert_eq!(n["notice"]["kind"], "text", "{n}");
    assert_eq!(n["notice"]["text"], "during the call", "{n}");
    assert!(n["notice"]["thread"].is_string(), "{n}");
    // Once
    assert_eq!(
        app.wait(sub, "notice", Duration::from_secs(3), |_| true),
        None,
        "one notice"
    );

    app.ok(
        &token,
        json!({"cmd": "call_hangup", "call": call, "reason": "ended"}),
    );
    app.core.close(sub);
    app.core.close(call_conn);
    drop(app);
    drop(held);
    p.alice.stop();
    // Both texts are in the chat once the history opens
    p.bob.start();
    p.bob.unlock();
    wait_until("both texts in bob's chat", T, || {
        texts_in(&p.bob, "alice").len() == 3
    });
    assert_eq!(
        texts_in(&p.bob, "alice"),
        ["hello", "before the call", "during the call"]
    );
}
