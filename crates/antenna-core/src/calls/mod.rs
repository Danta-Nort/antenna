// SPDX-License-Identifier: AGPL-3.0-only
//! Calls (`docs/PROTOCOL.md` §26, `docs/proposals/CALLS.md`, experimental): credentials for TURN relays.
//!
//! A relay checks time-limited TURN REST credentials (the scheme coturn implements as `use-auth-secret`): the
//! username is `"<expiry unix s>:<label>"`, the password `base64(HMAC-SHA1(secret, username))`. A node that holds a
//! relay grant (the relay's operator, or a contact the operator granted it to) mints one ticket per call side, so the
//! other side never needs the secret. HMAC-SHA1 is what the TURN standard and coturn define for this; it comes from
//! aws-lc-rs, the same audited library our TLS uses (no custom cryptography, SPEC §15).

pub(crate) mod emoji;
pub(crate) mod grants;
pub(crate) mod recording;
pub(crate) mod registry;
pub(crate) mod ring;
pub(crate) mod sfu;

use std::{
    collections::{HashMap, HashSet},
    path::PathBuf,
    sync::{Mutex as StdMutex, atomic::AtomicU64},
};

use antenna_proto::LinkId;
use antenna_proto::call::{RelayGrant, RelayTicket, TICKET_TTL_SECS};
use antenna_proto::control::code;
use aws_lc_rs::hmac;

use crate::error::{Error, Result};

/// The calls of a session, shared by the session (the app's commands, the timers) and every link (the contact's
/// steps).
#[derive(Debug, Default)]
pub(crate) struct Hub {
    /// The calls.
    pub registry: StdMutex<registry::Registry>,
    /// The recordings (PROTOCOL §26.8), loaded from the store at first use. Lock order: after the DB.
    pub book: StdMutex<Option<recording::Book>>,
    /// Where the recordings' folders are (`<data dir>/recordings`); `None`: no recordings on this node (tests).
    pub rec_dir: Option<PathBuf>,
    /// Recordings whose steps after the call are being delivered now (one delivery at a time per recording).
    pub delivering: StdMutex<HashSet<String>>,
    /// Calls whose callee's node could not be reached: their steps wait for it (PROTOCOL §26.9). Lock order: after the
    /// registry.
    pub held: StdMutex<ring::HeldCalls>,
    /// The contacts' call steps read from this node's mailboxes whose events wait for the end of the read
    /// ([`crate::node::Session::calls_flush`], D-201): an offer and its hang-up read together end as one missed call,
    /// never a ring that stops at once. Lock order: after the registry.
    pub batch: StdMutex<HashMap<LinkId, Vec<registry::Out>>>,
    /// Unix ms until which [`Self::batch`] waits for the app's subscription: the steps the phone's extension left in
    /// the spool are read when the node opens, before the app listens to its events, and a candidate the app never
    /// heard would leave the call without a path.
    pub batch_hold_until: AtomicU64,
    /// Calls whose contact's steps came over the link (a caller that holds its offer for a connection: a build before
    /// D-201, or one that writes to no mailbox): this side's steps for them go over the link too. Lock order: after
    /// the registry.
    pub by_link: StdMutex<HashSet<[u8; 16]>>,
}

impl Hub {
    /// The calls of a session whose recordings live in `rec_dir`.
    pub(crate) fn with_recordings(rec_dir: PathBuf) -> Self {
        Hub {
            rec_dir: Some(rec_dir),
            ..Hub::default()
        }
    }
}

/// The TURN REST password for a username: `base64(HMAC-SHA1(secret, username))`, the secret taken as its characters,
/// exactly as the TURN server is configured with it.
pub fn turn_rest_password(secret: &str, username: &str) -> String {
    let key = hmac::Key::new(hmac::HMAC_SHA1_FOR_LEGACY_USE_ONLY, secret.as_bytes());
    data_encoding::BASE64.encode(hmac::sign(&key, username.as_bytes()).as_ref())
}

/// Mints a ticket for one side of one call from a grant: valid for [`TICKET_TTL_SECS`] from `now` (Unix seconds),
/// or until the grant ends if that is sooner. The username's label is random, so the relay learns nothing about who
/// calls whom from it, and two tickets of one call are not linked by it either.
pub fn mint_ticket(grant: &RelayGrant, now: u64) -> Result<RelayTicket> {
    if !grant.valid() {
        return Err(Error::new(
            code::BAD_REQUEST,
            "the relay grant is malformed",
        ));
    }
    let mut expires = now.saturating_add(TICKET_TTL_SECS);
    if let Some(until) = grant.until {
        if until <= now {
            return Err(Error::new(
                code::BAD_REQUEST,
                "the relay grant has expired; ask for a new one",
            ));
        }
        expires = expires.min(until);
    }
    let label = data_encoding::HEXLOWER.encode(&crate::crypto::random::<8>());
    let username = format!("{expires}:{label}");
    let credential = turn_rest_password(&grant.secret, &username);
    Ok(RelayTicket {
        urls: grant.urls.clone(),
        username,
        credential,
        expires,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use antenna_proto::call::GrantScope;

    fn grant(until: Option<u64>) -> RelayGrant {
        RelayGrant {
            id: "family".into(),
            rev: 1,
            urls: vec![
                "turn:relay.example.com:3478?transport=udp".into(),
                "turns:relay.example.com:443?transport=tcp".into(),
            ],
            secret: "9f".repeat(32),
            scope: GrantScope::Any,
            until,
        }
    }

    #[test]
    fn the_password_is_the_turn_rest_hmac() {
        // Vectors computed independently: Python `base64(hmac.new(secret, username, sha1))`. The same vector is in
        // tools/calls-check/main_test.go, whose credentials a real coturn accepts (CALLS.md §7).
        assert_eq!(
            turn_rest_password(&"9f".repeat(32), "1790043200:5f2c9a1e0b7d4c33"),
            "MZA3N6TRKDqXdn8RR8vvETxeF9s="
        );
        assert_eq!(
            turn_rest_password(&"b3f1c0de".repeat(4), "1790000000:check"),
            "wtilp6jakm2tTGhKwIRPuIyPlUU="
        );
    }

    #[test]
    fn a_ticket_lasts_the_ticket_ttl_and_names_its_expiry() {
        let now = 1_790_000_000;
        let t = mint_ticket(&grant(None), now).unwrap();
        assert!(t.valid());
        assert_eq!(t.expires, now + TICKET_TTL_SECS);
        assert!(t.username.starts_with(&format!("{}:", t.expires)));
        assert_eq!(
            t.credential,
            turn_rest_password(&"9f".repeat(32), &t.username)
        );
        assert_eq!(t.urls, grant(None).urls);
        // A random label: two tickets of one call are not linked by their usernames.
        let t2 = mint_ticket(&grant(None), now).unwrap();
        assert_ne!(t.username, t2.username);
    }

    #[test]
    fn a_grant_that_ends_sooner_caps_the_ticket_and_an_ended_one_mints_nothing() {
        let now = 1_790_000_000;
        assert_eq!(
            mint_ticket(&grant(Some(now + 60)), now).unwrap().expires,
            now + 60
        );
        let e = mint_ticket(&grant(Some(now)), now).unwrap_err();
        assert_eq!(e.code, code::BAD_REQUEST);
        let mut bad = grant(None);
        bad.secret = "short".into();
        assert!(mint_ticket(&bad, now).is_err());
    }
}
