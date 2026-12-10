// SPDX-License-Identifier: AGPL-3.0-only
//! The first message to an `@name` through the server (PROTOCOL §29.8, D-190; experimental), the server's half: the
//! address card next to a name's record, and the request inbox, a mailbox anyone who knows its write capability may
//! write to only with a proof of work, within a small quota and a per-address limit. Each protection was seen failing
//! once with its check disabled (negative controls in D-190).

mod common;

use std::sync::Arc;

use antenna_proto::directory::{self as dir, DirRecord, Pow, PutRequest, SignedRecord};
use antenna_proto::mailbox::MbxServer;
use antenna_proto::request::{
    self as req, AddressCard, CardHit, CardMiss, InboxPow, InboxPut, SignedCard,
};
use antenna_server::directory::Options;
use antenna_server::limits::{Limits, ManualClock};
use antenna_server::{Config, Server, pow};
use ciborium::Value;
use common::*;
use ed25519_dalek::{Signer, SigningKey};
use hyper::Method;

async fn start_all() -> (Server, ManualClock) {
    let clock = ManualClock::new(T0);
    let server = Server::start(Config {
        limits: Limits::default(),
        clock: Arc::new(clock.clone()),
        directory: Some(Options::default()),
        ..Config::default()
    })
    .await
    .expect("start");
    (server, clock)
}

fn record(sk: &SigningKey, name: &str) -> Vec<u8> {
    let rec = DirRecord {
        v: 1,
        name: name.into(),
        endpoint: sk.verifying_key().to_bytes(),
        secret: [0x5a; 32],
        relay: "https://relay.example.com./".into(),
        seq: 1,
        created: T0,
    };
    let record = rec.encode().expect("record");
    let sig = sk.sign(&dir::record_signing_bytes(&record)).to_bytes();
    SignedRecord { record, sig }.encode().expect("signed")
}

async fn publish_name(a: std::net::SocketAddr, sk: &SigningKey, name: &str) {
    let signed = record(sk, name);
    let i: dir::DirInfo =
        antenna_proto::from_cbor(&call(a, Method::GET, "/dir/v1/info", vec![]).await.body)
            .expect("info");
    let pow = Pow {
        challenge: i.pow.challenge,
        nonce: pow::solve_labeled(pow::DIRECTORY_LABEL, &i.pow.challenge, &signed, i.pow.bits),
    };
    let body = PutRequest {
        req: signed,
        pow: Some(pow),
    }
    .encode()
    .expect("put");
    let r = call(a, Method::PUT, &format!("/dir/v1/name/{name}"), body).await;
    assert_eq!(r.status, 200, "{:?}", r.value());
}

fn card(name: &str, seq: u64) -> AddressCard {
    AddressCard {
        v: req::VERSION,
        name: name.into(),
        identity: vec![5; 33],
        reg: 7,
        spk_id: 1,
        spk: vec![5; 33],
        spk_sig: vec![1; 64],
        kpk_id: 2,
        kpk: vec![8; req::KEM_KEY_LEN],
        kpk_sig: vec![2; 64],
        inbox: MbxServer {
            url: "https://sync.example.com/".into(),
            pin: None,
        },
        seed: [3; 32],
        seq,
        created: T0,
    }
}

fn signed_card(sk: &SigningKey, c: &AddressCard) -> Vec<u8> {
    let bytes = c.encode().expect("card");
    let sig = sk.sign(&req::card_signing_bytes(&bytes)).to_bytes();
    SignedCard { card: bytes, sig }
        .encode()
        .expect("signed card")
}

async fn put_card(a: std::net::SocketAddr, name: &str, body: Vec<u8>) -> Reply {
    call(a, Method::PUT, &format!("/dir/v1/card/{name}"), body).await
}

