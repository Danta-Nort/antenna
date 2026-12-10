// SPDX-License-Identifier: AGPL-3.0-only
//! The C ABI of the embedded core (D-152), for the app's Dart code (`dart:ffi`, `NativeCallable.listener` for the
//! callback). One core per process:
//!
//! ```c
//! typedef void (*antenna_on_data)(int64_t conn, uint8_t *bytes, int64_t len); // len 0, bytes NULL: the end
//! int32_t antenna_mobile_start(const char *data_dir, const char *links_dir, const char *relay,
//!                              const char *bind_ip /* NULL: all interfaces */, antenna_on_data cb);
//! int64_t antenna_mobile_open(void);                    // a connection ID > 0, or < 0: no core
//! int32_t antenna_mobile_write(int64_t conn, const uint8_t *bytes, int64_t len); // 0, or < 0: closed or no core
//! void    antenna_mobile_close(int64_t conn);
//! void    antenna_mobile_free(uint8_t *bytes, int64_t len); // every non-NULL `bytes` the callback got, once
//! int32_t antenna_mobile_stop(void); // 0 stopped, 1 a request at work stops it when it ends, or < 0
//! int64_t antenna_mobile_last_error(uint8_t *buf, int64_t cap); // UTF-8 of the last start error, its full length
//! // D-164, the phone's device key and the extension:
//! int32_t antenna_mobile_device_key(const uint8_t *key, int64_t len); // 32 bytes from the keychain, before start
//! // D-170, the PIN's device secret: 32 bytes the app keeps sealed to a Secure Enclave key; any time, start or later
//! int32_t antenna_mobile_pin_secret(const uint8_t *secret, int64_t len);
//! // D-164 as amended 2026-12-06, the unlock key: 32 bytes the keychain gives while the phone is unlocked; at the start
//! // and whenever the app comes to the front; NULL and 0 take it away (the phone locked)
//! int32_t antenna_mobile_unlock_key(const uint8_t *key, int64_t len);
//! int32_t antenna_mobile_park(void);   // the app goes to the background: 1 parked, 2 locked, 0 nothing, < 0 no core
//! int32_t antenna_mobile_park_within(int64_t limit_ms); // the same, the mailbox flush capped (T-14)
//! int32_t antenna_mobile_release(void); // iOS suspends now: 1 parked, 2 locked, 3 forced, 4 busy, 0 nothing (T-14)
//! int32_t antenna_mobile_resume(void); // the app is in the front: 0, or < 0 (no core; -6 the data folder is busy)
//! // D-210, group calls: the SFrame key of one participant's KID (leaf `index`, context `ctx`) in the group's epoch,
//! // for the frame cryptor in this process; never over a control connection
//! int64_t antenna_mobile_group_call_key(const char *group, uint64_t epoch, uint32_t index, uint64_t ctx,
//!                                       uint8_t *out, int64_t cap); // the key's length, or < 0 (-7: stale epoch)
//! int64_t antenna_nse_run(const char *data_dir, const uint8_t *key, int64_t key_len, int32_t preview,
//!                         int64_t deadline_ms, uint8_t **out); // the report's JSON at *out (free it), its length
//! // the unlock key for the next antenna_nse_run, when the keychain gives it (the phone is unlocked)
//! int32_t antenna_nse_unlock_key(const uint8_t *key, int64_t len);
//! ```
//!
//! `antenna_nse_run` is the Notification Service Extension's whole use of the core: it needs no start and no callback,
//! and links nothing else of this ABI. `preview` is 0 name and content, 1 name only, 2 nothing.
//!
//! The callback runs on a core thread; with `NativeCallable.listener` the Dart side only queues the call, so the bytes
//! it gets are this crate's allocation until it hands them back to `antenna_mobile_free`. A callback that calls back
//! into the core synchronously gets `ERR_THREAD` from every call that waits on the core (start, stop, park, release,
//! resume, the group call key), and no panic crosses the ABI: a panic inside a call answers `ERR_PANIC`.
//!
//! Every `unsafe` of the crate is here: the exported symbols (`no_mangle`), the C strings and byte ranges the app
//! passes, and taking back the buffers the callback handed out.

#![allow(
    unsafe_code,
    reason = "the C ABI boundary of the embedded core (D-152); each block says why it holds"
)]

use std::{
    ffi::{CStr, c_char},
    panic::AssertUnwindSafe,
    path::PathBuf,
    sync::{Arc, Mutex, PoisonError, RwLock},
};

use antenna_core::{
    extension::{self, Notice, NoticePicture, Outcome, Preview},
    keystore::{
        pin::PinSecret,
        slots::{DeviceKey, UnlockKey},
    },
};
use zeroize::Zeroizing;

use crate::{Config, Core, Parked, Sink};

/// The callback that receives a connection's bytes: `(conn, bytes, len)`; `(conn, NULL, 0)` once at the end.
pub type OnData = extern "C" fn(conn: i64, bytes: *mut u8, len: i64);

