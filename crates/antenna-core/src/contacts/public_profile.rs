// SPDX-License-Identifier: AGPL-3.0-only
//! The public profile of an `@name` (`docs/DIRECTORY.md` §2, D-207; experimental with D-171): what "Find by username"
//! shows of someone before they are a contact, as Telegram shows a public profile photo.
//!
//! - **Publishing.** While the owner's `@name` is in the directory and the owner shows their profile (the default;
//!   `username_profile`), the node publishes the owner's own name (D-185), a picture (the drawn id, or the owner's
//!   photo made again at 256 px from its own rebuilt JPEG) and the kind (`agent` on a service node, D-180), signed by
//!   the name's key. It goes again when the name is published (a new record, a new key), when the name or the picture
//!   changes, and at every start until the directory took the current one. Off takes it down.
//! - **Looking up.** `username_lookup` fetches the profile of someone not here yet and checks it under the key of the
//!   record it already checked. The display name and kind are the person's own word, display only. The photo is never
//!   passed on as served: a node with the check worker checks it there like a contact's photo; a phone, where the
//!   worker cannot run and D-158 keeps strangers' bytes from its general in-process check, decodes only a JPEG of at
//!   most 24 KiB declaring at most 256 × 256 pixels, under an allocation cap, and makes it again from the pixels
//!   (`antenna_files::picture::remake_small_jpeg`). Anything else means no picture.

use std::sync::{Arc, PoisonError};

use antenna_proto::{
    control::{UsernameInfo, UsernameLookupInfo},
    dir_profile::{DirProfile, KIND_AGENT, KIND_PERSON, VERSION},
    directory::DirRecord,
};
use data_encoding::{BASE64, HEXLOWER};
use ed25519_dalek::SigningKey;
use rusqlite::OptionalExtension;

use super::directory::{Directory, check_profile};
use crate::{error::Result, node::Session, now_ms};

/// `meta`: `"0"` when the owner does not show the profile; absent means shown (the default).
const META_SHARED: &str = "dir_profile_shared";
/// `meta`: the profile's `seq`, increasing forever (deletions included).
const META_SEQ: &str = "dir_profile_seq";
/// `meta`: what the directory has now: the digest of the published profile, or the mark of a deletion.
const META_SENT: &str = "dir_profile_sent";

/// One change at a time: two changes at once would race for the `seq`, and the older content could win.
static SYNC: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

/// What the owner's profile is made of now, before the photo is made small.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Parts {
    /// The owner's own name (D-185).
    pub display: Option<String>,
    /// `person` or `agent`.
    pub kind: &'static str,
    /// The owner's drawn picture.
    pub drawn: Option<String>,
    /// The owner's photo as kept (a JPEG this node made, at most 512 px).
    pub photo: Option<Vec<u8>>,
}

/// What the directory should have for the name `name` of key `endpoint`: the digest of the profile when it is shown,
/// a deletion mark otherwise. A change of the name or of its key is a change too.
pub(crate) fn target(name: &str, endpoint: &[u8; 32], parts: Option<&Parts>) -> String {
    let Some(p) = parts else {
        return format!("off:{name}:{}", HEXLOWER.encode(endpoint));
    };
    let mut h = blake3::Hasher::new();
    for field in [
        name.as_bytes(),
        &endpoint[..],
        p.display.as_deref().unwrap_or("").as_bytes(),
        p.kind.as_bytes(),
        p.drawn.as_deref().unwrap_or("").as_bytes(),
        p.photo.as_deref().unwrap_or(&[]),
    ] {
        h.update(&(field.len() as u64).to_be_bytes());
        h.update(field);
    }
    format!("on:{}", h.finalize().to_hex())
}

/// Whether the directory needs a change: `target` differs from what it has, or the caller knows it may have lost it
/// (`force`: the name's record was just published, and a new key or name starts with no profile).
pub(crate) fn due(target: &str, sent: Option<&str>, force: bool) -> bool {
    force || sent != Some(target)
}

impl Session {
    /// Whether the owner shows their name and picture with the `@name` (D-207; on unless turned off).
    pub(crate) fn profile_shared(&self) -> bool {
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        db.meta_get(META_SHARED).ok().flatten().as_deref() != Some("0")
    }

