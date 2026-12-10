// SPDX-License-Identifier: AGPL-3.0-only
//! What survives a restart (CONTACTS §4.1, schema 20): open invites, the joiner's pending contacts and the messages
//! that wait for a pairing or an acceptance, and the request frames still to deliver.

use antenna_proto::LinkId;
use rusqlite::{OptionalExtension, params};
use zeroize::Zeroizing;

use super::InviteKind;
use crate::{
    crypto::Secret32,
    error::{Error, Result},
    store::Db,
};

/// Tables of schema 20 (created with the rest of the schema).
pub const SCHEMA: &str = r#"
CREATE TABLE IF NOT EXISTS invites(
  id TEXT PRIMARY KEY,
  kind TEXT NOT NULL,
  trust INTEGER NOT NULL,
  label TEXT,
  ek BLOB NOT NULL,
  secret BLOB NOT NULL,
  created_ms INTEGER NOT NULL,
  expires_ms INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS pending_joins(
  id TEXT PRIMARY KEY,
  link TEXT NOT NULL,
  trust INTEGER NOT NULL,
  label TEXT NOT NULL,
  name TEXT NOT NULL DEFAULT '',
  scanned INTEGER NOT NULL,
  username TEXT,
  created_ms INTEGER NOT NULL,
  next_ms INTEGER NOT NULL,
  backoff_ms INTEGER NOT NULL,
  expires_ms INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS waiting_messages(
  seq INTEGER PRIMARY KEY AUTOINCREMENT,
  join_id TEXT,
  link_id BLOB,
  text TEXT NOT NULL,
  created_ms INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS username(
  id INTEGER PRIMARY KEY CHECK (id = 1),
  shown TEXT NOT NULL,
  name TEXT NOT NULL,
  state TEXT NOT NULL,
  ek BLOB NOT NULL,
  secret BLOB NOT NULL,
  seq INTEGER NOT NULL,
  held_until_ms INTEGER,
  published_seq INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE IF NOT EXISTS blocked_names(
  name TEXT PRIMARY KEY,
  created_ms INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS contact_due(
  link_id BLOB PRIMARY KEY,
  frame BLOB NOT NULL
);
"#;

/// A saved invite.
pub struct SavedInvite {
    /// ID.
    pub id: String,
    /// Kind.
    pub kind: InviteKind,
    /// Trust level.
    pub trust: u8,
    /// Label.
    pub label: Option<String>,
    /// `ek_A` seed.
    pub ek: Secret32,
    /// `s`.
    pub secret: Secret32,
    /// Created, Unix ms.
    pub created_ms: u64,
    /// Burns at, Unix ms.
    pub expires_ms: u64,
}

/// A pending contact: a join that could not reach the inviter yet (CONTACTS §4.1).
#[derive(Clone)]
pub struct PendingJoin {
    /// ID.
    pub id: String,
    /// The invite link (a secret).
    pub link: Zeroizing<String>,
    /// Trust level for the inviter.
    pub trust: u8,
    /// Label.
    pub label: String,
    /// The name sent in the request.
    pub name: String,
    /// Scanned in person.
    pub scanned: bool,
    /// The `@name` this join came from.
    pub username: Option<String>,
    /// Created, Unix ms.
    pub created_ms: u64,
    /// Next try, Unix ms.
    pub next_ms: u64,
    /// Current pause, ms.
    pub backoff_ms: u64,
    /// Given up at, Unix ms.
    pub expires_ms: u64,
}

impl std::fmt::Debug for PendingJoin {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "PendingJoin({})", self.id)
    }
}

/// A message that waits (for the pairing or the acceptance).
pub struct Waiting {
    /// Order.
    pub seq: i64,
    /// Text.
    pub text: String,
    /// Written, Unix ms.
    pub created_ms: u64,
}

fn secret(v: Vec<u8>) -> Result<Secret32> {
    let a: [u8; 32] = v
        .try_into()
        .map_err(|_| Error::internal("db: invite key is not 32 bytes"))?;
    Ok(Zeroizing::new(a))
}

impl Db {
    /// Saves an invite.
    pub fn invite_save(&self, i: &SavedInvite) -> Result<()> {
        self.conn().execute(
            "INSERT OR REPLACE INTO invites(id, kind, trust, label, ek, secret, created_ms, expires_ms)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
            params![
                i.id,
                i.kind.as_str(),
                i.trust,
                i.label,
                &i.ek[..],
                &i.secret[..],
                i.created_ms as i64,
                i.expires_ms as i64
            ],
        )?;
        Ok(())
    }

    /// Forgets an invite (used, burned, expired, cancelled).
    pub fn invite_forget(&self, id: &str) -> Result<()> {
        self.conn()
            .execute("DELETE FROM invites WHERE id = ?1", params![id])?;
        Ok(())
    }

    /// The invites that have not expired; expired ones are forgotten.
    pub fn invites_open(&self, now_ms: u64) -> Result<Vec<SavedInvite>> {
        self.conn().execute(
            "DELETE FROM invites WHERE expires_ms <= ?1",
            params![now_ms as i64],
        )?;
        let mut st = self.conn().prepare(
            "SELECT id, kind, trust, label, ek, secret, created_ms, expires_ms FROM invites ORDER BY created_ms",
        )?;
        let rows = st.query_map([], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, u8>(2)?,
                r.get::<_, Option<String>>(3)?,
                r.get::<_, Vec<u8>>(4)?,
                r.get::<_, Vec<u8>>(5)?,
                r.get::<_, i64>(6)?,
                r.get::<_, i64>(7)?,
            ))
        })?;
        let mut out = Vec::new();
        for r in rows {
            let (id, kind, trust, label, ek, s, created, expires) = r?;
            out.push(SavedInvite {
                id,
                kind: InviteKind::parse(&kind).map_err(|_| Error::internal("db: invite kind"))?,
                trust,
                label,
                ek: secret(ek)?,
                secret: secret(s)?,
                created_ms: created.max(0) as u64,
                expires_ms: expires.max(0) as u64,
            });
        }
        Ok(out)
    }

    /// Saves (or updates) a pending contact.
    pub fn pending_save(&self, p: &PendingJoin) -> Result<()> {
        self.conn().execute(
            "INSERT OR REPLACE INTO pending_joins(id, link, trust, label, name, scanned, username, created_ms, next_ms,
               backoff_ms, expires_ms) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)",
            params![
                p.id,
                p.link.as_str(),
                p.trust,
                p.label,
                p.name,
                p.scanned,
                p.username,
                p.created_ms as i64,
                p.next_ms as i64,
                p.backoff_ms as i64,
                p.expires_ms as i64
            ],
        )?;
        Ok(())
    }

    /// Forgets a pending contact and, unless they moved to a link, its waiting messages.
    pub fn pending_forget(&self, id: &str) -> Result<()> {
        self.conn()
            .execute("DELETE FROM pending_joins WHERE id = ?1", params![id])?;
        self.conn().execute(
            "DELETE FROM waiting_messages WHERE join_id = ?1",
            params![id],
        )?;
        Ok(())
    }

    /// The `@name` a pending contact came from.
    pub fn pending_set_username(&self, id: &str, name: &str) -> Result<()> {
        self.conn().execute(
            "UPDATE pending_joins SET username = ?2 WHERE id = ?1",
            params![id, name],
        )?;
        Ok(())
    }

    /// Every pending contact.
    pub fn pending_all(&self) -> Result<Vec<PendingJoin>> {
        let mut st = self.conn().prepare(
            "SELECT id, link, trust, label, name, scanned, username, created_ms, next_ms, backoff_ms, expires_ms
             FROM pending_joins ORDER BY created_ms",
        )?;
        let rows = st.query_map([], |r| {
            Ok(PendingJoin {
                id: r.get(0)?,
                link: Zeroizing::new(r.get(1)?),
                trust: r.get(2)?,
                label: r.get(3)?,
                name: r.get(4)?,
                scanned: r.get(5)?,
                username: r.get(6)?,
                created_ms: r.get::<_, i64>(7)?.max(0) as u64,
                next_ms: r.get::<_, i64>(8)?.max(0) as u64,
                backoff_ms: r.get::<_, i64>(9)?.max(0) as u64,
                expires_ms: r.get::<_, i64>(10)?.max(0) as u64,
            })
        })?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    /// A pending contact by ID or label.
    pub fn pending_find(&self, q: &str) -> Result<Option<PendingJoin>> {
        Ok(self
            .pending_all()?
            .into_iter()
            .find(|p| p.id == q || p.label == q))
    }

    /// A message for a pending contact (`join`) or for a link waiting for acceptance (`link`).
    pub fn waiting_add(
        &self,
        join: Option<&str>,
        link: Option<&LinkId>,
        text: &str,
        now_ms: u64,
    ) -> Result<()> {
        self.conn().execute(
            "INSERT INTO waiting_messages(join_id, link_id, text, created_ms) VALUES (?1, ?2, ?3, ?4)",
            params![join, link.map(|l| l.0.to_vec()), text, now_ms as i64],
        )?;
        Ok(())
    }

    /// The pending contact became a link: its messages now wait on the link.
    pub fn waiting_move(&self, join: &str, link: &LinkId) -> Result<()> {
        self.conn().execute(
            "UPDATE waiting_messages SET link_id = ?2, join_id = NULL WHERE join_id = ?1",
            params![join, &link.0[..]],
        )?;
        Ok(())
    }

    /// The messages waiting on a link or a pending contact, oldest first.
    pub fn waiting_of(&self, join: Option<&str>, link: Option<&LinkId>) -> Result<Vec<Waiting>> {
        let mut st = self.conn().prepare(
            "SELECT seq, text, created_ms FROM waiting_messages
             WHERE (?1 IS NOT NULL AND join_id = ?1) OR (?2 IS NOT NULL AND link_id = ?2) ORDER BY seq",
        )?;
        let rows = st.query_map(params![join, link.map(|l| l.0.to_vec())], |r| {
            Ok(Waiting {
                seq: r.get(0)?,
                text: r.get(1)?,
                created_ms: r.get::<_, i64>(2)?.max(0) as u64,
            })
        })?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    /// A waiting message was sent.
    pub fn waiting_done(&self, seq: i64) -> Result<()> {
        self.conn()
            .execute("DELETE FROM waiting_messages WHERE seq = ?1", params![seq])?;
        Ok(())
    }

    /// The link's waiting messages go (the link was removed).
    pub fn waiting_forget_link(&self, link: &LinkId) -> Result<()> {
        self.conn().execute(
            "DELETE FROM waiting_messages WHERE link_id = ?1",
            params![&link.0[..]],
        )?;
        self.conn().execute(
            "DELETE FROM contact_due WHERE link_id = ?1",
            params![&link.0[..]],
        )?;
        Ok(())
    }

    /// A request frame to deliver on the link (one at a time; a newer one replaces it).
    pub fn due_set(&self, link: &LinkId, frame: &[u8]) -> Result<()> {
        self.conn().execute(
            "INSERT OR REPLACE INTO contact_due(link_id, frame) VALUES (?1, ?2)",
            params![&link.0[..], frame],
        )?;
        Ok(())
    }

    /// The frame due on a link.
    pub fn due_of(&self, link: &LinkId) -> Result<Option<Vec<u8>>> {
        Ok(self
            .conn()
            .query_row(
                "SELECT frame FROM contact_due WHERE link_id = ?1",
                params![&link.0[..]],
                |r| r.get(0),
            )
            .optional()?)
    }

    /// Every link with a frame due.
    pub fn due_links(&self) -> Result<Vec<LinkId>> {
        let mut st = self.conn().prepare("SELECT link_id FROM contact_due")?;
        let rows = st.query_map([], |r| r.get::<_, Vec<u8>>(0))?;
        let mut out = Vec::new();
        for r in rows {
            if let Ok(id) = <[u8; 32]>::try_from(r?) {
                out.push(LinkId(id));
            }
        }
        Ok(out)
    }

    /// The frame was delivered (only if it is still the same one).
    pub fn due_done(&self, link: &LinkId, frame: &[u8]) -> Result<()> {
        self.conn().execute(
            "DELETE FROM contact_due WHERE link_id = ?1 AND frame = ?2",
            params![&link.0[..], frame],
        )?;
        Ok(())
    }

    /// Our own text messages on a link (what the adder already sent before acceptance).
    pub fn own_texts(&self, link: &LinkId) -> Result<u64> {
        let n: i64 = self.conn().query_row(
            "SELECT count(*) FROM messages WHERE link_id = ?1 AND direction = 'out' AND kind = 'text'",
            params![&link.0[..]],
            |r| r.get(0),
        )?;
        Ok(n.max(0) as u64)
    }

    /// The contact's text messages on a link (what a request already holds).
    pub fn peer_texts(&self, link: &LinkId) -> Result<u64> {
        let n: i64 = self.conn().query_row(
            "SELECT count(*) FROM messages WHERE link_id = ?1 AND direction = 'in' AND kind = 'text'",
            params![&link.0[..]],
            |r| r.get(0),
        )?;
        Ok(n.max(0) as u64)
    }
}
