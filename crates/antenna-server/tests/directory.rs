// SPDX-License-Identifier: AGPL-3.0-only
//! The directory API (`docs/DIRECTORY.md`, CONTACTS §7, D-171) against a real server over HTTP: create, lookup,
//! update, delete, the hold period, one record per key, reserved and invalid names, the proof of work, the rate limits
//! and the equal answers for a hit and a miss. The threat each test covers is in DIRECTORY §5.

mod common;

use std::net::SocketAddr;
use std::sync::Arc;
use std::time::{Duration, Instant};

use antenna_proto::directory::{
    self as dir, DeleteRequest, DirInfo, DirRecord, LookupHit, LookupMiss, LookupPow, Pow,
    PutRequest, SignedRecord,
};
use antenna_server::directory::Options;
use antenna_server::limits::{Limits, ManualClock};
use antenna_server::{Config, Server, pow, proxy};
use common::{Reply, T0, call};
use ed25519_dalek::{Signer, SigningKey};
use hyper::Method;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

const DAY: u64 = 86_400;

async fn start_dir() -> (Server, ManualClock) {
    start_dir_in(None).await
}

async fn start_dir_in(data_dir: Option<std::path::PathBuf>) -> (Server, ManualClock) {
    let clock = ManualClock::new(T0);
    let server = Server::start(Config {
        data_dir,
        limits: Limits::default(),
        clock: Arc::new(clock.clone()),
        directory: Some(Options::default()),
        ..Config::default()
    })
    .await
    .expect("start");
    (server, clock)
}

fn key(seed: u8) -> SigningKey {
    SigningKey::from_bytes(&[seed; 32])
}

fn record(sk: &SigningKey, name: &str, seq: u64, created: u64) -> DirRecord {
    DirRecord {
        v: 1,
        name: name.into(),
        endpoint: sk.verifying_key().to_bytes(),
        secret: [0x5a; 32],
        relay: "https://relay.example.com./".into(),
        seq,
        created,
    }
}

/// The `signed-record` bytes of `rec`, signed by `signer` (normally the record's own key).
fn signed(signer: &SigningKey, rec: &DirRecord) -> Vec<u8> {
    let record = rec.encode().expect("record");
    let sig = signer.sign(&dir::record_signing_bytes(&record)).to_bytes();
    SignedRecord { record, sig }.encode().expect("signed")
}

async fn info(a: SocketAddr) -> DirInfo {
    let r = call(a, Method::GET, "/dir/v1/info", vec![]).await;
    assert_eq!(r.status, 200);
    antenna_proto::from_cbor(&r.body).expect("dir-info")
}

/// A solved proof for `req` under the directory's label.
async fn proof(a: SocketAddr, req: &[u8]) -> Pow {
    let i = info(a).await;
    Pow {
        challenge: i.pow.challenge,
        nonce: pow::solve_labeled(pow::DIRECTORY_LABEL, &i.pow.challenge, req, i.pow.bits),
    }
}

async fn put_raw(a: SocketAddr, name: &str, body: Vec<u8>) -> Reply {
    call(a, Method::PUT, &format!("/dir/v1/name/{name}"), body).await
}

/// PUT `signed` under `name`, with a proof of work when `with_pow`.
async fn put(a: SocketAddr, name: &str, signed: Vec<u8>, with_pow: bool) -> Reply {
    let pow = if with_pow {
        Some(proof(a, &signed).await)
    } else {
        None
    };
    let body = PutRequest { req: signed, pow }.encode().expect("put");
    put_raw(a, name, body).await
}

async fn lookup(a: SocketAddr, name: &str) -> Reply {
    call(a, Method::GET, &format!("/dir/v1/name/{name}"), vec![]).await
}

async fn delete(a: SocketAddr, name: &str, signer: &SigningKey, seq: u64) -> Reply {
    let sig = signer
        .sign(&dir::delete_signing_bytes(name, seq))
        .to_bytes();
    let body = DeleteRequest { seq, sig }.encode().expect("delete");
    call(a, Method::DELETE, &format!("/dir/v1/name/{name}"), body).await
}

/// The record a lookup found, after checking the body's size and the signature as a client does.
fn found(r: &Reply) -> DirRecord {
    assert_eq!(r.status, 200, "lookup: {:?}", r.value());
    assert_eq!(r.body.len(), dir::LOOKUP_BODY);
    let hit = LookupHit::decode(&r.body).expect("hit");
    let rec = hit.signed.record().expect("record");
    let key = ed25519_dalek::VerifyingKey::from_bytes(&rec.endpoint).expect("key");
    key.verify_strict(
        &hit.signed.signing_bytes(),
        &ed25519_dalek::Signature::from_bytes(&hit.signed.sig),
    )
    .expect("signature");
    rec
}

fn missing(r: &Reply) {
    assert_eq!(r.status, 404);
    assert_eq!(r.body.len(), dir::LOOKUP_BODY);
    let m: LookupMiss = antenna_proto::from_cbor(&r.body).expect("miss");
    assert_eq!(m.error, "unknown");
}

fn refused(r: &Reply, status: u16, code: &str) {
    assert_eq!((r.status, r.error().as_str()), (status, code), "{r:?}");
}

