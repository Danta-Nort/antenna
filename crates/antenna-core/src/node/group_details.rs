// SPDX-License-Identifier: AGPL-3.0-only
//! The group's name and photo for the owner (PROTOCOL §28.8, CONTROL §40, D-175; experimental): `group_rename` and
//! `group_photo` on the admin's node, and the check of a photo that came from the admin.
//!
//! The admin's photo is made like a profile photo (PROTOCOL §25): the owner's file is checked in the sandbox and only
//! the JPEG rebuilt from its pixels is sent. A member keeps the bytes as received and shows only the JPEG its own check
//! rebuilt, checked at the level of the admin who set it, as a group file from them (at most 3, D-172; a stranger
//! admin's at level 1, D-224); at level 1 nothing is checked or shown (SPEC §9).

use std::sync::{Arc, PoisonError};

use antenna_proto::control::{GroupView, code};
use antenna_proto::group::{GroupDetails, GroupId};
use antenna_proto::picture::{PHOTO_MIMES, PicturePhoto};

use super::Session;
use crate::error::{Error, Result};
use crate::groups;

impl Session {
    /// `group_rename` (the admin only).
    pub(crate) fn group_rename(self: &Arc<Self>, group: &str, name: &str) -> Result<GroupView> {
        let g = self.group_id(group)?;
        self.group_details(
            &g,
            GroupDetails {
                name: Some(name.trim().to_owned()),
                photo: None,
                photo_removed: false,
            },
        )
    }

    /// `group_photo` (the admin only): a new photo from the owner's file (`path`), or none (`remove`).
    pub(crate) async fn group_photo(
        self: &Arc<Self>,
        group: &str,
        path: Option<&str>,
        remove: bool,
    ) -> Result<GroupView> {
        let g = self.group_id(group)?;
        let details = match (path, remove) {
            (Some(p), false) => GroupDetails {
                name: None,
                photo: Some(PicturePhoto {
                    mime: "image/jpeg".into(),
                    data: self.own_photo(p).await?,
                }),
                photo_removed: false,
            },
            (None, true) => GroupDetails {
                name: None,
                photo: None,
                photo_removed: true,
            },
            _ => {
                return Err(Error::bad_request(
                    "give either the photo's path or remove, not both",
                ));
            }
        };
        self.group_details(&g, details)
    }

    fn group_details(self: &Arc<Self>, g: &GroupId, details: GroupDetails) -> Result<GroupView> {
        let (id, outs) = {
            let mut db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            groups::send_details(&mut db, g, details)?
        };
        self.group_out(outs);
        self.group_message_event(g, &id);
        self.group_view(g)
    }

    /// The id of the group's photo as `picture_photo` serves it, when this node shows one.
    pub(super) fn group_photo_id(&self, g: &GroupId) -> Option<String> {
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        let p = groups::details::photo(db.conn(), g).ok().flatten()?;
        (p.state == "ok")
            .then_some(p.shown)
            .flatten()
            .map(|b| crate::pictures::photo_id(&b))
    }

    /// Checks the group photos that wait for it, one at a time; a member's window learns of each result from a
    /// `details` event. Without a sandbox nothing is checked or shown; the photo stays for a later try.
    pub(super) async fn group_check_photos(self: Arc<Self>) {
        let Some(files) = self.files.clone() else {
            return;
        };
        let pending = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            groups::details::pending_photos(db.conn()).unwrap_or_default()
        };
        for g in pending {
            let (photo, trust) = {
                let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
                let photo = groups::details::photo(db.conn(), &g).ok().flatten();
                // Checked at the level of the admin who set it, as a group file from them (at most 3, D-172): a
                // stranger admin's is a stranger's (level 1, nothing checked), never the sequencer's (D-224)
                let stranger = groups::files::STRANGER_LEVEL.min(groups::files::MAX_LEVEL);
                let trust = photo
                    .as_ref()
                    .and_then(|p| {
                        groups::files::author_link(&db, &g, p.author.as_ref())
                            .ok()
                            .flatten()
                    })
                    .and_then(|l| db.link(&l).ok())
                    .map_or(stranger, |r| groups::files::file_level(r.trust));
                (photo, trust)
            };
            let Some(photo) = photo else { continue };
            let (state, shown) = if trust < 2 {
                ("withheld", None)
            } else {
                let allowed: Vec<&str> = PHOTO_MIMES
                    .iter()
                    .copied()
                    .filter(|m| *m == photo.mime)
                    .collect();
                match antenna_files::picture::rebuild(
                    files.checker_for(trust, false),
                    &photo.data,
                    crate::pictures::check_name(&photo.mime),
                    &allowed,
                )
                .await
                {
                    Ok(jpeg) => ("ok", Some(jpeg)),
                    Err(e) if e.code == code::SANDBOX_UNAVAILABLE => {
                        tracing::warn!("a group photo was not checked: {}", e.detail);
                        continue;
                    }
                    Err(e) => {
                        tracing::info!("a group photo was refused: {}: {}", e.code, e.detail);
                        ("refused", None)
                    }
                }
            };
            let applied = {
                let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
                groups::details::photo_checked(db.conn(), &g, &photo.data, state, shown.as_deref())
            };
            match applied {
                Ok(true) => self.group_event(&g, "details", None),
                Ok(false) => {}
                Err(e) => tracing::warn!("group photo: {}", e.code),
            }
        }
    }
}
