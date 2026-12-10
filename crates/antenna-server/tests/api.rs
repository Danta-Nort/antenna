// SPDX-License-Identifier: AGPL-3.0-only
//! The mailbox API of MAILBOX §4.6 against a real server over HTTP: the round trip, the capability split, the proof of
//! work, strict parsing, quotas, rate limits, expiry and long polling. The threat each test covers is in MAILBOX §15.

mod common;

use std::sync::Arc;
use std::time::{Duration, Instant};

use antenna_server::limits::{Limits, ManualClock};
use antenna_server::{Config, Server, pow, proxy};
use ciborium::Value;
use common::*;
use hyper::Method;

#[tokio::test]
async fn info_announces_the_protocol_the_limits_and_a_challenge() {
    let (server, _clock) = start(Limits::default()).await;
    let r = call(server.addr(), Method::GET, "/mbx/v1/info", Vec::new()).await;
    assert_eq!(r.status, 200);
    let info: antenna_server::wire::ServerInfo =
        antenna_proto::from_cbor(&r.body).expect("server-info");
    assert_eq!(info.v, vec![1]);
    // Quiet frames are part of the mailbox role (MAILBOX §4.11, D-231)
    assert_eq!(info.roles, vec!["mailbox".to_owned(), "quiet".to_owned()]);
    assert_eq!(info.limits, Limits::default().info());
    assert_eq!(info.limits.blob_max, 98_304);
    assert_eq!(info.pow.bits, pow::MIN_BITS);
    assert_eq!(info.pow.challenge.len(), 32);
    assert!(info.pow.valid_s > 600);
    assert!(info.relay.is_none());
    server.shutdown().await;
}

#[tokio::test]
async fn a_blob_goes_in_with_the_write_capability_and_out_with_the_read_capability() {
    let (server, _clock) = start(Limits::default()).await;
    let a = server.addr();
    let (rcap, wcap) = new_box(a, 1).await;

    let r = post(a, "put", &put_req(&wcap, b"first blob")).await;
    assert_eq!(r.status, 200, "{:?}", r.value());
    let stored = get(&r.value(), "stored").cloned().expect("stored");
    // The day of the write is the first of the 30 (D-160)
    assert_eq!(get_u(&stored, "exp_day"), T0 / 86_400 + 29);
    assert_eq!(
        post(a, "put", &put_req(&wcap, b"second blob")).await.status,
        200
    );

    let got = items(&post(a, "get", &get_req(&rcap, 0)).await).expect("mailbox");
    assert_eq!(
        got,
        vec![(1, b"first blob".to_vec()), (2, b"second blob".to_vec())]
    );

    // `after` skips what the reader already has; without `ack` the blobs stay.
    let after = map(vec![
        ("v", u(1)),
        (
            "boxes",
            Value::Array(vec![map(vec![("rcap", b(&rcap)), ("after", u(1))])]),
        ),
    ]);
    assert_eq!(
        items(&post(a, "get", &after).await).expect("mailbox").len(),
        1
    );
    assert_eq!(
        items(&post(a, "get", &get_req(&rcap, 0)).await)
            .expect("mailbox")
            .len(),
        2
    );

    let ack = map(vec![("v", u(1)), ("rcap", b(&rcap)), ("through", u(1))]);
    assert_eq!(post(a, "ack", &ack).await.status, 200);
    let got = items(&post(a, "get", &get_req(&rcap, 0)).await).expect("mailbox");
    assert_eq!(got, vec![(2, b"second blob".to_vec())]);

    let del = map(vec![("v", u(1)), ("rcap", b(&rcap))]);
    assert_eq!(post(a, "delete", &del).await.status, 200);
    assert!(
        items(&post(a, "get", &get_req(&rcap, 0)).await).is_none(),
        "deleted mailbox is gone"
    );
    let r = post(a, "put", &put_req(&wcap, b"late")).await;
    assert_eq!((r.status, r.error().as_str()), (404, "unknown"));
    server.shutdown().await;
}