#[tokio::test]
async fn info_and_the_role_are_announced_and_absent_without_the_role() {
    let (server, _clock) = start_dir().await;
    let a = server.addr();
    let i = info(a).await;
    assert_eq!(i.v, vec![1]);
    assert_eq!(i.pow.bits, pow::MIN_BITS);
    assert_eq!(i.pow.lookup_bits, 16);
    assert_eq!(i.limits.lookups_free_minute, 20);
    assert_eq!(i.limits.lookups_free_hour, 120);
    assert_eq!(i.limits.lookups_max_hour, 600);
    assert_eq!(i.limits.creates_day, 3);
    assert_eq!(i.limits.hold_days, 14);
    let m: antenna_server::wire::ServerInfo =
        antenna_proto::from_cbor(&call(a, Method::GET, "/mbx/v1/info", vec![]).await.body)
            .expect("server-info");
    assert!(m.roles.contains(&"directory".to_owned()));
    server.shutdown().await;

    let (server, _clock) = common::start(Limits::default()).await;
    let r = lookup(server.addr(), "alice_01").await;
    refused(&r, 404, "not_found");
    server.shutdown().await;
}

#[tokio::test]
async fn a_name_is_created_found_updated_and_deleted() {
    let (server, _clock) = start_dir().await;
    let a = server.addr();
    let alice = key(1);
    missing(&lookup(a, "alice_01").await);

    let r = put(
        a,
        "alice_01",
        signed(&alice, &record(&alice, "alice_01", 1, T0)),
        true,
    )
    .await;
    assert_eq!(r.status, 200, "{:?}", r.value());
    let rec = found(&lookup(a, "alice_01").await);
    assert_eq!(rec, record(&alice, "alice_01", 1, T0));
    // Exact match after the client's normalization: `@` and case do not matter, nothing else matches
    assert_eq!(found(&lookup(a, "@Alice_01").await).seq, 1);
    missing(&lookup(a, "alice_0").await);
    missing(&lookup(a, "alice_011").await);

    // An update by the same key with a higher seq needs no proof of work
    let mut moved = record(&alice, "alice_01", 2, T0 + 60);
    moved.relay = "https://relay2.example.com./".into();
    assert_eq!(
        put(a, "alice_01", signed(&alice, &moved), false)
            .await
            .status,
        200
    );
    assert_eq!(found(&lookup(a, "alice_01").await), moved);

    // NEGATIVE: a replayed lower seq, and the same seq again
    let r = put(
        a,
        "alice_01",
        signed(&alice, &record(&alice, "alice_01", 1, T0)),
        true,
    )
    .await;
    refused(&r, 409, "stale");
    let r = put(a, "alice_01", signed(&alice, &moved), false).await;
    refused(&r, 409, "stale");
    assert_eq!(found(&lookup(a, "alice_01").await), moved);

    // A delete needs a higher seq too
    refused(&delete(a, "alice_01", &alice, 2).await, 409, "stale");
    assert_eq!(delete(a, "alice_01", &alice, 3).await.status, 200);
    missing(&lookup(a, "alice_01").await);
    refused(&delete(a, "alice_01", &alice, 4).await, 404, "unknown");
    server.shutdown().await;
}

#[tokio::test]
async fn a_name_belongs_to_its_key_and_is_held_for_it_after_removal() {
    let (server, clock) = start_dir().await;
    let a = server.addr();
    let (alice, mallory) = (key(1), key(2));
    let r = put(
        a,
        "alice_01",
        signed(&alice, &record(&alice, "alice_01", 1, T0)),
        true,
    )
    .await;
    assert_eq!(r.status, 200);

    // NEGATIVE: the name re-pointed by a different key (a valid record of Mallory's own endpoint)
    let r = put(
        a,
        "alice_01",
        signed(&mallory, &record(&mallory, "alice_01", 9, T0)),
        true,
    )
    .await;
    refused(&r, 409, "taken");
    // NEGATIVE: a record for Alice's endpoint signed by another key
    let r = put(
        a,
        "alice_01",
        signed(&mallory, &record(&alice, "alice_01", 9, T0)),
        false,
    )
    .await;
    refused(&r, 403, "bad_signature");
    // NEGATIVE: a delete signed by another key
    refused(
        &delete(a, "alice_01", &mallory, 9).await,
        403,
        "bad_signature",
    );
    assert_eq!(
        found(&lookup(a, "alice_01").await).endpoint,
        alice.verifying_key().to_bytes()
    );

    // Removed: held for Alice's key for 14 days
    assert_eq!(delete(a, "alice_01", &alice, 2).await.status, 200);
    clock.advance(13 * DAY);
    let now = T0 + 13 * DAY;
    let r = put(
        a,
        "alice_01",
        signed(&mallory, &record(&mallory, "alice_01", 1, now)),
        true,
    )
    .await;
    refused(&r, 409, "taken");
    // Alice's key may take it back, with a seq above the deletion's
    let r = put(
        a,
        "alice_01",
        signed(&alice, &record(&alice, "alice_01", 2, now)),
        true,
    )
    .await;
    refused(&r, 409, "stale");
    let r = put(
        a,
        "alice_01",
        signed(&alice, &record(&alice, "alice_01", 3, now)),
        true,
    )
    .await;
    assert_eq!(r.status, 200, "{:?}", r.value());
    assert_eq!(delete(a, "alice_01", &alice, 4).await.status, 200);

    // After the hold the name is free for anyone
    clock.advance(15 * DAY);
    assert_eq!(server.directory_gc().expect("gc"), 1);
    let now = T0 + 28 * DAY;
    let r = put(
        a,
        "alice_01",
        signed(&mallory, &record(&mallory, "alice_01", 1, now)),
        true,
    )
    .await;
    assert_eq!(r.status, 200, "{:?}", r.value());
    server.shutdown().await;
}