    fn profile_parts(&self) -> Result<Parts> {
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        let display = db
            .meta_get(crate::profile::META_NAME)?
            .filter(|n| !n.is_empty());
        let (drawn, photo): (Option<String>, Option<Vec<u8>>) = db
            .conn()
            .query_row(
                "SELECT drawn, photo FROM own_pictures WHERE subject = ''",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?
            .unwrap_or((None, None));
        Ok(Parts {
            display,
            kind: if self.cfg.service_address.is_some() {
                KIND_AGENT
            } else {
                KIND_PERSON
            },
            drawn,
            photo,
        })
    }

    /// Brings the directory's profile of the owner's `@name` in line with the owner's choice, name and picture. Does
    /// nothing while the name is not confirmed in the directory: its publication calls this again with `force`.
    pub(crate) async fn dir_profile_sync(self: &Arc<Self>, force: bool) -> Result<()> {
        let _one = SYNC.lock().await;
        let Some(n) = self.own_name()? else {
            return Ok(());
        };
        if n.state != "shown" || n.published_seq != n.seq || n.published_seq == 0 {
            return Ok(());
        }
        let key = SigningKey::from_bytes(&n.ek);
        let endpoint = key.verifying_key().to_bytes();
        let parts = if self.profile_shared() {
            Some(self.profile_parts()?)
        } else {
            None
        };
        let want = target(&n.name, &endpoint, parts.as_ref());
        let (seq, sent) = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            let seq = db
                .meta_get(META_SEQ)?
                .and_then(|s| s.parse::<u64>().ok())
                .unwrap_or(0);
            (seq, db.meta_get(META_SENT)?)
        };
        if !due(&want, sent.as_deref(), force) {
            return Ok(());
        }
        // The `seq` is spent whatever the answer: it only grows
        let seq = seq.saturating_add(1);
        self.db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .meta_set(META_SEQ, &seq.to_string())?;
        let dir = self.directory()?;
        let taken = match parts {
            Some(p) => {
                let picture = match p.photo {
                    Some(photo) => own_picture(photo).await,
                    None => None,
                };
                let profile = DirProfile {
                    v: VERSION,
                    name: n.name.clone(),
                    display: p.display,
                    kind: p.kind.into(),
                    // A photo wins over a drawn picture; the owner has one or the other
                    drawn: if picture.is_some() { None } else { p.drawn },
                    picture,
                    seq,
                    created: now_ms() / 1000,
                };
                dir.profile_put(&key, &profile).await?
            }
            None => dir.profile_delete(&key, &n.name, seq).await?,
        };
        if taken {
            self.db
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .meta_set(META_SENT, &want)?;
            tracing::info!("@name: the directory profile is up to date");
        } else {
            tracing::info!("@name: the directory takes no profiles yet");
        }
        Ok(())
    }

    /// [`Self::dir_profile_sync`] in the background; a failure is tried again at the next change or start.
    pub(crate) fn dir_profile_spawn(self: &Arc<Self>, force: bool) {
        let me = self.clone();
        tokio::spawn(async move {
            if let Err(e) = me.dir_profile_sync(force).await {
                tracing::info!("@name: the directory profile is not up to date: {}", e.code);
            }
        });
    }

    /// `username_profile` (D-207): show the owner's name and picture with the `@name`, or not. The choice is kept
    /// at once; the directory is brought in line now, and if it cannot be reached, at the next start. The error then
    /// says so, so the window does not claim the old profile is gone.
    pub async fn username_profile(self: &Arc<Self>, shared: bool) -> Result<UsernameInfo> {
        {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            if shared {
                db.meta_delete(META_SHARED)?;
            } else {
                db.meta_set(META_SHARED, "0")?;
            }
        }
        self.dir_profile_sync(false).await?;
        self.username_get()
    }

    /// Adds what the directory profile of someone not here yet says to `info` (D-207). Nothing on any failure: no
    /// profile, an older directory, a profile that does not check out, a picture the check refuses.
    pub(super) async fn stranger_profile(
        &self,
        dir: &Directory,
        rec: &DirRecord,
        info: &mut UsernameLookupInfo,
    ) {
        let signed = match dir.profile(&rec.name).await {
            Ok(Some(s)) => s,
            Ok(None) => return,
            Err(e) => {
                tracing::debug!("username lookup: no profile: {}", e.code);
                return;
            }
        };
        let p = match check_profile(&signed, rec) {
            Ok(p) => p,
            Err(e) => {
                tracing::info!("username lookup: a profile refused: {}", e.code);
                return;
            }
        };
        info.display = p.display;
        info.kind = Some(p.kind);
        info.drawn = p.drawn;
        if let Some(jpeg) = p.picture {
            info.picture_base64 = self.stranger_picture(jpeg).await.map(|b| BASE64.encode(&b));
        }
    }

