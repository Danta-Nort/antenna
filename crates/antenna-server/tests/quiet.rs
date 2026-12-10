// SPDX-License-Identifier: AGPL-3.0-only
//! Quiet frames (MAILBOX §4.11, D-231) against a real server over HTTP: a frame reaches a reader that polls its
//! mailbox and nobody else, is held in memory at most 5 s, never touches the store, and the writer cannot tell whether
//! anybody took it.

mod common;

use std::time::Duration;

use antenna_proto::quiet::{FRAME_LEN, HOLD_S};
use antenna_server::STORE_FILE;
use antenna_server::limits::Limits;
use ciborium::Value;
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

/// A frame of the one size quiet frames have, recognisable in a dump.
fn frame(tag: u8) -> Vec<u8> {
    let mut f = b"QUIET-FRAME-MARKER-".to_vec();
    f.push(tag);
    f.resize(FRAME_LEN, tag);
    f
}

fn qput_req(wcap: &[u8], blob: &[u8]) -> Value {
    map(vec![("v", u(1)), ("wcap", b(wcap)), ("blob", b(blob))])
}

/// A `get-req` for one mailbox that asks for quiet frames.
fn quiet_get(rcap: &[u8], wait: u64) -> Value {
    map(vec![
        ("v", u(1)),
        ("boxes", Value::Array(vec![map(vec![("rcap", b(rcap))])])),
        ("wait", u(wait)),
        ("quiet", Value::Bool(true)),
    ])
}

/// The quiet frames of the first mailbox of a `get` answer.
fn quiet_of(reply: &Reply) -> Vec<Vec<u8>> {
    assert_eq!(reply.status, 200, "get: {:?}", reply.value());
    let v = reply.value();
    let Some(Value::Array(boxes)) = get(&v, "boxes") else {
        panic!("boxes: {v:?}");
    };
    match get(&boxes[0], "quiet") {
        None => vec![],
        Some(Value::Array(q)) => q
            .iter()
            .map(|f| match f {
                Value::Bytes(x) => x.clone(),
                other => panic!("quiet frame: {other:?}"),
            })
            .collect(),
        other => panic!("quiet: {other:?}"),
    }
}

#[tokio::test]
async fn a_quiet_frame_reaches_a_waiting_reader_and_never_the_store() {
    let tmp = tempfile::tempdir().expect("tempdir");
    let dir = tmp.path().join("server");
    let (server, _clock) = start_with(Limits::default(), Some(dir.clone())).await;
    let a = server.addr();
    let (rcap, wcap) = new_box(a, 1).await;
    let f = frame(1);

    let poll = tokio::spawn(async move { post(a, "get", &quiet_get(&rcap, 20)).await });
    tokio::time::sleep(Duration::from_millis(300)).await;
    let r = post(a, "qput", &qput_req(&wcap, &f)).await;
    assert_eq!(r.status, 200, "{:?}", r.value());
    let got = tokio::time::timeout(Duration::from_secs(5), poll)
        .await
        .expect("the long poll answers at once")
        .expect("join");
    assert_eq!(quiet_of(&got), vec![f.clone()]);
    assert_eq!(
        items(&got).expect("mailbox"),
        vec![],
        "a quiet frame is not a blob"
    );
    // Taken once; nothing in the mailbox for a plain read or a quiet one
    assert!(quiet_of(&post(a, "get", &quiet_get(&rcap, 0)).await).is_empty());
    assert_eq!(
        items(&post(a, "get", &get_req(&rcap, 0)).await).expect("mailbox"),
        vec![]
    );
    // Neither the running store nor the stopped one has a byte of it
    let live = dump(&dir);
    server.shutdown().await;
    for (when, bytes) in [("running", live), ("stopped", dump(&dir))] {
        assert!(
            contains(&bytes, &antenna_server::pow::read_id(&rcap)),
            "{when}: the scan finds what is stored (negative control)"
        );
        assert!(
            !contains(&bytes, b"QUIET-FRAME-MARKER-"),
            "{when}: a quiet frame was written to the store"
        );
    }
}

#[tokio::test]
async fn without_a_reader_a_quiet_frame_is_dropped_and_the_writer_cannot_tell() {
    let (server, _clock) = start(Limits::default()).await;
    let a = server.addr();
    let (rcap, wcap) = new_box(a, 2).await;
    let dropped = post(a, "qput", &qput_req(&wcap, &frame(2))).await;
    assert_eq!(dropped.status, 200);
    assert!(
        quiet_of(&post(a, "get", &quiet_get(&rcap, 0)).await).is_empty(),
        "nobody polled when it came: it is gone"
    );
    // A reader polled just now: the frame is held. The writer's answer is byte for byte the same
    let held = post(a, "qput", &qput_req(&wcap, &frame(3))).await;
    assert_eq!(held.status, 200);
    assert_eq!(held.body, dropped.body, "held or dropped, the same answer");
    assert_eq!(
        quiet_of(&post(a, "get", &quiet_get(&rcap, 0)).await),
        vec![frame(3)]
    );
    server.shutdown().await;
}