#[tokio::test]
async fn one_record_per_key_and_a_new_name_holds_the_old_one() {
    let (server, _clock) = start_dir().await;
    let a = server.addr();
    let (alice, bob) = (key(1), key(3));
    let r = put(
        a,
        "alice_01",
        signed(&alice, &record(&alice, "alice_01", 1, T0)),
        true,
    )
    .await;
    assert_eq!(r.status, 200);
    // A new name for the same key is a creation (proof of work) and replaces the old record
    let r = put(
        a,
        "alice_new",
        signed(&alice, &record(&alice, "alice_new", 2, T0)),
        false,
    )
    .await;
    refused(&r, 403, "pow_required");
    let r = put(
        a,
        "alice_new",
        signed(&alice, &record(&alice, "alice_new", 2, T0)),
        true,
    )
    .await;
    assert_eq!(r.status, 200);
    missing(&lookup(a, "alice_01").await);
    assert_eq!(found(&lookup(a, "alice_new").await).seq, 2);
    // The old name is held for Alice's key
    let r = put(
        a,
        "alice_01",
        signed(&bob, &record(&bob, "alice_01", 1, T0)),
        true,
    )
    .await;
    refused(&r, 409, "taken");
    // An old record of Alice's key cannot bring the old name back: its seq is below the key's last
    let r = put(
        a,
        "alice_01",
        signed(&alice, &record(&alice, "alice_01", 1, T0)),
        true,
    )
    .await;
    refused(&r, 409, "stale");
    server.shutdown().await;
}

#[tokio::test]
async fn reserved_invalid_and_malformed_requests_are_refused() {
    let (server, _clock) = start_dir().await;
    let a = server.addr();
    let alice = key(1);
    for name in [
        "admin",
        "support",
        "antenna_help",
        "abcd",
        "1alice",
        "al__ice",
        "alice_",
    ] {
        let mut rec = record(&alice, "alice_01", 1, T0);
        rec.name = name.into();
        let r = put(a, name, signed_unchecked(&alice, &rec), true).await;
        refused(&r, 400, "bad_request");
        refused(&lookup(a, name).await, 400, "bad_request");
    }
    // The record's name is not the path's
    let r = put(
        a,
        "alice_02",
        signed(&alice, &record(&alice, "alice_01", 1, T0)),
        true,
    )
    .await;
    refused(&r, 400, "bad_request");
    // NEGATIVE: no proof of work on a creation, a proof under the mailbox's label, a replayed proof
    let s = signed(&alice, &record(&alice, "alice_01", 1, T0));
    refused(
        &put(a, "alice_01", s.clone(), false).await,
        403,
        "pow_required",
    );
    let i = info(a).await;
    let mailbox_proof = Pow {
        challenge: i.pow.challenge,
        nonce: pow::solve(&i.pow.challenge, &s, i.pow.bits),
    };
    let body = PutRequest {
        req: s.clone(),
        pow: Some(mailbox_proof),
    }
    .encode()
    .expect("put");
    refused(&put_raw(a, "alice_01", body).await, 403, "pow_invalid");
    // NEGATIVE: a trailing byte after the body, and after the signed record inside it
    let good = PutRequest {
        req: s.clone(),
        pow: Some(proof(a, &s).await),
    };
    let mut body = good.encode().expect("put");
    body.push(0);
    refused(&put_raw(a, "alice_01", body).await, 400, "bad_request");
    let mut inner = s.clone();
    inner.push(0);
    let r = put(a, "alice_01", inner, true).await;
    refused(&r, 400, "bad_request");
    // A record signed too long ago or too far ahead
    let r = put(
        a,
        "alice_01",
        signed(&alice, &record(&alice, "alice_01", 1, T0 - DAY - 1)),
        true,
    )
    .await;
    refused(&r, 400, "bad_request");
    let r = put(
        a,
        "alice_01",
        signed(&alice, &record(&alice, "alice_01", 1, T0 + 601)),
        true,
    )
    .await;
    refused(&r, 400, "bad_request");
    // The well-formed request with the same proof still works (nothing above spent it)
    assert_eq!(
        put_raw(a, "alice_01", good.encode().expect("put"))
            .await
            .status,
        200
    );
    // The same request again is now an update without a higher seq (a proof is spent once: `pow.rs`)
    refused(
        &put_raw(a, "alice_01", good.encode().expect("put")).await,
        409,
        "stale",
    );
    // A body over the cap is refused before it is read
    let r = put_raw(a, "bobby_01", vec![0u8; dir::MAX_PUT_BODY + 1]).await;
    refused(&r, 413, "too_large");
    server.shutdown().await;
}