/// Not started, or a string argument is not UTF-8.
pub const ERR_ARGUMENT: i32 = -1;
/// A core already runs in this process.
pub const ERR_RUNNING: i32 = -2;
/// The core did not start (the reason: `antenna_mobile_last_error`).
pub const ERR_START: i32 = -3;
/// No core runs.
pub const ERR_NOT_RUNNING: i32 = -4;
/// The connection is closed or unknown.
pub const ERR_CLOSED: i32 = -5;
/// The data folder's lock could not be had (an extension held it too long, or the folder is gone).
pub const ERR_BUSY: i32 = -6;

/// The group's epoch moved on, or the leaf or the node's state does not give that key now: read the call again.
pub const ERR_KEY: i32 = -7;
/// Called on a core thread (synchronously from the callback), where waiting on the core would panic: call from one of
/// the app's own threads.
pub const ERR_THREAD: i32 = -8;
/// The core failed inside the call (a panic, caught at the boundary; its place is in the panic note).
pub const ERR_PANIC: i32 = -9;

/// [`antenna_mobile_stop`]: a request still at work holds the core, and stops it when it ends.
pub const STOP_DEFERRED: i32 = 1;

/// The one core of the process.
enum Slot {
    Empty,
    Running(Arc<Held>),
    /// Stopped by the app while a request still held it: the last request stops it, then the slot is empty again. A
    /// start meanwhile is refused (the old core still holds the data folder).
    Stopping,
}

/// The running core and its callback's switch. The last reference stops the core, so a stop never waits for a park or
/// a resume at work and never leaves the node running unlocked.
struct Held {
    core: Option<Core>,
    /// Whether the app's callback may still be called: off from the moment `antenna_mobile_stop` returns (the app may
    /// free its callback then), while a deferred stop still lets connections end.
    live: Arc<RwLock<bool>>,
}

impl std::ops::Deref for Held {
    type Target = Core;
    fn deref(&self) -> &Core {
        // Taken only in `drop`
        self.core.as_ref().expect("a held core until its drop")
    }
}

impl Drop for Held {
    fn drop(&mut self) {
        let Some(core) = self.core.take() else { return };
        let finish = move || {
            // `Core::stop` waits on the core's runtime and shuts it down: never on one of its threads
            let _ = std::panic::catch_unwind(AssertUnwindSafe(move || core.stop()));
            let mut slot = CORE.lock().unwrap_or_else(PoisonError::into_inner);
            if matches!(*slot, Slot::Stopping) {
                *slot = Slot::Empty;
            }
        };
        if tokio::runtime::Handle::try_current().is_ok() {
            // The last reference went on a core thread (a write from the callback): stop from a thread of its own
            if let Err(e) = std::thread::Builder::new()
                .name("antenna-stop".into())
                .spawn(finish)
            {
                tracing::warn!("stop: no thread to stop the core on: {e}");
            }
        } else {
            finish();
        }
    }
}

static CORE: Mutex<Slot> = Mutex::new(Slot::Empty);
static LAST_ERROR: Mutex<String> = Mutex::new(String::new());
static DEVICE_KEY: Mutex<Option<DeviceKey>> = Mutex::new(None);
/// The PIN's device secret (D-170): one cell shared with the running core, so the app can give it after the start.
static PIN_SECRET: std::sync::LazyLock<PinSecret> = std::sync::LazyLock::new(PinSecret::default);
/// The unlock key (D-164, amended 2026-12-06): one cell shared with the running core, set and cleared by the app.
static UNLOCK_KEY: std::sync::LazyLock<UnlockKey> = std::sync::LazyLock::new(UnlockKey::default);
/// The unlock key for the extension's next run.
static NSE_UNLOCK_KEY: Mutex<Option<DeviceKey>> = Mutex::new(None);

/// The running core, without holding the global lock while it works (park and resume take seconds). `None` while it
/// stops.
fn core() -> Option<Arc<Held>> {
    match &*CORE.lock().unwrap_or_else(PoisonError::into_inner) {
        Slot::Running(h) => Some(h.clone()),
        Slot::Empty | Slot::Stopping => None,
    }
}

/// The body of an exported call that waits on the core's runtime. On a core thread (the callback calling back in
/// synchronously) the wait would panic, so it answers `ERR_THREAD`; a panic inside answers `ERR_PANIC` instead of
/// unwinding into C, which ends the app.
fn boundary<T: From<i32>>(body: impl FnOnce() -> T) -> T {
    if tokio::runtime::Handle::try_current().is_ok() {
        set_error(
            "called on a core thread (from the callback): call from one of the app's threads"
                .into(),
        );
        return T::from(ERR_THREAD);
    }
    std::panic::catch_unwind(AssertUnwindSafe(body)).unwrap_or_else(|_| {
        set_error("the core failed inside the call".into());
        T::from(ERR_PANIC)
    })
}

