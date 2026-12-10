// SPDX-License-Identifier: AGPL-3.0-only
//! Antenna's core embedded in a phone app (D-152, `docs/proposals/MOBILE.md`).
//!
//! A phone has no always-on daemon and no other process to run one: the app runs the daemon's [`Node`] in its own
//! process, on a runtime of its own, and talks to it in the control protocol the window already speaks (CONTROL), over
//! in-process connections instead of a unix socket ([`antenna_core::control::serve_in_process`]). So the keys, the
//! encrypted database, the links and every check stay where they are on a computer: in the core, not in the app's UI
//! code, and the UI code is the window's own.
//!
//! [`Core`] is the safe interface (and what this crate's tests drive); [`ffi`] exports it as a small C ABI for the
//! app's Dart code (`dart:ffi`): start, open a connection, write, close, stop. Bytes the core sends on a connection go
//! to one callback the app gives at start, from a core thread; the app copies them and frees them.
//!
//! The data folder is shared with the app's Notification Service Extension (D-164), which reads the mailboxes and
//! decrypts while the app sleeps ([`antenna_core::extension`], exported as `antenna_nse_run`). One process writes at
//! a time: the core holds the data folder's lock while the app is in the front, and [`Core::park`] gives it up when
//! the app goes to the background (iOS would also terminate a suspended app that holds a lock in a shared container);
//! [`Core::resume`] takes it back, waiting for an extension that is still at work.

use std::{
    collections::HashMap,
    fs::File,
    path::PathBuf,
    sync::{
        Arc, Mutex, PoisonError,
        atomic::{AtomicBool, AtomicI64, AtomicU64, Ordering},
    },
    time::Duration,
};

use antenna_core::{
    keystore::{
        pin::PinSecret,
        slots::{DeviceKey, UnlockKey},
    },
    node::{Node, NodeConfig},
    transport::{NetConfig, RelayConfig},
};
use tokio::{
    io::{AsyncReadExt as _, AsyncWriteExt as _},
    sync::mpsc,
};

pub mod ffi;

/// The core's version as `status` and `hello_ok` report it: the daemon's package version and the build commit.
pub const VERSION: &str = concat!(env!("CARGO_PKG_VERSION"), " (", env!("ANTENNA_COMMIT"), ")");

/// How many bytes one in-process connection buffers in each direction before the writer waits. A control line is at
/// most `MAX_LINE`; the pipe only has to keep both sides moving.
const PIPE_BYTES: usize = 64 * 1024;

/// Where the core keeps its data and how it reaches its contacts.
#[derive(Debug, Clone)]
pub struct Config {
    /// The data folder (made `0700`; on iOS inside the app's container, excluded from backups by the app).
    pub data_dir: PathBuf,
    /// The link folders (`<contact>/inbox`, `<contact>/shared`).
    pub links_dir: PathBuf,
    /// Relay: `n0`, `disabled` or a URL (as `antennad --relay`).
    pub relay: String,
    /// IP for direct sockets (as `antennad --bind-ip`); all interfaces when `None`. Tests keep to loopback.
    pub bind_ip: Option<std::net::IpAddr>,
    /// The phone's device key from its keychain (D-164); without it the node is never parked, only locked.
    pub device_key: Option<DeviceKey>,
    /// The phone's device secret for the PIN (D-170), shared with whoever gives it: the app may hand it over after
    /// the start. Empty: no PIN on this node.
    pub pin_secret: PinSecret,
    /// The phone's unlock key (D-164, amended 2026-12-06), shared with whoever gives it: the app hands it while the
    /// phone is unlocked and takes it away when it locks. Empty: the store stays one file.
    pub unlock_key: UnlockKey,
    /// TESTS ONLY, honoured by debug builds alone (as `antennad --test-mailbox-http`): plain `http://` to a loopback
    /// mailbox server, the test server of the integration tests.
    pub test_mailbox_http: bool,
}

/// What [`Core::park`] did.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Parked {
    /// The node was not unlocked: only the data folder's lock was given up.
    Nothing,
    /// The node is parked: it opens again by itself on [`Core::resume`].
    Parked,
    /// The node had to be locked (no device slot): the owner unlocks it again.
    Locked,
    /// [`Core::release_now`] only: the park could not finish in time, so the database connection was closed under it
    /// and the data folder's lock given up; the node is locked when the app comes back.
    Forced,
    /// [`Core::release_now`] only: the database could not be closed in time (a request held it), so the data folder's
    /// lock stays: two processes must never write one database.
    Held,
}