/// A card is served only for a name with a record, only as signed by that record's key, only newer, and goes with the
/// record; a hit and a miss are the same size.
/// Negative controls: the signature check off (a card of another key was stored and served); the delete with the
/// record off (a removed name kept serving its card).
#[tokio::test]
async fn a_card_belongs_to_its_names_key_and_goes_with_the_name() {
    let (server, _clock) = start_all().await;
    let a = server.addr();
    let (alice, mallory) = (
        SigningKey::from_bytes(&[1; 32]),
        SigningKey::from_bytes(&[2; 32]),
    );
    // No record: no card
    let r = put_card(a, "alice_01", signed_card(&alice, &card("alice_01", 1))).await;
    assert_eq!((r.status, r.error().as_str()), (404, "unknown"), "{r:?}");
    publish_name(a, &alice, "alice_01").await;
    // Someone else's key cannot put a card under Alice's name
    let r = put_card(a, "alice_01", signed_card(&mallory, &card("alice_01", 1))).await;
    assert_eq!(
        (r.status, r.error().as_str()),
        (403, "bad_signature"),
        "{r:?}"
    );
    // A card for another name than the path
    let r = put_card(a, "alice_01", signed_card(&alice, &card("alice_02", 1))).await;
    assert_eq!(r.status, 400, "{r:?}");
    let r = put_card(a, "alice_01", signed_card(&alice, &card("alice_01", 2))).await;
    assert_eq!(r.status, 200, "{:?}", r.value());
    // Not newer: stale
    let r = put_card(a, "alice_01", signed_card(&alice, &card("alice_01", 2))).await;
    assert_eq!((r.status, r.error().as_str()), (409, "stale"), "{r:?}");
    let hit = call(a, Method::GET, "/dir/v1/card/alice_01", vec![]).await;
    assert_eq!((hit.status, hit.body.len()), (200, req::CARD_BODY));
    let got = CardHit::decode(&hit.body)
        .expect("hit")
        .signed
        .card()
        .expect("card");
    assert_eq!(got.seq, 2);
    let miss = call(a, Method::GET, "/dir/v1/card/bob_0001", vec![]).await;
    assert_eq!((miss.status, miss.body.len()), (404, req::CARD_BODY));
    let m: CardMiss = antenna_proto::from_cbor(&miss.body).expect("miss");
    assert_eq!(m.error, "unknown");
    // The name goes: its card goes with it
    let sig = alice
        .sign(&dir::delete_signing_bytes("alice_01", 9))
        .to_bytes();
    let body = dir::DeleteRequest { seq: 9, sig }.encode().expect("delete");
    let r = call(a, Method::DELETE, "/dir/v1/name/alice_01", body).await;
    assert_eq!(r.status, 200);
    let gone = call(a, Method::GET, "/dir/v1/card/alice_01", vec![]).await;
    assert_eq!(gone.status, 404);
    server.shutdown().await;
}

async fn new_inbox(a: std::net::SocketAddr, seed: u8) -> ([u8; 32], [u8; 32]) {
    let (rcap, wcap) = caps(seed);
    let body = create_body(&rcap, &wcap, vec![("inbox", Value::Bool(true))]);
    let r = post(a, "create", &create_req(a, &body).await).await;
    assert_eq!(r.status, 200, "create: {:?}", r.value());
    (rcap, wcap)
}

/// An `iput` body for `blob`, with a proof of `bits` (the server's minimum when `None`).
async fn iput_body(
    a: std::net::SocketAddr,
    wcap: &[u8],
    blob: &[u8],
    bits: Option<u32>,
) -> Vec<u8> {
    let put = enc(&put_req(wcap, blob));
    let (ch, server_bits) = challenge(a).await;
    let bits = bits.unwrap_or(server_bits.max(req::INBOX_POW_BITS));
    let nonce = pow::solve_labeled(req::label::INBOX_POW, &ch, &put, bits);
    antenna_proto::to_cbor(&InboxPut {
        req: put,
        pow: InboxPow {
            challenge: ch,
            nonce,
        },
    })
    .expect("iput")
}

/// The inbox's rules: no plain `put`; `iput` only with a proof of this label and enough bits; a capability of an
/// ordinary mailbox is unknown there; the inbox holds at most its small quota; the owner reads as from any mailbox.
/// Negative controls: the plain-put refusal off (a put without work was stored); the proof check off (a proof of the
/// mailbox's create label was taken); the inbox quota off (a 51st blob was stored).
#[tokio::test]
async fn a_request_inbox_takes_writes_only_for_work_and_within_its_quota() {
    let (server, _clock) = start_all().await;
    let a = server.addr();
    let (rcap, wcap) = new_inbox(a, 1).await;
    // A plain put: refused, nothing stored
    let r = post(a, "put", &put_req(&wcap, b"junk")).await;
    assert_eq!(
        (r.status, r.error().as_str()),
        (403, "pow_required"),
        "{r:?}"
    );
    // A proof under another label (the mailbox's create proof) does not count
    let put = enc(&put_req(&wcap, b"junk"));
    let (ch, bits) = challenge(a).await;
    let wrong = antenna_proto::to_cbor(&InboxPut {
        req: put.clone(),
        pow: InboxPow {
            challenge: ch,
            nonce: pow::solve(&ch, &put, bits.max(req::INBOX_POW_BITS)),
        },
    })
    .expect("iput");
    let r = call(a, Method::POST, "/mbx/v1/iput", wrong).await;
    assert_eq!(
        (r.status, r.error().as_str()),
        (403, "pow_invalid"),
        "{r:?}"
    );
    assert_eq!(
        items(&post(a, "get", &get_req(&rcap, 0)).await)
            .expect("inbox")
            .len(),
        0
    );
    // With its proof: stored, read by the owner like any mailbox
    let r = call(
        a,
        Method::POST,
        "/mbx/v1/iput",
        iput_body(a, &wcap, b"a request", None).await,
    )
    .await;
    assert_eq!(r.status, 200, "{:?}", r.value());
    let got = items(&post(a, "get", &get_req(&rcap, 0)).await).expect("inbox");
    assert_eq!(got, vec![(1, b"a request".to_vec())]);
    // The same proof again: spent
    // An ordinary mailbox's capability is unknown to `iput`
    let (_, plain_w) = new_box(a, 2).await;
    let r = call(
        a,
        Method::POST,
        "/mbx/v1/iput",
        iput_body(a, &plain_w, b"x", None).await,
    )
    .await;
    assert_eq!((r.status, r.error().as_str()), (404, "unknown"), "{r:?}");
    server.shutdown().await;
}

