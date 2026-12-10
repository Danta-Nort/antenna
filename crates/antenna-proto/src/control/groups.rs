// SPDX-License-Identifier: Apache-2.0
//! Group conversations (x-control/8, `docs/CONTROL.md` §40, `docs/PROTOCOL.md` §28, D-153…D-156; experimental): the
//! owner's commands `group_create`, `group_invite`, `group_accept`, `group_decline`, `group_send`, `group_send_file`,
//! `group_remove`, `group_leave`, `group_list`, `group_messages`, `group_rename`, `group_photo` (D-175),
//! `group_message_status` (D-191), `group_call_keys` (D-202), the group calls `group_call_start`, `group_call_join`,
//! `group_call_leave`, `group_calls`, `group_call_sfu` (D-210), their replies and the `group` event.
//!
//! All of them live in [`super::Request`] only: group messages reach no agent in this stage (PROTOCOL §28.6), so no
//! agent request, MCP tool or agent CLI command touches groups. A group is named by its ID in hex (64 characters) or a
//! unique prefix of at least 8.

use serde::{Deserialize, Serialize};

/// `group_create`: a new group with this node as its only member and its sequencer.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GroupCreate {
    /// The group's name: 1…128 bytes without control characters.
    pub name: String,
}

/// One group, by ID (`group_accept`, `group_decline`, `group_leave`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GroupRef {
    /// Group ID (hex) or a unique prefix of at least 8 characters.
    pub group: String,
}

/// `group_invite`: the sequencer invites one of its contacts (D-155).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GroupInviteReq {
    /// Group ID or prefix.
    pub group: String,
    /// The contact (label or link ID prefix), whose node announced `groups/0`.
    pub contact: String,
}

/// `group_send`: a text to the group.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GroupSend {
    /// Group ID or prefix.
    pub group: String,
    /// The text: 1…65536 bytes.
    pub text: String,
    /// The message of this group it answers (v9 addition, CONTROL §49, D-215): hex ID.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reply_to: Option<String>,
}

/// `group_send_file`: a file, photo or video to the group (PROTOCOL §28.5, D-172): checked and encrypted once, the same
/// ciphertext served to every member, the secret only inside MLS.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GroupSendFile {
    /// Group ID or prefix.
    pub group: String,
    /// The file: an absolute path, a regular file.
    pub path: String,
    /// The name the members see (default: the file's own name).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    /// `true` (the default): the bytes are the original, nothing transcoded (D-159); `false`: the sender made it
    /// smaller. Carried to the members as is; the daemon never transcodes.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub original: Option<bool>,
    /// A photo's or video's width as shown, 1…65,536 (with `height`), as `file_media` takes it (D-165).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub width: Option<u32>,
    /// Its height as shown.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub height: Option<u32>,
    /// A video's length, ms.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub duration_ms: Option<u64>,
    /// A poster, a JPEG of at most 32 KiB, base64 (needs `width` and `height`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub poster_base64: Option<String>,
    /// Set by the daemon's own `forward` (CONTROL §49), never read from a client: the message is marked forwarded.
    #[serde(skip)]
    pub forwarded: bool,
}

/// `group_remove`: the sequencer removes a member.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GroupRemove {
    /// Group ID or prefix.
    pub group: String,
    /// The member: a contact (label or link ID prefix) bound to a member, or a member ID (hex) or its unique prefix.
    pub member: String,
}

/// `group_rename`: the admin gives the group a new name (D-175).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GroupRename {
    /// Group ID or prefix.
    pub group: String,
    /// The new name: 1…128 bytes without control characters.
    pub name: String,
}

/// `group_photo`: the admin sets the group's photo from a file, or removes it (D-175). Exactly one of the two.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GroupPhoto {
    /// Group ID or prefix.
    pub group: String,
    /// An image file (absolute path): checked in the sandbox, and only a JPEG rebuilt from its pixels goes out, as for
    /// `picture_set`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
    /// Remove the photo (initials again).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub remove: bool,
}

/// `group_messages`: the latest messages of a group.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GroupMessagesReq {
    /// Group ID or prefix.
    pub group: String,
    /// How many (default 50, at most 1000).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub limit: Option<u32>,
}

/// `group_message_status`: who has one of this node's messages (addition, D-191).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GroupMessageStatusReq {
    /// Group ID or prefix.
    pub group: String,
    /// The message: its ID (hex) or a unique prefix of at least 8 characters among this node's own messages in the
    /// group. Absent: this node's latest text or file there.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub id: Option<String>,
}