/// The most [`Core::release_now`] waits for a park to finish before it closes the database under it: iOS calls a
/// background task's expiration handler shortly before it suspends the app.
const RELEASE_WAIT: Duration = Duration::from_millis(1500);
/// The most [`Core::release_now`] then waits for a request that holds the database.
const CLOSE_WAIT: Duration = Duration::from_millis(500);

/// How long [`Core::resume`] waits for an extension that holds the data folder (iOS gives one about 30 s).
const RESUME_WAIT: Duration = Duration::from_secs(35);

/// What the app receives from a connection: its ID and the bytes the core sent, then `None` once when it ended.
pub type Sink = Arc<dyn Fn(i64, Option<Vec<u8>>) + Send + Sync>;

/// A running embedded core.
pub struct Core {
    rt: tokio::runtime::Runtime,
    node: Arc<Node>,
    conns: Mutex<HashMap<i64, mpsc::UnboundedSender<Vec<u8>>>>,
    next: AtomicI64,
    sink: Sink,
    data_dir: PathBuf,
    /// One data folder has one core, daemon or extension at a time (`data_lock`): held while the app is in the front,
    /// given up while it is parked in the background.
    lock: Mutex<Option<File>>,
    /// Counts the takes of [`Self::lock`]: a park gives up only the lock it found, never one a later resume took.
    lock_gen: AtomicU64,
    /// [`Self::release_now`] closed the database under a park that had not finished: the next resume locks the node.
    forced: AtomicBool,
}

impl Core {
    /// Starts the core: the data folder made and locked, the node created (locked: the app unlocks it with the owner's
    /// password, as the window does with a daemon).
    pub fn start(cfg: Config, sink: Sink) -> Result<Self, String> {
        // With the extension (a device key), it may be at work in the folder when the app starts: wait for it
        let wait = if cfg.device_key.is_some() {
            RESUME_WAIT
        } else {
            Duration::ZERO
        };
        let lock = prepare_data_dir(&cfg.data_dir, wait)?;
        panic_note(&cfg.data_dir);
        let relay = RelayConfig::parse(&cfg.relay).map_err(|e| e.to_string())?;
        let rt = tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .thread_name("antenna-core")
            .thread_stack_size(antenna_core::RUNTIME_THREAD_STACK)
            .build()
            .map_err(|e| format!("runtime: {e}"))?;
        let mut nc = NodeConfig::new(
            cfg.data_dir.clone(),
            NetConfig {
                relay,
                bind_ip: cfg.bind_ip,
            },
        );
        nc.daemon_version = format!("antennad {VERSION}");
        nc.update.version = env!("CARGO_PKG_VERSION").to_string();
        // Never bound: no socket exists on the phone. Agents the daemon would wake read it; the app wakes none.
        nc.control_socket = cfg.data_dir.join(antenna_proto::local::SOCKET_NAME);
        nc.files.links_dir = cfg.links_dir;
        // The app may not start processes, so the sandboxed check worker never runs here: pictures from people the
        // owner knows are checked in this process, everything else waits for the owner (D-158).
        nc.files.in_process_check = true;
        nc.device_key = cfg.device_key;
        nc.pin_secret = cfg.pin_secret;
        nc.unlock_key = cfg.unlock_key;
        nc.mailbox.http_loopback = cfg!(debug_assertions) && cfg.test_mailbox_http;
        let node = {
            let _in_rt = rt.enter();
            Node::new(nc)
        };
        tracing::info!("antenna core {VERSION} started (relay {})", cfg.relay);
        Ok(Self {
            rt,
            node,
            conns: Mutex::new(HashMap::new()),
            next: AtomicI64::new(1),
            sink,
            data_dir: cfg.data_dir,
            lock: Mutex::new(Some(lock)),
            lock_gen: AtomicU64::new(0),
            forced: AtomicBool::new(false),
        })
    }

    /// The app goes to the background: what was just sent goes into the contacts' mailboxes first (D-181, at most
    /// 15 s), then the node is parked (or locked when it could not open again by itself) and the data folder's lock is
    /// given up, so the extension can work and iOS can suspend the app.
    pub fn park(&self) -> Parked {
        self.park_within(Duration::from_secs(15))
    }

