// SPDX-License-Identifier: AGPL-3.0-only
//! The first message to an `@name` through the server (PROTOCOL §29.8, D-190; experimental).
//!
//! Adding someone by `@name` used to need the person's app in the front: the adder paired live with the name's
//! address endpoint, and its first text waited with a clock while the person's phone slept. Here the adder never
//! waits for the person, Signal's way:
//!
//! 1. **The person** publishes, next to its name, an address card: a libsignal identity with a signed prekey and an
//!    ML-KEM-1024 last-resort prekey, and a request inbox (a mailbox anyone who knows the name may write to, each write
//!    for a proof of work, with a push target).
//! 2. **The adder** starts a libsignal session from the card (PQXDH; libsignal checks the prekeys' signatures), and
//!    puts its request (its side of the new link, its mailbox, a commitment to a nonce) and its first texts into the
//!    inbox as `PreKeySignalMessage`s. The server has them at once: the adder's clock goes (D-181), whatever the person's
//!    phone does.
//! 3. **The person's node** reads the inbox when it wakes, makes the link with fresh keys of its own and holds it as a
//!    message request (CONTACTS §6.4): nothing goes back before the owner accepts.
//! 4. **Accept** puts the person's answer (its side of the link and a nonce) into the adder's mailbox; the adder makes
//!    its link from it and reveals its nonce in its first message. Both then have `TH` over both sides' keys and both
//!    nonces: commit, then the other's nonce, then reveal, as in pairing v1 (PROTOCOL §7), so the 6-digit code still
//!    catches a directory that swapped the card, with the same 1 − 10⁻⁶.
//!
//! What is new and why nothing existing fits: libsignal gives the session; a request inbox and a commitment carried
//! through two mailboxes are this protocol's. The decision, the threat analysis and what is not modelled yet are D-190.

use std::sync::{Arc, PoisonError};

use antenna_proto::{
    LinkId, ProtocolVersion, RoutingBlob,
    contact::ContactRequest,
    control::{Reply, code},
    directory::DirRecord,
    envelope::{Body, MessageType},
    link::e2e_type,
    mailbox::{CAP_VERSION, MbxCap, MbxServer},
    pairing::{Party, V2},
    request::{
        AddressCard, Hello, InboxItem, MAX_TEXTS, ReqMsg, ReqText, RevealBody, VERSION, label,
    },
};
use ed25519_dalek::{Signer, SigningKey};
use rusqlite::{Connection, OptionalExtension, params};
use zeroize::Zeroizing;

use super::{ContactState, Job, Via, saved::PendingJoin, username::OwnName};
use crate::{
    crypto,
    e2e::{self, AddressKeys, E2eExport, PairingE2e},
    error::{Error, Result},
    events::NodeEvent,
    mailbox::{self, caps, client::Origin, db as mdb},
    node::Session,
    now_ms,
    pairing::{LinkMeta, LinkSecrets, calc, check_party},
    store::PairRole,
};

