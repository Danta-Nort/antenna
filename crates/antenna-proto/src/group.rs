// SPDX-License-Identifier: Apache-2.0
//! Group conversations (`docs/PROTOCOL.md` §28, feature `groups/0`; DECISIONS D-153…D-156; design
//! `docs/proposals/GROUPS.md`). Experimental.
//!
//! Three layers:
//! - **Inside a link** (signed link messages of type `control`, only to a contact whose node announced `groups/0`):
//!   the invitation, the invitee's KeyPackage and the Welcome. The link's verification code is what vouches for a
//!   member's group key, and the Welcome's secrets travel under the link's post-quantum ratchet (GROUPS.md §2.3).
//! - **Group frames** ([`GroupFrame`], a link request): MLS ciphertexts (RFC 9420 `PrivateMessage`), carried over the
//!   link with a member who is a contact, or handed to the sequencer to pass on to members the sender has no link with.
//! - **Inside MLS** ([`GroupEnvelope`]): the signed group message, shaped like the link envelope (§12), with a group
//!   signature context. A file is encrypted and uploaded once; its secret goes to every member inside one MLS message.

use serde::{Deserialize, Serialize};

use crate::envelope::MessageId;
use crate::files::Manifest;

/// The link feature of nodes that understand group conversations.
pub const FEATURE_GROUPS: &str = "groups/0";
/// Length of a group ID (random).
pub const GROUP_ID_LEN: usize = 32;
/// The longest group name, in bytes.
pub const MAX_GROUP_NAME: usize = 128;
/// The largest KeyPackage frame.
pub const MAX_KEY_PACKAGE: usize = 16 * 1024;
/// The largest Welcome frame (it carries the ratchet tree: about 18 KiB for 50 members, `docs/STACK.md`).
pub const MAX_WELCOME: usize = 256 * 1024;
/// The largest group frame of any kind (the engine refuses larger ones before decoding).
pub const MAX_GROUP_FRAME: usize = 1024 * 1024;
/// The largest text in a group message (as in a link, `link::MAX_TEXT`).
pub const MAX_GROUP_TEXT: usize = 64 * 1024;
/// The largest inline preview of a file (a still frame or a small picture), in bytes.
pub const MAX_PREVIEW: usize = 32 * 1024;
/// The longest file name in a group file's manifest, in bytes (as in §19).
pub const MAX_FILE_NAME: usize = 1024;
/// The most parents a group message may list.
pub const MAX_PARENTS: usize = 256;
/// BLAKE3 derive-key context of a group message ID: `id = BLAKE3-DK(context, core)`.
pub const GROUP_MESSAGE_ID_CONTEXT: &str = "x 2026-11-16 group-message-id v0";
/// Signature label of a group message (§28.4). Distinct from every MLS label, which all start with `MLS 1.0 `.
pub const GROUP_SIG_LABEL: &[u8] = b"x/group/v1/msg-sig";

/// A group ID.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
pub struct GroupId(#[serde(with = "serde_bytes")] pub [u8; GROUP_ID_LEN]);

/// A member's ID in one group (the identity of its MLS credential; never a link key).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
pub struct MemberId(#[serde(with = "serde_bytes")] pub [u8; 32]);

/// `control` body `{"group_invite": …}`: the owner of the sending node invites the contact into a group. Nothing
/// happens on the contact's node until its owner accepts; then it answers with a [`GroupKeyPackage`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GroupInvite {
    /// The group.
    pub group: GroupId,
    /// The group's name as the inviter set it (contact data: shown as given, 1…[`MAX_GROUP_NAME`] bytes).
    pub name: String,
    /// The MLS ciphersuite code point (`0x0003` while groups are experimental, D-153).
    pub suite: u16,
    /// How many members the group has now, for the invitation card.
    pub members: u32,
    /// The invitation is for the group of the link the contact opened (D-197, later 2026-12-02, amended 2026-12-07;
    /// §28.2): its node asks its owner at once, once per link ("Join group X?"); nodes from 2026-12-02 to 2026-12-06
    /// joined at once. Sent only to a node with [`FEATURE_GROUPS_LINK`] (an older node refuses the unknown field);
    /// absent means `false`.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub by_link: bool,
}

/// `control` body `{"group_key_package": …}`: the invitee accepted; its fresh KeyPackage for this group.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GroupKeyPackage {
    /// The group.
    pub group: GroupId,
    /// An MLS `KeyPackage` message (RFC 9420 §10), ≤ [`MAX_KEY_PACKAGE`] bytes.
    #[serde(with = "serde_bytes")]
    pub key_package: Vec<u8>,
}

/// `control` body `{"group_welcome": …}`: the sequencer's Welcome for the invitee, always inside the link with it.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GroupWelcome {
    /// The group.
    pub group: GroupId,
    /// An MLS `Welcome` message, ≤ [`MAX_WELCOME`] bytes.
    #[serde(with = "serde_bytes")]
    pub welcome: Vec<u8>,
}

/// `control` body `{"group_decline": …}`: the invitee's owner declined, or the invitation expired.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GroupDecline {
    /// The group.
    pub group: GroupId,
}

