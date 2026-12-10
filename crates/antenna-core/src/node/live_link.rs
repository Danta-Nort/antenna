// SPDX-License-Identifier: AGPL-3.0-only
//! A link's live streams (`live/1`, PROTOCOL §36, CONTROL §53, D-232): the owner's (or the node program's) stream sent
//! as one quiet frame per step into the contact's mailbox, and the contact's streams read from this side's mailboxes
//! shown as `message_stream` events (CONTROL §15). The rules are [`crate::live`]'s; this file gives them the clock, the
//! mailbox, the final message and the events. Nothing of a stream is ever written to the store on either side.

use std::collections::HashMap;
use std::sync::{Arc, PoisonError, atomic::Ordering};
use std::time::Duration;

use antenna_proto::{
    MessageId,
    control::{LiveInfo, SentReply, StreamEventBody, StreamView, code},
    quiet::{AbortReason, LIVE_MAX_MS, LIVE_QUIET_MS, LIVE_STEP_MS, MAX_SKEW_MS, QuietBody},
};

use super::{LinkShared, Session};
use crate::{
    addressing::AddrReq,
    crypto,
    error::{Error, Result},
    events::NodeEvent,
    live::{self, Append, Got},
    now_ms,
    typing::{self, Outcome},
};

/// How often the receiver tells the window a quiet stream is still alive (its cursor stops after 30 s without word).
const HEARTBEAT_MS: u64 = 10_000;
/// Streams of one contact shown at once (the sender keeps one; a second is a newer one that replaces it).
const MAX_IN: usize = 2;
/// Ended streams remembered, so a frame still on its way after the final message or the abort shows nothing.
const MAX_ENDED: usize = 32;

/// How the contact is told about the owner's stream.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Mode {
    /// Live frames (`live/1`).
    Live,
    /// "typing…" only (`typing/1` without `live/1`).
    Typing,
    /// Nothing: the final message alone.
    Silent,
}

struct OutRun {
    out: live::Out,
    mode: Mode,
    outcome: Outcome,
}

struct InRun {
    inn: live::In,
    salt: [u8; 32],
    /// Events sent to the window for this stream (`seq` of CONTROL §15).
    seq: u64,
    started_ms: u64,
    last_frame_ms: u64,
    last_event_ms: u64,
    /// The cursor was stopped (`interrupted`, `timeout`): frames that come again restart it.
    quiet: bool,
}

/// Both directions of one link's live streams: in memory only.
#[derive(Default)]
pub(crate) struct LiveState {
    out: Option<OutRun>,
    inn: HashMap<[u8; 16], InRun>,
    ended: Vec<[u8; 16]>,
}

fn hex(b: &[u8]) -> String {
    data_encoding::HEXLOWER.encode(b)
}

fn parse_id(id: &str) -> Result<[u8; 16]> {
    data_encoding::HEXLOWER_PERMISSIVE
        .decode(id.as_bytes())
        .ok()
        .and_then(|v| <[u8; 16]>::try_from(v).ok())
        .ok_or_else(|| Error::bad_request("a live stream ID is 32 hex digits"))
}

impl Session {
    /// The link whose own stream is `id`.
    fn live_link(&self, id: &[u8; 16]) -> Result<Arc<LinkShared>> {
        self.running_links()
            .into_iter()
            .map(|rt| rt.shared.clone())
            .find(|sh| {
                sh.live_state()
                    .out
                    .as_ref()
                    .is_some_and(|o| o.out.id == *id)
            })
            .ok_or_else(|| Error::new(code::NOT_FOUND, "no such live stream"))
    }

