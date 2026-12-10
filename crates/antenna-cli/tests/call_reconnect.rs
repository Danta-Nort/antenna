// SPDX-License-Identifier: AGPL-3.0-only
//! A change of network mid-call (`docs/proposals/CALLS.md` §2.6 point 4, "Reconnecting"): the call must come back, as
//! FaceTime's and WhatsApp's do, and end as failed only when no path returns in 30 s.
//!
//! Two real `antennad` paired at trust 2 with their mailboxes on the M1 server in the test process (so every call step
//! goes through the mailboxes, D-201, and the media through TURN only, D-189), and two real WebRTC peers behind them
//! (`calls-check peer`, Pion), which reconnect as the app does (`calls-check/peer_reconnect.go` mirrors
//! `lib/state/calls.dart`). Media go through a local TURN server (`calls-check turn`, with the relay's ticket scheme).
//! One side's whole network runs through `calls-check impair`: its TURN leg (UDP) and its node's mailbox connections
//! (TCP, `antennad --test-mailbox-via`). The outage drops every packet for a while; then a new network comes up: new
//! source ports towards the relay (the old allocations are gone) and the TCP connections from before stay dead without
//! a reset, as after Wi-Fi to cellular.
//!
//! Needs the Go tool: `CALLS_CHECK_BIN=<path to a calls-check built from tools/calls-check>`; skipped without it, and
//! ignored by default (each case is a real call of 30 to 70 s):
//!
//! ```sh
//! (cd tools/calls-check && go build -o /tmp/calls-check .)
//! CALLS_CHECK_BIN=/tmp/calls-check cargo test -p antenna-cli --test call_reconnect -- --ignored --test-threads 1
//! ```
//!
//! `CALL_RECONNECT_NO_FETCH=1` runs the peers as the app before it asked its node for a fresh read on a drop (the
//! negative control); `CALL_RECONNECT_LOGS=1` prints every process's log.
// Live daemons over the control socket: on Windows the daemon does not start before W1 (D-134, WP-4, WP-5).
#![cfg(unix)]

mod common;

use std::{
    fs::File,
    io::{BufRead, BufReader, Write},
    os::unix::{fs::PermissionsExt, net::UnixStream},
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    time::{Duration, Instant},
};

use common::*;
use serde_json::{Value, json};

/// The app's wait for a path after a drop (`callReconnectLimit`).
const LIMIT: Duration = Duration::from_secs(30);
/// Pairing and the first mailbox announcements on a loaded machine.
const SETTLE: Duration = Duration::from_secs(120);

