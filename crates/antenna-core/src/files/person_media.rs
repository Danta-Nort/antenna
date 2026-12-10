// SPDX-License-Identifier: AGPL-3.0-only
//! A person's photos, videos and voice messages arrive as in any messenger (D-165, as built 2026-12-01): a picture, a
//! camera photo, a video or a voice message offered by a contact's link-root (the person, never one of their agents),
//! from a contact the owner keeps Normal, Close or Family at trust level 2 or above, is downloaded, checked and saved
//! by the node itself, and the window shows or plays it inline. As built 2026-12-02 (maintainer
//! decision): the same holds for any file, on every node, the agents' service nodes and the owner's agent hosts
//! included: a file the check passes is saved without anyone's decision, with the check's labels in plain words where
//! it noted something ([`passes`]). Still waiting for the owner: a file the check flags or holds (a threat, a
//! suspicious file at levels 1–2, a program, an installer, an archive it could not open whole), a file it could not
//! check at all (could not verify = refuse), an agent's file, anything from a contact kept Limited or Blocked, and
//! level 1 (D-128, D-130, D-174).
//!
//! On a phone the embedded core has no worker process (D-158); for such a person it runs the in-process check, which
//! takes only pictures, camera photos, videos and voice messages and fails closed on anything else, as it already did
//! from level 3.

use std::sync::{Arc, PoisonError};

use antenna_files::{
    quarantine::{Item, State},
    report::{CheckReport, Verdict},
};
use antenna_proto::{LinkId, closeness::Closeness};

use super::Job;
use crate::{node::Session, store::LinkRow};

/// The types the check names for pictures (rebuilt by the core's decoder), camera photos and videos (parsed whole by
/// their boxes, D-159), and voice messages (MPEG-4 audio with audio tracks only, parsed whole the same way).
const MEDIA_MIMES: &[&str] = &[
    "image/png",
    "image/jpeg",
    "image/gif",
    "image/webp",
    "image/heic",
    "image/heif",
    "image/avif",
    "video/quicktime",
    "video/mp4",
    "audio/mp4",
];

/// Findings that say a container was not parsed whole (D-159): such a file is never shown by itself.
const UNVERIFIED: &[&str] = &["malformed_media", "media_unverified"];

/// The lowest trust level a person's photos arrive from by themselves: level 1 takes no files at all (SPEC §9).
pub(crate) const MIN_TRUST: u8 = 2;

/// The daily volume of a person's photos and videos at level 2, instead of the level's 100 MiB: one phone video is
/// larger. Level 3's volume (SPEC §9); the check and every other rule still apply to each file.
pub(crate) const DAILY_BYTES: u64 = antenna_files::policy::GIB;

/// The finding of a file an embedded core refused to check (D-158): from a person, a new check may pass it now.
const NOT_CHECKED_HERE: &str = "sandbox_unavailable";

/// A contact kept at `closeness` and `trust` is a person whose photos and videos come in by themselves.
pub(crate) fn from_person(trust: u8, closeness: Closeness) -> bool {
    trust >= MIN_TRUST && closeness >= Closeness::Normal
}

/// The check passed this file whole and clean as a picture, a camera photo or a video.
pub(crate) fn is_media(r: &CheckReport) -> bool {
    r.verdict == Verdict::Clean
        && MEDIA_MIMES.contains(&r.mime.as_str())
        && !r
            .findings
            .iter()
            .any(|f| UNVERIFIED.contains(&f.code.as_str()))
}

/// The check passed a person's file at `level`: it ran (not `failed`) and found no threat, the D-130 rules hold nothing even as at level 3
/// (a program, an installer, a signature, an archive not opened whole wait at every level), at levels 1–2 its own
/// verdict is clean, and a photo or video container parsed whole. Labels at levels 3–4 do not stop it: they show.
pub(crate) fn passes(
    r: &CheckReport,
    name: &str,
    level: u8,
    allow: &antenna_files::kinds::Allow,
) -> bool {
    use antenna_files::kinds::{LABELS_FROM, hold};
    // A threat the check found waits for the owner at every level, also one the D-130 rules would only label
    !matches!(r.verdict, Verdict::Failed | Verdict::Threat)
        && hold(r, name, level.max(LABELS_FROM), allow).is_none()
        && (level >= LABELS_FROM || r.verdict == Verdict::Clean)
        && !r
            .findings
            .iter()
            .any(|f| UNVERIFIED.contains(&f.code.as_str()))
}