/// `signed-record` bytes for a record the format would refuse to encode through [`DirRecord::encode`] checks.
fn signed_unchecked(signer: &SigningKey, rec: &DirRecord) -> Vec<u8> {
    let record = antenna_proto::to_cbor(rec).expect("record");
    let sig = signer.sign(&dir::record_signing_bytes(&record)).to_bytes();
    SignedRecord { record, sig }.encode().expect("signed")
}

/// A server whose lookup limits are narrowed for the test (the defaults are 20 a minute and 120 an hour free, 600 an
/// hour at most); the proof's difficulty is the real one.
async fn start_narrow(free_minute: u32, free_hour: u32, max_hour: u32) -> (Server, ManualClock) {
    let clock = ManualClock::new(T0);
    let server = Server::start(Config {
        clock: Arc::new(clock.clone()),
        directory: Some(Options {
            lookups_free_minute: free_minute,
            lookups_free_hour: free_hour,
            lookups_max_hour: max_hour,
            ..Options::default()
        }),
        ..Config::default()
    })
    .await
    .expect("start");
    (server, clock)
}

/// A lookup proof for `name` with this salt, solved under the directory's current challenge.
async fn lookup_proof(a: SocketAddr, name: &str, salt: u8) -> String {
    lookup_proof_as(a, name, salt, pow::LOOKUP_LABEL).await
}

async fn lookup_proof_as(a: SocketAddr, name: &str, salt: u8, label: &[u8]) -> String {
    let i = info(a).await;
    let salt = [salt; dir::LOOKUP_SALT];
    let req = dir::lookup_pow_req(&salt, name);
    let nonce = pow::solve_labeled(label, &i.pow.challenge, &req, i.pow.lookup_bits);
    LookupPow {
        challenge: i.pow.challenge,
        nonce,
        salt,
    }
    .to_header()
    .expect("header")
}

