// SPDX-License-Identifier: AGPL-3.0-only
//! The mailbox's rows in the node's database (schema 17, D-144): this side's epochs and mailboxes, the contact's
//! applied announcement, the queue's mailbox copies. The database is SQLCipher; the seeds in it are link keys and go
//! with the link (`forget_link`).

use antenna_proto::{LinkId, MessageId, mailbox::MbxCap};
use rusqlite::{Connection, OptionalExtension, params};

use super::caps;
use crate::{crypto::Secret32, error::Result};

/// One of this side's epochs.
pub(crate) struct Epoch {
    /// The epoch number.
    pub epoch: u32,
    /// The epoch's secret seed; `None` for an epoch announced without mailboxes.
    pub bs: Option<Secret32>,
    /// When it started.
    pub created_ms: u64,
    /// Its announcement went into the history.
    pub announced: bool,
    /// Blobs received in it.
    pub got: u64,
    /// The servers in announcement order, with whether each lost the mailbox.
    pub boxes: Vec<(String, bool)>,
}

impl Epoch {
    /// The announcement of this epoch.
    pub(crate) fn cap(&self, link: &LinkId, grace_until: u64) -> MbxCap {
        let ws = self
            .bs
            .as_ref()
            .map(|bs| *caps::read_keys(bs, link, self.epoch, 0).ws);
        MbxCap {
            v: antenna_proto::mailbox::CAP_VERSION,
            epoch: u64::from(self.epoch),
            seed: ws,
            servers: if ws.is_some() {
                // A server is kept in its text form: the URL with the pins of a self-signed one (D-148)
                self.boxes
                    .iter()
                    .map(|(spec, _)| {
                        antenna_proto::mailbox::MbxServer::from_spec(spec).unwrap_or_else(|| {
                            antenna_proto::mailbox::MbxServer {
                                url: spec.clone(),
                                pin: None,
                            }
                        })
                    })
                    .collect()
            } else {
                vec![]
            },
            grace_until,
        }
    }
}

fn seed(v: Option<Vec<u8>>) -> Option<Secret32> {
    v.and_then(|b| <[u8; 32]>::try_from(b).ok())
        .map(zeroize::Zeroizing::new)
}

fn epoch_row(conn: &Connection, link: &LinkId, epoch: u32) -> Result<Option<Epoch>> {
    let row = conn
        .query_row(
            "SELECT bs, created_ms, announced, got FROM mbx_epochs WHERE link_id = ?1 AND epoch = ?2",
            params![&link.0[..], epoch],
            |r| {
                Ok((
                    r.get::<_, Option<Vec<u8>>>(0)?,
                    r.get::<_, i64>(1)?,
                    r.get::<_, i64>(2)?,
                    r.get::<_, i64>(3)?,
                ))
            },
        )
        .optional()?;
    let Some((bs, created, announced, got)) = row else {
        return Ok(None);
    };
    let mut st = conn
        .prepare("SELECT url, gone FROM mbx_boxes WHERE link_id = ?1 AND epoch = ?2 ORDER BY i")?;
    let boxes = st
        .query_map(params![&link.0[..], epoch], |r| {
            Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)? != 0))
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(Some(Epoch {
        epoch,
        bs: seed(bs),
        created_ms: created as u64,
        announced: announced != 0,
        got: got as u64,
        boxes,
    }))
}

/// This side's current epoch for the link (the newest one).
pub(crate) fn current(conn: &Connection, link: &LinkId) -> Result<Option<Epoch>> {
    let e: Option<i64> = conn.query_row(
        "SELECT max(epoch) FROM mbx_epochs WHERE link_id = ?1",
        params![&link.0[..]],
        |r| r.get(0),
    )?;
    match e {
        Some(e) => epoch_row(conn, link, e as u32),
        None => Ok(None),
    }
}

/// The contact can write to this side's mailbox: the current epoch has mailboxes and its announcement left the queue,
/// so the contact has it. Then a link at levels 1–2 sleeps (MAILBOX §9.5).
///
/// Which queued `control` messages count as "the announcement may still be on its way": while the link's messages go
/// only through the contact's mailbox (`server_only`, D-189) every queued message leaves through that mailbox and the
/// endpoint carries none of them, so only an announcement keeps the link awake (the contact without it would have to
/// deliver directly); a `control` message that cannot be read counts as one. Otherwise the queue may still deliver over
/// the link and any queued `control` message keeps it awake, as before D-189. Under D-189 the others (a closeness bit,
/// a name, a picture, a call's ring) leave the queue only when the contact writes, so counting them would keep the
/// endpoint of a level 1–2 contact up, and its presence visible, for as long as the contact stays silent.
pub(crate) fn reachable_by_mailbox(
    conn: &Connection,
    link: &LinkId,
    server_only: bool,
) -> Result<bool> {
    let Some(cur) = current(conn, link)? else {
        return Ok(false);
    };
    if cur.bs.is_none() || cur.boxes.is_empty() || !cur.announced {
        return Ok(false);
    }
    let mut st = conn.prepare(
        "SELECT m.core FROM outbox o JOIN messages m ON m.id = o.msg_id \
         WHERE o.link_id = ?1 AND m.kind = 'control'",
    )?;
    let mut rows = st.query(params![&link.0[..]])?;
    while let Some(r) = rows.next()? {
        if !server_only {
            return Ok(false);
        }
        let core: Vec<u8> = r.get(0)?;
        let announcement = !matches!(
            antenna_proto::from_cbor::<antenna_proto::envelope::EnvelopeCore>(&core),
            Ok(c) if !matches!(c.body, antenna_proto::envelope::Body::Mailbox(_))
        );
        if announcement {
            return Ok(false);
        }
    }
    Ok(true)
}