impl std::fmt::Debug for GroupKeyPackage {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "GroupKeyPackage({} bytes)", self.key_package.len())
    }
}

impl std::fmt::Debug for GroupWelcome {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "GroupWelcome({} bytes)", self.welcome.len())
    }
}

/// Link request `{"group_frame": …}`: one MLS frame of a group, between two members who share a link. The response
/// is `ok` (processed or stored for later), `duplicate`, or `rejected` with a reason.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GroupFrame {
    /// The group.
    pub group: GroupId,
    /// An MLS `PrivateMessage` (application data, proposal or commit), ≤ [`MAX_GROUP_FRAME`] bytes.
    #[serde(with = "serde_bytes")]
    pub frame: Vec<u8>,
    /// Members the receiver, when it is the sequencer, should pass this frame on to because the sender has no link
    /// with them (≤ 64). The sequencer passes a frame on only to current members, and only frames of this group;
    /// it learns nothing it does not already see as a member.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub relay_to: Vec<MemberId>,
}

impl std::fmt::Debug for GroupFrame {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "GroupFrame({} bytes, relay to {})",
            self.frame.len(),
            self.relay_to.len()
        )
    }
}

/// The link feature of nodes that keep a group outbox per member link and take group items through the link's
/// mailbox (`docs/PROTOCOL.md` §28.7, D-177; experimental): the [`GroupItem`] request, the `group` mailbox frame, the
/// `want` of the sequencer's commits. To a node without it frames still go as [`GroupFrame`] requests, directly only.
pub const FEATURE_GROUPS_MBX: &str = "groups-mbx/1";

/// The link feature of nodes that take the group's name and photo as a signed message of the admin (`docs/PROTOCOL.md`
/// §28.8, D-175; experimental): [`GroupBody::Details`]. A node without it would refuse the unknown body, so the admin's
/// node does not send it over a link to such a node; its member keeps the old name until it updates.
pub const FEATURE_GROUPS_DETAILS: &str = "groups-details/1";
/// The link feature of nodes that take the group info additions (`docs/PROTOCOL.md` §28.9, §28.10, D-197, D-198;
/// experimental): several admins and removal by an admin ([`GroupBody::Role`]), and per-member read marks
/// ([`GroupBody::Read`]). A node without it would refuse the unknown bodies, so nothing of them goes over a link to such
/// a node; its member keeps seeing the creator as the only admin and tells nobody what it read.
pub const FEATURE_GROUPS_INFO: &str = "groups-info/1";
/// The link feature of nodes that join the group of a link they opened at once (`docs/PROTOCOL.md` §28.2, D-197 later
/// 2026-12-02; experimental): [`GroupInvite::by_link`]. A node without it would refuse the unknown field, so its
/// invitation goes without it and its owner accepts it as any other.
pub const FEATURE_GROUPS_LINK: &str = "groups-link/1";
/// The link feature of nodes that recognise the members of a group who are their contacts (`docs/PROTOCOL.md` §28.12,
/// D-224; experimental): [`GroupContact`]. A node without it would refuse the unknown body, so nothing of it goes over
/// a link to such a node; its members stay strangers to each other.
pub const FEATURE_GROUPS_CONTACT: &str = "groups-contact/1";
/// Signature label of a member's word that it is the node at the other end of a link (§28.12), signed with its group
/// signature key. Distinct from [`GROUP_SIG_LABEL`] and from every MLS label.
pub const GROUP_CONTACT_SIG_LABEL: &[u8] = b"x/group/v1/contact";
/// BLAKE3 derive-key context of a [`GroupContact`]'s tag: `tag = BLAKE3-DK(context, group_id ‖ link_id)`, so only a
/// node that knows the group finds it, and the tags of one group differ on every link.
pub const GROUP_CONTACT_TAG_CONTEXT: &str = "x 2026-12-05 group-contact-tag v1";
/// The largest signature in a [`GroupContact`].
pub const MAX_CONTACT_SIG: usize = 256;

/// `control` body `{"group_contact": …}` (§28.12, [`FEATURE_GROUPS_CONTACT`]): "the member `member` of the group this
/// tag names is my node, at the other end of this link", with the member's signature over
/// [`contact_signed_bytes`]. A node sends a hello over each link of a contact with the feature once it is a member; the
/// contact's node, a member of the same group, checks the signature against that member's leaf and answers with its
/// own word; the first side confirms. A side recognises the other as its contact in the group from the answer on.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GroupContact {
    /// `BLAKE3-DK(GROUP_CONTACT_TAG_CONTEXT, group_id ‖ link_id)`: no group ID on the wire.
    #[serde(with = "serde_bytes")]
    pub tag: [u8; 32],
    /// The sender's member ID in that group.
    pub member: MemberId,
    /// The member's group signature over [`contact_signed_bytes`], ≤ [`MAX_CONTACT_SIG`] bytes.
    #[serde(with = "serde_bytes")]
    pub sig: Vec<u8>,
    /// [`GroupContact::HELLO`], [`GroupContact::REPLY`] (the sender checked the contact's word) or
    /// [`GroupContact::CONFIRM`] (the sender checked the contact's reply).
    pub step: u8,
}