    /// [`Self::park`] with the mailbox flush capped at `limit`: what is left of the app's background task, less the time
    /// the park itself needs (T-14).
    pub fn park_within(&self, limit: Duration) -> Parked {
        let generation = self.lock_gen.load(Ordering::SeqCst);
        let node = self.node.clone();
        let r = self.rt.block_on(park_node(node, limit));
        self.give_up_lock(generation);
        r
    }

    /// iOS is about to suspend the app (a background task's expiration handler, T-14): the database must be closed and
    /// the data folder's lock given up now, or iOS ends the app (`0xdead10cc`). A park on its way stops its flush and
    /// finishes, or one runs without a flush, for at most [`RELEASE_WAIT`]; if it cannot finish, the database
    /// connection is closed under it. The links' file stores close too, whatever the park reached, and none opens
    /// again until the next resume. Safe from any thread, and again.
    pub fn release_now(&self) -> Parked {
        self.node.hurry_park();
        let generation = self.lock_gen.load(Ordering::SeqCst);
        let node = self.node.clone();
        let r = self.rt.block_on(async move {
            tokio::time::timeout(RELEASE_WAIT, park_node(node, Duration::ZERO)).await
        });
        // A park that did not finish never closed the stores, and a task still at work (a photo's pieces on their way
        // to the mailbox, a download) would open one again: each holds file locks on its database in the data folder
        let node = self.node.clone();
        let files = self.rt.block_on(async move {
            tokio::time::timeout(CLOSE_WAIT, node.close_files_now()).await
        });
        if files.is_err() {
            tracing::warn!("release: a file store did not close in time");
        }
        let r = match r {
            Ok(p) => p,
            Err(_) if self.node.close_db_now(CLOSE_WAIT) => {
                tracing::warn!(
                    "release: the park did not finish in time; the database was closed under it"
                );
                self.forced.store(true, Ordering::SeqCst);
                Parked::Forced
            }
            Err(_) => {
                tracing::warn!("release: the database stayed busy; the data folder stays locked");
                return Parked::Held;
            }
        };
        self.give_up_lock(generation);
        r
    }

    /// Gives up the data folder's lock if it is still the one taken before `generation` (a resume since took a new one).
    fn give_up_lock(&self, generation: u64) {
        let mut held = self.lock.lock().unwrap_or_else(PoisonError::into_inner);
        if self.lock_gen.load(Ordering::SeqCst) == generation {
            drop(held.take());
        }
    }

    /// The app is in the front again: the data folder's lock is taken back (an extension at work is waited for, up to
    /// [`RESUME_WAIT`]), then a parked node opens again with the device slot. Spooled blobs are processed as the
    /// session opens. `Err` when the lock could not be had; a node that could not open is left locked and says so to
    /// the app's next request.
    pub fn resume(&self) -> Result<(), String> {
        // After a forced release the session's database is closed under it: the node is locked (this waits for the
        // park still on its way), and the owner unlocks it again
        if self.forced.swap(false, Ordering::SeqCst) {
            let node = self.node.clone();
            let _ = self.rt.block_on(async move { node.lock().await });
        }
        {
            let mut held = self.lock.lock().unwrap_or_else(PoisonError::into_inner);
            if held.is_none() {
                *held = Some(take_lock(&self.data_dir, RESUME_WAIT)?);
                self.lock_gen.fetch_add(1, Ordering::SeqCst);
            }
        }
        let node = self.node.clone();
        if let Err(e) = self.rt.block_on(async move { node.resume().await }) {
            tracing::warn!("resume: {}", e.code);
        }
        Ok(())
    }

    /// Opens a control connection and returns its ID (always positive). The core's bytes go to the sink.
    pub fn open(&self) -> i64 {
        let id = self.next.fetch_add(1, Ordering::Relaxed);
        let (app, core) = tokio::io::duplex(PIPE_BYTES);
        let (mut rd, mut wr) = tokio::io::split(app);
        let (tx, mut rx) = mpsc::unbounded_channel::<Vec<u8>>();
        self.conns
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .insert(id, tx);
        let node = self.node.clone();
        self.rt.spawn(async move {
            if let Err(e) = antenna_core::control::serve_in_process(core, node).await {
                tracing::debug!("in-process control connection {id}: {e}");
            }
        });
        // The app's writes, in order; the end of the channel (close) is the end of the client's stream.
        self.rt.spawn(async move {
            while let Some(b) = rx.recv().await {
                if wr.write_all(&b).await.is_err() {
                    break;
                }
            }
            let _ = wr.shutdown().await;
        });
        let sink = self.sink.clone();
        self.rt.spawn(async move {
            let mut buf = vec![0u8; PIPE_BYTES];
            loop {
                match rd.read(&mut buf).await {
                    Ok(0) | Err(_) => break,
                    Ok(n) => sink(id, Some(buf[..n].to_vec())),
                }
            }
            sink(id, None);
        });
        id
    }

