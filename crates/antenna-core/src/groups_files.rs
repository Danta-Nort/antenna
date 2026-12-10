// SPDX-License-Identifier: AGPL-3.0-only
//! Files of a group conversation (PROTOCOL §28.5, D-156, D-172): the rules, without I/O. Which links of this node serve
//! a group file's one ciphertext, where this node fetches a member's file from, and at which trust level it is received.
//!
//! - **Serving** (the author, and the sequencer for members it passes frames to): only the links bound to members of
//!   the **current** epoch or of members whose word over their own link this node checked (D-224), never this node's own and never a link of a removed member; nothing once this node is out.
//! - **Fetching**: over the link with the author when there is one (bound in the group, or recognised as the author's
//!   contact over its own link, D-224); otherwise from the sequencer, which has a link with
//!   every member (D-155) and serves the same ciphertext to those it passes the author's frames to. The bytes are
//!   verified against the manifest's BLAKE3 either way (bao), so the path never needs trusting.
//! - **Level**: the author's as this node sees them (D-224). Over the author's own link, the lower of that link's level
//!   and [`MAX_LEVEL`]: groups take levels 1–3 in the first stages (GROUPS.md §3.1), so the own-computer rules of 4–5
//!   (saving by itself into the project folder) never apply to a group file. For an author who is not this node's
//!   contact, [`STRANGER_LEVEL`], whichever link the file comes over: never the sequencer's level, folder, quota or
//!   name.

use antenna_proto::envelope::{LinkId, MessageId};
use antenna_proto::group::{GroupBody, GroupFile, GroupId, MemberId};

use super::{detail, member_links, message_by_id};
use crate::error::Result;
use crate::store::Db;

/// The highest trust level a group file is received at (GROUPS.md §3.1).
pub const MAX_LEVEL: u8 = 3;

/// The trust level of a member who is not this node's contact (GROUPS.md §3.1, D-155): level 1, which takes no files
/// (SPEC §9).
pub const STRANGER_LEVEL: u8 = 1;

// A stranger's file has no place of its own on this node: a record at a level that takes files would be the sequencer
// link's, in its folder, against its quota and under its name (D-224). A group's own place comes first.
const _: () = assert!(
    STRANGER_LEVEL < 2,
    "a stranger's group file needs a group place before it may be received"
);

/// The level a group file fetched over a link at `link_level` is received at.
pub fn file_level(link_level: u8) -> u8 {
    link_level.min(MAX_LEVEL)
}

/// The level a member's file fetched from `src`, a link at `link_level`, is received at: its author's as this node sees
/// them (D-224). Over the author's own link, that link's level capped at [`MAX_LEVEL`]; from the sequencer for an
/// author who is not this node's contact, [`STRANGER_LEVEL`], whatever the sequencer's level.
pub fn receive_level(src: &Source, link_level: u8) -> u8 {
    if src.via_sequencer {
        STRANGER_LEVEL.min(MAX_LEVEL)
    } else {
        file_level(link_level)
    }
}

/// The link of `author` in `g` for what it sends this node that is not fetched as a file (the group's photo an admin
/// set, D-224): its own link, bound or recognised as the author's contact. `None` for an author who is not this node's
/// contact, or not known: a stranger, at [`STRANGER_LEVEL`]; never the sequencer's link.
pub fn author_link(db: &Db, g: &GroupId, author: Option<&MemberId>) -> Result<Option<LinkId>> {
    let Some(author) = author else {
        return Ok(None);
    };
    Ok(super::contact_links(db.conn(), g)?
        .into_iter()
        .find(|(m, _)| m == author)
        .and_then(|(_, l)| l))
}

/// The link a member's file fetched from `src` is recorded under: the author's own. `None` for an author who is not
/// this node's contact: such a file is never recorded under the sequencer's link (D-224).
pub fn record_link(src: &Source) -> Option<LinkId> {
    (!src.via_sequencer).then_some(src.link)
}

/// Where this node fetches a member's file from.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Source {
    /// The link the ciphertext comes over.
    pub link: LinkId,
    /// The author is not this node's contact: the sequencer serves it.
    pub via_sequencer: bool,
}

/// The links of this node that serve its group files: those bound to the other members of the current epoch. Empty
/// when this node is not a member (any more).
pub fn serve_links(db: &Db, g: &GroupId) -> Result<Vec<LinkId>> {
    let d = detail(db, g)?;
    // A member whose word this node checked fetches over its own link (D-224), possibly before it knows this node
    // checked it: served from the check on
    let checked = super::contacts::verified(db.conn(), g)?;
    let mut out: Vec<LinkId> = d
        .members
        .iter()
        .filter(|m| !m.you)
        .filter_map(|m| {
            m.link
                .or_else(|| checked.iter().find(|(c, _)| *c == m.id).map(|(_, l)| *l))
        })
        .collect();
    out.sort_by_key(|l| l.0);
    out.dedup();
    Ok(out)
}

/// Where this node fetches a file `author` wrote: the author's link (bound in the group, or the link of a member
/// recognised as that contact, D-224), or failing that the sequencer's. `None` when
/// neither is known (this node is the sequencer and has no link with the author, which D-155 rules out, or the group
/// is gone).
pub fn source(db: &Db, g: &GroupId, author: &MemberId) -> Result<Option<Source>> {
    // The author's own link: bound, or recognised as the author's (D-224)
    let links = super::contact_links(db.conn(), g)?;
    if let Some(link) = links
        .iter()
        .find(|(m, _)| m == author)
        .and_then(|(_, l)| *l)
    {
        return Ok(Some(Source {
            link,
            via_sequencer: false,
        }));
    }
    let d = detail(db, g)?;
    Ok(d.members
        .iter()
        .find(|m| m.sequencer && !m.you)
        .and_then(|m| m.link)
        .map(|link| Source {
            link,
            via_sequencer: true,
        }))
}

/// The file of a stored group message: its author, whether this node wrote it, and the file. `None` for a text or a
/// message this node does not have.
pub fn file_of(
    db: &Db,
    g: &GroupId,
    id: &MessageId,
) -> Result<Option<(MemberId, bool, GroupFile)>> {
    Ok(message_by_id(db, g, id)?.and_then(|m| match m.body {
        GroupBody::File(f) => Some((m.author, m.own, *f)),
        _ => None,
    }))
}

/// Whether `link` is bound to `author` in this group: the sequencer passes a file on only when its frame came over
/// the author's own link, so a member cannot make the sequencer fetch from it in another member's name.
pub fn is_authors_link(db: &Db, g: &GroupId, author: &MemberId, link: &LinkId) -> Result<bool> {
    Ok(member_links(db.conn(), g)?
        .iter()
        .any(|(m, l)| m == author && l.as_ref() == Some(link)))
}
