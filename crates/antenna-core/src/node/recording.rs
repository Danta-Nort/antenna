// SPDX-License-Identifier: AGPL-3.0-only
//! Recordings of calls on the node (`docs/PROTOCOL.md` §26.8, `docs/CONTROL.md` §43, D-176; experimental). The rules
//! live in [`crate::calls::recording`]; this carries them out: `record` steps inside the call (in its order) and after
//! it (an outbox delivered at the next connection), the recording's folder (made at the start, deleted the moment the
//! outcome is "discard"), the events, and the exchange of the files over the ordinary file path once everyone sends.
//! Steps go only to a contact whose node announced `record/0`.

use std::{
    collections::BTreeMap,
    io::Read,
    path::{Path, PathBuf},
    sync::{Arc, PoisonError, atomic::Ordering},
};

use antenna_proto::{
    call::{
        CALL_VERSION, CallMessage, CallSignal, CallStep, RecordStep,
        record::{RecordChoice, RecordConsent, RecordKind, RecordTrack, TRACK_NAMES},
    },
    control::{RecordPhase, RecordingInfo, RecordingsReply, code},
};

use super::{LinkShared, Session};
use crate::{
    calls::{
        Hub,
        recording::{Act, Book, Refuse, TrackMatch},
    },
    error::{Error, Result},
    events::NodeEvent,
    now_ms,
    store::Db,
};

/// The key of the recordings in the node's `meta`.
const META_RECORDINGS: &str = "call_recordings";
/// `[LinkShared::peer_feat]`: the contact's node takes `record` steps (`record/0`, PROTOCOL §26.8).
pub(super) const FEAT_RECORD: u64 = 1 << 17;

/// The lowest trust level at which a contact may be asked, or may ask, to record a call: 2, the level of every new
/// contact (D-25). The consent is asked of the person for every recording, and the exchanged files are bounded by the
/// recording rather than by the level's daily volume, so a higher floor protected nothing and kept recording out of
/// reach between family phones, whose contacts stay at 2 (D-176, amended 2026-12-04). Level 1 (messages only) never.
pub(crate) const RECORD_MIN_LEVEL: u8 = 2;
/// A step after the call is tried again this often while the contact cannot be reached.
const RETRY_MS: u64 = 60_000;

fn hex(b: &[u8]) -> String {
    data_encoding::HEXLOWER.encode(b)
}

fn call_bytes(hex: &str) -> Option<[u8; 16]> {
    data_encoding::HEXLOWER_PERMISSIVE
        .decode(hex.as_bytes())
        .ok()
        .and_then(|b| <[u8; 16]>::try_from(b).ok())
}

/// The recordings, under the DB lock (lock order: DB → book), loaded and restored at first use, saved after `f`.
pub(super) fn rec_update<T>(
    db: &std::sync::Mutex<Db>,
    hub: &Hub,
    f: impl FnOnce(&mut Book) -> T,
) -> Result<T> {
    let db = db.lock().unwrap_or_else(PoisonError::into_inner);
    let mut slot = hub.book.lock().unwrap_or_else(PoisonError::into_inner);
    if slot.is_none() {
        let mut b: Book = match db.meta_get(META_RECORDINGS)? {
            None => Book::default(),
            Some(s) => serde_json::from_str(&s)
                .map_err(|e| Error::internal(format!("recordings in the database: {e}")))?,
        };
        // A recording cannot outlive the daemon that ran it: a restart stops it (and its call)
        b.restore(now_ms());
        *slot = Some(b);
    }
    let Some(book) = slot.as_mut() else {
        return Err(Error::internal("recordings"));
    };
    let before = book.clone();
    let out = f(book);
    if *book != before {
        let s = serde_json::to_string(&*book)
            .map_err(|e| Error::internal(format!("recordings: {e}")))?;
        db.meta_set(META_RECORDINGS, &s)?;
    }
    Ok(out)
}

/// The folder of a recording: `<rec_dir>/<call hex>`.
pub(super) fn rec_folder(hub: &Hub, call: &str) -> Option<PathBuf> {
    hub.rec_dir.as_ref().map(|d| d.join(call))
}

