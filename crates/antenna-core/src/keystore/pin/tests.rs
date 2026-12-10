// SPDX-License-Identifier: AGPL-3.0-only
//! The PIN and password slots (D-170). Each rule's negative control is named where it was seen failing.

use std::fs;
#[cfg(unix)]
use std::os::unix::fs::PermissionsExt;

use super::super::{KdfParams, create, read, unlock};
use super::*;

const PW: &[u8] = b"correct horse battery";
const SECRET: [u8; 32] = [9; 32];
const PIN: &str = "482913";
const MIN: u64 = 60_000;
const T0: u64 = 1_800_000_000_000;

fn node() -> (tempfile::TempDir, RootKey, Vec<u8>) {
    let dir = tempfile::tempdir().unwrap();
    let root = create(dir.path(), PW, KdfParams::TEST).unwrap();
    let ks = read(dir.path()).unwrap();
    set(dir.path(), &SECRET, PIN, &root, &ks, KdfParams::TEST, false).unwrap();
    (dir, root, ks)
}

fn wrong(dir: &Path, ks: &[u8], now: u64) -> Error {
    open(dir, &SECRET, "000000", ks, now).unwrap_err()
}

#[test]
fn the_pin_with_the_device_secret_opens_the_same_root_key_and_nothing_is_in_the_clear() {
    let (dir, root, ks) = node();
    let d = dir.path();
    assert_eq!(
        open(d, &SECRET, PIN, &ks, T0).unwrap().bytes(),
        root.bytes()
    );
    assert_eq!(state(d, T0).unwrap(), Some((0, 0)));
    // keystore.cbor is untouched and still opens with its password
    assert_eq!(read(d).unwrap(), ks);
    assert_eq!(unlock(d, PW).unwrap().bytes(), root.bytes());
    let bytes = fs::read(slots::path(d)).unwrap();
    assert!(!bytes.windows(32).any(|w| w == root.bytes()));
    assert!(!bytes.windows(32).any(|w| w == SECRET));
    assert!(!bytes.windows(PIN.len()).any(|w| w == PIN.as_bytes()));
    #[cfg(unix)]
    assert_eq!(
        fs::metadata(slots::path(d)).unwrap().permissions().mode() & 0o777,
        0o600
    );
}

/// Negative control (seen failing once, 2026-11-30): with the device secret left out of the KEK's input, the right PIN
/// with another phone's secret opened the slot.
#[test]
fn a_wrong_pin_or_another_device_secret_does_not_open() {
    let (dir, _root, ks) = node();
    let d = dir.path();
    assert_eq!(wrong(d, &ks, T0).code, code::WRONG_PIN);
    // The right PIN on another phone (another secret): the files alone give nothing to guess
    let e = open(d, &[8; 32], PIN, &ks, T0).unwrap_err();
    assert_eq!(e.code, code::WRONG_PIN);
    assert_eq!(state(d, T0).unwrap(), Some((2, 0)));
    // Not four to six digits: wrong
    assert_eq!(
        open(d, &SECRET, "482", &ks, T0).unwrap_err().code,
        code::WRONG_PIN
    );
    // Another keystore (a new node in the same folder): no
    let mut other = ks.clone();
    let last = other.len() - 1;
    other[last] ^= 1;
    assert_eq!(
        open(d, &SECRET, PIN, &other, T0).unwrap_err().code,
        code::WRONG_PIN
    );
}

/// Negative control (seen failing once, 2026-11-30): with the write before the try removed, the right PIN opened in a
/// read-only folder and the count on disk did not match.
#[test]
fn the_attempt_is_written_before_the_pin_is_tried() {
    let (dir, root, ks) = node();
    let d = dir.path();
    assert_eq!(wrong(d, &ks, T0).code, code::WRONG_PIN);
    // On disk at once: another reader (a restarted daemon) sees it
    assert_eq!(state(d, T0).unwrap(), Some((1, 0)));
    #[cfg(unix)]
    {
        fs::set_permissions(d, fs::Permissions::from_mode(0o500)).unwrap();
        let r = open(d, &SECRET, PIN, &ks, T0);
        fs::set_permissions(d, fs::Permissions::from_mode(0o700)).unwrap();
        if let Err(e) = r {
            // The count could not be written: the PIN was not tried at all
            assert_eq!(e.code, code::INTERNAL, "{e}");
            assert_eq!(state(d, T0).unwrap(), Some((1, 0)));
        } else {
            // Running as root ignores the folder's mode; the try then simply happened
            assert_eq!(state(d, T0).unwrap(), Some((0, 0)));
        }
    }
    assert_eq!(
        open(d, &SECRET, PIN, &ks, T0).unwrap().bytes(),
        root.bytes()
    );
}