/// `group_admin`: an admin makes a member an admin or takes it back (addition, D-197).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GroupAdminReq {
    /// Group ID or prefix.
    pub group: String,
    /// A contact bound to a member, or a member ID (hex, a unique prefix of 8+).
    pub member: String,
    /// True: make an admin; false: take it back.
    pub admin: bool,
}

/// `group_set`: the owner mutes or blocks a group (addition, D-197). At least one field.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GroupSetReq {
    /// Group ID or prefix.
    pub group: String,
    /// The owner's wish for notifications.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub muted: Option<bool>,
    /// True: leave or decline it and refuse its invitations from now on (it also mutes); false: lift that.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub blocked: Option<bool>,
}

/// `group_read`: the opened group chat shows the members' messages up to `id` (addition, D-198).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GroupReadReq {
    /// Group ID or prefix.
    pub group: String,
    /// The newest message shown (hex, the full ID).
    pub id: String,
}

/// One member's delivery mark of one of this node's messages (addition, D-191).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GroupRecipientView {
    /// The member (hex).
    pub member_id: String,
    /// The contact this node has a link with for that member, if any.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub contact: Option<String>,
    /// That contact's link (hex), for its picture.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub link_id: Option<String>,
    /// `read` (addition, D-198: the member's signed read mark; it has it too), `delivered` (the member's node has it:
    /// its own acknowledgement, or its signed message that names this one), `with_admin` (the admin has it and passes
    /// it on: this node has no link with the member), `sending`; the vocabulary may grow.
    pub state: String,
    /// When this node learned it was delivered, ms of this node's clock.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub at: Option<u64>,
    /// When this node learned the member read it, ms of this node's clock (addition, D-198).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub read_at: Option<u64>,
    /// The member orders membership changes (the admin).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub sequencer: bool,
}

/// `group_message_status` (addition, D-191): the members the message went to who are still in the group, each with
/// its mark. A member added since never got it and is not listed; a member removed since is not counted.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GroupMessageStatus {
    /// Group ID (hex).
    pub group_id: String,
    /// The message (hex).
    pub id: String,
    /// How many of `members` have it.
    pub delivered_to: u32,
    /// How many members are counted.
    pub recipients: u32,
    /// How many of `members` read it (addition, D-198).
    #[serde(default)]
    pub read_by: u32,
    /// The members, in the group's order.
    pub members: Vec<GroupRecipientView>,
}

/// The delivery count of one of this node's messages (addition, D-191): in a message of `group_messages` and in the
/// `group` event `delivery`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GroupDeliveryView {
    /// The message (hex).
    pub id: String,
    /// How many of the counted members have it.
    pub delivered_to: u32,
    /// How many members are counted.
    pub recipients: u32,
    /// How many of the counted members read it (addition, D-198).
    #[serde(default)]
    pub read_by: u32,
}

/// A member as this node knows it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GroupMemberView {
    /// Member ID (hex): 32 random bytes per node per group, not linked to any link key.
    pub member_id: String,
    /// The contact this node has a link with for that member, if any.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub contact: Option<String>,
    /// That contact's link (hex), for its picture (addition).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub link_id: Option<String>,
    /// This node.
    pub you: bool,
    /// The member orders membership changes (D-154).
    pub sequencer: bool,
    /// The member is an admin (addition, D-197): the sequencer, or a member an admin made one.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub admin: bool,
    /// The member created the group (addition, D-197).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub creator: bool,
}