    /// `live_open {contact}` (CONTROL §53).
    pub async fn live_open(&self, contact: &str) -> Result<LiveInfo> {
        let row = self.find_link(contact)?;
        let accepted = !self.link_held(&row.link_id);
        let rt = self.rt(&row.link_id)?;
        let sh = rt.shared.clone();
        let trust = sh.trust.load(Ordering::SeqCst);
        let closeness = sh.closeness();
        let writable = sh.typing_writable();
        let live_gate = typing::may_send(accepted, trust, closeness, sh.peer_supports_live());
        let (mode, outcome) = match live_gate {
            Ok(()) if writable => (Mode::Live, Outcome::Sent),
            Ok(()) => (Mode::Silent, Outcome::Mailbox),
            // A node without `live/1` gets "typing…" when it takes that (A3)
            Err(Outcome::Update) => {
                match typing::may_send(accepted, trust, closeness, sh.peer_supports_typing()) {
                    Ok(()) if writable => (Mode::Typing, Outcome::Sent),
                    Ok(()) => (Mode::Silent, Outcome::Mailbox),
                    Err(o) => (Mode::Silent, o),
                }
            }
            Err(o) => (Mode::Silent, o),
        };
        let id = crypto::random::<16>();
        let info = sh.live_begin(id, mode, outcome);
        Ok(info)
    }

    /// `live_append {id, text}` (CONTROL §53).
    pub async fn live_append(&self, id: &str, text: &str) -> Result<LiveInfo> {
        let id = parse_id(id)?;
        let sh = self.live_link(&id)?;
        Ok(sh.live_add(&id, text))
    }

    /// `live_abort {id}` (CONTROL §53).
    pub async fn live_abort(&self, id: &str) -> Result<LiveInfo> {
        let id = parse_id(id)?;
        let sh = self.live_link(&id)?;
        Ok(sh.live_stop(&id, AbortReason::Cancelled))
    }

    /// `live_end {id, text, wait_ms}` (CONTROL §53): the final message, an ordinary owner `send` (the policy and the
    /// scanner run on it once) with the stream's salt. One that needs approval aborts the stream (`blocked`).
    pub async fn live_end(&self, id: &str, text: &str, wait: Duration) -> Result<SentReply> {
        let id = parse_id(id)?;
        let sh = self.live_link(&id)?;
        let row = self.find_link(&sh.link_id.to_hex())?;
        let addr = self.owner_addr(&row, &AddrReq::default())?;
        let salt = live::final_salt(&sh.link_id, &id);
        match self
            .owner_send_row(&row, text, wait, None, Some(salt), &addr)
            .await
        {
            Ok((_, sent)) => {
                sh.live_finished(&id);
                Ok(sent)
            }
            Err(e) => {
                // Held for the owner (a secret) or refused: the contact's bubble is erased and says so
                sh.live_stop(&id, AbortReason::Blocked);
                Err(e)
            }
        }
    }

    /// `scan {text}` (CONTROL §53): the secret scanner of `send` and live streams, nothing sent or kept.
    pub fn scan(&self, text: &str) -> Vec<String> {
        crate::policy::scan_secrets(text)
            .into_iter()
            .map(str::to_string)
            .collect()
    }

    /// The contacts' live streams in progress, for `streams` (CONTROL §15).
    pub(crate) fn live_views(&self) -> Vec<StreamView> {
        let mut out = Vec::new();
        for rt in self.running_links() {
            let sh = &rt.shared;
            let st = sh.live_state();
            for (id, r) in &st.inn {
                out.push(StreamView {
                    contact: sh.label.clone(),
                    link_id: sh.link_id.to_hex(),
                    stream_id: hex(id),
                    direction: "in".into(),
                    text: r.inn.text.clone(),
                    activity: None,
                    live: true,
                    seq: r.seq,
                    started_ms: r.started_ms,
                    via_agent: None,
                });
            }
        }
        out
    }
}

impl LinkShared {
    fn live_state(&self) -> std::sync::MutexGuard<'_, LiveState> {
        self.live.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn live_info(
        &self,
        id: &[u8; 16],
        mode: Mode,
        outcome: &str,
        findings: Vec<String>,
    ) -> LiveInfo {
        LiveInfo {
            contact: self.label.clone(),
            link_id: self.link_id.to_hex(),
            id: hex(id),
            live: mode == Mode::Live,
            outcome: outcome.into(),
            findings,
        }
    }