fn make_dir(hub: &Hub, call: &str) {
    let Some(d) = rec_folder(hub, call) else {
        return;
    };
    for p in [
        d.parent().map(Path::to_path_buf),
        Some(d.clone()),
        Some(d.join("mine")),
        Some(d.join("theirs")),
    ]
    .into_iter()
    .flatten()
    {
        if let Err(e) =
            std::fs::create_dir_all(&p).and_then(|()| crate::owner_only::owner_only_dir(&p))
        {
            tracing::warn!("recording: folder not made: {e}");
            return;
        }
    }
}

/// Deletes a recording's folder and everything in it: "discard" means gone (RECORDING §3).
pub(super) fn delete_dir(hub: &Hub, call: &str) {
    let Some(d) = rec_folder(hub, call) else {
        return;
    };
    match std::fs::remove_dir_all(&d) {
        Ok(()) => tracing::info!(
            "recording {}: deleted on this device",
            &call[..8.min(call.len())]
        ),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => tracing::warn!("recording: folder not deleted: {e}"),
    }
}

/// This side's files of a recording, for its "send": every allowed name present in `mine/`, regular files only (no
/// link followed), with their size and BLAKE3, read as they are now.
fn my_tracks(dir: &Path) -> Result<Vec<RecordTrack>> {
    let mut out = Vec::new();
    for name in TRACK_NAMES {
        let p = dir.join("mine").join(name);
        let meta = match std::fs::symlink_metadata(&p) {
            Ok(m) => m,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => continue,
            Err(e) => return Err(Error::internal(format!("recording: {e}"))),
        };
        if !meta.is_file() {
            return Err(Error::bad_request(format!("{name} is not a file")));
        }
        let (size, blake3) = hash_file(&p)?;
        out.push(RecordTrack {
            name: (*name).to_string(),
            size,
            blake3,
        });
    }
    Ok(out)
}

fn open_nofollow(p: &Path) -> Result<std::fs::File> {
    let mut o = std::fs::OpenOptions::new();
    o.read(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        o.custom_flags(rustix::fs::OFlags::NOFOLLOW.bits() as i32);
    }
    o.open(p)
        .map_err(|e| Error::new(code::NOT_FOUND, format!("recording file: {e}")))
}

fn hash_file(p: &Path) -> Result<(u64, [u8; 32])> {
    let mut f = open_nofollow(p)?;
    let mut h = blake3::Hasher::new();
    let mut buf = vec![0u8; 1 << 20];
    let mut size = 0u64;
    loop {
        let n = f
            .read(&mut buf)
            .map_err(|e| Error::internal(format!("recording file: {e}")))?;
        if n == 0 {
            break;
        }
        size = size.saturating_add(n as u64);
        h.update(buf.get(..n).unwrap_or_default());
    }
    Ok((size, *h.finalize().as_bytes()))
}

impl LinkShared {
    /// The contact's node takes `record` steps (`record/0`).
    pub(crate) fn peer_supports_record(&self) -> bool {
        self.peer_feat.load(Ordering::SeqCst) & FEAT_RECORD != 0
    }

    /// A recording may be asked for on this link: the contact's node takes it, and the contact is at
    /// [`RECORD_MIN_LEVEL`] or above here (PROTOCOL §26.8).
    pub(crate) fn may_record(&self) -> bool {
        self.peer_supports_record() && self.trust.load(Ordering::SeqCst) >= RECORD_MIN_LEVEL
    }

    fn clock_of(&self, call: &[u8; 16]) -> Option<i64> {
        self.calls
            .registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .get(call)
            .and_then(|c| c.clock_in_ms)
    }

    /// The recordings, with this call's clock sample brought up to date.
    pub(super) fn rec_with<T>(&self, call: &[u8; 16], f: impl FnOnce(&mut Book) -> T) -> Result<T> {
        let clock = self.clock_of(call);
        let id = hex(call);
        rec_update(&self.db, &self.calls, |b| {
            b.set_clock(&id, clock);
            f(b)
        })
    }

    /// The `recording` reply and event of one recording.
    pub(crate) fn rec_info(&self, call: &str) -> Option<RecordingInfo> {
        let dir = rec_folder(&self.calls, call).map(|d| d.to_string_lossy().into_owned());
        let b = self
            .calls
            .book
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        b.as_ref()
            .and_then(|b| b.get(call))
            .map(|r| r.info(&self.label, dir))
    }

