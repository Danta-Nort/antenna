// SPDX-License-Identifier: AGPL-3.0-only
//! Members of a group who are this node's contacts (PROTOCOL §28.12, GROUPS.md §2.3 step 3, D-224; experimental with
//! `groups-contact/1`): the rules, without I/O.
//!
//! Under the star of D-156 a member's node binds only the sequencer to a link, so every other member is a stranger to
//! it (GROUPS.md §3.1: level 1, which takes no files), even one whose node is its contact. Two members who are
//! contacts tell each other so over their own link, which was verified once with the security code:
//!
//! - **Hello.** Once a member, a node sends over each link whose contact lists the feature (the links bound in the
//!   group aside) a [`GroupContact`]: a tag only a node that knows the group finds (`BLAKE3-DK` over the group and
//!   the link, so a contact outside the group learns nothing, and two links of one group carry unrelated tags), its
//!   member ID, and its signature with its group key over the group, the link and that member ID. The link in the
//!   signed bytes keeps the word from being shown on any other link.
//! - **Reply and confirm.** The contact's node, a member of the same group, checks the signature against that member's
//!   leaf and answers with its own word; the first side checks that answer and confirms. A side that checked the other's
//!   word (`verified`) serves its group files over the link from then on; a side that also knows the other checked its
//!   own (`mutual`) treats the member as that contact: its files are fetched over that link and received at that
//!   link's level, in its folder, under its name, and the window shows the contact's name.
//! - **Refused.** A word whose signature does not hold for the member it names, for this node's own member, or for a
//!   member already bound or recognised over another link is a mismatch: the member stays a stranger. A word for a
//!   member this node does not have in its epoch yet waits and is checked again after the next membership change.
//!
//! Frames still travel the star: recognition changes what a member's files are and where they come from, not how the
//! group's messages travel.

use antenna_groups::Group;
use antenna_proto::envelope::LinkId;
use antenna_proto::group::{
    GROUP_CONTACT_TAG_CONTEXT, GroupContact, GroupId, MemberId, contact_signed_bytes,
};
use rusqlite::{Connection, OptionalExtension, params};

use super::{LinkBody, Out, Status, engine, events, member_links, row};
use crate::error::{Error, Result};
use crate::store::Db;

/// The tag of `g` on `link`: `BLAKE3-DK(GROUP_CONTACT_TAG_CONTEXT, group_id ‖ link_id)`.
pub fn tag(g: &GroupId, link: &LinkId) -> [u8; 32] {
    let mut b = [0u8; 64];
    b[..32].copy_from_slice(&g.0);
    b[32..].copy_from_slice(&link.0);
    blake3::derive_key(GROUP_CONTACT_TAG_CONTEXT, &b)
}

/// What a contact's word did.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Outcome {
    /// The word names no group this node is a member of, or a link already bound in the group: nothing to do.
    Ignored,
    /// The member is not in this node's epoch yet: kept and checked again after the next membership change.
    Waiting,
    /// The word did not hold: the member stays a stranger.
    Mismatch,
    /// The word held.
    Verified {
        /// The member.
        member: MemberId,
        /// This node checked the contact's word for the first time now: its files are served over the link.
        newly_verified: bool,
        /// Both sides know now that the other checked its word: the member is the contact from now on.
        newly_mutual: bool,
    },
}

/// A contact's word, checked: the group it is about, what it did, and the answer to send.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Checked {
    /// The group.
    pub group: GroupId,
    /// What it did.
    pub outcome: Outcome,
    /// The answer over the same link, if any.
    pub out: Vec<Out>,
}

fn member_group(conn: &Connection, g: &GroupId) -> Result<Option<Group>> {
    let Some(r) = row(conn, g)? else {
        return Ok(None);
    };
    if r.status != Status::Member {
        return Ok(None);
    }
    let Some(state) = r.state.as_deref() else {
        return Ok(None);
    };
    let group = Group::restore(state).map_err(engine)?;
    Ok(group.is_active().then_some(group))
}

fn bound(conn: &Connection, g: &GroupId, link: &LinkId) -> Result<bool> {
    Ok(member_links(conn, g)?
        .iter()
        .any(|(_, l)| l.as_ref() == Some(link)))
}

fn word(g: &GroupId, group: &Group, link: &LinkId, step: u8) -> Result<GroupContact> {
    let member = MemberId(group.member_id());
    let sig = group
        .sign_app(&contact_signed_bytes(g, &link.0, &member))
        .map_err(engine)?;
    Ok(GroupContact {
        tag: tag(g, link),
        member,
        sig,
        step,
    })
}

fn sent(conn: &Connection, g: &GroupId, link: &LinkId) -> Result<i64> {
    Ok(conn
        .query_row(
            "SELECT sent FROM group_contacts WHERE group_id = ?1 AND link_id = ?2",
            params![&g.0[..], &link.0[..]],
            |r| r.get(0),
        )
        .optional()?
        .unwrap_or(-1))
}