    /// A new stream of this side: an older one is cancelled, and frames (or "typing…") start.
    fn live_begin(self: &Arc<Self>, id: [u8; 16], mode: Mode, outcome: Outcome) -> LiveInfo {
        let now = now_ms();
        let old = {
            let mut st = self.live_state();
            let old = st.out.take();
            st.out = Some(OutRun {
                out: live::Out::new(id, now),
                mode,
                outcome,
            });
            old
        };
        // One stream per link: the older one's bubble is erased at the contact. Its own ticker stops on the next step
        if let Some(mut o) = old
            && o.mode == Mode::Live
            && !o.out.done()
        {
            o.out.abort(AbortReason::Cancelled);
            if let Some((seq, piece)) = o.out.tick(now) {
                let me = self.clone();
                let oid = o.out.id;
                tokio::spawn(async move { me.live_put(oid, seq, piece).await });
            }
        }
        match mode {
            Mode::Live => {
                let me = self.clone();
                tokio::spawn(async move { me.live_ticker(id).await });
            }
            Mode::Typing => {
                let _ = self.typing_out(true, true, false);
                let me = self.clone();
                tokio::spawn(async move { me.live_typing(id).await });
            }
            Mode::Silent => {}
        }
        let word = match (mode, outcome) {
            (Mode::Live, _) => "live",
            (Mode::Typing, _) => "typing",
            (Mode::Silent, o) => o.as_str(),
        };
        self.live_info(&id, mode, word, vec![])
    }

    /// One frame per step while the stream runs: the constant rhythm of PROTOCOL §36.
    async fn live_ticker(self: Arc<Self>, id: [u8; 16]) {
        let mut every = tokio::time::interval(Duration::from_millis(LIVE_STEP_MS));
        every.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        let drop_some = self.cfg.pairing_tamper == crate::pairing::Tamper::LiveDrop;
        loop {
            every.tick().await;
            let frame = {
                let mut st = self.live_state();
                match st.out.as_mut() {
                    Some(o) if o.out.id == id => o.out.tick(now_ms()),
                    _ => None,
                }
            };
            let Some((seq, piece)) = frame else { return };
            // TESTS ONLY (debug builds): frames 3 to 8 are lost on the way, so the receiver must ask for them
            if drop_some && (3..=8).contains(&seq) {
                continue;
            }
            // Each frame on its own task: a slow server never stretches the step
            let me = self.clone();
            tokio::spawn(async move { me.live_put(id, seq, piece).await });
        }
    }

    /// "typing…" again every 5 s while a stream runs to a contact without `live/1`.
    async fn live_typing(self: Arc<Self>, id: [u8; 16]) {
        loop {
            tokio::time::sleep(Duration::from_millis(antenna_proto::quiet::TYPING_EVERY_MS)).await;
            let running = {
                let st = self.live_state();
                st.out
                    .as_ref()
                    .is_some_and(|o| o.out.id == id && !o.out.aborted())
            };
            if !running {
                return;
            }
            let _ = self.typing_out(true, true, false);
        }
    }

    async fn live_put(&self, id: [u8; 16], seq: u32, piece: antenna_proto::quiet::LivePiece) {
        let link = self.link_id;
        self.quiet_put(move |kbox, epoch| QuietBody::Live {
            id,
            seq,
            ct: live::seal_piece(kbox, &link, epoch, &id, seq, &piece),
        })
        .await;
    }

    fn live_add(self: &Arc<Self>, id: &[u8; 16], text: &str) -> LiveInfo {
        let (mode, step) = {
            let mut st = self.live_state();
            let Some(o) = st.out.as_mut().filter(|o| o.out.id == *id) else {
                return self.live_info(id, Mode::Silent, "closed", vec![]);
            };
            (o.mode, o.out.append(text, now_ms()))
        };
        match step {
            Append::Streaming => {
                let word = match mode {
                    Mode::Live => "live",
                    Mode::Typing => "typing",
                    Mode::Silent => self
                        .live_state()
                        .out
                        .as_ref()
                        .map_or("closed", |o| o.outcome.as_str()),
                };
                self.live_info(id, mode, word, vec![])
            }
            Append::Blocked(found) => {
                tracing::info!(
                    "link {}: live stream held by the secret scanner",
                    self.short()
                );
                if mode == Mode::Typing {
                    let _ = self.typing_out(false, true, false);
                }
                self.live_info(
                    id,
                    mode,
                    "blocked",
                    found.into_iter().map(str::to_string).collect(),
                )
            }
            Append::Full => self.live_info(id, mode, "full", vec![]),
            Append::Closed => self.live_info(id, mode, "closed", vec![]),
        }
    }

