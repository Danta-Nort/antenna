// SPDX-License-Identifier: AGPL-3.0-only
//! The phone's Notification Service Extension (D-164, `docs/MAILBOX.md` §6.5 stages M3a and M3b; experimental).
//!
//! A sleeping iPhone is woken by a push that says only "New message" (D-163). iOS then runs the app's extension for a
//! few seconds with about 24 MB of memory; [`run`] is what it calls. In order:
//!
//! 1. **One writer.** The data folder's lock ([`crate::data_lock`]), without waiting. If the app holds it (it is in
//!    the front, reading its mailboxes itself) or another extension does, nothing is touched: [`Outcome::Busy`], and
//!    the notification stays generic.
//! 2. **The key.** The root key from the device slot under the phone's device key (`keystore::slots::device_open`),
//!    never the password (Argon2id would not fit in the extension's memory). No slot (the owner locked Antenna) is
//!    [`Outcome::Locked`].
//! 3. **M3a, the spool.** One `get` of all this node's mailboxes on each server, without waiting; every new blob, still
//!    under the outer layer, goes into the spool ([`crate::mailbox::spool`]) and is `fsync`ed before the server is told
//!    to delete it (`ack`). The ratchet is not touched.
//! 4. **M3b, decryption.** The spool's blobs through the same `deliver` as the app's, in a mode that commits only a
//!    text to the person ([`crate::linksync::Via::Extension`]): a file, a request, a summary or anything else that needs
//!    the app's session afterwards is rolled back and stays in the spool for the app, which processes it when it opens.
//! 5. **What the notification says** ([`Notice`]): the contact's name and the text (or the kind of file) only for
//!    contacts at trust level 2 and above (D-184: an accepted contact, as in any messenger; level 1 and message
//!    requests say nothing), and only as much as the owner's choice allows ([`Preview`]).
//!
//! Nothing here starts a network endpoint, a link, a loop or a check worker: the database, the mailbox client over
//! HTTPS and one small runtime for it.

use std::{
    collections::HashMap,
    path::PathBuf,
    sync::{Arc, Mutex as StdMutex},
    time::{Duration, Instant},
};

use antenna_proto::{LinkId, ProtocolVersion, RoutingBlob, control::code, link::LinkResponse};

use crate::{
    crypto,
    data_lock::{self, Refusal},
    keystore::{self, slots::DeviceKey},
    linksync::Via,
    mailbox::{self, caps, client::BoxAnswer, db, spool},
    node::{LinkShared, NodeConfig},
    statefile::StateFile,
    store::Db,
    transport::{NetConfig, RelayConfig},
};

pub use crate::linksync::{CallGlance, Glance};
pub use antenna_proto::closeness::WakeKind;

/// How much a notification may say (the owner's choice in Settings, like Signal's "Show").
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Preview {
    /// The contact's name and the text (default).
    #[default]
    Content,
    /// The contact's name only.
    Name,
    /// Neither: "New message".
    Nothing,
}

impl Preview {
    /// The owner's choice by its name (`content`, `name`, `nothing`), as the app gives it with a call's session.
    pub fn from_name(s: &str) -> Option<Preview> {
        match s {
            "content" => Some(Preview::Content),
            "name" => Some(Preview::Name),
            "nothing" => Some(Preview::Nothing),
            _ => None,
        }
    }
}

/// What the extension is given.
#[derive(Debug, Clone)]
pub struct Config {
    /// The node's data folder (in the app group's container).
    pub data_dir: PathBuf,
    /// The phone's device key, from its keychain.
    pub device_key: DeviceKey,
    /// The phone's unlock key, when its keychain gives it (only while the phone is unlocked, D-164 as amended
    /// 2026-12-06). Without it a split store opens without its history: nothing is committed and every blob waits in
    /// the spool.
    pub unlock_key: Option<DeviceKey>,
    /// The owner's choice.
    pub preview: Preview,
    /// Work stops when this has passed (iOS gives the extension about 30 s); what is left stays in the spool.
    pub deadline: Duration,
    /// How long to wait for the data folder while the app holds it: the app gives it up when it parks, after putting
    /// what it just sent into the mailboxes (at most 15 s). Within [`Self::deadline`].
    pub lock_wait: Duration,
    /// TESTS ONLY, honoured only by debug builds: plain `http://` to a loopback mailbox server.
    pub http_loopback: bool,
    /// TESTS ONLY, honoured only by debug builds: the run ends right after its first durable step (a blob spooled, or a
    /// mailbox acknowledged), as a kill of the extension there would.
    pub crash_after_first_step: bool,
}

/// What the notification may show about one message.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Notice {
    /// The contact's name, or `None`: the generic title.
    pub title: Option<String>,
    /// The group the message was written in (its name), shown with the author's name ("Anna in Family"), or alone
    /// when the author is not a contact here; `None`: a person's chat.
    pub group: Option<String>,
    /// The contact's agent that wrote it (its name), shown with the contact's name as the chat with the agent is
    /// ("Anna · Helper"); `None`: the person.
    pub agent: Option<String>,
    /// The text or the kind of file, or `None`: the generic text.
    pub glance: Option<Glance>,
    /// Groups a contact's notifications (`threadIdentifier`); `None` keeps them with the generic ones.
    pub thread: Option<String>,
    /// How loud (PROTOCOL §30.1, D-174): by the contact's closeness, and a ring for a wake that rang.
    pub level: NoticeLevel,
    /// What the notification rings for: a wake's message ID (64 hex), or a call's ID (32 hex, PROTOCOL §26.9). The
    /// phone names its alarm by it, and a later notice of the same call (its end) takes the ringing one away.
    pub id: Option<String>,
    /// The contact's picture for the notification's sender (iOS communication notifications), only on a notice that
    /// names the contact; `None`: no picture (the phone shows the initials).
    pub picture: Option<NoticePicture>,
}

/// The picture a notice shows for its contact ([`attach_picture`]).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum NoticePicture {
    /// Their photo: its id in [`Report::pictures`], which holds the bytes once for all of the run's notices.
    Photo(String),
    /// Their drawn picture's id (`set1/fox`), drawn from the app's own assets.
    Drawn(String),
}

/// How loud a notification is (D-174): what the closeness level allows (iOS interruption levels).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum NoticeLevel {
    /// A `limited` contact: no sound, no banner (`.passive`).
    Passive,
    /// As set (`.active`).
    #[default]
    Active,
    /// Breaks Focus (`.timeSensitive`), and iOS labels it "Time Sensitive" on the lock screen: only a call that rings
    /// from a `close` contact, or a wake or SOS from a `close` or `family` contact that did not ring (D-174, amended
    /// 2026-12-09). Never an ordinary message.
    TimeSensitive,
    /// A wake that rang (PROTOCOL §30.3), or a call from a `family` contact that rings (§26.9): time-sensitive and
    /// loud, and an alarm where the phone allows one (it rings through silent mode); the name is shown whatever the
    /// trust level.
    Ring,
}

/// What came of a run.
#[derive(Debug)]
pub enum Outcome {
    /// The app or another extension holds the data folder.
    Busy,
    /// No device slot, or it did not open: the owner locked Antenna, or it was never unlocked on this phone.
    Locked,
    /// It ran.
    Done(Report),
}