    /// The SFrame key of one group-call participant's KID in the group's current epoch (D-202, D-210), for the app's
    /// frame cryptor in this same process (D-203). It never goes over a control connection. `Err` with the core's
    /// error code: `bad_request` when the group has moved on from `epoch`, `not_found`, `read_only`, `locked`.
    pub fn group_call_key(
        &self,
        group: &str,
        epoch: u64,
        index: u32,
        ctx: u64,
    ) -> Result<zeroize::Zeroizing<Vec<u8>>, &'static str> {
        let node = self.node.clone();
        let group = group.to_owned();
        self.rt
            .block_on(async move { node.group_call_frame_key(&group, epoch, index, ctx).await })
            .map_err(|e| e.code)
    }

    /// Writes bytes to a connection; `false` if it is closed or unknown.
    pub fn write(&self, id: i64, bytes: Vec<u8>) -> bool {
        let conns = self.conns.lock().unwrap_or_else(PoisonError::into_inner);
        conns.get(&id).is_some_and(|tx| tx.send(bytes).is_ok())
    }

    /// Closes the app's side of a connection: the core sees the end of the stream (during pairing, a refusal).
    pub fn close(&self, id: i64) {
        self.conns
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .remove(&id);
    }

    /// Closes the app's side of every connection (a stop that waits for a request at work).
    pub fn close_all(&self) {
        self.conns
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clear();
    }

    /// Stops the core: the node locked (endpoints closed, keys wiped from memory, the device slot removed), then the
    /// runtime, as `antennad` does on SIGTERM.
    pub fn stop(self) {
        self.conns
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clear();
        let node = self.node.clone();
        let _ = self.rt.block_on(async move { node.lock().await });
        self.rt.shutdown_timeout(Duration::from_secs(5));
        tracing::info!("antenna core stopped");
    }
}

/// Parks the node with the flush capped at `limit`, or locks it when it cannot be parked (no device slot).
async fn park_node(node: Arc<Node>, limit: Duration) -> Parked {
    match node.park_within(limit).await {
        Ok(true) => Parked::Parked,
        Ok(false) if node.session_opt().await.is_some() => {
            let _ = node.lock().await;
            Parked::Locked
        }
        Ok(false) => Parked::Nothing,
        Err(e) => {
            tracing::warn!("park: {}", e.code);
            let _ = node.lock().await;
            Parked::Locked
        }
    }
}

/// The data folder's lock, waiting up to `wait` while another process (the extension) holds it.
fn take_lock(dir: &std::path::Path, wait: Duration) -> Result<File, String> {
    let start = std::time::Instant::now();
    loop {
        match antenna_core::data_lock::lock(dir) {
            Ok(f) => return Ok(f),
            Err(antenna_core::data_lock::Refusal::Locked(_)) if start.elapsed() < wait => {
                std::thread::sleep(Duration::from_millis(100));
            }
            Err(e) => return Err(e.to_string()),
        }
    }
}

/// The data folder made `0700` (also when it existed wider), then locked for the core's life.
/// The file where a panic of the core leaves its location for the app's next error report to Support (D-183).
pub const PANIC_FILE: &str = "diag-panic.json";

/// A panic of the core leaves its location only (`antenna-core/src/node.rs:120`: the last three path parts, so no
/// home folder of the machine that built it), never its message, which may carry data; the app sends it to Support on
/// its next start and removes the file. At most 20 are kept. The default hook still runs after.
fn panic_note(dir: &std::path::Path) {
    static SET: std::sync::Once = std::sync::Once::new();
    let file = dir.join(PANIC_FILE);
    SET.call_once(move || {
        let previous = std::panic::take_hook();
        std::panic::set_hook(Box::new(move |info| {
            let at = info
                .location()
                .map(|l| {
                    let parts: Vec<&str> = l.file().split(['/', '\\']).collect();
                    format!(
                        "{}:{}",
                        parts[parts.len().saturating_sub(3)..].join("/"),
                        l.line()
                    )
                })
                .unwrap_or_else(|| "unknown".into());
            let mut all: Vec<serde_json::Value> = std::fs::read(&file)
                .ok()
                .and_then(|b| serde_json::from_slice(&b).ok())
                .unwrap_or_default();
            all.push(serde_json::json!({"code": "rust_panic", "frames": [at]}));
            let keep = all.len().saturating_sub(20);
            if let Ok(b) = serde_json::to_vec(&all[keep..]) {
                let _ = std::fs::write(&file, b);
            }
            previous(info);
        }));
    });
}