    fn live_stop(self: &Arc<Self>, id: &[u8; 16], reason: AbortReason) -> LiveInfo {
        let mode = {
            let mut st = self.live_state();
            let Some(o) = st.out.as_mut().filter(|o| o.out.id == *id) else {
                return self.live_info(id, Mode::Silent, "closed", vec![]);
            };
            o.out.abort(reason);
            o.mode
        };
        if mode == Mode::Typing {
            let _ = self.typing_out(false, true, false);
        }
        let word = match reason {
            AbortReason::Blocked => "blocked",
            AbortReason::Cancelled => "cancelled",
        };
        self.live_info(id, mode, word, vec![])
    }

    /// The final message went: no more frames (the contact's bubble is replaced by it).
    fn live_finished(&self, id: &[u8; 16]) {
        let mut st = self.live_state();
        if let Some(o) = st.out.as_mut().filter(|o| o.out.id == *id) {
            o.out.finish();
        }
    }

    /// The contact asks this side to resend its stream from byte `have`.
    pub(crate) fn live_resync(&self, id: [u8; 16], have: u64) {
        let mut st = self.live_state();
        if let Some(o) = st.out.as_mut().filter(|o| o.out.id == id) {
            tracing::info!("link {}: live resync from byte {have}", self.short());
            o.out.resync(have);
        }
    }

    /// A live frame of the contact from this side's mailbox `(kbox, epoch)`: the caller checked that this side shows
    /// the contact's typing ([`typing::may_show`]).
    pub(crate) fn live_frame(
        self: &Arc<Self>,
        kbox: &[u8; 32],
        epoch: u32,
        ts: u64,
        id: [u8; 16],
        seq: u32,
        ct: &[u8],
    ) {
        let now = now_ms();
        if ts.abs_diff(now) > MAX_SKEW_MS {
            return;
        }
        let Some(piece) = live::open_piece(kbox, &self.link_id, epoch, &id, seq, ct) else {
            tracing::debug!("link {}: a live frame that does not open", self.short());
            return;
        };
        let mut events = Vec::new();
        let mut resync = None;
        let mut fresh = false;
        {
            let mut st = self.live_state();
            if st.ended.contains(&id) {
                return;
            }
            if !st.inn.contains_key(&id) {
                // A newer stream of the contact: the oldest beyond the limit is dropped
                if st.inn.len() >= MAX_IN
                    && let Some(oldest) = st
                        .inn
                        .iter()
                        .min_by_key(|(_, r)| r.started_ms)
                        .map(|(k, _)| *k)
                {
                    st.inn.remove(&oldest);
                    remember(&mut st.ended, oldest);
                    events.push((oldest, body("interrupted", 0, 0).reason("cancelled")));
                }
                st.inn.insert(
                    id,
                    InRun {
                        inn: live::In::default(),
                        salt: live::final_salt(&self.link_id, &id),
                        seq: 0,
                        started_ms: now,
                        last_frame_ms: now,
                        last_event_ms: now,
                        quiet: false,
                    },
                );
                fresh = true;
                events.push((id, body("streaming", 0, 0).delta(String::new())));
            }
            let r = st.inn.get_mut(&id).expect("inserted above");
            r.last_frame_ms = now;
            let got = r.inn.frame(seq, piece, now);
            let len = r.inn.text.len() as u64;
            let alive = |r: &mut InRun, delta: String| {
                r.seq += 1;
                r.last_event_ms = now;
                r.quiet = false;
                body("streaming", r.seq, len).delta(delta)
            };
            match got {
                Got::Text(d) => events.push((id, alive(r, d))),
                Got::Gap { have } => resync = Some(have),
                Got::Abort(reason) => {
                    r.seq += 1;
                    let ev = match reason {
                        AbortReason::Blocked => body("interrupted", r.seq, 0)
                            .reason("blocked")
                            .text(String::new()),
                        AbortReason::Cancelled => {
                            body("interrupted", r.seq, len).reason("cancelled")
                        }
                    };
                    events.push((id, ev));
                    st.inn.remove(&id);
                    remember(&mut st.ended, id);
                }
                Got::Nothing => {
                    if r.quiet || now.saturating_sub(r.last_event_ms) >= HEARTBEAT_MS {
                        events.push((id, alive(r, String::new())));
                    }
                }
            }
        }
        for (sid, ev) in events {
            self.emit_live(&sid, ev);
        }
        if let Some(have) = resync {
            let me = self.clone();
            tokio::spawn(async move {
                me.quiet_put(move |_, _| QuietBody::LiveResync { id, have })
                    .await;
            });
        }
        if fresh {
            let me = self.clone();
            tokio::spawn(async move { me.live_watch(id).await });
        }
    }

