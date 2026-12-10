// SPDX-License-Identifier: AGPL-3.0-only
//! A call to a phone whose app was closed (D-217, CONTROL §50): iOS launches the app in the background for the call's
//! VoIP push, with its node locked, and the person answers on the lock screen. The app's own core opens the node from
//! the device slot for a session that does calls and nothing else, and locks it again when the call is over.

use std::sync::mpsc as std_mpsc;

use super::tests::{Heard, hello, lines, req};
use super::*;

const PW: &str = "correct horse battery staple";

fn start_with(dir: &std::path::Path, key: Option<DeviceKey>) -> (Core, Heard) {
    start_unlocking(dir, key, UnlockKey::default())
}

/// [`start_with`], with the unlock key cell the app sets and clears (D-164, amended 2026-12-06).
fn start_unlocking(
    dir: &std::path::Path,
    key: Option<DeviceKey>,
    unlock_key: UnlockKey,
) -> (Core, Heard) {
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
            device_key: key,
            pin_secret: PinSecret::default(),
            unlock_key,
            test_mailbox_http: false,
        },
        sink,
    )
    .unwrap();
    (core, rx)
}

fn key() -> DeviceKey {
    DeviceKey::new(zeroize::Zeroizing::new([7u8; 32]))
}

/// A held session of `cmd` (`login` with the password, or `call_session`): the connection and the token.
fn held(core: &Core, rx: &Heard, cmd: serde_json::Value) -> (i64, String) {
    let id = hello(core, rx, None);
    core.write(
        id,
        format!("{}\n", serde_json::json!({ "req": cmd })).into_bytes(),
    );
    for _ in 0..3 {
        let v = lines(rx, id, 1).remove(0);
        assert!(v.get("err").is_none(), "{cmd}: {v}");
        if v["event"]["kind"] == "session" {
            return (id, v["event"]["token"].as_str().unwrap().to_string());
        }
    }
    panic!("{cmd}: no session event");
}

fn state(core: &Core, rx: &Heard) -> String {
    let id = hello(core, rx, None);
    let r = req(core, rx, id, serde_json::json!({"cmd": "status"}));
    core.close(id);
    r["ok"]["state"]
        .as_str()
        .unwrap_or_else(|| panic!("{r}"))
        .to_string()
}

fn err_code(r: &serde_json::Value) -> String {
    r["err"]["code"].as_str().unwrap_or("").to_string()
}

/// A node made and unlocked once (the device slot written), then the app closed: iOS ends the process (a swipe, or
/// memory) without the core's `stop`, which would lock the node and remove the slot. The next start is cold and locked.
fn closed_app(dir: &std::path::Path) -> (Core, Heard) {
    let (core, rx) = start_with(dir, Some(key()));
    let first = hello(&core, &rx, None);
    let r = req(
        &core,
        &rx,
        first,
        serde_json::json!({"cmd": "init", "password": PW}),
    );
    assert!(r.get("ok").is_some(), "{r}");
    let (hold, _) = held(
        &core,
        &rx,
        serde_json::json!({"cmd": "login", "password": PW, "hold": true}),
    );
    core.close(hold);
    drop(core);
    let (core, rx) = start_with(dir, Some(key()));
    assert_eq!(state(&core, &rx), "locked", "a cold start is locked");
    (core, rx)
}

/// Everything connections `ids` hear within `wait`, by connection (the shared `lines` drops other connections' lines).
fn heard(rx: &Heard, ids: &[i64], wait: Duration) -> HashMap<i64, String> {
    let mut got: HashMap<i64, String> = HashMap::new();
    let until = std::time::Instant::now() + wait;
    while let Some(left) = until.checked_duration_since(std::time::Instant::now()) {
        if let Ok((from, Some(b))) = rx.recv_timeout(left)
            && ids.contains(&from)
        {
            got.entry(from)
                .or_default()
                .push_str(&String::from_utf8_lossy(&b));
        }
    }
    got
}