#[tokio::test]
async fn the_write_capability_cannot_read_acknowledge_or_delete_and_the_read_capability_cannot_write()
 {
    let (server, _clock) = start(Limits::default()).await;
    let a = server.addr();
    let (rcap, wcap) = new_box(a, 2).await;
    assert_eq!(post(a, "put", &put_req(&wcap, b"secret")).await.status, 200);

    assert!(
        items(&post(a, "get", &get_req(&wcap, 0)).await).is_none(),
        "wcap reads nothing"
    );
    for op in ["ack", "delete"] {
        let mut fields = vec![("v", u(1)), ("rcap", b(&wcap))];
        if op == "ack" {
            fields.push(("through", u(99)));
        }
        let r = post(a, op, &map(fields)).await;
        assert_eq!(
            (r.status, r.error().as_str()),
            (404, "unknown"),
            "{op} with wcap"
        );
    }
    let r = post(
        a,
        "push",
        &map(vec![
            ("v", u(1)),
            ("rcap", b(&wcap)),
            ("target", Value::Null),
        ]),
    )
    .await;
    assert_eq!((r.status, r.error().as_str()), (404, "unknown"));
    let r = post(a, "put", &put_req(&rcap, b"planted")).await;
    assert_eq!(
        (r.status, r.error().as_str()),
        (404, "unknown"),
        "rcap writes nothing"
    );

    // The blob is still there, untouched by the attempts above.
    assert_eq!(
        items(&post(a, "get", &get_req(&rcap, 0)).await)
            .expect("mailbox")
            .len(),
        1
    );
    server.shutdown().await;
}

#[tokio::test]
async fn a_wrong_capability_and_a_missing_mailbox_get_the_same_answer() {
    let (server, _clock) = start(Limits::default()).await;
    let a = server.addr();
    let (rcap, wcap) = new_box(a, 3).await;
    let mut near = wcap;
    near[31] ^= 1;
    let wrong = post(a, "put", &put_req(&near, b"x")).await;
    let missing = post(a, "put", &put_req(&[0xee; 32], b"x")).await;
    assert_eq!((wrong.status, &wrong.body), (missing.status, &missing.body));
    let mut near_r = rcap;
    near_r[0] ^= 1;
    let wrong = post(
        a,
        "ack",
        &map(vec![("v", u(1)), ("rcap", b(&near_r)), ("through", u(1))]),
    )
    .await;
    let missing = post(
        a,
        "ack",
        &map(vec![
            ("v", u(1)),
            ("rcap", b(&[0xdd; 32])),
            ("through", u(1)),
        ]),
    )
    .await;
    assert_eq!((wrong.status, &wrong.body), (missing.status, &missing.body));
    server.shutdown().await;
}

#[tokio::test]
async fn creating_a_mailbox_needs_a_fresh_proof_of_work_for_that_very_request() {
    let (server, clock) = start(Limits::default()).await;
    let a = server.addr();
    let (rcap, wcap) = caps(4);
    let body = create_body(&rcap, &wcap, vec![]);

    let r = post(a, "create", &map(vec![("req", b(&body))])).await;
    assert_eq!((r.status, r.error().as_str()), (403, "pow_required"));

    // A proof solved for another request does not carry over (it is bound to H(req)).
    let (ch, bits) = challenge(a).await;
    let other = create_body(&caps(5).0, &caps(5).1, vec![]);
    let nonce = pow::solve(&ch, &other, bits);
    let stolen = map(vec![
        ("req", b(&body)),
        ("pow", map(vec![("challenge", b(&ch)), ("nonce", u(nonce))])),
    ]);
    let r = post(a, "create", &stolen).await;
    assert_eq!((r.status, r.error().as_str()), (403, "pow_invalid"));

    // A proof two windows old is stale.
    let old = create_req(a, &body).await;
    clock.advance(2 * pow::WINDOW_S);
    let r = post(a, "create", &old).await;
    assert_eq!((r.status, r.error().as_str()), (403, "pow_invalid"));

    // A fresh proof works once; the same bytes again are a replay.
    let fresh = create_req(a, &body).await;
    assert_eq!(post(a, "create", &fresh).await.status, 200);
    let r = post(a, "create", &fresh).await;
    assert_eq!((r.status, r.error().as_str()), (403, "pow_invalid"));

    // A new proof for an ID that is taken: the recipient must take a new seed.
    let again = create_body(&rcap, &[0x55; 32], vec![]);
    let r = post(a, "create", &create_req(a, &again).await).await;
    assert_eq!((r.status, r.error().as_str()), (409, "exists"));
    server.shutdown().await;
}