impl GroupContact {
    /// The first word, before the sender knows whether the contact is in the group.
    pub const HELLO: u8 = 0;
    /// The answer to a hello the sender checked.
    pub const REPLY: u8 = 1;
    /// The answer to a reply the sender checked, when it sent the hello.
    pub const CONFIRM: u8 = 2;

    /// The bounds of the body.
    pub fn valid(&self) -> bool {
        self.step <= Self::CONFIRM && !self.sig.is_empty() && self.sig.len() <= MAX_CONTACT_SIG
    }
}

impl std::fmt::Debug for GroupContact {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "GroupContact(step {})", self.step)
    }
}

/// The bytes a member signs to say it is the node at the other end of `link` (§28.12): the label, the group, the
/// link and its member ID. The link in them keeps the word from being shown on any other link.
pub fn contact_signed_bytes(group: &GroupId, link: &[u8; 32], member: &MemberId) -> Vec<u8> {
    let mut b = Vec::with_capacity(GROUP_CONTACT_SIG_LABEL.len() + 96);
    b.extend_from_slice(GROUP_CONTACT_SIG_LABEL);
    b.extend_from_slice(&group.0);
    b.extend_from_slice(link);
    b.extend_from_slice(&member.0);
    b
}

/// The most messages one read receipt names (§28.10).
pub const MAX_READ_REFS: usize = 64;
/// The largest group photo, in bytes: the size of a profile photo (PROTOCOL §25).
pub const MAX_GROUP_PHOTO: usize = crate::picture::MAX_PHOTO;

/// One item of a member link's group outbox (§28.7, [`FEATURE_GROUPS_MBX`]): sent directly as the link request
/// `{"group_item": …}` or, when the contact is away, inside the link's ratchet in its mailbox
/// (`{"group": …}`, [`crate::mailbox::MbxGroup`]). The same item may come both ways; `seq` makes the second a
/// duplicate. A direct reply is `ok` (stored), `duplicate`, or `rejected`.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GroupItem {
    /// The sender's number for this item on this link: 1, 2, 3… without reuse; 0 when it carries no frame.
    pub seq: u64,
    /// The lowest number the sender still keeps for this link (≤ `seq` when a frame is carried): what is below it
    /// was expired by the sender (30 days, D-160) and will never come, so the receiver stops waiting for it.
    pub from: u64,
    /// The frame, when `seq > 0`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub frame: Option<GroupFrame>,
    /// Every item of the receiver's numbering up to this one has reached the sender (it may drop them from its
    /// outbox); 0: nothing yet.
    #[serde(default)]
    pub ack: u64,
    /// The sender lacks the sequencer's commits from an epoch on: the sequencer queues the ones it keeps.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub want: Option<GroupWant>,
}

impl std::fmt::Debug for GroupItem {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "GroupItem(seq {}, from {}, ack {}, {:?}, want {:?})",
            self.seq, self.from, self.ack, self.frame, self.want
        )
    }
}

/// A member asks the sequencer for its commits from `epoch` on (GROUPS.md §2.4: commits are kept by the sequencer
/// and resent on request).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GroupWant {
    /// The group.
    pub group: GroupId,
    /// The first epoch whose opening commit the member lacks.
    pub epoch: u64,
}

impl GroupItem {
    /// Bounds: a frame exactly when `seq > 0`, `from ≤ seq` then, and the frame's own bounds.
    pub fn valid(&self) -> bool {
        match &self.frame {
            Some(f) => self.seq > 0 && self.from <= self.seq && f.valid(),
            None => self.seq == 0,
        }
    }
}

/// The plaintext of an MLS application message of a group: like the link envelope (§12), with the group signature.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GroupEnvelope {
    /// `BLAKE3-DK(GROUP_MESSAGE_ID_CONTEXT, core)`.
    pub id: MessageId,
    /// CBOR of [`GroupEnvelopeCore`]: exactly the hashed and signed bytes.
    #[serde(with = "serde_bytes")]
    pub core: Vec<u8>,
    /// The author's Ed25519 signature with its group signature key (the key of its MLS leaf), §28.4.
    #[serde(with = "serde_bytes")]
    pub sig: Vec<u8>,
}

impl std::fmt::Debug for GroupEnvelope {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "GroupEnvelope({:?}, {} bytes)", self.id, self.core.len())
    }
}

/// The type of a group message.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum GroupMessageType {
    /// Text.
    Text,
    /// A file, photo or video.
    File,
    /// The group's name or photo, from the admin (§28.8).
    Details,
    /// An admin changes a member's role or asks for their removal (§28.9).
    Role,
    /// A member read messages (§28.10).
    Read,
    /// A member starts, joins or leaves a group call (§28.11, [`crate::group_call::FEATURE_GROUPS_CALL`]).
    Call,
    /// The author's new text of one of its texts (PROTOCOL §34, [`crate::msgaction::FEATURE_MSG_ACTIONS`]).
    Edit,
    /// The author takes one of its messages back for everyone (§34).
    Delete,
}