fn prepare_data_dir(dir: &std::path::Path, wait: Duration) -> Result<File, String> {
    std::fs::create_dir_all(dir).map_err(|e| format!("data dir: {e}"))?;
    // The phones this crate ships to are Unix; elsewhere (a Windows type check) the folder keeps the OS's ACL
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))
            .map_err(|e| format!("data dir permissions: {e}"))?;
    }
    take_lock(dir, wait)
}

#[cfg(test)]
mod call_session_tests;
#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::mpsc as std_mpsc;

    pub(crate) type Heard = std_mpsc::Receiver<(i64, Option<Vec<u8>>)>;

    fn start(dir: &std::path::Path) -> (Core, Heard) {
        let (tx, rx) = std_mpsc::channel();
        let tx = Mutex::new(tx);
        let sink: Sink = Arc::new(move |id, b| {
            let _ = tx.lock().unwrap().send((id, b));
        });
        let core = Core::start(
            Config {
                data_dir: dir.join("data"),
                links_dir: dir.join("links"),
                relay: "disabled".into(),
                bind_ip: Some([127, 0, 0, 1].into()),
                device_key: None,
                pin_secret: PinSecret::default(),
                unlock_key: Default::default(),
                test_mailbox_http: false,
            },
            sink,
        )
        .unwrap();
        (core, rx)
    }

    /// What this process holds open inside `dir` (iOS ends an app suspended while it holds a file lock there).
    #[cfg(target_os = "linux")]
    fn open_in(dir: &std::path::Path) -> Vec<String> {
        std::fs::read_dir("/proc/self/fd")
            .unwrap()
            .flatten()
            .filter_map(|e| std::fs::read_link(e.path()).ok())
            .map(|p| p.display().to_string())
            .filter(|p| p.starts_with(&dir.display().to_string()))
            .collect()
    }

    /// Reads whole lines from a connection's bytes until `n` lines are in.
    pub(crate) fn lines(rx: &Heard, id: i64, n: usize) -> Vec<serde_json::Value> {
        lines_within(rx, id, n, Duration::from_secs(10))
    }

    /// [`lines`], each piece waited for at most `wait`.
    pub(crate) fn lines_within(
        rx: &Heard,
        id: i64,
        n: usize,
        wait: Duration,
    ) -> Vec<serde_json::Value> {
        let mut got = Vec::new();
        let mut buf = Vec::new();
        while got.len() < n {
            let (from, b) = rx.recv_timeout(wait).unwrap();
            // Another connection's lines or end may come in between: the held session hears the owner's lock while
            // the lock's own answer is awaited. Tests that check a connection stays quiet read it themselves.
            if from != id {
                continue;
            }
            let b = b.expect("the connection ended early");
            buf.extend_from_slice(&b);
            while let Some(i) = buf.iter().position(|c| *c == b'\n') {
                got.push(serde_json::from_slice(&buf[..i]).unwrap());
                buf.drain(..=i);
            }
        }
        got
    }

    #[test]
    fn an_in_process_connection_says_hello_and_answers_status() {
        let dir = tempfile::tempdir().unwrap();
        let (core, rx) = start(dir.path());
        let id = core.open();
        assert!(id > 0);
        let hello = format!(
            "{{\"hello\":{{\"proto\":\"{}\",\"role\":\"owner\"}}}}\n",
            antenna_proto::control::CONTROL_PROTO
        );
        assert!(core.write(id, hello.into_bytes()));
        let ok = &lines(&rx, id, 1)[0];
        assert!(ok.get("hello_ok").is_some(), "{ok}");
        assert!(core.write(id, b"{\"req\":{\"cmd\":\"status\"}}\n".to_vec()));
        let st = &lines(&rx, id, 1)[0];
        let ok = st.get("ok").unwrap_or_else(|| panic!("{st}"));
        assert_eq!(ok["state"], "uninitialized", "{ok}");
        assert!(
            ok["daemon"]
                .as_str()
                .unwrap()
                .contains(env!("CARGO_PKG_VERSION")),
            "{ok}"
        );
        core.close(id);
        // The core sees the end of the stream and ends the connection: the sink hears `None`.
        let (from, end) = rx.recv_timeout(Duration::from_secs(10)).unwrap();
        assert_eq!((from, end), (id, None));
        assert!(!core.write(id, b"x".to_vec()));
        core.stop();
    }

    #[test]
    fn the_owner_role_needs_a_session_in_process_too() {
        // In-process reach stands for the socket's `0600`, not for the owner's session: once a node exists, an owner
        // command on a connection without the session is refused as on a socket (D-152).
        let dir = tempfile::tempdir().unwrap();
        let (core, rx) = start(dir.path());
        let hello = format!(
            "{{\"hello\":{{\"proto\":\"{}\",\"role\":\"owner\"}}}}\n",
            antenna_proto::control::CONTROL_PROTO
        );
        let first = core.open();
        core.write(first, hello.clone().into_bytes());
        lines(&rx, first, 1);
        core.write(
            first,
            b"{\"req\":{\"cmd\":\"init\",\"password\":\"correct horse battery staple\"}}\n"
                .to_vec(),
        );
        let r = &lines(&rx, first, 1)[0];
        assert!(r.get("ok").is_some(), "{r}");
        let _ = rx.recv_timeout(Duration::from_secs(10)); // the first connection's end
        let second = core.open();
        core.write(second, hello.into_bytes());
        lines(&rx, second, 1);
        core.write(second, b"{\"req\":{\"cmd\":\"contacts\"}}\n".to_vec());
        let r = &lines(&rx, second, 1)[0];
        assert!(r.get("err").is_some(), "{r}");
        core.stop();
    }

    pub(crate) fn hello(core: &Core, rx: &Heard, session: Option<&str>) -> i64 {
        let id = core.open();
        let s = session
            .map(|t| format!(",\"session\":\"{t}\""))
            .unwrap_or_default();
        let hello = format!(
            "{{\"hello\":{{\"proto\":\"{}\",\"role\":\"owner\"{s}}}}}\n",
            antenna_proto::control::CONTROL_PROTO
        );
        core.write(id, hello.into_bytes());
        let ok = lines(rx, id, 1).remove(0);
        assert!(ok.get("hello_ok").is_some(), "{ok}");
        id
    }

    pub(crate) fn req(
        core: &Core,
        rx: &Heard,
        id: i64,
        req: serde_json::Value,
    ) -> serde_json::Value {
        core.write(
            id,
            format!("{}\n", serde_json::json!({ "req": req })).into_bytes(),
        );
        lines(rx, id, 1).remove(0)
    }

    /// The phone app in the background (D-164): the node parks and gives the data folder up, the extension can open
    /// the node with the device slot meanwhile, the app's held owner session survives, and an explicit lock removes the
    /// slot. Negative control (seen failing once): `park` without closing the database connection kept the WAL's lock
    /// file open (the descriptor check below).
    #[test]
    fn a_parked_node_gives_the_folder_up_and_comes_back_under_the_same_session() {
        let dir = tempfile::tempdir().unwrap();
        let (tx, rx) = std_mpsc::channel();
        let tx = Mutex::new(tx);
        let sink: Sink = Arc::new(move |id, b| {
            let _ = tx.lock().unwrap().send((id, b));
        });
        let key = DeviceKey::new(zeroize::Zeroizing::new([9u8; 32]));
        let data = dir.path().join("data");
        let core = Core::start(
            Config {
                data_dir: data.clone(),
                links_dir: dir.path().join("links"),
                relay: "disabled".into(),
                bind_ip: Some([127, 0, 0, 1].into()),
                device_key: Some(key.clone()),
                pin_secret: PinSecret::default(),
                unlock_key: Default::default(),
                test_mailbox_http: false,
            },
            sink,
        )
        .unwrap();
        let first = hello(&core, &rx, None);
        let pw = "correct horse battery staple";
        let r = req(
            &core,
            &rx,
            first,
            serde_json::json!({"cmd": "init", "password": pw}),
        );
        assert!(r.get("ok").is_some(), "{r}");
        let _ = rx.recv_timeout(Duration::from_secs(10));
        // The window's held session
        let hold = hello(&core, &rx, None);
        core.write(
            hold,
            format!(
                "{}\n",
                serde_json::json!({"req": {"cmd": "login", "password": pw, "hold": true}})
            )
            .into_bytes(),
        );
        let mut token = None;
        for _ in 0..3 {
            let v = lines(&rx, hold, 1).remove(0);
            assert!(v.get("err").is_none(), "held login: {v}");
            if v["event"]["kind"] == "session" {
                token = v["event"]["token"].as_str().map(str::to_string);
                break;
            }
        }
        let token = token.expect("session token");
        assert!(
            data.join(antenna_core::keystore::slots::DEVICE_FILE)
                .exists(),
            "the unlock wrote the device slot"
        );

        let extension = antenna_core::extension::Config {
            data_dir: data.clone(),
            device_key: key.clone(),
            unlock_key: None,
            preview: Default::default(),
            deadline: Duration::from_secs(10),
            lock_wait: Duration::ZERO,
            http_loopback: false,
            crash_after_first_step: false,
        };
        // In the front, the app holds the folder: the extension touches nothing
        assert!(matches!(
            antenna_core::extension::run(&extension),
            antenna_core::extension::Outcome::Busy
        ));

        assert_eq!(core.park(), Parked::Parked);
        // Nothing of the database is open any more (iOS would end a suspended app holding a lock on it)
        #[cfg(target_os = "linux")]
        {
            let open: Vec<String> = std::fs::read_dir("/proc/self/fd")
                .unwrap()
                .flatten()
                .filter_map(|e| std::fs::read_link(e.path()).ok())
                .map(|p| p.display().to_string())
                .filter(|p| p.starts_with(&data.display().to_string()))
                .collect();
            assert!(open.is_empty(), "still open while parked: {open:?}");
        }
        assert!(matches!(
            antenna_core::extension::run(&extension),
            antenna_core::extension::Outcome::Done(_)
        ));
        // A request while parked is refused as locked, quietly; the held session does not end
        let st = hello(&core, &rx, Some(&token));
        let r = req(&core, &rx, st, serde_json::json!({"cmd": "contacts"}));
        assert_eq!(r["err"]["code"], "locked", "{r}");
        while let Ok((from, b)) = rx.recv_timeout(Duration::from_millis(300)) {
            assert_ne!(from, hold, "the held session said something: {b:?}");
        }

        // The extension holds the folder while the app comes back: the resume waits for it
        let held = antenna_core::data_lock::lock(&data).unwrap();
        let release = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(500));
            drop(held);
        });
        let t = std::time::Instant::now();
        core.resume().unwrap();
        assert!(
            t.elapsed() >= Duration::from_millis(400),
            "{:?}",
            t.elapsed()
        );
        release.join().unwrap();
        let again = hello(&core, &rx, Some(&token));
        let r = req(&core, &rx, again, serde_json::json!({"cmd": "contacts"}));
        assert!(
            r.get("ok").is_some(),
            "the same owner session works again: {r}"
        );

        // T-32: that resume was a call's VoIP push opening the parked node in the background, and iOS suspends the app
        // before a call holds it: the guard's expiry releases what the resume took (its new lock included), nothing of
        // the folder stays open, the extension's path takes the folder, and the next resume opens the node by itself
        assert_eq!(core.release_now(), Parked::Parked);
        #[cfg(target_os = "linux")]
        {
            let open = open_in(&data);
            assert!(open.is_empty(), "still open after the release: {open:?}");
        }
        drop(antenna_core::data_lock::lock(&data).expect("the extension's path takes the folder"));
        core.resume().unwrap();
        let back = hello(&core, &rx, Some(&token));
        let r = req(&core, &rx, back, serde_json::json!({"cmd": "contacts"}));
        assert!(
            r.get("ok").is_some(),
            "open again with the device slot: {r}"
        );

        // The owner locks: the slot goes, and the extension cannot open the node
        let last = hello(&core, &rx, Some(&token));
        let r = req(&core, &rx, last, serde_json::json!({"cmd": "lock"}));
        assert!(r.get("ok").is_some(), "{r}");
        assert!(
            !data
                .join(antenna_core::keystore::slots::DEVICE_FILE)
                .exists()
        );
        assert_eq!(core.park(), Parked::Nothing);
        assert!(matches!(
            antenna_core::extension::run(&extension),
            antenna_core::extension::Outcome::Locked
        ));
        core.resume().unwrap();
        core.stop();
    }

    /// The app opened from a notification while the extension still works in the folder: the start waits for it.
    #[test]
    fn the_app_starting_waits_for_an_extension_at_work() {
        let dir = tempfile::tempdir().unwrap();
        let data = dir.path().join("data");
        std::fs::create_dir_all(&data).unwrap();
        let held = antenna_core::data_lock::lock(&data).unwrap();
        let release = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(500));
            drop(held);
        });
        let t = std::time::Instant::now();
        let core = Core::start(
            Config {
                data_dir: data,
                links_dir: dir.path().join("links"),
                relay: "disabled".into(),
                bind_ip: Some([127, 0, 0, 1].into()),
                device_key: Some(DeviceKey::new(zeroize::Zeroizing::new([3u8; 32]))),
                pin_secret: PinSecret::default(),
                unlock_key: Default::default(),
                test_mailbox_http: false,
            },
            Arc::new(|_, _| {}),
        )
        .unwrap();
        assert!(
            t.elapsed() >= Duration::from_millis(400),
            "{:?}",
            t.elapsed()
        );
        release.join().unwrap();
        core.stop();
    }

    /// Without a device key a node cannot come back by itself: it is locked, never parked.
    #[test]
    fn without_a_device_key_the_node_is_locked_not_parked() {
        let dir = tempfile::tempdir().unwrap();
        let (core, rx) = start(dir.path());
        let id = hello(&core, &rx, None);
        let r = req(
            &core,
            &rx,
            id,
            serde_json::json!({"cmd": "init", "password": "correct horse battery staple"}),
        );
        assert!(r.get("ok").is_some(), "{r}");
        let _ = rx.recv_timeout(Duration::from_secs(10)); // the first connection's end
        assert_eq!(core.park(), Parked::Locked);
        core.resume().unwrap();
        let id = hello(&core, &rx, None);
        let r = req(&core, &rx, id, serde_json::json!({"cmd": "status"}));
        assert_eq!(r["ok"]["state"], "locked", "{r}");
        core.stop();
    }

    /// T-14: a background task's expiry releases the core at once: nothing of the data folder stays open (iOS ends an
    /// app suspended while it holds a file lock there, `0xdead10cc`), the extension's path can take the folder's lock,
    /// and the app's return takes it back. Without a device key the node is locked on the way.
    #[test]
    fn a_release_at_expiry_leaves_nothing_of_the_data_folder_open() {
        let dir = tempfile::tempdir().unwrap();
        let data = dir.path().join("data");
        let (core, rx) = start(dir.path());
        let id = hello(&core, &rx, None);
        let r = req(
            &core,
            &rx,
            id,
            serde_json::json!({"cmd": "init", "password": "correct horse battery staple"}),
        );
        assert!(r.get("ok").is_some(), "{r}");
        let _ = rx.recv_timeout(Duration::from_secs(10));
        let t = std::time::Instant::now();
        assert_eq!(core.release_now(), Parked::Locked);
        assert!(t.elapsed() < RELEASE_WAIT + CLOSE_WAIT, "{:?}", t.elapsed());
        #[cfg(target_os = "linux")]
        {
            let open: Vec<String> = std::fs::read_dir("/proc/self/fd")
                .unwrap()
                .flatten()
                .filter_map(|e| std::fs::read_link(e.path()).ok())
                .map(|p| p.display().to_string())
                .filter(|p| p.starts_with(&data.display().to_string()))
                .collect();
            assert!(open.is_empty(), "still open after the release: {open:?}");
        }
        drop(antenna_core::data_lock::lock(&data).expect("the extension's path takes the folder"));
        // Again: nothing more to give up
        assert_eq!(core.release_now(), Parked::Nothing);
        core.resume().unwrap();
        let id = hello(&core, &rx, None);
        let r = req(&core, &rx, id, serde_json::json!({"cmd": "status"}));
        assert_eq!(r["ok"]["state"], "locked", "{r}");
        core.stop();
    }

    #[test]
    fn one_data_folder_has_one_core() {
        let dir = tempfile::tempdir().unwrap();
        let (core, _rx) = start(dir.path());
        let sink: Sink = Arc::new(|_, _| {});
        let second = Core::start(
            Config {
                data_dir: dir.path().join("data"),
                links_dir: dir.path().join("links"),
                relay: "disabled".into(),
                bind_ip: Some([127, 0, 0, 1].into()),
                device_key: None,
                pin_secret: PinSecret::default(),
                unlock_key: Default::default(),
                test_mailbox_http: false,
            },
            sink,
        );
        assert!(second.is_err());
        core.stop();
    }

    mod pin;
}
