// SPDX-License-Identifier: AGPL-3.0-only
//! The public profile of an `@name` (`docs/DIRECTORY.md` §2–§5, D-207) against a real server over HTTP: published,
//! served padded, updated and taken down by the name's key only, `seq` and freshness, gone with the name, counted as
//! a lookup, limited per client and bounded in number. The threat each test covers is in DIRECTORY §5.

mod common;

use std::net::SocketAddr;
use std::sync::Arc;

use antenna_proto::dir_profile::{
    self as prof, DirProfile, KIND_AGENT, KIND_PERSON, ProfileHit, ProfileMiss, SignedProfile,
};
use antenna_proto::directory::{
    self as dir, DeleteRequest, DirRecord, Pow, PutRequest, SignedRecord,
};
use antenna_server::directory::Options;
use antenna_server::limits::{Limits, ManualClock};
use antenna_server::{Config, Server, pow};
use common::{Reply, T0, call};
use ed25519_dalek::{Signer, SigningKey};
use hyper::Method;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

async fn start_with(options: Options) -> (Server, ManualClock) {
    let clock = ManualClock::new(T0);
    let server = Server::start(Config {
        limits: Limits::default(),
        clock: Arc::new(clock.clone()),
        directory: Some(options),
        ..Config::default()
    })
    .await
    .expect("start");
    (server, clock)
}

async fn start() -> (Server, ManualClock) {
    start_with(Options::default()).await
}

fn key(seed: u8) -> SigningKey {
    SigningKey::from_bytes(&[seed; 32])
}

fn jpeg(n: usize) -> Vec<u8> {
    let mut b = vec![0x37; n];
    b[..3].copy_from_slice(&[0xff, 0xd8, 0xff]);
    b[n - 2..].copy_from_slice(&[0xff, 0xd9]);
    b
}

/// Publishes `name` for `sk` at `seq`, signed at `created` (with a proof of work: a creation, or harmless otherwise).
async fn name(a: SocketAddr, sk: &SigningKey, name: &str, seq: u64, created: u64) {
    let rec = DirRecord {
        v: 1,
        name: name.into(),
        endpoint: sk.verifying_key().to_bytes(),
        secret: [0x5a; 32],
        relay: "https://relay.example.com./".into(),
        seq,
        created,
    };
    let record = rec.encode().expect("record");
    let sig = sk.sign(&dir::record_signing_bytes(&record)).to_bytes();
    let req = SignedRecord { record, sig }.encode().expect("signed");
    let info: dir::DirInfo =
        antenna_proto::from_cbor(&call(a, Method::GET, "/dir/v1/info", vec![]).await.body)
            .expect("info");
    let nonce = pow::solve_labeled(
        pow::DIRECTORY_LABEL,
        &info.pow.challenge,
        &req,
        info.pow.bits,
    );
    let body = PutRequest {
        req,
        pow: Some(Pow {
            challenge: info.pow.challenge,
            nonce,
        }),
    }
    .encode()
    .expect("put");
    let r = call(a, Method::PUT, &format!("/dir/v1/name/{name}"), body).await;
    assert_eq!(r.status, 200, "{:?}", r.value());
}

fn profile(name: &str, seq: u64, created: u64) -> DirProfile {
    DirProfile {
        v: 1,
        name: name.into(),
        display: Some("Alice Liddell".into()),
        kind: KIND_PERSON.into(),
        drawn: None,
        picture: Some(jpeg(20_000)),
        seq,
        created,
    }
}

fn signed(by: &SigningKey, p: &DirProfile) -> Vec<u8> {
    let profile = p.encode().expect("profile");
    let sig = by.sign(&prof::profile_signing_bytes(&profile)).to_bytes();
    SignedProfile { profile, sig }.encode().expect("signed")
}

async fn put(a: SocketAddr, path_name: &str, body: Vec<u8>) -> Reply {
    call(
        a,
        Method::PUT,
        &format!("/dir/v1/profile/{path_name}"),
        body,
    )
    .await
}

async fn get(a: SocketAddr, name: &str) -> Reply {
    call(a, Method::GET, &format!("/dir/v1/profile/{name}"), vec![]).await
}

async fn take_down(a: SocketAddr, name: &str, by: &SigningKey, seq: u64) -> Reply {
    let sig = by.sign(&prof::delete_signing_bytes(name, seq)).to_bytes();
    let body = DeleteRequest { seq, sig }.encode().expect("delete");
    call(a, Method::DELETE, &format!("/dir/v1/profile/{name}"), body).await
}