/// Epochs before the current one that are still kept.
pub(crate) fn old_epochs(conn: &Connection, link: &LinkId) -> Result<u64> {
    let n: i64 = conn.query_row(
        "SELECT count(*) FROM mbx_epochs WHERE link_id = ?1
           AND epoch < (SELECT max(epoch) FROM mbx_epochs WHERE link_id = ?1)",
        params![&link.0[..]],
        |r| r.get(0),
    )?;
    Ok(n as u64)
}

/// How many epochs started for this cause since `since_ms` (the storm limits of §4.3).
pub(crate) fn started_since(
    conn: &Connection,
    link: &LinkId,
    cause: &str,
    since_ms: u64,
) -> Result<u64> {
    let n: i64 = conn.query_row(
        "SELECT count(*) FROM mbx_epochs WHERE link_id = ?1 AND cause = ?2 AND created_ms >= ?3",
        params![&link.0[..], cause, since_ms as i64],
        |r| r.get(0),
    )?;
    Ok(n as u64)
}

/// A new epoch to record.
pub(crate) struct NewEpoch<'a> {
    /// Link.
    pub link: &'a LinkId,
    /// Epoch.
    pub epoch: u32,
    /// Its secret seed; `None` for an epoch without mailboxes.
    pub bs: Option<&'a [u8; 32]>,
    /// Its servers in order (the mailboxes are already created there).
    pub servers: &'a [String],
    /// Why it starts: `first`, `servers`, `gone`, `age`, `count`, `rotate`.
    pub cause: &'a str,
    /// Now.
    pub now_ms: u64,
    /// Until when the epochs before it are still read.
    pub grace_until: u64,
}

/// A new current epoch with its mailboxes; the previous ones are read until `grace_until`.
pub(crate) fn insert_epoch(conn: &Connection, e: &NewEpoch<'_>) -> Result<()> {
    let link = &e.link.0[..];
    conn.execute(
        "UPDATE mbx_epochs SET grace_until = ?2 WHERE link_id = ?1 AND grace_until = 0",
        params![link, e.grace_until as i64],
    )?;
    conn.execute(
        "INSERT INTO mbx_epochs(link_id, epoch, bs, created_ms, cause) VALUES (?1, ?2, ?3, ?4, ?5)",
        params![
            link,
            e.epoch,
            e.bs.map(|b| &b[..]),
            e.now_ms as i64,
            e.cause
        ],
    )?;
    for (i, url) in e.servers.iter().enumerate() {
        conn.execute(
            "INSERT INTO mbx_boxes(link_id, epoch, i, url) VALUES (?1, ?2, ?3, ?4)",
            params![link, e.epoch, i as i64, url],
        )?;
    }
    Ok(())
}

/// Our own announcement of `epoch` was displaced by a resend after a rollback: announce it again.
pub(crate) fn unannounce(conn: &Connection, link: &LinkId, epoch: u64) -> Result<()> {
    conn.execute(
        "UPDATE mbx_epochs SET announced = 0 WHERE link_id = ?1 AND epoch = ?2",
        params![&link.0[..], epoch as i64],
    )?;
    Ok(())
}

/// The epoch's announcement is in the history.
pub(crate) fn set_announced(conn: &Connection, link: &LinkId, epoch: u32) -> Result<()> {
    conn.execute(
        "UPDATE mbx_epochs SET announced = 1 WHERE link_id = ?1 AND epoch = ?2",
        params![&link.0[..], epoch],
    )?;
    Ok(())
}

/// One mailbox to read: where, which epoch and position, its keys and the last acknowledged `seq`.
pub(crate) struct Readable {
    /// Link.
    pub link: LinkId,
    /// Epoch.
    pub epoch: u32,
    /// Server position.
    pub i: u32,
    /// The read capability.
    pub rcap: Secret32,
    /// The payload key.
    pub kbox: Secret32,
    /// Last acknowledged `seq`.
    pub after: u64,
    /// This is an epoch older than the link's current one.
    pub old: bool,
    /// The link's current epoch has received blobs (an old epoch may then go once it is empty, §4.3).
    pub current_got: bool,
}

