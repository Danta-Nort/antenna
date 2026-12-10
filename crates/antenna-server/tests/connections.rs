// SPDX-License-Identifier: AGPL-3.0-only
//! Connections: no client can hold the server's connection slots from everyone else (MAILBOX §4.7, §15.1). Each
//! phase of a request is bounded in time, and one address prefix holds at most its share of the slots.

mod common;

use std::net::SocketAddr;
use std::time::Duration;

use antenna_server::http::Connections;
use antenna_server::limits::Limits;
use antenna_server::{Config, Server, pow, proxy};
use ciborium::Value;
use common::{b, call_after, caps, create_body, enc, get, get_req, get_u, items, map, put_req, u};
use hyper::Method;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;
use tokio::time::Instant;

/// The headers of a `put` whose body never comes.
const STALLED_PUT: &[u8] =
    b"POST /mbx/v1/put HTTP/1.1\r\nhost: x\r\ncontent-type: application/cbor\r\ncontent-length: 90000\r\n\r\n";

fn from(addr: SocketAddr, src: &str) -> Vec<u8> {
    proxy::header(src.parse().expect("address"), addr)
}

async fn info(addr: SocketAddr, preamble: Vec<u8>) -> Option<u16> {
    call_after(addr, &preamble, Method::GET, "/mbx/v1/info", vec![])
        .await
        .map(|r| r.status)
}

/// Connections the server still holds open: a closed one reads as the end of the stream or an error.
fn still_open(conns: &[TcpStream]) -> usize {
    conns
        .iter()
        .filter(|s| {
            let mut b = [0u8; 1];
            matches!(s.try_read(&mut b), Err(e) if e.kind() == std::io::ErrorKind::WouldBlock)
        })
        .count()
}

/// The test holds 1024 client sockets and the server's 1024 in one process: it needs more open files than macOS
/// gives a process by default (256). Raise the soft limit up to the hard one; fail with what to do if that is too low.
fn enough_open_files() {
    #[cfg(unix)]
    {
        const NEEDED: u64 = 2300;
        use rustix::process::{Resource, Rlimit, getrlimit, setrlimit};
        let now = getrlimit(Resource::Nofile);
        let want = match now.maximum {
            Some(max) => max.min(8192),
            None => 8192,
        };
        if now.current.is_some_and(|c| c < want) {
            let _ = setrlimit(
                Resource::Nofile,
                Rlimit {
                    current: Some(want),
                    maximum: now.maximum,
                },
            );
        }
        let got = getrlimit(Resource::Nofile).current;
        assert!(
            got.is_none_or(|c| c >= NEEDED),
            "this test needs {NEEDED} open files and the hard limit allows {got:?}: raise it (`ulimit -Hn`)"
        );
    }
}

/// The server serves at most 1024 connections at once. One client (one address behind the front) opens all of them
/// with the headers of a `put` and never sends the body: every other user must still be answered, and the client
/// keeps no more than its prefix's share of the slots.
#[tokio::test]
async fn one_client_with_stalled_requests_does_not_lock_everyone_out() {
    enough_open_files();
    let server = Server::start(Config {
        proxy_protocol: true,
        ..Config::default()
    })
    .await
    .expect("start");
    let a = server.addr();
    assert_eq!(info(a, from(a, "198.51.100.20:40000")).await, Some(200));

    let mut held = Vec::new();
    for port in 0..1024u16 {
        let mut s = TcpStream::connect(a).await.expect("connect");
        let mut bytes = from(a, &format!("203.0.113.7:{}", 20_000 + port));
        bytes.extend_from_slice(STALLED_PUT);
        // The server may already have closed a connection over the client's share
        let _ = s.write_all(&bytes).await;
        held.push(s);
    }
    let answered = tokio::time::timeout(
        Duration::from_secs(10),
        info(a, from(a, "198.51.100.20:40001")),
    )
    .await;
    tokio::time::sleep(Duration::from_millis(500)).await;
    let open = still_open(&held);
    drop(held);
    assert_eq!(
        answered,
        Ok(Some(200)),
        "one client holding {open} connections with request bodies that never arrive locked every other client out"
    );
    assert!(open <= 64, "one client kept {open} connections open");
    server.shutdown().await;
}