/// 32 bytes from a pointer and a length, or `None`.
///
/// # Safety
/// `p` points to `len` readable bytes (or is NULL) for the call.
unsafe fn key32(p: *const u8, len: i64) -> Option<DeviceKey> {
    if p.is_null() || len != 32 {
        return None;
    }
    // SAFETY: not NULL, and the caller guarantees `len` (32) readable bytes for the call; copied at once.
    let s = unsafe { std::slice::from_raw_parts(p, 32) };
    let mut k = Zeroizing::new([0u8; 32]);
    k.copy_from_slice(s);
    Some(DeviceKey::new(k))
}

fn set_error(e: String) {
    *LAST_ERROR.lock().unwrap_or_else(PoisonError::into_inner) = e;
}

/// A C string argument as UTF-8; `None` for NULL or invalid UTF-8.
///
/// # Safety
/// `p` is NULL or points to a NUL-terminated string that stays valid for the call.
unsafe fn arg(p: *const c_char) -> Option<String> {
    if p.is_null() {
        return None;
    }
    // SAFETY: not NULL, and the caller guarantees a NUL-terminated string valid for the call (the function's contract).
    let s = unsafe { CStr::from_ptr(p) };
    s.to_str().ok().map(str::to_owned)
}

/// Starts the core. Returns 0, or a negative `ERR_*`.
///
/// # Safety
/// The strings are NUL-terminated and valid for the call (`bind_ip` may be NULL); `on_data` stays callable until
/// `antenna_mobile_stop` returns.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn antenna_mobile_start(
    data_dir: *const c_char,
    links_dir: *const c_char,
    relay: *const c_char,
    bind_ip: *const c_char,
    on_data: OnData,
) -> i32 {
    // SAFETY: the function's contract covers the four pointers.
    let (Some(data), Some(links), Some(relay)) = (
        unsafe { arg(data_dir) },
        unsafe { arg(links_dir) },
        unsafe { arg(relay) },
    ) else {
        set_error("data folder, link folder and relay must be UTF-8 strings".into());
        return ERR_ARGUMENT;
    };
    // SAFETY: as above; NULL is `None`.
    let bind_ip = match unsafe { arg(bind_ip) }.map(|s| s.parse::<std::net::IpAddr>()) {
        None => None,
        Some(Ok(ip)) => Some(ip),
        Some(Err(e)) => {
            set_error(format!("bind address: {e}"));
            return ERR_ARGUMENT;
        }
    };
    boundary(|| start(data, links, relay, bind_ip, on_data))
}

fn start(
    data: String,
    links: String,
    relay: String,
    bind_ip: Option<std::net::IpAddr>,
    on_data: OnData,
) -> i32 {
    let mut core = CORE.lock().unwrap_or_else(PoisonError::into_inner);
    match &*core {
        Slot::Empty => {}
        Slot::Running(_) => return ERR_RUNNING,
        Slot::Stopping => {
            set_error("the previous core is still stopping: a request at work holds it".into());
            return ERR_BUSY;
        }
    }
    let _ = tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_env("ANTENNAD_LOG")
                .unwrap_or_else(|_| "warn,antenna_core=info,antenna_mobile=info".into()),
        )
        .with_writer(std::io::stderr)
        .try_init();
    let live = Arc::new(RwLock::new(true));
    let switch = live.clone();
    let sink: Sink = Arc::new(move |conn, bytes: Option<Vec<u8>>| {
        // Held for the call, so a stop that turns it off returns only after a call under way
        let on = switch.read().unwrap_or_else(PoisonError::into_inner);
        if !*on {
            return;
        }
        match bytes {
            Some(b) if !b.is_empty() => {
                let len = b.len() as i64;
                // Handed to the app; `antenna_mobile_free` takes it back with the same length.
                let p = Box::into_raw(b.into_boxed_slice()).cast::<u8>();
                on_data(conn, p, len);
            }
            Some(_) => {}
            None => on_data(conn, std::ptr::null_mut(), 0),
        }
    });
    let cfg = Config {
        data_dir: PathBuf::from(data),
        links_dir: PathBuf::from(links),
        relay,
        bind_ip,
        device_key: DEVICE_KEY
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone(),
        pin_secret: PIN_SECRET.clone(),
        unlock_key: UNLOCK_KEY.clone(),
        test_mailbox_http: false,
    };
    match Core::start(cfg, sink) {
        Ok(c) => {
            *core = Slot::Running(Arc::new(Held {
                core: Some(c),
                live,
            }));
            0
        }
        Err(e) => {
            set_error(e);
            ERR_START
        }
    }
}