#[tokio::test]
async fn malformed_requests_are_refused_before_anything_is_stored() {
    let (server, _clock) = start(Limits::default()).await;
    let a = server.addr();
    let (rcap, wcap) = new_box(a, 6).await;

    let mut unknown_field = put_req(&wcap, b"x");
    if let Value::Map(m) = &mut unknown_field {
        m.push((Value::Text("sender".into()), Value::Text("alice".into())));
    }
    let mut trailing = enc(&put_req(&wcap, b"x"));
    trailing.push(0);
    let short_cap = put_req(&wcap[..31], b"x");
    let v2 = map(vec![
        ("v", u(2)),
        ("wcap", b(&wcap)),
        ("blob", b(b"x")),
        ("notify", Value::Bool(false)),
    ]);
    let empty = put_req(&wcap, b"");
    for (what, body) in [
        ("unknown field", enc(&unknown_field)),
        ("trailing bytes", trailing),
        ("31-byte capability", enc(&short_cap)),
        ("version 2", enc(&v2)),
        ("empty blob", enc(&empty)),
        ("not CBOR", b"{\"v\":1}".to_vec()),
    ] {
        let r = call(a, Method::POST, "/mbx/v1/put", body).await;
        assert_eq!(
            (r.status, r.error().as_str()),
            (400, "bad_request"),
            "{what}"
        );
    }

    let bad_targets = [
        ("http gateway", "http://push.example.com/", 64),
        ("userinfo", "https://user@push.example.com/", 64),
        ("fragment", "https://push.example.com/#x", 64),
        ("short handle", "https://push.example.com/", 48),
        ("long handle", "https://push.example.com/", 1025),
    ];
    for (what, url, len) in bad_targets {
        let target = map(vec![
            ("gateway", Value::Text(url.into())),
            ("handle", b(&vec![7u8; len])),
        ]);
        let r = post(
            a,
            "push",
            &map(vec![("v", u(1)), ("rcap", b(&rcap)), ("target", target)]),
        )
        .await;
        assert_eq!(
            (r.status, r.error().as_str()),
            (400, "bad_request"),
            "{what}"
        );
    }
    assert_eq!(
        items(&post(a, "get", &get_req(&rcap, 0)).await).expect("mailbox"),
        vec![]
    );
    server.shutdown().await;
}

#[tokio::test]
async fn a_push_target_is_set_and_removed_with_the_read_capability() {
    let (server, _clock) = start(Limits::default()).await;
    let a = server.addr();
    let (rcap, wcap) = caps(7);
    let target = map(vec![
        ("gateway", Value::Text("https://push.example.com/".into())),
        ("handle", b(&[9u8; 81])),
    ]);
    let body = create_body(&rcap, &wcap, vec![("push", target.clone())]);
    assert_eq!(
        post(a, "create", &create_req(a, &body).await).await.status,
        200
    );
    let set = map(vec![("v", u(1)), ("rcap", b(&rcap)), ("target", target)]);
    assert_eq!(post(a, "push", &set).await.status, 200);
    let clear = map(vec![
        ("v", u(1)),
        ("rcap", b(&rcap)),
        ("target", Value::Null),
    ]);
    assert_eq!(post(a, "push", &clear).await.status, 200);
    server.shutdown().await;
}

#[tokio::test]
async fn quotas_refuse_a_full_mailbox_an_oversized_blob_and_a_full_server() {
    let limits = Limits {
        box_blobs: 2,
        box_bytes: 1000,
        blob_max: 600,
        store_bytes: 1300,
        ..Limits::default()
    };
    let (server, _clock) = start(limits).await;
    let a = server.addr();
    let (_, w1) = new_box(a, 8).await;
    let (_, w2) = new_box(a, 9).await;
    let (_, w3) = new_box(a, 10).await;

    let r = post(a, "put", &put_req(&w1, &[1u8; 601])).await;
    assert_eq!((r.status, r.error().as_str()), (413, "too_large"));
    assert_eq!(post(a, "put", &put_req(&w1, &[1u8; 100])).await.status, 200);
    assert_eq!(post(a, "put", &put_req(&w1, &[1u8; 100])).await.status, 200);
    let r = post(a, "put", &put_req(&w1, &[1u8; 10])).await;
    assert_eq!((r.status, r.error().as_str()), (507, "quota"), "blob count");

    assert_eq!(post(a, "put", &put_req(&w2, &[2u8; 600])).await.status, 200);
    let r = post(a, "put", &put_req(&w2, &[2u8; 500])).await;
    assert_eq!(
        (r.status, r.error().as_str()),
        (507, "quota"),
        "mailbox bytes"
    );

    // 800 bytes are stored; 600 more would pass the 1300-byte storage threshold.
    let r = post(a, "put", &put_req(&w3, &[3u8; 600])).await;
    assert_eq!((r.status, r.error().as_str()), (503, "busy"));

    // A body over the cap is refused before it is read in full.
    let huge = call(a, Method::POST, "/mbx/v1/put", vec![0u8; 600 + 257 + 16]).await;
    assert_eq!((huge.status, huge.error().as_str()), (413, "too_large"));
    server.shutdown().await;
}

