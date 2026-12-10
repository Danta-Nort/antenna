// SPDX-License-Identifier: AGPL-3.0-only
//! A minimal HTTP/1.1 client and CBOR helpers for the mailbox API tests.

#![allow(
    dead_code,
    reason = "each test file uses a different part of the helpers"
)]

pub mod apns;
pub mod up;

use std::net::SocketAddr;
use std::sync::Arc;

use antenna_server::limits::{Limits, ManualClock};
use antenna_server::{Config, Server, pow};
use ciborium::Value;
use http_body_util::{BodyExt, Full};
use hyper::body::Bytes;
use hyper::{Method, Request};
use hyper_util::rt::TokioIo;

/// The start of the manual clock in the tests.
pub const T0: u64 = 1_800_000_000;

/// A server answer.
#[derive(Debug)]
pub struct Reply {
    pub status: u16,
    pub body: Vec<u8>,
    pub retry_after: Option<String>,
}

impl Reply {
    /// The decoded CBOR body.
    pub fn value(&self) -> Value {
        ciborium::from_reader(self.body.as_slice()).expect("CBOR body")
    }

    /// The `error` code of an error answer.
    pub fn error(&self) -> String {
        match get(&self.value(), "error") {
            Some(Value::Text(t)) => t.clone(),
            other => panic!("no error code in {other:?} (status {})", self.status),
        }
    }
}

/// One request over a fresh connection.
pub async fn call(addr: SocketAddr, method: Method, path: &str, body: Vec<u8>) -> Reply {
    let stream = tokio::net::TcpStream::connect(addr).await.expect("connect");
    let (mut send, conn) = hyper::client::conn::http1::handshake(TokioIo::new(stream))
        .await
        .expect("handshake");
    tokio::spawn(conn);
    let req = Request::builder()
        .method(method)
        .uri(path)
        .header("host", addr.to_string())
        .header("content-type", "application/cbor")
        .body(Full::new(Bytes::from(body)))
        .expect("request");
    let resp = send.send_request(req).await.expect("response");
    let status = resp.status().as_u16();
    let retry_after = resp
        .headers()
        .get("retry-after")
        .map(|v| v.to_str().unwrap_or_default().to_owned());
    let body = resp
        .into_body()
        .collect()
        .await
        .expect("body")
        .to_bytes()
        .to_vec();
    Reply {
        status,
        body,
        retry_after,
    }
}

/// One request over a fresh connection that first sends `preamble` (a PROXY header, D-161): `None` when the server
/// closes the connection without an answer.
pub async fn call_after(
    addr: SocketAddr,
    preamble: &[u8],
    method: Method,
    path: &str,
    body: Vec<u8>,
) -> Option<Reply> {
    use tokio::io::AsyncWriteExt;
    let mut stream = tokio::net::TcpStream::connect(addr).await.ok()?;
    stream.write_all(preamble).await.ok()?;
    let (mut send, conn) = hyper::client::conn::http1::handshake(TokioIo::new(stream))
        .await
        .ok()?;
    tokio::spawn(conn);
    let req = Request::builder()
        .method(method)
        .uri(path)
        .header("host", addr.to_string())
        .body(Full::new(Bytes::from(body)))
        .ok()?;
    let resp = send.send_request(req).await.ok()?;
    let status = resp.status().as_u16();
    let body = resp.into_body().collect().await.ok()?.to_bytes().to_vec();
    Some(Reply {
        status,
        body,
        retry_after: None,
    })
}

/// POST a CBOR value to `/mbx/v1/<op>`.
pub async fn post(addr: SocketAddr, op: &str, v: &Value) -> Reply {
    call(addr, Method::POST, &format!("/mbx/v1/{op}"), enc(v)).await
}

/// CBOR bytes of a value.
pub fn enc(v: &Value) -> Vec<u8> {
    let mut out = Vec::new();
    ciborium::into_writer(v, &mut out).expect("encode");
    out
}

/// A CBOR map from string keys.
pub fn map(pairs: Vec<(&str, Value)>) -> Value {
    Value::Map(
        pairs
            .into_iter()
            .map(|(k, v)| (Value::Text(k.into()), v))
            .collect(),
    )
}

/// A CBOR byte string.
pub fn b(bytes: &[u8]) -> Value {
    Value::Bytes(bytes.to_vec())
}

/// A CBOR unsigned integer.
pub fn u(n: u64) -> Value {
    Value::Integer(n.into())
}

/// A field of a CBOR map.
pub fn get<'a>(v: &'a Value, key: &str) -> Option<&'a Value> {
    match v {
        Value::Map(m) => m
            .iter()
            .find(|(k, _)| matches!(k, Value::Text(t) if t == key))
            .map(|(_, v)| v),
        _ => None,
    }
}