/// The mailboxes on one server that are still read, of the given links.
pub(crate) fn readable(conn: &Connection, url: &str, links: &[LinkId]) -> Result<Vec<Readable>> {
    let mut st = conn.prepare(
        "SELECT b.link_id, b.epoch, b.i, b.after, e.bs,
           (SELECT max(epoch) FROM mbx_epochs WHERE link_id = b.link_id),
           (SELECT got FROM mbx_epochs WHERE link_id = b.link_id
              AND epoch = (SELECT max(epoch) FROM mbx_epochs WHERE link_id = b.link_id)),
           (SELECT count(*) FROM mbx_boxes WHERE link_id = b.link_id AND epoch = b.epoch)
         FROM mbx_boxes b JOIN mbx_epochs e ON e.link_id = b.link_id AND e.epoch = b.epoch
         WHERE b.url = ?1 AND b.gone = 0 AND e.bs IS NOT NULL
         ORDER BY b.link_id, b.epoch, b.i",
    )?;
    let rows = st.query_map(params![url], |r| {
        Ok((
            r.get::<_, Vec<u8>>(0)?,
            r.get::<_, i64>(1)?,
            r.get::<_, i64>(2)?,
            r.get::<_, i64>(3)?,
            r.get::<_, Vec<u8>>(4)?,
            r.get::<_, i64>(5)?,
            r.get::<_, i64>(6)?,
            r.get::<_, i64>(7)?,
        ))
    })?;
    let mut out = Vec::new();
    for row in rows {
        let (link, epoch, i, after, bs, max, got, n) = row?;
        let (Ok(link), Ok(bs)) = (<[u8; 32]>::try_from(link), <[u8; 32]>::try_from(bs)) else {
            continue;
        };
        let link = LinkId(link);
        if !links.contains(&link) {
            continue;
        }
        let (epoch, i) = (epoch as u32, i as u32);
        let keys = caps::read_keys(&bs, &link, epoch, n as usize);
        let Some(rcap) = keys.rcaps.get(i as usize) else {
            continue;
        };
        out.push(Readable {
            link,
            epoch,
            i,
            rcap: rcap.clone(),
            kbox: keys.write.kbox.clone(),
            after: after as u64,
            old: (epoch as i64) < max,
            current_got: got > 0,
        });
    }
    Ok(out)
}

/// The links that have mailboxes on any server.
pub(crate) fn links_with_boxes(conn: &Connection) -> Result<Vec<LinkId>> {
    let mut st = conn.prepare("SELECT DISTINCT link_id FROM mbx_boxes")?;
    let rows = st.query_map([], |r| r.get::<_, Vec<u8>>(0))?;
    let mut out = Vec::new();
    for r in rows {
        if let Ok(l) = <[u8; 32]>::try_from(r?) {
            out.push(LinkId(l));
        }
    }
    Ok(out)
}

/// The servers that hold mailboxes still read.
pub(crate) fn servers(conn: &Connection) -> Result<Vec<String>> {
    let mut st = conn.prepare("SELECT DISTINCT url FROM mbx_boxes WHERE gone = 0 ORDER BY url")?;
    let rows = st.query_map([], |r| r.get::<_, String>(0))?;
    Ok(rows.collect::<rusqlite::Result<Vec<_>>>()?)
}

/// Blobs up to `after` are acknowledged; `got` of them were new in this mailbox.
pub(crate) fn set_after(conn: &Connection, r: &Readable, after: u64, got: u64) -> Result<()> {
    // One commit, not two: on a phone's split store every commit waits for its own `fsync`s (D-164 as amended
    // 2026-12-06), and the cursor and the count belong together
    in_one(conn, "set_after", || {
        conn.execute(
            "UPDATE mbx_boxes SET after = ?4 WHERE link_id = ?1 AND epoch = ?2 AND i = ?3",
            params![&r.link.0[..], r.epoch, r.i, after as i64],
        )?;
        conn.execute(
            "UPDATE mbx_epochs SET got = got + ?3 WHERE link_id = ?1 AND epoch = ?2",
            params![&r.link.0[..], r.epoch, got as i64],
        )?;
        Ok(())
    })
}

/// `f`'s statements as one unit: a transaction of their own, or a part of the caller's (a savepoint either way).
fn in_one(conn: &Connection, name: &str, f: impl FnOnce() -> Result<()>) -> Result<()> {
    conn.execute_batch(&format!("SAVEPOINT {name}"))?;
    match f() {
        Ok(()) => {
            conn.execute_batch(&format!("RELEASE {name}"))?;
            Ok(())
        }
        Err(e) => {
            let _ = conn.execute_batch(&format!("ROLLBACK TO {name}; RELEASE {name}"));
            Err(e)
        }
    }
}

/// The server lost the mailbox (`unknown`/`gone`).
pub(crate) fn mark_gone(conn: &Connection, link: &LinkId, epoch: u32, i: u32) -> Result<()> {
    conn.execute(
        "UPDATE mbx_boxes SET gone = 1 WHERE link_id = ?1 AND epoch = ?2 AND i = ?3",
        params![&link.0[..], epoch, i],
    )?;
    Ok(())
}

/// Forget one mailbox of an old epoch, and the epoch once it has none left.
pub(crate) fn drop_box(conn: &Connection, link: &LinkId, epoch: u32, i: u32) -> Result<()> {
    in_one(conn, "drop_box", || {
        conn.execute(
            "DELETE FROM mbx_boxes WHERE link_id = ?1 AND epoch = ?2 AND i = ?3",
            params![&link.0[..], epoch, i],
        )?;
        conn.execute(
            "DELETE FROM mbx_epochs WHERE link_id = ?1 AND epoch = ?2
               AND epoch < (SELECT max(epoch) FROM mbx_epochs WHERE link_id = ?1)
               AND NOT EXISTS (SELECT 1 FROM mbx_boxes WHERE link_id = ?1 AND epoch = ?2)",
            params![&link.0[..], epoch],
        )?;
        Ok(())
    })
}