/// A finished run.
#[derive(Debug, Default)]
pub struct Report {
    /// Blobs read from the servers and spooled now.
    pub fetched: usize,
    /// Blobs left in the spool for the app.
    pub left: usize,
    /// The new messages a person reads, in order.
    pub notices: Vec<Notice>,
    /// Messages from blocked contacts in this run (PROTOCOL §30.1): never shown; when nothing else came, the
    /// extension shows nothing at all.
    pub hidden: usize,
    /// Group items nobody reads (a read mark, a rename, a membership change, a muted group's message) that woke the
    /// phone: like [`Self::hidden`], with nothing else the extension shows nothing.
    pub quiet: usize,
    /// The photos the notices show ([`NoticePicture::Photo`]), by id: each the JPEG this node made from a contact's
    /// rebuilt pixels (at most `antenna_proto::picture::MAX_PHOTO` bytes), once per contact however many notices.
    pub pictures: std::collections::BTreeMap<String, Vec<u8>>,
}

/// The longest text a notification gets, in characters.
const TEXT_MAX: usize = 160;

/// Runs the extension's work (blocking; a small runtime of its own for HTTP).
pub fn run(cfg: &Config) -> Outcome {
    let started = Instant::now();
    let dir = &cfg.data_dir;
    let _lock = match lock_within(dir, cfg.lock_wait.min(cfg.deadline)) {
        Ok(f) => f,
        Err(Refusal::Locked(_)) => return Outcome::Busy,
        // A lock that cannot be taken is a "no" (could not verify = refuse)
        Err(e) => {
            tracing::warn!("extension: data folder: {e}");
            return Outcome::Busy;
        }
    };
    let opened = keystore::read(dir).and_then(|ks| open_store(cfg, &ks));
    let (db, state_key) = match opened {
        Ok(x) => x,
        Err(e) => {
            if e.code != code::LOCKED {
                tracing::warn!("extension: the node does not open: {}", e.code);
            }
            return Outcome::Locked;
        }
    };
    let statefile = Arc::new(StateFile::load(dir, state_key));
    if let Err(e) = crate::node::check_rollback(&db, &statefile) {
        tracing::warn!("extension: state counters: {}", e.code);
        return Outcome::Locked;
    }
    let http_loopback = cfg!(debug_assertions) && cfg.http_loopback;
    let mbx = mailbox::MbxShared::load(
        &db,
        mailbox::MailboxConfig {
            wait: Duration::ZERO,
            http_loopback,
            get_boxes: mailbox::GET_BOXES,
            test_via: None,
        },
    );
    let db = Arc::new(StdMutex::new(db));
    let mut report = Report::default();
    // The entries this run spooled: only their deferred blobs get a notification (an older one already had it)
    let mut fresh = std::collections::HashSet::new();
    if mbx.enabled() {
        match tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
        {
            Ok(rt) => {
                let left = cfg.deadline.saturating_sub(started.elapsed());
                let stop = cfg!(debug_assertions) && cfg.crash_after_first_step;
                let fetch = fetch_to_spool(dir, &db, &mbx, stop);
                fresh = rt
                    .block_on(async { tokio::time::timeout(left, fetch).await })
                    .unwrap_or_default();
                report.fetched = fresh.len();
                if stop {
                    report.left = spool::count(dir);
                    return Outcome::Done(report);
                }
            }
            Err(e) => tracing::warn!("extension: runtime: {e}"),
        }
    }
    let node_cfg = Arc::new(NodeConfig::new(
        dir.clone(),
        NetConfig {
            relay: RelayConfig::Disabled,
            bind_ip: None,
        },
    ));
    let locked = db
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .mode()
        == crate::store::split::Mode::Receive;
    let ctx = Drain {
        cfg,
        locked,
        db: &db,
        statefile: &statefile,
        node_cfg: &node_cfg,
        mbx: &mbx,
        fresh: &fresh,
        started,
    };
    ctx.run(&mut report);
    report.left = spool::count(dir);
    Outcome::Done(report)
}

/// The node's store and the state counter file's key, from the device slot and, while the phone is unlocked, the
/// unlock slot (D-164 as amended 2026-12-06). A store that is one file, or a split whose slots were not rewritten yet,
/// opens from the root key in the device slot as before; the extension never splits a store (the app does). A split
/// store opens with its history only with the unlock key; otherwise without it.
fn open_store(cfg: &Config, ks: &[u8]) -> crate::error::Result<(Db, crate::crypto::Secret32)> {
    use keystore::slots::{self, DeviceOpened};
    let dir = &cfg.data_dir;
    let full = |root: keystore::RootKey| -> crate::error::Result<(Db, crate::crypto::Secret32)> {
        let key = root.db_key();
        let db = if crate::store::split::is_split_at(dir, &key)? {
            Db::open_split(dir, &key, &root.history_key())?
        } else {
            Db::open(&dir.join(crate::store::FILE_NAME), &key)?
        };
        Ok((db, root.state_key()))
    };
    match slots::device_open_any(dir, cfg.device_key.bytes(), ks)? {
        DeviceOpened::Root(root) => full(root),
        DeviceOpened::Receive(keys) => {
            let unlocked = cfg
                .unlock_key
                .as_ref()
                .and_then(|k| slots::unlock_open(dir, k.bytes(), ks).ok())
                .filter(|r| {
                    crate::crypto::ct_eq(r.fingerprint().as_slice(), keys.fingerprint.as_slice())
                });
            match unlocked {
                Some(root) => full(root),
                None => Ok((Db::open_receive(dir, &keys.db)?, keys.state.clone())),
            }
        }
    }
}

/// The data folder's lock, waiting up to `wait` while another process holds it. The app holds it until it has parked:
/// a message that comes in the seconds after the person leaves the app (the park first puts what was just sent into
/// the mailboxes, up to 15 s) found it taken, and the notification said only "New message" under the app's name.
fn lock_within(dir: &std::path::Path, wait: Duration) -> Result<std::fs::File, Refusal> {
    let until = Instant::now() + wait;
    loop {
        match data_lock::lock(dir) {
            Err(Refusal::Locked(p)) => {
                if Instant::now() >= until {
                    return Err(Refusal::Locked(p));
                }
                std::thread::sleep(Duration::from_millis(100));
            }
            r => return r,
        }
    }
}