/// Tables of this protocol (created with the rest of the schema, schema 25).
pub const SCHEMA: &str = r#"
CREATE TABLE IF NOT EXISTS address_keys(
  id INTEGER PRIMARY KEY CHECK (id = 1),
  endpoint BLOB NOT NULL,
  identity BLOB NOT NULL,
  reg INTEGER NOT NULL,
  spk_id INTEGER NOT NULL,
  spk BLOB NOT NULL,
  kpk_id INTEGER NOT NULL,
  kpk BLOB NOT NULL,
  inbox_url TEXT,
  card_seq INTEGER NOT NULL DEFAULT 0,
  published_seq INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE IF NOT EXISTS async_joins(
  join_id TEXT PRIMARY KEY,
  link_id BLOB NOT NULL UNIQUE,
  secrets BLOB NOT NULL,
  identity BLOB NOT NULL,
  reg INTEGER NOT NULL,
  session BLOB NOT NULL,
  peer_identity BLOB NOT NULL,
  inbox_url TEXT NOT NULL,
  inbox_seed BLOB NOT NULL,
  address BLOB NOT NULL,
  texts INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE IF NOT EXISTS async_items(
  seq INTEGER PRIMARY KEY AUTOINCREMENT,
  join_id TEXT NOT NULL,
  blob BLOB NOT NULL,
  put INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE IF NOT EXISTS async_links(
  link_id BLOB PRIMARY KEY,
  role TEXT NOT NULL,
  commit_hash BLOB NOT NULL,
  own_nonce BLOB NOT NULL,
  party_own BLOB NOT NULL,
  party_peer BLOB,
  address_identity BLOB NOT NULL,
  peer_nonce BLOB,
  replied INTEGER NOT NULL DEFAULT 0,
  done INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE IF NOT EXISTS request_texts(
  link_id BLOB NOT NULL,
  id BLOB NOT NULL,
  dir TEXT NOT NULL,
  ts INTEGER NOT NULL,
  text TEXT NOT NULL,
  item INTEGER,
  PRIMARY KEY (link_id, id)
);
"#;

/// How many times one session puts a waiting request again (D-206): 30 s doubling covers its first half hour.
const AGAIN_PER_SESSION: u32 = 6;

/// The `link` of a pending contact made through a card: no invite link, so the live retries leave it alone.
pub(crate) const ASYNC_PENDING: &str = "inbox:";
/// `async_links.role` of the adder and of the person.
const ADDER: &str = "adder";
const PERSON: &str = "person";
/// `async_links.done`: `TH` is final; the reveal did not match the commitment.
const DONE: i64 = 1;
const MISMATCH: i64 = 2;

/// The request inbox's pseudo link ID: `SHA-256("x/req/v1/inbox" ‖ ek_U)` (MAILBOX §4.2 derivations under it).
pub(crate) fn inbox_link(endpoint: &[u8; 32]) -> LinkId {
    LinkId(crypto::sha256(&[label::INBOX, endpoint]))
}

/// `SHA-256("x/req/v1/commit" ‖ n)`.
pub(crate) fn commit_of(n: &[u8; 32]) -> [u8; 32] {
    crypto::sha256(&[label::COMMIT, n])
}

/// What the adder's `@name` proof binds before `TH` exists: `SHA-256("x/req/v1/bind" ‖ link_id ‖ party_J)`. It is
/// also the person's provisional `TH` until the reveal, so the name check of CONTACTS §6.3 works unchanged.
pub(crate) fn bind_of(link: &LinkId, adder: &Party) -> [u8; 32] {
    crypto::sha256(&[label::BIND, &link.0, &crypto::lp(&calc::party_bytes(adder))])
}

/// `TH = SHA-256("x/req/v1/th" ‖ lp(IK_U) ‖ link_id ‖ lp(party_J) ‖ lp(party_P) ‖ commit ‖ n_J ‖ n_U)`.
pub(crate) fn transcript(
    address_identity: &[u8],
    link: &LinkId,
    adder: &Party,
    person: &Party,
    commit: &[u8; 32],
    n_j: &[u8; 32],
    n_u: &[u8; 32],
) -> [u8; 32] {
    crypto::sha256(&[
        label::TH,
        &crypto::lp(address_identity),
        &link.0,
        &crypto::lp(&calc::party_bytes(adder)),
        &crypto::lp(&calc::party_bytes(person)),
        commit,
        n_j,
        n_u,
    ])
}

fn arr32(v: Vec<u8>) -> Result<[u8; 32]> {
    v.try_into()
        .map_err(|_| Error::internal("db: a value is not 32 bytes"))
}

fn party_of(b: &[u8]) -> Result<Party> {
    antenna_proto::from_cbor(b).map_err(|_| Error::internal("db: a stored party"))
}

// The address's keys (the person's side)

/// The address's keys, its inbox's server, the card's `seq` and the `seq` the directory confirmed.
type StoredKeys = (AddressKeys, Option<String>, u64, u64);

fn address_keys(conn: &Connection, endpoint: &[u8; 32]) -> Result<Option<StoredKeys>> {
    let r = conn
        .query_row(
            "SELECT identity, reg, spk_id, spk, kpk_id, kpk, inbox_url, card_seq, published_seq FROM address_keys
             WHERE id = 1 AND endpoint = ?1",
            params![&endpoint[..]],
            |r| {
                Ok((
                    r.get::<_, Vec<u8>>(0)?,
                    r.get::<_, u32>(1)?,
                    r.get::<_, u32>(2)?,
                    r.get::<_, Vec<u8>>(3)?,
                    r.get::<_, u32>(4)?,
                    r.get::<_, Vec<u8>>(5)?,
                    r.get::<_, Option<String>>(6)?,
                    r.get::<_, i64>(7)?,
                    r.get::<_, i64>(8)?,
                ))
            },
        )
        .optional()?;
    Ok(r.map(
        |(identity, reg, spk_id, spk, kpk_id, kpk, url, seq, published)| {
            (
                AddressKeys {
                    identity: Zeroizing::new(identity),
                    reg,
                    spk_id,
                    spk: Zeroizing::new(spk),
                    kpk_id,
                    kpk: Zeroizing::new(kpk),
                },
                url,
                seq.max(0) as u64,
                published.max(0) as u64,
            )
        },
    ))
}

/// The current address's keys and its inbox ID, whatever its endpoint (the extension's view).
pub(crate) fn current_inbox(conn: &Connection) -> Result<Option<(LinkId, AddressKeys)>> {
    let ep: Option<Vec<u8>> = conn
        .query_row("SELECT endpoint FROM address_keys WHERE id = 1", [], |r| {
            r.get(0)
        })
        .optional()?;
    let Some(ep) = ep else { return Ok(None) };
    let ep = arr32(ep)?;
    Ok(address_keys(conn, &ep)?.map(|(k, ..)| (inbox_link(&ep), k)))
}

/// Whether this node's request inbox `inbox` has its mailbox: an epoch with a seed and a server, none of it lost.
fn inbox_alive(conn: &Connection, inbox: &LinkId) -> Result<bool> {
    Ok(mdb::current(conn, inbox)?
        .is_some_and(|e| e.bs.is_some() && !e.boxes.is_empty() && e.boxes.iter().all(|(_, g)| !g)))
}

/// Records a request inbox just created on `server` as the only epoch of `inbox`. Always epoch 0: adders derive the
/// write capability from the card's seed at epoch 0 (PROTOCOL §29.8), and a new inbox is a new seed, not a new epoch.
fn inbox_record(
    c: &Connection,
    inbox: &LinkId,
    bs: &[u8; 32],
    server: &str,
    cause: &str,
) -> Result<()> {
    mdb::forget_link(c, inbox)?;
    mdb::insert_epoch(
        c,
        &mdb::NewEpoch {
            link: inbox,
            epoch: 0,
            bs: Some(bs),
            servers: &[server.to_string()],
            cause,
            now_ms: now_ms(),
            grace_until: 0,
        },
    )?;
    mdb::set_announced(c, inbox, 0)
}

/// Whether `link` is this node's request inbox (a read of it answered `gone`: [`Session::inbox_renew`]).
pub(crate) fn is_own_inbox(conn: &Connection, link: &LinkId) -> bool {
    current_inbox(conn)
        .ok()
        .flatten()
        .is_some_and(|(id, _)| id == *link)
}

/// The mailbox IDs this node reads besides its links': its request inbox and the mailboxes of requests it sent that
/// wait for an answer.
pub(crate) fn extra_ids(conn: &Connection) -> Vec<LinkId> {
    let mut out = Vec::new();
    if let Ok(Some((id, _))) = current_inbox(conn) {
        out.push(id);
    }
    if let Ok(mut st) = conn.prepare("SELECT link_id FROM async_joins")
        && let Ok(rows) = st.query_map([], |r| r.get::<_, Vec<u8>>(0))
    {
        for r in rows.flatten() {
            if let Ok(id) = <[u8; 32]>::try_from(r) {
                out.push(LinkId(id));
            }
        }
    }
    out
}

/// The person's provisional `TH` becomes final when the adder's nonce matches its commitment (PROTOCOL §29.8). A
/// reveal that does not match is kept as a fact: the code is never shown for that link (could not verify = refuse).
pub(crate) fn apply_reveal(conn: &Connection, link: &LinkId, n: &[u8; 32]) -> Result<()> {
    let row = conn
        .query_row(
            "SELECT commit_hash, own_nonce, party_own, party_peer, address_identity FROM async_links
             WHERE link_id = ?1 AND role = ?2 AND done = 0",
            params![&link.0[..], PERSON],
            |r| {
                Ok((
                    r.get::<_, Vec<u8>>(0)?,
                    r.get::<_, Vec<u8>>(1)?,
                    r.get::<_, Vec<u8>>(2)?,
                    r.get::<_, Option<Vec<u8>>>(3)?,
                    r.get::<_, Vec<u8>>(4)?,
                ))
            },
        )
        .optional()?;
    let Some((commit, own, party_own, Some(party_peer), address_identity)) = row else {
        return Ok(());
    };
    let commit = arr32(commit)?;
    if !crypto::ct_eq(&commit_of(n), &commit) {
        tracing::warn!(
            "link {}: the adder's nonce does not match its commitment",
            &link.to_hex()[..8]
        );
        conn.execute(
            "UPDATE async_links SET done = ?2 WHERE link_id = ?1",
            params![&link.0[..], MISMATCH],
        )?;
        return Ok(());
    }
    let th = transcript(
        &address_identity,
        link,
        &party_of(&party_peer)?,
        &party_of(&party_own)?,
        &commit,
        n,
        &arr32(own)?,
    );
    conn.execute(
        "UPDATE links SET transcript_hash = ?2 WHERE link_id = ?1",
        params![&link.0[..], &th[..]],
    )?;
    conn.execute(
        "UPDATE async_links SET done = ?2, peer_nonce = ?3 WHERE link_id = ?1",
        params![&link.0[..], DONE, &n[..]],
    )?;
    Ok(())
}

/// Whether the link's security code can be shown: always, except a link made through an inbox before the reveal (or
/// after one that did not match).
pub(crate) fn code_ready(conn: &Connection, link: &LinkId) -> Result<bool> {
    let done: Option<i64> = conn
        .query_row(
            "SELECT done FROM async_links WHERE link_id = ?1",
            params![&link.0[..]],
            |r| r.get(0),
        )
        .optional()?;
    Ok(done.is_none_or(|d| d == DONE))
}

/// The texts a request carried, as history items, oldest first: the adder's own (`out`) are `in_mailbox` once on the
/// server and `waiting` before, `delivered` once the link is made; the person's (`in`) are `received`.
pub(crate) fn request_items(
    conn: &Connection,
    link: &LinkId,
) -> Vec<antenna_proto::control::HistoryItem> {
    let linked = conn
        .query_row(
            "SELECT 1 FROM links WHERE link_id = ?1",
            params![&link.0[..]],
            |_| Ok(()),
        )
        .optional()
        .ok()
        .flatten()
        .is_some();
    let Ok(mut st) = conn.prepare(
        "SELECT t.id, t.dir, t.ts, t.text, i.put FROM request_texts t LEFT JOIN async_items i ON i.seq = t.item
         WHERE t.link_id = ?1 ORDER BY t.ts, t.id",
    ) else {
        return vec![];
    };
    let rows = st.query_map(params![&link.0[..]], |r| {
        Ok((
            r.get::<_, Vec<u8>>(0)?,
            r.get::<_, String>(1)?,
            r.get::<_, i64>(2)?,
            r.get::<_, String>(3)?,
            r.get::<_, Option<i64>>(4)?,
        ))
    });
    let Ok(rows) = rows else { return vec![] };
    rows.flatten()
        .map(|(id, dir, ts, text, put)| {
            let status = match (dir.as_str(), linked, put) {
                ("in", ..) => "received",
                (_, true, _) => "delivered",
                (_, false, Some(1)) => "in_mailbox",
                _ => "waiting",
            };
            antenna_proto::control::HistoryItem {
                seq: 0,
                id: format!("request-{}", data_encoding::HEXLOWER.encode(&id)),
                direction: dir.clone(),
                kind: "text".into(),
                text,
                ts: ts.max(0) as u64,
                local_ms: ts.max(0) as u64,
                lamport: 0,
                status: status.into(),
                receipt: None,
                via_agent: None,
                to: None,
                to_agent: None,
                topic: None,
                unread: false,
                no_agent: false,
                urgent: false,
                wake: None,
                silent: false,
                read_ms: None,
                reactions: vec![],
                reply: None,
                forwarded: false,
                edited_ms: None,
                deleted: false,
            }
        })
        .collect()
}

/// The link a pending contact made through a card will have.
pub(crate) fn pending_link(conn: &Connection, join: &str) -> Option<LinkId> {
    conn.query_row(
        "SELECT link_id FROM async_joins WHERE join_id = ?1",
        params![join],
        |r| r.get::<_, Vec<u8>>(0),
    )
    .optional()
    .ok()
    .flatten()
    .and_then(|v| <[u8; 32]>::try_from(v).ok())
    .map(LinkId)
}

/// The link is made on the adder's side: what the request carried goes again as the link's own messages, oldest
/// first, ahead of what still waits (D-206). A request's texts are kept apart from the history on the person's side
/// (no agent, no inbox, no receipt sees them), so a contact that accepted at once, an agent above all, never read
/// them; and a text encrypted for the inbox but not on the server yet when the answer came was dropped with the
/// request's items while the chat said `delivered`. As ordinary messages they reach the person's chat and agents,
/// with their real delivery state; the person's node drops its carried copy when the same text arrives
/// ([`carried_arrived`]).
fn carried_into_waiting(conn: &Connection, link: &LinkId) -> Result<()> {
    let mut texts: Vec<(i64, String)> = {
        let mut st = conn.prepare(
            "SELECT ts, text FROM request_texts WHERE link_id = ?1 AND dir = 'out' ORDER BY ts, id",
        )?;
        let rows = st.query_map(params![&link.0[..]], |r| Ok((r.get(0)?, r.get(1)?)))?;
        rows.collect::<rusqlite::Result<_>>()?
    };
    if texts.is_empty() {
        return Ok(());
    }
    {
        let mut st = conn.prepare(
            "SELECT created_ms, text FROM waiting_messages WHERE link_id = ?1 ORDER BY seq",
        )?;
        let rows = st.query_map(params![&link.0[..]], |r| Ok((r.get(0)?, r.get(1)?)))?;
        for r in rows {
            texts.push(r?);
        }
    }
    // Stable: a carried text comes before a waiting one written in the same millisecond
    texts.sort_by_key(|(ts, _)| *ts);
    conn.execute(
        "DELETE FROM waiting_messages WHERE link_id = ?1",
        params![&link.0[..]],
    )?;
    conn.execute(
        "DELETE FROM request_texts WHERE link_id = ?1 AND dir = 'out'",
        params![&link.0[..]],
    )?;
    for (ts, text) in texts {
        conn.execute(
            "INSERT INTO waiting_messages(join_id, link_id, text, created_ms) VALUES (NULL, ?1, ?2, ?3)",
            params![&link.0[..], text, ts],
        )?;
    }
    Ok(())
}

/// The person's side: the contact's texts arrived as messages of the link's history; the copies its request carried
/// go (the oldest with the same text, one each), so the chat shows each text once (D-206).
pub(crate) fn carried_arrived(conn: &Connection, link: &LinkId, texts: &[&str]) {
    for t in texts {
        let r = conn.execute(
            "DELETE FROM request_texts WHERE rowid = (SELECT rowid FROM request_texts
               WHERE link_id = ?1 AND dir = 'in' AND text = ?2 ORDER BY ts, id LIMIT 1)",
            params![&link.0[..], t],
        );
        if let Err(e) = r {
            tracing::warn!("link {}: a carried text: {e}", &link.to_hex()[..8]);
        }
    }
}

/// A pending contact that went (cancelled, expired): its half of the link goes with it.
pub(crate) fn forget_join(conn: &Connection, join: &str) -> Result<()> {
    if let Some(link) = pending_link(conn, join) {
        forget_link(conn, &link)?;
        mdb::forget_link(conn, &link)?;
    }
    conn.execute("DELETE FROM async_items WHERE join_id = ?1", params![join])?;
    conn.execute("DELETE FROM async_joins WHERE join_id = ?1", params![join])?;
    Ok(())
}

/// A link that went: what this protocol kept about it.
pub(crate) fn forget_link(conn: &Connection, link: &LinkId) -> Result<()> {
    conn.execute(
        "DELETE FROM async_links WHERE link_id = ?1",
        params![&link.0[..]],
    )?;
    conn.execute(
        "DELETE FROM request_texts WHERE link_id = ?1",
        params![&link.0[..]],
    )?;
    Ok(())
}

/// What became of one blob of the inbox or of a request's answer mailbox.
pub(crate) enum InboxTaken {
    /// Taken (or a duplicate): acknowledged.
    Done,
    /// Junk, or refused for good: acknowledged and dropped, nothing shown.
    Garbage,
    /// Not now: it and what follows wait.
    Stop,
}

/// The extension's cheap look at a blob of this node's inbox (MAILBOX §6.5): `true` keeps it for the app (and the
/// notification says "New message request"), `false` drops it silently. Only the outer layer and, for a request, one
/// decryption in memory: nothing is written, nothing is notified for junk.
pub(crate) fn extension_keeps(
    conn: &Connection,
    b: &mdb::Readable,
    blob: &[u8],
    links: &dyn Fn(&LinkId) -> bool,
) -> bool {
    let Some(ct) = caps::open(&b.kbox, &b.link, b.epoch, blob) else {
        return false;
    };
    let Ok(item) = antenna_proto::from_cbor::<InboxItem>(&ct) else {
        return false;
    };
    if !item.valid() {
        return false;
    }
    let link = LinkId(item.link);
    // A later text of a request this node already holds: the app's to decrypt in its session
    if links(&link) {
        return true;
    }
    let Ok(Some((_, keys))) = current_inbox(conn) else {
        return false;
    };
    let (a, b2) = e2e::address_names(&link);
    matches!(
        keys.open_first(&a, &b2, &item.msg)
            .ok()
            .and_then(|(_, pt, _)| antenna_proto::from_cbor::<ReqMsg>(&pt).ok()),
        Some(ReqMsg::Hello(h)) if h.valid()
    )
}

impl Session {
    fn relay_hint(&self) -> Option<String> {
        match &self.cfg.net.relay {
            crate::transport::RelayConfig::Custom(u) => Some(u.to_string()),
            _ => None,
        }
    }

    /// The person's side: the card of a published name, with its inbox (PROTOCOL §29.8). Keys and the inbox are made
    /// once per address key; the card is published again when it changed or the directory has not confirmed it. A
    /// node without a mailbox, or whose server or directory does not take inboxes or cards (older servers), publishes
    /// none: people then add the name live, as before.
    ///
    /// An inbox the server lost (60 days without a read, MAILBOX §4.7, or one whose mailbox this node no longer has)
    /// is made again under a fresh seed, with the same keys, and the card goes again with its address: otherwise
    /// nobody could send this name a request any more, and nothing would say so.
    pub(super) async fn card_publish(self: &Arc<Self>, n: &OwnName, force: bool) -> Result<()> {
        let _one = self.contacts.card_one.lock().await;
        let settings = self.mbx.settings();
        let Some(server) = settings
            .servers
            .first()
            .cloned()
            .filter(|_| settings.enabled)
        else {
            return Ok(());
        };
        let key = SigningKey::from_bytes(&n.ek);
        let ep = key.verifying_key().to_bytes();
        let inbox = inbox_link(&ep);
        let have = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            address_keys(db.conn(), &ep)?
        };
        let alive = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            inbox_alive(db.conn(), &inbox)?
        };
        let (keys, seq, published) = match have {
            Some((k, Some(url), seq, published)) if url == server && alive => (k, seq, published),
            Some((k, Some(url), seq, _)) if url == server => {
                // The server lost the inbox: a new one, the same keys, and the card again with its new address
                let Some(bs) = self.inbox_create(&server, &inbox).await? else {
                    return Ok(());
                };
                let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
                let c = db.conn();
                inbox_record(c, &inbox, &bs, &server, "gone")?;
                // Until the directory confirms the new card, every start publishes it again
                c.execute("UPDATE address_keys SET published_seq = 0 WHERE id = 1", [])?;
                drop(db);
                self.mbx.changed.notify_waiters();
                tracing::info!("@name: the request inbox was gone on the server: a new one");
                (k, seq, 0)
            }
            _ => {
                // New keys and a new inbox (a new name, a new server, or the first time)
                let keys = AddressKeys::generate()?;
                let Some(bs) = self.inbox_create(&server, &inbox).await? else {
                    return Ok(());
                };
                let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
                let c = db.conn();
                // The previous address's inbox is no longer read
                if let Ok(Some((old, _))) = current_inbox(c) {
                    mdb::forget_link(c, &old)?;
                }
                inbox_record(c, &inbox, &bs, &server, "inbox")?;
                let old_seq: i64 = c
                    .query_row("SELECT card_seq FROM address_keys WHERE id = 1", [], |r| {
                        r.get(0)
                    })
                    .optional()?
                    .unwrap_or(0);
                c.execute(
                    "INSERT OR REPLACE INTO address_keys(id, endpoint, identity, reg, spk_id, spk, kpk_id, kpk,
                       inbox_url, card_seq, published_seq) VALUES (1, ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, 0)",
                    params![
                        &ep[..],
                        &keys.identity[..],
                        keys.reg,
                        keys.spk_id,
                        &keys.spk[..],
                        keys.kpk_id,
                        &keys.kpk[..],
                        server,
                        old_seq
                    ],
                )?;
                drop(db);
                self.mbx.changed.notify_waiters();
                (keys, old_seq.max(0) as u64, 0)
            }
        };
        if !force && published == seq && seq > 0 {
            return Ok(());
        }
        let bs = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            mdb::current(db.conn(), &inbox)?
                .and_then(|e| e.bs)
                .ok_or_else(|| Error::internal("no inbox epoch"))?
        };
        let ws = caps::read_keys(&bs, &inbox, 0, 1).ws;
        let public = keys.public()?;
        let seq = seq + 1;
        let card = AddressCard {
            v: VERSION,
            name: n.name.clone(),
            identity: public.identity,
            reg: keys.reg,
            spk_id: keys.spk_id,
            spk: public.spk,
            spk_sig: public.spk_sig,
            kpk_id: keys.kpk_id,
            kpk: public.kpk,
            kpk_sig: public.kpk_sig,
            inbox: MbxServer::from_spec(&server).unwrap_or(MbxServer {
                url: server.clone(),
                pin: None,
            }),
            seed: *ws,
            seq,
            created: now_ms() / 1000,
        };
        self.db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .conn()
            .execute(
                "UPDATE address_keys SET card_seq = ?1 WHERE id = 1",
                params![seq as i64],
            )?;
        if self.directory()?.card_put(&key, &card).await? {
            self.db
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .conn()
                .execute(
                    "UPDATE address_keys SET published_seq = ?1 WHERE id = 1",
                    params![seq as i64],
                )?;
            tracing::info!("@name: the address card is published");
        } else {
            tracing::info!("@name: the directory takes no address cards yet");
        }
        Ok(())
    }

    /// A new request inbox on `server` under a fresh seed; `None` when the server takes no inboxes (an older one
    /// answers `bad_request`). The seed is new random bytes every time, so the new address is unrelated to any earlier
    /// one; a server that holds the address anyway answers `exists`, and the next try draws another seed.
    async fn inbox_create(&self, server: &str, inbox: &LinkId) -> Result<Option<crypto::Secret32>> {
        let bs = crypto::random_secret();
        let rk = caps::read_keys(&bs, inbox, 0, 1);
        let client = self.mbx.client()?;
        match client
            .create_inbox(
                server,
                &caps::read_id(&rk.rcaps[0]),
                &caps::write_id(&rk.write.wcaps[0]),
            )
            .await
        {
            Ok(()) => Ok(Some(bs)),
            Err(mailbox::client::Fail::Refused(c)) if c == "bad_request" => {
                tracing::info!("@name: the mailbox server takes no request inboxes yet");
                Ok(None)
            }
            Err(f) => Err(f.into()),
        }
    }

    /// The server lost this node's request inbox (a read answered `gone`): a task makes a new one and publishes the
    /// card again ([`Self::card_publish`]), one at a time, and tries again after the pending contacts' backoff while it
    /// fails. The pause also holds between two losses, so a server that keeps answering `gone` gets at most one new
    /// inbox per pause.
    pub(crate) fn inbox_renew(self: &Arc<Self>) {
        {
            let mut r = self
                .contacts
                .inbox_renew
                .lock()
                .unwrap_or_else(PoisonError::into_inner);
            if r.0 {
                return;
            }
            r.0 = true;
        }
        let me = self.clone();
        tokio::spawn(async move {
            let (min, max) = (
                me.cfg.contacts_retry_min.as_millis() as u64,
                me.cfg.contacts_retry_max.as_millis() as u64,
            );
            loop {
                let next = me
                    .contacts
                    .inbox_renew
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .1;
                let now = now_ms();
                if next > now {
                    tokio::time::sleep(std::time::Duration::from_millis(next - now)).await;
                }
                if me.is_closed() {
                    break;
                }
                {
                    let mut r = me
                        .contacts
                        .inbox_renew
                        .lock()
                        .unwrap_or_else(PoisonError::into_inner);
                    r.2 = if r.2 == 0 { min } else { (r.2 * 2).min(max) };
                    r.1 = now_ms() + r.2;
                }
                let n = match me.own_name() {
                    Ok(Some(n))
                        if (n.state == "shown" || n.state == super::support::SERVICE_STATE)
                            && n.published_seq == n.seq =>
                    {
                        n
                    }
                    _ => break,
                };
                match me.card_publish(&n, false).await {
                    Ok(()) => break,
                    Err(e) => tracing::info!("@name: no new request inbox yet: {}", e.code),
                }
            }
            me.contacts
                .inbox_renew
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .0 = false;
        });
    }

    /// The adder's side (PROTOCOL §29.8): whether this card can be used now. The inbox's server must be one this node
    /// may write to (an adder holds the request at levels 1–2, so only its own or trusted servers, MAILBOX §4.10), and
    /// this node needs a mailbox of its own for the answer.
    pub(super) fn card_usable(&self, card: &AddressCard) -> bool {
        let s = self.mbx.settings();
        let spec = card.inbox.to_spec();
        let own = |u: &str| {
            s.servers
                .iter()
                .chain(&s.trusted)
                .any(|o| mailbox::client::base(o) == mailbox::client::base(u))
        };
        s.enabled
            && !s.servers.is_empty()
            && mailbox::client::url_allowed(&spec, Origin::Contact, self.mbx.cfg.http_loopback)
            && own(&spec)
    }

    /// The adder's side: the request into the name's inbox; the contact is `pending` until the person accepts, and
    /// the texts written to it go after the request at once (at most three).
    #[allow(
        clippy::too_many_arguments,
        reason = "the adder's request is made of the name, the card and the owner's choices"
    )]
    pub(super) async fn add_by_card(
        self: &Arc<Self>,
        rec: &DirRecord,
        card: &AddressCard,
        user: &str,
        trust: u8,
        label_: Option<String>,
        name: String,
    ) -> Result<Reply> {
        let settings = self.mbx.settings();
        let server = settings
            .servers
            .first()
            .cloned()
            .ok_or_else(|| Error::new(code::NETWORK, "no mailbox server for the answer"))?;
        let client = self.mbx.client()?;
        let link = LinkId(crypto::random::<32>());
        let (a, b) = e2e::address_names(&link);
        let secrets = LinkSecrets::generate();
        let (idk, reg) = e2e::new_identity();
        let identity_pub = idk.identity_key().serialize().to_vec();
        let mut session = PairingE2e::new(idk, reg, &b, &a, &card.identity)?;
        session.process_card(card).map_err(|_| {
            Error::new(
                code::DIRECTORY_UNREACHABLE,
                "the name's card does not verify",
            )
        })?;
        let party = secrets.party(identity_pub, self.relay_hint());
        // The adder's mailbox of the link, for the answer (epoch 0, announced by the request itself)
        let bs = crypto::random_secret();
        let rk = caps::read_keys(&bs, &link, 0, 1);
        client
            .create(
                &server,
                &caps::read_id(&rk.rcaps[0]),
                &caps::write_id(&rk.write.wcaps[0]),
            )
            .await?;
        let now = now_ms();
        let grace = now.saturating_add(mailbox::GRACE.as_millis() as u64);
        let cap = MbxCap {
            v: CAP_VERSION,
            epoch: 0,
            seed: Some(*rk.ws),
            servers: vec![MbxServer::from_spec(&server).unwrap_or(MbxServer {
                url: server.clone(),
                pin: None,
            })],
            grace_until: grace,
        };
        let n_j = crypto::random_secret();
        let commit = commit_of(&n_j);
        let bind = bind_of(&link, &party);
        let (username, proof) = match self.own_name()? {
            Some(n) if n.state == "shown" => {
                let sig = SigningKey::from_bytes(&n.ek)
                    .sign(&antenna_proto::contact::proof_bytes(&link.0, &bind))
                    .to_bytes();
                (Some(n.name), Some(sig))
            }
            _ => (None, None),
        };
        let mut cut = name.len().min(antenna_proto::contact::MAX_NAME);
        while !name.is_char_boundary(cut) {
            cut -= 1;
        }
        let hello = Hello {
            v: VERSION,
            party: party.clone(),
            mbx: cap,
            name: name[..cut].to_string(),
            username,
            proof,
            commit,
            features: antenna_proto::link::advertised_for(
                &self.mbx.experimental(),
                self.cfg.service_address.is_some(),
            ),
        };
        let enc = session.encrypt(&antenna_proto::to_cbor(&ReqMsg::Hello(Box::new(hello)))?)?;
        let ex = session.export()?;
        let blob = inbox_blob(card, &rec.endpoint, &link, &enc.bytes)?;
        let p = PendingJoin {
            id: data_encoding::BASE32_NOPAD
                .encode(&crypto::random::<5>())
                .to_ascii_lowercase(),
            link: Zeroizing::new(format!("{ASYNC_PENDING}{}", link.to_hex())),
            trust,
            label: label_
                .filter(|l| !l.trim().is_empty())
                .unwrap_or_else(|| format!("@{user}")),
            name: name[..cut].to_string(),
            scanned: false,
            username: Some(user.to_string()),
            created_ms: now,
            next_ms: u64::MAX / 2,
            backoff_ms: 0,
            expires_ms: now + super::run::PENDING_LIFE.as_millis() as u64,
        };
        {
            let mut db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            db.pending_save(&p)?;
            let tx = db.tx()?;
            mdb::insert_epoch(
                &tx,
                &mdb::NewEpoch {
                    link: &link,
                    epoch: 0,
                    bs: Some(&bs),
                    servers: std::slice::from_ref(&server),
                    cause: "first",
                    now_ms: now,
                    grace_until: 0,
                },
            )?;
            mdb::set_announced(&tx, &link, 0)?;
            tx.execute(
                "INSERT INTO async_joins(join_id, link_id, secrets, identity, reg, session, peer_identity, inbox_url,
                   inbox_seed, address) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)",
                params![
                    p.id,
                    &link.0[..],
                    &secrets.to_bytes()[..],
                    &ex.identity_keypair[..],
                    ex.registration_id,
                    &ex.session_record[..],
                    &ex.remote_identity[..],
                    card.inbox.to_spec(),
                    &card.seed[..],
                    &rec.endpoint[..]
                ],
            )?;
            tx.execute(
                "INSERT INTO async_links(link_id, role, commit_hash, own_nonce, party_own, address_identity)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
                params![
                    &link.0[..],
                    ADDER,
                    &commit[..],
                    &n_j[..],
                    antenna_proto::to_cbor(&party)?,
                    &card.identity[..]
                ],
            )?;
            tx.execute(
                "INSERT INTO async_items(join_id, blob) VALUES (?1, ?2)",
                params![p.id, blob],
            )?;
            tx.commit()?;
        }
        let _ = self.events.send(NodeEvent::ContactState {
            link: None,
            contact: p.label.clone(),
            state: "pending",
            verified: false,
        });
        self.mbx.changed.notify_waiters();
        // The request goes now; anything not put yet goes with the next round
        let one = self.contacts.async_one.lock().await;
        let put = self.async_put(&p.id).await;
        drop(one);
        if let Err(e) = put {
            tracing::info!("pending contact {}: the request waits: {}", p.id, e.code);
        }
        self.contacts.kick.notify_one();
        Ok(Reply::Pending(self.pending_info(&p)))
    }

    /// The texts written to pending contacts made through a card go after their request (at most three), and what is
    /// not on the server yet is put. Part of the contacts round.
    pub(super) async fn async_round(self: &Arc<Self>) {
        let joins: Vec<String> = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            let st = db.conn().prepare("SELECT join_id FROM async_joins");
            match st {
                Ok(mut st) => st
                    .query_map([], |r| r.get::<_, String>(0))
                    .map(|rows| rows.flatten().collect())
                    .unwrap_or_default(),
                Err(_) => vec![],
            }
        };
        for j in joins {
            let _one = self.contacts.async_one.lock().await;
            if let Err(e) = self.async_texts(&j) {
                tracing::warn!("pending contact {j}: texts: {}", e.code);
            }
            match self.async_put(&j).await {
                Ok(()) => self.async_again(&j).await,
                Err(e) => tracing::debug!("pending contact {j}: not on the server yet: {}", e.code),
            }
        }
    }

    /// A request on the server that still has no answer goes again, with the pending contacts' backoff (30 s
    /// doubling to 15 minutes, CONTACTS §4.1), at most [`AGAIN_PER_SESSION`] times a session. The person's node takes
    /// it as a duplicate; if its owner accepted, the answer goes again (D-206): an answer the adder never read (its
    /// mailbox lost it, a phone's spool dropped it) no longer leaves the contact pending for good. The same item under a
    /// fresh outer layer, so it tells the server and the person nothing new.
    async fn async_again(self: &Arc<Self>, join: &str) {
        let now = now_ms();
        let (min, max) = (
            self.cfg.contacts_retry_min.as_millis() as u64,
            self.cfg.contacts_retry_max.as_millis() as u64,
        );
        {
            let mut m = self
                .contacts
                .async_again
                .lock()
                .unwrap_or_else(PoisonError::into_inner);
            let e = m.entry(join.to_string()).or_insert((now + min, min, 0));
            if e.0 > now || e.2 >= AGAIN_PER_SESSION {
                return;
            }
            e.1 = (e.1 * 2).min(max);
            e.0 = now + e.1;
            e.2 += 1;
        }
        let row = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            db.conn()
                .query_row(
                    "SELECT j.inbox_url, j.inbox_seed, j.address, i.blob FROM async_joins j
                     JOIN async_items i ON i.join_id = j.join_id WHERE j.join_id = ?1 ORDER BY i.seq LIMIT 1",
                    params![join],
                    |r| {
                        Ok((
                            r.get::<_, String>(0)?,
                            r.get::<_, Vec<u8>>(1)?,
                            r.get::<_, Vec<u8>>(2)?,
                            r.get::<_, Vec<u8>>(3)?,
                        ))
                    },
                )
                .optional()
        };
        let Ok(Some((url, seed, address, blob))) = row else {
            return;
        };
        let (Ok(seed), Ok(address)) = (arr32(seed), arr32(address)) else {
            return;
        };
        let inbox = inbox_link(&address);
        let wk = caps::write_keys(&seed, &inbox, 0, 1);
        // Sealed again under a fresh salt: the server refuses the same `put` bytes twice in a proof's window, and the
        // person's node takes the same item inside as the duplicate it is
        let Some(item) = caps::open(&wk.kbox, &inbox, 0, &blob) else {
            return;
        };
        let blob = caps::seal(&wk.kbox, &inbox, 0, &item);
        let Ok(client) = self.mbx.client() else {
            return;
        };
        match client.iput(&url, &wk.wcaps[0], &blob, true).await {
            Ok(()) => tracing::info!("pending contact {join}: the request went again"),
            Err(e) => tracing::debug!("pending contact {join}: the request again: {}", e.code()),
        }
    }

    /// The owner's text to the pending contact `contact` made through a card, kept by `hold_send` a moment ago, goes
    /// into the name's inbox now rather than with the loop's next round (D-190: the first tick is the server's). The
    /// text as the history shows it (`request-<id>`, `in_mailbox` once on the server), or `None` when the contact is
    /// not such a contact or the request already carries its three texts (the text then waits for Accept).
    pub(crate) async fn async_send_now(
        self: &Arc<Self>,
        contact: &str,
        text: &str,
    ) -> Option<antenna_proto::control::HistoryItem> {
        let (join, link) = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            let p = db.pending_find(contact).ok().flatten()?;
            if !is_async(&p) {
                return None;
            }
            let link = pending_link(db.conn(), &p.id)?;
            (p.id, link)
        };
        let one = self.contacts.async_one.lock().await;
        if let Err(e) = self.async_texts(&join) {
            tracing::warn!("pending contact {join}: texts: {}", e.code);
        }
        if let Err(e) = self.async_put(&join).await {
            tracing::debug!("pending contact {join}: not on the server yet: {}", e.code);
        }
        drop(one);
        self.request_items(&link)
            .into_iter()
            .rev()
            .find(|m| m.direction == "out" && m.text == text)
    }

    fn async_texts(&self, join: &str) -> Result<()> {
        let mut db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        let waiting = db.waiting_of(Some(join), None)?;
        if waiting.is_empty() {
            return Ok(());
        }
        let row = db
            .conn()
            .query_row(
                "SELECT link_id, identity, reg, session, peer_identity, inbox_seed, address, texts
                 FROM async_joins WHERE join_id = ?1",
                params![join],
                |r| {
                    Ok((
                        r.get::<_, Vec<u8>>(0)?,
                        r.get::<_, Vec<u8>>(1)?,
                        r.get::<_, u32>(2)?,
                        r.get::<_, Vec<u8>>(3)?,
                        r.get::<_, Vec<u8>>(4)?,
                        r.get::<_, Vec<u8>>(5)?,
                        r.get::<_, Vec<u8>>(6)?,
                        r.get::<_, i64>(7)?,
                    ))
                },
            )
            .optional()?;
        let Some((link, identity, reg, sess, peer, seed, address, texts)) = row else {
            return Ok(());
        };
        let link = LinkId(arr32(link)?);
        let (a, b) = e2e::address_names(&link);
        let ex = E2eExport {
            identity_keypair: Zeroizing::new(identity),
            registration_id: reg,
            session_record: Zeroizing::new(sess),
            remote_identity: peer,
        };
        let mut session = PairingE2e::restore(&ex, &b, &a)?;
        let room = (MAX_TEXTS as i64).saturating_sub(texts).max(0) as usize;
        let seed = arr32(seed)?;
        let address = arr32(address)?;
        let tx = db.tx()?;
        let mut sent = 0i64;
        for w in waiting.into_iter().take(room) {
            let t = ReqText {
                id: crypto::random::<16>(),
                ts: w.created_ms,
                text: w.text.clone(),
            };
            if !t.valid() {
                continue;
            }
            let enc = session.encrypt(&antenna_proto::to_cbor(&ReqMsg::Text(t.clone()))?)?;
            let blob = inbox_blob_raw(&seed, &address, &link, &enc.bytes)?;
            tx.execute(
                "INSERT INTO async_items(join_id, blob) VALUES (?1, ?2)",
                params![join, blob],
            )?;
            let item = tx.last_insert_rowid();
            tx.execute(
                "INSERT OR IGNORE INTO request_texts(link_id, id, dir, ts, text, item) VALUES (?1, ?2, 'out', ?3, ?4, ?5)",
                params![&link.0[..], &t.id[..], t.ts as i64, t.text, item],
            )?;
            tx.execute(
                "DELETE FROM waiting_messages WHERE seq = ?1",
                params![w.seq],
            )?;
            sent += 1;
        }
        if sent > 0 {
            let ex = session.export()?;
            tx.execute(
                "UPDATE async_joins SET session = ?2, texts = texts + ?3 WHERE join_id = ?1",
                params![join, &ex.session_record[..], sent],
            )?;
        }
        tx.commit()?;
        Ok(())
    }

    /// Puts the request's items not on the server yet, in order; the first refusal stops (the rest keep their order).
    async fn async_put(self: &Arc<Self>, join: &str) -> Result<()> {
        // A write to an inbox known to be gone would only spend a proof of work and the network's share of inbox
        // writes: until the card names another inbox, only the card is looked at
        if !self.inbox_lost(join) {
            if self.async_put_items(join).await? {
                return Ok(());
            }
            self.contacts
                .card_again
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .entry(join.to_string())
                .or_insert((0, 0, false))
                .2 = true;
        }
        // The inbox of the card the request was made from is gone (its owner's node was away long enough for the
        // server to drop it): the name's card again, and everything of the request into the inbox it names now
        if self.async_card_again(join).await? {
            self.contacts
                .card_again
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .remove(join);
            if self.async_put_items(join).await? {
                return Ok(());
            }
        }
        Err(Error::network(
            "the name's request inbox is gone; its card is fetched again later",
        ))
    }

    /// Whether a write of this request found its inbox gone and the card has not named another one since.
    fn inbox_lost(&self, join: &str) -> bool {
        self.contacts
            .card_again
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .get(join)
            .is_some_and(|e| e.2)
    }

    /// Puts what of the request is not on the server yet; `false` when the server says the inbox is not there
    /// (`unknown`, or `gone` from a server that holds the address of an inbox that went).
    async fn async_put_items(self: &Arc<Self>, join: &str) -> Result<bool> {
        let (url, seed, address, link, items) = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            let c = db.conn();
            let Some((url, seed, address, link)) = c
                .query_row(
                    "SELECT inbox_url, inbox_seed, address, link_id FROM async_joins WHERE join_id = ?1",
                    params![join],
                    |r| {
                        Ok((
                            r.get::<_, String>(0)?,
                            r.get::<_, Vec<u8>>(1)?,
                            r.get::<_, Vec<u8>>(2)?,
                            r.get::<_, Vec<u8>>(3)?,
                        ))
                    },
                )
                .optional()?
            else {
                return Ok(true);
            };
            let mut st = c.prepare(
                "SELECT seq, blob FROM async_items WHERE join_id = ?1 AND put = 0 ORDER BY seq",
            )?;
            let items: Vec<(i64, Vec<u8>)> = st
                .query_map(params![join], |r| Ok((r.get(0)?, r.get(1)?)))?
                .flatten()
                .collect();
            (url, arr32(seed)?, arr32(address)?, arr32(link)?, items)
        };
        if items.is_empty() {
            return Ok(true);
        }
        let inbox = inbox_link(&address);
        let wk = caps::write_keys(&seed, &inbox, 0, 1);
        let client = self.mbx.client()?;
        let mut label_ = None;
        for (seq, blob) in items {
            match client.iput(&url, &wk.wcaps[0], &blob, true).await {
                Ok(()) => {}
                Err(mailbox::client::Fail::Unknown) => return Ok(false),
                Err(mailbox::client::Fail::Refused(c)) if c == "gone" => return Ok(false),
                Err(f) => return Err(f.into()),
            }
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            db.conn().execute(
                "UPDATE async_items SET put = 1 WHERE seq = ?1",
                params![seq],
            )?;
            label_ = db.pending_find(join)?.map(|p| p.label);
        }
        tracing::info!(
            "link {}: the request is on the server",
            &LinkId(link).to_hex()[..8]
        );
        if let Some(l) = label_ {
            let _ = self.events.send(NodeEvent::ContactState {
                link: None,
                contact: l,
                state: "pending",
                verified: false,
            });
        }
        Ok(true)
    }

    /// The inbox a request was put into is gone: fetch the name's card again and, when it names a new inbox under the
    /// same address keys, move the request there: every item is sealed again under the new inbox's outer layer and
    /// goes again (what was in the lost inbox was lost with it; the person's node takes a repeat as the duplicate it
    /// is). The name must still belong to the key the request was made for, and the card must still carry the
    /// identity the session was started with: anything else is a different person or new keys the request cannot
    /// open under, and it waits. Returns whether the request moved. At most once per pause (the pending contacts'
    /// backoff), since each try is a directory lookup.
    async fn async_card_again(self: &Arc<Self>, join: &str) -> Result<bool> {
        let now = now_ms();
        {
            let (min, max) = (
                self.cfg.contacts_retry_min.as_millis() as u64,
                self.cfg.contacts_retry_max.as_millis() as u64,
            );
            let mut m = self
                .contacts
                .card_again
                .lock()
                .unwrap_or_else(PoisonError::into_inner);
            let e = m.entry(join.to_string()).or_insert((0, 0, false));
            if e.0 > now {
                tracing::debug!("pending contact {join}: the name's card again later");
                return Ok(false);
            }
            e.1 = if e.1 == 0 { min } else { (e.1 * 2).min(max) };
            e.0 = now + e.1;
        }
        let (user, url, seed, address, identity) = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            let Some(user) = db.pending_find(join)?.and_then(|p| p.username) else {
                return Ok(false);
            };
            let Some((url, seed, address, identity)) = db
                .conn()
                .query_row(
                    "SELECT j.inbox_url, j.inbox_seed, j.address, l.address_identity FROM async_joins j
                     JOIN async_links l ON l.link_id = j.link_id WHERE j.join_id = ?1",
                    params![join],
                    |r| {
                        Ok((
                            r.get::<_, String>(0)?,
                            r.get::<_, Vec<u8>>(1)?,
                            r.get::<_, Vec<u8>>(2)?,
                            r.get::<_, Vec<u8>>(3)?,
                        ))
                    },
                )
                .optional()?
            else {
                return Ok(false);
            };
            (user, url, arr32(seed)?, arr32(address)?, identity)
        };
        let dir = self.directory()?;
        let Some(signed) = dir.lookup(&user).await? else {
            return Ok(false);
        };
        let rec = super::directory::check_record(&signed, &user)?;
        if rec.endpoint != address {
            return Ok(false);
        }
        let Some(card) = dir.card(&user).await? else {
            return Ok(false);
        };
        let card = super::directory::check_card(&card, &rec)?;
        if card.identity != identity {
            tracing::info!(
                "pending contact {join}: the name's card has new keys: the request waits"
            );
            return Ok(false);
        }
        if card.seed == seed && card.inbox.to_spec() == url {
            tracing::debug!("pending contact {join}: the name's card still names the lost inbox");
            return Ok(false);
        }
        if !self.card_usable(&card) {
            tracing::info!(
                "pending contact {join}: the name's new inbox is on a server this node does not write to"
            );
            return Ok(false);
        }
        let inbox = inbox_link(&address);
        let (old, new) = (
            caps::write_keys(&seed, &inbox, 0, 1),
            caps::write_keys(&card.seed, &inbox, 0, 1),
        );
        let mut db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        let tx = db.tx()?;
        let items: Vec<(i64, Vec<u8>)> = {
            let mut st = tx.prepare("SELECT seq, blob FROM async_items WHERE join_id = ?1")?;
            st.query_map(params![join], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect::<rusqlite::Result<_>>()?
        };
        for (seq, blob) in items {
            let Some(item) = caps::open(&old.kbox, &inbox, 0, &blob) else {
                continue;
            };
            tx.execute(
                "UPDATE async_items SET blob = ?2, put = 0 WHERE seq = ?1",
                params![seq, caps::seal(&new.kbox, &inbox, 0, &item)],
            )?;
        }
        tx.execute(
            "UPDATE async_joins SET inbox_url = ?2, inbox_seed = ?3 WHERE join_id = ?1",
            params![join, card.inbox.to_spec(), &card.seed[..]],
        )?;
        tx.commit()?;
        tracing::info!(
            "pending contact {join}: the name's inbox moved: the request goes to the new one"
        );
        Ok(true)
    }

    /// A blob of this node's inbox or of a request's answer mailbox (the mailbox's readers and the spool route here
    /// what belongs to no running link).
    pub(crate) async fn inbox_take(self: &Arc<Self>, b: &mdb::Readable, blob: &[u8]) -> InboxTaken {
        let inbox = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            current_inbox(db.conn()).ok().flatten()
        };
        match inbox {
            Some((id, keys)) if id == b.link => {
                let Some(ct) = caps::open(&b.kbox, &b.link, b.epoch, blob) else {
                    return InboxTaken::Garbage;
                };
                let Ok(item) = antenna_proto::from_cbor::<InboxItem>(&ct) else {
                    return InboxTaken::Garbage;
                };
                if !item.valid() {
                    return InboxTaken::Garbage;
                }
                self.inbox_item(LinkId(item.link), &item.msg, &keys, false)
                    .await
            }
            _ => taken(self.answer_in(b, blob).await),
        }
    }

    /// One item of the inbox, or of a request held back (`held`, CONTACTS §4.1 as amended 2026-12-05).
    pub(crate) async fn inbox_item(
        self: &Arc<Self>,
        link: LinkId,
        msg: &[u8],
        keys: &AddressKeys,
        held: bool,
    ) -> InboxTaken {
        taken(self.request_in(link, msg, keys, held).await)
    }

    /// The person's side: a request or a later text in the inbox. A request that decrypts is never dropped for the
    /// cap: past it, it is held back here (`held`: it comes from there, and stays there when there is still no room).
    async fn request_in(
        self: &Arc<Self>,
        link: LinkId,
        msg: &[u8],
        keys: &AddressKeys,
        held: bool,
    ) -> Result<InboxTaken> {
        let (a, bn) = e2e::address_names(&link);
        let known = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            db.conn()
                .query_row(
                    "SELECT 1 FROM async_links WHERE link_id = ?1 AND role = ?2",
                    params![&link.0[..], PERSON],
                    |_| Ok(()),
                )
                .optional()?
                .is_some()
        };
        if known {
            let (taken, again) = self.request_text(&link, &a, &bn, msg)?;
            // The adder put its request again: it is still waiting, so the answer it should have read never reached
            // it (D-206); an accepted request answers again, the same way
            if again && let Err(e) = self.async_reply_put(&link).await {
                tracing::info!("link {}: the answer again: {}", &link.to_hex()[..8], e.code);
            }
            return Ok(taken);
        }
        // A later item of a request held back stays with it, in order
        if !held && self.held_link(&link)? {
            return self.hold_item(&link, msg);
        }
        // A new request: from a sender that is who it says
        let Ok((session, pt, sender)) = keys.open_first(&a, &bn, msg) else {
            return Ok(InboxTaken::Garbage);
        };
        let Ok(ReqMsg::Hello(h)) = antenna_proto::from_cbor::<ReqMsg>(&pt) else {
            return Ok(InboxTaken::Garbage);
        };
        let public = keys.public()?;
        let secrets = LinkSecrets::generate();
        let mine = secrets.party(public.identity.clone(), self.relay_hint());
        if !hello_acceptable(&h, &sender, &mine) {
            return Ok(InboxTaken::Garbage);
        }
        // Within the caps of CONTACTS §4.1: past them it waits, never dropped
        if !self.request_room(&link, &h).await? {
            if held {
                return Ok(InboxTaken::Stop);
            }
            return self.hold_item(&link, msg);
        }
        let ex = session.export()?;
        let n_u = crypto::random_secret();
        let rec = secrets.record(
            PairRole::Inviter,
            LinkMeta {
                version: V2,
                via: Via::Username,
                verified: false,
                state: ContactState::Request,
                hold_trust: 1,
                accept_trust: Some(2),
            },
            None,
            link,
            bind_of(&link, &h.party),
            &h.party,
            ex,
            a.clone(),
            bn.clone(),
        );
        self.persist_link(&rec)?;
        {
            let mut db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            db.set_peer_features(&link, &antenna_proto::link::known_features(&h.features))?;
            let tx = db.tx()?;
            mdb::apply_peer(&tx, &link, &h.mbx, 0, now_ms())?;
            tx.execute(
                "INSERT INTO async_links(link_id, role, commit_hash, own_nonce, party_own, party_peer,
                   address_identity) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
                params![
                    &link.0[..],
                    PERSON,
                    &h.commit[..],
                    &n_u[..],
                    antenna_proto::to_cbor(&mine)?,
                    antenna_proto::to_cbor(&h.party)?,
                    &public.identity[..]
                ],
            )?;
            tx.commit()?;
            db.set_request_info(&link, Some(&h.name), None)?;
        }
        self.contacts
            .held
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .insert(link, ContactState::Request);
        let row = self
            .db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .link(&link)?;
        self.start_saved_link(&row).await?;
        tracing::info!(
            "link {}: a message request came through the inbox",
            &link.to_hex()[..8]
        );
        let _ = self.contacts.jobs.send(Job::Request(
            link,
            ContactRequest {
                name: h.name.clone(),
                username: h.username.clone(),
                proof: h.proof,
            },
        ));
        Ok(InboxTaken::Done)
    }

    /// A later text of a request this node holds: kept with the request (at most [`MAX_TEXTS`]). The flag: an item
    /// this node already took came again (the adder still waits), and the owner has accepted: the answer goes again.
    fn request_text(
        &self,
        link: &LinkId,
        a: &str,
        b: &str,
        msg: &[u8],
    ) -> Result<(InboxTaken, bool)> {
        let mut db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        let tx = db.tx()?;
        let got = e2e::decrypt(&tx, link, a, b, e2e_type::PREKEY, msg);
        let pt = match got {
            Ok(e2e::Decrypted::Message { plaintext, .. }) => plaintext,
            Ok(e2e::Decrypted::Duplicate) => {
                let replied: Option<bool> = tx
                    .query_row(
                        "SELECT replied FROM async_links WHERE link_id = ?1 AND role = ?2",
                        params![&link.0[..], PERSON],
                        |r| r.get(0),
                    )
                    .optional()?;
                return Ok((InboxTaken::Done, replied == Some(true)));
            }
            Err(_) => return Ok((InboxTaken::Garbage, false)),
        };
        let Ok(ReqMsg::Text(t)) = antenna_proto::from_cbor::<ReqMsg>(&pt) else {
            tx.commit()?;
            return Ok((InboxTaken::Garbage, false));
        };
        let n: i64 = tx.query_row(
            "SELECT count(*) FROM request_texts WHERE link_id = ?1 AND dir = 'in'",
            params![&link.0[..]],
            |r| r.get(0),
        )?;
        if t.valid() && (n as usize) < MAX_TEXTS {
            tx.execute(
                "INSERT OR IGNORE INTO request_texts(link_id, id, dir, ts, text) VALUES (?1, ?2, 'in', ?3, ?4)",
                params![&link.0[..], &t.id[..], t.ts as i64, t.text],
            )?;
        }
        tx.commit()?;
        drop(db);
        let _ = self.contacts.jobs.send(Job::RequestMessage(*link));
        Ok((InboxTaken::Done, false))
    }

    /// The person accepted a request that came through the inbox: its answer goes into the adder's mailbox first,
    /// before anything the link queues (PROTOCOL §29.8). `false`: the link was not made through the inbox.
    pub(crate) async fn async_accept(self: &Arc<Self>, link: &LinkId) -> Result<bool> {
        let Some(replied) = self.async_replied(link)? else {
            return Ok(false);
        };
        if !replied {
            self.async_reply_put(link).await?;
        }
        Ok(true)
    }

    /// Whether the person's answer of a request through the inbox went (`None`: not such a link).
    fn async_replied(&self, link: &LinkId) -> Result<Option<bool>> {
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        Ok(db
            .conn()
            .query_row(
                "SELECT replied FROM async_links WHERE link_id = ?1 AND role = ?2",
                params![&link.0[..], PERSON],
                |r| r.get(0),
            )
            .optional()?)
    }

    /// The person's answer (PROTOCOL §29.8 step 4) into the adder's mailbox of the link, encrypted with the link's
    /// session: on Accept, and again whenever the adder shows it never read it (it puts its request again, D-206).
    /// Each answer is a new message of the same session, so the adder opens whichever reaches it.
    async fn async_reply_put(self: &Arc<Self>, link: &LinkId) -> Result<()> {
        let row = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            db.conn()
                .query_row(
                    "SELECT own_nonce, party_own FROM async_links WHERE link_id = ?1 AND role = ?2",
                    params![&link.0[..], PERSON],
                    |r| Ok((r.get::<_, Vec<u8>>(0)?, r.get::<_, Vec<u8>>(1)?)),
                )
                .optional()?
        };
        let Some((nonce, party)) = row else {
            return Err(Error::new(
                code::NOT_FOUND,
                "not a request through the inbox",
            ));
        };
        let reply = antenna_proto::request::Reply {
            v: VERSION,
            party: party_of(&party)?,
            nonce: arr32(nonce)?,
            features: antenna_proto::link::advertised_for(
                &self.mbx.experimental(),
                self.cfg.service_address.is_some(),
            ),
        };
        let pt = antenna_proto::to_cbor(&reply)?;
        let (a, b) = e2e::address_names(link);
        let rt = self.rt(link)?;
        let (peer, ct) = {
            let mut db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            let tx = db.tx()?;
            let enc = e2e::encrypt(&tx, link, &a, &b, &pt)?;
            let peer = mdb::peer(&tx, link)?;
            tx.commit()?;
            (peer, crate::history::seal_blob(link, &enc)?.ct)
        };
        let Some(peer) = peer else {
            return Err(Error::internal("no mailbox of the adder"));
        };
        let Some(seed) = peer.seed.as_ref() else {
            return Err(Error::internal("no mailbox of the adder"));
        };
        let wk = caps::write_keys(seed, link, peer.epoch, peer.servers.len());
        let client = self.mbx.client()?;
        // Debug builds only (`--test-pairing-tamper drop_answer`): the first answer is lost on its way
        if self.cfg.pairing_tamper == crate::pairing::Tamper::DropAnswer
            && self.async_replied(link)? == Some(false)
        {
            self.db
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .conn()
                .execute(
                    "UPDATE async_links SET replied = 1 WHERE link_id = ?1",
                    params![&link.0[..]],
                )?;
            return Ok(());
        }
        let mut last = Error::network("no server of the adder's mailbox may be written to");
        for (i, url) in rt
            .shared
            .writable_servers(Some(&peer), &self.mbx.settings())
        {
            let blob = caps::seal(&wk.kbox, link, peer.epoch, &ct);
            match client.put(&url, &wk.wcaps[i], &blob, true, false).await {
                Ok(()) => {
                    self.db
                        .lock()
                        .unwrap_or_else(PoisonError::into_inner)
                        .conn()
                        .execute(
                            "UPDATE async_links SET replied = 1 WHERE link_id = ?1",
                            params![&link.0[..]],
                        )?;
                    tracing::info!(
                        "link {}: the answer is in the adder's mailbox",
                        &link.to_hex()[..8]
                    );
                    return Ok(());
                }
                Err(f) => last = f.into(),
            }
        }
        Err(last)
    }

    /// The adder's side: the person's answer in the request's mailbox makes the link (PROTOCOL §29.8).
    async fn answer_in(self: &Arc<Self>, b: &mdb::Readable, blob: &[u8]) -> Result<InboxTaken> {
        let link = b.link;
        let row = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            db.conn()
                .query_row(
                    "SELECT j.join_id, j.secrets, j.identity, j.reg, j.session, j.peer_identity, l.own_nonce,
                       l.commit_hash, l.party_own, l.address_identity
                     FROM async_joins j JOIN async_links l ON l.link_id = j.link_id WHERE j.link_id = ?1",
                    params![&link.0[..]],
                    |r| {
                        Ok((
                            r.get::<_, String>(0)?,
                            r.get::<_, Vec<u8>>(1)?,
                            r.get::<_, Vec<u8>>(2)?,
                            r.get::<_, u32>(3)?,
                            r.get::<_, Vec<u8>>(4)?,
                            r.get::<_, Vec<u8>>(5)?,
                            r.get::<_, Vec<u8>>(6)?,
                            r.get::<_, Vec<u8>>(7)?,
                            r.get::<_, Vec<u8>>(8)?,
                            r.get::<_, Vec<u8>>(9)?,
                        ))
                    },
                )
                .optional()?
        };
        let Some((
            join,
            secrets,
            identity,
            reg,
            sess,
            peer_identity,
            n_j,
            commit,
            party_own,
            address_identity,
        )) = row
        else {
            return Ok(InboxTaken::Garbage);
        };
        let Some(ct) = caps::open(&b.kbox, &b.link, b.epoch, blob) else {
            return Ok(InboxTaken::Garbage);
        };
        let routing = RoutingBlob {
            v: ProtocolVersion::CURRENT,
            link,
            ct,
        };
        let Ok((kind, bytes)) = crate::history::unseal(&routing) else {
            return Ok(InboxTaken::Garbage);
        };
        let (a, bn) = e2e::address_names(&link);
        let ex = E2eExport {
            identity_keypair: Zeroizing::new(identity),
            registration_id: reg,
            session_record: Zeroizing::new(sess),
            remote_identity: peer_identity.clone(),
        };
        let mut session = PairingE2e::restore(&ex, &bn, &a)?;
        let Ok(pt) = session.decrypt(kind, &bytes) else {
            return Ok(InboxTaken::Garbage);
        };
        let Ok(reply) = antenna_proto::from_cbor::<antenna_proto::request::Reply>(&pt) else {
            return Ok(InboxTaken::Garbage);
        };
        let mine = party_of(&party_own)?;
        // The person's side of the link speaks with the card's identity, the one the session was made with
        if reply.v != VERSION
            || !reply.party.check_lengths()
            || reply.party.identity_key != peer_identity
            || check_party(&reply.party, &mine).is_err()
        {
            return Ok(InboxTaken::Garbage);
        }
        let (p, secrets) = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            (db.pending_find(&join)?, LinkSecrets::from_bytes(&secrets)?)
        };
        let Some(p) = p else {
            return Ok(InboxTaken::Garbage);
        };
        let n_j = arr32(n_j)?;
        let th = transcript(
            &address_identity,
            &link,
            &mine,
            &reply.party,
            &arr32(commit)?,
            &n_j,
            &reply.nonce,
        );
        let rec = secrets.record(
            PairRole::Joiner,
            LinkMeta {
                version: V2,
                via: Via::Username,
                verified: false,
                state: ContactState::Active,
                hold_trust: p.trust,
                accept_trust: None,
            },
            Some(p.label.clone()),
            link,
            th,
            &reply.party,
            session.export()?,
            bn,
            a,
        );
        let label_ = self.persist_link(&rec)?;
        {
            let mut db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            db.set_peer_features(&link, &antenna_proto::link::known_features(&reply.features))?;
            if let Some(u) = &p.username {
                db.set_request_info(&link, None, Some(u))?;
            }
            db.waiting_move(&join, &link)?;
            db.pending_forget(&join)?;
            let tx = db.tx()?;
            tx.execute(
                "UPDATE async_links SET party_peer = ?2, peer_nonce = ?3, replied = 1, done = ?4 WHERE link_id = ?1",
                params![
                    &link.0[..],
                    antenna_proto::to_cbor(&reply.party)?,
                    &reply.nonce[..],
                    DONE
                ],
            )?;
            carried_into_waiting(&tx, &link)?;
            tx.execute("DELETE FROM async_items WHERE join_id = ?1", params![join])?;
            tx.execute("DELETE FROM async_joins WHERE join_id = ?1", params![join])?;
            tx.commit()?;
        }
        let row = self
            .db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .link(&link)?;
        self.start_saved_link(&row).await?;
        // The nonce goes in the adder's first message of the link: with it the person has `TH` too
        if let Ok(rt) = self.rt(&link) {
            let shared = rt.shared.clone();
            let n = n_j;
            let r = tokio::task::spawn_blocking(move || {
                shared.append(MessageType::Control, Body::Reveal(RevealBody { n }))
            })
            .await
            .map_err(|e| Error::internal(e.to_string()))?;
            if let Err(e) = r {
                tracing::warn!("link {}: reveal: {}", &link.to_hex()[..8], e.code);
            }
        }
        self.after_active(&link).await;
        tracing::info!(
            "link {}: the person accepted; the link is made",
            &link.to_hex()[..8]
        );
        let _ = self.events.send(NodeEvent::ContactState {
            link: Some(link),
            contact: label_.clone(),
            state: ContactState::Active.as_str(),
            verified: false,
        });
        let _ = self.events.send(NodeEvent::ContactAccepted {
            link,
            contact: label_,
        });
        self.contacts.kick.notify_one();
        Ok(InboxTaken::Done)
    }
}

