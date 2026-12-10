// SPDX-License-Identifier: Apache-2.0
//! Adding contacts on the control socket (`x-control/9`, `docs/CONTROL.md` §41, D-171; experimental): message
//! requests, pending contacts, verification after the fact, usernames.

use serde::{Deserialize, Serialize};

/// A message request waiting for the owner (`requests`, the `contact_request` event). No message text.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RequestInfo {
    /// ID for `request_open`, `request_accept`, `request_decline`, `request_block` (the first 16 hex digits of the
    /// link ID).
    pub id: String,
    /// The local label of the link.
    pub contact: String,
    /// The name the sender gave (0…64 characters; may be empty until its request frame arrives).
    pub name: String,
    /// The sender's `@name`, only when it proved it against the directory (CONTACTS §6.3).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub username: Option<String>,
    /// How the sender came: `link` or `username`.
    pub via: String,
    /// When the request was made, Unix ms.
    pub created_ms: u64,
    /// Messages kept (at most 3).
    pub messages: u64,
    /// The group the sender asked to join, when it came through a group's link (addition, D-197).
    /// Boxed: `RequestInfo` is carried in `Event`, whose size every subscription's future pays (a debug daemon
    /// overflowed its stack when this field was inline).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub group: Option<Box<RequestGroup>>,
    /// The name the sender gave is the name one of this node's contacts shows (the owner's label for it or its own
    /// name, without case or the spaces at either end): the window says the sender is not that contact (CONTACTS §6.4
    /// as amended 2026-12-05). Absent when not.
    #[serde(default, skip_serializing_if = "crate::control::is_false")]
    pub name_like_contact: bool,
}

/// The group a message request asks to join (addition, D-197).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RequestGroup {
    /// Group ID (hex).
    pub group_id: String,
    /// Its name.
    pub name: String,
}

/// A pending contact: a join that could not reach the inviter yet and keeps trying (CONTACTS §4.1).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PendingInfo {
    /// ID (`pairing_cancel` takes it).
    pub id: String,
    /// The label the contact will get.
    pub contact: String,
    /// The level chosen for it.
    pub trust: u8,
    /// Made, Unix ms.
    pub created_ms: u64,
    /// Next try, Unix ms.
    pub next_ms: u64,
    /// Gives up at, Unix ms.
    pub expires_ms: u64,
    /// Messages written to it that wait.
    pub waiting: u64,
}

/// `verify_code`: what the two people compare (CONTACTS §5).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct VerifyInfo {
    /// The contact's label.
    pub contact: String,
    /// The link's keys are verified on this side.
    pub verified: bool,
    /// How the link was made.
    pub via: String,
    /// The security code, 6 digits (pairing v2 links; v1 links were verified when added and show none).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sas: Option<String>,
    /// The same code as animals.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sas_emoji: Option<String>,
    /// The verify QR, `antenna://verify#<base64url(VQ)>` (v2 links only).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub qr: Option<String>,
}

/// The owner's `@name` (`username_get` and the other `username_*` requests).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
pub struct UsernameInfo {
    /// The name as typed (shown), or none.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    /// `shown` (published), `hidden` (kept here, not in the directory), `none` (no name; after a removal the old one
    /// is held for this key until `held_until_ms`).
    pub state: String,
    /// While `held` (or after a removal): when the hold ends, Unix ms.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub held_until_ms: Option<u64>,
    /// The directory the name is published in.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub directory: Option<String>,
    /// `shown`, but the directory has not confirmed the current record yet (v9 addition): kept here, published again
    /// by the node with backoff and on `username_set`. Absent means confirmed (or not shown).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub pending: bool,
    /// Whether the owner's name and picture are shown, with the `@name`, to anyone who looks it up (a v9 addition,
    /// D-207; `username_profile`). Absent from an older daemon, which publishes no profile.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub profile_shared: Option<bool>,
}

/// Who an `@name` is before adding them (`username_lookup`, CONTROL §41, D-204). Someone not here yet comes with what
/// their directory profile says (D-207), when they publish one and the directory serves it: their own word, display
/// only.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
pub struct UsernameLookupInfo {
    /// The name in canonical form (lower case, no `@`).
    pub username: String,
    /// Someone has it: the directory answered a record that checks out, or the person is already here (`link_id`,
    /// `pending`), or it is this node's own (`own`).
    pub found: bool,
    /// The person is already a contact here by this proven `@name` (D-193: an ordinary contact or this node's own
    /// unanswered add); adding them gives this link back. The directory is not asked then.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub link_id: Option<String>,
    /// This node's pending add of the person (`pending_cancel` takes it); adding them gives it back.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pending: Option<String>,
    /// The name is this node's own.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub own: bool,
    /// The name the person gives themselves in their directory profile (a D-207 addition; 1…64 bytes, D-185's rules).
    /// Only for someone not here yet.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub display: Option<String>,
    /// `person` or `agent`, from the directory profile (a D-207 addition): the profile's own word.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub kind: Option<String>,
    /// A drawn picture by id (`set1/fox`) from the directory profile (a D-207 addition); the window draws it only when
    /// its catalog has it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub drawn: Option<String>,
    /// The profile's photo as this daemon made it again from its pixels, a JPEG, base64 (a D-207 addition; never the
    /// bytes the directory served). Absent when the profile has none or the check refused it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub picture_base64: Option<String>,
}

impl std::fmt::Debug for UsernameLookupInfo {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("UsernameLookupInfo")
            .field("found", &self.found)
            .field("own", &self.own)
            .field("kind", &self.kind)
            .field("picture", &self.picture_base64.is_some())
            .finish_non_exhaustive()
    }
}

/// Prefix of the verify QR (CONTACTS §5.2).
pub const VERIFY_QR_PREFIX: &str = "antenna://verify#";