/// M3a: one read of every mailbox, each new blob spooled durably, then acknowledged. Returns the entries written.
async fn fetch_to_spool(
    dir: &std::path::Path,
    db: &Arc<StdMutex<Db>>,
    mbx: &mailbox::MbxShared,
    crash_after_first_step: bool,
) -> std::collections::HashSet<String> {
    let mut spooled = std::collections::HashSet::new();
    let Ok(client) = mbx.client() else {
        return spooled;
    };
    let servers = {
        let db = db.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        db::servers(db.conn()).unwrap_or_default()
    };
    for url in servers {
        let boxes = {
            let db = db.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            let links = db::links_with_boxes(db.conn()).unwrap_or_default();
            db::readable(db.conn(), &url, &links).unwrap_or_default()
        };
        for chunk in boxes.chunks(mailbox::GET_BOXES) {
            let req: Vec<([u8; 32], u64)> = chunk.iter().map(|b| (*b.rcap, b.after)).collect();
            let answers = match client.get(&url, &req, mailbox::GET_MAX, 0, false).await {
                Ok(a) => a,
                Err(e) => {
                    tracing::debug!("extension: get: {}", e.code());
                    continue;
                }
            };
            for a in answers {
                let BoxAnswer::Items { i, items, .. } = a else {
                    // A lost mailbox is the app's to replace (a new epoch)
                    continue;
                };
                let Some(b) = chunk.get(i as usize) else {
                    continue;
                };
                let mut through = b.after;
                let mut n = 0;
                for item in items.into_iter().filter(|it| it.seq > b.after) {
                    let seq = item.seq;
                    let entry = spool::Entry::new(&url, &b.rcap, seq, item.blob);
                    match spool::put(dir, &entry) {
                        Ok(new) => {
                            through = seq;
                            if new {
                                n += 1;
                                spooled.insert(entry.file_name());
                            }
                        }
                        // Not durable: not acknowledged, the server keeps it
                        Err(e) => {
                            tracing::warn!("extension: spool: {}", e.kind());
                            break;
                        }
                    }
                    if crash_after_first_step {
                        return spooled;
                    }
                }
                if through > b.after {
                    // The spool holds them durably: the server may delete them now
                    match client.ack(&url, &b.rcap, through).await {
                        Ok(()) => {
                            let db = db.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
                            let _ = db::set_after(db.conn(), b, through, n as u64);
                            if crash_after_first_step {
                                return spooled;
                            }
                        }
                        // The blobs come again and are the same entries
                        Err(e) => tracing::debug!("extension: ack: {}", e.code()),
                    }
                }
            }
        }
    }
    spooled
}

/// M3b: the spool's blobs, oldest first, through `deliver` in the extension's mode.
struct Drain<'a> {
    cfg: &'a Config,
    /// The phone is locked: the history is not open, nothing is committed (D-164, amended 2026-12-06).
    locked: bool,
    db: &'a Arc<StdMutex<Db>>,
    statefile: &'a Arc<StateFile>,
    node_cfg: &'a Arc<NodeConfig>,
    mbx: &'a Arc<mailbox::MbxShared>,
    fresh: &'a std::collections::HashSet<String>,
    started: Instant,
}

impl Drain<'_> {
    fn run(&self, report: &mut Report) {
        let entries = spool::list(&self.cfg.data_dir);
        if entries.is_empty() {
            return;
        }
        let (boxes, rows) = {
            let db = self
                .db
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            (
                mailbox::spool_boxes(db.conn(), &entries),
                db.links().unwrap_or_default(),
            )
        };
        let rows: HashMap<LinkId, crate::store::LinkRow> =
            rows.into_iter().map(|r| (r.link_id, r)).collect();
        let mut links: HashMap<LinkId, Arc<LinkShared>> = HashMap::new();
        // A link that has to wait (its level's limit, a temporary refusal) keeps the rest of its blobs waiting too
        let mut waiting: std::collections::HashSet<LinkId> = Default::default();
        for (path, e) in entries {
            if self.started.elapsed() >= self.cfg.deadline {
                break;
            }
            // While the phone is locked only this run's blobs are read, for their notifications; the older ones had
            // theirs and wait, untouched, for the history (each is read from the ratchet as committed, never replayed)
            if self.locked && !self.fresh.contains(&e.file_name()) {
                continue;
            }
            let Some(b) = boxes.get(&(e.url.clone(), e.tag)) else {
                // No mailbox of this node: nothing here can open it
                spool::remove(&path);
                continue;
            };
            let Some(row) = rows.get(&b.link) else {
                // The request inbox (PROTOCOL §29.8): a request is the app's to take; junk goes now, silently, after
                // one decryption at most. A request's answer waits for the app as it is.
                let db = self
                    .db
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                let inbox = crate::contacts::inbox::current_inbox(db.conn())
                    .ok()
                    .flatten()
                    .map(|(id, _)| id);
                if inbox == Some(b.link) {
                    let known = |l: &LinkId| rows.contains_key(l);
                    if crate::contacts::inbox::extension_keeps(db.conn(), b, &e.blob, &known) {
                        if self.fresh.contains(&e.file_name()) {
                            report.notices.push(request_notice(self.cfg.preview));
                        }
                    } else {
                        spool::remove(&path);
                        report.hidden += 1;
                    }
                }
                continue;
            };
            if waiting.contains(&b.link) {
                continue;
            }
            let Some(link) = self.link(&mut links, row) else {
                continue;
            };
            if !link.admit_incoming_now() {
                waiting.insert(b.link);
                continue;
            }
            let Some(ct) = caps::open(&b.kbox, &b.link, b.epoch, &e.blob) else {
                spool::remove(&path);
                continue;
            };
            let blob = RoutingBlob {
                v: ProtocolVersion::CURRENT,
                link: b.link,
                ct,
            };
            let fresh = self.fresh.contains(&e.file_name());
            let via = if self.locked {
                Via::ExtensionLocked
            } else {
                Via::Extension
            };
            let r = link.receive_deliver_via(&blob, via);
            // A piece of a file or a call's step does not count as one of the minute's messages (D-187, D-201)
            if matches!(&r, Ok(rcv) if rcv.file_piece.is_some() || rcv.call.is_some()) {
                link.refund_incoming();
            }
            if self.locked {
                // Whatever came of it, its notification was decided now, once
                spool::mark_shown(&path);
            }
            match r {
                // Left for the app (rolled back); the notification may still say what it is, once
                Ok(rcv) if rcv.deferred && fresh => match (rcv.group, rcv.glance) {
                    (Some(seen), _) => self.push_group(report, row, seen, &rows),
                    (None, Some(g)) => {
                        let rang = rcv.ring.as_ref().map(|r| r.id.clone());
                        self.push(report, row, g, rang, rcv.agent);
                    }
                    (None, None) => {}
                },
                Ok(rcv) if rcv.deferred => {}
                // Nothing is decided for good while the history is closed: a refusal may be for want of it
                _ if self.locked => {}
                Ok(rcv) => match rcv.resp {
                    LinkResponse::Rejected { reason } if mailbox::temporary(&reason) => {
                        waiting.insert(b.link);
                    }
                    LinkResponse::Rejected { .. } => spool::remove(&path),
                    _ => {
                        // Committed: the summary that answers reading (D-199) is the app's to send when it opens; the
                        // marker goes before the entry does, so a kill between the two leaves the entry (a duplicate
                        // the app drops) rather than a read nobody answers
                        if let Err(err) = spool::mark_read(&self.cfg.data_dir, &e.url, &b.rcap) {
                            tracing::warn!("mailbox spool: cannot mark a read: {}", err.kind());
                        }
                        // Shown already by a run while the phone was locked (D-164 as amended 2026-12-06)
                        let shown = spool::shown(&path);
                        spool::remove(&path);
                        if let Some(g) = rcv.glance
                            && !shown
                        {
                            let rang = rcv.ring.as_ref().map(|r| r.id.clone());
                            self.push(report, row, g, rang, rcv.agent);
                        }
                    }
                },
                Err(e) if mailbox::temporary(e.code) => {
                    waiting.insert(b.link);
                }
                Err(_) => spool::remove(&path),
            }
        }
        settle_calls(&mut report.notices);
    }

    /// The message's notice ([`notice_for`]) with the contact's picture when it names them, or one more hidden.
    fn push(
        &self,
        report: &mut Report,
        row: &crate::store::LinkRow,
        glance: Glance,
        rang: Option<String>,
        agent: Option<String>,
    ) {
        let Some(mut n) = notice_for(self.cfg.preview, row, glance, rang) else {
            report.hidden += 1;
            return;
        };
        // An agent's message names the agent with the contact, only where the contact is named
        if n.title.is_some() {
            n.agent = agent;
        }
        let db = self
            .db
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        attach_picture(
            db.conn(),
            &mut n,
            &row.link_id,
            row.trust,
            &mut report.pictures,
        );
        report.notices.push(n);
    }

    /// A group message's notice ([`group_notice`]) with its author's picture when it names them, or one more quiet.
    fn push_group(
        &self,
        report: &mut Report,
        via: &crate::store::LinkRow,
        seen: crate::groups::peek::Seen,
        rows: &HashMap<LinkId, crate::store::LinkRow>,
    ) {
        // The author when they are a contact here: the link it came over (the sequencer may be someone else)
        let author = seen
            .author
            .and_then(|l| rows.get(&l).or((via.link_id == l).then_some(via)));
        let Some(mut n) = group_notice(self.cfg.preview, &seen, author) else {
            report.quiet += 1;
            return;
        };
        if let Some(a) = author {
            let db = self
                .db
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            attach_picture(db.conn(), &mut n, &a.link_id, a.trust, &mut report.pictures);
        }
        report.notices.push(n);
    }

    fn link(
        &self,
        links: &mut HashMap<LinkId, Arc<LinkShared>>,
        row: &crate::store::LinkRow,
    ) -> Option<Arc<LinkShared>> {
        if let Some(l) = links.get(&row.link_id) {
            return Some(l.clone());
        }
        let l = LinkShared::offline(
            row,
            self.db.clone(),
            self.statefile.clone(),
            self.node_cfg.clone(),
            self.mbx.clone(),
        )
        .ok()?;
        links.insert(row.link_id, l.clone());
        Some(l)
    }
}