    /// The cursor stops after 30 s without a frame; the stream is forgotten 10 minutes after it began.
    async fn live_watch(self: Arc<Self>, id: [u8; 16]) {
        loop {
            tokio::time::sleep(Duration::from_secs(5)).await;
            let now = now_ms();
            let ev = {
                let mut st = self.live_state();
                let Some(r) = st.inn.get_mut(&id) else { return };
                if now.saturating_sub(r.started_ms) > LIVE_MAX_MS {
                    r.seq += 1;
                    let ev =
                        body("interrupted", r.seq, r.inn.text.len() as u64).reason("cancelled");
                    st.inn.remove(&id);
                    remember(&mut st.ended, id);
                    Some(ev)
                } else if !r.quiet && now.saturating_sub(r.last_frame_ms) > LIVE_QUIET_MS {
                    r.seq += 1;
                    r.quiet = true;
                    Some(
                        body("interrupted", r.seq, r.inn.text.len() as u64)
                            .reason("timeout")
                            .text(r.inn.text.clone()),
                    )
                } else {
                    None
                }
            };
            if let Some(ev) = ev {
                self.emit_live(&id, ev);
            }
        }
    }

    /// The contact's new texts: a stream's final message (its salt) replaces the stream, which is forgotten.
    pub(crate) fn live_finals(&self, salts: &[(MessageId, [u8; 32], bool)]) {
        let mut hits = Vec::new();
        {
            let mut st = self.live_state();
            for (mid, salt, _) in salts {
                let found = st
                    .inn
                    .iter()
                    .find(|(_, r)| crypto::ct_eq(&r.salt, salt))
                    .map(|(k, _)| *k);
                if let Some(k) = found
                    && let Some(mut r) = st.inn.remove(&k)
                {
                    r.seq += 1;
                    let mut ev = body("final", r.seq, r.inn.text.len() as u64);
                    ev.message_id = Some(mid.to_hex());
                    ev.end = Some("done".into());
                    hits.push((k, ev));
                    remember(&mut st.ended, k);
                }
            }
        }
        for (k, ev) in hits {
            self.emit_live(&k, ev);
        }
    }

    fn emit_live(&self, id: &[u8; 16], mut ev: StreamEventBody) {
        ev.contact = self.label.clone();
        ev.link_id = self.link_id.to_hex();
        ev.stream_id = hex(id);
        let _ = self.events.send(NodeEvent::Stream {
            link: self.link_id,
            body: Box::new(ev),
        });
    }
}

fn remember(ended: &mut Vec<[u8; 16]>, id: [u8; 16]) {
    if ended.len() >= MAX_ENDED {
        ended.remove(0);
    }
    ended.push(id);
}

/// A `message_stream` event of an incoming live stream (the contact, link and ID are filled in by `emit_live`).
fn body(state: &str, seq: u64, text_len: u64) -> StreamEventBody {
    StreamEventBody {
        contact: String::new(),
        link_id: String::new(),
        stream_id: String::new(),
        direction: "in".into(),
        state: state.into(),
        seq,
        delta: None,
        text_len,
        activity: None,
        live: true,
        message_id: None,
        end: None,
        reason: None,
        text: None,
        via_agent: None,
    }
}

trait BodyExt {
    fn delta(self, d: String) -> Self;
    fn reason(self, r: &str) -> Self;
    fn text(self, t: String) -> Self;
}

impl BodyExt for StreamEventBody {
    fn delta(mut self, d: String) -> Self {
        self.delta = Some(d);
        self
    }
    fn reason(mut self, r: &str) -> Self {
        self.reason = Some(r.into());
        self
    }
    fn text(mut self, t: String) -> Self {
        self.text = Some(t);
        self
    }
}