/// Old epochs whose grace period ended: their mailboxes (server, read capability), to delete.
pub(crate) fn expired(
    conn: &Connection,
    link: &LinkId,
    now_ms: u64,
) -> Result<Vec<(u32, u32, String, Secret32)>> {
    let mut st = conn.prepare(
        "SELECT e.epoch, e.bs, b.i, b.url,
           (SELECT count(*) FROM mbx_boxes WHERE link_id = e.link_id AND epoch = e.epoch)
         FROM mbx_epochs e JOIN mbx_boxes b ON b.link_id = e.link_id AND b.epoch = e.epoch
         WHERE e.link_id = ?1 AND e.grace_until > 0 AND e.grace_until <= ?2 AND e.bs IS NOT NULL",
    )?;
    let rows = st.query_map(params![&link.0[..], now_ms as i64], |r| {
        Ok((
            r.get::<_, i64>(0)?,
            r.get::<_, Vec<u8>>(1)?,
            r.get::<_, i64>(2)?,
            r.get::<_, String>(3)?,
            r.get::<_, i64>(4)?,
        ))
    })?;
    let mut out = Vec::new();
    for row in rows {
        let (epoch, bs, i, url, n) = row?;
        let Ok(bs) = <[u8; 32]>::try_from(bs) else {
            continue;
        };
        let keys = caps::read_keys(&bs, link, epoch as u32, n as usize);
        if let Some(rcap) = keys.rcaps.get(i as usize) {
            out.push((epoch as u32, i as u32, url, rcap.clone()));
        }
    }
    // Epochs without mailboxes whose grace ended have nothing to delete on a server
    conn.execute(
        "DELETE FROM mbx_epochs WHERE link_id = ?1 AND grace_until > 0 AND grace_until <= ?2 AND bs IS NULL",
        params![&link.0[..], now_ms as i64],
    )?;
    Ok(out)
}

/// Every mailbox of the link (server, read capability): what revoking it deletes on the servers.
pub(crate) fn all_boxes(conn: &Connection, link: &LinkId) -> Result<Vec<(String, Secret32)>> {
    let mut st = conn.prepare(
        "SELECT e.epoch, e.bs, b.i, b.url,
           (SELECT count(*) FROM mbx_boxes WHERE link_id = e.link_id AND epoch = e.epoch)
         FROM mbx_epochs e JOIN mbx_boxes b ON b.link_id = e.link_id AND b.epoch = e.epoch
         WHERE e.link_id = ?1 AND e.bs IS NOT NULL AND b.gone = 0",
    )?;
    let rows = st.query_map(params![&link.0[..]], |r| {
        Ok((
            r.get::<_, i64>(0)?,
            r.get::<_, Vec<u8>>(1)?,
            r.get::<_, i64>(2)?,
            r.get::<_, String>(3)?,
            r.get::<_, i64>(4)?,
        ))
    })?;
    let mut out = Vec::new();
    for row in rows {
        let (epoch, bs, i, url, n) = row?;
        let Ok(bs) = <[u8; 32]>::try_from(bs) else {
            continue;
        };
        if let Some(rcap) = caps::read_keys(&bs, link, epoch as u32, n as usize)
            .rcaps
            .get(i as usize)
        {
            out.push((url, rcap.clone()));
        }
    }
    Ok(out)
}

/// A mailbox of this side and its push target's expiry (D-163).
pub(crate) struct PushBox {
    /// Link.
    pub link: LinkId,
    /// Epoch.
    pub epoch: u32,
    /// Server position.
    pub i: u32,
    /// The server in its text form.
    pub url: String,
    /// The read capability, which sets the target.
    pub rcap: Secret32,
    /// The Unix day the target expires after; `None`: no target.
    pub push_exp: Option<u64>,
    /// The target's handle carries the device's VoIP token (D-209).
    pub push_voip: bool,
}

/// Every mailbox of these links that is still read: what wakes the device.
pub(crate) fn push_boxes(conn: &Connection, links: &[LinkId]) -> Result<Vec<PushBox>> {
    let mut st = conn.prepare(
        "SELECT b.link_id, b.epoch, b.i, b.url, b.push_exp, e.bs,
           (SELECT count(*) FROM mbx_boxes WHERE link_id = b.link_id AND epoch = b.epoch), b.push_voip
         FROM mbx_boxes b JOIN mbx_epochs e ON e.link_id = b.link_id AND e.epoch = b.epoch
         WHERE b.gone = 0 AND e.bs IS NOT NULL
         ORDER BY b.link_id, b.epoch DESC, b.i",
    )?;
    let rows = st.query_map([], |r| {
        Ok((
            (
                r.get::<_, Vec<u8>>(0)?,
                r.get::<_, i64>(1)?,
                r.get::<_, i64>(2)?,
                r.get::<_, String>(3)?,
            ),
            r.get::<_, Option<i64>>(4)?,
            r.get::<_, Vec<u8>>(5)?,
            r.get::<_, i64>(6)?,
            r.get::<_, bool>(7)?,
        ))
    })?;
    let mut out = Vec::new();
    for row in rows {
        let ((link, epoch, i, url), exp, bs, n, voip) = row?;
        let (Ok(link), Ok(bs)) = (<[u8; 32]>::try_from(link), <[u8; 32]>::try_from(bs)) else {
            continue;
        };
        let link = LinkId(link);
        if !links.contains(&link) {
            continue;
        }
        let (epoch, i) = (epoch as u32, i as u32);
        let Some(rcap) = caps::read_keys(&bs, &link, epoch, n as usize)
            .rcaps
            .get(i as usize)
            .cloned()
        else {
            continue;
        };
        out.push(PushBox {
            link,
            epoch,
            i,
            url,
            rcap,
            push_exp: exp.map(|e| e as u64),
            push_voip: voip && exp.is_some(),
        });
    }
    Ok(out)
}