/// A contact's file of a call recording is taken into the recording (PROTOCOL §26.8): it [`passes`] as a person's video
/// does, and its tracks have the plain shape our recorders write (`plain_tracks`: H.264 or HEVC, AAC or Opus,
/// `antenna_files::movie_tracks`), because the app composes the recording's video from it by itself with the OS's
/// decoders, on the Mac in the app's own process (D-226). Anything else is held for the owner the ordinary way.
pub(crate) fn recording_track_passes(
    r: &CheckReport,
    name: &str,
    level: u8,
    allow: &antenna_files::kinds::Allow,
) -> bool {
    passes(r, name, level, allow) && r.plain_tracks == Some(true)
}

/// The node saves this file by itself: from a person ([`from_person`]) through the person's own key (`agent` is the
/// agent that signed the offer, if any), below the owner's own computer (level 5 has its own rules, D-99), and the
/// check passed it ([`passes`]).
pub(crate) fn saves_by_itself(
    level: u8,
    closeness: Closeness,
    agent: Option<&str>,
    passed: bool,
) -> bool {
    agent.is_none()
        && level < crate::policy::OWN_COMPUTER
        && from_person(level, closeness)
        && passed
}

/// The in-process check could not take this file at all: failed with `sandbox_unavailable` and nothing else.
fn not_checkable_here(r: &CheckReport) -> bool {
    r.verdict == Verdict::Failed
        && !r.findings.is_empty()
        && r.findings.iter().all(|f| f.code == NOT_CHECKED_HERE)
}

/// What the node does with a person's file after its check.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Save {
    /// Nothing: it goes on as before (the owner decides, or level 5's own rules).
    No,
    /// The check passed it: saved as the owner's accept would.
    Checked,
    /// A phone could not check it at all: saved unopened, for the OS's own viewers, on the maintainer's standing word
    /// (`OwnerForce::persons_file_unopened`), also from the owner's own computer at level 5 (whose own rules would hold
    /// a failed check). A dot file or an auto-run name is never saved this way: it keeps its separate approval.
    Unopened,
}

/// The rule for a person's file ([`saves_by_itself`], [`passes`]; `unopened`: an embedded core on a phone).
pub(crate) fn decide(
    level: u8,
    closeness: Closeness,
    agent: Option<&str>,
    report: &CheckReport,
    name: &str,
    allow: &antenna_files::kinds::Allow,
    unopened: bool,
) -> Save {
    if unopened && not_checkable_here(report) {
        let person = agent.is_none() && from_person(level, closeness);
        return if person && !antenna_files::names::is_special(name) {
            Save::Unopened
        } else {
            Save::No
        };
    }
    if saves_by_itself(level, closeness, agent, passes(report, name, level, allow)) {
        Save::Checked
    } else {
        Save::No
    }
}

/// The check of this file was refused on an embedded core (before this rule, at level 2).
fn not_checked_here(item: &Item) -> bool {
    item.report.as_ref().is_some_and(|r| {
        r.verdict == Verdict::Failed && r.findings.iter().any(|f| f.code == NOT_CHECKED_HERE)
    })
}

impl Session {
    /// Whether the offer of `item` on `row` came from the person (not an agent) and the owner keeps them close enough:
    /// the in-process check may take its photos and videos (D-158 below level 3).
    pub(crate) fn persons_file(&self, row: &LinkRow, item: &Item) -> bool {
        from_person(row.trust.min(item.level_at_offer), row.closeness)
            && self.offer_agent(&row.link_id, item.message_id).is_none()
    }