/// GET a name with a lookup proof in its header.
async fn lookup_with(a: SocketAddr, name: &str, proof: &str) -> Reply {
    use http_body_util::{BodyExt, Full};
    use hyper::body::Bytes;
    let stream = tokio::net::TcpStream::connect(a).await.expect("connect");
    let (mut send, conn) =
        hyper::client::conn::http1::handshake(hyper_util::rt::TokioIo::new(stream))
            .await
            .expect("handshake");
    tokio::spawn(conn);
    let req = hyper::Request::builder()
        .method(Method::GET)
        .uri(format!("/dir/v1/name/{name}"))
        .header("host", a.to_string())
        .header(dir::LOOKUP_POW_HEADER, proof)
        .body(Full::new(Bytes::new()))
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

#[tokio::test]
async fn the_default_limits_give_twenty_free_lookups_a_minute() {
    let (server, _clock) = start_dir().await;
    let a = server.addr();
    for _ in 0..20 {
        missing(&lookup(a, "alice_01").await);
    }
    // NEGATIVE: the 21st free lookup in a minute
    refused(&lookup(a, "alice_01").await, 403, "pow_required");
    missing(&lookup_with(a, "alice_01", &lookup_proof(a, "alice_01", 1).await).await);
    server.shutdown().await;
}

#[tokio::test]
async fn free_lookups_then_a_proof_of_work_then_the_ceiling() {
    let (server, clock) = start_narrow(3, 5, 10).await;
    let a = server.addr();
    for _ in 0..3 {
        missing(&lookup(a, "alice_01").await);
    }
    // Past the minute's free lookups: refused without a proof (not counted), answered with one (4)
    refused(&lookup(a, "alice_01").await, 403, "pow_required");
    missing(&lookup_with(a, "alice_01", &lookup_proof(a, "alice_01", 1).await).await);
    // A new minute: the hour's two free lookups left (5, 6), then the hour's free ones are used up
    clock.advance(60);
    missing(&lookup(a, "alice_01").await);
    missing(&lookup(a, "alice_01").await);
    refused(&lookup(a, "alice_01").await, 403, "pow_required");
    // With proofs up to the ceiling (7 to 10), then refused even with a valid proof
    for salt in 2..6 {
        missing(&lookup_with(a, "alice_01", &lookup_proof(a, "alice_01", salt).await).await);
    }
    let r = lookup_with(a, "alice_01", &lookup_proof(a, "alice_01", 9).await).await;
    refused(&r, 429, "rate_limited");
    assert!(r.retry_after.is_some());
    // The next hour starts free again
    clock.advance(3600);
    missing(&lookup(a, "alice_01").await);
    server.shutdown().await;
}

/// The lookup ceiling is shared by everyone behind one prefix, so it counts only lookups that are answered: refusals
/// for want of a valid proof (none, malformed, for another name, spent) cost the sender nothing and do not use it up.
/// Negative control: the ceiling counted before the proof again (the valid lookups got `rate_limited`).
#[tokio::test]
async fn lookups_without_valid_work_do_not_spend_the_ceiling() {
    let (server, _clock) = start_narrow(1, 100, 3).await;
    let a = server.addr();
    missing(&lookup(a, "alice_01").await);
    let spent = lookup_proof(a, "alice_01", 1).await;
    missing(&lookup_with(a, "alice_01", &spent).await);
    let other = lookup_proof(a, "bobby_01", 2).await;
    for _ in 0..10 {
        refused(&lookup(a, "alice_01").await, 403, "pow_required");
        refused(
            &lookup_with(a, "alice_01", "not a proof").await,
            403,
            "pow_invalid",
        );
        refused(
            &lookup_with(a, "alice_01", &other).await,
            403,
            "pow_invalid",
        );
        refused(
            &lookup_with(a, "alice_01", &spent).await,
            403,
            "pow_invalid",
        );
    }
    // The third lookup that did its work is answered; the fourth meets the ceiling
    missing(&lookup_with(a, "alice_01", &lookup_proof(a, "alice_01", 3).await).await);
    let r = lookup_with(a, "alice_01", &lookup_proof(a, "alice_01", 4).await).await;
    refused(&r, 429, "rate_limited");
    server.shutdown().await;
}

#[tokio::test]
async fn a_lookup_proof_must_be_valid_unspent_and_for_this_name() {
    let (server, _clock) = start_narrow(1, 100, 100).await;
    let a = server.addr();
    let alice = key(1);
    let r = put(
        a,
        "alice_01",
        signed(&alice, &record(&alice, "alice_01", 1, T0)),
        true,
    )
    .await;
    assert_eq!(r.status, 200);
    assert_eq!(found(&lookup(a, "alice_01").await).seq, 1);
    // NEGATIVE: no proof, a malformed one, one for another name, one under the creation's label
    refused(&lookup(a, "alice_01").await, 403, "pow_required");
    refused(
        &lookup_with(a, "alice_01", "not a proof").await,
        403,
        "pow_invalid",
    );
    let other = lookup_proof(a, "bobby_01", 1).await;
    refused(
        &lookup_with(a, "alice_01", &other).await,
        403,
        "pow_invalid",
    );
    let creation = lookup_proof_as(a, "alice_01", 2, pow::DIRECTORY_LABEL).await;
    refused(
        &lookup_with(a, "alice_01", &creation).await,
        403,
        "pow_invalid",
    );
    // A valid proof finds the name; the same proof again is spent. Case and `@` do not change the name it covers
    let proof = lookup_proof(a, "alice_01", 3).await;
    assert_eq!(found(&lookup_with(a, "@Alice_01", &proof).await).seq, 1);
    refused(
        &lookup_with(a, "alice_01", &proof).await,
        403,
        "pow_invalid",
    );
    server.shutdown().await;
}

#[tokio::test]
async fn names_created_are_limited_per_client_per_day() {
    let (server, clock) = start_dir().await;
    let a = server.addr();
    for (i, name) in ["alice_01", "bobby_01", "carol_01"].into_iter().enumerate() {
        let k = key(10 + i as u8);
        let r = put(a, name, signed(&k, &record(&k, name, 1, T0)), true).await;
        assert_eq!(r.status, 200, "{name}");
    }
    let k = key(20);
    let rec = record(&k, "david_01", 1, T0);
    refused(
        &put(a, "david_01", signed(&k, &rec), true).await,
        429,
        "rate_limited",
    );
    // Updates are not creations
    let k0 = key(10);
    let r = put(
        a,
        "alice_01",
        signed(&k0, &record(&k0, "alice_01", 2, T0)),
        false,
    )
    .await;
    assert_eq!(r.status, 200);
    clock.advance(DAY);
    let rec = record(&k, "david_01", 1, T0 + DAY);
    assert_eq!(put(a, "david_01", signed(&k, &rec), true).await.status, 200);
    server.shutdown().await;
}

/// The whole HTTP/1.1 answer as bytes, over a fresh connection.
async fn raw_get(a: SocketAddr, path: &str) -> (Vec<u8>, Duration) {
    raw_get_with(a, path, None).await
}

/// [`raw_get`] with a lookup proof.
async fn raw_get_with(a: SocketAddr, path: &str, proof: Option<&str>) -> (Vec<u8>, Duration) {
    let mut s = tokio::net::TcpStream::connect(a).await.expect("connect");
    let extra = proof
        .map(|p| format!("{}: {p}\r\n", dir::LOOKUP_POW_HEADER))
        .unwrap_or_default();
    let started = Instant::now();
    s.write_all(
        format!("GET {path} HTTP/1.1\r\nhost: localhost\r\n{extra}connection: close\r\n\r\n")
            .as_bytes(),
    )
    .await
    .expect("write");
    let mut out = Vec::new();
    s.read_to_end(&mut out).await.expect("read");
    (out, started.elapsed())
}

#[tokio::test]
async fn a_hit_and_a_miss_are_the_same_size_and_take_the_floor() {
    let (server, _clock) = start_dir().await;
    let a = server.addr();
    let alice = key(1);
    let r = put(
        a,
        "alice_01",
        signed(&alice, &record(&alice, "alice_01", 1, T0)),
        true,
    )
    .await;
    assert_eq!(r.status, 200);
    let (hit, t_hit) = raw_get(a, "/dir/v1/name/alice_01").await;
    let (miss, t_miss) = raw_get(a, "/dir/v1/name/alice_02").await;
    assert!(
        hit.starts_with(b"HTTP/1.1 200 Lookup\r\n"),
        "{}",
        String::from_utf8_lossy(&hit[..40])
    );
    assert!(miss.starts_with(b"HTTP/1.1 404 Lookup\r\n"));
    // NEGATIVE control of this test: with the default reason phrases the two differ by "Not Found" vs "OK"
    assert_eq!(hit.len(), miss.len(), "a hit and a miss differ in size");
    let floor = Options::default().lookup_floor;
    assert!(t_hit >= floor && t_miss >= floor, "{t_hit:?} {t_miss:?}");
    server.shutdown().await;
}

#[tokio::test]
async fn past_the_free_lookups_a_hit_and_a_miss_still_look_the_same() {
    let (server, _clock) = start_narrow(1, 100, 100).await;
    let a = server.addr();
    let alice = key(1);
    let r = put(
        a,
        "alice_01",
        signed(&alice, &record(&alice, "alice_01", 1, T0)),
        true,
    )
    .await;
    assert_eq!(r.status, 200);
    missing(&lookup(a, "nobody_01").await);
    // The refusal that asks for a proof comes after the same floor (it does not depend on the name)
    let floor = Options::default().lookup_floor;
    let (required, t_required) = raw_get(a, "/dir/v1/name/alice_01").await;
    assert!(required.starts_with(b"HTTP/1.1 403 "));
    assert!(t_required >= floor, "{t_required:?}");
    let p_hit = lookup_proof(a, "alice_01", 1).await;
    let p_miss = lookup_proof(a, "alice_02", 2).await;
    let (hit, t_hit) = raw_get_with(a, "/dir/v1/name/alice_01", Some(&p_hit)).await;
    let (miss, t_miss) = raw_get_with(a, "/dir/v1/name/alice_02", Some(&p_miss)).await;
    assert!(hit.starts_with(b"HTTP/1.1 200 Lookup\r\n"));
    assert!(miss.starts_with(b"HTTP/1.1 404 Lookup\r\n"));
    assert_eq!(hit.len(), miss.len());
    assert!(t_hit >= floor && t_miss >= floor, "{t_hit:?} {t_miss:?}");
    server.shutdown().await;
}

#[tokio::test]
async fn records_survive_a_restart() {
    let tmp = tempfile::tempdir().expect("tempdir");
    let data = tmp.path().join("data");
    let alice = key(1);
    let (server, _clock) = start_dir_in(Some(data.clone())).await;
    let a = server.addr();
    let r = put(
        a,
        "alice_01",
        signed(&alice, &record(&alice, "alice_01", 1, T0)),
        true,
    )
    .await;
    assert_eq!(r.status, 200);
    assert_eq!(delete(a, "alice_01", &alice, 2).await.status, 200);
    let r = put(
        a,
        "alice_02",
        signed(&alice, &record(&alice, "alice_02", 3, T0)),
        true,
    )
    .await;
    assert_eq!(r.status, 200);
    server.shutdown().await;

    let (server, _clock) = start_dir_in(Some(data)).await;
    let a = server.addr();
    assert_eq!(found(&lookup(a, "alice_02").await).seq, 3);
    let bob = key(2);
    let r = put(
        a,
        "alice_01",
        signed(&bob, &record(&bob, "alice_01", 1, T0)),
        true,
    )
    .await;
    refused(&r, 409, "taken");
    server.shutdown().await;
}

#[tokio::test]
async fn behind_the_front_each_client_keeps_its_own_lookups() {
    let clock = ManualClock::new(T0);
    let server = Server::start(Config {
        clock: Arc::new(clock.clone()),
        proxy_protocol: true,
        directory: Some(Options {
            lookups_free_minute: 10,
            ..Options::default()
        }),
        ..Config::default()
    })
    .await
    .expect("start");
    let a = server.addr();
    let from = |client: &str| proxy::header(client.parse().expect("client"), a);
    let one = from("203.0.113.10:40000");
    for _ in 0..10 {
        let r = common::call_after(a, &one, Method::GET, "/dir/v1/name/alice_01", vec![])
            .await
            .expect("answer");
        assert_eq!(r.status, 404);
    }
    let r = common::call_after(a, &one, Method::GET, "/dir/v1/name/alice_01", vec![])
        .await
        .expect("answer");
    assert_eq!(r.status, 403, "a proof is required");
    // Another client behind the same front, and the same client from another port, are counted as they are
    let r = common::call_after(
        a,
        &from("203.0.113.11:40000"),
        Method::GET,
        "/dir/v1/name/alice_01",
        vec![],
    )
    .await
    .expect("answer");
    assert_eq!(r.status, 404);
    let r = common::call_after(
        a,
        &from("203.0.113.10:40001"),
        Method::GET,
        "/dir/v1/name/alice_01",
        vec![],
    )
    .await
    .expect("answer");
    assert_eq!(r.status, 403, "a proof is required");
    server.shutdown().await;
}

/// An IPv6 client is its /56, the mailbox's prefix: addresses in different /64s of one /56 share one lookup budget, so
/// a network routed a /48 is not 65,536 clients. Negative control: the directory keyed by /64 again (a third /64 of
/// the /56 got free lookups).
#[tokio::test]
async fn addresses_in_one_slash_56_share_one_lookup_budget() {
    let clock = ManualClock::new(T0);
    let server = Server::start(Config {
        clock: Arc::new(clock.clone()),
        proxy_protocol: true,
        directory: Some(Options {
            lookups_free_minute: 4,
            ..Options::default()
        }),
        ..Config::default()
    })
    .await
    .expect("start");
    let a = server.addr();
    let status = move |client: &'static str| async move {
        let from = proxy::header(client.parse().expect("client"), a);
        common::call_after(a, &from, Method::GET, "/dir/v1/name/alice_01", vec![])
            .await
            .expect("answer")
            .status
    };
    // Two /64s of one /56 take the free lookups in turns; the fifth needs a proof whichever /64 asks
    for client in [
        "[2001:db8:0:1200::1]:40000",
        "[2001:db8:0:12ff::2]:40000",
        "[2001:db8:0:1200::1]:40000",
        "[2001:db8:0:12ff::2]:40000",
    ] {
        assert_eq!(status(client).await, 404, "{client}");
    }
    assert_eq!(
        status("[2001:db8:0:12ab::3]:40000").await,
        403,
        "a proof is required"
    );
    // The next /56 is another client
    assert_eq!(status("[2001:db8:0:1300::1]:40000").await, 404);
    server.shutdown().await;
}