/// A blob's fate from what reading it returned: a temporary failure waits, any other is refused for good.
fn taken(r: Result<InboxTaken>) -> InboxTaken {
    match r {
        Ok(t) => t,
        Err(e) if mailbox::temporary(e.code) || e.code == code::LOCKED => InboxTaken::Stop,
        Err(e) => {
            tracing::info!("request inbox: refused: {}", e.code);
            InboxTaken::Garbage
        }
    }
}

/// A request is taken only when its shape is right, the libsignal identity that sent it is the one it names for the
/// link (nobody presents a request under someone else's keys), and its keys are well formed and not this side's own.
fn hello_acceptable(h: &Hello, sender: &[u8], mine: &Party) -> bool {
    h.valid() && sender == h.party.identity_key.as_slice() && check_party(&h.party, mine).is_ok()
}

/// The inbox blob of one libsignal message: `InboxItem` under the inbox's outer layer (MAILBOX §4.5).
fn inbox_blob(
    card: &AddressCard,
    endpoint: &[u8; 32],
    link: &LinkId,
    msg: &[u8],
) -> Result<Vec<u8>> {
    inbox_blob_raw(&card.seed, endpoint, link, msg)
}

fn inbox_blob_raw(
    seed: &[u8; 32],
    endpoint: &[u8; 32],
    link: &LinkId,
    msg: &[u8],
) -> Result<Vec<u8>> {
    let inbox = inbox_link(endpoint);
    let wk = caps::write_keys(seed, &inbox, 0, 1);
    let ct = antenna_proto::to_cbor(&InboxItem {
        v: VERSION,
        link: link.0,
        msg: msg.to_vec(),
    })?;
    Ok(caps::seal(&wk.kbox, &inbox, 0, &ct))
}