    /// Saves a person's file the check passed (as the owner's accept would) and returns true; false when this rule
    /// does not apply, and the file goes on as before.
    pub(crate) async fn save_persons_media(
        self: &Arc<Self>,
        row: &LinkRow,
        item: &Item,
        report: &CheckReport,
    ) -> bool {
        let level = row.trust.min(item.level_at_offer);
        let agent = self.offer_agent(&row.link_id, item.message_id);
        let allow = self.file_allow(&row.link_id);
        let unopened = self.files().is_ok_and(|f| f.cfg.in_process_check);
        let held = self.files().is_ok_and(|f| f.cfg.hold_person_files);
        let save = if held {
            Save::No
        } else {
            decide(
                level,
                row.closeness,
                agent.as_deref(),
                report,
                &item.manifest.name,
                &allow,
                unopened,
            )
        };
        let standing = antenna_files::policy::OwnerForce::persons_file_unopened();
        let acceptor = match save {
            Save::No => return false,
            Save::Checked => antenna_files::policy::Acceptor::Owner,
            Save::Unopened => antenna_files::policy::Acceptor::OwnerForce(&standing),
        };
        let r = self
            .accept_file(item, row, &acceptor, false, None, "owner", PERSON_MEDIA)
            .await;
        if let Err(e) = r {
            // Stays in quarantine as any file, with its accept buttons: a name the folder cannot take, for one
            tracing::info!(
                "link {}: a person's file stays in quarantine: {}",
                &row.link_id.to_hex()[..8],
                e.code
            );
        }
        true
    }

    /// After an update: the files an embedded core refused to check before this rule (from a person at level 2) are
    /// checked again: one still waiting goes through the check and is saved when it is a photo or a video; one the
    /// owner already kept unchecked is checked from its saved bytes ([`Self::recheck_saved`]).
    pub(crate) fn recheck_persons_media(self: &Arc<Self>) {
        let Ok(f) = self.files() else { return };
        // Only an embedded core refused these checks; a computer's worker answers for itself
        if !f.cfg.in_process_check {
            return;
        }
        let rows = self
            .db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .links();
        let Ok(rows) = rows else { return };
        for row in rows {
            let Ok(items) = f.q.items(&row.link_id.0) else {
                continue;
            };
            for it in items {
                if !not_checked_here(&it) || !self.persons_file(&row, &it) {
                    continue;
                }
                match it.state {
                    State::Checked => {
                        let _ = f.jobs.send(Job::Resume {
                            link: LinkId(row.link_id.0),
                            id: it.id,
                        });
                    }
                    State::Accepted { .. } => {
                        let (me, row) = (self.clone(), row.clone());
                        tokio::spawn(async move { me.recheck_saved(&row, &it).await });
                    }
                    _ => {}
                }
            }
        }
    }

    /// A person's file the owner kept unchecked before this rule: when its saved bytes are still those of the offer
    /// (size and the manifest's BLAKE3) and fit the in-process check whole, they are checked now; a photo or a video
    /// gets its report, so the window shows it as one. Anything else keeps its record as it is.
    async fn recheck_saved(self: &Arc<Self>, row: &LinkRow, item: &Item) {
        let Ok(f) = self.files().cloned() else { return };
        let Some(path) = f.saved_path(item) else {
            return;
        };
        let size = item.manifest.size;
        if size > antenna_files::in_process::MAX_BYTES {
            return;
        }
        let want = item.manifest.blake3;
        let read = tokio::task::spawn_blocking(move || {
            let bytes = std::fs::read(&path).ok()?;
            (bytes.len() as u64 == size && *blake3::hash(&bytes).as_bytes() == want)
                .then_some(bytes)
        })
        .await;
        let Ok(Some(bytes)) = read else {
            tracing::info!(
                "link {}: a kept file is no longer the one offered: not checked again",
                &row.link_id.to_hex()[..8]
            );
            return;
        };
        let outcome = f
            .checker_for(row.trust, true)
            .check(&bytes[..], size, &item.manifest.name, true)
            .await;
        if !is_media(&outcome.report) {
            return;
        }
        if let Err(e) = f.q.recheck_accepted(&row.link_id.0, &item.id, &outcome) {
            tracing::warn!("files: a kept photo: {e}");
            return;
        }
        if let Ok(it) = f.q.get(&row.link_id.0, &item.id) {
            self.emit_file(&row.link_id, self.file_info(&it, &row.label));
        }
    }
}

/// The audit log's decision for a person's photo or video the node saved by itself.
pub(crate) const PERSON_MEDIA: &str = "a_persons_photo_or_video";

#[cfg(test)]
mod tests {
    use antenna_files::report::{Finding, Severity};

    use super::*;