    /// Carries out what a change of a recording asks for.
    pub(super) fn rec_run(self: &Arc<Self>, call: [u8; 16], acts: Vec<Act>) {
        let id = hex(&call);
        for a in acts {
            match a {
                Act::InCall(step) => {
                    let outs = self
                        .calls
                        .registry
                        .lock()
                        .unwrap_or_else(PoisonError::into_inner)
                        .record(&call, step, now_ms());
                    match outs {
                        Ok(outs) => self.call_outs(outs),
                        // The call is over: its end already stopped the recording on both sides
                        Err(e) => tracing::debug!("recording: step not sent: {e}"),
                    }
                }
                Act::Deliver => {
                    let me = self.clone();
                    let id = id.clone();
                    tokio::spawn(async move { me.rec_deliver(&id).await });
                }
                Act::MakeDir => make_dir(&self.calls, &id),
                Act::DeleteDir => delete_dir(&self.calls, &id),
                Act::Changed => {
                    if let Some(info) = self.rec_info(&id) {
                        let _ = self.events.send(NodeEvent::Recording(Box::new(info)));
                    }
                }
            }
        }
    }

    /// The contact's `record` steps that came in the call's order, and the calls that ended: for the recordings.
    pub(super) fn rec_follow(
        self: &Arc<Self>,
        records: Vec<([u8; 16], RecordStep)>,
        ended: Vec<[u8; 16]>,
    ) {
        let level_ok = self.trust.load(Ordering::SeqCst) >= RECORD_MIN_LEVEL;
        let link = self.link_id.to_hex();
        for (call, step) in records {
            match self.rec_with(&call, |b| b.receive(&call, &link, step, level_ok, now_ms())) {
                Ok(Ok(acts)) => self.rec_run(call, acts),
                Ok(Err(Refuse::Malformed)) => {
                    tracing::debug!("link {}: a record step was refused", self.short())
                }
                Err(e) => tracing::warn!("recording: {e}"),
            }
        }
        for call in ended {
            let id = hex(&call);
            match self.rec_with(&call, |b| b.call_ended(&id, now_ms())) {
                Ok(acts) => self.rec_run(call, acts),
                Err(e) => tracing::warn!("recording: {e}"),
            }
        }
    }

    /// A step after the call from the contact (`tracks`, `decide`): outside the call's order, the call may be long
    /// gone. Returns the link answer's refusal, if any.
    pub(super) fn rec_after_call(
        self: &Arc<Self>,
        call: [u8; 16],
        step: RecordStep,
    ) -> Option<&'static str> {
        let level_ok = self.trust.load(Ordering::SeqCst) >= RECORD_MIN_LEVEL;
        let link = self.link_id.to_hex();
        // The step may have overtaken the contact's stop: that stop holds whatever becomes of the step
        match self.rec_with(&call, |b| b.stop_overtaken(&call, &link, &step, now_ms())) {
            Ok(acts) if !acts.is_empty() => self.rec_run(call, acts),
            Ok(_) => {}
            Err(e) => tracing::warn!("recording: {e}"),
        }
        match self.rec_with(&call, |b| b.receive(&call, &link, step, level_ok, now_ms())) {
            Ok(Ok(acts)) => {
                self.rec_run(call, acts);
                None
            }
            Ok(Err(Refuse::Malformed)) => Some("malformed"),
            Err(e) => {
                tracing::warn!("recording: {e}");
                Some(code::INTERNAL)
            }
        }
    }

    /// Delivers the steps after the call that wait for `call`, in order, while the contact takes them; one delivery at
    /// a time per recording. What is left goes at a later try.
    pub(super) async fn rec_deliver(self: &Arc<Self>, call: &str) {
        {
            let mut d = self
                .calls
                .delivering
                .lock()
                .unwrap_or_else(PoisonError::into_inner);
            if !d.insert(call.to_string()) {
                return;
            }
        }
        let id = call_bytes(call);
        while let Some(id) = id {
            let next = rec_update(&self.db, &self.calls, |b| b.next_out(call))
                .ok()
                .flatten();
            let Some(step) = next else { break };
            let msg = CallMessage::Signal(CallSignal {
                v: CALL_VERSION,
                call: id,
                // Outside the call's order: the contact takes these whatever the number (PROTOCOL §26.8)
                seq: 1,
                ts: now_ms(),
                msg: CallStep::Record(step.clone()),
            });
            match self.call_send(&msg).await {
                Ok(()) => {
                    let _ = rec_update(&self.db, &self.calls, |b| b.delivered(call, &step));
                }
                // The contact refuses the step for good (malformed there): dropped, so it does not block the rest
                Err(e) if e.code == code::UNKNOWN_COMMAND && self.peer_supports_record() => {
                    tracing::warn!("link {}: a record step was refused: {e}", self.short());
                    let _ = rec_update(&self.db, &self.calls, |b| b.delivered(call, &step));
                }
                Err(e) => {
                    tracing::debug!("link {}: record step waits: {e}", self.short());
                    break;
                }
            }
        }
        self.calls
            .delivering
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .remove(call);
        if let Some(info) = self.rec_info(call) {
            let _ = self.events.send(NodeEvent::Recording(Box::new(info)));
        }
    }
}