/// A group: the reply to `group_create`, `group_invite`, `group_accept`, `group_decline`, `group_remove`,
/// `group_leave`, and an entry of `group_list`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GroupView {
    /// Group ID (hex).
    pub group_id: String,
    /// Its name (from the inviter for a group this node joined: contact data).
    pub name: String,
    /// `invited` (waiting for the owner), `joining` (accepted, the Welcome has not come), `member`, `left` (left or
    /// removed: read-only history), `declined`.
    pub status: String,
    /// The contact who invited this node, for an invitation.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub invited_by: Option<String>,
    /// The current epoch (0 before joining).
    pub epoch: u64,
    /// This node orders membership changes.
    pub sequencer: bool,
    /// Members in the current epoch (empty before joining).
    pub members: Vec<GroupMemberView>,
    /// Frames that came before what they depend on and wait (PROTOCOL §28.3).
    #[serde(default, skip_serializing_if = "is_zero")]
    pub held: u32,
    /// This node's frames of the group that members' nodes have not acknowledged yet, over all member links (addition,
    /// PROTOCOL §28.7, D-177).
    #[serde(default, skip_serializing_if = "is_zero")]
    pub waiting: u32,
    /// Of those, the ones with a copy in the contact's mailbox (addition, D-177).
    #[serde(default, skip_serializing_if = "is_zero")]
    pub in_mailbox: u32,
    /// The group's photo as `picture_photo` serves it (addition, D-175): the id of the JPEG this node rebuilt after
    /// its check, or made from its owner's file; absent while there is none, it waits for the check, or it was
    /// refused.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub photo: Option<String>,
    /// This node is an admin of the group (addition, D-197).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub admin: bool,
    /// The owner muted the group (addition, D-197).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub muted: bool,
    /// The owner blocked the group (addition, D-197).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub blocked: bool,
    /// Other contacts whose invitations claimed this group's ID (addition, GROUPS.md §6): never opened; for an
    /// invitation, the owner sees them before joining. Contact data.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub also_invited_by: Vec<String>,
    /// A pending invitation that came as the group of a link this node opened (addition, D-197 as amended 2026-12-07):
    /// the window asks "Join group X?" at once, with the name and `invited_members`. It never joins by itself.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub by_link: bool,
    /// The member count a pending invitation states (addition; the inviter's word, contact data), absent otherwise.
    #[serde(default, skip_serializing_if = "is_zero")]
    pub invited_members: u32,
}

fn is_zero(n: &u32) -> bool {
    *n == 0
}

/// A group message.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GroupMessageView {
    /// Message ID (hex).
    pub id: String,
    /// The author's member ID (hex).
    pub author: String,
    /// The contact this node has a link with for the author, if any.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub contact: Option<String>,
    /// That contact's link (hex), for its picture (addition).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub link_id: Option<String>,
    /// This node wrote it.
    pub own: bool,
    /// The author's clock, ms; this node's clock for a system line.
    pub ts: u64,
    /// `text`, `file`, or `event` (addition: a system line, see `event`); the vocabulary may grow.
    pub kind: String,
    /// The text, for a text.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub text: Option<String>,
    /// The file's name as the sender gave it, for a file.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub file_name: Option<String>,
    /// The file, for a file (D-172).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub file: Option<GroupFileView>,
    /// The system line, for `kind = "event"` (addition). `author` is then the member it happened to.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub event: Option<GroupLineView>,
    /// For this node's own text or file: how many of the members it went to have it (addition, D-191);
    /// `group_message_status` lists them.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub delivery: Option<GroupDeliveryView>,
    /// The message this one answers (addition, CONTROL §49, D-215).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reply: Option<super::ReplyView>,
    /// Forwarded (addition): never who wrote the original.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub forwarded: bool,
    /// When its author last edited it (addition), Unix ms; `text` is the newest version.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub edited_ms: Option<u64>,
    /// Its author deleted it for everyone (addition): no text and no file.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub deleted: bool,
}

/// A system line of a group (addition): what happened to its membership, as this node saw it. Written by each node
/// from the MLS commits it applied, never sent.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GroupLineView {
    /// `created`, `added`, `joined`, `removed`, `left`; `renamed`, `photo` and `photo_removed` (additions, D-175: the
    /// member is the admin who did it); the vocabulary may grow.
    pub change: String,
    /// The member it happened to (hex).
    pub member: String,
    /// The contact this node has a link with for that member, if any.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub contact: Option<String>,
    /// That contact's link (hex).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub link_id: Option<String>,
    /// The member is this node.
    pub you: bool,
    /// Who did it (hex): the sequencer for `added`, `removed` and `joined`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub by: Option<String>,
    /// The contact for `by`, if any.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub by_contact: Option<String>,
    /// `by` is this node.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub by_you: bool,
    /// The new name, for `renamed` (addition, D-175).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
}

/// A file in a group message (D-172). Its record on this node is an ordinary received file (`files`, the `file`
/// event, `file_accept`, `file_poster`) with this `id`, kept under `link_id`; its `message_id` is the group message's.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GroupFileView {
    /// The file's ID (hex), as in `files`.
    pub id: String,
    /// Size of the content.
    pub size: u64,
    /// The type the sender's check found (the receiver's own check decides).
    pub sender_mime: String,
    /// The sender kept the original bytes (D-159).
    pub original: bool,
    /// Width as shown, for a photo or video.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub width: Option<u32>,
    /// Height as shown.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub height: Option<u32>,
    /// A video's length, ms.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub duration_ms: Option<u64>,
    /// The link whose file record holds it on this node (the author's); absent for this node's own file, and for a file
    /// whose author is not this node's contact, which it does not receive (D-224; before it, the sequencer's link).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub link_id: Option<String>,
}