/// Writes the SFrame key of a group-call participant's KID (D-210) into `out` and returns its length (16 for the
/// default suite), or a negative `ERR_*`: `ERR_ARGUMENT` (a bad string or `cap` too small), `ERR_NOT_RUNNING`,
/// `ERR_KEY` (the reason in `antenna_mobile_last_error`). The caller wipes `out` when the epoch is over.
///
/// # Safety
/// `group` is a NUL-terminated string valid for the call; `out` points to `cap` writable bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn antenna_mobile_group_call_key(
    group: *const c_char,
    epoch: u64,
    index: u32,
    ctx: u64,
    out: *mut u8,
    cap: i64,
) -> i64 {
    // SAFETY: the function's contract.
    let Some(group) = (unsafe { arg(group) }) else {
        return i64::from(ERR_ARGUMENT);
    };
    boundary(|| {
        let Some(c) = core() else {
            return i64::from(ERR_NOT_RUNNING);
        };
        match c.group_call_key(&group, epoch, index, ctx) {
            Ok(key) => {
                let cap = usize::try_from(cap).unwrap_or(0);
                if out.is_null() || cap < key.len() {
                    return i64::from(ERR_ARGUMENT);
                }
                // SAFETY: `out` is not NULL and the caller guarantees `cap` writable bytes, `key.len() <= cap`; `key`
                // is ours, so the ranges cannot overlap.
                unsafe { std::ptr::copy_nonoverlapping(key.as_ptr(), out, key.len()) };
                key.len() as i64
            }
            Err(code) => {
                set_error(code.to_owned());
                i64::from(ERR_KEY)
            }
        }
    })
}

/// Opens a control connection: its ID (> 0), or `ERR_NOT_RUNNING`.
#[unsafe(no_mangle)]
pub extern "C" fn antenna_mobile_open() -> i64 {
    match core() {
        Some(c) => c.open(),
        None => i64::from(ERR_NOT_RUNNING),
    }
}

/// Writes `len` bytes to a connection. Returns 0, or a negative `ERR_*`.
///
/// # Safety
/// `bytes` points to `len` readable bytes (or `len` is 0) for the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn antenna_mobile_write(conn: i64, bytes: *const u8, len: i64) -> i32 {
    let Ok(n) = usize::try_from(len) else {
        return ERR_ARGUMENT;
    };
    let data = if n == 0 {
        Vec::new()
    } else if bytes.is_null() {
        return ERR_ARGUMENT;
    } else {
        // SAFETY: not NULL, and the caller guarantees `len` readable bytes for the call; copied before returning.
        unsafe { std::slice::from_raw_parts(bytes, n) }.to_vec()
    };
    match core() {
        Some(c) if c.write(conn, data) => 0,
        Some(_) => ERR_CLOSED,
        None => ERR_NOT_RUNNING,
    }
}

/// Closes the app's side of a connection (the core sees the end of the stream).
#[unsafe(no_mangle)]
pub extern "C" fn antenna_mobile_close(conn: i64) {
    if let Some(c) = core() {
        c.close(conn);
    }
}

/// Frees bytes the callback handed out.
///
/// # Safety
/// `bytes` and `len` are exactly what one callback received, and each such pair is freed once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn antenna_mobile_free(bytes: *mut u8, len: i64) {
    let Ok(n) = usize::try_from(len) else { return };
    if bytes.is_null() || n == 0 {
        return;
    }
    // SAFETY: the pair came from `Box::into_raw` of a boxed slice of exactly `len` bytes in the sink above, and the
    // caller frees it once.
    drop(unsafe { Box::from_raw(std::ptr::slice_from_raw_parts_mut(bytes, n)) });
}

/// Stops the core (the node locked, keys wiped from memory): 0, or `STOP_DEFERRED` when a request at work (a park, a
/// resume) still holds the core and stops it as it ends, or `ERR_NOT_RUNNING`. Never waits for such a request: its
/// caller may be the main thread. Either way the callback is not called once this returns, and a start before the
/// deferred stop is done answers `ERR_BUSY`.
#[unsafe(no_mangle)]
pub extern "C" fn antenna_mobile_stop() -> i32 {
    boundary(stop)
}

fn stop() -> i32 {
    let held = {
        let mut slot = CORE.lock().unwrap_or_else(PoisonError::into_inner);
        match std::mem::replace(&mut *slot, Slot::Stopping) {
            Slot::Running(h) => h,
            other => {
                *slot = other;
                return ERR_NOT_RUNNING;
            }
        }
    };
    *held.live.write().unwrap_or_else(PoisonError::into_inner) = false;
    // The global lock is free here: the core's drop takes it to empty the slot
    match Arc::try_unwrap(held) {
        Ok(h) => {
            drop(h);
            0
        }
        Err(at_work) => {
            // Connections end now; the last request's reference stops the core
            at_work.close_all();
            drop(at_work);
            STOP_DEFERRED
        }
    }
}

/// The phone's device key (D-164), 32 bytes from its keychain, for the core started next. Returns 0, or
/// `ERR_ARGUMENT`.
///
/// # Safety
/// `key` points to `len` readable bytes for the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn antenna_mobile_device_key(key: *const u8, len: i64) -> i32 {
    // SAFETY: the function's contract.
    match unsafe { key32(key, len) } {
        Some(k) => {
            *DEVICE_KEY.lock().unwrap_or_else(PoisonError::into_inner) = Some(k);
            0
        }
        None => ERR_ARGUMENT,
    }
}