/// The content of a group message.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum GroupBody {
    /// Text, 1…[`MAX_GROUP_TEXT`] bytes.
    Text(String),
    /// A file sent once to the whole group.
    File(Box<GroupFile>),
    /// The admin renames the group or changes its photo (§28.8, [`FEATURE_GROUPS_DETAILS`]).
    Details(Box<GroupDetails>),
    /// An admin makes a member an admin, takes it back, or asks the sequencer to remove them (§28.9,
    /// [`FEATURE_GROUPS_INFO`]).
    Role(GroupRole),
    /// The author's owner read these messages of the group (§28.10, [`FEATURE_GROUPS_INFO`]): 1…[`MAX_READ_REFS`]
    /// message IDs, ascending.
    Read(Vec<MessageId>),
    /// A step of a group call (§28.11, [`crate::group_call::FEATURE_GROUPS_CALL`]).
    Call(crate::group_call::GroupCall),
    /// The author's new text of one of its texts (§34, [`crate::msgaction::FEATURE_MSG_ACTIONS`]): applied only when
    /// the same member wrote the original, within a day of it.
    Edit(crate::msgaction::EditBody),
    /// The author deletes one of its messages for everyone (§34): applied only when the same member wrote it.
    Delete(crate::msgaction::DeleteBody),
}

/// What an admin sets for a member (§28.9, D-197). Signed by the author like every group message; every member accepts
/// it only when its `author` is an admin when the message is applied: the sequencer (the group's creator until a
/// handover exists), or a member an admin's `role` message made one.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GroupRole {
    /// The member.
    pub member: MemberId,
    /// The member's new role.
    pub role: MemberRole,
}

/// A member's role in a group.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum MemberRole {
    /// An admin: renames the group, changes its photo, makes and unmakes admins, removes members.
    Admin,
    /// A member without admin rights.
    Member,
    /// Out of the group: the sequencer commits the removal when it applies the message (only it commits, D-154).
    Removed,
}

/// The group's details as its admin sets them (§28.8, D-175): a new name, a new photo, or the photo removed. Signed by
/// the author like every group message; every member accepts it only from the member who is the group's admin (the
/// sequencer, D-154) when the message is applied, and keeps the newest by `lamport`. The photo is shown only as the
/// pixels the receiving node rebuilt from it after its file check, like a contact's profile photo (PROTOCOL §25).
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GroupDetails {
    /// The new name: 1…[`MAX_GROUP_NAME`] bytes without control characters.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    /// The new photo: one of [`crate::picture::PHOTO_MIMES`], 1…[`MAX_GROUP_PHOTO`] bytes.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub photo: Option<crate::picture::PicturePhoto>,
    /// The photo is removed (initials again).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub photo_removed: bool,
}

impl std::fmt::Debug for GroupDetails {
    // A name is contact data and stays out of the logs.
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "GroupDetails(name: {}, photo: {:?}, removed: {})",
            self.name.is_some(),
            self.photo,
            self.photo_removed
        )
    }
}

/// A group name: 1…[`MAX_GROUP_NAME`] bytes without control characters.
pub fn valid_group_name(name: &str) -> bool {
    !name.is_empty() && name.len() <= MAX_GROUP_NAME && !name.chars().any(char::is_control)
}

impl GroupDetails {
    /// Something changes, the name is valid, the photo is of an allowed type and size, not both a photo and its
    /// removal.
    pub fn valid(&self) -> bool {
        (self.name.is_some() || self.photo.is_some() || self.photo_removed)
            && self.name.as_deref().is_none_or(valid_group_name)
            && self.photo.as_ref().is_none_or(|p| {
                crate::picture::PHOTO_MIMES.contains(&p.mime.as_str())
                    && !p.data.is_empty()
                    && p.data.len() <= MAX_GROUP_PHOTO
            })
            && !(self.photo.is_some() && self.photo_removed)
    }
}

impl std::fmt::Debug for GroupBody {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            GroupBody::Text(t) => write!(f, "Text({} bytes)", t.len()),
            GroupBody::File(file) => write!(f, "File({:?})", file),
            GroupBody::Details(d) => write!(f, "{d:?}"),
            GroupBody::Role(r) => write!(f, "{r:?}"),
            GroupBody::Read(ids) => write!(f, "Read({} messages)", ids.len()),
            GroupBody::Call(c) => write!(f, "{c:?}"),
            GroupBody::Edit(e) => write!(f, "Edit({:?}, {} bytes)", e.reference, e.text.len()),
            GroupBody::Delete(d) => write!(f, "Delete({:?})", d.reference),
        }
    }
}