/// The profile a lookup found, checked as a client checks it: size, signature under the name's key.
fn found(r: &Reply, by: &SigningKey) -> DirProfile {
    assert_eq!(r.status, 200, "{:?}", r.value());
    assert_eq!(r.body.len(), prof::PROFILE_BODY);
    let hit = ProfileHit::decode(&r.body).expect("hit");
    by.verifying_key()
        .verify_strict(
            &hit.signed.signing_bytes(),
            &ed25519_dalek::Signature::from_bytes(&hit.signed.sig),
        )
        .expect("signature");
    hit.signed.profile().expect("profile")
}

fn missing(r: &Reply) {
    assert_eq!(r.status, 404, "{:?}", r.value());
    assert_eq!(r.body.len(), prof::PROFILE_BODY);
    let m: ProfileMiss = antenna_proto::from_cbor(&r.body).expect("miss");
    assert_eq!(m.error, "unknown");
}

fn refused(r: &Reply, status: u16, code: &str) {
    assert_eq!((r.status, r.error().as_str()), (status, code), "{r:?}");
}

#[tokio::test]
async fn a_profile_is_published_served_updated_and_taken_down() {
    let (server, _clock) = start().await;
    let a = server.addr();
    let alice = key(1);
    name(a, &alice, "alice_01", 1, T0).await;
    missing(&get(a, "alice_01").await);

    let p1 = profile("alice_01", 1, T0);
    assert_eq!(put(a, "alice_01", signed(&alice, &p1)).await.status, 200);
    assert_eq!(found(&get(a, "@Alice_01").await, &alice), p1);

    // A drawn picture and the agent kind; a higher seq replaces the profile
    let p2 = DirProfile {
        display: None,
        kind: KIND_AGENT.into(),
        drawn: Some("set1/fox".into()),
        picture: None,
        ..profile("alice_01", 2, T0 + 60)
    };
    assert_eq!(put(a, "alice_01", signed(&alice, &p2)).await.status, 200);
    assert_eq!(found(&get(a, "alice_01").await, &alice), p2);

    // NEGATIVE: a replayed lower seq, and the same seq again
    refused(&put(a, "alice_01", signed(&alice, &p1)).await, 409, "stale");
    refused(&put(a, "alice_01", signed(&alice, &p2)).await, 409, "stale");

    // Taken down by its key: a miss, and the old profile cannot be put back (its seq is kept)
    refused(&take_down(a, "alice_01", &alice, 2).await, 409, "stale");
    assert_eq!(take_down(a, "alice_01", &alice, 3).await.status, 200);
    missing(&get(a, "alice_01").await);
    refused(&put(a, "alice_01", signed(&alice, &p2)).await, 409, "stale");
    // A new one with a higher seq comes back
    let p4 = profile("alice_01", 4, T0 + 120);
    assert_eq!(put(a, "alice_01", signed(&alice, &p4)).await.status, 200);
    assert_eq!(found(&get(a, "alice_01").await, &alice), p4);
    server.shutdown().await;
}

#[tokio::test]
async fn a_profile_belongs_to_the_names_key() {
    let (server, _clock) = start().await;
    let a = server.addr();
    let (alice, mallory) = (key(1), key(2));
    name(a, &alice, "alice_01", 1, T0).await;
    name(a, &mallory, "mallory_01", 1, T0).await;

    // NEGATIVE: signed by another key (one that holds a name of its own)
    let forged = signed(&mallory, &profile("alice_01", 1, T0));
    refused(&put(a, "alice_01", forged).await, 403, "bad_signature");
    // NEGATIVE: Mallory's own profile put under Alice's name (the path), and a profile of a name with no record
    let own = signed(&mallory, &profile("mallory_01", 1, T0));
    refused(&put(a, "alice_01", own).await, 400, "bad_request");
    refused(
        &put(
            a,
            "nobody_01",
            signed(&mallory, &profile("nobody_01", 1, T0)),
        )
        .await,
        404,
        "unknown",
    );
    missing(&get(a, "alice_01").await);

    assert_eq!(
        put(a, "alice_01", signed(&alice, &profile("alice_01", 1, T0)))
            .await
            .status,
        200
    );
    // NEGATIVE: taken down by another key, or with the name's delete signature (another label)
    refused(
        &take_down(a, "alice_01", &mallory, 5).await,
        403,
        "bad_signature",
    );
    let sig = alice
        .sign(&dir::delete_signing_bytes("alice_01", 5))
        .to_bytes();
    let body = DeleteRequest { seq: 5, sig }.encode().expect("delete");
    let r = call(a, Method::DELETE, "/dir/v1/profile/alice_01", body).await;
    refused(&r, 403, "bad_signature");
    // NEGATIVE: the name's record signature does not stand for a profile (the labels differ)
    let p = profile("alice_01", 6, T0).encode().expect("profile");
    let sig = alice.sign(&dir::record_signing_bytes(&p)).to_bytes();
    let body = SignedProfile { profile: p, sig }.encode().expect("signed");
    refused(&put(a, "alice_01", body).await, 403, "bad_signature");
    assert_eq!(found(&get(a, "alice_01").await, &alice).seq, 1);
    server.shutdown().await;
}