/// A field as an unsigned integer.
pub fn get_u(v: &Value, key: &str) -> u64 {
    match get(v, key) {
        Some(Value::Integer(i)) => u64::try_from(*i).expect("unsigned"),
        other => panic!("{key}: {other:?}"),
    }
}

/// A fresh mailbox's capabilities: (rcap, wcap).
pub fn caps(seed: u8) -> ([u8; 32], [u8; 32]) {
    let mut r = [0u8; 32];
    let mut w = [0u8; 32];
    for (i, (x, y)) in r.iter_mut().zip(w.iter_mut()).enumerate() {
        *x = seed.wrapping_mul(31).wrapping_add(i as u8);
        *y = seed
            .wrapping_mul(17)
            .wrapping_add(0x80)
            .wrapping_add(i as u8);
    }
    (r, w)
}

/// The current proof-of-work challenge and difficulty from `info`.
pub async fn challenge(addr: SocketAddr) -> ([u8; 32], u32) {
    let info = call(addr, Method::GET, "/mbx/v1/info", Vec::new())
        .await
        .value();
    let p = get(&info, "pow").expect("pow").clone();
    let ch = match get(&p, "challenge") {
        Some(Value::Bytes(c)) => <[u8; 32]>::try_from(c.as_slice()).expect("32 bytes"),
        other => panic!("challenge: {other:?}"),
    };
    (ch, get_u(&p, "bits") as u32)
}

/// The `create-body` bytes for these capabilities.
pub fn create_body(rcap: &[u8; 32], wcap: &[u8; 32], extra: Vec<(&str, Value)>) -> Vec<u8> {
    let mut fields = vec![
        ("v", u(1)),
        ("rid", b(&pow::read_id(rcap))),
        ("wid", b(&pow::write_id(wcap))),
    ];
    fields.extend(extra);
    enc(&map(fields))
}

/// A `create-req` with a solved proof for `req`.
pub async fn create_req(addr: SocketAddr, req: &[u8]) -> Value {
    let (ch, bits) = challenge(addr).await;
    let nonce = pow::solve(&ch, req, bits);
    map(vec![
        ("req", b(req)),
        ("pow", map(vec![("challenge", b(&ch)), ("nonce", u(nonce))])),
    ])
}

/// Creates a mailbox and returns its capabilities.
pub async fn new_box(addr: SocketAddr, seed: u8) -> ([u8; 32], [u8; 32]) {
    let (rcap, wcap) = caps(seed);
    let req = create_req(addr, &create_body(&rcap, &wcap, vec![])).await;
    let r = post(addr, "create", &req).await;
    assert_eq!(r.status, 200, "create: {:?}", r.value());
    (rcap, wcap)
}

/// A `put-req`.
pub fn put_req(wcap: &[u8], blob: &[u8]) -> Value {
    map(vec![
        ("v", u(1)),
        ("wcap", b(wcap)),
        ("blob", b(blob)),
        ("notify", Value::Bool(true)),
    ])
}

/// A `get-req` for one mailbox.
pub fn get_req(rcap: &[u8], wait: u64) -> Value {
    map(vec![
        ("v", u(1)),
        ("boxes", Value::Array(vec![map(vec![("rcap", b(rcap))])])),
        ("wait", u(wait)),
    ])
}

/// The `(seq, blob)` items of the first mailbox of a `get` answer; `None` if it is `gone`.
pub fn items(reply: &Reply) -> Option<Vec<(u64, Vec<u8>)>> {
    assert_eq!(reply.status, 200, "get: {:?}", reply.value());
    let v = reply.value();
    let Some(Value::Array(boxes)) = get(&v, "boxes") else {
        panic!("boxes: {v:?}");
    };
    let first = &boxes[0];
    if get(first, "gone").is_some() {
        return None;
    }
    let Some(Value::Array(items)) = get(first, "items") else {
        panic!("items: {first:?}");
    };
    Some(
        items
            .iter()
            .map(|it| {
                let blob = match get(it, "blob") {
                    Some(Value::Bytes(x)) => x.clone(),
                    other => panic!("blob: {other:?}"),
                };
                (get_u(it, "seq"), blob)
            })
            .collect(),
    )
}

/// Starts a server with a manual clock at [`T0`] and these limits.
pub async fn start(limits: Limits) -> (Server, ManualClock) {
    start_with(limits, None).await
}

/// Starts a server with a manual clock, these limits and an optional data directory.
pub async fn start_with(
    limits: Limits,
    data_dir: Option<std::path::PathBuf>,
) -> (Server, ManualClock) {
    let clock = ManualClock::new(T0);
    let server = Server::start(Config {
        data_dir,
        limits,
        clock: Arc::new(clock.clone()),
        ..Config::default()
    })
    .await
    .expect("start");
    (server, clock)
}