    fn report(mime: &str, verdict: Verdict, codes: &[&str]) -> CheckReport {
        let mut r = CheckReport::failed("x", "");
        r.verdict = verdict;
        r.mime = mime.into();
        r.findings = codes
            .iter()
            .map(|c| Finding::new(*c, Severity::Info, ""))
            .collect();
        r
    }

    fn saved(level: u8, c: Closeness, agent: Option<&str>, r: &CheckReport, name: &str) -> bool {
        let allow = antenna_files::kinds::Allow::default();
        saves_by_itself(level, c, agent, passes(r, name, level, &allow))
    }

    /// A contact's recording track reaches the app's composer only when its tracks are plain (D-226): one the check
    /// passed as a video but whose codec no recorder of ours writes, or a report from before the tracks were read, is
    /// held for the owner.
    #[test]
    fn a_recording_track_with_tracks_no_recorder_writes_is_not_composed() {
        let allow = antenna_files::kinds::Allow::default();
        let video = |plain: Option<bool>| {
            let mut r = report("video/quicktime", Verdict::Clean, &[]);
            r.plain_tracks = plain;
            r
        };
        for level in [2u8, 3, 4] {
            assert!(
                recording_track_passes(&video(Some(true)), "video.mov", level, &allow),
                "{level}"
            );
            assert!(
                !recording_track_passes(&video(Some(false)), "video.mov", level, &allow),
                "{level}"
            );
            assert!(
                !recording_track_passes(&video(None), "video.mov", level, &allow),
                "{level}"
            );
        }
        // Plain tracks never lift what the check itself held
        let mut threat = video(Some(true));
        threat.verdict = Verdict::Threat;
        assert!(!recording_track_passes(&threat, "video.mov", 3, &allow));
    }

    /// On a phone (2026-12-02): a person's PDF the in-process check cannot take is saved unopened, without an accept,
    /// also from the owner's own computer (level 5); Limited, Blocked, an agent's file, level 1, a dot file or an
    /// auto-run name, and anything a check that ran flagged still wait; a computer never saves an unchecked file. The
    /// report is the one the phone's checker gives a PDF (`files::tests`). Negative control (seen failing once): with
    /// the `is_special` line of `decide` removed, `.profile` and `autorun.inf` were saved unopened.
    #[test]
    fn on_a_phone_a_persons_file_it_cannot_check_is_saved_unopened() {
        let allow = antenna_files::kinds::Allow::default();
        let unchecked = report(
            "application/octet-stream",
            Verdict::Failed,
            &["sandbox_unavailable"],
        );
        let phone = |level: u8, c: Closeness, agent: Option<&str>, r: &CheckReport, name: &str| {
            decide(level, c, agent, r, name, &allow, true)
        };
        for c in [Closeness::Normal, Closeness::Close, Closeness::Family] {
            for level in [2u8, 3, 4, 5] {
                assert_eq!(
                    phone(level, c, None, &unchecked, "contract.pdf"),
                    Save::Unopened,
                    "{c:?} {level}"
                );
            }
        }
        for c in [Closeness::Limited, Closeness::Blocked] {
            assert_eq!(
                phone(2, c, None, &unchecked, "contract.pdf"),
                Save::No,
                "{c:?}"
            );
        }
        assert_eq!(
            phone(
                3,
                Closeness::Normal,
                Some("claude"),
                &unchecked,
                "contract.pdf"
            ),
            Save::No
        );
        assert_eq!(
            phone(1, Closeness::Normal, None, &unchecked, "contract.pdf"),
            Save::No
        );
        // A dot file or an auto-run name keeps its separate approval
        for name in [".profile", "autorun.inf"] {
            assert_eq!(
                phone(3, Closeness::Family, None, &unchecked, name),
                Save::No,
                "{name}"
            );
        }
        // A check that ran and flagged, or failed otherwise, still waits
        for r in [
            report("image/jpeg", Verdict::Threat, &[]),
            report("image/heic", Verdict::Clean, &["malformed_media"]),
            report(
                "application/octet-stream",
                Verdict::Failed,
                &["worker_crashed"],
            ),
            report(
                "application/octet-stream",
                Verdict::Failed,
                &["sandbox_unavailable", "corrupt"],
            ),
        ] {
            assert_eq!(
                phone(2, Closeness::Normal, None, &r, "a.jpg"),
                Save::No,
                "{:?}",
                r.findings
            );
        }
        // A photo the phone checked and passed is saved as checked
        assert_eq!(
            phone(
                2,
                Closeness::Normal,
                None,
                &report("image/heic", Verdict::Clean, &[]),
                "a.heic"
            ),
            Save::Checked
        );
        // A computer: the worker answers, an unchecked file waits
        assert_eq!(
            decide(
                2,
                Closeness::Normal,
                None,
                &unchecked,
                "contract.pdf",
                &allow,
                false
            ),
            Save::No
        );
    }