/// Time limits short enough for a test; the defaults are 10 s for headers and 10 s plus the body's cap at 4 KiB/s.
fn short() -> Connections {
    Connections {
        headers: Duration::from_secs(1),
        body_base: Duration::from_secs(1),
        body_rate: 1_000_000,
        ..Connections::default()
    }
}

/// Everything the server sends on `s` until it closes the connection, and how long that took.
async fn until_closed(s: &mut TcpStream) -> (Vec<u8>, Duration) {
    let started = Instant::now();
    let mut got = Vec::new();
    let read = tokio::time::timeout(Duration::from_secs(10), s.read_to_end(&mut got)).await;
    assert!(
        read.is_ok(),
        "the connection stayed open: {:?}",
        String::from_utf8_lossy(&got)
    );
    (got, started.elapsed())
}

/// A request whose body stops coming gets `408 timeout` once its deadline passes, and the connection is closed: the
/// client cannot keep the slot by sending the rest later, or never.
#[tokio::test]
async fn a_body_that_stops_coming_gets_408_and_the_connection_closes() {
    let server = Server::start(Config {
        connections: short(),
        ..Config::default()
    })
    .await
    .expect("start");
    let mut s = TcpStream::connect(server.addr()).await.expect("connect");
    s.write_all(STALLED_PUT).await.expect("headers");
    s.write_all(&[0u8; 1000]).await.expect("a part of the body");
    let (got, took) = until_closed(&mut s).await;
    let text = String::from_utf8_lossy(&got);
    assert!(text.starts_with("HTTP/1.1 408"), "{text:?}");
    assert!(text.contains("timeout"), "{text:?}");
    // The deadline of a `put`: 1 s plus its cap (about 98 KB) at 1 MB/s
    assert!(
        took >= Duration::from_millis(900) && took < Duration::from_secs(4),
        "{took:?}"
    );
    server.shutdown().await;
}

/// A kept-alive connection with no next request is closed after the header time: an idle connection is not a way to
/// hold a slot either.
#[tokio::test]
async fn an_idle_kept_alive_connection_is_closed() {
    let server = Server::start(Config {
        connections: short(),
        ..Config::default()
    })
    .await
    .expect("start");
    let mut s = TcpStream::connect(server.addr()).await.expect("connect");
    s.write_all(b"GET /mbx/v1/info HTTP/1.1\r\nhost: x\r\n\r\n")
        .await
        .expect("request");
    let (got, took) = until_closed(&mut s).await;
    let text = String::from_utf8_lossy(&got);
    assert!(text.starts_with("HTTP/1.1 200"), "{text:?}");
    assert!(!text.contains("connection: close"), "kept alive: {text:?}");
    assert!(
        took >= Duration::from_millis(900) && took < Duration::from_secs(4),
        "{took:?}"
    );
    server.shutdown().await;
}

async fn post_from(addr: SocketAddr, src: &str, op: &str, v: &Value) -> Option<common::Reply> {
    call_after(
        addr,
        &from(addr, src),
        Method::POST,
        &format!("/mbx/v1/{op}"),
        enc(v),
    )
    .await
}

/// A mailbox created from `src` behind the front.
async fn new_box_from(addr: SocketAddr, src: &str, seed: u8) -> ([u8; 32], [u8; 32]) {
    let info = call_after(addr, &from(addr, src), Method::GET, "/mbx/v1/info", vec![])
        .await
        .expect("info")
        .value();
    let p = get(&info, "pow").expect("pow").clone();
    let ch = match get(&p, "challenge") {
        Some(Value::Bytes(c)) => <[u8; 32]>::try_from(c.as_slice()).expect("32 bytes"),
        other => panic!("challenge: {other:?}"),
    };
    let (rcap, wcap) = caps(seed);
    let body = create_body(&rcap, &wcap, vec![]);
    let nonce = pow::solve(&ch, &body, get_u(&p, "bits") as u32);
    let req = map(vec![
        ("req", b(&body)),
        ("pow", map(vec![("challenge", b(&ch)), ("nonce", u(nonce))])),
    ]);
    let r = post_from(addr, src, "create", &req).await.expect("create");
    assert_eq!(r.status, 200, "create: {:?}", r.value());
    (rcap, wcap)
}