fn set_sent(conn: &Connection, g: &GroupId, link: &LinkId, step: u8) -> Result<()> {
    conn.execute(
        "INSERT INTO group_contacts(group_id, link_id, sent) VALUES (?1, ?2, ?3)
         ON CONFLICT(group_id, link_id) DO UPDATE SET sent = max(sent, excluded.sent)",
        params![&g.0[..], &link.0[..], i64::from(step)],
    )?;
    Ok(())
}

/// The hello over `link` for `g`, once: `None` when this node is not a member, the link is bound in the group (the
/// contact is already known), or a hello or more already went.
pub fn hello(db: &mut Db, g: &GroupId, link: &LinkId) -> Result<Option<Out>> {
    let tx = db.tx()?;
    let Some(group) = member_group(&tx, g)? else {
        return Ok(None);
    };
    if bound(&tx, g, link)? || sent(&tx, g, link)? >= 0 {
        return Ok(None);
    }
    let w = word(g, &group, link, GroupContact::HELLO)?;
    set_sent(&tx, g, link, GroupContact::HELLO)?;
    tx.commit()?;
    Ok(Some(Out::Link {
        link: *link,
        body: LinkBody::Contact(w),
    }))
}

/// The groups this node is a member of, for finding the one a word's tag names.
fn member_groups(conn: &Connection) -> Result<Vec<GroupId>> {
    let mut st = conn.prepare("SELECT group_id FROM groups WHERE status = 'member'")?;
    let ids: Vec<Vec<u8>> = st
        .query_map([], |r| r.get(0))?
        .collect::<rusqlite::Result<_>>()?;
    ids.into_iter()
        .map(|g| {
            Ok(GroupId(g.try_into().map_err(|_| {
                Error::internal("db: group id is not 32 bytes")
            })?))
        })
        .collect()
}

/// A contact's word arrived over `from`. `None` when its tag names no group this node is a member of.
pub fn on_word(db: &mut Db, from: &LinkId, c: &GroupContact) -> Result<Option<Checked>> {
    let tx = db.tx()?;
    let Some(g) = member_groups(&tx)?
        .into_iter()
        .find(|g| tag(g, from) == c.tag)
    else {
        return Ok(None);
    };
    let checked = check(&tx, &g, from, c)?;
    tx.commit()?;
    Ok(Some(checked))
}

fn check(conn: &Connection, g: &GroupId, from: &LinkId, c: &GroupContact) -> Result<Checked> {
    let ignored = Checked {
        group: *g,
        outcome: Outcome::Ignored,
        out: Vec::new(),
    };
    let Some(group) = member_group(conn, g)? else {
        return Ok(ignored);
    };
    if bound(conn, g, from)? {
        return Ok(ignored);
    }
    let me = MemberId(group.member_id());
    let mismatch = |conn: &Connection| -> Result<Checked> {
        let before: Option<bool> = conn
            .query_row(
                "SELECT mismatch FROM group_contacts WHERE group_id = ?1 AND link_id = ?2",
                params![&g.0[..], &from.0[..]],
                |r| r.get(0),
            )
            .optional()?;
        // One line per contact and group, when its word first fails: the owner sees that the contact named a member
        // its node could not prove to be
        if before != Some(true) {
            events::record(
                conn,
                g,
                events::Change::ContactMismatch,
                &c.member,
                Some(from),
                None,
                None,
            )?;
        }
        conn.execute(
            "INSERT INTO group_contacts(group_id, link_id, mismatch) VALUES (?1, ?2, 1)
             ON CONFLICT(group_id, link_id) DO UPDATE SET mismatch = 1, verified = 0, mutual = 0, pending = NULL",
            params![&g.0[..], &from.0[..]],
        )?;
        Ok(Checked {
            group: *g,
            outcome: Outcome::Mismatch,
            out: Vec::new(),
        })
    };
    if c.member == me {
        return mismatch(conn);
    }
    match group.verify_app(
        &c.member.0,
        &contact_signed_bytes(g, &from.0, &c.member),
        &c.sig,
    ) {
        Ok(()) => {}
        // Not in this node's epoch yet (a member who just joined): the word waits for the next membership change
        Err(e) if e.code == antenna_groups::code::UNKNOWN_MEMBER => {
            let cbor = antenna_proto::to_cbor(c)?;
            conn.execute(
                "INSERT INTO group_contacts(group_id, link_id, pending) VALUES (?1, ?2, ?3)
                 ON CONFLICT(group_id, link_id) DO UPDATE SET pending = excluded.pending",
                params![&g.0[..], &from.0[..], cbor],
            )?;
            return Ok(Checked {
                group: *g,
                outcome: Outcome::Waiting,
                out: Vec::new(),
            });
        }
        Err(_) => return mismatch(conn),
    }
    // One member, one link: a member bound or recognised over another link is not this contact
    let elsewhere = member_links(conn, g)?
        .iter()
        .any(|(m, l)| *m == c.member && l.is_some_and(|l| l != *from))
        || conn
            .query_row(
                "SELECT 1 FROM group_contacts WHERE group_id = ?1 AND member_id = ?2 AND link_id != ?3
                 AND verified = 1 AND mismatch = 0",
                params![&g.0[..], &c.member.0[..], &from.0[..]],
                |_| Ok(()),
            )
            .optional()?
            .is_some();
    if elsewhere {
        return mismatch(conn);
    }
    let before: Option<(Option<Vec<u8>>, bool, bool, i64)> = conn
        .query_row(
            "SELECT member_id, verified, mutual, sent FROM group_contacts WHERE group_id = ?1 AND link_id = ?2",
            params![&g.0[..], &from.0[..]],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
        )
        .optional()?;
    let (was_verified, was_mutual, sent) = match &before {
        // A contact whose word named another member before is checked anew
        Some((Some(m), v, mu, s)) if m.as_slice() == c.member.0.as_slice() => (*v, *mu, *s),
        Some((_, _, _, s)) => (false, false, *s),
        None => (false, false, -1),
    };
    let mutual = was_mutual || matches!(c.step, GroupContact::REPLY | GroupContact::CONFIRM);
    conn.execute(
        "INSERT INTO group_contacts(group_id, link_id, member_id, verified, mutual, pending, mismatch)
         VALUES (?1, ?2, ?3, 1, ?4, NULL, 0)
         ON CONFLICT(group_id, link_id) DO UPDATE SET member_id = excluded.member_id, verified = 1,
           mutual = excluded.mutual, pending = NULL, mismatch = 0",
        params![&g.0[..], &from.0[..], &c.member.0[..], mutual],
    )?;
    // A hello always gets a reply (the contact may have lost its state); a reply gets a confirmation from the side
    // that never replied, so both sides end knowing the other checked its word
    let answer = match c.step {
        GroupContact::HELLO => Some(GroupContact::REPLY),
        GroupContact::REPLY if sent < i64::from(GroupContact::REPLY) => Some(GroupContact::CONFIRM),
        _ => None,
    };
    let mut out = Vec::new();
    if let Some(step) = answer {
        out.push(Out::Link {
            link: *from,
            body: LinkBody::Contact(word(g, &group, from, step)?),
        });
        set_sent(conn, g, from, step)?;
    }
    Ok(Checked {
        group: *g,
        outcome: Outcome::Verified {
            member: c.member,
            newly_verified: !was_verified,
            newly_mutual: mutual && !was_mutual,
        },
        out,
    })
}