/// A short QR code's record (PROTOCOL §29.9) for the key `sk`, expiring at `expires`; `signer` signs it. Returns the
/// body of a `PUT` and the record's ID as it appears in the path.
fn qr_signed(sk: &SigningKey, signer: &SigningKey, expires: u64) -> (Vec<u8>, String) {
    use antenna_proto::short_invite::{self as qr, QrRecord, SignedQrRecord};
    let record = QrRecord {
        v: 1,
        endpoint: sk.verifying_key().to_bytes(),
        relay: "https://relay.example.com./".into(),
        expires,
    }
    .encode()
    .expect("record");
    let sig = signer.sign(&qr::record_signing_bytes(&record)).to_bytes();
    let id = qr::id_text(&antenna_server::qr_records::record_id(&record));
    (SignedQrRecord { record, sig }.encode().expect("signed"), id)
}

async fn qr_put(a: SocketAddr, id: &str, body: Vec<u8>) -> Reply {
    call(a, Method::PUT, &format!("/dir/v1/qr/{id}"), body).await
}

async fn qr_get(a: SocketAddr, id: &str) -> Reply {
    call(a, Method::GET, &format!("/dir/v1/qr/{id}"), vec![]).await
}

/// PROTOCOL §29.9, DIRECTORY §9: a record is published under the hash of its own bytes and served exactly as
/// published until it expires; nobody can put another record under an ID, and a record must be signed by the key it
/// names and expire within half an hour.
#[tokio::test]
async fn a_qr_record_is_served_as_published_until_it_expires() {
    let (server, clock) = start_dir().await;
    let a = server.addr();
    let k = key(41);
    let (body, id) = qr_signed(&k, &k, T0 + 600);
    let r = qr_put(a, &id, body.clone()).await;
    assert_eq!(r.status, 200, "{r:?}");
    // The same record again (a retry) is fine
    assert_eq!(qr_put(a, &id, body.clone()).await.status, 200);
    let got = qr_get(a, &id).await;
    assert_eq!((got.status, &got.body), (200, &body));
    // In upper case too (the code is drawn in upper case)
    assert_eq!(qr_get(a, &id.to_ascii_uppercase()).await.body, body);
    // Another record under this ID: refused, the ID is the record's hash
    let (other, other_id) = qr_signed(&key(42), &key(42), T0 + 600);
    refused(&qr_put(a, &id, other.clone()).await, 400, "bad_request");
    assert_eq!(qr_get(a, &id).await.body, body);
    assert_eq!(qr_put(a, &other_id, other).await.status, 200);
    // Signed by another key than the one it names
    let (forged, fid) = qr_signed(&key(43), &key(44), T0 + 600);
    refused(&qr_put(a, &fid, forged).await, 403, "bad_signature");
    // Expiry in the past, or more than half an hour ahead
    let (past, pid) = qr_signed(&k, &k, T0);
    refused(&qr_put(a, &pid, past).await, 400, "bad_request");
    let (far, farid) = qr_signed(&k, &k, T0 + 1801);
    refused(&qr_put(a, &farid, far).await, 400, "bad_request");
    // Garbage, a malformed ID, an unknown ID
    refused(&qr_put(a, &id, vec![0xa0]).await, 400, "bad_request");
    refused(&qr_get(a, "not-an-id").await, 400, "bad_request");
    refused(&qr_get(a, &"a".repeat(26)).await, 404, "unknown");
    // Expired: no longer served, and swept
    clock.advance(600);
    refused(&qr_get(a, &id).await, 404, "unknown");
}

