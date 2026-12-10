// SPDX-License-Identifier: AGPL-3.0-only
//! What a copy of the server's store holds (MAILBOX §8.1 "compelled disclosure", §11 M1 "a DB dump"): the hashes of
//! capabilities but never the capabilities, and no trace of a blob once it is acknowledged.

mod common;

use antenna_server::limits::Limits;
use antenna_server::{STORE_FILE, pow};
use common::*;

/// Every byte of the store's files (the database and, if present, its WAL).
fn dump(dir: &std::path::Path) -> Vec<u8> {
    let mut all = Vec::new();
    for name in [STORE_FILE.to_owned(), format!("{STORE_FILE}-wal")] {
        if let Ok(bytes) = std::fs::read(dir.join(name)) {
            all.extend(bytes);
        }
    }
    all
}

fn contains(hay: &[u8], needle: &[u8]) -> bool {
    hay.windows(needle.len()).any(|w| w == needle)
}

#[tokio::test]
async fn the_store_keeps_capability_hashes_only_and_forgets_acknowledged_blobs() {
    let tmp = tempfile::tempdir().expect("tempdir");
    let dir = tmp.path().join("server");
    let marker = b"MARKER-of-an-acknowledged-blob-0123456789";
    let kept = b"MARKER-of-a-blob-still-waiting-9876543210";

    let (server, _clock) = start_with(Limits::default(), Some(dir.clone())).await;
    let a = server.addr();
    let (rcap, wcap) = new_box(a, 1).await;
    assert_eq!(post(a, "put", &put_req(&wcap, marker)).await.status, 200);
    assert_eq!(post(a, "put", &put_req(&wcap, kept)).await.status, 200);
    let ack = map(vec![("v", u(1)), ("rcap", b(&rcap)), ("through", u(1))]);
    assert_eq!(post(a, "ack", &ack).await.status, 200);

    // While the server runs (the WAL is live) and after it stopped (the WAL is checkpointed on close).
    let live = dump(&dir);
    server.shutdown().await;
    for (when, bytes) in [("running", live), ("stopped", dump(&dir))] {
        check_dump(when, &bytes, &rcap, &wcap, marker, kept);
    }
}

fn check_dump(
    when: &str,
    bytes: &[u8],
    rcap: &[u8; 32],
    wcap: &[u8; 32],
    marker: &[u8],
    kept: &[u8],
) {
    // The scan itself works: what must be there is found (the negative control of the assertions below).
    assert!(
        contains(bytes, &pow::read_id(rcap)),
        "{when}: rid is stored"
    );
    assert!(
        contains(bytes, &pow::write_id(wcap)),
        "{when}: wid is stored"
    );
    assert!(
        contains(bytes, kept),
        "{when}: an unacknowledged blob is stored"
    );

    assert!(
        !contains(bytes, rcap),
        "{when}: the read capability is never stored"
    );
    assert!(
        !contains(bytes, wcap),
        "{when}: the write capability is never stored"
    );
    assert!(
        !contains(bytes, marker),
        "{when}: an acknowledged blob is overwritten, not just unlinked"
    );
}

#[cfg(unix)]
#[tokio::test]
async fn the_data_directory_is_private_to_the_owner() {
    use std::os::unix::fs::PermissionsExt;
    let tmp = tempfile::tempdir().expect("tempdir");
    let dir = tmp.path().join("server");
    let (server, _clock) = start_with(Limits::default(), Some(dir.clone())).await;
    let mode = std::fs::metadata(&dir).expect("dir").permissions().mode() & 0o777;
    assert_eq!(mode, 0o700);
    server.shutdown().await;
}

#[tokio::test]
async fn the_store_survives_a_restart() {
    let tmp = tempfile::tempdir().expect("tempdir");
    let dir = tmp.path().join("server");
    let (server, _clock) = start_with(Limits::default(), Some(dir.clone())).await;
    let (rcap, wcap) = new_box(server.addr(), 2).await;
    assert_eq!(
        post(server.addr(), "put", &put_req(&wcap, b"persisted"))
            .await
            .status,
        200
    );
    server.shutdown().await;

    let (server, _clock) = start_with(Limits::default(), Some(dir)).await;
    let got = items(&post(server.addr(), "get", &get_req(&rcap, 0)).await).expect("mailbox");
    assert_eq!(got, vec![(1, b"persisted".to_vec())]);
    // The sequence continues after a restart, so an `ack` never covers a blob the reader has not seen.
    assert_eq!(
        post(server.addr(), "put", &put_req(&wcap, b"next"))
            .await
            .status,
        200
    );
    let got = items(&post(server.addr(), "get", &get_req(&rcap, 0)).await).expect("mailbox");
    assert_eq!(got.last().map(|x| x.0), Some(2));
    server.shutdown().await;
}