/// The content part of a group envelope.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GroupEnvelopeCore {
    /// Random salt: the text cannot be guessed from the ID.
    #[serde(with = "serde_bytes")]
    pub salt: [u8; 32],
    /// The group: a message cannot be replayed into another group.
    pub group: GroupId,
    /// The author's member ID.
    pub author: MemberId,
    /// The group's heads known to the author, ascending (the group DAG, as §16 for links), ≤ [`MAX_PARENTS`].
    pub parents: Vec<MessageId>,
    /// Lamport clock over the group's messages: 1 + the largest clock of the parents. A member orders by the clock it
    /// computes itself ([`receive_clock`]), never by this value alone.
    pub lamport: u64,
    /// Author's clock, Unix ms.
    pub ts: u64,
    /// The author's message counter in this group: 1, 2, 3… without gaps.
    pub n: u64,
    /// The type.
    #[serde(rename = "type")]
    pub kind: GroupMessageType,
    /// The content.
    pub body: GroupBody,
    /// The message of the group this one answers (§34): only on a text, only when every member's node takes it
    /// ([`crate::msgaction::FEATURE_MSG_ACTIONS`]); when absent, the bytes are exactly those an older node writes.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reply: Option<crate::msgaction::ReplyRef>,
    /// "Forwarded" (§34): only `true`, on a text or a file, under the same rule.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fwd: Option<bool>,
}

/// A file in a group (§28.5): encrypted **once** with a random secret as `xfile/0` (§19) and stored once (on the
/// sender's node, and in G2 on the group mailboxes); every member receives the same secret inside this MLS message
/// and fetches the same ciphertext blob. Nothing is re-encrypted or re-uploaded per member, and a member removed
/// before the message cannot read the secret: it is in an epoch they hold no key for.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GroupFile {
    /// The manifest of §19 (name, type by content, sizes, plaintext and ciphertext hashes, the sender's check). Not
    /// signed separately: the group envelope's signature covers it.
    pub manifest: Manifest,
    /// The file secret (the STREAM key derives from it and the header salt, §19).
    #[serde(with = "serde_bytes")]
    pub secret: [u8; 32],
    /// True when the sender kept the original bytes (no transcoding); false for "Smaller".
    pub original: bool,
    /// A small preview for the conversation (a still of a video, a reduced photo), ≤ [`MAX_PREVIEW`] bytes. The
    /// receiver checks it in its file check sandbox like any received image before it shows anything (SPEC §10).
    #[serde(default, skip_serializing_if = "Option::is_none", with = "serde_bytes")]
    pub preview: Option<Vec<u8>>,
    /// Width and height in pixels, for photos and videos.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub dims: Option<(u32, u32)>,
    /// Duration of a video or a voice note, ms.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub duration_ms: Option<u64>,
}

impl std::fmt::Debug for GroupFile {
    // The file secret never reaches the logs.
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "GroupFile({} bytes, original: {}, secret: ..)",
            self.manifest.size, self.original
        )
    }
}

/// Why a group message or control body is refused before any cryptography.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Invalid {
    /// The type and body do not match.
    TypeMismatch,
    /// A text, name, preview or frame outside its bounds.
    Size,
    /// A counter or clock outside its bounds.
    Counter,
    /// Too many parents, or parents not in ascending order.
    Parents,
}

/// Counters and clocks are bounded like the link's (§12): `n`, `lamport` ∈ [1, 2⁶²], `ts` ≤ 2⁶³ − 1.
const MAX_COUNTER: u64 = 1 << 62;

/// The largest group clock (`lamport`) an envelope may carry (§28.4).
pub const MAX_LAMPORT: u64 = MAX_COUNTER;

/// How far past the largest clock a member has a received message's clock may go when the message names a parent the
/// member does not have (§28.4, the group clock). A parent can be missing for honest reasons that never end: it came
/// before the member joined, it is of a kind the member's node does not take, or it is still on its way. The slack
/// covers a gap of about a million messages, more than a family or team group writes in years; past it, the member
/// orders the message as if it came right after that gap, and nothing is refused. A member who forges parents gains at
/// most this much per message, so reaching [`MAX_LAMPORT`] takes 2⁴² messages.
pub const CLOCK_SLACK: u64 = 1 << 20;

/// What a member has of a received message's parents, for [`receive_clock`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ParentClocks {
    /// Every parent is here (or the message has none): the largest of their clocks, 0 when there are none.
    All(u64),
    /// At least one parent is not here.
    Missing {
        /// The largest clock of the parents that are here, 0 when none is.
        known: u64,
        /// The largest clock of any message of the group the member has, 0 when it has none.
        top: u64,
    },
}

/// The clock a member orders a received group message by (§28.4): the clock it computes itself, never the author's
/// word alone. With every parent here it is the Lamport rule, 1 + the largest parent clock (an honest author's own
/// `lamport` is exactly that). With a parent missing it is the author's `lamport`, at least 1 + the largest parent
/// clock here and at most [`CLOCK_SLACK`] past the largest clock the member has. Never above [`MAX_LAMPORT`].
pub fn receive_clock(claimed: u64, parents: ParentClocks) -> u64 {
    let clock = match parents {
        ParentClocks::All(max) => max.saturating_add(1),
        ParentClocks::Missing { known, top } => claimed
            .min(top.max(known).saturating_add(CLOCK_SLACK))
            .max(known.saturating_add(1)),
    };
    clock.min(MAX_LAMPORT)
}

/// The `lamport` of a member's own next message (§28.4): 1 + the clock of its parent (the newest message it has that
/// is not a read mark), 1 without one, and never past [`MAX_LAMPORT`], so a group whose clock reached the bound still
/// writes.
pub fn send_clock(parent: Option<u64>) -> u64 {
    parent.map_or(1, |p| p.saturating_add(1)).min(MAX_LAMPORT)
}