#[tokio::test]
async fn a_profile_goes_with_its_name_and_an_old_one_does_not_come_back() {
    let (server, clock) = start().await;
    let a = server.addr();
    let alice = key(1);
    name(a, &alice, "alice_01", 1, T0).await;
    let old = profile("alice_01", 7, T0 + 10);
    assert_eq!(put(a, "alice_01", signed(&alice, &old)).await.status, 200);

    // The name is removed: its profile goes with it
    let sig = alice
        .sign(&dir::delete_signing_bytes("alice_01", 2))
        .to_bytes();
    let body = DeleteRequest { seq: 2, sig }.encode().expect("delete");
    assert_eq!(
        call(a, Method::DELETE, "/dir/v1/name/alice_01", body)
            .await
            .status,
        200
    );
    missing(&get(a, "alice_01").await);
    refused(
        &put(a, "alice_01", signed(&alice, &old)).await,
        404,
        "unknown",
    );

    // The key takes the name again later: the old profile (public bytes anyone may keep) is older than the record
    clock.advance(600);
    name(a, &alice, "alice_01", 3, T0 + 600).await;
    refused(
        &put(a, "alice_01", signed(&alice, &old)).await,
        409,
        "stale",
    );
    missing(&get(a, "alice_01").await);
    let new = profile("alice_01", 8, T0 + 600);
    assert_eq!(put(a, "alice_01", signed(&alice, &new)).await.status, 200);

    // The name comes to another key after the hold: the profile of the old key is gone
    let sig = alice
        .sign(&dir::delete_signing_bytes("alice_01", 4))
        .to_bytes();
    let body = DeleteRequest { seq: 4, sig }.encode().expect("delete");
    assert_eq!(
        call(a, Method::DELETE, "/dir/v1/name/alice_01", body)
            .await
            .status,
        200
    );
    clock.advance(16 * 86_400);
    let bob = key(3);
    name(a, &bob, "alice_01", 1, T0 + 600 + 16 * 86_400).await;
    missing(&get(a, "alice_01").await);
    let now = T0 + 600 + 16 * 86_400;
    let stray = profile("alice_01", 9, now);
    refused(
        &put(a, "alice_01", signed(&alice, &stray)).await,
        403,
        "bad_signature",
    );

    // NEGATIVE: created out of the day's window
    let late = profile("alice_01", 9, now + 3600);
    refused(
        &put(a, "alice_01", signed(&bob, &late)).await,
        400,
        "bad_request",
    );
    server.shutdown().await;
}

#[tokio::test]
async fn malformed_and_oversized_profiles_are_refused() {
    let (server, _clock) = start().await;
    let a = server.addr();
    let alice = key(1);
    name(a, &alice, "alice_01", 1, T0).await;
    // A picture that is not a JPEG, a display name with a direction override, both pictures at once
    let mut png = profile("alice_01", 1, T0);
    png.picture = Some(b"\x89PNG\r\n\x1a\n0000".to_vec());
    let mut bidi = profile("alice_01", 1, T0);
    bidi.display = Some("evil\u{202E}gnp.exe".into());
    let mut both = profile("alice_01", 1, T0);
    both.drawn = Some("set1/fox".into());
    for p in [png, bidi, both] {
        let body = p.encode().expect("profile");
        let sig = alice.sign(&prof::profile_signing_bytes(&body)).to_bytes();
        let s = SignedProfile { profile: body, sig };
        let bytes = antenna_proto::to_cbor(&s).expect("cbor");
        refused(&put(a, "alice_01", bytes).await, 400, "bad_request");
    }
    // A trailing byte, and a body over the limit
    let mut t = signed(&alice, &profile("alice_01", 1, T0));
    t.push(0);
    refused(&put(a, "alice_01", t).await, 400, "bad_request");
    refused(
        &put(a, "alice_01", vec![0; prof::MAX_SIGNED_PROFILE + 1]).await,
        413,
        "too_large",
    );
    missing(&get(a, "alice_01").await);
    server.shutdown().await;
}