impl std::fmt::Debug for GroupMessageView {
    // Texts and file names never reach the logs (SPEC §13).
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "GroupMessageView({}, {})", self.id, self.kind)
    }
}

/// `group_messages`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GroupMessagesReply {
    /// Group ID (hex).
    pub group_id: String,
    /// Oldest first.
    pub messages: Vec<GroupMessageView>,
}

/// `group_send`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GroupSent {
    /// Group ID (hex).
    pub group_id: String,
    /// The new message's ID (hex).
    pub id: String,
    /// The file's ID (hex), for `group_send_file`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub file_id: Option<String>,
}

/// Event `group` (x-control/8, owner only): something changed in a group. The window reads `group_list` or
/// `group_messages` again; `message` comes with `change = "message"`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GroupEventBody {
    /// Group ID (hex).
    pub group_id: String,
    /// `invited`, `declined` (an invitee said no), `joined`, `message`, `members`, `left` (this node is out),
    /// `details` (addition, D-175: the name or photo changed, or a photo passed this node's check), `delivery`
    /// (addition, D-191: more members have one of this node's messages; see `delivery`); the vocabulary may grow.
    pub change: String,
    /// The new message.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub message: Option<GroupMessageView>,
    /// The message's new count, with `change = "delivery"` (addition, D-191).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub delivery: Option<GroupDeliveryView>,
    /// The group's new MLS epoch, with `change = "epoch"` (addition, D-202): every call key of the group changed, and a
    /// running group call reads `group_call_keys` again.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub epoch: Option<u64>,
    /// The group call a step changed, with `change = "call"` (addition, D-210).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub call: Option<GroupCallView>,
    /// The step, with `change = "call"` (addition, D-210).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub call_step: Option<GroupCallStepView>,
}

/// `group_call_keys` (addition, D-202): the public part of a group's call keys for the current epoch. The key itself
/// never crosses the control socket.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GroupCallKeysReq {
    /// Group ID (hex) or a unique prefix of at least 8 characters.
    pub group: String,
    /// The SFrame cipher suite (RFC 9605 §8.1 code point); absent: `AES_128_GCM_SHA256_128` (4).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub suite: Option<u16>,
}

/// One member in [`GroupCallKeys`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GroupCallMember {
    /// Member ID (hex).
    pub member_id: String,
    /// The contact bound to the member on this node, when there is one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub contact: Option<String>,
    /// That contact's link (hex).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub link_id: Option<String>,
    /// This node.
    pub you: bool,
    /// The member's MLS leaf index.
    pub index: u32,
    /// The member's SFrame KID with context 0 in this epoch (RFC 9605 §5.2).
    pub kid: u64,
}

/// Reply `group_call_keys` (addition, D-202).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GroupCallKeys {
    /// Group ID (hex).
    pub group_id: String,
    /// The MLS epoch the keys belong to.
    pub epoch: u64,
    /// The SFrame cipher suite the key is for.
    pub suite: u16,
    /// `E` of RFC 9605 §5.2: the epoch's low bits in a KID.
    pub epoch_bits: u32,
    /// `S`: the bits of the leaf index in a KID this epoch.
    pub index_bits: u32,
    /// A short check value of the SFrame base key (hex, 8 bytes): equal on two nodes exactly when they hold the same
    /// key. Not the key.
    pub fingerprint: String,
    /// The members of the epoch in leaf order, this node included.
    pub members: Vec<GroupCallMember>,
}

/// `group_call_start` (addition, D-210): this node starts a call of the group on its SFU.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GroupCallStartReq {
    /// Group ID (hex) or a unique prefix of at least 8 characters.
    pub group: String,
    /// A video call.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub video: bool,
}

/// One call of a group (`group_call_join`, `group_call_leave`; addition, D-210).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GroupCallRef {
    /// Group ID (hex) or a unique prefix of at least 8 characters.
    pub group: String,
    /// The call's ID (32 hex characters).
    pub call: String,
}

