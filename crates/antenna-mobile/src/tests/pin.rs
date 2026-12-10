// SPDX-License-Identifier: AGPL-3.0-only
//! A phone opened with a PIN (D-170), end to end over the in-process control protocol: a node made with a PIN, the PIN
//! in place of the password, the wrong-PIN count across a restart, another phone's secret, and the commands that must
//! not take the PIN away. The slot's own rules (the KEK, the waits, the count before the try) are unit-tested in
//! `antenna_core::keystore::pin`.

use serde_json::{Value, json};

use super::*;

const SECRET: [u8; 32] = [7; 32];
const PIN: &str = "482913";

fn start_with(dir: &std::path::Path, secret: Option<[u8; 32]>) -> (Core, Heard) {
    let (tx, rx) = std_mpsc::channel();
    let tx = Mutex::new(tx);
    let sink: Sink = Arc::new(move |id, b| {
        let _ = tx.lock().unwrap().send((id, b));
    });
    let pin_secret = PinSecret::default();
    if let Some(s) = secret {
        pin_secret.set(zeroize::Zeroizing::new(s));
    }
    let core = Core::start(
        Config {
            data_dir: dir.join("data"),
            links_dir: dir.join("links"),
            relay: "disabled".into(),
            bind_ip: Some([127, 0, 0, 1].into()),
            device_key: None,
            pin_secret,
            unlock_key: Default::default(),
            test_mailbox_http: false,
        },
        sink,
    )
    .unwrap();
    (core, rx)
}

/// One request on a connection of its own (no session).
fn call(core: &Core, rx: &Heard, r: Value) -> Value {
    let id = hello(core, rx, None);
    let v = req(core, rx, id, r);
    core.close(id);
    v
}

fn err_code(v: &Value) -> &str {
    v["err"]["code"]
        .as_str()
        .unwrap_or_else(|| panic!("an error expected: {v}"))
}

fn ok(v: &Value) -> &Value {
    v.get("ok").unwrap_or_else(|| panic!("ok expected: {v}"))
}

fn unlock(core: &Core, rx: &Heard, secret: &str) -> Value {
    call(core, rx, json!({"cmd": "unlock", "password": secret}))
}

fn lock(core: &Core, rx: &Heard) {
    ok(&call(core, rx, json!({"cmd": "lock"})));
}

fn made_with_pin(dir: &std::path::Path) -> (Core, Heard) {
    let (core, rx) = start_with(dir, Some(SECRET));
    let st = call(&core, &rx, json!({"cmd": "pin_status"}));
    assert_eq!(
        ok(&st),
        &json!({"type": "pin_status", "available": true, "pin": false, "password": false, "failures": 0})
    );
    ok(&call(
        &core,
        &rx,
        json!({"cmd": "init", "password": "", "pin": PIN}),
    ));
    (core, rx)
}

/// Negative control (seen failing once, 2026-11-30): without the "only way in" check, `pin_remove` with the PIN and no
/// password slot answered `done`.
#[test]
fn a_node_made_with_a_pin_opens_with_it_and_the_pin_stands_in_for_the_password() {
    let dir = tempfile::tempdir().unwrap();
    let (core, rx) = made_with_pin(dir.path());
    let st = call(&core, &rx, json!({"cmd": "pin_status"}));
    assert_eq!(
        (ok(&st)["pin"].clone(), ok(&st)["password"].clone()),
        (json!(true), json!(false))
    );
    // The window's held session opens with the PIN
    let hold = hello(&core, &rx, None);
    core.write(
        hold,
        format!(
            "{}\n",
            json!({"req": {"cmd": "login", "password": PIN, "hold": true}})
        )
        .into_bytes(),
    );
    let v = lines(&rx, hold, 1).remove(0);
    assert_eq!(v["event"]["kind"], "session", "{v}");
    // While the PIN is the only way in, it cannot be removed
    let r = call(&core, &rx, json!({"cmd": "pin_remove", "password": PIN}));
    assert_eq!(err_code(&r), "bad_request", "{r}");
    // A password command takes the PIN; a wrong one is a wrong PIN, not a wrong password
    let r = call(
        &core,
        &rx,
        json!({"cmd": "pin_set", "password": "000000", "pin": "1357"}),
    );
    assert_eq!(err_code(&r), "wrong_pin", "{r}");
    ok(&call(
        &core,
        &rx,
        json!({"cmd": "pin_set", "password": PIN, "pin": "1357"}),
    ));
    ok(&call(
        &core,
        &rx,
        json!({"cmd": "password_set", "password": "1357", "new_password": "a long password here"}),
    ));
    let st = call(&core, &rx, json!({"cmd": "pin_status"}));
    assert_eq!(ok(&st)["password"], true, "{st}");
    // Locked: the new PIN opens, the old one does not, the added password opens too
    lock(&core, &rx);
    assert_eq!(err_code(&unlock(&core, &rx, PIN)), "wrong_pin");
    ok(&unlock(&core, &rx, "1357"));
    lock(&core, &rx);
    ok(&unlock(&core, &rx, "a long password here"));
    // With a password to fall back on, the PIN can go; four digits are then just a wrong password
    ok(&call(
        &core,
        &rx,
        json!({"cmd": "pin_remove", "password": "1357"}),
    ));
    let st = call(&core, &rx, json!({"cmd": "pin_status"}));
    assert_eq!(ok(&st)["pin"], false, "{st}");
    lock(&core, &rx);
    assert_eq!(err_code(&unlock(&core, &rx, "1357")), "wrong_password");
    ok(&unlock(&core, &rx, "a long password here"));
    core.stop();
}