/// The whole HTTP/1.1 answer as bytes, over a fresh connection.
async fn raw_get(a: SocketAddr, path: &str) -> Vec<u8> {
    let mut s = tokio::net::TcpStream::connect(a).await.expect("connect");
    s.write_all(
        format!("GET {path} HTTP/1.1\r\nhost: localhost\r\nconnection: close\r\n\r\n").as_bytes(),
    )
    .await
    .expect("write");
    let mut out = Vec::new();
    s.read_to_end(&mut out).await.expect("read");
    out
}

#[tokio::test]
async fn a_profile_lookup_is_a_lookup_and_a_hit_looks_like_a_miss() {
    let (server, _clock) = start_with(Options {
        lookups_free_minute: 4,
        ..Options::default()
    })
    .await;
    let a = server.addr();
    let alice = key(1);
    name(a, &alice, "alice_01", 1, T0).await;
    // A profile with nothing but the kind and one with the largest picture: one size on the wire, as a miss
    let bare = DirProfile {
        display: None,
        picture: None,
        ..profile("alice_01", 1, T0)
    };
    assert_eq!(put(a, "alice_01", signed(&alice, &bare)).await.status, 200);
    let small = raw_get(a, "/dir/v1/profile/alice_01").await;
    let big = DirProfile {
        picture: Some(jpeg(prof::MAX_PICTURE)),
        ..profile("alice_01", 2, T0)
    };
    assert_eq!(put(a, "alice_01", signed(&alice, &big)).await.status, 200);
    let large = raw_get(a, "/dir/v1/profile/alice_01").await;
    let miss = raw_get(a, "/dir/v1/profile/nobody_01").await;
    assert!(small.starts_with(b"HTTP/1.1 200 Lookup\r\n"));
    assert!(miss.starts_with(b"HTTP/1.1 404 Lookup\r\n"));
    assert_eq!((small.len(), large.len()), (miss.len(), miss.len()));
    // The fourth lookup of the minute is the last free one; the fifth needs a proof, as a name's lookup does
    found(&get(a, "alice_01").await, &alice);
    refused(&get(a, "alice_01").await, 403, "pow_required");
    refused(
        &call(a, Method::GET, "/dir/v1/name/alice_01", vec![]).await,
        403,
        "pow_required",
    );
    server.shutdown().await;
}

#[tokio::test]
async fn profile_writes_are_limited_per_client_and_profiles_are_bounded() {
    let (server, clock) = start_with(Options {
        max_profiles: 1,
        ..Options::default()
    })
    .await;
    let a = server.addr();
    let (alice, bob) = (key(1), key(2));
    name(a, &alice, "alice_01", 1, T0).await;
    name(a, &bob, "bobby_01", 1, T0).await;
    assert_eq!(
        put(a, "alice_01", signed(&alice, &profile("alice_01", 1, T0)))
            .await
            .status,
        200
    );
    // NEGATIVE: the directory holds one profile; a second name's is refused, the first one still changes
    refused(
        &put(a, "bobby_01", signed(&bob, &profile("bobby_01", 1, T0))).await,
        503,
        "busy",
    );
    let mut seq = 2;
    while seq <= u64::from(prof::WRITES_PER_HOUR) {
        let r = put(a, "alice_01", signed(&alice, &profile("alice_01", seq, T0))).await;
        assert_eq!(r.status, 200, "write {seq}: {:?}", r.value());
        seq += 1;
    }
    // NEGATIVE: past the hour's writes, a write and a take-down are refused, then allowed in the next hour
    let r = put(a, "alice_01", signed(&alice, &profile("alice_01", seq, T0))).await;
    refused(&r, 429, "rate_limited");
    assert!(r.retry_after.is_some());
    refused(
        &take_down(a, "alice_01", &alice, seq).await,
        429,
        "rate_limited",
    );
    clock.advance(3600);
    assert_eq!(take_down(a, "alice_01", &alice, seq).await.status, 200);
    // Taken down, it no longer counts: Bob's profile fits now
    assert_eq!(
        put(
            a,
            "bobby_01",
            signed(&bob, &profile("bobby_01", 1, T0 + 3600))
        )
        .await
        .status,
        200
    );
    server.shutdown().await;
}