/// After a membership change of `g`: the words that waited for their member are checked again.
pub fn retry(db: &mut Db, g: &GroupId) -> Result<Vec<(LinkId, Checked)>> {
    let tx = db.tx()?;
    let waiting: Vec<(Vec<u8>, Vec<u8>)> = {
        let mut st = tx.prepare(
            "SELECT link_id, pending FROM group_contacts WHERE group_id = ?1 AND pending IS NOT NULL",
        )?;
        st.query_map(params![&g.0[..]], |r| Ok((r.get(0)?, r.get(1)?)))?
            .collect::<rusqlite::Result<_>>()?
    };
    let mut done = Vec::new();
    for (link, cbor) in waiting {
        let link = LinkId(
            link.try_into()
                .map_err(|_| Error::internal("db: link id is not 32 bytes"))?,
        );
        let c: GroupContact = antenna_proto::from_cbor(&cbor)?;
        let checked = check(&tx, g, &link, &c)?;
        if checked.outcome != Outcome::Waiting {
            done.push((link, checked));
        }
    }
    tx.commit()?;
    Ok(done)
}

fn pairs(conn: &Connection, g: &GroupId, column: &str) -> Result<Vec<(MemberId, LinkId)>> {
    let mut st = conn.prepare(&format!(
        "SELECT member_id, link_id FROM group_contacts
         WHERE group_id = ?1 AND {column} = 1 AND mismatch = 0 AND member_id IS NOT NULL"
    ))?;
    let rows: Vec<(Vec<u8>, Vec<u8>)> = st
        .query_map(params![&g.0[..]], |r| Ok((r.get(0)?, r.get(1)?)))?
        .collect::<rusqlite::Result<_>>()?;
    rows.into_iter()
        .map(|(m, l)| {
            Ok((
                MemberId(
                    m.try_into()
                        .map_err(|_| Error::internal("db: member id is not 32 bytes"))?,
                ),
                LinkId(
                    l.try_into()
                        .map_err(|_| Error::internal("db: link id is not 32 bytes"))?,
                ),
            ))
        })
        .collect()
}

/// The members of `g` recognised as contacts: both sides checked each other's word. Their files come over that link,
/// at its level.
pub fn recognised(conn: &Connection, g: &GroupId) -> Result<Vec<(MemberId, LinkId)>> {
    pairs(conn, g, "mutual")
}

/// The members of `g` whose word this node checked: its group files are served over their links.
pub fn verified(conn: &Connection, g: &GroupId) -> Result<Vec<(MemberId, LinkId)>> {
    pairs(conn, g, "verified")
}

/// A member left the group: what this node knew of it as a contact goes.
pub(super) fn forget(conn: &Connection, g: &GroupId, member: &MemberId) -> Result<()> {
    conn.execute(
        "DELETE FROM group_contacts WHERE group_id = ?1 AND member_id = ?2",
        params![&g.0[..], &member.0[..]],
    )?;
    Ok(())
}