/// The mailbox's push target now expires after `exp` (`None`: it has none); `voip` when its handle carries the
/// device's VoIP token (D-209).
pub(crate) fn set_push_exp(
    conn: &Connection,
    b: &PushBox,
    exp: Option<u64>,
    voip: bool,
) -> Result<()> {
    conn.execute(
        "UPDATE mbx_boxes SET push_exp = ?4, push_voip = ?5 WHERE link_id = ?1 AND epoch = ?2 AND i = ?3",
        params![&b.link.0[..], b.epoch, b.i, exp.map(|e| e as i64), voip && exp.is_some()],
    )?;
    Ok(())
}

/// No mailbox has a valid push target any more (the device's token changed, or wakes were turned off).
pub(crate) fn clear_push_all(conn: &Connection) -> Result<()> {
    conn.execute("UPDATE mbx_boxes SET push_exp = NULL, push_voip = 0", [])?;
    Ok(())
}

/// The targets that carry the device's VoIP token are out of date (it changed or went, D-209): those mailboxes get
/// new ones.
pub(crate) fn clear_push_voip(conn: &Connection) -> Result<()> {
    conn.execute(
        "UPDATE mbx_boxes SET push_exp = NULL, push_voip = 0 WHERE push_voip = 1",
        [],
    )?;
    Ok(())
}

/// The link's mailbox rows go with it.
pub(crate) fn forget_link(conn: &Connection, link: &LinkId) -> Result<()> {
    for t in [
        "mbx_boxes",
        "mbx_epochs",
        "mbx_peer",
        "mbx_file_out",
        "mbx_file_in",
    ] {
        conn.execute(
            &format!("DELETE FROM {t} WHERE link_id = ?1"),
            params![&link.0[..]],
        )?;
    }
    Ok(())
}

/// The contact's applied announcement.
pub(crate) struct Peer {
    /// Epoch.
    pub epoch: u32,
    /// The write seed `ws`; `None`: write only directly.
    pub seed: Option<Secret32>,
    /// The servers in order, in their text form (the URL, and the contact's pins for a self-signed one).
    pub servers: Vec<String>,
}

/// The contact's announcement, if it applied one.
pub(crate) fn peer(conn: &Connection, link: &LinkId) -> Result<Option<Peer>> {
    let row = conn
        .query_row(
            "SELECT epoch, seed, servers FROM mbx_peer WHERE link_id = ?1",
            params![&link.0[..]],
            |r| {
                Ok((
                    r.get::<_, i64>(0)?,
                    r.get::<_, Option<Vec<u8>>>(1)?,
                    r.get::<_, String>(2)?,
                ))
            },
        )
        .optional()?;
    Ok(row.map(|(epoch, s, servers)| Peer {
        epoch: epoch as u32,
        seed: seed(s),
        servers: serde_json::from_str(&servers).unwrap_or_default(),
    }))
}

/// Apply the contact's announcement (already checked by the format, MAILBOX §4.4), inside the transaction that
/// records its message: only a newer epoch, at most [`antenna_proto::mailbox::MAX_PER_DAY`] a day. A newer epoch puts
/// the queue's mailbox copies back to "not in a mailbox": they go once more into the new epoch's mailbox, which also
/// brings back what a server lost (§4.9; a second copy is a `duplicate` for the recipient). Returns whether it
/// applied.
pub(crate) fn apply_peer(
    conn: &Connection,
    link: &LinkId,
    cap: &MbxCap,
    n: u64,
    now_ms: u64,
) -> Result<bool> {
    let day = now_ms / 86_400_000;
    let prev = conn
        .query_row(
            "SELECT epoch, day, day_count FROM mbx_peer WHERE link_id = ?1",
            params![&link.0[..]],
            |r| {
                Ok((
                    r.get::<_, i64>(0)?,
                    r.get::<_, i64>(1)?,
                    r.get::<_, i64>(2)?,
                ))
            },
        )
        .optional()?;
    let count = match prev {
        Some((epoch, _, _)) if epoch >= cap.epoch as i64 => return Ok(false),
        Some((_, d, c)) if d == day as i64 => {
            if c as usize >= antenna_proto::mailbox::MAX_PER_DAY {
                tracing::info!(
                    "mailbox: the contact's announcements are over the daily limit; not applied"
                );
                return Ok(false);
            }
            c + 1
        }
        _ => 1,
    };
    // The text form keeps the contact's pins with each URL (D-148)
    let servers: Vec<String> = cap.servers.iter().map(|s| s.to_spec()).collect();
    conn.execute(
        "INSERT INTO mbx_peer(link_id, epoch, seed, servers, grace_until, n, day, day_count)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
         ON CONFLICT(link_id) DO UPDATE SET epoch = excluded.epoch, seed = excluded.seed, servers = excluded.servers,
           grace_until = excluded.grace_until, n = excluded.n, day = excluded.day, day_count = excluded.day_count",
        params![
            &link.0[..],
            cap.epoch as i64,
            cap.seed.as_ref().map(|s| &s[..]),
            serde_json::to_string(&servers).unwrap_or_else(|_| "[]".into()),
            cap.grace_until as i64,
            n as i64,
            day as i64,
            count
        ],
    )?;
    conn.execute(
        "UPDATE outbox SET mbx_epoch = NULL WHERE link_id = ?1 AND mbx_epoch < ?2",
        params![&link.0[..], cap.epoch as i64],
    )?;
    Ok(true)
}