/// Negative controls (each seen failing once, 2026-11-30): with the count's write before the try removed, and with the
/// wait check removed, the right PIN opened during the wait.
#[test]
fn wrong_pins_are_counted_across_a_restart_and_the_wait_is_enforced() {
    let dir = tempfile::tempdir().unwrap();
    let (core, rx) = made_with_pin(dir.path());
    lock(&core, &rx);
    for _ in 0..4 {
        let r = unlock(&core, &rx, "000000");
        assert_eq!(err_code(&r), "wrong_pin", "{r}");
        assert!(r["err"].get("retry_after_ms").is_none(), "{r}");
    }
    // The right PIN after four wrong ones opens, and the count starts again
    ok(&unlock(&core, &rx, PIN));
    assert_eq!(
        ok(&call(&core, &rx, json!({"cmd": "pin_status"})))["failures"],
        0
    );
    lock(&core, &rx);
    for _ in 0..4 {
        unlock(&core, &rx, "000000");
    }
    let r = unlock(&core, &rx, "000000");
    // The wait it started, as the slot has it when the answer goes out
    assert_eq!(err_code(&r), "wrong_pin", "{r}");
    assert!(
        r["err"]["retry_after_ms"]
            .as_u64()
            .is_some_and(|w| w > 50_000 && w <= 60_000),
        "{r}"
    );
    let r = unlock(&core, &rx, PIN);
    assert_eq!(err_code(&r), "pin_wait", "{r}");
    assert!(
        r["err"]["retry_after_ms"]
            .as_u64()
            .is_some_and(|w| w > 0 && w <= 60_000),
        "{r}"
    );
    // The app is killed and starts again: the count and the wait are still there
    core.stop();
    let (core, rx) = start_with(dir.path(), Some(SECRET));
    let st = call(&core, &rx, json!({"cmd": "pin_status"}));
    assert_eq!(ok(&st)["failures"], 5, "{st}");
    assert!(ok(&st)["retry_after_ms"].as_u64().is_some(), "{st}");
    assert_eq!(err_code(&unlock(&core, &rx, PIN)), "pin_wait");
    // Nothing was erased: the keystore is there, the state is locked, not uninitialized
    let st = call(&core, &rx, json!({"cmd": "status"}));
    assert_eq!(ok(&st)["state"], "locked", "{st}");
    assert!(dir.path().join("data/keystore.cbor").exists());
    core.stop();
}

#[test]
fn another_phone_or_no_secret_does_not_open_with_the_right_pin() {
    let dir = tempfile::tempdir().unwrap();
    let (core, rx) = made_with_pin(dir.path());
    core.stop();
    // The same files with another phone's secret (a backup restored elsewhere): the right PIN is a wrong PIN
    let (core, rx2) = start_with(dir.path(), Some([8; 32]));
    drop(rx);
    assert_eq!(err_code(&unlock(&core, &rx2, PIN)), "wrong_pin");
    core.stop();
    // No secret at all (a computer, or the keychain not readable yet): no PIN here, and it says so
    let (core, rx3) = start_with(dir.path(), None);
    let st = call(&core, &rx3, json!({"cmd": "pin_status"}));
    assert_eq!(
        (ok(&st)["available"].clone(), ok(&st)["pin"].clone()),
        (json!(false), json!(true))
    );
    assert_eq!(err_code(&unlock(&core, &rx3, PIN)), "pin_unavailable");
    core.stop();
    // Back on this phone it opens, and the two refusals above were counted as one wrong PIN (the other phone's try)
    let (core, rx4) = start_with(dir.path(), Some(SECRET));
    assert_eq!(
        ok(&call(&core, &rx4, json!({"cmd": "pin_status"})))["failures"],
        1
    );
    ok(&unlock(&core, &rx4, PIN));
    core.stop();
}

/// Negative control (seen failing once, 2026-11-30): with `slots::remove` matching the key ID alone, this removed the
/// PIN.
#[test]
fn removing_an_owner_key_named_pin_does_not_take_the_pin_away() {
    let dir = tempfile::tempdir().unwrap();
    let (core, rx) = made_with_pin(dir.path());
    let r = call(
        &core,
        &rx,
        json!({"cmd": "owner_key_remove", "key_id": "pin"}),
    );
    assert_eq!(err_code(&r), "not_found", "{r}");
    let st = call(&core, &rx, json!({"cmd": "pin_status"}));
    assert_eq!(ok(&st)["pin"], true, "{st}");
    lock(&core, &rx);
    ok(&unlock(&core, &rx, PIN));
    core.stop();
}

