// SPDX-License-Identifier: AGPL-3.0-only
//! One member ID, one leaf, for the life of the leaf (PROTOCOL §28.1, DECISIONS D-229).
//!
//! A member ID is the identity of an MLS basic credential, and everything above MLS names members by it: the
//! sequencer extension, the author of a group envelope, a contact's word that it is a member. RFC 9420 §5.3.1 lets the
//! application decide whether a leaf's credential may change; openmls 0.9.2 accepts any credential in an Update or an
//! UpdatePath leaf and any identity in an Add. So this crate checks every path that can put a credential into the
//! tree: an Update keeps its sender leaf's identity, a committer's UpdatePath leaf keeps the committer's, an Add names
//! an ID that is not a member and not added twice in one commit, and a Welcome's tree holds no ID twice. A lookup by ID
//! that still finds two leaves (a state written before these checks) finds none: no "first leaf wins".

use std::collections::HashSet;

use openmls::prelude::{
    LeafNode, LeafNodeIndex, Member, MlsGroup, Proposal, QueuedProposal, Sender, StagedCommit,
};

use crate::MemberId;
use crate::error::{Error, Result, code};
use crate::group::member_id_of;

fn renamed() -> Error {
    Error::new(
        code::NOT_ALLOWED,
        "a leaf's member ID never changes: the new leaf names another member",
    )
}

fn twice() -> Error {
    Error::new(code::NOT_ALLOWED, "one member ID on two leaves")
}

/// The one member whose credential names `id`, or `None`. An ID on two leaves is refused, never resolved to either.
pub(crate) fn member_by_id(
    members: impl Iterator<Item = Member>,
    id: &MemberId,
) -> Result<Option<Member>> {
    let mut found = None;
    for m in members.filter(|m| m.credential.serialized_content() == id.as_slice()) {
        if found.replace(m).is_some() {
            return Err(twice());
        }
    }
    Ok(found)
}

/// Refuses a tree in which a leaf's credential is not a member ID or one member ID is on two leaves.
pub(crate) fn check_tree(members: impl Iterator<Item = Member>) -> Result<()> {
    let mut seen = HashSet::new();
    for m in members {
        if !seen.insert(member_id_of(m.credential.serialized_content())?) {
            return Err(twice());
        }
    }
    Ok(())
}

/// The new leaf of an Update or an UpdatePath sent by `sender` names the same member as the leaf it replaces.
pub(crate) fn check_update(group: &MlsGroup, sender: &Sender, new: &LeafNode) -> Result<()> {
    let Sender::Member(leaf) = *sender else {
        return Err(Error::new(code::NOT_ALLOWED, "an update from a non-member"));
    };
    let current = group
        .member(leaf)
        .ok_or_else(|| Error::new(code::UNKNOWN_MEMBER, "no member at that leaf"))?;
    if new.credential().serialized_content() == current.serialized_content() {
        Ok(())
    } else {
        Err(renamed())
    }
}

/// True when a stored proposal is an Update whose leaf names another member than its sender (or cannot be checked).
pub(crate) fn renames(group: &MlsGroup, queued: &QueuedProposal) -> bool {
    match queued.proposal() {
        Proposal::Update(u) => check_update(group, queued.sender(), u.leaf_node()).is_err(),
        _ => false,
    }
}

/// Checks a staged commit against the current tree before it is merged: every committed Update and the committer's
/// UpdatePath leaf keep their identity; every Add names an ID that is not a member and is not added twice.
pub(crate) fn check_commit(
    group: &MlsGroup,
    committer: LeafNodeIndex,
    staged: &StagedCommit,
) -> Result<()> {
    for u in staged.update_proposals() {
        check_update(group, u.sender(), u.update_proposal().leaf_node())?;
    }
    if let Some(leaf) = staged.update_path_leaf_node() {
        check_update(group, &Sender::Member(committer), leaf)?;
    }
    let mut added = HashSet::new();
    for a in staged.add_proposals() {
        let id = member_id_of(
            a.add_proposal()
                .key_package()
                .leaf_node()
                .credential()
                .serialized_content(),
        )?;
        // Strict: an ID being removed in the same commit is still refused, since honest nodes give every join a fresh
        // ID (GROUPS.md §2.2) and never re-add one
        if !added.insert(id) || member_by_id(group.members(), &id)?.is_some() {
            return Err(Error::new(
                code::NOT_ALLOWED,
                "an add names a member ID already in the group",
            ));
        }
    }
    Ok(())
}