/// The notice of a blob that the session of a call on a locked phone read (D-164 as amended 2026-12-07): read as the
/// extension reads it while the phone is locked (from the ratchet as committed, everything rolled back), and shown as it
/// would show it, without the contact's picture. `None`: nothing to show (a call's step or ring, a blocked contact, a
/// group item nobody reads), or it did not decrypt.
pub(crate) fn locked_notice(
    link: &LinkShared,
    blob: &RoutingBlob,
    preview: Preview,
) -> Option<Notice> {
    let rcv = link.receive_deliver_via(blob, Via::ExtensionLocked).ok()?;
    if !rcv.deferred {
        return None;
    }
    let db = link
        .db
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    let row = db.link(&link.link_id).ok()?;
    match (rcv.group, rcv.glance) {
        (Some(seen), _) => {
            let author = match seen.author {
                Some(l) if l == row.link_id => Some(row.clone()),
                Some(l) => db.link(&l).ok(),
                None => None,
            };
            group_notice(preview, &seen, author.as_ref())
        }
        // A call rings through CallKit and its own push, and ends in the call log: not the session's to tell
        (None, Some(Glance::Call(_))) => None,
        (None, Some(g)) => {
            let rang = rcv.ring.as_ref().map(|r| r.id.clone());
            let mut n = notice_for(preview, &row, g, rang)?;
            // An agent's message names the agent with the contact, only where the contact is named
            if n.title.is_some() {
                n.agent = rcv.agent;
            }
            Some(n)
        }
        (None, None) => None,
    }
}

/// A notice as the app reads it: the fields of the extension's report (`antenna_nse_run`) and of the `notice` event
/// (CONTROL §50), without the contact's picture.
pub fn notice_info(n: &Notice) -> antenna_proto::control::NoticeInfo {
    let (kind, text) = match &n.glance {
        Some(Glance::Text(t)) => (Some("text"), Some(t.clone())),
        Some(Glance::Photo) => (Some("photo"), None),
        // A video message is a video to a reader that knows no more (its `video_note` mark, below)
        Some(Glance::Video) | Some(Glance::VideoNote(_)) => (Some("video"), None),
        Some(Glance::Voice(_)) => (Some("voice"), None),
        Some(Glance::File(_)) => (Some("file"), None),
        Some(Glance::Request) => (Some("request"), None),
        Some(Glance::MessageRequest) => (Some("message_request"), None),
        Some(Glance::Wake(k)) => (Some(k.as_str()), None),
        Some(Glance::Call(c)) if c.ringing => (Some("call"), None),
        Some(Glance::Call(_)) => (Some("missed_call"), None),
        None => (None, None),
    };
    let level = match n.level {
        NoticeLevel::Passive => "passive",
        NoticeLevel::Active => "active",
        NoticeLevel::TimeSensitive => "time_sensitive",
        NoticeLevel::Ring => "ring",
    };
    antenna_proto::control::NoticeInfo {
        title: n.title.clone(),
        kind: kind.map(str::to_string),
        text,
        thread: n.thread.clone(),
        level: level.into(),
        id: n.id.clone(),
        video: matches!(&n.glance, Some(Glance::Call(c)) if c.video),
        // Who in which chat, and what a file is called or how long a voice message is: each only when there is one
        group: n.group.clone(),
        agent: n.agent.clone(),
        name: match &n.glance {
            Some(Glance::File(name)) if !name.is_empty() => Some(name.clone()),
            _ => None,
        },
        duration_ms: match &n.glance {
            Some(Glance::Voice(ms)) | Some(Glance::VideoNote(ms)) => *ms,
            _ => None,
        },
        // A video message (D-213): "Video message" for a reader that knows the mark, "Video" for one that does not
        video_note: matches!(&n.glance, Some(Glance::VideoNote(_))),
    }
}