/// Negative controls (each seen failing once, 2026-11-30): with the wait check removed, the right PIN opened during the
/// wait; with the reset on a right PIN removed, the count stayed up.
#[test]
fn from_the_fifth_wrong_pin_the_next_one_waits_and_a_right_pin_resets_the_count() {
    let (dir, root, ks) = node();
    let d = dir.path();
    for i in 1..=4 {
        let e = wrong(d, &ks, T0);
        assert_eq!(e.code, code::WRONG_PIN, "try {i}");
        assert_eq!(state(d, T0).unwrap(), Some((i, 0)), "no wait yet");
    }
    // Four wrong, then the right one: the count goes back to zero
    assert!(open(d, &SECRET, PIN, &ks, T0).is_ok());
    assert_eq!(state(d, T0).unwrap(), Some((0, 0)));
    for _ in 1..=4 {
        wrong(d, &ks, T0);
    }
    let e = wrong(d, &ks, T0);
    assert_eq!(e.code, code::WRONG_PIN);
    assert_eq!(state(d, T0).unwrap(), Some((5, MIN)));
    // During the wait even the right PIN is not tried, and the count does not move
    let e = open(d, &SECRET, PIN, &ks, T0 + MIN - 1).unwrap_err();
    assert_eq!(e.code, code::PIN_WAIT);
    assert_eq!(state(d, T0 + MIN - 1).unwrap(), Some((5, 1)));
    // After it, the right PIN opens and the count is zero again
    assert_eq!(
        open(d, &SECRET, PIN, &ks, T0 + MIN).unwrap().bytes(),
        root.bytes()
    );
    assert_eq!(state(d, T0 + MIN).unwrap(), Some((0, 0)));
}

#[test]
fn the_waits_grow_and_nothing_is_ever_erased() {
    assert_eq!(
        (1..=21).map(delay_ms).collect::<Vec<_>>(),
        [
            [0; 4].as_slice(),
            &[MIN; 5],
            &[15 * MIN; 5],
            &[60 * MIN; 5],
            &[24 * 60 * MIN; 2]
        ]
        .concat()
    );
    let (dir, root, ks) = node();
    let d = dir.path();
    let mut now = T0;
    for _ in 0..30 {
        let e = wrong(d, &ks, now);
        assert_eq!(e.code, code::WRONG_PIN);
        now += state(d, now).unwrap().unwrap().1;
    }
    assert_eq!(state(d, now - 1).unwrap(), Some((30, 1)));
    // Thirty wrong PINs later the slot, the keystore and its password are all still there
    assert_eq!(read(d).unwrap(), ks);
    assert_eq!(unlock(d, PW).unwrap().bytes(), root.bytes());
    assert_eq!(
        open(d, &SECRET, PIN, &ks, now).unwrap().bytes(),
        root.bytes()
    );
}

#[test]
fn a_clock_set_back_does_not_lengthen_the_wait() {
    let (dir, _root, ks) = node();
    let d = dir.path();
    for _ in 0..5 {
        wrong(d, &ks, T0);
    }
    // A year earlier: the wait is still at most the minute the count calls for
    let then = T0 - 365 * 24 * 60 * MIN;
    let e = open(d, &SECRET, PIN, &ks, then).unwrap_err();
    assert_eq!(e.code, code::PIN_WAIT);
    assert_eq!(state(d, then).unwrap(), Some((5, MIN)));
}

#[test]
fn a_changed_header_or_weakened_parameters_do_not_open() {
    let (dir, _root, ks) = node();
    let d = dir.path();
    let good = slots::load(d).unwrap();
    let mut f = good.clone();
    f.slots[0].salt[0] ^= 1;
    slots::store(d, &f).unwrap();
    assert_eq!(
        open(d, &SECRET, PIN, &ks, T0).unwrap_err().code,
        code::WRONG_PIN
    );
    // Parameters below the floor are refused before anything is tried (under cfg(test) the floor is TEST's)
    let mut f = good.clone();
    f.slots[0].params = Some(KdfParams {
        m_kib: 8,
        t: 1,
        p: 1,
    });
    slots::store(d, &f).unwrap();
    assert_eq!(
        open(d, &SECRET, PIN, &ks, T0).unwrap_err().code,
        code::SLOT_INVALID
    );
    // Parameters changed within bounds: the AAD covers them
    let mut f = good;
    f.slots[0].params = Some(KdfParams {
        m_kib: 2048,
        t: 1,
        p: 1,
    });
    slots::store(d, &f).unwrap();
    assert_eq!(
        open(d, &SECRET, PIN, &ks, T0).unwrap_err().code,
        code::WRONG_PIN
    );
}

