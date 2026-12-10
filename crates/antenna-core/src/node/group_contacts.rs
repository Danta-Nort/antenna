// SPDX-License-Identifier: AGPL-3.0-only
//! Group members who are contacts, over live links (PROTOCOL §28.12, D-224; experimental with `groups-contact/1`):
//! when the hellos go, and what a checked word changes on this node. The rules are in `crate::groups::contacts`.
//!
//! - A hello goes for a group over every link of an accepted, unblocked contact whose node lists the feature: when
//!   this node joins the group, and for every group when a contact's features are learned (a new link, an update).
//! - A contact's word that held: from the check on, this node also serves the group files it still serves to the
//!   others over that link (a file sent just before may reach the contact through the sequencer later); once both
//!   sides checked each other, the member's files that arrived as a stranger's are taken again, now over the
//!   contact's own link and at its level.

use std::sync::{Arc, PoisonError};

use antenna_proto::envelope::LinkId;
use antenna_proto::group::{FEATURE_GROUPS_CONTACT, GroupBody, GroupContact, GroupId, MemberId};

use super::Session;
use super::groups::GroupWork;
use crate::files::OutRecord;
use crate::groups::{self, Status, contacts::Checked, contacts::Outcome};

/// How many of a member's latest messages are looked at for files to take again once it is recognised.
const RECHECK_MESSAGES: u32 = 500;
/// A file older than this is not taken again: its author no longer serves it (§19: 14 days).
const RECHECK_AGE_MS: u64 = 14 * 24 * 60 * 60 * 1000;