impl Session {
    fn rec_link(&self, call: &str) -> Result<([u8; 16], Arc<super::LinkRt>)> {
        let id =
            call_bytes(call).ok_or_else(|| Error::bad_request("a call ID is 32 hex characters"))?;
        let link = rec_update(&self.db, &self.calls, |b| {
            b.get(&hex(&id)).map(|r| r.link.clone())
        })?;
        let rt = match link {
            Some(l) => self.rt(&self.find_link(&l)?.link_id)?,
            None => self.call_of(&hex(&id))?.1,
        };
        Ok((id, rt))
    }

    fn rec_reply(&self, rt: &super::LinkRt, call: &[u8; 16]) -> Result<RecordingInfo> {
        rt.shared
            .rec_info(&hex(call))
            .ok_or_else(|| Error::new(code::NOT_FOUND, "no such recording"))
    }

    /// `record_ask`.
    pub(crate) fn record_ask(&self, call: &str, kinds: Vec<RecordKind>) -> Result<RecordingInfo> {
        let id =
            call_bytes(call).ok_or_else(|| Error::bad_request("a call ID is 32 hex characters"))?;
        let (_, rt) = self.call_of(&hex(&id))?;
        let shared = &rt.shared;
        if !shared.peer_supports_record() {
            return Err(Error::new(
                code::UNKNOWN_COMMAND,
                "the contact's Antenna cannot record calls yet: it needs an update",
            ));
        }
        if shared.trust.load(Ordering::SeqCst) < RECORD_MIN_LEVEL {
            return Err(Error::new(
                code::FORBIDDEN,
                "calls are recorded with contacts at level 2 or above",
            ));
        }
        if self.calls.rec_dir.is_none() {
            return Err(Error::new(
                code::NOT_IMPLEMENTED,
                "no recordings on this node",
            ));
        }
        let answered = self
            .calls
            .registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .get(&id)
            .is_some_and(|c| c.phase == antenna_proto::control::CallPhase::Answered);
        if !answered {
            return Err(Error::bad_request("the call is not running"));
        }
        let link = shared.link_id.to_hex();
        let acts = shared.rec_with(&id, |b| b.ask(&id, &link, kinds, now_ms()))??;
        shared.rec_run(id, acts);
        self.rec_reply(&rt, &id)
    }

    /// `record_screen`: only to a contact whose node takes `record/0`, and only during a running call.
    pub(crate) fn record_screen(&self, call: &str, captured: bool) -> Result<()> {
        let (id, rt) = self.call_of(call)?;
        if !rt.shared.peer_supports_record() {
            return Ok(());
        }
        let outs = self
            .calls
            .registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .record(&id, RecordStep::Screen(captured), now_ms())?;
        rt.shared.call_outs(outs);
        Ok(())
    }

    /// `record_consent`.
    pub(crate) fn record_consent(&self, call: &str, c: RecordConsent) -> Result<RecordingInfo> {
        let (id, rt) = self.rec_link(call)?;
        let acts = rt
            .shared
            .rec_with(&id, |b| b.consent(&hex(&id), c, now_ms()))??;
        rt.shared.rec_run(id, acts);
        self.rec_reply(&rt, &id)
    }

    /// `record_stop`.
    pub(crate) fn record_stop(&self, call: &str) -> Result<RecordingInfo> {
        let (id, rt) = self.rec_link(call)?;
        let acts = rt.shared.rec_with(&id, |b| b.stop(&hex(&id), now_ms()))??;
        rt.shared.rec_run(id, acts);
        self.rec_reply(&rt, &id)
    }