/// A queued message without a mailbox copy.
pub(crate) struct Unput {
    /// The queue's row.
    pub seq: i64,
    /// The message's ID, for its `in_mailbox` status (D-147).
    pub id: MessageId,
    /// The routing blob, CBOR.
    pub blob: Vec<u8>,
    /// A person will see it (text, file, request): the copy asks the server to wake the contact's phone (MAILBOX
    /// §6.4). Receipts, announcements and other service messages do not.
    pub notify: bool,
    /// A `call_ring` that rings (not its `end`): the copy asks the server to ring the phone with a VoIP push where the
    /// phone allows it (D-209).
    pub call: bool,
}

/// The message kinds a person will see and the contact's phone should be woken for (MAILBOX §6.4); a wake, an SOS and
/// "I'm OK" too (PROTOCOL §30.3), which are `control` messages with a row in `wakes`, and a call to a node that could
/// not be reached and its end (PROTOCOL §26.9), `control` messages with a row in `call_rings`.
pub(crate) fn notifies(kind: Option<&str>, wake: bool) -> bool {
    wake || matches!(kind, Some("text" | "file" | "request"))
}

/// Queued messages without a mailbox copy, oldest first.
pub(crate) fn unput(conn: &Connection, link: &LinkId) -> Result<Vec<Unput>> {
    let mut st = conn.prepare(
        "SELECT o.seq, o.msg_id, o.blob, m.kind, EXISTS(SELECT 1 FROM wakes w WHERE w.msg_id = o.msg_id)
                OR EXISTS(SELECT 1 FROM call_rings c WHERE c.msg_id = o.msg_id),
                EXISTS(SELECT 1 FROM call_rings c WHERE c.msg_id = o.msg_id AND c.incoming = 0 AND c.ended = 0)
         FROM outbox o LEFT JOIN messages m ON m.id = o.msg_id
         WHERE o.link_id = ?1 AND o.mbx_epoch IS NULL ORDER BY o.seq",
    )?;
    let rows = st.query_map(params![&link.0[..]], |r| {
        Ok((
            r.get::<_, i64>(0)?,
            r.get::<_, Vec<u8>>(1)?,
            r.get(2)?,
            r.get::<_, Option<String>>(3)?,
            r.get::<_, bool>(4)?,
            r.get::<_, bool>(5)?,
        ))
    })?;
    let mut out = Vec::new();
    for r in rows {
        let (seq, id, blob, kind, wake, call) = r?;
        let Ok(id) = <[u8; 32]>::try_from(id) else {
            return Err(crate::error::Error::internal(
                "db: a message id in the queue is not 32 bytes",
            ));
        };
        out.push(Unput {
            seq,
            id: MessageId(id),
            blob,
            notify: notifies(kind.as_deref(), wake),
            call,
        });
    }
    Ok(out)
}

/// The queued message has a copy in the contact's mailbox of `epoch`. False when it is no longer queued (delivered
/// directly meanwhile).
pub(crate) fn set_put(conn: &Connection, seq: i64, epoch: u32) -> Result<bool> {
    let n = conn.execute(
        "UPDATE outbox SET mbx_epoch = ?2 WHERE seq = ?1",
        params![seq, epoch],
    )?;
    Ok(n > 0)
}

/// Queued messages with a copy in the contact's mailbox.
pub(crate) fn in_mailbox(conn: &Connection, link: &LinkId) -> Result<u64> {
    let n: i64 = conn.query_row(
        "SELECT count(*) FROM outbox WHERE link_id = ?1 AND mbx_epoch IS NOT NULL",
        params![&link.0[..]],
        |r| r.get(0),
    )?;
    Ok(n as u64)
}

/// The contact's message names these parents: those of our queued messages are delivered (§9.2: from the `parents`
/// of the contact's next message; a signed message of the contact that lists ours proves it has ours). Returns them.
pub(crate) fn delivered_by_parents(
    conn: &Connection,
    link: &LinkId,
    parents: &[MessageId],
) -> Result<Vec<MessageId>> {
    let mut out = Vec::new();
    for p in parents {
        let n = conn.execute(
            "DELETE FROM outbox WHERE link_id = ?1 AND msg_id = ?2",
            params![&link.0[..], &p.0[..]],
        )?;
        if n > 0 {
            out.push(*p);
        }
    }
    Ok(out)
}

