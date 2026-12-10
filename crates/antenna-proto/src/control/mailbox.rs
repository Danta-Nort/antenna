// SPDX-License-Identifier: Apache-2.0
//! Offline mailboxes in the control protocol (`docs/CONTROL.md` §36, experimental, D-144): the owner's settings and
//! the state per contact. Never a capability, a seed or a blob: only what the owner needs to see where metadata goes.

use serde::{Deserialize, Serialize};

/// `mailbox_status`, and the answer to `mailbox_set` and `mailbox_rotate`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct MailboxReply {
    /// The owner turned the mailbox on (`antenna mailbox on`); off by default.
    pub enabled: bool,
    /// This node's servers, in order: where its mailboxes for its contacts' messages are created.
    pub servers: Vec<String>,
    /// Further servers this node writes to for contacts at levels 1–2 (MAILBOX §4.10); its own servers count too.
    pub trusted: Vec<String>,
    /// One entry per contact.
    pub links: Vec<MailboxLink>,
    /// Servers this node's last request to failed, with the code (D-148): `mailbox_tls` for a server that failed the
    /// TLS check (the daemon does not use it), `network`, or the server's refusal. A server leaves the list with its
    /// next answer. Its URL only, without the pins; absent in answers of a daemon before it, read as empty.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub failing: Vec<MailboxFailure>,
    /// This device's registration for wakes (v8, `docs/CONTROL.md` §38, D-163); absent when it has none, and in
    /// answers of a daemon before it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub push: Option<PushStatus>,
}

/// The app's Web Push keys for a UnifiedPush registration (`push_register`, platform `up`, D-169): what the gateway
/// encrypts every push for (RFC 8291), each as base64url without padding.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PushKeys {
    /// The app's P-256 public key, uncompressed (65 bytes).
    pub p256dh: String,
    /// The authentication secret (16 bytes).
    pub auth: String,
}

impl std::fmt::Debug for PushKeys {
    // The authentication secret is the app's: not printed
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("PushKeys(<redacted>)")
    }
}

/// A device's registration for wakes through a push gateway (D-163). Never the token or a handle.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PushStatus {
    /// `apns`, `apns-sandbox` or `up`.
    pub platform: String,
    /// The gateway (`https://…/`).
    pub gateway: String,
    /// `verifying` (the push with the code is awaited), `on` (handles are on the mailboxes), `failing` (the gateway or
    /// the platform refused; retried), `gone` (the platform said the token is no longer valid: the app registers again).
    pub state: String,
    /// The current mailboxes that wake this device.
    pub boxes: u32,
    /// The current mailboxes that do not yet (no handle, or their server cannot wake through this gateway).
    pub waiting: u32,
    /// The last refusal (`pow`, `forbidden`, `gone`, `network`, a server's code), while `failing`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

/// `mailbox_fetch` (v8, D-163).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct MailboxFetchReply {
    /// Every server with mailboxes of this node was read once (false: the deadline came first, or the mailbox is off).
    pub done: bool,
    /// Messages taken from the mailboxes by that read.
    pub received: u64,
}

/// A mailbox server whose last request failed.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct MailboxFailure {
    /// The server's URL (`https://host[:port]/`).
    pub server: String,
    /// `mailbox_tls`, `network`, or the server's error code.
    pub code: String,
}

/// One contact's mailbox state.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct MailboxLink {
    /// Contact label.
    pub contact: String,
    /// The contact's node takes mailboxes (`mbx/1`).
    pub peer_feature: bool,
    /// This side's current epoch for the contact's messages; `None`: none yet.
    pub epoch: Option<u64>,
    /// Servers of that epoch.
    pub servers: u32,
    /// Of them, servers that lost the mailbox.
    pub lost: u32,
    /// The epoch's announcement went to the contact (in the history queue or delivered).
    pub announced: bool,
    /// Messages received through the current epoch's mailboxes.
    pub received: u64,
    /// Earlier epochs still read (until the contact writes to the current one, or their grace ends).
    pub old_epochs: u32,
    /// The contact's applied epoch; `None`: the contact announced nothing.
    pub peer_epoch: Option<u64>,
    /// Servers in the contact's announcement (0: the contact has no mailbox now).
    pub peer_servers: u32,
    /// How this node writes to the contact when it is offline: `mailbox`, `outbox` (only the own queue: the contact
    /// has no mailbox, or at levels 1–2 its servers are not among this node's own or trusted ones, §4.10), `off`.
    pub writes: String,
    /// Queued messages that also wait in the contact's mailbox.
    pub in_mailbox: u64,
    /// The link's endpoint sleeps (MAILBOX §9.5, levels 1–2): the contact cannot reach this node directly, everything
    /// from it comes through the mailbox.
    #[serde(default)]
    pub sleeping: bool,
}

/// The first control protocol version with the [`STATUS_IN_MAILBOX`] message status (`docs/CONTROL.md` §37, D-147).
pub const IN_MAILBOX_SINCE: u8 = 8;

/// Status of an outgoing message (v8): still in this node's queue, and a copy also waits in the contact's mailbox
/// (MAILBOX §9.2). It moves on to `delivered` like `queued` does.
pub const STATUS_IN_MAILBOX: &str = "in_mailbox";