#[test]
fn a_pin_needs_the_device_secret_and_comes_alone() {
    let dir = tempfile::tempdir().unwrap();
    let (core, rx) = start_with(dir.path(), None);
    let r = call(
        &core,
        &rx,
        json!({"cmd": "init", "password": "", "pin": PIN}),
    );
    assert_eq!(err_code(&r), "pin_unavailable", "{r}");
    let r = call(
        &core,
        &rx,
        json!({"cmd": "init", "password": "correct horse battery staple", "pin": PIN}),
    );
    assert_eq!(err_code(&r), "bad_request", "{r}");
    // Nothing was made by either
    let st = call(&core, &rx, json!({"cmd": "status"}));
    assert_eq!(ok(&st)["state"], "uninitialized", "{st}");
    assert!(!dir.path().join("data/keystore.cbor").exists());
    assert!(!dir.path().join("data/keyslots.cbor").exists());
    core.stop();
}

/// A software P-256 key in place of the phone's Secure Enclave key (the core cannot tell them apart).
struct SeKey(aws_lc_rs::signature::EcdsaKeyPair);

impl SeKey {
    fn new() -> Self {
        use aws_lc_rs::{rand::SystemRandom, signature};
        let alg = &signature::ECDSA_P256_SHA256_FIXED_SIGNING;
        let doc = signature::EcdsaKeyPair::generate_pkcs8(alg, &SystemRandom::new()).unwrap();
        Self(signature::EcdsaKeyPair::from_pkcs8(alg, doc.as_ref()).unwrap())
    }

    fn public_b64(&self) -> String {
        use aws_lc_rs::signature::KeyPair;
        data_encoding::BASE64.encode(self.0.public_key().as_ref())
    }

    fn id(&self) -> String {
        use aws_lc_rs::{digest, signature::KeyPair};
        let h = digest::digest(&digest::SHA256, self.0.public_key().as_ref());
        data_encoding::HEXLOWER.encode(&h.as_ref()[..8])
    }

    /// `"antenna/owner-proof/v1" ‖ 0x00 ‖ nonce ‖ SHA-256(request bytes)`, signed (CONTROL §22.2).
    fn sign(&self, nonce_hex: &str, req: &str) -> String {
        use aws_lc_rs::{digest, rand::SystemRandom};
        let mut m = b"antenna/owner-proof/v1\0".to_vec();
        m.extend_from_slice(
            &data_encoding::HEXLOWER
                .decode(nonce_hex.as_bytes())
                .unwrap(),
        );
        m.extend_from_slice(digest::digest(&digest::SHA256, req.as_bytes()).as_ref());
        data_encoding::BASE64.encode(self.0.sign(&SystemRandom::new(), &m).unwrap().as_ref())
    }
}

/// The phone's first launch as the app runs it: a node made with a PIN, the app's held session opened with the PIN,
/// then "Turn on Face ID" at once: an enroll challenge on one connection and `owner_key_add` with the PIN and the
/// key's proof on the next, both presenting the session. Regression (2026-12-01): on iOS the core reads nothing about
/// processes, the in-process client had no chain, and every challenge was refused with `challenge_invalid`, so Face
/// ID could not be turned on at all. The identity now comes from the in-process pipe on every OS, so this test runs the
/// phone's path wherever it runs.
#[test]
fn face_id_turns_on_right_after_the_pin_on_the_first_try() {
    let dir = tempfile::tempdir().unwrap();
    let (core, rx) = made_with_pin(dir.path());
    // The app's held session, opened with the PIN just typed
    let hold = hello(&core, &rx, None);
    core.write(
        hold,
        format!(
            "{}\n",
            json!({"req": {"cmd": "login", "password": PIN, "hold": true}})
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

    let key = SeKey::new();
    let c = hello(&core, &rx, Some(&token));
    let ch = req(
        &core,
        &rx,
        c,
        json!({"cmd": "owner_challenge", "enroll": true}),
    );
    core.close(c);
    let nonce = ok(&ch)["nonce"]
        .as_str()
        .unwrap_or_else(|| panic!("an enroll challenge: {ch}"))
        .to_string();
    let add = json!({"cmd": "owner_key_add", "public_key": key.public_b64(), "label": "iPhone",
                     "unlock": true, "password": PIN})
    .to_string();
    let proof = json!({"key_id": key.id(), "nonce": nonce, "sig": key.sign(&nonce, &add)});
    let c = hello(&core, &rx, Some(&token));
    core.write(
        c,
        format!("{{\"req\":{add},\"proof\":{proof}}}\n").into_bytes(),
    );
    let r = lines(&rx, c, 1).remove(0);
    core.close(c);
    assert_eq!(ok(&r)["type"], "owner_key_added", "{r}");
    assert_eq!(ok(&r)["key"]["key_id"], key.id(), "{r}");

    // The challenge is still the client's alone: used once, then refused
    let c = hello(&core, &rx, Some(&token));
    core.write(
        c,
        format!("{{\"req\":{add},\"proof\":{proof}}}\n").into_bytes(),
    );
    let again = lines(&rx, c, 1).remove(0);
    assert_eq!(err_code(&again), "challenge_invalid", "{again}");
    core.stop();
}