/// `group_call_sfu` (addition, D-210): the owner sets this node's SFU for group calls (its URL and the API key and
/// secret it mints join tokens with), removes it, or with nothing given asks whether one is set. None of the three is
/// ever returned.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GroupCallSfuReq {
    /// The SFU's `wss://` URL.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub url: Option<String>,
    /// Its API key.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub key: Option<String>,
    /// Its API secret.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub secret: Option<String>,
    /// Remove the SFU.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub remove: bool,
}

impl std::fmt::Debug for GroupCallSfuReq {
    // The secret never reaches the logs.
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "GroupCallSfuReq(url: {:?}, key: {}, secret: {}, remove: {})",
            self.url,
            self.key.is_some(),
            self.secret.is_some(),
            self.remove
        )
    }
}

/// Reply `group_call_sfu` (addition, D-210): whether this node has an SFU for group calls. Nothing else: the URL, key
/// and secret stay in the node (the window shows group calls only when this is true).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct GroupCallSfu {
    /// An SFU is set.
    pub sfu: bool,
}

/// One participant of a group call (addition, D-210).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GroupCallParticipant {
    /// Member ID (hex).
    pub member_id: String,
    /// The contact bound to the member on this node, when there is one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub contact: Option<String>,
    /// That contact's link (hex).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub link_id: Option<String>,
    /// This node.
    pub you: bool,
    /// Its SFU identity for this join: the SFU's tracks of this participant carry it.
    pub sid: String,
    /// Its KID context for this join (RFC 9605 §5.2): its frames are encrypted under its KID with this context.
    pub ctx: u64,
    /// Its MLS leaf index in the current epoch; absent when this node holds no epoch of the group.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub index: Option<u32>,
    /// When it joined (Unix ms, the author's clock).
    pub joined_at: u64,
}

/// A group call (addition, D-210).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GroupCallView {
    /// Group ID (hex).
    pub group_id: String,
    /// The call's ID (hex).
    pub call_id: String,
    /// Who started it (member ID, hex); absent while its start has not arrived.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub started_by: Option<String>,
    /// When it started (Unix ms, the starter's clock).
    pub started_at: u64,
    /// A video call.
    pub video: bool,
    /// The SFU of the call; absent while its start has not arrived.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sfu: Option<String>,
    /// The SFU room: the call's ID.
    pub room: String,
    /// Someone is in it.
    pub running: bool,
    /// Who is in it, in the order they came.
    pub participants: Vec<GroupCallParticipant>,
}

/// The step of a `group` event `call` (addition, D-210).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GroupCallStepView {
    /// `start`, `join` or `leave`.
    pub step: String,
    /// Whose step (member ID, hex).
    pub member_id: String,
    /// The contact bound to the member on this node, when there is one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub contact: Option<String>,
    /// This node's own step.
    pub you: bool,
}

/// Reply `group_call` (addition, D-210) to `group_call_start` and `group_call_join`: what this device needs to connect
/// to the SFU. The token is a bearer credential for this room and this identity only, for a short time; it never
/// reaches the logs.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GroupCallJoined {
    /// The call as it is now, this node in it.
    pub call: GroupCallView,
    /// This device's SFU identity for this join.
    pub identity: String,
    /// This device's KID context for this join: it encrypts its frames only under its own KID with it.
    pub ctx: u64,
    /// The SFU join token (a JWT) for the room and the identity.
    pub token: String,
    /// When the token stops being accepted for a new connection (Unix s); the SFU renews it during the call.
    pub token_expires: u64,
    /// TURN relays this device may use to reach the SFU when UDP is blocked (tickets minted from its own relay grants
    /// and those contacts at level 3+ shared with it for any call, as `call_servers` gives them); empty without one.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub ice_servers: Vec<crate::call::RelayTicket>,
}

impl std::fmt::Debug for GroupCallJoined {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "GroupCallJoined({}, ctx {}, token: {} bytes)",
            self.call.call_id,
            self.ctx,
            self.token.len()
        )
    }
}