/// DIRECTORY §9: per client, 120 records an hour and 60 lookups a minute; beyond them `rate_limited`.
#[tokio::test]
async fn qr_records_are_rate_limited_per_client() {
    let (server, clock) = start_dir().await;
    let a = server.addr();
    let k = key(45);
    let mut ids = Vec::new();
    for i in 0..120 {
        let (body, id) = qr_signed(&k, &k, T0 + 600 + i);
        assert_eq!(qr_put(a, &id, body).await.status, 200, "{i}");
        ids.push(id);
    }
    let (body, id) = qr_signed(&k, &k, T0 + 900);
    refused(&qr_put(a, &id, body).await, 429, "rate_limited");
    for id in ids.iter().take(60) {
        assert_eq!(qr_get(a, id).await.status, 200);
    }
    refused(&qr_get(a, &ids[0]).await, 429, "rate_limited");
    clock.advance(61);
    assert_eq!(qr_get(a, &ids[0]).await.status, 200);
}

/// The raw HTTP/1.1 answer to `GET path` (status line, headers and body as text).
async fn raw_http_get(a: SocketAddr, path: &str) -> String {
    let mut s = tokio::net::TcpStream::connect(a).await.expect("connect");
    s.write_all(format!("GET {path} HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n").as_bytes())
        .await
        .expect("write");
    let mut out = Vec::new();
    s.read_to_end(&mut out).await.expect("read");
    String::from_utf8(out).expect("text")
}