/// A family behind one carrier NAT shares a prefix with whoever else is on it. A client of that prefix that fills the
/// prefix's share with stalled bodies shuts the others out only until the body deadline; then a long poll from the
/// same prefix works, and it is not cut by that deadline or by the header time: it waits as long as it asked.
#[tokio::test]
async fn a_long_poll_from_the_same_prefix_works_once_stalled_requests_are_cut() {
    let server = Server::start(Config {
        proxy_protocol: true,
        connections: Connections {
            per_prefix: 4,
            ..short()
        },
        ..Config::default()
    })
    .await
    .expect("start");
    let a = server.addr();
    let (rcap, wcap) = new_box_from(a, "203.0.113.8:40000", 1).await;
    let (empty_r, _) = new_box_from(a, "203.0.113.8:40001", 2).await;

    let mut stalled = Vec::new();
    for port in 0..4u16 {
        let mut s = TcpStream::connect(a).await.expect("connect");
        let mut bytes = from(a, &format!("203.0.113.7:{}", 30_000 + port));
        bytes.extend_from_slice(STALLED_PUT);
        s.write_all(&bytes).await.expect("headers");
        stalled.push(s);
    }
    tokio::time::sleep(Duration::from_millis(200)).await;
    assert_eq!(
        info(a, from(a, "203.0.113.8:40002")).await,
        None,
        "the prefix's share is full"
    );
    assert_eq!(
        info(a, from(a, "198.51.100.20:40000")).await,
        Some(200),
        "another network is not affected"
    );
    for s in &mut stalled {
        let (got, _) = until_closed(s).await;
        assert!(String::from_utf8_lossy(&got).starts_with("HTTP/1.1 408"));
    }

    // Two long polls of 3 s, three times the body deadline and the header time
    let started = Instant::now();
    let poll =
        tokio::spawn(
            async move { post_from(a, "203.0.113.8:40003", "get", &get_req(&rcap, 3)).await },
        );
    let empty = tokio::spawn(async move {
        post_from(a, "203.0.113.9:40004", "get", &get_req(&empty_r, 3)).await
    });
    tokio::time::sleep(Duration::from_secs(2)).await;
    let put = post_from(a, "203.0.113.10:40005", "put", &put_req(&wcap, b"wake up"))
        .await
        .expect("put");
    assert_eq!(put.status, 200);
    let got = poll.await.expect("poll").expect("the poll was answered");
    assert_eq!(
        items(&got).expect("mailbox"),
        vec![(1, b"wake up".to_vec())]
    );
    assert!(started.elapsed() >= Duration::from_secs(2));
    let none = empty
        .await
        .expect("poll")
        .expect("the empty poll was answered");
    assert_eq!(items(&none).expect("mailbox"), vec![]);
    assert!(
        started.elapsed() >= Duration::from_millis(2900),
        "{:?}",
        started.elapsed()
    );
    server.shutdown().await;
}

/// The cap on concurrent long polls counts a prefix, not one address: a client cannot spread over the addresses of
/// its network to hold more.
#[tokio::test]
async fn concurrent_long_polls_are_capped_per_prefix() {
    let server = Server::start(Config {
        proxy_protocol: true,
        limits: Limits {
            polls_per_prefix: 1,
            ..Limits::default()
        },
        ..Config::default()
    })
    .await
    .expect("start");
    let a = server.addr();
    let (rcap, _) = new_box_from(a, "203.0.113.8:40000", 3).await;
    let first =
        tokio::spawn(
            async move { post_from(a, "203.0.113.8:40001", "get", &get_req(&rcap, 2)).await },
        );
    tokio::time::sleep(Duration::from_millis(300)).await;
    let r = post_from(a, "203.0.113.99:40002", "get", &get_req(&rcap, 2))
        .await
        .expect("answer");
    assert_eq!((r.status, r.error().as_str()), (429, "rate_limited"));
    let other = post_from(a, "198.51.100.20:40003", "get", &get_req(&rcap, 0))
        .await
        .expect("answer");
    assert_eq!(other.status, 200, "another network polls on its own share");
    assert_eq!(first.await.expect("poll").expect("answer").status, 200);
    server.shutdown().await;
}