/// A notice by the contact's closeness (PROTOCOL §30.1): none for a blocked contact; quiet for a limited one; as set
/// for everyone else, close and family included, because iOS labels every time-sensitive notification "Time
/// Sensitive" and a message from family is not an emergency (D-174, amended 2026-12-09); a ring for a wake that
/// rang (`rang`: its message ID), which names the person whatever the trust level (the owner made them family to be
/// woken by them) and never shows text. A wake or SOS that did not ring keeps breaking Focus from close and family. A
/// call has its own rule ([`call_notice`]).
fn notice_for(
    preview: Preview,
    row: &crate::store::LinkRow,
    glance: Glance,
    rang: Option<String>,
) -> Option<Notice> {
    use antenna_proto::closeness::Closeness;
    let level = match (row.closeness, &glance) {
        (Closeness::Blocked, _) => return None,
        (Closeness::Limited, _) => NoticeLevel::Passive,
        (Closeness::Close | Closeness::Family, Glance::Wake(_)) => NoticeLevel::TimeSensitive,
        (Closeness::Normal | Closeness::Close | Closeness::Family, _) => NoticeLevel::Active,
    };
    // The placeholder label of a contact nobody named is never shown: its own name, or no name (PROTOCOL §31.1)
    let shown = row.shown_name();
    if let Glance::Call(c) = glance {
        return Some(call_notice(
            preview,
            Contact {
                closeness: row.closeness,
                trust: row.trust,
                label: shown.as_deref(),
                link: &row.link_id,
            },
            c,
        ));
    }
    if let Some(id) = rang {
        return Some(Notice {
            title: shown,
            group: None,
            agent: None,
            glance: Some(glance),
            thread: Some(thread_of(&row.link_id)),
            level: NoticeLevel::Ring,
            id: Some(id),
            picture: None,
        });
    }
    Some(Notice {
        level,
        ..notice(preview, row.trust, shown.as_deref(), &row.link_id, glance)
    })
}

/// The contact's picture on a notice that names them (iOS shows it as the sender's, with the app's icon in its
/// corner): what the window shows ([`crate::pictures::for_notice`]: a checked photo from trust level 2, or a drawn id).
/// A notice without the name (the owner's choice, D-184, or a level that never names) gets no picture either. A photo's
/// bytes go into `pictures` once, by their id; the notice carries the id.
fn attach_picture(
    conn: &rusqlite::Connection,
    n: &mut Notice,
    link: &LinkId,
    trust: u8,
    pictures: &mut std::collections::BTreeMap<String, Vec<u8>>,
) {
    if n.title.is_none() {
        return;
    }
    n.picture = match crate::pictures::for_notice(conn, link, trust) {
        Ok(Some(crate::pictures::ForNotice::Photo(jpeg))) => {
            let id = crate::pictures::photo_id(&jpeg);
            pictures.entry(id.clone()).or_insert(jpeg);
            Some(NoticePicture::Photo(id))
        }
        Ok(Some(crate::pictures::ForNotice::Drawn(d))) => Some(NoticePicture::Drawn(d)),
        Ok(None) => None,
        Err(e) => {
            tracing::debug!("extension: a contact's picture: {}", e.code);
            None
        }
    };
}

/// What a notice needs to know about the contact.
#[derive(Debug, Clone, Copy)]
struct Contact<'a> {
    closeness: antenna_proto::closeness::Closeness,
    trust: u8,
    /// What the person sees as the contact's name (`None`: nobody named it yet, PROTOCOL §31.1).
    label: Option<&'a str>,
    link: &'a LinkId,
}

fn thread_of(link: &LinkId) -> String {
    let thread = crypto::sha256(&[b"x/notify/v1/thread", &link.0]);
    data_encoding::HEXLOWER.encode(&thread[..8])
}

/// A call that rang through the history (PROTOCOL §26.9, D-178), the receiving node's verdict already taken: a call
/// that rings is a `ring` (with an alarm) from family, time-sensitive from close, active from normal, each with the
/// ringtone; a missed call (stale, ended by the caller, a level that never rings) is passive, without a sound. The
/// name shows from close and family, whatever the trust level (as a wake's: the owner chose to hear them through
/// Focus), and otherwise as for a message (trust level 3 and the owner's choice, SPEC §13). The caller is not
/// blocked here: [`notice_for`] took that.
fn call_notice(preview: Preview, row: Contact<'_>, c: CallGlance) -> Notice {
    use antenna_proto::closeness::Closeness;
    let close = matches!(row.closeness, Closeness::Close | Closeness::Family);
    let level = match (c.ringing, row.closeness) {
        (false, _) | (_, Closeness::Blocked | Closeness::Limited) => NoticeLevel::Passive,
        (true, Closeness::Family) => NoticeLevel::Ring,
        (true, Closeness::Close) => NoticeLevel::TimeSensitive,
        (true, Closeness::Normal) => NoticeLevel::Active,
    };
    let named = close || (row.trust >= 3 && preview != Preview::Nothing);
    Notice {
        title: if named {
            row.label.map(str::to_string)
        } else {
            None
        },
        group: None,
        agent: None,
        glance: Some(Glance::Call(c)),
        thread: named.then(|| thread_of(row.link)),
        level,
        id: Some(data_encoding::HEXLOWER.encode(&c.call)),
        picture: None,
    }
}

/// One run may bring a call's ring and its end together (the phone slept through the whole call): the ring is then
/// dropped, and only the missed call is shown.
fn settle_calls(notices: &mut Vec<Notice>) {
    let over: std::collections::HashSet<[u8; 16]> = notices
        .iter()
        .filter_map(|n| match n.glance {
            Some(Glance::Call(c)) if !c.ringing => Some(c.call),
            _ => None,
        })
        .collect();
    notices.retain(
        |n| !matches!(n.glance, Some(Glance::Call(c)) if c.ringing && over.contains(&c.call)),
    );
    // One missed call per call (its stale ring and its end)
    let mut seen = std::collections::HashSet::new();
    notices.retain(|n| match n.glance {
        Some(Glance::Call(c)) if !c.ringing => seen.insert(c.call),
        _ => true,
    });
}

/// The lowest trust level whose notifications name the contact and show the message (D-184): every accepted contact.
pub const NOTICE_MIN_TRUST: u8 = 2;

/// What a notification may say: nothing about a contact below [`NOTICE_MIN_TRUST`], and only what the owner allows.
/// `label` is the name the person sees (`None` for a contact nobody named: never its placeholder, PROTOCOL §31.1).
fn notice(
    preview: Preview,
    trust: u8,
    label: Option<&str>,
    link: &LinkId,
    glance: Glance,
) -> Notice {
    if trust < NOTICE_MIN_TRUST || preview == Preview::Nothing {
        return Notice {
            title: None,
            group: None,
            agent: None,
            glance: None,
            thread: None,
            level: NoticeLevel::Active,
            id: None,
            picture: None,
        };
    }
    Notice {
        title: label.map(str::to_string),
        group: None,
        agent: None,
        glance: (preview == Preview::Content).then(|| match glance {
            Glance::Text(t) => Glance::Text(shorten(&t)),
            g => g,
        }),
        thread: Some(thread_of(link)),
        level: NoticeLevel::Active,
        id: None,
        picture: None,
    }
}

/// A message request from someone who is not a contact (CONTACTS §6.4): that it is one, never who or what (D-184);
/// nothing with the owner's "show nothing".
fn request_notice(preview: Preview) -> Notice {
    Notice {
        title: None,
        group: None,
        agent: None,
        glance: (preview != Preview::Nothing).then_some(Glance::MessageRequest),
        thread: (preview != Preview::Nothing).then(|| "requests".to_string()),
        level: NoticeLevel::Active,
        id: None,
        picture: None,
    }
}

/// The group's thread: as a contact's ([`thread_of`]) over the group's 32-byte ID, so the app finds the chat a tapped
/// notification stands for in the same way.
fn thread_of_group(g: &antenna_proto::group::GroupId) -> String {
    thread_of(&LinkId(g.0))
}