#[tokio::test]
async fn the_catalog_is_served_as_json_from_the_file_or_empty() {
    // No file: the empty catalog
    let (server, _clock) = start_dir().await;
    let got = raw_http_get(server.addr(), "/dir/v1/catalog").await;
    assert!(got.starts_with("HTTP/1.1 200"), "{got}");
    assert!(
        got.to_ascii_lowercase()
            .contains("cache-control: max-age=300"),
        "{got}"
    );
    assert!(
        got.to_ascii_lowercase()
            .contains("content-type: application/json"),
        "{got}"
    );
    assert!(
        got.ends_with(r#"{"v":1,"categories":[],"agents":[]}"#),
        "{got}"
    );
    let put = call(server.addr(), Method::PUT, "/dir/v1/catalog", vec![]).await;
    assert_eq!(put.status, 405);

    // A file: served as checked, an edit taken, a bad edit leaving the last good copy
    let dir = tempfile::tempdir().expect("tempdir");
    let path = dir.path().join("catalog.json");
    std::fs::write(
        &path,
        r#"{"v":1,"categories":[{"id":"help","title":{"en":"Help"}}],
            "agents":[{"at":"demo_helper","category":"help","kind":"agent","name":{"en":"Demo helper"},
                       "icon":"set1/owl"}],"assistant_factory":"demo_factory","assistant_prefix":"pa_"}"#,
    )
    .expect("write");
    let server = Server::start(Config {
        directory: Some(Options {
            catalog: Some(path.clone()),
            ..Options::default()
        }),
        ..Config::default()
    })
    .await
    .expect("start");
    let body = |s: &str| s.split("\r\n\r\n").nth(1).unwrap_or_default().to_owned();
    let c: antenna_proto::catalog::Catalog =
        serde_json::from_str(&body(&raw_http_get(server.addr(), "/dir/v1/catalog").await))
            .expect("json");
    assert!(c.contains("demo_helper") && c.contains("demo_factory"));
    assert_eq!(
        c.assistant_prefix.as_deref(),
        Some("pa_"),
        "served as it is"
    );
    std::fs::write(&path, r#"{"v":1,"agents":"not a list"}"#).expect("write");
    let c: antenna_proto::catalog::Catalog =
        serde_json::from_str(&body(&raw_http_get(server.addr(), "/dir/v1/catalog").await))
            .expect("json");
    assert!(c.contains("demo_helper"), "the last good copy stays");
}

/// `GET /dir/v1/catalog` is public: an agent marked `listed: false` is not in the answer at all, by name or by any
/// other field, while the listed ones and `assistant_factory`/`assistant_prefix` are (D-205 amended 2026-12-07, D-233).
#[tokio::test]
async fn the_public_catalog_never_names_an_unlisted_agent() {
    let dir = tempfile::tempdir().expect("tempdir");
    let path = dir.path().join("catalog.json");
    std::fs::write(
        &path,
        r#"{"v":1,"categories":[{"id":"help","title":{"en":"Help"}}],
            "agents":[{"at":"demo_helper","category":"help","kind":"agent","name":{"en":"Demo helper"}},
                      {"at":"demo_private","category":"help","kind":"assistant","name":{"en":"Private Person"},
                       "line":{"en":"serves one family"},"icon":"set1/fox","listed":false}],
            "assistant_factory":"demo_factory","assistant_prefix":"pa_"}"#,
    )
    .expect("write");
    let server = Server::start(Config {
        directory: Some(Options {
            catalog: Some(path.clone()),
            ..Options::default()
        }),
        ..Config::default()
    })
    .await
    .expect("start");
    let got = raw_http_get(server.addr(), "/dir/v1/catalog").await;
    assert!(got.starts_with("HTTP/1.1 200"), "{got}");
    let body = got.split("\r\n\r\n").nth(1).unwrap_or_default().to_owned();
    for private in [
        "demo_private",
        "Private Person",
        "serves one family",
        "set1/fox",
    ] {
        assert!(!body.contains(private), "{private} in {body}");
    }
    let c: antenna_proto::catalog::Catalog = serde_json::from_str(&body).expect("json");
    assert!(c.contains("demo_helper"), "{body}");
    assert_eq!(c.agents.len(), 1, "{body}");
    assert_eq!(c.assistant_factory.as_deref(), Some("demo_factory"));
    assert_eq!(c.assistant_prefix.as_deref(), Some("pa_"));
}