/// Reply `group_calls` (addition, D-210).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GroupCallsReply {
    /// Group ID (hex).
    pub group_id: String,
    /// The group's calls with a step in the last 3 hours, oldest start first; ended ones with `running: false`.
    pub calls: Vec<GroupCallView>,
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::control::Request;

    #[test]
    fn group_call_requests_parse_strictly_and_hide_secrets() {
        assert_eq!(
            serde_json::from_str::<Request>(
                r#"{"cmd":"group_call_start","group":"0011aabb","video":true}"#
            )
            .expect("parse"),
            Request::GroupCallStart(GroupCallStartReq {
                group: "0011aabb".into(),
                video: true
            })
        );
        let j: Request =
            serde_json::from_str(r#"{"cmd":"group_call_join","group":"0011aabb","call":"ab"}"#)
                .expect("parse");
        assert_eq!(j.name(), "group_call_join");
        assert!(
            serde_json::from_str::<Request>(
                r#"{"cmd":"group_call_leave","group":"a","call":"b","sid":"c"}"#
            )
            .is_err()
        );
        let s = GroupCallSfuReq {
            url: Some("wss://sfu.example.com".into()),
            key: Some("APIkey".into()),
            secret: Some("very-secret-value".into()),
            remove: false,
        };
        assert!(!format!("{s:?}").contains("very-secret-value"));
        let joined = GroupCallJoined {
            call: GroupCallView {
                group_id: "00".into(),
                call_id: "ab".into(),
                started_by: None,
                started_at: 0,
                video: false,
                sfu: None,
                room: "ab".into(),
                running: true,
                participants: Vec::new(),
            },
            identity: "0123456789abcdef".into(),
            ctx: 7,
            token: "eyJhbGciOiJIUzI1NiJ9.secret.sig".into(),
            token_expires: 1,
            ice_servers: Vec::new(),
        };
        assert!(!format!("{joined:?}").contains("secret"));
    }

    #[test]
    fn group_requests_are_tagged_like_the_others() {
        let r: Request =
            serde_json::from_str(r#"{"cmd":"group_send","group":"0011aabb","text":"hi"}"#)
                .expect("parse");
        assert_eq!(
            r,
            Request::GroupSend(GroupSend {
                group: "0011aabb".into(),
                text: "hi".into(),
                reply_to: None,
            })
        );
        assert_eq!(r.name(), "group_send");
        let r: Request = serde_json::from_str(r#"{"cmd":"group_list"}"#).expect("parse");
        assert_eq!(r.name(), "group_list");
        assert!(
            serde_json::from_str::<Request>(r#"{"cmd":"group_send","group":"a","text":"b","x":1}"#)
                .is_err(),
            "unknown fields are refused"
        );
    }

    #[test]
    fn delivery_marks_are_additions_an_older_reader_skips() {
        let r: Request =
            serde_json::from_str(r#"{"cmd":"group_message_status","group":"0011aabb"}"#)
                .expect("parse");
        assert_eq!(r.name(), "group_message_status");
        assert_eq!(
            r,
            Request::GroupMessageStatus(GroupMessageStatusReq {
                group: "0011aabb".into(),
                id: None
            })
        );
        // A message without marks serializes as before; an event without a count too
        let m = GroupMessageView {
            id: "00".into(),
            author: "11".into(),
            contact: None,
            link_id: None,
            own: true,
            ts: 1,
            kind: "text".into(),
            text: Some("x".into()),
            file_name: None,
            file: None,
            event: None,
            delivery: None,
            reply: None,
            forwarded: false,
            edited_ms: None,
            deleted: false,
        };
        let j = serde_json::to_value(&m).expect("json");
        assert!(j.get("delivery").is_none());
        let e = GroupEventBody {
            group_id: "00".into(),
            change: "delivery".into(),
            message: None,
            delivery: Some(GroupDeliveryView {
                read_by: 0,
                id: "00".into(),
                delivered_to: 2,
                recipients: 3,
            }),
            epoch: None,
            call: None,
            call_step: None,
        };
        let j = serde_json::to_value(&e).expect("json");
        assert_eq!(j["delivery"]["delivered_to"], 2);
        assert_eq!(j["delivery"]["recipients"], 3);
        assert!(j.get("epoch").is_none());
    }

    #[test]
    fn group_call_keys_parses_strictly() {
        assert_eq!(
            serde_json::from_str::<Request>(r#"{"cmd":"group_call_keys","group":"0011aabb"}"#)
                .expect("parse"),
            Request::GroupCallKeys(GroupCallKeysReq {
                group: "0011aabb".into(),
                suite: None
            })
        );
        assert!(
            serde_json::from_str::<Request>(r#"{"cmd":"group_call_keys","group":"a","key":"b"}"#)
                .is_err()
        );
        let e = GroupEventBody {
            group_id: "00".into(),
            change: "epoch".into(),
            message: None,
            delivery: None,
            epoch: Some(7),
            call: None,
            call_step: None,
        };
        assert_eq!(serde_json::to_value(&e).expect("json")["epoch"], 7);
    }
}
