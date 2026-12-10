// SPDX-License-Identifier: AGPL-3.0-only
//! The per-file guard of [`Quarantine`]: a decision waits out the daemon's own short operation on the file.

use std::time::Duration;

use super::Quarantine;
use crate::error::code;

fn quarantine(dir: &std::path::Path) -> Quarantine {
    Quarantine::open(dir.join("q"), [7; 32], dir.join("links")).expect("open")
}

/// The daemon holds the file for a moment (the end of its check, `set_held`): a decision made in that moment goes
/// through once it ends, instead of "another operation on this file is in progress".
#[tokio::test]
async fn a_decision_waits_for_a_short_operation_of_the_daemon() {
    let dir = tempfile::tempdir().expect("temp dir");
    let q = quarantine(dir.path());
    let link = [1; 32];
    let held = q.lock(&link, "f").expect("the daemon's operation");
    let (decided, ()) = tokio::join!(q.lock_waiting(&link, "f", Duration::from_secs(5)), async {
        tokio::time::sleep(Duration::from_millis(150)).await;
        drop(held);
    });
    assert!(
        decided.is_ok(),
        "the decision went through after the operation ended"
    );
}

/// The control: an operation that outlasts the wait still refuses the decision, and another file is never held up.
#[tokio::test]
async fn a_decision_still_refuses_after_the_wait() {
    let dir = tempfile::tempdir().expect("temp dir");
    let q = quarantine(dir.path());
    let link = [1; 32];
    let _held = q.lock(&link, "f").expect("the daemon's operation");
    let t = tokio::time::Instant::now();
    let Err(e) = q.lock_waiting(&link, "f", Duration::from_millis(200)).await else {
        panic!("a decision during a long operation went through");
    };
    assert_eq!(e.code, code::BAD_STATE, "{}", e.message);
    assert!(
        t.elapsed() >= Duration::from_millis(200),
        "{:?}",
        t.elapsed()
    );
    assert!(
        q.lock_waiting(&link, "g", Duration::ZERO).await.is_ok(),
        "another file"
    );
}

fn group_manifest(size: u64) -> crate::manifest::Manifest {
    use crate::manifest::{Manifest, SenderCheck};
    Manifest {
        v: 0,
        file_id: [9; 16],
        name: "IMG_0001.HEIC".into(),
        mime: "image/heic".into(),
        size,
        blake3: [1; 32],
        blob: [2; 32],
        blob_size: crate::crypt::ciphertext_len(size),
        sender_check: SenderCheck {
            verdict: crate::report::Verdict::Clean,
            findings: vec![],
        },
        created_ms: 1,
    }
}

/// A group file (PROTOCOL §28.5, D-172): its manifest came inside MLS, so the record is made without a link signature,
/// but the level's limits and the manifest's own bounds hold exactly as for a link offer.
#[test]
fn a_group_file_is_offered_under_the_levels_limits() {
    let dir = tempfile::tempdir().expect("temp dir");
    let q = quarantine(dir.path());
    let link = [3; 32];
    let m = group_manifest(50 * 1024 * 1024);
    let item = q
        .offer_group(&link, "alice", 3, &m, &[5; 32], 0, [7; 32])
        .expect("level 3 takes files");
    assert_eq!(item.level_at_offer, 3);
    assert_eq!(item.message_id, Some([7; 32]));
    assert_eq!(item.manifest, m);
    assert!(item.signed.sig.is_empty(), "no link signature is claimed");
    assert_eq!(
        q.offer_group(&link, "alice", 3, &m, &[5; 32], 0, [7; 32])
            .expect_err("twice")
            .code,
        code::BAD_STATE
    );
    // Level 1 takes no files; level 2's day is 100 MiB
    let m2 = crate::manifest::Manifest {
        file_id: [10; 16],
        ..m.clone()
    };
    assert_eq!(
        q.offer_group(&link, "alice", 1, &m2, &[5; 32], 0, [8; 32])
            .expect_err("level 1")
            .code,
        code::LEVEL_FORBIDS_FILES
    );
    assert_eq!(
        q.offer_group(&link, "alice", 2, &m2, &[5; 32], 60 * 1024 * 1024, [8; 32])
            .expect_err("over the day")
            .code,
        code::QUOTA
    );
    // A manifest whose sizes do not agree is refused before anything is recorded
    let bad = crate::manifest::Manifest {
        file_id: [11; 16],
        blob_size: 1,
        ..m
    };
    assert_eq!(
        q.offer_group(&link, "alice", 3, &bad, &[5; 32], 0, [9; 32])
            .expect_err("bad sizes")
            .code,
        code::BAD_MANIFEST
    );
}

/// What `read_clean` lets go unsaved (D-216): only a file accepted, or checked clean for this contact and held for
/// nobody. Arriving, downloaded and unchecked files are not ready; held, suspicious, threat and failed ones are held.
/// Negative control (seen failing): with the checks in `clean_to_hand_on` removed (any checked file goes), the held row
/// fails here, and the live test `a_received_file_is_forwarded_unsaved_only_when_its_check_passed_it` sends the EICAR
/// file.
#[test]
fn only_a_clean_or_kept_file_is_handed_on_unsaved() {
    use super::{Held, State, clean_to_hand_on};
    use crate::detect::Kind;
    use crate::kinds::Allow;
    use crate::policy::Destination;
    use crate::report::{CheckReport, Verdict};
    let dir = tempfile::tempdir().expect("temp dir");
    let q = quarantine(dir.path());
    let base = q
        .offer_group(
            &[3; 32],
            "alice",
            2,
            &group_manifest(1000),
            &[5; 32],
            0,
            [7; 32],
        )
        .expect("offered");
    let report = |verdict| CheckReport {
        verdict,
        kind: Kind::Unknown,
        mime: "image/heic".into(),
        findings: vec![],
        scanned_bytes: 1000,
        engines: vec![],
        sandbox: String::new(),
        class: None,
        uninspected: false,
        duration_ms: None,
        plain_tracks: None,
    };
    let allow = Allow::default();
    let code_of = |state: State, verdict: Option<Verdict>, held: bool| {
        let mut it = base.clone();
        it.state = state;
        it.report = verdict.map(report);
        it.held = held.then(|| Held {
            code: "threat".into(),
            message: "held".into(),
            rules: vec![],
        });
        clean_to_hand_on(&it, 2, &allow).err().map(|e| e.code)
    };
    assert_eq!(code_of(State::Offered, None, false), Some(code::NOT_READY));
    assert_eq!(
        code_of(State::Downloaded, None, false),
        Some(code::NOT_READY)
    );
    assert_eq!(code_of(State::Checked, None, false), Some(code::NOT_READY));
    assert_eq!(code_of(State::Checked, Some(Verdict::Clean), false), None);
    assert_eq!(
        code_of(State::Checked, Some(Verdict::Clean), true),
        Some(code::HELD)
    );
    for v in [Verdict::Suspicious, Verdict::Threat, Verdict::Failed] {
        assert_eq!(
            code_of(State::Checked, Some(v), false),
            Some(code::HELD),
            "{v:?}"
        );
    }
    let kept = State::Accepted {
        name: "IMG_0001.HEIC".into(),
        dest: Destination::Inbox,
    };
    assert_eq!(
        code_of(kept, Some(Verdict::Suspicious), false),
        None,
        "the owner kept it"
    );
}