#[tokio::test]
async fn rate_limits_answer_429_with_retry_after() {
    let limits = Limits {
        create_per_min: 2,
        put_per_box_min: 3,
        get_per_prefix_min: 5,
        ..Limits::default()
    };
    let (server, clock) = start(limits).await;
    let a = server.addr();
    let (rcap, wcap) = new_box(a, 11).await;
    new_box(a, 12).await;
    let (r3, w3) = caps(13);
    let third = create_req(a, &create_body(&r3, &w3, vec![])).await;
    let r = post(a, "create", &third).await;
    assert_eq!((r.status, r.error().as_str()), (429, "rate_limited"));
    let secs: u64 = r
        .retry_after
        .expect("Retry-After")
        .parse()
        .expect("seconds");
    assert!((1..=60).contains(&secs));

    for _ in 0..3 {
        assert_eq!(post(a, "put", &put_req(&wcap, b"x")).await.status, 200);
    }
    let r = post(a, "put", &put_req(&wcap, b"x")).await;
    assert_eq!((r.status, r.error().as_str()), (429, "rate_limited"));

    for _ in 0..5 {
        assert_eq!(post(a, "get", &get_req(&rcap, 0)).await.status, 200);
    }
    assert_eq!(post(a, "get", &get_req(&rcap, 0)).await.status, 429);

    clock.advance(60);
    assert_eq!(
        post(a, "put", &put_req(&wcap, b"x")).await.status,
        200,
        "the window resets"
    );
    server.shutdown().await;
}

/// Behind the front on port 443 every connection comes from `127.0.0.1`. The PROXY header gives each client its own
/// per-address limits (D-161), so one client cannot use them up for everyone; a connection without a valid header is
/// closed before anything is read.
#[tokio::test]
async fn behind_the_front_each_client_keeps_its_own_limits() {
    let server = Server::start(Config {
        limits: Limits {
            get_per_prefix_min: 2,
            ..Limits::default()
        },
        clock: Arc::new(ManualClock::new(T0)),
        proxy_protocol: true,
        ..Config::default()
    })
    .await
    .expect("start");
    let a = server.addr();
    let from = |src: &str| proxy::header(src.parse().expect("address"), a);
    let alice = from("203.0.113.10:40000");
    let bob = from("198.51.100.20:40001");
    let get_from = |pre: Vec<u8>| async move {
        let body = enc(&get_req(&[9; 32], 0));
        call_after(a, &pre, Method::POST, "/mbx/v1/get", body)
            .await
            .map(|r| r.status)
    };
    assert_eq!(get_from(alice.clone()).await, Some(200));
    assert_eq!(get_from(alice.clone()).await, Some(200));
    assert_eq!(
        get_from(alice.clone()).await,
        Some(429),
        "alice used up her window"
    );
    // Another port of the same /24 is the same client for the limits (§4.7)
    assert_eq!(get_from(from("203.0.113.11:50000")).await, Some(429));
    assert_eq!(
        get_from(bob).await,
        Some(200),
        "bob has a window of his own"
    );

    // No header, version 1's text form, UDP instead of TCP: closed without an answer
    assert_eq!(get_from(Vec::new()).await, None);
    assert_eq!(
        get_from(b"PROXY TCP4 203.0.113.30 203.0.113.1 4000 443\r\n".to_vec()).await,
        None
    );
    let mut udp = from("203.0.113.40:4000");
    udp[13] = 0x12;
    assert_eq!(get_from(udp).await, None);
    server.shutdown().await;
}