/// The contact's history summary proves it has this side's messages `n ≤ count` (their chain matched, MAILBOX §17,
/// D-146): those still queued are delivered. `author` is this side's link-root, under which its agents' messages are
/// counted too. Returns them in queue order.
pub(crate) fn delivered_by_count(
    conn: &Connection,
    link: &LinkId,
    author: &[u8; 32],
    count: u64,
) -> Result<Vec<MessageId>> {
    let count = count.min(i64::MAX as u64) as i64;
    let mut st = conn.prepare(
        "SELECT o.msg_id FROM outbox o JOIN messages m ON m.id = o.msg_id \
         WHERE o.link_id = ?1 AND m.author = ?2 AND m.n >= 1 AND m.n <= ?3 ORDER BY o.seq",
    )?;
    let ids = st
        .query_map(params![&link.0[..], &author[..], count], |r| {
            r.get::<_, Vec<u8>>(0)
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    let mut out = Vec::new();
    for id in ids {
        let Ok(a) = <[u8; 32]>::try_from(id.as_slice()) else {
            continue;
        };
        conn.execute(
            "DELETE FROM outbox WHERE link_id = ?1 AND msg_id = ?2",
            params![&link.0[..], &a[..]],
        )?;
        out.push(MessageId(a));
    }
    Ok(out)
}

/// The contact's summary shows it lacks this side's messages `from..=to`: those of them still queued with a copy in
/// its mailbox lose the mark, so the queue puts a fresh copy into its current mailbox (the server lost the blob, or
/// let it expire). Returns how many.
pub(crate) fn reput(
    conn: &Connection,
    link: &LinkId,
    author: &[u8; 32],
    from: u64,
    to: u64,
) -> Result<usize> {
    let n = conn.execute(
        "UPDATE outbox SET mbx_epoch = NULL WHERE link_id = ?1 AND mbx_epoch IS NOT NULL AND msg_id IN \
         (SELECT id FROM messages WHERE link_id = ?1 AND author = ?2 AND n >= ?3 AND n <= ?4)",
        params![
            &link.0[..],
            &author[..],
            from.min(i64::MAX as u64) as i64,
            to.min(i64::MAX as u64) as i64
        ],
    )?;
    Ok(n)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::store::Db;

    fn db() -> (tempfile::TempDir, Db) {
        let dir = tempfile::tempdir().unwrap();
        let db = Db::open(&dir.path().join("t.db"), &zeroize::Zeroizing::new([1; 32])).unwrap();
        (dir, db)
    }

    fn cap(epoch: u64) -> MbxCap {
        MbxCap {
            v: 1,
            epoch,
            seed: Some([epoch as u8; 32]),
            servers: vec![antenna_proto::mailbox::MbxServer {
                url: "https://mbx.example.com/".into(),
                pin: None,
            }],
            grace_until: 0,
        }
    }

    #[test]
    fn pins_go_with_each_server_into_the_announcement_and_back() {
        use antenna_proto::mailbox::{MbxServer, Pin};
        let (_d, db) = db();
        let c = db.conn();
        let link = LinkId([6; 32]);
        let pinned = MbxServer {
            url: "https://203.0.113.7:8443/".into(),
            pin: Some(vec![Pin([4; 32])]),
        };
        let servers = vec![pinned.to_spec(), "https://mbx.example.com/".to_string()];
        let bs = [3u8; 32];
        insert_epoch(
            c,
            &NewEpoch {
                link: &link,
                epoch: 0,
                bs: Some(&bs),
                servers: &servers,
                cause: "first",
                now_ms: 1,
                grace_until: 2,
            },
        )
        .unwrap();
        let cap = current(c, &link).unwrap().unwrap().cap(&link, 0);
        assert!(cap.valid());
        assert_eq!(cap.servers[0], pinned);
        assert_eq!(cap.servers[1].pin, None);
        // The contact's side keeps the pins with the URLs it writes to
        let other = LinkId([7; 32]);
        assert!(apply_peer(c, &other, &cap, 3, 20_000 * 86_400_000).unwrap());
        assert_eq!(peer(c, &other).unwrap().unwrap().servers, servers);
    }

    #[test]
    fn only_a_newer_epoch_applies_and_at_most_ten_a_day() {
        let (_d, db) = db();
        let c = db.conn();
        let link = LinkId([5; 32]);
        let day = 20_000 * 86_400_000;
        assert!(apply_peer(c, &link, &cap(1), 3, day).unwrap());
        assert!(!apply_peer(c, &link, &cap(1), 4, day).unwrap());
        assert!(!apply_peer(c, &link, &cap(0), 5, day).unwrap());
        assert_eq!(peer(c, &link).unwrap().unwrap().epoch, 1);
        for e in 2..=10 {
            assert!(apply_peer(c, &link, &cap(e), e, day).unwrap(), "{e}");
        }
        // The eleventh of the day is recorded in the history by the caller, not applied here
        assert!(!apply_peer(c, &link, &cap(11), 11, day).unwrap());
        assert_eq!(peer(c, &link).unwrap().unwrap().epoch, 10);
        // The next day it applies
        assert!(apply_peer(c, &link, &cap(11), 11, day + 86_400_000).unwrap());
        let p = peer(c, &link).unwrap().unwrap();
        assert_eq!((p.epoch, *p.seed.unwrap()), (11, [11; 32]));
        assert_eq!(p.servers, vec!["https://mbx.example.com/".to_string()]);
    }

    /// Both ways a link sends (D-189): `reachable_by_mailbox` with `server_only` off and on.
    fn reachable(c: &Connection, link: &LinkId) -> [bool; 2] {
        [false, true].map(|server_only| reachable_by_mailbox(c, link, server_only).unwrap())
    }

    /// A queued `control` message of the link, its stored `core` as given.
    fn queue_control(c: &Connection, link: &LinkId, id: u8, core: &[u8]) {
        c.execute(
            "INSERT INTO messages(id, link_id, direction, author, lamport, ts, kind, body, core, received_ms)
             VALUES (?1, ?2, 'out', ?3, 1, 1, 'control', '', ?4, 1)",
            params![&[id; 32][..], &link.0[..], &[9u8; 32][..], core],
        )
        .unwrap();
        c.execute(
            "INSERT INTO outbox(link_id, msg_id, blob, created_ms) VALUES (?1, ?2, x'00', 1)",
            params![&link.0[..], &[id; 32][..]],
        )
        .unwrap();
    }

    fn control_core(body: antenna_proto::envelope::Body) -> Vec<u8> {
        antenna_proto::to_cbor(&antenna_proto::envelope::EnvelopeCore {
            salt: [3; 32],
            author: [9; 32],
            parents: vec![],
            lamport: 1,
            ts: 1,
            n: 1,
            kind: antenna_proto::envelope::MessageType::Control,
            body,
            to: None,
            topic: None,
            urgent: None,
            reply: None,
            fwd: None,
        })
        .unwrap()
    }

    #[test]
    fn a_link_sleeps_only_once_the_contact_has_the_current_epoch() {
        let (_d, db) = db();
        let c = db.conn();
        // Rows of a link that is not in `links`: the foreign keys are not what is tested here
        c.execute_batch("PRAGMA foreign_keys = OFF").unwrap();
        let link = LinkId([6; 32]);
        let servers = vec!["https://mbx.example.com/".to_string()];
        let epoch = |n: u32, bs: Option<&[u8; 32]>, servers: &[String]| {
            insert_epoch(
                c,
                &NewEpoch {
                    link: &link,
                    epoch: n,
                    bs,
                    servers,
                    cause: "first",
                    now_ms: 1,
                    grace_until: 2,
                },
            )
            .unwrap();
        };
        assert_eq!(reachable(c, &link), [false; 2], "no epoch");
        epoch(0, None, &[]);
        set_announced(c, &link, 0).unwrap();
        assert_eq!(
            reachable(c, &link),
            [false; 2],
            "an epoch without mailboxes"
        );
        epoch(1, Some(&[7; 32]), &servers);
        assert_eq!(reachable(c, &link), [false; 2], "not announced");
        set_announced(c, &link, 1).unwrap();
        assert_eq!(reachable(c, &link), [true; 2]);
        // A queued `control` message that cannot be read may be the announcement: the contact may not have it yet
        queue_control(c, &link, 8, &[0]);
        assert_eq!(reachable(c, &link), [false; 2], "unreadable control queued");
        c.execute("DELETE FROM outbox", []).unwrap();
        // The announcement waits in the queue, both ways of sending
        let cap = antenna_proto::envelope::Body::Mailbox(MbxCap {
            v: 1,
            epoch: 1,
            seed: Some([4; 32]),
            servers: vec![antenna_proto::mailbox::MbxServer {
                url: "https://mbx.example.com/".into(),
                pin: None,
            }],
            grace_until: 0,
        });
        queue_control(c, &link, 10, &control_core(cap));
        assert_eq!(reachable(c, &link), [false; 2], "announcement queued");
        c.execute("DELETE FROM outbox", []).unwrap();
        // Any other `control` message (a closeness bit): it keeps the link awake only while the queue may still
        // deliver over the link; through the mailbox alone it leaves without the endpoint (D-189)
        let closeness =
            antenna_proto::envelope::Body::Closeness(antenna_proto::closeness::ClosenessBody {
                wake: false,
            });
        queue_control(c, &link, 11, &control_core(closeness));
        assert_eq!(reachable(c, &link), [false, true], "closeness queued");
        c.execute("DELETE FROM outbox", []).unwrap();
        assert_eq!(reachable(c, &link), [true; 2]);
    }

    #[test]
    fn a_summary_delivers_only_what_it_counts_and_marks_the_rest_for_a_fresh_copy() {
        let (_d, db) = db();
        let c = db.conn();
        c.execute_batch("PRAGMA foreign_keys = OFF").unwrap();
        let link = LinkId([6; 32]);
        let me = [1u8; 32];
        let them = [2u8; 32];
        // My messages n = 1…4 queued, 1…3 with a copy in the contact's mailbox; one of the contact's messages
        for (k, author) in [(1u8, me), (2, me), (3, me), (4, me), (5, them)] {
            let n = if author == me { k } else { 1 };
            c.execute(
                "INSERT INTO messages(id, link_id, direction, author, lamport, ts, kind, body, core, received_ms, n)
                 VALUES (?1, ?2, 'out', ?3, 1, 1, 'text', '', x'00', 1, ?4)",
                params![&[k; 32][..], &link.0[..], &author[..], n],
            )
            .unwrap();
            if author == me {
                c.execute(
                    "INSERT INTO outbox(link_id, msg_id, blob, created_ms, mbx_epoch) VALUES (?1, ?2, x'00', 1, ?3)",
                    params![&link.0[..], &[k; 32][..], (k < 4).then_some(0)],
                )
                .unwrap();
            }
        }
        // The contact counts two of mine: those two leave the queue, nothing else does
        let got = delivered_by_count(c, &link, &me, 2).unwrap();
        assert_eq!(got, [MessageId([1; 32]), MessageId([2; 32])]);
        assert!(delivered_by_count(c, &link, &me, 0).unwrap().is_empty());
        assert!(delivered_by_count(c, &link, &them, 9).unwrap().is_empty());
        assert_eq!(in_mailbox(c, &link).unwrap(), 1);
        // It lacks 3…4: the copy of 3 is put again, 4 has none yet anyway
        assert_eq!(reput(c, &link, &me, 3, 4).unwrap(), 1);
        assert_eq!(in_mailbox(c, &link).unwrap(), 0);
        assert_eq!(unput(c, &link).unwrap().len(), 2);
    }
}