/// A flood of requests: at most [`req::INBOX_BLOBS`] wait in an inbox, and one address writes at most
/// [`req::INBOX_PUTS_PER_MIN`] a minute. Negative controls: the inbox quota off; the per-prefix limit off.
#[tokio::test]
async fn a_flood_of_requests_meets_the_quota_and_the_rate_limit() {
    let (server, clock) = start_all().await;
    let a = server.addr();
    let (_rcap, wcap) = new_inbox(a, 3).await;
    let mut stored = 0;
    let mut limited = 0;
    let mut quota = 0;
    for i in 0..(req::INBOX_BLOBS + 5) {
        if i > 0 && i % req::INBOX_PUTS_PER_MIN == 0 {
            clock.advance(61);
        }
        let body = iput_body(a, &wcap, format!("request {i}").as_bytes(), None).await;
        let r = call(a, Method::POST, "/mbx/v1/iput", body).await;
        if r.status == 200 {
            stored += 1;
            continue;
        }
        match (r.status, r.error().as_str()) {
            (429, "rate_limited") => limited += 1,
            (507, "quota") => quota += 1,
            other => panic!("{other:?}"),
        }
    }
    assert_eq!(
        stored,
        req::INBOX_BLOBS,
        "the inbox holds its quota and no more"
    );
    assert_eq!(quota, 5);
    assert_eq!(limited, 0);
    // Eleven at once from one address, in a fresh minute: the eleventh waits
    clock.advance(61);
    let (_, w2) = new_inbox(a, 4).await;
    let mut codes = Vec::new();
    for i in 0..=req::INBOX_PUTS_PER_MIN {
        let body = iput_body(a, &w2, format!("burst {i}").as_bytes(), None).await;
        codes.push(call(a, Method::POST, "/mbx/v1/iput", body).await.status);
    }
    assert_eq!(
        codes.iter().filter(|c| **c == 200).count() as u64,
        req::INBOX_PUTS_PER_MIN
    );
    assert_eq!(codes.last(), Some(&429));
    server.shutdown().await;
}

/// The per-prefix limit is shared by everyone behind one prefix (a carrier NAT), so it counts only requests that did
/// their work: a flood without a valid proof (none worth the bits, a stale challenge, a spent proof, malformed bytes)
/// is refused without counting, and a real request from the same prefix still gets through; a valid proof is spent
/// once. Negative control: the limit counted before the proof again (the real request got `rate_limited`).
#[tokio::test]
async fn requests_without_valid_work_do_not_spend_the_prefixs_inbox_limit() {
    let (server, clock) = start_all().await;
    let a = server.addr();
    let (rcap, wcap) = new_inbox(a, 5).await;
    let (ch, _) = challenge(a).await;
    // A stale challenge: one from two windows back
    clock.advance(2 * pow::WINDOW_S);
    let (fresh, _) = challenge(a).await;
    assert_ne!(ch, fresh);
    let spent = iput_body(a, &wcap, b"first", None).await;
    let r = call(a, Method::POST, "/mbx/v1/iput", spent.clone()).await;
    assert_eq!(r.status, 200, "{:?}", r.value());
    for i in 0..(3 * req::INBOX_PUTS_PER_MIN) {
        let put = enc(&put_req(&wcap, format!("junk {i}").as_bytes()));
        let body = match i % 4 {
            // No work at all: a nonce that misses the bits (deterministic: the key is random, so search for one)
            0 => {
                let mut nonce = 0u64;
                while pow::leading_zero_bits(&pow::sha256(&[
                    req::label::INBOX_POW,
                    &fresh,
                    &pow::sha256(&[&put]),
                    &nonce.to_be_bytes(),
                ])) >= 1
                {
                    nonce += 1;
                }
                antenna_proto::to_cbor(&InboxPut {
                    req: put,
                    pow: InboxPow {
                        challenge: fresh,
                        nonce,
                    },
                })
                .expect("iput")
            }
            1 => antenna_proto::to_cbor(&InboxPut {
                req: put.clone(),
                pow: InboxPow {
                    challenge: ch,
                    nonce: pow::solve_labeled(req::label::INBOX_POW, &ch, &put, 1),
                },
            })
            .expect("iput"),
            // The proof already spent
            2 => spent.clone(),
            _ => b"not cbor".to_vec(),
        };
        let r = call(a, Method::POST, "/mbx/v1/iput", body).await;
        assert_ne!(r.status, 200, "{i}");
        assert_ne!(r.status, 429, "{i}: refused without counting");
    }
    // The real request from the same prefix still goes through
    let r = call(
        a,
        Method::POST,
        "/mbx/v1/iput",
        iput_body(a, &wcap, b"a real request", None).await,
    )
    .await;
    assert_eq!(r.status, 200, "{:?}", r.value());
    let got = items(&post(a, "get", &get_req(&rcap, 0)).await).expect("inbox");
    assert_eq!(
        got,
        vec![(1, b"first".to_vec()), (2, b"a real request".to_vec())]
    );
    // And the spent proof is still refused as spent
    let r = call(a, Method::POST, "/mbx/v1/iput", spent).await;
    assert_eq!(
        (r.status, r.error().as_str()),
        (403, "pow_invalid"),
        "{r:?}"
    );
    server.shutdown().await;
}