/// The PIN's device secret (D-170), 32 bytes the app keeps in the keychain sealed to a Secure Enclave key. Any time:
/// before the start, or later (the keychain gives it only while the phone is unlocked). Returns 0, or `ERR_ARGUMENT`.
///
/// # Safety
/// `secret` points to `len` readable bytes for the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn antenna_mobile_pin_secret(secret: *const u8, len: i64) -> i32 {
    // SAFETY: the function's contract.
    match unsafe { key32(secret, len) } {
        Some(k) => {
            PIN_SECRET.set(Zeroizing::new(*k.bytes()));
            0
        }
        None => ERR_ARGUMENT,
    }
}

/// The phone's unlock key (D-164, amended 2026-12-06), 32 bytes the keychain gives only while the phone is unlocked:
/// at the start and whenever the app comes to the front. `len` 0 (with any `key`, NULL too) takes it away: the phone
/// locked. Returns 0, or `ERR_ARGUMENT`.
///
/// # Safety
/// With `len` 32, `key` points to 32 readable bytes for the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn antenna_mobile_unlock_key(key: *const u8, len: i64) -> i32 {
    if len == 0 {
        UNLOCK_KEY.clear();
        return 0;
    }
    // SAFETY: the function's contract.
    match unsafe { key32(key, len) } {
        Some(k) => {
            UNLOCK_KEY.set(Zeroizing::new(*k.bytes()));
            0
        }
        None => ERR_ARGUMENT,
    }
}

/// The unlock key for the extension's next run (D-164, amended 2026-12-06), when its keychain gives it: the phone is
/// unlocked, and the run opens the history. Returns 0, or `ERR_ARGUMENT`.
///
/// # Safety
/// `key` points to `len` readable bytes for the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn antenna_nse_unlock_key(key: *const u8, len: i64) -> i32 {
    // SAFETY: the function's contract.
    match unsafe { key32(key, len) } {
        Some(k) => {
            *NSE_UNLOCK_KEY
                .lock()
                .unwrap_or_else(PoisonError::into_inner) = Some(k);
            0
        }
        None => ERR_ARGUMENT,
    }
}

/// The app goes to the background (D-164): 1 parked, 2 locked instead, 0 nothing was unlocked, or `ERR_NOT_RUNNING`.
#[unsafe(no_mangle)]
pub extern "C" fn antenna_mobile_park() -> i32 {
    boundary(|| match core() {
        Some(c) => parked_code(c.park()),
        None => ERR_NOT_RUNNING,
    })
}

/// [`antenna_mobile_park`] with the mailbox flush capped at `limit_ms` (what is left of the app's background task, less
/// the time the park itself needs, T-14). The same answers.
#[unsafe(no_mangle)]
pub extern "C" fn antenna_mobile_park_within(limit_ms: i64) -> i32 {
    let limit = std::time::Duration::from_millis(u64::try_from(limit_ms).unwrap_or(0));
    boundary(|| match core() {
        Some(c) => parked_code(c.park_within(limit)),
        None => ERR_NOT_RUNNING,
    })
}

/// iOS is about to suspend the app (a background task's expiration handler, T-14): the database and the links' file
/// stores closed and the data folder's lock given up within about 2 s (2.5 s when a store is slow to close). 1 parked,
/// 2 locked, 3 closed under an unfinished park (the node is locked when the app comes back), 4 the database stayed busy
/// and the lock stays, 0 nothing was open, or `ERR_NOT_RUNNING`.
#[unsafe(no_mangle)]
pub extern "C" fn antenna_mobile_release() -> i32 {
    boundary(|| match core() {
        Some(c) => parked_code(c.release_now()),
        None => ERR_NOT_RUNNING,
    })
}

fn parked_code(p: Parked) -> i32 {
    match p {
        Parked::Nothing => 0,
        Parked::Parked => 1,
        Parked::Locked => 2,
        Parked::Forced => 3,
        Parked::Held => 4,
    }
}

/// The app is in the front again (D-164): 0, `ERR_BUSY` or `ERR_NOT_RUNNING`.
#[unsafe(no_mangle)]
pub extern "C" fn antenna_mobile_resume() -> i32 {
    boundary(|| match core() {
        Some(c) => match c.resume() {
            Ok(()) => 0,
            Err(e) => {
                set_error(e);
                ERR_BUSY
            }
        },
        None => ERR_NOT_RUNNING,
    })
}