/// The pending contacts made through a card, as the control socket shows them, keep their usual shape.
pub(crate) fn is_async(p: &PendingJoin) -> bool {
    p.link.starts_with(ASYNC_PENDING)
}

#[cfg(test)]
mod tests {
    use super::*;
    use antenna_proto::pairing::AddrHints;

    fn party(seed: u8) -> Party {
        Party {
            identity_key: vec![5; 33],
            root_ed25519: [seed; 32],
            root_mldsa65: vec![seed; antenna_proto::pairing::MLDSA65_VK_LEN],
            endpoint: [seed.wrapping_add(1); 32],
            addrs: AddrHints {
                relay: None,
                direct: vec![],
            },
        }
    }

    /// The commitment binds the adder to its nonce before it learns the person's: a man in the middle who swapped the
    /// card ran two links whose `TH` differ unless he guessed (PROTOCOL §29.8).
    #[test]
    fn th_binds_both_sides_both_nonces_and_the_card() {
        let link = LinkId([1; 32]);
        let (j, p) = (party(2), party(3));
        let n_j = [4u8; 32];
        let c = commit_of(&n_j);
        let th = transcript(&[9; 33], &link, &j, &p, &c, &n_j, &[5; 32]);
        assert_eq!(th, transcript(&[9; 33], &link, &j, &p, &c, &n_j, &[5; 32]));
        assert_ne!(
            th,
            transcript(&[8; 33], &link, &j, &p, &c, &n_j, &[5; 32]),
            "another card"
        );
        assert_ne!(
            th,
            transcript(&[9; 33], &link, &p, &j, &c, &n_j, &[5; 32]),
            "sides swapped"
        );
        assert_ne!(
            th,
            transcript(&[9; 33], &link, &j, &party(6), &c, &n_j, &[5; 32]),
            "another person"
        );
        assert_ne!(
            th,
            transcript(&[9; 33], &link, &j, &p, &c, &[7; 32], &[5; 32]),
            "another nonce"
        );
        assert_ne!(bind_of(&link, &j), bind_of(&link, &p));
    }