/// A group message (`seen`, read by [`crate::groups::peek`]): the author's name with the group's ("Anna in Family")
/// when the author is a contact here at [`NOTICE_MIN_TRUST`] or above, else the group's name alone; the text or the
/// kind of the file as for a person, within the owner's choice; grouped by the group. Quiet from a limited author,
/// as set from anyone else, close and family included (D-174, amended 2026-12-09: never time-sensitive). `None`:
/// nothing to show (`quiet`, or a blocked author).
fn group_notice(
    preview: Preview,
    seen: &crate::groups::peek::Seen,
    author: Option<&crate::store::LinkRow>,
) -> Option<Notice> {
    use antenna_proto::closeness::Closeness;
    if seen.quiet {
        return None;
    }
    let level = match author.map(|a| a.closeness) {
        Some(Closeness::Blocked) => return None,
        Some(Closeness::Limited) => NoticeLevel::Passive,
        Some(Closeness::Normal | Closeness::Close | Closeness::Family) | None => {
            NoticeLevel::Active
        }
    };
    if preview == Preview::Nothing {
        return Some(Notice {
            title: None,
            group: None,
            agent: None,
            glance: None,
            thread: None,
            level,
            id: None,
            picture: None,
        });
    }
    let title = author
        .filter(|a| a.trust >= NOTICE_MIN_TRUST)
        .and_then(crate::store::LinkRow::shown_name);
    Some(Notice {
        title,
        group: Some(seen.name.clone()),
        agent: None,
        glance: seen
            .what
            .clone()
            .filter(|_| preview == Preview::Content)
            .map(|g| match g {
                Glance::Text(t) => Glance::Text(shorten(&t)),
                g => g,
            }),
        thread: Some(thread_of_group(&seen.group)),
        level,
        id: None,
        picture: None,
    })
}