#[tokio::test]
async fn blobs_expire_after_their_day_and_unread_mailboxes_are_deleted() {
    let (server, clock) = start(Limits::default()).await;
    let a = server.addr();
    let (rcap, wcap) = new_box(a, 14).await;
    let (idle_r, idle_w) = new_box(a, 15).await;
    assert_eq!(post(a, "put", &put_req(&wcap, b"old")).await.status, 200);

    // Day 31 after the write: past `exp_day`, the blob is no longer served, even before the sweep runs.
    clock.advance(31 * 86_400);
    assert_eq!(
        items(&post(a, "get", &get_req(&rcap, 0)).await).expect("mailbox"),
        vec![]
    );
    let (blobs, boxes) = server.gc().expect("gc");
    assert_eq!((blobs, boxes), (1, 0));

    // 61 days without a read: the idle mailbox goes; the one read above stays.
    clock.advance(30 * 86_400);
    let (_, boxes) = server.gc().expect("gc");
    assert_eq!(boxes, 1);
    assert!(items(&post(a, "get", &get_req(&idle_r, 0)).await).is_none());
    let r = post(a, "put", &put_req(&idle_w, b"x")).await;
    assert_eq!(r.status, 404);
    assert!(items(&post(a, "get", &get_req(&rcap, 0)).await).is_some());
    server.shutdown().await;
}

/// The owner's ceiling (D-160): an undelivered blob lives at most 30 days. The worst case is a blob written in the
/// first second of a day: it is served until 30 days less a second have passed, and gone at 30 days exactly, both from
/// reads and from the store.
#[tokio::test]
async fn an_unfetched_blob_is_gone_thirty_days_after_it_was_written() {
    // A configuration that asks for longer gets the ceiling.
    let (server, clock) = start(Limits {
        ttl_days: 90,
        ..Limits::default()
    })
    .await;
    let a = server.addr();
    let info = call(a, Method::GET, "/mbx/v1/info", vec![]).await.value();
    assert_eq!(get_u(get(&info, "limits").expect("limits"), "ttl_days"), 30);
    let (rcap, wcap) = new_box(a, 40).await;
    // To the first second of the next day.
    clock.advance(86_400 - T0 % 86_400);
    assert_eq!(post(a, "put", &put_req(&wcap, b"unread")).await.status, 200);

    clock.advance(30 * 86_400 - 1);
    assert_eq!(server.gc().expect("gc").0, 0);
    assert_eq!(
        items(&post(a, "get", &get_req(&rcap, 0)).await).expect("mailbox"),
        vec![(1, b"unread".to_vec())],
        "still kept one second before 30 days"
    );
    clock.advance(1);
    assert_eq!(
        items(&post(a, "get", &get_req(&rcap, 0)).await).expect("mailbox"),
        vec![],
        "not served at 30 days"
    );
    assert_eq!(server.gc().expect("gc").0, 1, "deleted from the store");
    server.shutdown().await;
}

#[tokio::test]
async fn a_long_poll_returns_as_soon_as_a_blob_arrives() {
    let (server, _clock) = start(Limits::default()).await;
    let a = server.addr();
    let (rcap, wcap) = new_box(a, 16).await;

    let started = Instant::now();
    let poll = tokio::spawn(async move { post(a, "get", &get_req(&rcap, 10)).await });
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert!(!poll.is_finished(), "an empty mailbox holds the poll");
    assert_eq!(
        post(a, "put", &put_req(&wcap, b"wake up")).await.status,
        200
    );
    let got = items(&poll.await.expect("poll")).expect("mailbox");
    assert_eq!(got, vec![(1, b"wake up".to_vec())]);
    assert!(
        started.elapsed() < Duration::from_secs(5),
        "{:?}",
        started.elapsed()
    );

    // With nothing arriving, the poll ends after `wait` with an empty answer.
    let (empty_r, _) = new_box(a, 17).await;
    let started = Instant::now();
    assert_eq!(
        items(&post(a, "get", &get_req(&empty_r, 1)).await).expect("mailbox"),
        vec![]
    );
    assert!(started.elapsed() >= Duration::from_millis(900));
    server.shutdown().await;
}

#[tokio::test]
async fn concurrent_long_polls_per_address_are_capped() {
    let limits = Limits {
        polls_per_prefix: 1,
        ..Limits::default()
    };
    let (server, _clock) = start(limits).await;
    let a = server.addr();
    let (rcap, _) = new_box(a, 18).await;
    let first = tokio::spawn(async move { post(a, "get", &get_req(&rcap, 2)).await });
    tokio::time::sleep(Duration::from_millis(300)).await;
    let r = post(a, "get", &get_req(&rcap, 2)).await;
    assert_eq!((r.status, r.error().as_str()), (429, "rate_limited"));
    assert_eq!(first.await.expect("poll").status, 200);
    // The slot is free again once the first poll ended.
    assert_eq!(post(a, "get", &get_req(&rcap, 0)).await.status, 200);
    server.shutdown().await;
}