/// Negative control (seen failing once, 2026-11-30): with `slots::remove` matching the key ID alone, `owner_key_remove
/// {key_id: "pin"}` (no password, no session) took the PIN away.
#[test]
fn owner_keys_functions_never_see_or_remove_the_pin_or_password_slot() {
    let (dir, root, ks) = node();
    let d = dir.path();
    password_set(d, "a new password", &root, &ks, KdfParams::TEST).unwrap();
    let k = slots::add(d, "aaaa", &root, &ks).unwrap();
    assert!(!slots::remove(d, PIN_ID).unwrap());
    assert!(!slots::remove(d, PASSWORD_ID).unwrap());
    assert!(exists(d).unwrap() && password_exists(d).unwrap());
    assert_eq!(slots::key_ids(d).unwrap(), vec!["aaaa".to_string()]);
    assert_eq!(
        slots::open(d, PIN_ID, &SECRET, &ks).unwrap_err().code,
        code::OWNER_KEY_UNKNOWN
    );
    // And the owner key's slot is the same as before D-170: no new fields in its bytes
    assert!(slots::open(d, "aaaa", &k, &ks).is_ok());
    let f = slots::load(d).unwrap();
    let owner = f.slots.iter().find(|s| s.key_id == "aaaa").unwrap();
    assert!(owner.params.is_none() && owner.fails == 0 && owner.wait_until_ms == 0);
    // Setting the PIN again keeps the other slots; a fresh set (a new node) keeps only the PIN
    set(d, &SECRET, "111111", &root, &ks, KdfParams::TEST, false).unwrap();
    assert!(password_exists(d).unwrap() && slots::open(d, "aaaa", &k, &ks).is_ok());
    assert_eq!(
        open(d, &SECRET, PIN, &ks, T0).unwrap_err().code,
        code::WRONG_PIN
    );
    assert!(open(d, &SECRET, "111111", &ks, T0).is_ok());
    set(d, &SECRET, PIN, &root, &ks, KdfParams::TEST, true).unwrap();
    assert!(!password_exists(d).unwrap());
    assert!(slots::key_ids(d).unwrap().is_empty());
    assert!(remove(d).unwrap());
    assert!(!remove(d).unwrap());
    assert_eq!(
        open(d, &SECRET, PIN, &ks, T0).unwrap_err().code,
        code::NOT_FOUND
    );
}

#[test]
fn the_password_slot_opens_with_its_password_only() {
    let dir = tempfile::tempdir().unwrap();
    let d = dir.path();
    let root = create(d, PW, KdfParams::TEST).unwrap();
    let ks = read(d).unwrap();
    assert_eq!(
        password_open(d, "a new password", &ks).unwrap_err().code,
        code::WRONG_PASSWORD
    );
    assert_eq!(
        password_set(d, "short", &root, &ks, KdfParams::TEST)
            .unwrap_err()
            .code,
        code::BAD_REQUEST
    );
    password_set(d, "a new password", &root, &ks, KdfParams::TEST).unwrap();
    assert_eq!(
        password_open(d, "a new password", &ks).unwrap().bytes(),
        root.bytes()
    );
    assert_eq!(
        password_open(d, "another password", &ks).unwrap_err().code,
        code::WRONG_PASSWORD
    );
    // Replaced: the old one no longer opens
    password_set(d, "the third one", &root, &ks, KdfParams::TEST).unwrap();
    assert!(password_open(d, "a new password", &ks).is_err());
    assert!(password_open(d, "the third one", &ks).is_ok());
    assert_eq!(read(d).unwrap(), ks);
    let bytes = fs::read(slots::path(d)).unwrap();
    assert!(!bytes.windows(32).any(|w| w == root.bytes()));
}

#[test]
fn the_secret_is_not_printed() {
    let s = PinSecret::default();
    assert!(s.get().is_none());
    s.set(Zeroizing::new([0xab; 32]));
    assert_eq!(s.get().as_deref(), Some(&[0xab; 32]));
    assert!(!format!("{s:?}").contains("ab"));
}