impl GroupEnvelopeCore {
    /// The structural checks every member makes before verifying the signature.
    pub fn check(&self) -> Result<(), Invalid> {
        match (&self.kind, &self.body) {
            (GroupMessageType::Text, GroupBody::Text(t)) => {
                if t.is_empty() || t.len() > MAX_GROUP_TEXT {
                    return Err(Invalid::Size);
                }
            }
            (GroupMessageType::File, GroupBody::File(f)) => {
                if f.preview
                    .as_ref()
                    .is_some_and(|p| p.is_empty() || p.len() > MAX_PREVIEW)
                    || f.manifest.name.is_empty()
                    || f.manifest.name.len() > MAX_FILE_NAME
                {
                    return Err(Invalid::Size);
                }
            }
            (GroupMessageType::Details, GroupBody::Details(d)) => {
                if !d.valid() {
                    return Err(Invalid::Size);
                }
            }
            (GroupMessageType::Role, GroupBody::Role(_)) => {}
            (GroupMessageType::Read, GroupBody::Read(ids)) => {
                if ids.is_empty() || ids.len() > MAX_READ_REFS {
                    return Err(Invalid::Size);
                }
                if ids.windows(2).any(|w| w[0].0 >= w[1].0) {
                    return Err(Invalid::Parents);
                }
            }
            (GroupMessageType::Call, GroupBody::Call(c)) => {
                if !c.valid() {
                    return Err(Invalid::Size);
                }
            }
            (GroupMessageType::Edit, GroupBody::Edit(e)) => {
                if !e.valid(MAX_GROUP_TEXT) {
                    return Err(Invalid::Size);
                }
            }
            (GroupMessageType::Delete, GroupBody::Delete(_)) => {}
            _ => return Err(Invalid::TypeMismatch),
        }
        if self
            .reply
            .as_ref()
            .is_some_and(|r| self.kind != GroupMessageType::Text || !r.valid())
            || match self.fwd {
                None => false,
                Some(f) => {
                    !f || !matches!(self.kind, GroupMessageType::Text | GroupMessageType::File)
                }
            }
        {
            return Err(Invalid::TypeMismatch);
        }
        if !(1..=MAX_COUNTER).contains(&self.n)
            || !(1..=MAX_COUNTER).contains(&self.lamport)
            || self.ts > i64::MAX as u64
        {
            return Err(Invalid::Counter);
        }
        if self.parents.len() > MAX_PARENTS || self.parents.windows(2).any(|w| w[0].0 >= w[1].0) {
            return Err(Invalid::Parents);
        }
        Ok(())
    }
}

impl GroupInvite {
    /// Bounds of an invitation: a name of 1…[`MAX_GROUP_NAME`] bytes without control characters.
    pub fn check(&self) -> Result<(), Invalid> {
        if !valid_group_name(&self.name) {
            return Err(Invalid::Size);
        }
        Ok(())
    }
}

/// The most members a frame handed to the sequencer may name in `relay_to` (§28.3).
pub const MAX_RELAY_TO: usize = 64;

impl GroupKeyPackage {
    /// Bounds: 1…[`MAX_KEY_PACKAGE`] bytes.
    pub fn valid(&self) -> bool {
        !self.key_package.is_empty() && self.key_package.len() <= MAX_KEY_PACKAGE
    }
}

impl GroupWelcome {
    /// Bounds: 1…[`MAX_WELCOME`] bytes.
    pub fn valid(&self) -> bool {
        !self.welcome.is_empty() && self.welcome.len() <= MAX_WELCOME
    }
}

impl GroupFrame {
    /// Bounds: a frame of 1…[`MAX_GROUP_FRAME`] bytes, at most [`MAX_RELAY_TO`] members to pass it on to.
    pub fn valid(&self) -> bool {
        !self.frame.is_empty()
            && self.frame.len() <= MAX_GROUP_FRAME
            && self.relay_to.len() <= MAX_RELAY_TO
    }
}