    /// A reveal sets `TH` only when it matches the commitment; a wrong one leaves the code unavailable for good.
    #[test]
    fn a_reveal_must_match_the_commitment() {
        let conn = Connection::open_in_memory().unwrap();
        conn.execute_batch(SCHEMA).unwrap();
        conn.execute_batch("CREATE TABLE links(link_id BLOB PRIMARY KEY, transcript_hash BLOB);")
            .unwrap();
        let (j, p) = (party(2), party(3));
        let n_j = [4u8; 32];
        for (link, n, ok) in [
            (LinkId([1; 32]), n_j, true),
            (LinkId([2; 32]), [6u8; 32], false),
        ] {
            conn.execute(
                "INSERT INTO links(link_id, transcript_hash) VALUES (?1, ?2)",
                params![&link.0[..], &[0u8; 32][..]],
            )
            .unwrap();
            conn.execute(
                "INSERT INTO async_links(link_id, role, commit_hash, own_nonce, party_own, party_peer,
                   address_identity) VALUES (?1, 'person', ?2, ?3, ?4, ?5, ?6)",
                params![
                    &link.0[..],
                    &commit_of(&n_j)[..],
                    &[5u8; 32][..],
                    antenna_proto::to_cbor(&p).unwrap(),
                    antenna_proto::to_cbor(&j).unwrap(),
                    &[9u8; 33][..]
                ],
            )
            .unwrap();
            assert!(!code_ready(&conn, &link).unwrap());
            apply_reveal(&conn, &link, &n).unwrap();
            assert_eq!(code_ready(&conn, &link).unwrap(), ok);
            let th: Vec<u8> = conn
                .query_row(
                    "SELECT transcript_hash FROM links WHERE link_id = ?1",
                    params![&link.0[..]],
                    |r| r.get(0),
                )
                .unwrap();
            let want = transcript(&[9; 33], &link, &j, &p, &commit_of(&n_j), &n_j, &[5; 32]);
            assert_eq!(th == want, ok, "TH is set only by a matching reveal");
            // A second reveal (a resend, or another value) changes nothing
            apply_reveal(&conn, &link, &[7; 32]).unwrap();
            assert_eq!(code_ready(&conn, &link).unwrap(), ok);
        }
    }

    /// The whole libsignal path without a network: the card's prekeys, the adder's request as a PreKey message, the
    /// person's in-memory open (the sender's identity is the one that sent it), the answer, the adder's open.
    #[test]
    fn a_request_opens_only_with_the_cards_keys_and_the_answer_comes_back() {
        let keys = AddressKeys::generate().unwrap();
        let other = AddressKeys::generate().unwrap();
        let public = keys.public().unwrap();
        let card = AddressCard {
            v: VERSION,
            name: "alice_01".into(),
            identity: public.identity.clone(),
            reg: keys.reg,
            spk_id: keys.spk_id,
            spk: public.spk,
            spk_sig: public.spk_sig,
            kpk_id: keys.kpk_id,
            kpk: public.kpk,
            kpk_sig: public.kpk_sig,
            inbox: MbxServer {
                url: "https://sync.example.com/".into(),
                pin: None,
            },
            seed: [3; 32],
            seq: 1,
            created: 1,
        };
        let link = LinkId([1; 32]);
        let (a, b) = e2e::address_names(&link);
        let (idk, reg) = e2e::new_identity();
        let mine = idk.identity_key().serialize().to_vec();
        let mut j = PairingE2e::new(idk, reg, &b, &a, &card.identity).unwrap();
        j.process_card(&card).unwrap();
        let m1 = j.encrypt(b"hello").unwrap();
        assert_eq!(m1.kind, e2e_type::PREKEY);
        // Another address's keys do not open it
        assert!(other.open_first(&a, &b, &m1.bytes).is_err());
        let (mut p, pt, sender) = keys.open_first(&a, &b, &m1.bytes).unwrap();
        assert_eq!(&pt[..], b"hello");
        assert_eq!(sender, mine);
        // A later message of the same session (still PreKey) opens with the stored session, no prekeys
        let ex_j = j.export().unwrap();
        let mut j2 = PairingE2e::restore(&ex_j, &b, &a).unwrap();
        let m2 = j2.encrypt(b"second").unwrap();
        assert_eq!(&p.decrypt(m2.kind, &m2.bytes).unwrap()[..], b"second");
        let ans = p.encrypt(b"answer").unwrap();
        assert_eq!(ans.kind, e2e_type::WHISPER);
        assert_eq!(&j2.decrypt(ans.kind, &ans.bytes).unwrap()[..], b"answer");
        // A card whose prekey another identity signed is refused by libsignal
        let mut forged = card.clone();
        forged.spk_sig = vec![1; 64];
        let (idk, reg) = e2e::new_identity();
        let mut j3 = PairingE2e::new(idk, reg, &b, &a, &forged.identity).unwrap();
        assert!(j3.process_card(&forged).is_err());
    }

    /// The extension's look at the inbox (D-190): junk (a blob under another key, an item that is not a request to
    /// this address's keys, a request whose plaintext is not a request) is dropped with no notification; a real
    /// request is kept for the app. Negative control: `extension_keeps` returning `true` past the outer layer kept
    /// the request encrypted to another address.
    #[test]
    fn the_extension_drops_junk_and_keeps_a_request() {
        let conn = Connection::open_in_memory().unwrap();
        conn.execute_batch(SCHEMA).unwrap();
        let keys = AddressKeys::generate().unwrap();
        let other = AddressKeys::generate().unwrap();
        let ep = [7u8; 32];
        conn.execute(
            "INSERT INTO address_keys(id, endpoint, identity, reg, spk_id, spk, kpk_id, kpk, inbox_url)
             VALUES (1, ?1, ?2, ?3, ?4, ?5, ?6, ?7, 'https://sync.example.com/')",
            params![&ep[..], &keys.identity[..], keys.reg, keys.spk_id, &keys.spk[..], keys.kpk_id, &keys.kpk[..]],
        )
        .unwrap();
        let card_of = |k: &AddressKeys| {
            let p = k.public().unwrap();
            AddressCard {
                v: VERSION,
                name: "alice_01".into(),
                identity: p.identity,
                reg: k.reg,
                spk_id: k.spk_id,
                spk: p.spk,
                spk_sig: p.spk_sig,
                kpk_id: k.kpk_id,
                kpk: p.kpk,
                kpk_sig: p.kpk_sig,
                inbox: MbxServer {
                    url: "https://sync.example.com/".into(),
                    pin: None,
                },
                seed: [3; 32],
                seq: 1,
                created: 1,
            }
        };
        let inbox = inbox_link(&ep);
        let b = mdb::Readable {
            link: inbox,
            epoch: 0,
            i: 0,
            rcap: Zeroizing::new([0; 32]),
            kbox: caps::write_keys(&[3; 32], &inbox, 0, 1).kbox,
            after: 0,
            old: false,
            current_got: false,
        };
        let none = |_: &LinkId| false;
        let link = LinkId([1; 32]);
        let (a, bn) = e2e::address_names(&link);
        let request = |card: &AddressCard, pt: &ReqMsg| {
            let (idk, reg) = e2e::new_identity();
            let mut j = PairingE2e::new(idk, reg, &bn, &a, &card.identity).unwrap();
            j.process_card(card).unwrap();
            let m = j.encrypt(&antenna_proto::to_cbor(pt).unwrap()).unwrap();
            inbox_blob_raw(&[3; 32], &ep, &link, &m.bytes).unwrap()
        };
        let text = ReqMsg::Text(ReqText {
            id: [1; 16],
            ts: 1,
            text: "spam".into(),
        });
        // Garbage that does not open the outer layer
        assert!(!extension_keeps(&conn, &b, &[1u8; 300], &none));
        // A request encrypted to another address's keys
        assert!(!extension_keeps(
            &conn,
            &b,
            &request(&card_of(&other), &text),
            &none
        ));
        // To this address, but not a request
        assert!(!extension_keeps(
            &conn,
            &b,
            &request(&card_of(&keys), &text),
            &none
        ));
        // A real request
        let (idk, _) = e2e::new_identity();
        let hello = ReqMsg::Hello(Box::new(Hello {
            v: VERSION,
            party: Party {
                identity_key: idk.identity_key().serialize().to_vec(),
                ..party(2)
            },
            mbx: MbxCap {
                v: CAP_VERSION,
                epoch: 0,
                seed: Some([4; 32]),
                servers: vec![MbxServer {
                    url: "https://sync.example.com/".into(),
                    pin: None,
                }],
                grace_until: 0,
            },
            name: "Bob".into(),
            username: None,
            proof: None,
            commit: [5; 32],
            features: vec![],
        }));
        assert!(extension_keeps(
            &conn,
            &b,
            &request(&card_of(&keys), &hello),
            &none
        ));
    }

    /// A request under someone else's libsignal identity, or reflecting the person's own keys, is refused.
    /// Negative control: the sender check off took a request whose sender was not the identity it named.
    #[test]
    fn a_request_must_come_from_the_identity_it_names() {
        let (idk, _) = e2e::new_identity();
        let (other, _) = e2e::new_identity();
        let (mine_id, _) = e2e::new_identity();
        let secrets = LinkSecrets::generate();
        let mine = secrets.party(mine_id.identity_key().serialize().to_vec(), None);
        let adder = LinkSecrets::generate().party(idk.identity_key().serialize().to_vec(), None);
        let hello = Hello {
            v: VERSION,
            party: adder.clone(),
            mbx: MbxCap {
                v: CAP_VERSION,
                epoch: 0,
                seed: Some([4; 32]),
                servers: vec![MbxServer {
                    url: "https://sync.example.com/".into(),
                    pin: None,
                }],
                grace_until: 0,
            },
            name: "Bob".into(),
            username: None,
            proof: None,
            commit: [5; 32],
            features: vec![],
        };
        let sender = idk.identity_key().serialize().to_vec();
        assert!(hello_acceptable(&hello, &sender, &mine));
        let someone_else = other.identity_key().serialize().to_vec();
        assert!(!hello_acceptable(&hello, &someone_else, &mine));
        let mut reflected = hello.clone();
        reflected.party = mine.clone();
        assert!(!hello_acceptable(&reflected, &mine.identity_key, &mine));
    }
}