    /// `record_decide`: "send" announces this side's files as they are now (the app finished writing them).
    pub(crate) async fn record_decide(
        &self,
        call: &str,
        choice: RecordChoice,
    ) -> Result<RecordingInfo> {
        let (id, rt) = self.rec_link(call)?;
        let tracks = match (choice, rec_folder(&self.calls, &hex(&id))) {
            (RecordChoice::Send, Some(dir)) => tokio::task::spawn_blocking(move || my_tracks(&dir))
                .await
                .map_err(|e| Error::internal(e.to_string()))??,
            _ => Vec::new(),
        };
        let acts = rt
            .shared
            .rec_with(&id, |b| b.decide(&hex(&id), choice, tracks, now_ms()))??;
        rt.shared.rec_run(id, acts);
        self.rec_reply(&rt, &id)
    }

    /// `record_delete`.
    pub(crate) fn record_delete(&self, call: &str) -> Result<RecordingsReply> {
        let (id, rt) = self.rec_link(call)?;
        let acts = rt
            .shared
            .rec_with(&id, |b| b.delete(&hex(&id), now_ms()))??;
        rt.shared.rec_run(id, acts);
        self.recordings()
    }

    /// `recordings`: newest first.
    pub(crate) fn recordings(&self) -> Result<RecordingsReply> {
        let recs: Vec<(String, String)> = rec_update(&self.db, &self.calls, |b| {
            b.recs
                .values()
                .map(|r| (r.call.clone(), r.link.clone()))
                .collect()
        })?;
        let mut out: Vec<RecordingInfo> = recs
            .into_iter()
            .filter_map(|(call, link)| {
                let rt = self
                    .find_link(&link)
                    .ok()
                    .and_then(|row| self.rt(&row.link_id).ok())?;
                rt.shared.rec_info(&call)
            })
            .collect();
        out.sort_by_key(|a| std::cmp::Reverse(a.asked_ms));
        Ok(RecordingsReply { recordings: out })
    }

    /// A revoked link: its recordings go, with their folders.
    pub(in crate::node) fn recordings_forget(&self, link: &antenna_proto::LinkId) {
        match rec_update(&self.db, &self.calls, |b| b.link_gone(&link.to_hex())) {
            Ok(gone) => {
                for c in gone {
                    delete_dir(&self.calls, &c);
                }
            }
            Err(e) => tracing::warn!("recordings: {e}"),
        }
    }

    /// A file offer of the contact on `link`, before anything is downloaded: a recording's announced file, a file of
    /// a discarded recording, or an ordinary file.
    pub(crate) fn rec_track_match(
        &self,
        link: &antenna_proto::LinkId,
        size: u64,
        blake3: &[u8; 32],
    ) -> Option<TrackMatch> {
        rec_update(&self.db, &self.calls, |b| {
            b.track_match(&link.to_hex(), size, blake3)
        })
        .ok()
        .flatten()
    }

    /// The bound on a recording's file: how long it ran here.
    pub(crate) fn rec_track_bound(&self, call: &str) -> u64 {
        rec_update(&self.db, &self.calls, |b| {
            b.get(call).map_or(0, |r| {
                let secs = match (r.started_ms, r.stopped_ms) {
                    (Some(a), Some(z)) => z.saturating_sub(a) / 1000,
                    _ => 0,
                };
                antenna_proto::call::record::max_track_size(secs.saturating_add(10))
            })
        })
        .unwrap_or(0)
    }

    /// The folder a received file of `call` goes into (`theirs/`).
    pub(crate) fn rec_theirs_dir(&self, call: &str) -> Option<PathBuf> {
        rec_folder(&self.calls, call).map(|d| d.join("theirs"))
    }

    /// A file of the contact arrived in the recording's folder.
    pub(crate) fn rec_track_received(
        &self,
        link: &antenna_proto::LinkId,
        call: &str,
        name: &str,
        file: &str,
    ) {
        if rec_update(&self.db, &self.calls, |b| {
            b.track_received(call, name, file)
        })
        .unwrap_or(false)
            && let Ok(rt) = self.rt(link)
            && let Some(info) = rt.shared.rec_info(call)
        {
            let _ = self.events.send(NodeEvent::Recording(Box::new(info)));
        }
    }