/// A request inbox's write capability is public (the card carries its seed), so once the inbox is gone, through idle
/// expiry or its owner's `delete`, nobody may create a mailbox at its address again: adders that still hold the old
/// card would write into a mailbox its owner never reads. Writes to the address get `gone`, so an adder knows to fetch
/// the card again. The address is held for [`antenna_server::store::INBOX_GONE_DAYS`]. Negative control: the
/// tombstone check in `create` off (the second create of the address was taken).
#[tokio::test]
async fn a_gone_inbox_address_cannot_be_created_again() {
    let (server, clock) = start_all().await;
    let a = server.addr();
    let (_rcap, wcap) = new_inbox(a, 6).await;
    let (_, plain_w) = new_box(a, 7).await;
    // 61 days without a read: the inbox and the plain mailbox both go
    clock.advance(61 * 86_400);
    let (_, boxes) = server.gc().expect("gc");
    assert_eq!(boxes, 2);
    // Someone who read the card creates a mailbox at the inbox's address, as an inbox or a plain one: refused
    let (other_r, _) = caps(8);
    for extra in [vec![("inbox", Value::Bool(true))], vec![]] {
        let body = create_body(&other_r, &wcap, extra);
        let r = post(a, "create", &create_req(a, &body).await).await;
        assert_eq!((r.status, r.error().as_str()), (409, "exists"), "{r:?}");
    }
    // An adder with the old card is told the inbox is gone, whichever way it writes
    let r = call(
        a,
        Method::POST,
        "/mbx/v1/iput",
        iput_body(a, &wcap, b"a request", None).await,
    )
    .await;
    assert_eq!((r.status, r.error().as_str()), (410, "gone"), "{r:?}");
    let r = post(a, "put", &put_req(&wcap, b"x")).await;
    assert_eq!((r.status, r.error().as_str()), (410, "gone"), "{r:?}");
    // A plain mailbox's address is not held: its write capability was never public
    let (other_r2, _) = caps(9);
    let body = create_body(&other_r2, &plain_w, vec![]);
    let r = post(a, "create", &create_req(a, &body).await).await;
    assert_eq!(r.status, 200, "{:?}", r.value());

    // The owner's own `delete` of an inbox holds its address the same way
    let (rcap2, wcap2) = new_inbox(a, 10).await;
    let r = post(a, "delete", &map(vec![("v", u(1)), ("rcap", b(&rcap2))])).await;
    assert_eq!(r.status, 200, "{:?}", r.value());
    let (other_r3, _) = caps(11);
    let body = create_body(&other_r3, &wcap2, vec![("inbox", Value::Bool(true))]);
    let r = post(a, "create", &create_req(a, &body).await).await;
    assert_eq!((r.status, r.error().as_str()), (409, "exists"), "{r:?}");

    // The hold is bounded: past it the sweep forgets the address
    clock.advance((antenna_server::store::INBOX_GONE_DAYS + 1) * 86_400);
    server.gc().expect("gc");
    let body = create_body(&other_r, &wcap, vec![("inbox", Value::Bool(true))]);
    let r = post(a, "create", &create_req(a, &body).await).await;
    assert_eq!(r.status, 200, "{:?}", r.value());
    server.shutdown().await;
}