/// The Notification Service Extension's run (D-164, [`antenna_core::extension::run`]): the report as JSON at `*out`
/// (UTF-8, not terminated; free it with `antenna_mobile_free(*out, len)`), and its length; `ERR_ARGUMENT` when an
/// argument is wrong (then `*out` is untouched).
///
/// # Safety
/// `data_dir` is a NUL-terminated string, `key` points to `key_len` readable bytes and `out` to a writable pointer,
/// all for the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn antenna_nse_run(
    data_dir: *const c_char,
    key: *const u8,
    key_len: i64,
    preview: i32,
    deadline_ms: i64,
    out: *mut *mut u8,
) -> i64 {
    // SAFETY: the function's contract covers both pointers.
    let (Some(dir), Some(device_key)) = (unsafe { arg(data_dir) }, unsafe { key32(key, key_len) })
    else {
        return i64::from(ERR_ARGUMENT);
    };
    if out.is_null() {
        return i64::from(ERR_ARGUMENT);
    }
    let cfg = extension::Config {
        data_dir: PathBuf::from(dir),
        device_key,
        // Given for this run only
        unlock_key: NSE_UNLOCK_KEY
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .take(),
        preview: match preview {
            1 => Preview::Name,
            2 => Preview::Nothing,
            _ => Preview::Content,
        },
        deadline: std::time::Duration::from_millis(u64::try_from(deadline_ms).unwrap_or(0)),
        // Half the time at most for the app to park and give the folder up; the rest for the work
        lock_wait: std::time::Duration::from_millis(u64::try_from(deadline_ms / 2).unwrap_or(0))
            .min(LOCK_WAIT_MAX),
        http_loopback: false,
        crash_after_first_step: false,
    };
    boundary(|| {
        let json = report_json(&extension::run(&cfg)).into_bytes();
        let len = json.len() as i64;
        // SAFETY: `out` is not NULL and writable (the function's contract); the buffer is freed by
        // `antenna_mobile_free` with this length.
        unsafe { *out = Box::into_raw(json.into_boxed_slice()).cast::<u8>() };
        len
    })
}

/// The longest the extension waits for the app to give the data folder up (it parks within 15 s of leaving the front).
const LOCK_WAIT_MAX: std::time::Duration = std::time::Duration::from_secs(10);

/// The report the extension's Swift reads: `{outcome, fetched, left, hidden, notices: [{title, kind, text, thread,
/// level, id, video, picture?, drawn?}], pictures: {id: base64}}`. `hidden` counts messages from blocked contacts
/// (D-174): with no notices, the extension shows nothing. `kind` `call` / `missed_call` with `id` (the call, 32 hex)
/// and `video` is a call that rang through the history (D-178); `id` of a `ring` wake is the wake's message ID (64
/// hex). A notice that names its contact may carry their picture as the sender's (iOS communication notifications):
/// `picture`, a photo's id in `pictures` (a JPEG, in standard base64, once per contact), or `drawn`, a drawn picture's
/// id (`set1/fox`) the app has among its assets. An older extension ignores both.
pub fn report_json(o: &Outcome) -> String {
    let empty = std::collections::BTreeMap::new();
    let (outcome, fetched, left, hidden, quiet, notices, pictures) = match o {
        Outcome::Busy => ("busy", 0, 0, 0, 0, &[][..], &empty),
        Outcome::Locked => ("locked", 0, 0, 0, 0, &[][..], &empty),
        Outcome::Done(r) => (
            "done",
            r.fetched,
            r.left,
            r.hidden,
            r.quiet,
            &r.notices[..],
            &r.pictures,
        ),
    };
    let notices: Vec<serde_json::Value> = notices.iter().map(notice_json).collect();
    let pictures: serde_json::Map<String, serde_json::Value> = pictures
        .iter()
        .map(|(id, jpeg)| (id.clone(), data_encoding::BASE64.encode(jpeg).into()))
        .collect();
    serde_json::json!({
        "outcome": outcome,
        "fetched": fetched,
        "left": left,
        "hidden": hidden,
        "quiet": quiet,
        "notices": notices,
        "pictures": pictures,
    })
    .to_string()
}

fn notice_json(n: &Notice) -> serde_json::Value {
    // The fields the app reads, the same as the `notice` event's (CONTROL §50); the picture only here
    let mut v = serde_json::to_value(antenna_core::extension::notice_info(n))
        .unwrap_or_else(|_| serde_json::json!({}));
    match &n.picture {
        Some(NoticePicture::Photo(id)) => v["picture"] = id.as_str().into(),
        Some(NoticePicture::Drawn(d)) => v["drawn"] = d.as_str().into(),
        None => {}
    }
    v
}

/// Copies the last start error (UTF-8, not terminated) into `buf` up to `cap` bytes; returns its full length.
///
/// # Safety
/// `buf` points to `cap` writable bytes (or `cap` is 0).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn antenna_mobile_last_error(buf: *mut u8, cap: i64) -> i64 {
    let e = LAST_ERROR
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .clone();
    let n = usize::try_from(cap).unwrap_or(0).min(e.len());
    if n > 0 && !buf.is_null() {
        // SAFETY: the caller guarantees `cap` writable bytes, and `n <= cap`; the ranges cannot overlap (`e` is ours).
        unsafe { std::ptr::copy_nonoverlapping(e.as_ptr(), buf, n) };
    }
    e.len() as i64
}

#[cfg(test)]
mod tests {
    use super::*;
    use antenna_core::extension::{Glance, NoticeLevel, Report};