/// At most [`TEXT_MAX`] characters, cut at a character, with an ellipsis when cut.
fn shorten(t: &str) -> String {
    let t = t.trim();
    match t.char_indices().nth(TEXT_MAX) {
        Some((i, _)) => format!("{}…", t[..i].trim_end()),
        None => t.to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use antenna_proto::closeness::Closeness;

    fn n(preview: Preview, trust: u8, g: Glance) -> Notice {
        notice(preview, trust, Some("Alice"), &LinkId([4; 32]), g)
    }

    /// Negative control (seen failing once): with the level check removed, a level 1 contact's name and text showed.
    #[test]
    fn below_level_two_a_notification_says_nothing() {
        let got = n(Preview::Content, 1, Glance::Text("hi".into()));
        assert_eq!(
            got,
            Notice {
                title: None,
                group: None,
                agent: None,
                glance: None,
                thread: None,
                level: NoticeLevel::Active,
                id: None,
                picture: None,
            }
        );
        // An accepted contact at the default level shows as in any messenger (D-184)
        let got = n(Preview::Content, 2, Glance::Text("hi".into()));
        assert_eq!(got.title.as_deref(), Some("Alice"));
        assert_eq!(got.glance, Some(Glance::Text("hi".into())));
        assert_eq!(got.thread.as_ref().map(String::len), Some(16));
    }

    #[test]
    fn the_owners_choice_limits_what_shows() {
        let got = n(Preview::Name, 5, Glance::Photo);
        assert_eq!((got.title.as_deref(), got.glance), (Some("Alice"), None));
        let got = n(Preview::Nothing, 5, Glance::Photo);
        assert_eq!((got.title, got.glance, got.thread), (None, None, None));
        assert_eq!(
            n(Preview::Content, 4, Glance::Video).glance,
            Some(Glance::Video)
        );
    }

    fn call(ringing: bool, id: u8) -> CallGlance {
        CallGlance {
            call: [id; 16],
            video: false,
            ringing,
        }
    }

    fn call_n(level: Closeness, trust: u8, preview: Preview, c: CallGlance) -> Notice {
        call_notice(
            preview,
            Contact {
                closeness: level,
                trust,
                label: Some("Alice"),
                link: &LinkId([4; 32]),
            },
            c,
        )
    }

    /// Negative control (seen failing once): with family's arm giving `TimeSensitive`, a family call rang without an
    /// alarm.
    #[test]
    fn a_call_rings_by_closeness_and_a_missed_one_is_silent() {
        let r = |level, trust| call_n(level, trust, Preview::Content, call(true, 1));
        assert_eq!(r(Closeness::Family, 2).level, NoticeLevel::Ring);
        assert_eq!(r(Closeness::Close, 2).level, NoticeLevel::TimeSensitive);
        assert_eq!(r(Closeness::Normal, 3).level, NoticeLevel::Active);
        assert_eq!(r(Closeness::Limited, 5).level, NoticeLevel::Passive);
        for level in [Closeness::Family, Closeness::Close, Closeness::Normal] {
            assert_eq!(
                call_n(level, 4, Preview::Content, call(false, 1)).level,
                NoticeLevel::Passive
            );
        }
        let n = r(Closeness::Family, 2);
        assert_eq!(n.id.as_deref(), Some("01".repeat(16).as_str()));
        assert_eq!(
            n.title.as_deref(),
            Some("Alice"),
            "family is named at level 2"
        );
        // A normal contact below level 3, or with the owner's "show nothing", is not named
        assert_eq!(r(Closeness::Normal, 2).title, None);
        assert_eq!(
            call_n(Closeness::Normal, 4, Preview::Nothing, call(true, 1)).title,
            None
        );
        assert_eq!(r(Closeness::Normal, 3).title.as_deref(), Some("Alice"));
    }

    /// Negative control (seen failing once): without `settle_calls`, a run with a call's ring and its end returned
    /// the ring too.
    #[test]
    fn a_ring_and_its_end_in_one_run_leave_one_missed_call() {
        let mut v = vec![
            call_n(Closeness::Family, 3, Preview::Content, call(true, 1)),
            call_n(Closeness::Family, 3, Preview::Content, call(true, 2)),
            n(Preview::Content, 3, Glance::Text("hi".into())),
            call_n(Closeness::Family, 3, Preview::Content, call(false, 1)),
            call_n(Closeness::Family, 3, Preview::Content, call(false, 1)),
        ];
        settle_calls(&mut v);
        let calls: Vec<(u8, bool)> = v
            .iter()
            .filter_map(|n| match n.glance {
                Some(Glance::Call(c)) => Some((c.call[0], c.ringing)),
                _ => None,
            })
            .collect();
        assert_eq!(calls, [(2, true), (1, false)]);
        assert_eq!(v.len(), 3);
    }

    /// Negative control (seen failing once): with the name check removed, the owner's "show nothing" still sent the
    /// contact's photo to the lock screen.
    #[test]
    fn a_notice_that_names_the_contact_carries_their_picture_once() {
        let dir = tempfile::tempdir().unwrap();
        let db = Db::open(
            &dir.path().join("x.db"),
            &zeroize::Zeroizing::new([7u8; 32]),
        )
        .unwrap();
        let c = db.conn();
        c.execute_batch("PRAGMA foreign_keys = OFF").unwrap();
        let link = LinkId([4; 32]);
        let mut pictures = std::collections::BTreeMap::new();
        let attach = |n: &mut Notice, trust, pictures: &mut _| {
            attach_picture(c, n, &link, trust, pictures);
        };
        // No picture announced: none
        let mut got = n(Preview::Content, 3, Glance::Text("hi".into()));
        attach(&mut got, 3, &mut pictures);
        assert_eq!(got.picture, None);
        // A drawn one
        let drawn = antenna_proto::picture::PictureBody {
            agent: None,
            drawn: Some("set1/fox".into()),
            photo: None,
        };
        crate::pictures::apply_peer(c, &link, &drawn, 1, 1).unwrap();
        attach(&mut got, 3, &mut pictures);
        assert_eq!(got.picture, Some(NoticePicture::Drawn("set1/fox".into())));
        assert!(pictures.is_empty());
        // A checked photo: its id on each notice, its bytes once in the report
        let photo = antenna_proto::picture::PictureBody {
            agent: None,
            drawn: None,
            photo: Some(antenna_proto::picture::PicturePhoto {
                mime: "image/jpeg".into(),
                data: vec![1, 2, 3],
            }),
        };
        crate::pictures::apply_peer(c, &link, &photo, 2, 2).unwrap();
        c.execute(
            "UPDATE peer_pictures SET state = 'ok', shown = ?1",
            rusqlite::params![vec![9u8; 40]],
        )
        .unwrap();
        let id = crate::pictures::photo_id(&[9; 40]);
        for g in [Glance::Text("hi".into()), Glance::Photo] {
            let mut got = n(Preview::Content, 3, g);
            attach(&mut got, 3, &mut pictures);
            assert_eq!(got.picture, Some(NoticePicture::Photo(id.clone())));
        }
        assert_eq!(pictures.len(), 1);
        assert_eq!(pictures[&id], vec![9; 40]);
        // The name hidden (the owner's choice, or below level 2): no picture either
        for (preview, trust) in [(Preview::Nothing, 3), (Preview::Content, 1)] {
            let mut got = n(preview, trust, Glance::Text("hi".into()));
            attach(&mut got, trust, &mut pictures);
            assert_eq!((got.title, got.picture), (None, None));
        }
        // "Name only" still names the contact: the picture comes with the name
        let mut got = n(Preview::Name, 3, Glance::Text("hi".into()));
        attach(&mut got, 3, &mut pictures);
        assert_eq!(got.picture, Some(NoticePicture::Photo(id)));
    }

    /// A message from family or close, alone or in a group, is an ordinary notification: sound and banner, no "Time
    /// Sensitive" label (D-174, amended 2026-12-09); only a ringing call, a wake and an SOS break Focus. Negative
    /// control (seen failing once): with the family arm of `notice_for` back on `TimeSensitive`, the family message
    /// was time-sensitive.
    #[test]
    fn a_family_message_is_active_and_only_calls_and_wakes_break_focus() {
        let dir = tempfile::tempdir().unwrap();
        let mut db = Db::open(
            &dir.path().join("x.db"),
            &zeroize::Zeroizing::new([7u8; 32]),
        )
        .unwrap();
        let family = contact(&mut db, 30, "Anna", None, Closeness::Family);
        let close = contact(&mut db, 31, "Boris", None, Closeness::Close);
        for row in [&family, &close] {
            let what = format!("{:?}", row.closeness);
            for g in [
                Glance::Text("dinner at eight?".into()),
                Glance::Photo,
                Glance::Voice(Some(3000)),
                Glance::File("plan.pdf".into()),
                Glance::Wake(WakeKind::Ok),
            ] {
                let n = notice_for(Preview::Content, row, g.clone(), None).unwrap();
                let want = if matches!(g, Glance::Wake(_)) {
                    NoticeLevel::TimeSensitive
                } else {
                    NoticeLevel::Active
                };
                assert_eq!(n.level, want, "{what}: {g:?}");
            }
            let seen = crate::groups::peek::Seen {
                group: antenna_proto::group::GroupId([5; 32]),
                name: "Family".into(),
                author: Some(row.link_id),
                what: Some(Glance::Text("hi all".into())),
                quiet: false,
            };
            for preview in [Preview::Content, Preview::Nothing] {
                let n = group_notice(preview, &seen, Some(row)).unwrap();
                assert_eq!(n.level, NoticeLevel::Active, "{what}: a group, {preview:?}");
            }
        }
        // What still breaks Focus: a family wake that rang, a family call that rings, a close call that rings
        let n = notice_for(
            Preview::Content,
            &family,
            Glance::Wake(WakeKind::Sos),
            Some("aa".repeat(32)),
        )
        .unwrap();
        assert_eq!(n.level, NoticeLevel::Ring);
        let rings = |row: &crate::store::LinkRow| {
            notice_for(Preview::Content, row, Glance::Call(call(true, 1)), None)
                .unwrap()
                .level
        };
        assert_eq!(rings(&family), NoticeLevel::Ring);
        assert_eq!(rings(&close), NoticeLevel::TimeSensitive);
    }

    /// A contact as the app keeps someone added through an invite (trust level 2, D-25) at `closeness`, named
    /// `label` by the owner (a placeholder label: not named), with their own name `own`.
    fn contact(
        db: &mut Db,
        id: u8,
        label: &str,
        own: Option<&str>,
        closeness: Closeness,
    ) -> crate::store::LinkRow {
        let link = LinkId([id; 32]);
        db.insert_link(
            &crate::store::NewLink {
                link_id: link,
                role: crate::store::PairRole::Inviter,
                label: Some(label.into()),
                trust: 2,
                pair_version: 1,
                via: crate::contacts::Via::Code,
                verified: true,
                state: crate::contacts::ContactState::Active,
                accept_trust: None,
                transcript_hash: [1; 32],
                pairing_kx: "X25519MLKEM768".into(),
                local_secret: crypto::random_secret(),
                peer_endpoint: [2; 32],
                peer_addrs: Default::default(),
                root_ed25519_seed: crypto::random_secret(),
                root_ed25519_pk: [3; 32],
                root_mldsa_seed: crypto::random_secret(),
                root_mldsa_vk: vec![4; 1952],
                peer_root_ed25519: [id; 32],
                peer_root_mldsa: vec![6; 1952],
                sig_local_addr: "a".into(),
                sig_remote_addr: "b".into(),
                sig_identity_keypair: zeroize::Zeroizing::new(vec![7; 64]),
                sig_registration_id: 9,
                sig_remote_identity: vec![8; 33],
                sig_session_record: zeroize::Zeroizing::new(vec![9; 100]),
            },
            1,
        )
        .unwrap();
        let mut row = db.link(&link).unwrap();
        row.closeness = closeness;
        row.peer_shown = own.map(str::to_string);
        row
    }

    /// The class test of "a notification says who and what": every kind of notice, in every kind of chat, from
    /// a contact at the trust level an invite gives (2) and at the closeness the owner keeps family at (and at the
    /// default), names who wrote (a person, Support, a contact the owner never named, an agent's person, a group's
    /// author or the group), says what came (the text or the kind's words, never nothing) and has the chat's thread.
    /// A message request says what it is and never who (D-184). Negative control (seen failing once): with the
    /// group branch of the extension giving no notice (before the fix), the group rows had none.
    #[test]
    fn every_notice_kind_in_every_chat_says_who_and_what() {
        let dir = tempfile::tempdir().unwrap();
        let mut db = Db::open(
            &dir.path().join("x.db"),
            &zeroize::Zeroizing::new([7u8; 32]),
        )
        .unwrap();
        let kinds = || {
            vec![
                (Glance::Text("dinner at eight?".into()), None),
                (Glance::Photo, None),
                (Glance::Video, None),
                (Glance::VideoNote(Some(12000)), None),
                (Glance::Voice(None), None),
                (Glance::File("plan.pdf".into()), None),
                (Glance::Request, None),
                (Glance::Wake(WakeKind::Ok), None),
                (Glance::Wake(WakeKind::Wake), Some("aa".repeat(32))),
                (Glance::Wake(WakeKind::Sos), Some("bb".repeat(32))),
                (Glance::Call(call(true, 1)), None),
                (Glance::Call(call(false, 2)), None),
            ]
        };
        for closeness in [Closeness::Family, Closeness::Normal] {
            let (id, anna, support) = if closeness == Closeness::Family {
                (10, "Anna", "Antenna Support")
            } else {
                (20, "Boris", "Support desk")
            };
            let people = [
                (
                    "a person the owner named",
                    contact(&mut db, id, anna, None, closeness),
                    anna,
                ),
                (
                    "Support",
                    contact(&mut db, id + 1, support, None, closeness),
                    support,
                ),
                (
                    "a contact nobody named",
                    contact(
                        &mut db,
                        id + 2,
                        &format!("contact-{}", &LinkId([id + 2; 32]).to_hex()[..8]),
                        Some("Maria"),
                        closeness,
                    ),
                    "Maria",
                ),
            ];
            for (chat, row, name) in &people {
                for (g, rang) in kinds() {
                    let what = format!("{chat} ({closeness:?}): {g:?}");
                    // A normal contact's call at level 2 is not named (SPEC §13, D-178): it says only "Incoming call"
                    if matches!(g, Glance::Call(_)) && closeness == Closeness::Normal {
                        continue;
                    }
                    let n = notice_for(Preview::Content, row, g.clone(), rang).expect(&what);
                    assert_eq!(n.title.as_deref(), Some(*name), "{what}");
                    assert!(n.glance.is_some(), "{what}");
                    assert_eq!(n.thread.as_ref().map(String::len), Some(16), "{what}");
                }
            }
            // A group: the author's name with the group's, or the group's alone for a member who is not a contact
            let (_, row, _) = &people[0];
            let anna = row;
            let seen = |what: Glance, author: Option<LinkId>| crate::groups::peek::Seen {
                group: antenna_proto::group::GroupId([5; 32]),
                name: "Family".into(),
                author,
                what: Some(what),
                quiet: false,
            };
            for (g, _) in kinds().into_iter().take(5) {
                let what = format!("a group ({closeness:?}): {g:?}");
                let n = group_notice(
                    Preview::Content,
                    &seen(g.clone(), Some(anna.link_id)),
                    Some(anna),
                )
                .expect(&what);
                assert_eq!(
                    (n.title.as_deref(), n.group.as_deref()),
                    (Some(people[0].2), Some("Family")),
                    "{what}"
                );
                assert_eq!(n.glance, Some(g.clone()), "{what}");
                assert_eq!(n.thread.as_ref().map(String::len), Some(16), "{what}");
                let n = group_notice(Preview::Content, &seen(g, None), None).expect(&what);
                assert_eq!(
                    (n.title, n.group.as_deref()),
                    (None, Some("Family")),
                    "{what}"
                );
                assert!(n.glance.is_some() && n.thread.is_some(), "{what}");
            }
            // A read mark, a rename or a muted group's message: nothing; the owner's "show nothing" in a group too
            let quiet = crate::groups::peek::Seen {
                quiet: true,
                ..seen(Glance::Photo, Some(anna.link_id))
            };
            assert_eq!(group_notice(Preview::Content, &quiet, Some(anna)), None);
            let hidden = group_notice(
                Preview::Nothing,
                &seen(Glance::Photo, Some(anna.link_id)),
                Some(anna),
            )
            .unwrap();
            assert_eq!(
                (hidden.title, hidden.group, hidden.glance),
                (None, None, None)
            );
        }
        // A message request: what it is, never who (D-184); nothing with "show nothing"
        let r = request_notice(Preview::Content);
        assert_eq!((r.title, r.glance), (None, Some(Glance::MessageRequest)));
        assert_eq!(request_notice(Preview::Nothing).glance, None);
        // The kinds of a file, the one rule the chat list's row follows too
        assert_eq!(
            Glance::of_file("audio/mp4", "voice-1.m4a", Some(7400)),
            Glance::Voice(Some(7400))
        );
        assert_eq!(
            Glance::of_file("image/jpeg", "IMG_1.jpg", None),
            Glance::Photo
        );
        assert_eq!(
            Glance::of_file("image/heic", "IMG_2.HEIC", None),
            Glance::Photo
        );
        assert_eq!(
            Glance::of_file("video/quicktime", "IMG_3.MOV", None),
            Glance::Video
        );
        assert_eq!(
            Glance::of_file("application/pdf", "plan.pdf", None),
            Glance::File("plan.pdf".into())
        );
        // A video message (D-213): a video named circle-….mp4; the name alone, or another video, is not one
        assert_eq!(
            Glance::of_file("video/mp4", "circle-20261203-101500.mp4", Some(12000)),
            Glance::VideoNote(Some(12000))
        );
        assert_eq!(
            Glance::of_file("video/mp4", "CIRCLE-x.MP4", None),
            Glance::VideoNote(None)
        );
        assert_eq!(
            Glance::of_file("video/mp4", "IMG_4.mp4", None),
            Glance::Video
        );
        assert_eq!(
            Glance::of_file("application/pdf", "circle-x.mp4", None),
            Glance::File("circle-x.mp4".into())
        );
        assert_eq!(
            Glance::of_file("video/mp4", "circle-.mp4", None),
            Glance::Video
        );
    }

    /// Negative control (seen failing once): with one try at the lock, as before, the run gave up while the app was
    /// still parking.
    #[test]
    fn the_extension_waits_for_the_app_to_give_the_folder_up() {
        let dir = tempfile::tempdir().unwrap();
        let app = data_lock::lock(dir.path()).unwrap();
        assert!(matches!(
            lock_within(dir.path(), Duration::ZERO),
            Err(Refusal::Locked(_))
        ));
        let parks = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(300));
            drop(app);
        });
        let started = Instant::now();
        assert!(lock_within(dir.path(), Duration::from_secs(5)).is_ok());
        assert!(started.elapsed() >= Duration::from_millis(250));
        parks.join().unwrap();
    }

    #[test]
    fn long_texts_are_shortened_at_a_character() {
        assert_eq!(shorten("  hi  "), "hi");
        let long = "日".repeat(200);
        let s = shorten(&long);
        assert_eq!(s.chars().count(), TEXT_MAX + 1);
        assert!(s.ends_with('…'));
    }
}