/// The M1 server on its own thread and runtime.
struct MbxServer {
    addr: std::net::SocketAddr,
    stop: Option<std::sync::mpsc::Sender<()>>,
    thread: Option<std::thread::JoinHandle<()>>,
    _dir: tempfile::TempDir,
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
            addr,
            stop: Some(stop_tx),
            thread: Some(thread),
            _dir: dir,
        }
    }

    fn url(&self) -> String {
        format!("http://{}/", self.addr)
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

/// A helper process of the test (a `calls-check` command), its output in files; killed by PID when dropped.
struct Tool {
    name: String,
    child: Child,
    out: PathBuf,
    err: PathBuf,
}

impl Tool {
    fn spawn(bin: &Path, dir: &Path, name: &str, args: &[String]) -> Self {
        let out = dir.join(format!("{name}.out"));
        let err = dir.join(format!("{name}.err"));
        let mut cmd = Command::new(bin);
        cmd.clean_env()
            .args(args)
            .stdin(Stdio::null())
            .stdout(File::create(&out).unwrap())
            .stderr(File::create(&err).unwrap());
        let child = cmd.spawn().unwrap();
        Self {
            name: name.into(),
            child,
            out,
            err,
        }
    }

    fn log(&self) -> String {
        std::fs::read_to_string(&self.err).unwrap_or_default()
            + &std::fs::read_to_string(&self.out).unwrap_or_default()
    }

    /// Waits until the output says `what`.
    fn wait_for(&self, what: &str, within: Duration) {
        let t = Instant::now();
        while !self.log().contains(what) {
            assert!(
                t.elapsed() < within,
                "{}: no {what:?} within {within:?}:\n{}",
                self.name,
                self.log()
            );
            std::thread::sleep(Duration::from_millis(100));
        }
    }

    fn signal(&self, sig: &str) {
        let st = Command::new("kill")
            .args([sig, &self.child.id().to_string()])
            .status()
            .unwrap();
        assert!(st.success(), "kill {sig} {}", self.name);
    }

    /// The JSON report the peer prints when its call ends.
    fn report(mut self, within: Duration) -> Value {
        let t = Instant::now();
        loop {
            if self.child.try_wait().unwrap().is_some() {
                break;
            }
            assert!(
                t.elapsed() < within,
                "{} did not finish:\n{}",
                self.name,
                self.log()
            );
            std::thread::sleep(Duration::from_millis(200));
        }
        let out = std::fs::read_to_string(&self.out).unwrap_or_default();
        out.lines()
            .rev()
            .find_map(|l| serde_json::from_str::<Value>(l).ok())
            .unwrap_or_else(|| panic!("{}: no report:\n{}", self.name, self.log()))
    }
}

impl Drop for Tool {
    fn drop(&mut self) {
        if self.child.try_wait().ok().flatten().is_none() {
            let _ = self.child.kill();
            let _ = self.child.wait();
        }
    }
}

fn free_port(udp: bool) -> u16 {
    if udp {
        std::net::UdpSocket::bind("127.0.0.1:0")
            .unwrap()
            .local_addr()
            .unwrap()
            .port()
    } else {
        std::net::TcpListener::bind("127.0.0.1:0")
            .unwrap()
            .local_addr()
            .unwrap()
            .port()
    }
}

fn calls_check() -> Option<PathBuf> {
    let p = PathBuf::from(std::env::var_os("CALLS_CHECK_BIN")?);
    p.exists().then_some(p)
}

/// One owner request on a fresh connection with a held session: the reply.
fn ok(n: &Node, req: Value) -> Value {
    let held = n.held_session();
    let mut s = UnixStream::connect(n.dir.join("antennad.sock")).unwrap();
    let hello = json!({"hello": {"proto": "x-control/8", "role": "owner", "session": held.token}});
    writeln!(s, "{hello}").unwrap();
    writeln!(s, "{}", json!({ "req": req })).unwrap();
    for l in BufReader::new(s.try_clone().unwrap()).lines() {
        let v: Value = serde_json::from_str(&l.unwrap()).unwrap();
        if v.get("ok").is_some() {
            return v["ok"].clone();
        }
        assert!(v.get("err").is_none(), "{}: {req} → {v}", n.name);
    }
    panic!("no reply");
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

/// Whose network breaks.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Side {
    Caller,
    Callee,
}

/// One case: the call, the outage, and what the app does on a drop.
struct Case {
    side: Side,
    outage: Duration,
    /// The same network comes back (a loss of signal), instead of a new one.
    keeps_path: bool,
    /// Both peers ask their node for a fresh read when the path drops (`mailbox_fetch`), as the app does.
    fetch_on_drop: bool,
    /// The call's length after it connects.
    duration: Duration,
    /// The caller restarts ICE this long after the drop (the app: 2 s after `disconnected`).
    restart_delay: Duration,
}

/// What both sides reported.
struct Outcome {
    caller: Value,
    callee: Value,
}

impl Outcome {
    fn drops(r: &Value) -> Vec<Value> {
        r["drops"].as_array().cloned().unwrap_or_default()
    }

    /// Every drop on both sides came back; the longest time from a drop to connected again.
    fn recovered_ms(&self) -> Option<f64> {
        let all: Vec<Value> = Self::drops(&self.caller)
            .into_iter()
            .chain(Self::drops(&self.callee))
            .collect();
        if all.is_empty() || all.iter().any(|d| d["recovered"] != true) {
            return None;
        }
        all.iter()
            .filter_map(|d| d["recovered_ms"].as_f64())
            .reduce(f64::max)
    }

    fn summary(&self) -> String {
        format!("caller: {}\ncallee: {}", self.caller, self.callee)
    }
}

fn run(mut c: Case) -> Outcome {
    // The negative control: the peers behave as the app before it asked its node for a fresh read on a drop
    if std::env::var_os("CALL_RECONNECT_NO_FETCH").is_some() {
        c.fetch_on_drop = false;
    }
    let Some(bin) = calls_check() else {
        eprintln!("skipped: CALLS_CHECK_BIN does not name a built tools/calls-check");
        return Outcome {
            caller: Value::Null,
            callee: Value::Null,
        };
    };
    let root = tempfile::tempdir().unwrap();
    let logs = root.path().join("logs");
    std::fs::create_dir(&logs).unwrap();
    let server = MbxServer::start();
    let relay = LocalRelay::start();

    // TURN: one server, each side's leg through its own network
    // A relay grant's secret is 32 to 128 lowercase hex characters
    let secret: String = (0..48)
        .map(|i| char::from(b"0123456789abcdef"[(i * 7 + 3) % 16]))
        .collect();
    let secret_file = root.path().join("turn.secret");
    std::fs::write(&secret_file, &secret).unwrap();
    std::fs::set_permissions(&secret_file, std::fs::Permissions::from_mode(0o600)).unwrap();
    let turn_port = free_port(true);
    let turn = Tool::spawn(
        &bin,
        &logs,
        "turn",
        &[
            "turn".into(),
            "--listen".into(),
            format!("127.0.0.1:{turn_port}"),
            "--secret-file".into(),
            secret_file.display().to_string(),
        ],
    );
    turn.wait_for("listening", T);
    let net = |name: &str, broken: bool| {
        let udp = free_port(true);
        let tcp = free_port(false);
        let mut args = vec![
            "impair".to_string(),
            "--to".into(),
            format!("127.0.0.1:{turn_port}"),
            "--listen".into(),
            format!("127.0.0.1:{udp}"),
            "--tcp-listen".into(),
            format!("127.0.0.1:{tcp}"),
            "--tcp-to".into(),
            server.addr.to_string(),
        ];
        if broken {
            args.extend(["--outage-for".into(), format!("{}ms", c.outage.as_millis())]);
            if c.keeps_path {
                args.push("--outage-keeps-path".into());
            }
        }
        let t = Tool::spawn(&bin, &logs, &format!("net-{name}"), &args);
        t.wait_for("tcp ", T);
        (t, udp, tcp)
    };
    let (net_a, udp_a, tcp_a) = net("alice", c.side == Side::Caller);
    let (net_b, udp_b, tcp_b) = net("bob", c.side == Side::Callee);

    let node = |name: &str, via: u16| {
        let mut n = Node::new(root.path(), name, Net::LocalRelay(relay.url.clone()));
        n.extra_args = vec![
            "--test-mailbox-http".into(),
            "--test-mailbox-via".into(),
            format!("127.0.0.1:{via}"),
        ];
        n.start();
        n.init();
        n.owner_json(&["mailbox", "on", "--server", &server.url()]);
        n
    };
    let alice = node("alice", tcp_a);
    let bob = node("bob", tcp_b);
    pair(&alice, &bob, 2);
    for (x, y) in [(&alice, &bob), (&bob, &alice)] {
        let t = Instant::now();
        while !(mbx_link(x, &y.name)["announced"] == true
            && mbx_link(y, &x.name)["peer_epoch"].as_u64().is_some())
        {
            assert!(
                t.elapsed() < SETTLE,
                "{} to know {}'s epoch",
                x.name,
                y.name
            );
            std::thread::sleep(Duration::from_millis(200));
        }
    }
    // alice's node learns that bob's takes calls
    alice.send("bob", "hello");
    for (n, port) in [(&alice, udp_a), (&bob, udp_b)] {
        ok(
            n,
            json!({"cmd": "relay_grant_add", "id": "local",
                   "urls": [format!("turn:127.0.0.1:{port}?transport=udp")], "secret": secret}),
        );
    }
    let pw = |n: &Node| {
        let f = root.path().join(format!("{}.pw", n.name));
        std::fs::write(&f, format!("{}\n", n.password)).unwrap();
        std::fs::set_permissions(&f, std::fs::Permissions::from_mode(0o600)).unwrap();
        f.display().to_string()
    };
    let peer_args = |n: &Node| {
        vec![
            "peer".to_string(),
            "--data-dir".into(),
            n.dir.display().to_string(),
            "--password-file".into(),
            pw(n),
            "--json".into(),
            format!("--fetch-on-drop={}", c.fetch_on_drop),
            "--restart-delay".into(),
            format!("{}ms", c.restart_delay.as_millis()),
        ]
    };
    let mut args = peer_args(&bob);
    args.extend(["--calls".into(), "1".into(), "--wait".into(), "90s".into()]);
    let callee = Tool::spawn(&bin, &logs, "peer-bob", &args);
    callee.wait_for("waiting for a call", T);
    let mut args = peer_args(&alice);
    args.extend([
        "--call".into(),
        "bob".into(),
        "--duration".into(),
        format!("{}ms", c.duration.as_millis()),
    ]);
    let caller = Tool::spawn(&bin, &logs, "peer-alice", &args);
    caller.wait_for("media for", Duration::from_secs(60));
    callee.wait_for("media for", T);
    // A few seconds of a running call, then the outage
    std::thread::sleep(Duration::from_secs(4));
    let broken = if c.side == Side::Caller {
        &net_a
    } else {
        &net_b
    };
    broken.signal("-USR1");
    let within = c.duration + LIMIT + Duration::from_secs(60);
    let caller_rep = caller.report(within);
    let callee_rep = callee.report(T);
    let o = Outcome {
        caller: caller_rep,
        callee: callee_rep,
    };
    eprintln!(
        "{:?} outage of {:?} ({}), fetch on drop {}:\n{}",
        c.side,
        c.outage,
        if c.keeps_path {
            "same network"
        } else {
            "new network"
        },
        c.fetch_on_drop,
        o.summary()
    );
    if std::env::var_os("CALL_RECONNECT_LOGS").is_some() {
        for t in [&net_a, &net_b, &turn] {
            eprintln!("--- {}\n{}", t.name, t.log());
        }
        for (name, f) in [
            ("peer-alice", "peer-alice.err"),
            ("peer-bob", "peer-bob.err"),
        ] {
            eprintln!(
                "--- {name}\n{}",
                std::fs::read_to_string(logs.join(f)).unwrap_or_default()
            );
        }
        eprintln!("--- alice\n{}\n--- bob\n{}", alice.log(), bob.log());
    }
    drop((net_a, net_b, turn));
    o
}

fn assert_recovers(c: Case) -> f64 {
    let o = run(c);
    if o.caller.is_null() {
        return 0.0;
    }
    let ms = o
        .recovered_ms()
        .unwrap_or_else(|| panic!("the call did not come back:\n{}", o.summary()));
    for r in [&o.caller, &o.callee] {
        assert_eq!(r["pass"], true, "{}", o.summary());
        assert!(
            !r["ended_by"].as_str().unwrap_or("").contains("gave up"),
            "{}",
            o.summary()
        );
    }
    ms
}

#[test]
#[ignore = "a real call of about a minute; needs CALLS_CHECK_BIN"]
fn the_callee_on_a_new_network_after_3_s_comes_back() {
    assert_recovers(Case {
        side: Side::Callee,
        outage: Duration::from_secs(3),
        keeps_path: false,
        fetch_on_drop: true,
        duration: Duration::from_secs(40),
        restart_delay: Duration::from_secs(2),
    });
}

#[test]
#[ignore = "a real call of about a minute; needs CALLS_CHECK_BIN"]
fn the_callee_on_a_new_network_after_10_s_comes_back() {
    assert_recovers(Case {
        side: Side::Callee,
        outage: Duration::from_secs(10),
        keeps_path: false,
        fetch_on_drop: true,
        duration: Duration::from_secs(40),
        restart_delay: Duration::from_secs(2),
    });
}

#[test]
#[ignore = "a real call of about a minute; needs CALLS_CHECK_BIN"]
fn the_callee_on_a_new_network_after_25_s_comes_back() {
    assert_recovers(Case {
        side: Side::Callee,
        outage: Duration::from_secs(25),
        keeps_path: false,
        fetch_on_drop: true,
        duration: Duration::from_secs(55),
        restart_delay: Duration::from_secs(2),
    });
}

#[test]
#[ignore = "a real call of about a minute; needs CALLS_CHECK_BIN"]
fn the_caller_on_a_new_network_after_10_s_comes_back() {
    assert_recovers(Case {
        side: Side::Caller,
        outage: Duration::from_secs(10),
        keeps_path: false,
        fetch_on_drop: true,
        duration: Duration::from_secs(40),
        restart_delay: Duration::from_secs(2),
    });
}

#[test]
#[ignore = "a real call of about a minute; needs CALLS_CHECK_BIN"]
fn the_caller_on_a_new_network_after_25_s_comes_back() {
    assert_recovers(Case {
        side: Side::Caller,
        outage: Duration::from_secs(25),
        keeps_path: false,
        fetch_on_drop: true,
        duration: Duration::from_secs(55),
        restart_delay: Duration::from_secs(2),
    });
}

/// The caller's ICE restart cannot leave while its network is down: its node tries the step every second. Those tries
/// must outlast the outage the app waits through (30 s after the drop). The restart goes right at the drop here, as it
/// does when libwebrtc reports the drop sooner than Pion's 5 s; with tries for 20 s the node then ended the call
/// (`link_failed`) while the app still reconnected (negative control, seen failing once with `ANSWERED_RETRY_MS` at
/// 20 s).
#[test]
#[ignore = "a real call of about a minute; needs CALLS_CHECK_BIN"]
fn the_caller_on_a_new_network_after_27_s_comes_back() {
    assert_recovers(Case {
        side: Side::Caller,
        outage: Duration::from_secs(27),
        keeps_path: false,
        fetch_on_drop: true,
        duration: Duration::from_secs(55),
        restart_delay: Duration::ZERO,
    });
}

#[test]
#[ignore = "a real call of about a minute; needs CALLS_CHECK_BIN"]
fn a_short_loss_of_signal_on_the_same_network_comes_back() {
    assert_recovers(Case {
        side: Side::Callee,
        outage: Duration::from_secs(10),
        keeps_path: true,
        fetch_on_drop: true,
        duration: Duration::from_secs(40),
        restart_delay: Duration::from_secs(2),
    });
}

/// Past the app's 30 s wait the call ends as failed on both sides, cleanly: no side keeps a call the other ended.
#[test]
#[ignore = "a real call of about a minute; needs CALLS_CHECK_BIN"]
fn an_outage_longer_than_the_wait_ends_the_call_as_failed() {
    let o = run(Case {
        side: Side::Callee,
        outage: Duration::from_secs(40),
        keeps_path: false,
        fetch_on_drop: true,
        duration: Duration::from_secs(60),
        restart_delay: Duration::from_secs(2),
    });
    if o.caller.is_null() {
        return;
    }
    assert!(o.recovered_ms().is_none(), "{}", o.summary());
    for r in [&o.caller, &o.callee] {
        assert_eq!(r["pass"], false, "{}", o.summary());
    }
}

/// A TCP proxy that plays one node's network for [`a_fetch_after_a_change_of_network_reads_on_fresh_connections`]:
/// after [`Switch::switch`] every connection opened before stays dead without a reset (a socket on a vanished
/// interface), and new ones work (the new network). Threads, so the test needs no Go tool.
struct Switch {
    addr: std::net::SocketAddr,
    network: std::sync::Arc<(std::sync::Mutex<u64>, std::sync::Condvar)>,
}

impl Switch {
    fn start(to: std::net::SocketAddr) -> Self {
        let ln = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = ln.local_addr().unwrap();
        let network = std::sync::Arc::new((std::sync::Mutex::new(0u64), std::sync::Condvar::new()));
        let g = network.clone();
        std::thread::spawn(move || {
            for c in ln.incoming() {
                let Ok(c) = c else { return };
                let Ok(up) = std::net::TcpStream::connect(to) else {
                    continue;
                };
                let mine = *g.0.lock().unwrap();
                for (mut from, mut to) in
                    [(c.try_clone().unwrap(), up.try_clone().unwrap()), (up, c)]
                {
                    let g = g.clone();
                    std::thread::spawn(move || {
                        let mut buf = [0u8; 16 * 1024];
                        loop {
                            let n = std::io::Read::read(&mut from, &mut buf).unwrap_or(0);
                            // A connection of an older network never carries another byte, nor its close
                            let mut now = g.0.lock().unwrap();
                            while *now != mine {
                                now = g.1.wait(now).unwrap();
                            }
                            drop(now);
                            if n == 0 || to.write_all(&buf[..n]).is_err() {
                                let _ = to.shutdown(std::net::Shutdown::Both);
                                return;
                            }
                        }
                    });
                }
            }
        });
        Self { addr, network }
    }

    fn switch(&self) {
        *self.network.0.lock().unwrap() += 1;
        self.network.1.notify_all();
    }
}

fn texts_in(n: &Node, contact: &str, text: &str) -> usize {
    n.json(&["history", contact, "--limit", "200"])["messages"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|m| m["direction"] == "in" && m["text"] == text)
        .count()
}

/// bob's network changes under his node: its long poll and its kept-alive connections hang on the old path. The app's
/// `mailbox_fetch` (what it sends when a call's path drops, or when it comes to the front) reads at once on new
/// connections; before, the read went out on a kept-alive connection of the old network and hung for its 15 s timeout,
/// and a call's ICE restart waited with it (`the_callee_on_a_new_network_after_3_s_comes_back` took 16 s). Negative
/// control, seen failing once: without `fresh_connections` in `mailbox_fetch`, alice's text came after 15 s.
#[test]
fn a_fetch_after_a_change_of_network_reads_on_fresh_connections() {
    let root = tempfile::tempdir().unwrap();
    let server = MbxServer::start();
    let relay = LocalRelay::start();
    let net = Switch::start(server.addr);
    let node = |name: &str, more: &[String]| {
        let mut n = Node::new(root.path(), name, Net::LocalRelay(relay.url.clone()));
        n.extra_args = vec!["--test-mailbox-http".into()];
        n.extra_args.extend(more.iter().cloned());
        n.start();
        n.init();
        n.owner_json(&["mailbox", "on", "--server", &server.url()]);
        n
    };
    let alice = node("alice", &[]);
    let bob = node("bob", &["--test-mailbox-via".into(), net.addr.to_string()]);
    pair(&alice, &bob, 2);
    for (x, y) in [(&alice, &bob), (&bob, &alice)] {
        let t = Instant::now();
        while !(mbx_link(x, &y.name)["announced"] == true
            && mbx_link(y, &x.name)["peer_epoch"].as_u64().is_some())
        {
            assert!(
                t.elapsed() < SETTLE,
                "{} to know {}'s epoch",
                x.name,
                y.name
            );
            std::thread::sleep(Duration::from_millis(200));
        }
    }
    // bob's node has kept-alive connections and a long poll open; then the network changes
    alice.send("bob", "before");
    let t = Instant::now();
    while texts_in(&bob, "alice", "before") == 0 {
        assert!(t.elapsed() < T, "the first text did not arrive");
        std::thread::sleep(Duration::from_millis(200));
    }
    std::thread::sleep(Duration::from_secs(1));
    net.switch();
    alice.send("bob", "after the switch");
    let fetched = Instant::now();
    let r = ok(&bob, json!({"cmd": "mailbox_fetch", "timeout_ms": 8000}));
    while texts_in(&bob, "alice", "after the switch") == 0 {
        assert!(
            fetched.elapsed() < Duration::from_secs(8),
            "the text did not come within 8 s of mailbox_fetch ({r})"
        );
        std::thread::sleep(Duration::from_millis(100));
    }
    eprintln!(
        "after the switch: read {} ms after mailbox_fetch ({r})",
        fetched.elapsed().as_millis()
    );
}