/// The status a client of control protocol `version` reads: a client before v8 does not know `in_mailbox` and gets
/// `queued`, which is still true (the message has not left the queue).
pub fn status_for(status: &str, version: u8) -> &str {
    if version < IN_MAILBOX_SINCE && status == STATUS_IN_MAILBOX {
        "queued"
    } else {
        status
    }
}

/// The history items a message carries: a `history` page, the latest message of chats, a `message` event. A macro, so
/// the shared and the mutable walk cannot drift apart.
macro_rules! items {
    ($msg:expr, $iter:ident, $opt:ident) => {{
        use super::{Event, Reply, ServerMsg};
        match $msg {
            ServerMsg::Ok(Reply::History(h)) => h.messages.$iter().collect(),
            ServerMsg::Ok(Reply::Chats(c)) => {
                c.chats.$iter().filter_map(|c| c.last.$opt()).collect()
            }
            ServerMsg::Ok(Reply::Chat(c)) | ServerMsg::Event(Event::Chat(c)) => {
                c.last.$iter().collect()
            }
            ServerMsg::Event(Event::Message { message, .. }) => vec![message],
            _ => Vec::new(),
        }
    }};
}

impl super::ServerMsg {
    /// A copy of the message as a client of control protocol `version` reads it, when that differs ([`status_for`]);
    /// `None` when the message goes as it is, so a large reply is not copied. A `message_status` event with a status
    /// the version does not know is not sent at all (the daemon's per-version event filter), so it is not changed here.
    pub fn for_version(&self, version: u8) -> Option<Self> {
        // The `send` reply's status too: a message to a contact with a mailbox answers `in_mailbox` (D-189)
        if let super::ServerMsg::Ok(super::Reply::Sent(r)) = self {
            let s = status_for(&r.status, version);
            if s == r.status {
                return None;
            }
            let mut r = r.clone();
            r.status = s.to_string();
            return Some(super::ServerMsg::Ok(super::Reply::Sent(r)));
        }
        let items: Vec<&super::HistoryItem> = items!(self, iter, as_ref);
        if !items
            .iter()
            .any(|m| status_for(&m.status, version) != m.status)
        {
            return None;
        }
        let mut copy = self.clone();
        let items: Vec<&mut super::HistoryItem> = items!(&mut copy, iter_mut, as_mut);
        for m in items {
            m.status = status_for(&m.status, version).to_string();
        }
        Some(copy)
    }
}

#[cfg(test)]
mod tests {
    use super::super::to_line;
    use super::super::{Event, HistoryItem, HistoryReply, Reply, ServerMsg};
    use super::*;

    fn item(status: &str) -> HistoryItem {
        serde_json::from_value(serde_json::json!({
            "seq": 1, "id": "ab", "direction": "out", "kind": "text", "text": "t",
            "ts": 0, "local_ms": 0, "lamport": 1, "status": status,
        }))
        .unwrap()
    }

    fn page(statuses: &[&str]) -> ServerMsg {
        ServerMsg::Ok(Reply::History(HistoryReply {
            contact: "bob".into(),
            link_id: "cd".into(),
            messages: statuses.iter().map(|s| item(s)).collect(),
            next_before: None,
        }))
    }

    /// A client before v8 never reads `in_mailbox` (it reads `queued`); a v8 client reads it, and a message without
    /// the status is not copied for anyone.
    #[test]
    fn in_mailbox_only_from_v8() {
        let m = page(&["queued", STATUS_IN_MAILBOX, "delivered"]);
        assert_eq!(m.for_version(8), None, "v8 reads it as it is");
        let old = m.for_version(7).expect("v7 gets a copy");
        assert_eq!(old, page(&["queued", "queued", "delivered"]));
        assert!(!to_line(&old).contains(STATUS_IN_MAILBOX));
        assert_eq!(
            page(&["queued", "delivered"]).for_version(1),
            None,
            "nothing to change, nothing copied"
        );
        let ev = ServerMsg::Event(Event::Message {
            contact: "bob".into(),
            link_id: "cd".into(),
            message: item(STATUS_IN_MAILBOX),
        });
        assert!(!to_line(&ev.for_version(6).unwrap()).contains(STATUS_IN_MAILBOX));
        assert_eq!(status_for(STATUS_IN_MAILBOX, 7), "queued");
        assert_eq!(status_for(STATUS_IN_MAILBOX, 8), STATUS_IN_MAILBOX);
        assert_eq!(status_for("failed", 0), "failed");
        let sent = ServerMsg::Ok(Reply::Sent(super::super::SentReply {
            id: "ab".into(),
            status: STATUS_IN_MAILBOX.into(),
            lamport: 1,
            parents: Vec::new(),
            to: None,
            to_agent: None,
            topic: None,
            addressed: None,
            no_agent: false,
            peer_agents: Vec::new(),
            local: false,
            urgent: None,
        }));
        assert_eq!(sent.for_version(8), None);
        assert!(!to_line(&sent.for_version(7).unwrap()).contains(STATUS_IN_MAILBOX));
    }
}