    /// The timers of recordings, steps after the call that wait for a connection, files to offer and offers to take
    /// back: one pass of the calls loop.
    pub(in crate::node) async fn recordings_tick(&self, now: u64, last_try: &mut u64) {
        if self.calls.rec_dir.is_none() {
            return;
        }
        let ticks = rec_update(&self.db, &self.calls, |b| b.tick(now)).unwrap_or_default();
        for (call, acts) in ticks {
            let link = rec_update(&self.db, &self.calls, |b| {
                b.get(&call).map(|r| r.link.clone())
            })
            .ok()
            .flatten();
            let rt = link
                .and_then(|l| self.find_link(&l).ok())
                .and_then(|row| self.rt(&row.link_id).ok());
            match (rt, call_bytes(&call)) {
                (Some(rt), Some(id)) => rt.shared.rec_run(id, acts),
                _ => {
                    if acts.contains(&Act::DeleteDir) {
                        delete_dir(&self.calls, &call);
                    }
                }
            }
        }
        // Steps after the call: at once over a live connection, otherwise at most once a minute
        let retry = now.saturating_sub(*last_try) >= RETRY_MS;
        if retry {
            *last_try = now;
        }
        let waiting = rec_update(&self.db, &self.calls, |b| b.with_outbox()).unwrap_or_default();
        for (call, link) in waiting {
            let Some(rt) = self
                .find_link(&link)
                .ok()
                .and_then(|row| self.rt(&row.link_id).ok())
            else {
                continue;
            };
            if retry || rt.shared.live_conn().is_some() {
                let shared = rt.shared.clone();
                tokio::spawn(async move { shared.rec_deliver(&call).await });
            }
        }
        // Everyone sends and this side's steps arrived: offer its files
        let offers = rec_update(&self.db, &self.calls, |b| b.to_offer()).unwrap_or_default();
        for (call, link, tracks) in offers {
            let key = format!("offer:{call}");
            {
                let mut d = self
                    .calls
                    .delivering
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner);
                if !d.insert(key.clone()) {
                    continue;
                }
            }
            if let Err(e) = self.rec_offer(&call, &link, &tracks).await {
                tracing::warn!(
                    "recording {}: files not offered yet: {e}",
                    &call[..8.min(call.len())]
                );
            }
            self.calls
                .delivering
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .remove(&key);
        }
        // A recording discarded after this side offered its files (the contact took back its "send"): withdraw them
        let withdraw = rec_update(&self.db, &self.calls, |b| {
            let mut out = Vec::new();
            for r in b.recs.values_mut() {
                if r.phase == RecordPhase::Discarded && !r.offers.is_empty() {
                    out.extend(std::mem::take(&mut r.offers).into_values());
                }
            }
            out
        })
        .unwrap_or_default();
        for f in withdraw {
            if let Err(e) = self.owner_file_withdraw(&f).await {
                tracing::debug!("recording: offer not withdrawn: {e}");
            }
        }
    }

    /// Offers this side's files of a recording to the contact, each checked against what was announced (a file that
    /// changed since is not sent: the contact would not take it as the recording).
    async fn rec_offer(&self, call: &str, link: &str, tracks: &[RecordTrack]) -> Result<()> {
        let row = self.find_link(link)?;
        let dir = rec_folder(&self.calls, call)
            .ok_or_else(|| Error::new(code::NOT_IMPLEMENTED, "no recordings on this node"))?
            .join("mine");
        let mut offers = BTreeMap::new();
        for t in tracks {
            let p = dir.join(&t.name);
            let (size, blake3) = {
                let p = p.clone();
                tokio::task::spawn_blocking(move || hash_file(&p))
                    .await
                    .map_err(|e| Error::internal(e.to_string()))??
            };
            if size != t.size || blake3 != t.blake3 {
                return Err(Error::bad_request(format!(
                    "{} changed after it was announced",
                    t.name
                )));
            }
            let file = open_nofollow(&p)?;
            let out = self.prepare_outgoing(&row, file, &t.name).await?;
            let info = self
                .send_outgoing(&row, out, &crate::addressing::Addr::default())
                .await?;
            offers.insert(t.name.clone(), info.id);
        }
        rec_update(&self.db, &self.calls, |b| b.offered(call, offers))?;
        if let Ok(rt) = self.rt(&row.link_id)
            && let Some(info) = rt.shared.rec_info(call)
        {
            let _ = self.events.send(NodeEvent::Recording(Box::new(info)));
        }
        Ok(())
    }
}