#[tokio::test]
async fn a_quiet_frame_is_held_five_seconds_between_two_polls_and_no_longer() {
    let (server, clock) = start(Limits::default()).await;
    let a = server.addr();
    let (rcap, wcap) = new_box(a, 3).await;
    // A poll ends (the reader handles what it got and polls again)
    assert!(quiet_of(&post(a, "get", &quiet_get(&rcap, 0)).await).is_empty());
    clock.advance(1);
    assert_eq!(
        post(a, "qput", &qput_req(&wcap, &frame(4))).await.status,
        200
    );
    clock.advance(HOLD_S - 1);
    assert_eq!(
        quiet_of(&post(a, "get", &quiet_get(&rcap, 0)).await),
        vec![frame(4)],
        "held for the next poll"
    );
    assert_eq!(
        post(a, "qput", &qput_req(&wcap, &frame(5))).await.status,
        200
    );
    clock.advance(HOLD_S + 1);
    assert!(
        quiet_of(&post(a, "get", &quiet_get(&rcap, 0)).await).is_empty(),
        "past 5 s a held frame is gone"
    );
    server.shutdown().await;
}

#[tokio::test]
async fn a_poll_that_did_not_ask_gets_no_quiet_frames_and_is_not_woken_by_them() {
    let (server, _clock) = start(Limits::default()).await;
    let a = server.addr();
    let (rcap, wcap) = new_box(a, 4).await;
    // Another reader asks for them, so the frame is held; the plain poll must still see nothing
    let _ = post(a, "get", &quiet_get(&rcap, 0)).await;
    let plain = tokio::spawn(async move { post(a, "get", &get_req(&rcap, 2)).await });
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert_eq!(
        post(a, "qput", &qput_req(&wcap, &frame(6))).await.status,
        200
    );
    let started = std::time::Instant::now();
    let got = plain.await.expect("join");
    assert!(
        started.elapsed() >= Duration::from_millis(1200),
        "the plain poll waited out its time"
    );
    assert_eq!(items(&got).expect("mailbox"), vec![]);
    let v = got.value();
    let Some(Value::Array(boxes)) = get(&v, "boxes") else {
        panic!("{v:?}")
    };
    assert!(
        get(&boxes[0], "quiet").is_none(),
        "the answer an older client reads"
    );
    server.shutdown().await;
}

#[tokio::test]
async fn qput_takes_one_bucket_only_for_an_ordinary_mailbox_at_a_bounded_rate() {
    let (server, _clock) = start(Limits::default()).await;
    let a = server.addr();
    let (rcap, wcap) = new_box(a, 5).await;
    let big = vec![9u8; FRAME_LEN + 1];
    let r = post(a, "qput", &qput_req(&wcap, &big)).await;
    assert_eq!((r.status, r.error().as_str()), (413, "too_large"));
    let r = post(a, "qput", &qput_req(&[0x55; 32], &frame(7))).await;
    assert_eq!((r.status, r.error().as_str()), (404, "unknown"));
    // The read capability does not write
    let r = post(a, "qput", &qput_req(&rcap, &frame(7))).await;
    assert_eq!((r.status, r.error().as_str()), (404, "unknown"));
    // Strict: an unknown field
    let extra = map(vec![
        ("v", u(1)),
        ("wcap", b(&wcap)),
        ("blob", b(&frame(7))),
        ("notify", Value::Bool(true)),
    ]);
    let r = post(a, "qput", &extra).await;
    assert_eq!((r.status, r.error().as_str()), (400, "bad_request"));
    // A request inbox takes no quiet frame (D-190: its write capability is public)
    let (irc, iwc) = caps(6);
    let req = create_req(
        a,
        &create_body(&irc, &iwc, vec![("inbox", Value::Bool(true))]),
    )
    .await;
    assert_eq!(post(a, "create", &req).await.status, 200);
    let r = post(a, "qput", &qput_req(&iwc, &frame(8))).await;
    assert_eq!((r.status, r.error().as_str()), (404, "unknown"));
    // At most 8 a second per mailbox (the manual clock stands still)
    for i in 0..antenna_proto::quiet::PUT_PER_BOX_S {
        let r = post(a, "qput", &qput_req(&wcap, &frame(10 + i as u8))).await;
        assert_eq!(r.status, 200, "frame {i}");
    }
    let r = post(a, "qput", &qput_req(&wcap, &frame(99))).await;
    assert_eq!((r.status, r.error().as_str()), (429, "rate_limited"));
    server.shutdown().await;
}