impl Session {
    /// Hellos for `g` (or every group this node is a member of) over `link` (or every link).
    pub(super) fn group_contacts_hello(self: &Arc<Self>, g: Option<GroupId>, link: Option<LinkId>) {
        let (gs, links) = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            let gs: Vec<GroupId> = match g {
                Some(g) => vec![g],
                None => groups::list(&db)
                    .unwrap_or_default()
                    .into_iter()
                    .filter(|i| i.status == Status::Member)
                    .map(|i| i.id)
                    .collect(),
            };
            let links: Vec<LinkId> = match link {
                Some(l) => vec![l],
                None => db
                    .links()
                    .unwrap_or_default()
                    .into_iter()
                    .map(|r| r.link_id)
                    .collect(),
            };
            (gs, links)
        };
        if gs.is_empty() {
            return;
        }
        // An accepted, unblocked contact whose node takes the word (an older node would refuse the unknown body)
        let links: Vec<LinkId> = links
            .into_iter()
            .filter(|l| {
                self.rt(l).is_ok_and(|rt| {
                    !rt.shared.held()
                        && rt.shared.closeness() != antenna_proto::closeness::Closeness::Blocked
                        && rt.shared.peer_has_feature(FEATURE_GROUPS_CONTACT)
                })
            })
            .collect();
        let mut outs = Vec::new();
        {
            let mut db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            for g in &gs {
                for l in &links {
                    match groups::contacts::hello(&mut db, g, l) {
                        Ok(Some(o)) => outs.push(o),
                        Ok(None) => {}
                        Err(e) => {
                            tracing::warn!("group: no hello to {}: {}", &l.to_hex()[..8], e.code)
                        }
                    }
                }
            }
        }
        self.group_out(outs);
    }

    /// A contact's word arrived over `link`.
    pub(super) fn group_contact_word(self: &Arc<Self>, link: LinkId, c: GroupContact) {
        let r = {
            let mut db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            groups::contacts::on_word(&mut db, &link, &c)
        };
        match r {
            Ok(Some(checked)) => self.group_contact_checked(link, checked),
            Ok(None) => {}
            Err(e) => tracing::warn!("group: a contact's word was not applied: {}", e.code),
        }
    }

    /// The words of `g` that waited for their member, after a membership change.
    pub(super) fn group_contacts_retry(self: &Arc<Self>, g: GroupId) {
        let r = {
            let mut db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            groups::contacts::retry(&mut db, &g)
        };
        match r {
            Ok(done) => {
                for (link, checked) in done {
                    self.group_contact_checked(link, checked);
                }
            }
            Err(e) => tracing::warn!("group: waiting words not checked: {}", e.code),
        }
    }

    fn group_contact_checked(self: &Arc<Self>, link: LinkId, checked: Checked) {
        let Checked {
            group: g,
            outcome,
            out,
        } = checked;
        self.group_out(out);
        match outcome {
            Outcome::Verified {
                member,
                newly_verified,
                newly_mutual,
            } => {
                if newly_verified {
                    tokio::spawn(self.clone().group_serve_contact(g, link));
                }
                if newly_mutual {
                    self.group_files_again(g, member);
                }
                if newly_verified || newly_mutual {
                    self.group_event(&g, "members", None);
                }
            }
            Outcome::Mismatch => {
                tracing::info!("group: a contact's word did not hold: the member stays a stranger");
                self.group_event(&g, "members", None);
            }
            Outcome::Ignored | Outcome::Waiting => {}
        }
    }

    /// Serves over `link` the group files of `g` this node still serves to the other members, so the contact fetches
    /// over its own link a file this node sent before it checked the contact's word.
    async fn group_serve_contact(self: Arc<Self>, g: GroupId, link: LinkId) {
        let Ok(f) = self.files().cloned() else { return };
        let rows = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            db.links().unwrap_or_default()
        };
        let Some(target) = rows.iter().find(|r| r.link_id == link) else {
            return;
        };
        let Ok(peer) = iroh::PublicKey::from_bytes(&target.peer_endpoint) else {
            return;
        };
        let Ok(st) = f.store(&link, peer).await else {
            return;
        };
        let name = |p: &std::path::Path| p.file_name().map(|n| n.to_string_lossy().into_owned());
        let have: Vec<String> = f
            .out_list(&link)
            .into_iter()
            .filter_map(|(p, _)| name(&p))
            .collect();
        let mut done: Vec<[u8; 32]> = Vec::new();
        for row in rows.iter().filter(|r| r.link_id != link) {
            let recs: Vec<(String, OutRecord)> = f
                .out_list(&row.link_id)
                .into_iter()
                .filter(|(_, r)| r.group == Some(g.0) && !done.contains(&r.blob))
                .filter_map(|(p, r)| name(&p).map(|n| (n, r)))
                .filter(|(n, _)| !have.contains(n))
                .collect();
            if recs.is_empty() {
                continue;
            }
            let Ok(other_peer) = iroh::PublicKey::from_bytes(&row.peer_endpoint) else {
                continue;
            };
            let Ok(other) = f.store(&row.link_id, other_peer).await else {
                continue;
            };
            for (file_id, rec) in recs {
                let hash = iroh_blobs::Hash::from_bytes(rec.blob);
                if let Err(e) = st.blobs.import_copy(&other.blobs, hash).await {
                    tracing::warn!("group: a file was not copied for a contact: {}", e.code);
                    continue;
                }
                if let Err(e) = st.blobs.offer_existing(hash).await {
                    tracing::warn!("group: a file is not served to a contact: {}", e.code);
                    continue;
                }
                let rec = OutRecord {
                    created_ms: crate::now_ms(),
                    ..rec
                };
                if let Err(e) = f.out_save(&link, &file_id, &rec) {
                    tracing::warn!("files: outgoing record: {e}");
                }
                done.push(rec.blob);
            }
        }
    }

    /// The files `member` sent to `g` that arrived while it was a stranger here: taken again, now over the contact's
    /// own link and at its level.
    fn group_files_again(self: &Arc<Self>, g: GroupId, member: MemberId) {
        let ids: Vec<_> = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            let since = crate::now_ms().saturating_sub(RECHECK_AGE_MS);
            groups::messages(&db, &g, RECHECK_MESSAGES)
                .unwrap_or_default()
                .into_iter()
                .filter(|m| {
                    m.author == member
                        && !m.own
                        && m.ts >= since
                        && matches!(m.body, GroupBody::File(_))
                })
                .map(|m| m.id)
                .collect()
        };
        for id in ids {
            let _ = self.groups.tx.send(GroupWork::FileIn {
                group: g,
                id,
                from: None,
                relay: Vec::new(),
            });
        }
    }
}