/// The bytes a group message signature covers (§28.4):
/// `GROUP_SIG_LABEL ‖ group_id ‖ u64be(n) ‖ u32be(len(core)) ‖ core`.
pub fn group_signed_bytes(group: &GroupId, n: u64, core: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(GROUP_SIG_LABEL.len() + 32 + 8 + 4 + core.len());
    out.extend_from_slice(GROUP_SIG_LABEL);
    out.extend_from_slice(&group.0);
    out.extend_from_slice(&n.to_be_bytes());
    out.extend_from_slice(&u32::try_from(core.len()).unwrap_or(u32::MAX).to_be_bytes());
    out.extend_from_slice(core);
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::files::{SenderCheck, Verdict};
    use crate::{from_cbor, to_cbor};

    fn core(body: GroupBody, kind: GroupMessageType) -> GroupEnvelopeCore {
        GroupEnvelopeCore {
            salt: [1; 32],
            group: GroupId([2; 32]),
            author: MemberId([3; 32]),
            parents: vec![MessageId([4; 32]), MessageId([5; 32])],
            lamport: 7,
            ts: 1_763_251_200_000,
            n: 2,
            kind,
            body,
            reply: None,
            fwd: None,
        }
    }

    fn manifest() -> Manifest {
        Manifest {
            v: 0,
            file_id: [6; 16],
            name: "beach.mov".into(),
            mime: "video/quicktime".into(),
            size: 1_000_000,
            blake3: [7; 32],
            blob: [8; 32],
            blob_size: 1_000_256,
            sender_check: SenderCheck {
                verdict: Verdict::Clean,
                findings: vec![],
            },
            created_ms: 1_763_251_200_000,
        }
    }

    #[test]
    fn text_and_file_cores_round_trip_and_check() {
        let t = core(
            GroupBody::Text("hello family".into()),
            GroupMessageType::Text,
        );
        let back: GroupEnvelopeCore = from_cbor(&to_cbor(&t).expect("enc")).expect("dec");
        assert_eq!(back, t);
        assert_eq!(t.check(), Ok(()));

        let file = GroupFile {
            manifest: manifest(),
            secret: [9; 32],
            original: true,
            preview: Some(vec![0xff; 100]),
            dims: Some((3840, 2160)),
            duration_ms: Some(12_000),
        };
        let f = core(GroupBody::File(Box::new(file)), GroupMessageType::File);
        let back: GroupEnvelopeCore = from_cbor(&to_cbor(&f).expect("enc")).expect("dec");
        assert_eq!(back, f);
        assert_eq!(f.check(), Ok(()));
        assert!(
            !format!("{f:?}").contains("9, 9"),
            "the secret stays out of Debug"
        );
    }

    /// The group clock (§28.4) against the table of PROTOCOL appendix C.1.
    #[test]
    fn group_clock_vectors_appendix_c1() {
        use ParentClocks::{All, Missing};
        let top = 1 << 62;
        let cases = [
            (1, All(0), 1),
            (8, All(7), 8),
            (top, All(7), 8),
            (3, All(7), 8),
            (top, All(top), top),
            (5_000, Missing { known: 0, top: 0 }, 5_000),
            (top, Missing { known: 0, top: 100 }, 1_048_676),
            (
                top,
                Missing {
                    known: 200,
                    top: 100,
                },
                1_048_776,
            ),
            (
                2,
                Missing {
                    known: 200,
                    top: 300,
                },
                201,
            ),
            (top, Missing { known: top, top }, top),
        ];
        for (claimed, parents, want) in cases {
            assert_eq!(
                receive_clock(claimed, parents),
                want,
                "{claimed} {parents:?}"
            );
        }
        assert_eq!(send_clock(None), 1);
        assert_eq!(send_clock(Some(7)), 8);
        assert_eq!(
            send_clock(Some(top)),
            top,
            "a group at the bound still writes"
        );
    }

    /// Everything an honest author writes keeps its own clock at a member that has the same parents, whatever the
    /// author's node (an older one takes 1 + its newest clock, as [`send_clock`] does below the bound), and two
    /// messages written at once on the same parents get the same clock.
    #[test]
    fn an_honest_clock_is_kept() {
        for parent in [0, 1, 41, CLOCK_SLACK, MAX_LAMPORT - 1, MAX_LAMPORT] {
            let own = send_clock((parent > 0).then_some(parent));
            assert_eq!(
                receive_clock(own, ParentClocks::All(parent)),
                own,
                "{parent}"
            );
            assert!(own <= MAX_LAMPORT);
        }
    }

    #[test]
    fn bounds_are_refused() {
        let mut c = core(GroupBody::Text(String::new()), GroupMessageType::Text);
        assert_eq!(c.check(), Err(Invalid::Size));
        c.body = GroupBody::Text("x".repeat(MAX_GROUP_TEXT + 1));
        assert_eq!(c.check(), Err(Invalid::Size));
        c.body = GroupBody::Text("ok".into());
        c.kind = GroupMessageType::File;
        assert_eq!(c.check(), Err(Invalid::TypeMismatch));
        c.kind = GroupMessageType::Text;
        c.n = 0;
        assert_eq!(c.check(), Err(Invalid::Counter));
        c.n = 1;
        c.parents = vec![MessageId([5; 32]), MessageId([4; 32])];
        assert_eq!(c.check(), Err(Invalid::Parents));
        let bad = GroupInvite {
            group: GroupId([0; 32]),
            name: "a\u{7}".into(),
            suite: 3,
            members: 1,
            by_link: false,
        };
        assert_eq!(bad.check(), Err(Invalid::Size));
    }

    #[test]
    fn unknown_fields_are_refused() {
        let frame = GroupFrame {
            group: GroupId([1; 32]),
            frame: vec![1, 2, 3],
            relay_to: vec![],
        };
        let mut v: ciborium::Value = ciborium::Value::serialized(&frame).expect("value");
        if let ciborium::Value::Map(m) = &mut v {
            m.push((
                ciborium::Value::Text("extra".into()),
                ciborium::Value::Bool(true),
            ));
        }
        let mut bytes = Vec::new();
        ciborium::into_writer(&v, &mut bytes).expect("enc");
        assert!(from_cbor::<GroupFrame>(&bytes).is_err());
    }

    #[test]
    fn role_and_read_round_trip_and_are_bounded() {
        let r = core(
            GroupBody::Role(GroupRole {
                member: MemberId([3; 32]),
                role: MemberRole::Admin,
            }),
            GroupMessageType::Role,
        );
        let back: GroupEnvelopeCore = from_cbor(&to_cbor(&r).expect("enc")).expect("dec");
        assert_eq!(back, r);
        assert_eq!(r.check(), Ok(()));
        let v: ciborium::Value = ciborium::Value::serialized(&r.body).expect("value");
        let shown = format!("{v:?}");
        assert!(
            shown.contains("\"role\"") && shown.contains("\"admin\""),
            "{shown}"
        );

        let ids = |n: u8| (1..=n).map(|i| MessageId([i; 32])).collect::<Vec<_>>();
        let mut c = core(GroupBody::Read(ids(3)), GroupMessageType::Read);
        let back: GroupEnvelopeCore = from_cbor(&to_cbor(&c).expect("enc")).expect("dec");
        assert_eq!(back, c);
        assert_eq!(c.check(), Ok(()));
        c.body = GroupBody::Read(Vec::new());
        assert_eq!(c.check(), Err(Invalid::Size));
        c.body = GroupBody::Read(ids(MAX_READ_REFS as u8 + 1));
        assert_eq!(c.check(), Err(Invalid::Size));
        c.body = GroupBody::Read(vec![MessageId([2; 32]), MessageId([1; 32])]);
        assert_eq!(c.check(), Err(Invalid::Parents));
        c.body = GroupBody::Read(vec![MessageId([2; 32]), MessageId([2; 32])]);
        assert_eq!(c.check(), Err(Invalid::Parents));
        c.kind = GroupMessageType::Role;
        assert_eq!(c.check(), Err(Invalid::TypeMismatch));
    }

    #[test]
    fn details_round_trip_and_are_bounded() {
        use crate::picture::PicturePhoto;
        let d = |name: Option<&str>, photo: Option<usize>, removed: bool| GroupDetails {
            name: name.map(str::to_string),
            photo: photo.map(|n| PicturePhoto {
                mime: "image/jpeg".into(),
                data: vec![0xff; n],
            }),
            photo_removed: removed,
        };
        let c = core(
            GroupBody::Details(Box::new(d(Some("Family"), Some(100), false))),
            GroupMessageType::Details,
        );
        let back: GroupEnvelopeCore = from_cbor(&to_cbor(&c).expect("enc")).expect("dec");
        assert_eq!(back, c);
        assert_eq!(c.check(), Ok(()));
        let v: ciborium::Value = from_cbor(&to_cbor(&c).expect("enc")).expect("value");
        let kind = v
            .as_map()
            .expect("map")
            .iter()
            .find(|(k, _)| k.as_text() == Some("type"))
            .and_then(|(_, v)| v.as_text().map(str::to_string));
        assert_eq!(kind.as_deref(), Some("details"));
        for bad in [
            d(None, None, false),
            d(Some(""), None, false),
            d(Some("a\u{1b}b"), None, false),
            d(None, Some(MAX_GROUP_PHOTO + 1), false),
            d(None, Some(10), true),
        ] {
            assert!(!bad.valid(), "{bad:?}");
        }
        assert!(d(None, None, true).valid());
        assert!(!format!("{:?}", d(Some("Secret plans"), None, false)).contains("Secret"));
    }

    #[test]
    fn group_items_are_bounded() {
        let frame = GroupFrame {
            group: GroupId([1; 32]),
            frame: vec![1, 2, 3],
            relay_to: vec![],
        };
        let item = |seq, from, frame: Option<GroupFrame>| GroupItem {
            seq,
            from,
            frame,
            ack: 0,
            want: None,
        };
        assert!(item(3, 1, Some(frame.clone())).valid());
        assert!(item(0, 0, None).valid());
        assert!(
            !item(0, 0, Some(frame.clone())).valid(),
            "a frame needs a number"
        );
        assert!(!item(2, 0, None).valid(), "a number needs a frame");
        assert!(!item(2, 3, Some(frame.clone())).valid(), "from beyond seq");
        let back: GroupItem =
            from_cbor(&to_cbor(&item(3, 1, Some(frame))).expect("enc")).expect("dec");
        assert_eq!(back.seq, 3);
        // A bare acknowledgement is three small numbers
        let ack = GroupItem {
            ack: 9,
            ..item(0, 0, None)
        };
        assert!(to_cbor(&ack).expect("enc").len() < 24);
    }

    #[test]
    fn signed_bytes_layout() {
        let b = group_signed_bytes(&GroupId([0x33; 32]), 2, b"core");
        assert_eq!(&b[..GROUP_SIG_LABEL.len()], GROUP_SIG_LABEL);
        let rest = &b[GROUP_SIG_LABEL.len()..];
        assert_eq!(&rest[..32], &[0x33; 32]);
        assert_eq!(&rest[32..40], &2u64.to_be_bytes());
        assert_eq!(&rest[40..44], &4u32.to_be_bytes());
        assert_eq!(&rest[44..], b"core");
    }
}