/// Negative controls (each seen failing once): without the calls-only check in `authorize`, `contacts` answered;
/// without the subscription's filter, the note reached the call's subscription; with `close_after_call` doing nothing,
/// the node stayed open after the call.
#[test]
fn a_closed_app_opens_its_node_for_a_call_and_for_nothing_else() {
    let dir = tempfile::tempdir().unwrap();
    let (core, rx) = closed_app(dir.path());

    let (call, token) = held(&core, &rx, serde_json::json!({"cmd": "call_session"}));
    assert_eq!(
        state(&core, &rx),
        "unlocked",
        "the node opened from the device slot"
    );

    // The token's kind is `call`, never `held`: the app's own gate stays up
    let c = core.open();
    core.write(
        c,
        format!(
            "{}\n",
            serde_json::json!({"hello": {"proto": antenna_proto::control::CONTROL_PROTO, "role": "owner", "session": token}})
        )
        .into_bytes(),
    );
    let ok = lines(&rx, c, 1).remove(0);
    assert_eq!(ok["hello_ok"]["session"], "call", "{ok}");
    let r = req(&core, &rx, c, serde_json::json!({"cmd": "calls"}));
    assert!(r.get("ok").is_some(), "a call's list: {r}");
    for cmd in [
        serde_json::json!({"cmd": "contacts"}),
        serde_json::json!({"cmd": "notes"}),
        serde_json::json!({"cmd": "note_add", "text": "from a call"}),
        serde_json::json!({"cmd": "call_start", "contact": "bob", "media": "audio", "sdp": "v=0"}),
    ] {
        let c = hello(&core, &rx, Some(&token));
        let r = req(&core, &rx, c, cmd.clone());
        assert_eq!(
            err_code(&r),
            "login_required",
            "{cmd} with a call session: {r}"
        );
        core.close(c);
    }

    // The call is over: the node locks again, and the device slot stays for the next call and the extension
    core.close(call);
    let mut st = String::new();
    for _ in 0..50 {
        st = state(&core, &rx);
        if st == "locked" {
            break;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    assert_eq!(st, "locked", "the node opened for the call locks again");
    assert!(
        dir.path()
            .join("data")
            .join(antenna_core::keystore::slots::DEVICE_FILE)
            .exists(),
        "the device slot stays"
    );

    // A second call: its subscription hears calls only, and a note the owner adds meanwhile is not for it
    let (call, token) = held(&core, &rx, serde_json::json!({"cmd": "call_session"}));
    let sub = hello(&core, &rx, Some(&token));
    let r = req(&core, &rx, sub, serde_json::json!({"cmd": "subscribe"}));
    assert_eq!(r["event"]["kind"], "subscribed", "{r}");
    let (owner, full) = held(
        &core,
        &rx,
        serde_json::json!({"cmd": "login", "password": PW, "hold": true}),
    );
    let own_sub = hello(&core, &rx, Some(&full));
    let r = req(&core, &rx, own_sub, serde_json::json!({"cmd": "subscribe"}));
    assert_eq!(r["event"]["kind"], "subscribed", "{r}");
    let n = hello(&core, &rx, Some(&full));
    let r = req(
        &core,
        &rx,
        n,
        serde_json::json!({"cmd": "note_add", "text": "a note"}),
    );
    assert!(r.get("ok").is_some(), "{r}");
    let got = heard(&rx, &[sub, own_sub], Duration::from_secs(3));
    let own = got.get(&own_sub).cloned().unwrap_or_default();
    assert!(
        own.contains("\"kind\":\"note\""),
        "the owner's subscription hears the note: {own}"
    );
    assert_eq!(
        got.get(&sub),
        None,
        "the call's subscription heard something besides calls"
    );
    core.close(owner);
    core.close(own_sub);
    core.close(n);
    core.close(sub);
    core.close(call);
    core.stop();
}

/// The owner unlocks during the call (the PIN or password on the app's gate): the password is checked against the
/// keystore the call opened, a wrong one is refused, and the node stays open when the call ends.
#[test]
fn the_owner_unlocking_during_the_call_keeps_the_node_open_after_it() {
    let dir = tempfile::tempdir().unwrap();
    let (core, rx) = closed_app(dir.path());
    let (call, _) = held(&core, &rx, serde_json::json!({"cmd": "call_session"}));
    let c = hello(&core, &rx, None);
    let r = req(
        &core,
        &rx,
        c,
        serde_json::json!({"cmd": "login", "password": "not the password", "hold": true}),
    );
    assert_eq!(err_code(&r), "wrong_password", "{r}");
    let (owner, _) = held(
        &core,
        &rx,
        serde_json::json!({"cmd": "login", "password": PW, "hold": true}),
    );
    core.close(call);
    std::thread::sleep(Duration::from_millis(500));
    assert_eq!(
        state(&core, &rx),
        "unlocked",
        "the owner's unlock outlives the call"
    );
    core.close(owner);
    core.stop();
}

/// Only a phone's core with a device key opens for a call: a core without one refuses, and its node stays locked.
#[test]
fn a_core_without_a_device_key_has_no_call_session() {
    let dir = tempfile::tempdir().unwrap();
    let (core, rx) = start_with(dir.path(), None);
    let first = hello(&core, &rx, None);
    let r = req(
        &core,
        &rx,
        first,
        serde_json::json!({"cmd": "init", "password": PW}),
    );
    assert!(r.get("ok").is_some(), "{r}");
    core.stop();
    let (core, rx) = start_with(dir.path(), None);
    let c = hello(&core, &rx, None);
    let r = req(&core, &rx, c, serde_json::json!({"cmd": "call_session"}));
    assert_eq!(err_code(&r), "forbidden", "{r}");
    assert_eq!(state(&core, &rx), "locked");
    core.stop();
}

fn status(core: &Core, rx: &Heard) -> serde_json::Value {
    let id = hello(core, rx, None);
    let r = req(core, rx, id, serde_json::json!({"cmd": "status"}));
    core.close(id);
    r["ok"].clone()
}

/// A call answered on a locked iPhone (D-217 with D-164 as amended 2026-12-06): the store was split at the app's
/// unlock, so the call's node opens from the device slot without the history (the unlock key is not at hand), says so
/// in `status`, and takes the owner's PIN against the keystore all the same. When the call ends with the owner logged
/// in and the phone unlocked, the node opens again with the history; without the owner it locks. Negative control
/// (seen failing once): with `open_for_call` taking the receive slot's keys for the root key, the node did not open.
#[test]
fn a_call_on_a_locked_phone_runs_without_the_history_and_opens_with_it_after() {
    let dir = tempfile::tempdir().unwrap();
    let unlock = UnlockKey::default();
    unlock.set(zeroize::Zeroizing::new([0x3c; 32]));
    {
        let (core, rx) = start_unlocking(dir.path(), Some(key()), unlock.clone());
        let first = hello(&core, &rx, None);
        // The password's Argon2id and the split with its rollback journals: a debug build takes a while
        core.write(
            first,
            format!(
                "{}\n",
                serde_json::json!({"req": {"cmd": "init", "password": PW}})
            )
            .into_bytes(),
        );
        let r = super::tests::lines_within(&rx, first, 1, Duration::from_secs(60)).remove(0);
        assert!(r.get("ok").is_some(), "{r}");
        drop(core);
    }
    let data = dir.path().join("data");
    assert!(
        data.join(antenna_core::store::split::HISTORY_FILE).exists(),
        "split at the unlock"
    );
    assert!(
        data.join(antenna_core::keystore::slots::UNLOCK_FILE)
            .exists()
    );

    // The phone locked, the app closed: a cold start without the unlock key
    unlock.clear();
    let (core, rx) = start_unlocking(dir.path(), Some(key()), unlock.clone());
    let (call, _) = held(&core, &rx, serde_json::json!({"cmd": "call_session"}));
    let st = status(&core, &rx);
    assert_eq!(st["state"], "unlocked", "{st}");
    assert_eq!(st["history_after_call"], true, "{st}");
    let c = hello(&core, &rx, None);
    let r = req(
        &core,
        &rx,
        c,
        serde_json::json!({"cmd": "login", "password": "not the password", "hold": true}),
    );
    assert_eq!(err_code(&r), "wrong_password", "{r}");
    let (owner, token) = held(
        &core,
        &rx,
        serde_json::json!({"cmd": "login", "password": PW, "hold": true}),
    );
    // The person unlocked the phone to reach the app: the app hands the unlock key at its return to the front
    unlock.set(zeroize::Zeroizing::new([0x3c; 32]));
    core.close(call);
    let mut st = serde_json::Value::Null;
    for _ in 0..100 {
        st = status(&core, &rx);
        if st["state"] == "unlocked" && st.get("history_after_call").is_none() {
            break;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    assert_eq!(st["state"], "unlocked", "{st}");
    assert!(
        st.get("history_after_call").is_none(),
        "with the history: {st}"
    );
    let n = hello(&core, &rx, Some(&token));
    let r = req(
        &core,
        &rx,
        n,
        serde_json::json!({"cmd": "note_add", "text": "after the call"}),
    );
    assert!(r.get("ok").is_some(), "the history is open: {r}");
    core.close(n);
    core.close(owner);
    // iOS ends the app (no `stop`, which would lock the node and take the slots)
    drop(core);

    // Locked again, no owner during the call: it locks when the call ends, the slots stay
    unlock.clear();
    let (core, rx) = start_unlocking(dir.path(), Some(key()), unlock.clone());
    let (call, _) = held(&core, &rx, serde_json::json!({"cmd": "call_session"}));
    assert_eq!(status(&core, &rx)["history_after_call"], true);
    core.close(call);
    let mut st = String::new();
    for _ in 0..50 {
        st = state(&core, &rx);
        if st == "locked" {
            break;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    assert_eq!(st, "locked");
    assert!(
        data.join(antenna_core::keystore::slots::DEVICE_FILE)
            .exists()
    );
    assert!(
        data.join(antenna_core::keystore::slots::UNLOCK_FILE)
            .exists()
    );

    // The owner's Lock in Settings: both slots go, so neither the extension nor a call opens anything until the PIN
    unlock.set(zeroize::Zeroizing::new([0x3c; 32]));
    let c = hello(&core, &rx, None);
    let r = req(
        &core,
        &rx,
        c,
        serde_json::json!({"cmd": "unlock", "password": PW}),
    );
    assert!(r.get("ok").is_some(), "{r}");
    let (owner, token) = held(
        &core,
        &rx,
        serde_json::json!({"cmd": "login", "password": PW, "hold": true}),
    );
    let l = hello(&core, &rx, Some(&token));
    let r = req(&core, &rx, l, serde_json::json!({"cmd": "lock"}));
    assert!(r.get("ok").is_some(), "{r}");
    core.close(owner);
    assert!(
        !data
            .join(antenna_core::keystore::slots::DEVICE_FILE)
            .exists()
    );
    assert!(
        !data
            .join(antenna_core::keystore::slots::UNLOCK_FILE)
            .exists()
    );
    core.stop();
}