    /// The tests that start a core through the C ABI share the one `CORE` of the process: one at a time.
    fn one_core() -> std::sync::MutexGuard<'static, ()> {
        static ONE: Mutex<()> = Mutex::new(());
        ONE.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn start_in(dir: &std::path::Path, on_data: OnData) -> i32 {
        let c = |s: &str| std::ffi::CString::new(s).unwrap();
        let (data, links) = (
            c(&dir.join("data").display().to_string()),
            c(&dir.join("links").display().to_string()),
        );
        let (relay, ip) = (c("disabled"), c("127.0.0.1"));
        // SAFETY: four NUL-terminated strings valid for the call; the callbacks are plain functions.
        unsafe {
            antenna_mobile_start(
                data.as_ptr(),
                links.as_ptr(),
                relay.as_ptr(),
                ip.as_ptr(),
                on_data,
            )
        }
    }

    /// Callbacks heard after the test's stop returned.
    static LATE: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
    /// Set while the test's stop has returned.
    static STOPPED: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

    extern "C" fn count_late(_conn: i64, bytes: *mut u8, len: i64) {
        if STOPPED.load(std::sync::atomic::Ordering::SeqCst) {
            LATE.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        }
        // SAFETY: exactly what this callback received, freed once.
        unsafe { antenna_mobile_free(bytes, len) };
    }

    /// A stop while a request (a park, a resume) still holds the core neither blocks its caller nor leaves the node
    /// running unlocked with the slot empty: it returns at once, the request at work stops the core when it ends, a
    /// start in between is refused instead of racing the old core for the data folder, and the app's callback hears
    /// nothing after the stop returned (the app frees it then).
    #[test]
    fn a_stop_while_a_request_holds_the_core_returns_at_once_and_the_request_stops_it() {
        let _one = one_core();
        let dir = tempfile::tempdir().unwrap();
        assert_eq!(start_in(dir.path(), count_late), 0);
        let conn = antenna_mobile_open();
        assert!(conn > 0);
        // A park at work on another thread holds its own reference
        let at_work = core().expect("a core runs");
        let t = std::time::Instant::now();
        let rc = antenna_mobile_stop();
        STOPPED.store(true, std::sync::atomic::Ordering::SeqCst);
        assert!(
            t.elapsed() < std::time::Duration::from_secs(2),
            "the stop held its caller for {:?} (answered {rc})",
            t.elapsed()
        );
        assert_eq!(rc, STOP_DEFERRED);
        // The old core still holds the data folder: a new one is refused, not raced
        assert!(core().is_none());
        assert_eq!(start_in(dir.path(), count_late), ERR_BUSY);
        // The request ends: its reference was the last, and it stops the core (the node locked, the folder free)
        drop(at_work);
        assert_eq!(start_in(dir.path(), count_late), 0);
        assert_eq!(antenna_mobile_stop(), 0);
        assert_eq!(LATE.load(std::sync::atomic::Ordering::SeqCst), 0);
        STOPPED.store(false, std::sync::atomic::Ordering::SeqCst);
    }

    /// What the app's callback got back from the calls it made on the core's own thread: park, the group call key,
    /// resume, stop; 1 when set.
    static FROM_CALLBACK: Mutex<Option<[i64; 4]>> = Mutex::new(None);

    extern "C" fn call_back_in(_conn: i64, bytes: *mut u8, len: i64) {
        // SAFETY: exactly what this callback received, freed once.
        unsafe { antenna_mobile_free(bytes, len) };
        let mut got = FROM_CALLBACK.lock().unwrap_or_else(PoisonError::into_inner);
        if got.is_none() && len > 0 {
            let group = std::ffi::CString::new("00").unwrap();
            let mut out = [0u8; 64];
            *got = Some([
                i64::from(antenna_mobile_park()),
                // SAFETY: a NUL-terminated string and 64 writable bytes for the call.
                unsafe {
                    antenna_mobile_group_call_key(group.as_ptr(), 0, 0, 0, out.as_mut_ptr(), 64)
                },
                i64::from(antenna_mobile_resume()),
                i64::from(antenna_mobile_stop()),
            ]);
        }
    }

    /// A panic inside a call answers an error code instead of unwinding into C (which ends the app).
    #[test]
    fn a_panic_inside_a_call_answers_an_error_code() {
        assert_eq!(boundary(|| -> i32 { panic!("inside") }), ERR_PANIC);
        assert_eq!(
            boundary(|| -> i64 { panic!("inside") }),
            i64::from(ERR_PANIC)
        );
        assert_eq!(boundary(|| 7i32), 7);
    }

    /// A callback that calls back into the core synchronously runs on a core thread, where waiting on the core's
    /// runtime panics and a panic through `extern "C"` ends the app: each such call answers an error instead, and the
    /// core keeps running.
    #[test]
    fn a_call_from_a_core_thread_is_refused_with_an_error_not_a_panic() {
        let _one = one_core();
        let dir = tempfile::tempdir().unwrap();
        assert_eq!(start_in(dir.path(), call_back_in), 0);
        let conn = antenna_mobile_open();
        let hello = format!(
            "{{\"hello\":{{\"proto\":\"{}\",\"role\":\"owner\"}}}}\n",
            antenna_proto::control::CONTROL_PROTO
        );
        // SAFETY: the bytes are valid for the call.
        assert_eq!(
            unsafe { antenna_mobile_write(conn, hello.as_ptr(), hello.len() as i64) },
            0
        );
        let t = std::time::Instant::now();
        let got = loop {
            let got = *FROM_CALLBACK.lock().unwrap_or_else(PoisonError::into_inner);
            if let Some(g) = got {
                break g;
            }
            assert!(
                t.elapsed() < std::time::Duration::from_secs(10),
                "the callback never ran"
            );
            std::thread::sleep(std::time::Duration::from_millis(20));
        };
        assert_eq!(
            got,
            [i64::from(ERR_THREAD); 4],
            "park, key, resume, stop from a core thread"
        );
        assert!(core().is_some(), "the core still runs");
        assert_eq!(antenna_mobile_stop(), 0);
    }