#[tokio::test]
async fn one_get_reads_several_mailboxes_and_marks_the_missing_ones_gone() {
    let limits = Limits {
        get_max: 3,
        ..Limits::default()
    };
    let (server, _clock) = start(limits).await;
    let a = server.addr();
    let (r1, w1) = new_box(a, 19).await;
    let (r2, w2) = new_box(a, 20).await;
    for _ in 0..2 {
        assert_eq!(post(a, "put", &put_req(&w1, b"one")).await.status, 200);
        assert_eq!(post(a, "put", &put_req(&w2, b"two")).await.status, 200);
    }
    let req = map(vec![
        ("v", u(1)),
        (
            "boxes",
            Value::Array(vec![
                map(vec![("rcap", b(&r1))]),
                map(vec![("rcap", b(&[0x42; 32]))]),
                map(vec![("rcap", b(&r2))]),
            ]),
        ),
    ]);
    let resp: antenna_server::wire::GetResp =
        antenna_proto::from_cbor(&post(a, "get", &req).await.body).expect("get-resp");
    use antenna_server::wire::BoxResp;
    match &resp.boxes[..] {
        [
            BoxResp::Items {
                i: 0,
                items: one,
                more: false,
                ..
            },
            BoxResp::Gone { i: 1, gone: true },
            BoxResp::Items {
                i: 2,
                items: two,
                more: true,
                ..
            },
        ] => {
            assert_eq!(one.len(), 2);
            assert_eq!(two.len(), 1, "the response holds at most get_max blobs");
        }
        other => panic!("{other:?}"),
    }

    let too_many: Vec<Value> = (0..65).map(|_| map(vec![("rcap", b(&r1))])).collect();
    let r = post(
        a,
        "get",
        &map(vec![("v", u(1)), ("boxes", Value::Array(too_many))]),
    )
    .await;
    assert_eq!((r.status, r.error().as_str()), (400, "bad_request"));
    let r = post(
        a,
        "get",
        &map(vec![("v", u(1)), ("boxes", Value::Array(vec![]))]),
    )
    .await;
    assert_eq!((r.status, r.error().as_str()), (400, "bad_request"));
    server.shutdown().await;
}

#[tokio::test]
async fn unknown_paths_and_methods_are_refused() {
    let (server, _clock) = start(Limits::default()).await;
    let a = server.addr();
    let r = call(a, Method::GET, "/mbx/v2/info", Vec::new()).await;
    assert_eq!((r.status, r.error().as_str()), (404, "not_found"));
    let r = call(a, Method::GET, "/mbx/v1/put", Vec::new()).await;
    assert_eq!((r.status, r.error().as_str()), (405, "method_not_allowed"));
    server.shutdown().await;
}

#[tokio::test]
async fn the_server_refuses_to_listen_beyond_loopback() {
    for (listen, relay) in [
        ("0.0.0.0:0", None),
        ("127.0.0.1:0", Some("0.0.0.0:0")),
        ("[::]:0", None),
    ] {
        let config = Config {
            listen: listen.parse().expect("addr"),
            relay: relay.map(|r| r.parse().expect("addr")),
            ..Config::default()
        };
        let err = Server::start(config).await.err().expect("refused");
        assert_eq!(err.code, "bad_request", "{listen} {relay:?}");
        assert!(err.message.contains("loopback"), "{}", err.message);
    }
}

#[tokio::test]
async fn the_relay_role_runs_beside_the_mailbox_and_is_announced() {
    let server = Server::start(Config {
        relay: Some("127.0.0.1:0".parse().expect("addr")),
        ..Config::default()
    })
    .await
    .expect("start");
    let relay = server.relay_url().expect("relay URL").to_owned();
    let info: antenna_server::wire::ServerInfo = antenna_proto::from_cbor(
        &call(server.addr(), Method::GET, "/mbx/v1/info", Vec::new())
            .await
            .body,
    )
    .expect("server-info");
    assert_eq!(
        info.roles,
        vec!["mailbox".to_owned(), "quiet".to_owned(), "relay".to_owned()]
    );
    assert_eq!(info.relay.as_deref(), Some(relay.as_str()));
    let relay_addr = relay
        .trim_start_matches("http://")
        .parse()
        .expect("relay addr");
    let probe = call(relay_addr, Method::GET, "/generate_204", Vec::new()).await;
    assert_eq!(probe.status, 204, "iroh-relay's net_report probe");
    server.shutdown().await;
}