    /// A stranger's profile photo made again from its pixels, or `None` (could not verify = no picture). With the
    /// check worker: checked there as a contact's photo is (a JPEG only). On a phone (D-158): the small-JPEG path only.
    async fn stranger_picture(&self, jpeg: Vec<u8>) -> Option<Vec<u8>> {
        let files = self.files.clone()?;
        let r = if files.cfg.in_process_check {
            tokio::task::spawn_blocking(move || {
                antenna_files::picture::remake_small_jpeg(
                    &jpeg,
                    antenna_files::picture::PROFILE_TO_SHOWN,
                )
            })
            .await
            .ok()?
        } else {
            antenna_files::picture::rebuild(
                files.checker_for(2, false),
                &jpeg,
                "picture.jpg",
                &["image/jpeg"],
            )
            .await
        };
        match r {
            Ok(b) => Some(b),
            Err(e) => {
                tracing::info!("username lookup: a profile picture refused: {}", e.code);
                None
            }
        }
    }
}

/// The owner's photo made small for the profile; `None` if it cannot be (the profile then goes without it).
async fn own_picture(photo: Vec<u8>) -> Option<Vec<u8>> {
    let r = tokio::task::spawn_blocking(move || {
        antenna_files::picture::remake_small_jpeg(&photo, antenna_files::picture::OWN_TO_PROFILE)
    })
    .await;
    match r {
        Ok(Ok(b)) => Some(b),
        Ok(Err(e)) => {
            tracing::warn!("@name: the profile picture: {}: {}", e.code, e.detail);
            None
        }
        Err(e) => {
            tracing::warn!("@name: the profile picture: {e}");
            None
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn parts() -> Parts {
        Parts {
            display: Some("Alice Liddell".into()),
            kind: KIND_PERSON,
            drawn: None,
            photo: Some(vec![1, 2, 3]),
        }
    }

    #[test]
    fn what_the_directory_should_have_changes_with_every_part() {
        let e = [7; 32];
        let base = target("alice_01", &e, Some(&parts()));
        assert_eq!(base, target("alice_01", &e, Some(&parts())));
        let changed = [
            target("alice_02", &e, Some(&parts())),
            target("alice_01", &[8; 32], Some(&parts())),
            target(
                "alice_01",
                &e,
                Some(&Parts {
                    display: None,
                    ..parts()
                }),
            ),
            target(
                "alice_01",
                &e,
                Some(&Parts {
                    kind: KIND_AGENT,
                    ..parts()
                }),
            ),
            target(
                "alice_01",
                &e,
                Some(&Parts {
                    photo: Some(vec![1, 2, 4]),
                    ..parts()
                }),
            ),
            target(
                "alice_01",
                &e,
                Some(&Parts {
                    photo: None,
                    drawn: Some("set1/fox".into()),
                    ..parts()
                }),
            ),
            target("alice_01", &e, None),
        ];
        for c in &changed {
            assert_ne!(c, &base);
        }
        // Field boundaries are length-prefixed: moving bytes between two fields is a change
        let a = Parts {
            display: Some("ab".into()),
            drawn: Some("c".into()),
            photo: None,
            ..parts()
        };
        let b = Parts {
            display: Some("a".into()),
            drawn: Some("bc".into()),
            photo: None,
            ..parts()
        };
        assert_ne!(
            target("alice_01", &e, Some(&a)),
            target("alice_01", &e, Some(&b))
        );
        assert!(target("alice_01", &e, None).starts_with("off:alice_01:0707"));
    }

    #[test]
    fn a_change_goes_only_when_due() {
        assert!(due("on:1", None, false), "never sent");
        assert!(!due("on:1", Some("on:1"), false));
        assert!(due("on:2", Some("on:1"), false));
        assert!(due("off:x", Some("on:1"), false), "turned off");
        assert!(due("on:1", Some("on:1"), true), "a new record: sent again");
    }
}