    fn notice(title: Option<&str>, picture: Option<NoticePicture>) -> Notice {
        Notice {
            title: title.map(Into::into),
            group: None,
            agent: None,
            glance: Some(Glance::Text("hi".into())),
            thread: title.map(|_| "0123456789abcdef".into()),
            level: NoticeLevel::Active,
            id: None,
            picture,
        }
    }

    /// The extension's Swift reads a photo's bytes once from `pictures` and a drawn id from the notice; a notice
    /// without a picture carries neither key, as from an older core.
    #[test]
    fn the_report_carries_a_photo_once_and_a_drawn_id_per_notice() {
        let mut r = Report::default();
        r.pictures.insert("aa11".into(), vec![0xff, 0xd8, 0xff]);
        r.notices = vec![
            notice(Some("Anna"), Some(NoticePicture::Photo("aa11".into()))),
            notice(Some("Anna"), Some(NoticePicture::Photo("aa11".into()))),
            notice(Some("Bob"), Some(NoticePicture::Drawn("set1/fox".into()))),
            notice(None, None),
        ];
        let v: serde_json::Value = serde_json::from_str(&report_json(&Outcome::Done(r))).unwrap();
        assert_eq!(v["pictures"], serde_json::json!({"aa11": "/9j/"}));
        let n = v["notices"].as_array().unwrap();
        assert_eq!(
            (&n[0]["picture"], &n[1]["picture"]),
            (&"aa11".into(), &"aa11".into())
        );
        assert_eq!(n[2]["drawn"], "set1/fox");
        assert!(n[2].get("picture").is_none());
        assert!(n[3].get("picture").is_none() && n[3].get("drawn").is_none());
        assert_eq!(n[0]["title"], "Anna");
        // A run that did not happen has no pictures to show (nor anything quiet)
        let v: serde_json::Value = serde_json::from_str(&report_json(&Outcome::Busy)).unwrap();
        assert_eq!(v["pictures"], serde_json::json!({}));
    }

    /// Every kind reaches the Swift and Android side with what it needs to say who and what: the group, the agent, a
    /// file's name, a voice message's length; `quiet` counts what nobody reads.
    #[test]
    fn every_notice_kind_reaches_the_phone_with_who_and_what() {
        let mut r = Report {
            quiet: 2,
            ..Report::default()
        };
        let with = |g: Glance| Notice {
            glance: Some(g),
            ..notice(Some("Anna"), None)
        };
        r.notices = vec![
            Notice {
                group: Some("Family".into()),
                ..with(Glance::Voice(Some(7400)))
            },
            Notice {
                agent: Some("Helper".into()),
                ..with(Glance::File("plan.pdf".into()))
            },
            with(Glance::MessageRequest),
            with(Glance::Photo),
            Notice {
                group: Some("Family".into()),
                ..with(Glance::VideoNote(Some(12000)))
            },
            with(Glance::VideoNote(None)),
            with(Glance::Video),
        ];
        let v: serde_json::Value = serde_json::from_str(&report_json(&Outcome::Done(r))).unwrap();
        assert_eq!(v["quiet"], 2);
        let n = v["notices"].as_array().unwrap();
        assert_eq!(
            (&n[0]["kind"], &n[0]["group"], &n[0]["duration_ms"]),
            (&"voice".into(), &"Family".into(), &7400.into())
        );
        assert_eq!(
            (&n[1]["kind"], &n[1]["agent"], &n[1]["name"]),
            (&"file".into(), &"Helper".into(), &"plan.pdf".into())
        );
        assert_eq!(n[2]["kind"], "message_request");
        assert!(
            n[3].get("group").is_none()
                && n[3].get("agent").is_none()
                && n[3].get("name").is_none()
        );
        // A video message (D-213): a video to an older reader, a video message with its length to one that knows the
        // mark; a plain video has no mark
        assert_eq!(
            (&n[4]["kind"], &n[4]["video_note"], &n[4]["duration_ms"]),
            (&"video".into(), &true.into(), &12000.into())
        );
        assert_eq!(
            (&n[5]["kind"], &n[5]["video_note"]),
            (&"video".into(), &true.into())
        );
        assert!(n[5].get("duration_ms").is_none());
        assert_eq!(n[6]["kind"], "video");
        assert!(n[6].get("video_note").is_none());
    }
}