    /// A person's file is saved by itself only when every condition holds; each one alone refuses.
    #[test]
    fn only_a_persons_file_the_check_passed_is_saved_by_itself() {
        let heic = report("image/heic", Verdict::Clean, &[]);
        let jpeg = report("image/jpeg", Verdict::Clean, &[]);
        let mov = report("video/quicktime", Verdict::Clean, &[]);
        // A voice message (MPEG-4 audio, audio tracks only) follows the same rule
        let m4a = report("audio/mp4", Verdict::Clean, &[]);
        // Any file the check passes (2026-12-02): a PDF, a text, a document
        let pdf = report("application/pdf", Verdict::Clean, &[]);
        let txt = report("text/plain", Verdict::Clean, &[]);
        for (r, name) in [
            (&heic, "a.heic"),
            (&jpeg, "a.jpg"),
            (&mov, "a.mov"),
            (&m4a, "a.m4a"),
            (&pdf, "contract.pdf"),
            (&txt, "notes.txt"),
        ] {
            for c in [Closeness::Normal, Closeness::Close, Closeness::Family] {
                for level in [2u8, 3, 4] {
                    assert!(saved(level, c, None, r, name), "{} {c:?} {level}", r.mime);
                }
            }
        }
        // Labels at levels 3–4 show, they do not stop it; at level 2 a suspicious verdict waits
        let labelled = report("application/pdf", Verdict::Suspicious, &[]);
        assert!(saved(3, Closeness::Normal, None, &labelled, "a.pdf"));
        assert!(!saved(2, Closeness::Normal, None, &labelled, "a.pdf"));
        // Limited and Blocked: never (a Limited contact's file waits for the owner's tap, D-174)
        for c in [Closeness::Limited, Closeness::Blocked] {
            assert!(!saved(2, c, None, &heic, "a.heic"), "{c:?}");
            assert!(!saved(2, c, None, &pdf, "a.pdf"), "{c:?}");
            assert!(!saved(4, c, None, &jpeg, "a.jpg"), "{c:?}");
        }
        // An agent's file keeps the check and the owner's decision
        assert!(!saved(
            3,
            Closeness::Family,
            Some("claude"),
            &heic,
            "a.heic"
        ));
        assert!(!saved(2, Closeness::Family, Some("claude"), &pdf, "a.pdf"));
        // Level 1 takes no files; level 5 has its own rules
        assert!(!saved(1, Closeness::Normal, None, &heic, "a.heic"));
        assert!(!saved(1, Closeness::Family, None, &pdf, "a.pdf"));
        assert!(!saved(5, Closeness::Normal, None, &heic, "a.heic"));
        // Not checked, flagged, held or not parsed whole: waits (could not verify = refuse)
        let mut program = report("application/x-executable", Verdict::Clean, &["executable"]);
        program.class = Some(antenna_files::report::ContentClass::Executable);
        for (r, name) in [
            (
                report("image/heic", Verdict::Failed, &["sandbox_unavailable"]),
                "a.heic",
            ),
            (
                report("application/pdf", Verdict::Failed, &["sandbox_unavailable"]),
                "a.pdf",
            ),
            (report("image/jpeg", Verdict::Threat, &[]), "a.jpg"),
            (
                report("video/mp4", Verdict::Clean, &["media_unverified"]),
                "a.mp4",
            ),
            (
                report("image/heic", Verdict::Clean, &["malformed_media"]),
                "a.heic",
            ),
            (
                report("audio/mp4", Verdict::Clean, &["malformed_media"]),
                "a.m4a",
            ),
            (program, "tool"),
        ] {
            for level in [2u8, 3, 4] {
                assert!(
                    !saved(level, Closeness::Normal, None, &r, name),
                    "{} {:?} {level}",
                    r.mime,
                    r.verdict
                );
            }
        }
    }
}
