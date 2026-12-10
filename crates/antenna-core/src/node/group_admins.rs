// SPDX-License-Identifier: AGPL-3.0-only
//! The group's info page in the daemon (CONTROL §40 additions, D-197, D-198; experimental): several admins and removal
//! by an admin (PROTOCOL §28.9), the owner's mute and block, a link to join a group, and telling the members what the
//! owner read (§28.10). The rules live in `crate::groups`; here they meet the owner's commands, the links and the
//! contact requests.

use std::sync::{Arc, PoisonError};
use std::time::Duration;

use antenna_proto::control::{GroupView, RequestGroup, code};
use antenna_proto::envelope::{LinkId, MessageId};
use antenna_proto::group::{GroupId, MemberId, MemberRole};
use rusqlite::{OptionalExtension, params};

use super::Session;
use crate::error::{Error, Result};
use crate::groups;

/// How long a contact who came through a group's link is tried after it was accepted, and the first wait.
const JOIN_TRY_FOR: Duration = Duration::from_secs(600);
const JOIN_FIRST_WAIT: Duration = Duration::from_secs(2);

fn hex(b: &[u8]) -> String {
    data_encoding::HEXLOWER.encode(b)
}

impl Session {
    /// A member named by a contact bound to it, or by its member ID (hex or a unique prefix of 8+).
    pub(super) fn group_member(&self, g: &GroupId, member: &str) -> Result<MemberId> {
        let members = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            groups::members_of(&db, g)?
        };
        let by_contact = self
            .find_link(member)
            .ok()
            .and_then(|row| members.iter().find(|(_, l)| *l == Some(row.link_id)))
            .map(|(m, _)| *m);
        match by_contact {
            Some(m) => Ok(m),
            None => super::groups::member_by_prefix(&members, member),
        }
    }

    /// `group_admin` (D-197): an admin makes a member an admin or takes it back.
    pub(crate) fn group_admin(
        self: &Arc<Self>,
        group: &str,
        member: &str,
        admin: bool,
    ) -> Result<GroupView> {
        let g = self.group_id(group)?;
        let m = self.group_member(&g, member)?;
        let role = if admin {
            MemberRole::Admin
        } else {
            MemberRole::Member
        };
        let (_, outs) = {
            let mut db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            groups::send_role(&mut db, &g, &m, role)?
        };
        self.group_out(outs);
        self.group_event(&g, "members", None);
        self.group_view(&g)
    }

    /// `group_remove` by an admin that is not the sequencer: the sequencer commits it when its `role` arrives.
    pub(super) fn group_ask_removal(self: &Arc<Self>, g: &GroupId, m: &MemberId) -> Result<()> {
        let (_, outs) = {
            let mut db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            groups::send_role(&mut db, g, m, MemberRole::Removed)?
        };
        self.group_out(outs);
        Ok(())
    }

    /// `group_set` (D-197): mute, block.
    pub(crate) fn group_set(
        self: &Arc<Self>,
        group: &str,
        muted: Option<bool>,
        blocked: Option<bool>,
    ) -> Result<GroupView> {
        if muted.is_none() && blocked.is_none() {
            return Err(Error::new(code::BAD_REQUEST, "nothing to set"));
        }
        let g = self.group_id(group)?;
        let outs = {
            let mut db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            groups::set_flags(&mut db, &g, muted, blocked)?
        };
        self.group_out(outs);
        self.group_event(&g, "details", None);
        self.group_view(&g)
    }

    /// `group_read` (D-198): the opened chat showed the members' messages up to `id`.
    pub(crate) fn group_read(self: &Arc<Self>, group: &str, id: &str) -> Result<bool> {
        let g = self.group_id(group)?;
        let id = data_encoding::HEXLOWER_PERMISSIVE
            .decode(id.trim().as_bytes())
            .ok()
            .and_then(|b| <[u8; 32]>::try_from(b).ok())
            .map(MessageId)
            .ok_or_else(|| {
                Error::new(code::BAD_REQUEST, "a message is named by its full ID (hex)")
            })?;
        let sent = {
            let mut db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            groups::send_read(&mut db, &g, &id)?
        };
        Ok(match sent {
            Some((_, outs)) => {
                self.group_out(outs);
                true
            }
            None => false,
        })
    }

    /// After the sequencer added a member: the admins again, for the new member (it sees no older message).
    pub(super) fn group_reannounce_admins(self: &Arc<Self>, g: &GroupId) {
        let outs = {
            let mut db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            groups::reannounce_admins(&mut db, g)
        };
        match outs {
            Ok(outs) => self.group_out(outs),
            Err(e) => tracing::warn!(
                "group: the admins were not told to a new member: {}",
                e.code
            ),
        }
    }

    /// `invite {…, group}`: the group must be one this node is the sequencer of, and in it.
    pub(crate) fn group_for_link(&self, group: &str) -> Result<GroupId> {
        let g = self.group_id(group)?;
        let v = self.group_view(&g)?;
        if v.status != "member" {
            return Err(Error::new(code::READ_ONLY, "not a member any more"));
        }
        if !v.sequencer {
            return Err(Error::new(
                code::FORBIDDEN,
                "only the group's creator adds people, so only it makes a link to join",
            ));
        }
        Ok(g)
    }

    /// The invite `invite_id` is for group `g`: kept with the invite, so it survives a restart.
    pub(crate) fn group_link_note(&self, invite_id: &str, g: &GroupId) -> Result<()> {
        self.db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .conn()
            .execute(
                "UPDATE invites SET group_id = ?2 WHERE id = ?1",
                params![invite_id, &g.0[..]],
            )?;
        Ok(())
    }

    /// A pairing through invite `invite_id` made `link`: when the invite was for a group, the contact is to be invited
    /// to it once accepted. Called before the invite is forgotten.
    pub(crate) fn group_link_paired(&self, invite_id: &str, link: &LinkId) {
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        let g: Option<Option<Vec<u8>>> = db
            .conn()
            .query_row(
                "SELECT group_id FROM invites WHERE id = ?1",
                params![invite_id],
                |r| r.get(0),
            )
            .optional()
            .unwrap_or(None);
        if let Some(Some(g)) = g
            && let Err(e) = db.conn().execute(
                "INSERT OR REPLACE INTO group_join_links(link_id, group_id, created_ms) VALUES (?1, ?2, ?3)",
                params![&link.0[..], g, crate::now_ms() as i64],
            )
        {
            tracing::warn!("group: the link's group was not kept: {e}");
        }
    }

    /// The group a contact asked to join through a link, for its request (`requests`).
    pub(crate) fn group_link_of(&self, link: &LinkId) -> Option<RequestGroup> {
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        db.conn()
            .query_row(
                "SELECT j.group_id, g.name FROM group_join_links j JOIN groups g ON g.group_id = j.group_id
                 WHERE j.link_id = ?1",
                params![&link.0[..]],
                |r| {
                    Ok(RequestGroup {
                        group_id: hex(&r.get::<_, Vec<u8>>(0)?),
                        name: r.get(1)?,
                    })
                },
            )
            .optional()
            .ok()
            .flatten()
    }

    /// The contact over `link` is accepted: when it came through a group's link, it is invited to the group now,
    /// trying again while its node cannot be reached ([`JOIN_TRY_FOR`]).
    pub(crate) fn group_link_accepted(self: &Arc<Self>, link: LinkId) {
        let g: Option<Vec<u8>> = self
            .db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .conn()
            .query_row(
                "SELECT group_id FROM group_join_links WHERE link_id = ?1",
                params![&link.0[..]],
                |r| r.get(0),
            )
            .optional()
            .unwrap_or(None);
        let Some(g) = g.and_then(|b| <[u8; 32]>::try_from(b).ok()).map(GroupId) else {
            return;
        };
        let me = self.clone();
        tokio::spawn(async move {
            let start = tokio::time::Instant::now();
            let mut wait = JOIN_FIRST_WAIT;
            loop {
                tokio::time::sleep(wait).await;
                if me.is_closed() {
                    return;
                }
                match me.group_invite_link(&g, &link, true).await {
                    Ok(_) => break,
                    Err(e) if e.code == code::NETWORK && start.elapsed() < JOIN_TRY_FOR => {
                        wait = (wait * 2).min(Duration::from_secs(60));
                    }
                    Err(e) => {
                        tracing::info!(
                            "group: the contact from the group's link was not invited: {}",
                            e.code
                        );
                        break;
                    }
                }
            }
            let _ = me
                .db
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .conn()
                .execute(
                    "DELETE FROM group_join_links WHERE link_id = ?1",
                    params![&link.0[..]],
                );
        });
    }
}
