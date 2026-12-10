// SPDX-License-Identifier: AGPL-3.0-only
//! Group conversations over live links (PROTOCOL §28, `groups/0`, D-153…D-156; experimental): the owner's commands,
//! what arrives from contacts, and how frames travel.
//!
//! `crate::groups` does no I/O: every operation returns what must be sent ([`Out`]). Here a link control body
//! (invitation, KeyPackage, Welcome, decline) becomes a signed `control` message of that link, so it shares the link's
//! history, ratchet and delivery queue; a group frame is written to the link's group outbox by the operation itself and
//! delivered by that link's worker (`group_mailbox`, §28.7, D-177): in order, directly or through the contact's
//! mailbox, until the contact acknowledges it; what comes in is stored and processed in the sender's order.
//!
//! Only the owner reaches any of this: the commands are `Request`-only, the events owner-only (§28.6).

use std::collections::HashMap;
use std::sync::{Arc, Mutex as StdMutex, PoisonError};
use std::time::Duration;

use antenna_proto::control::{
    GroupDeliveryView, GroupEventBody, GroupLineView, GroupMemberView, GroupMessageView,
    GroupMessagesReply, GroupSent, GroupView,
};
use antenna_proto::envelope::{Body, LinkId, MessageType};
use antenna_proto::group::{GroupBody, GroupFrame, GroupId, MemberId};
use antenna_proto::link::LinkResponse;
use tokio::sync::mpsc;

use super::{LinkShared, NodeEvent, Session};
use crate::error::{Error, Result};
use crate::groups::{self, Arrived, LinkBody, Out, link::Taken};
use crate::store::Db;
use antenna_proto::control::code;

/// `group_messages` without a limit, and the most it returns.
const MESSAGES_DEFAULT: u32 = 50;
const MESSAGES_MAX: u32 = 1000;
/// How long `group_invite` waits to reach a contact whose features this node has not learned yet.
const INVITE_DIAL: Duration = Duration::from_secs(10);

/// What a link hands to the session after a group frame or body.
pub(crate) enum GroupWork {
    /// Frames and link messages to send.
    Out(Vec<Out>),
    /// A member's file arrived in message `id` (D-172): fetch it, and pass it on to `relay` when this node is the
    /// sequencer. `from`: the link the frame came over.
    FileIn {
        group: GroupId,
        id: antenna_proto::envelope::MessageId,
        from: Option<LinkId>,
        relay: Vec<LinkId>,
    },
    /// The members changed: stop serving the group's files to links that are no longer a member's.
    Members(GroupId),
    /// The link's group outbox has frames to deliver, or the contact may be reachable now.
    Kick(LinkId),
    /// The contact's stored items wait to be processed in its order.
    Drain(LinkId),
    /// A member over this link asks for the sequencer's commits.
    WantIn(LinkId, antenna_proto::group::GroupWant),
    /// This node lacks commits of a group: ask its sequencer (at most once per [`super::group_mailbox::WANT_EVERY`]).
    WantOut(GroupId),
    /// Items were read from the contact's mailbox at levels 3+: an acknowledgement follows the burst.
    AckSoon(LinkId),
    /// A group photo waits for this node's check (D-175).
    PhotoCheck,
    /// The sequencer added a member: the admins are told again, for the new member (D-197).
    Added(GroupId),
    /// A change that may have opened a new epoch: the `epoch` event when it did (D-202).
    Epoch(GroupId),
    /// Hellos to contacts for a group this node joined (PROTOCOL §28.12, D-224).
    HelloGroup(GroupId),
    /// Hellos for every group over a link whose contact's features were learned (§28.12).
    HelloLink(LinkId),
    /// A contact's word that it is a member of a group this node is in (§28.12).
    Word(LinkId, antenna_proto::group::GroupContact),
}

/// The session's part: what the links hand over to send, and one outbox worker per link.
pub(crate) struct GroupNet {
    pub(crate) tx: mpsc::UnboundedSender<GroupWork>,
    rx: StdMutex<Option<mpsc::UnboundedReceiver<GroupWork>>>,
    pub(super) workers: StdMutex<HashMap<LinkId, Arc<tokio::sync::Notify>>>,
    /// When this node last asked a group's sequencer for commits.
    pub(super) wanted: StdMutex<HashMap<GroupId, std::time::Instant>>,
    /// Links whose acknowledgement after reading is scheduled.
    pub(super) ack_soon: StdMutex<std::collections::HashSet<LinkId>>,
    /// The epoch last told per group (`epoch` events, D-202).
    pub(super) epochs: super::group_calls::Epochs,
}

impl Default for GroupNet {
    fn default() -> Self {
        let (tx, rx) = mpsc::unbounded_channel();
        Self {
            tx,
            rx: StdMutex::new(Some(rx)),
            workers: StdMutex::default(),
            wanted: StdMutex::default(),
            ack_soon: StdMutex::default(),
            epochs: Default::default(),
        }
    }
}

fn hex(b: &[u8]) -> String {
    data_encoding::HEXLOWER.encode(b)
}

impl Session {
    /// Sends what the links' group work produced (relays, commits, Welcomes). Ends with the session.
    pub(crate) async fn groups_loop(self: Arc<Self>) {
        let rx = self
            .groups
            .rx
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .take();
        let Some(mut rx) = rx else { return };
        let weak = Arc::downgrade(&self);
        self.group_epochs_seed();
        // What waited across a restart: the outboxes deliver, the stored items are processed
        self.group_start().await;
        tokio::spawn(super::group_delivery::marks_loop(Arc::downgrade(&self)));
        drop(self);
        while let Some(work) = rx.recv().await {
            let Some(s) = weak.upgrade() else { return };
            match work {
                GroupWork::Out(outs) => s.group_out(outs),
                GroupWork::Kick(link) => s.group_kick_link(link),
                GroupWork::Drain(link) => s.group_drain_from(link).await,
                GroupWork::WantIn(link, want) => s.group_want_in(link, want).await,
                GroupWork::WantOut(g) => s.group_want_out(g).await,
                GroupWork::AckSoon(link) => s.group_ack_soon(link),
                GroupWork::PhotoCheck => {
                    tokio::spawn(s.group_check_photos());
                }
                GroupWork::Added(g) => s.group_reannounce_admins(&g),
                GroupWork::Epoch(g) => s.group_epoch_check(&g),
                GroupWork::FileIn {
                    group,
                    id,
                    from,
                    relay,
                } => {
                    tokio::spawn(s.group_file_in(group, id, from, relay));
                }
                GroupWork::Members(g) => {
                    s.group_contacts_retry(g);
                    tokio::spawn(s.group_prune_serving(g));
                }
                GroupWork::HelloGroup(g) => s.group_contacts_hello(Some(g), None),
                GroupWork::HelloLink(link) => s.group_contacts_hello(None, Some(link)),
                GroupWork::Word(link, c) => s.group_contact_word(link, c),
            }
        }
    }

    /// Carries out what a group operation returned. A body for a contact whose node lacks `groups/0`, or a link that
    /// is not running, is logged and dropped: the group itself is unchanged by it.
    pub(crate) fn group_out(self: &Arc<Self>, outs: Vec<Out>) {
        for o in outs {
            match o {
                Out::Link { link, body } => {
                    if let Err(e) = self.group_link_body(&link, body) {
                        tracing::warn!(
                            "group: a control message to {} was not sent: {}",
                            &link.to_hex()[..8],
                            e.code
                        );
                    }
                }
                // Already in the link's outbox (written with the operation, D-177)
                Out::Frame { link, .. } => self.group_kick_link(link),
            }
        }
    }

    fn group_link_body(&self, link: &LinkId, body: LinkBody) -> Result<()> {
        let rt = self.rt(link)?;
        if !rt.shared.peer_supports_groups() {
            return Err(Error::new(
                code::BAD_REQUEST,
                "the contact's node does not take group conversations (groups/0)",
            ));
        }
        let body = match body {
            LinkBody::Invite(i) => Body::GroupInvite(i),
            LinkBody::KeyPackage(k) => Body::GroupKeyPackage(k),
            LinkBody::Welcome(w) => Body::GroupWelcome(w),
            LinkBody::Decline(d) => Body::GroupDecline(d),
            // An older node would refuse the unknown body (PROTOCOL §28.12)
            LinkBody::Contact(_)
                if !rt
                    .shared
                    .peer_has_feature(antenna_proto::group::FEATURE_GROUPS_CONTACT) =>
            {
                return Err(Error::new(
                    code::BAD_REQUEST,
                    "the contact's node does not take a member's word (groups-contact/1)",
                ));
            }
            LinkBody::Contact(c) => Body::GroupContact(c),
        };
        rt.shared.append(MessageType::Control, body)?;
        rt.shared.kick.notify_one();
        Ok(())
    }

    pub(super) fn group_event(&self, g: &GroupId, change: &str, message: Option<GroupMessageView>) {
        super::group_calls::after_event(&self.groups.tx, g, change);
        let _ = self.events.send(NodeEvent::Group(Box::new(GroupEventBody {
            group_id: hex(&g.0),
            change: change.into(),
            message,
            delivery: None,
            epoch: None,
            call: None,
            call_step: None,
        })));
    }

    /// The group named by its ID in hex or a unique prefix of at least 8 characters.
    pub(crate) fn group_id(&self, s: &str) -> Result<GroupId> {
        let s = s.trim().to_ascii_lowercase();
        if s.len() < 8 || !s.bytes().all(|c| c.is_ascii_hexdigit()) {
            return Err(Error::new(
                code::BAD_REQUEST,
                "a group is named by its ID (hex, at least 8 characters)",
            ));
        }
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        let found: Vec<GroupId> = groups::list(&db)?
            .into_iter()
            .map(|i| i.id)
            .filter(|id| hex(&id.0).starts_with(&s))
            .collect();
        match found.as_slice() {
            [one] => Ok(*one),
            [] => Err(Error::new(code::NOT_FOUND, "no such group")),
            _ => Err(Error::new(
                code::BAD_REQUEST,
                "more than one group starts with that: give more characters",
            )),
        }
    }

    /// The contact this node has for a group member (hex), if any.
    pub(crate) fn group_member_label(&self, g: &GroupId, member_hex: &str) -> Option<String> {
        let link = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            groups::contacts_of(&db, g)
                .ok()?
                .into_iter()
                .find(|(m, _)| hex(&m.0) == member_hex)
                .and_then(|(_, l)| l)
        }?;
        self.member_label(&link)
    }

    pub(super) fn member_label(&self, link: &LinkId) -> Option<String> {
        if let Ok(rt) = self.rt(link) {
            return Some(rt.shared.label.clone());
        }
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        db.link(link).ok().map(|r| r.label)
    }

    /// A group as the owner sees it.
    pub(crate) fn group_view(&self, g: &GroupId) -> Result<GroupView> {
        let d = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            groups::detail(&db, g)?
        };
        let status = match d.info.status {
            groups::Status::Invited => "invited",
            groups::Status::Joining => "joining",
            groups::Status::Member => "member",
            groups::Status::Left => "left",
        };
        let invited_by = match d.info.status {
            groups::Status::Invited | groups::Status::Joining => {
                d.via_link.as_ref().and_then(|l| self.member_label(l))
            }
            _ => None,
        };
        Ok(GroupView {
            group_id: hex(&g.0),
            name: d.info.name,
            status: status.into(),
            invited_by,
            epoch: d.info.epoch,
            sequencer: d.info.sequencer,
            members: d
                .members
                .iter()
                .map(|m| GroupMemberView {
                    member_id: hex(&m.id.0),
                    contact: m.link.as_ref().and_then(|l| self.member_label(l)),
                    link_id: m.link.as_ref().map(LinkId::to_hex),
                    you: m.you,
                    sequencer: m.sequencer,
                    admin: m.admin,
                    creator: m.creator,
                })
                .collect(),
            held: d.held,
            waiting: d.waiting.0,
            in_mailbox: d.waiting.1,
            photo: self.group_photo_id(g),
            admin: d.admin,
            muted: d.muted,
            blocked: d.blocked,
            by_link: d.by_link,
            invited_members: d.invite_members,
            also_invited_by: d
                .claims
                .iter()
                .filter_map(|l| self.member_label(l))
                .collect(),
        })
    }

    /// `delivery`: the message's count, for one of this node's own (D-191). `None` when it is deleted for me.
    fn message_view(
        &self,
        g: &GroupId,
        m: groups::GroupMessage,
        delivery: Option<GroupDeliveryView>,
    ) -> Result<Option<GroupMessageView>> {
        let link = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            groups::contacts_of(&db, g)?
                .into_iter()
                .find(|(id, _)| *id == m.author)
                .and_then(|(_, l)| l)
        };
        let (kind, text, file_name, file) = match m.body {
            GroupBody::Text(t) => ("text", Some(t), None, None),
            // Shown as the system lines it wrote, never as a message (D-175, D-197)
            GroupBody::Details(_) => ("details", None, None, None),
            GroupBody::Role(_) => ("role", None, None, None),
            GroupBody::Read(_) => ("read", None, None, None),
            GroupBody::Call(_) => ("call", None, None, None),
            GroupBody::Edit(_) => ("edit", None, None, None),
            GroupBody::Delete(_) => ("delete", None, None, None),
            GroupBody::File(f) => {
                let src = if m.own {
                    None
                } else {
                    let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
                    groups::files::source(&db, g, &m.author)?
                        .as_ref()
                        .and_then(groups::files::record_link)
                };
                (
                    "file",
                    None,
                    Some(f.manifest.name.clone()),
                    Some(super::group_files::file_view(&f, src.as_ref())),
                )
            }
        };
        let link = link.filter(|_| !m.own);
        let mut view = GroupMessageView {
            id: m.id.to_hex(),
            author: hex(&m.author.0),
            contact: link.as_ref().and_then(|l| self.member_label(l)),
            link_id: link.as_ref().map(LinkId::to_hex),
            own: m.own,
            ts: m.ts,
            kind: kind.into(),
            text,
            file_name,
            file,
            event: None,
            delivery,
            reply: None,
            forwarded: false,
            edited_ms: None,
            deleted: false,
        };
        // Edits, deletions, quotes and forward marks (CONTROL §49)
        Ok(self
            .group_actions(g, &mut view, m.reply, m.fwd)?
            .then_some(view))
    }

    /// A system line as a message of kind `event`; `me`: this node's member ID in the group.
    fn line_view(&self, e: groups::events::EventLine, me: Option<&MemberId>) -> GroupMessageView {
        use groups::events::Change;
        let change = match e.change {
            Change::Created => "created",
            Change::Added => "added",
            Change::Joined => "joined",
            Change::Removed => "removed",
            Change::Left => "left",
            Change::Renamed => "renamed",
            Change::Photo => "photo",
            Change::PhotoRemoved => "photo_removed",
            Change::AdminAdded => "admin_added",
            Change::AdminRemoved => "admin_removed",
            Change::ContactMismatch => "contact_mismatch",
            Change::InviteConflict => "invite_conflict",
        };
        let you = Some(&e.member) == me;
        GroupMessageView {
            id: hex(&e.id),
            author: hex(&e.member.0),
            contact: None,
            link_id: None,
            own: false,
            ts: e.ts,
            kind: "event".into(),
            text: None,
            file_name: None,
            file: None,
            event: Some(GroupLineView {
                change: change.into(),
                member: hex(&e.member.0),
                contact: e.member_link.as_ref().and_then(|l| self.member_label(l)),
                link_id: e.member_link.as_ref().map(LinkId::to_hex),
                you,
                by: e.by.as_ref().map(|b| hex(&b.0)),
                by_contact: e.by_link.as_ref().and_then(|l| self.member_label(l)),
                by_you: e.by.is_some() && e.by.as_ref() == me,
                name: e.detail,
            }),
            delivery: None,
            reply: None,
            forwarded: false,
            edited_ms: None,
            deleted: false,
        }
    }

    /// The `group` event of a message this node just wrote.
    pub(super) fn group_message_event(&self, g: &GroupId, id: &antenna_proto::envelope::MessageId) {
        let m = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            groups::message_by_id(&db, g, id)
        };
        let Ok(Some(m)) = m else { return };
        if matches!(m.body, GroupBody::Details(_)) {
            self.group_event(g, "details", None);
            return;
        }
        let d = self.group_delivery_counts(g, &[m.id]).remove(&m.id);
        if let Ok(Some(v)) = self.message_view(g, m, d) {
            self.group_event(g, "message", Some(v));
        }
    }

    /// `group_create`.
    pub(crate) fn group_create(&self, name: &str) -> Result<GroupView> {
        self.groups_allowed()?;
        let g = {
            let mut db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            groups::create(&mut db, name)?
        };
        self.group_view(&g)
    }

    /// `group_invite`: only to a contact whose node announced `groups/0` (checked before anything is stored).
    pub(crate) async fn group_invite(
        self: &Arc<Self>,
        group: &str,
        contact: &str,
    ) -> Result<GroupView> {
        let g = self.group_id(group)?;
        let link = self.find_link(contact)?.link_id;
        // Debug builds only (`--test-pairing-tamper group_by_link`): a creator's node that flags every invitation as
        // its link's, whatever link the contact opened; the receiver must still never join without its owner
        let by_link = self.cfg.pairing_tamper == crate::pairing::Tamper::GroupByLink;
        Box::pin(self.group_invite_link(&g, &link, by_link)).await
    }

    /// Invites the contact over `link` (the checks of `group_invite`). `by_link`: the contact opened this group's link
    /// (D-197), and its node joins at once when it takes `groups-link/1`.
    pub(crate) async fn group_invite_link(
        self: &Arc<Self>,
        g: &GroupId,
        link: &LinkId,
        by_link: bool,
    ) -> Result<GroupView> {
        let (g, link) = (*g, *link);
        let rt = self.rt(&link)?;
        // A message request or a contact that has not accepted yet takes no group (CONTACTS §6.2, §6.4), and a blocked
        // one gets nothing from the owner (PROTOCOL §30.1): refused here, before the invitation is stored
        if rt.shared.held() {
            return Err(Error::new(
                code::NOT_ACCEPTED,
                "this contact is not an accepted contact yet: invite them once the request is accepted",
            ));
        }
        if rt.shared.closeness() == antenna_proto::closeness::Closeness::Blocked {
            return Err(Error::new(
                code::BAD_REQUEST,
                "this contact is blocked: unblock them to invite them to a group",
            ));
        }
        // The contact's features come with a connection: make one when none happened since the start
        if !rt.shared.peer_features_known() {
            // Boxed: the dial's future is large, and inlined it would grow every owner request's future (the
            // dispatcher's size is its largest arm's), which overflowed the stack of `unlock` in debug builds
            let dial = tokio::time::timeout(INVITE_DIAL, Box::pin(rt.shared.connect_raw())).await;
            if !matches!(dial, Ok(Ok(_))) {
                tracing::debug!("group: the contact could not be reached to learn its features");
            }
        }
        if !rt.shared.peer_features_known() {
            return Err(Error::new(
                code::NETWORK,
                "the contact's node has not said what it supports yet: try again when it is online",
            ));
        }
        if !rt.shared.peer_supports_groups() {
            return Err(Error::new(
                code::BAD_REQUEST,
                "the contact's Antenna does not take group conversations yet: it needs an update",
            ));
        }
        // The flag only to a node that takes it (an older node refuses the unknown field)
        let by_link = by_link
            && rt
                .shared
                .peer_has_feature(antenna_proto::group::FEATURE_GROUPS_LINK);
        let outs = {
            let mut db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            groups::invite(&mut db, &g, &link, by_link)?
        };
        self.group_out(outs);
        self.group_view(&g)
    }

    /// `group_accept`.
    pub(crate) fn group_accept(self: &Arc<Self>, group: &str) -> Result<GroupView> {
        self.groups_allowed()?;
        let g = self.group_id(group)?;
        let outs = {
            let mut db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            groups::accept(&mut db, &g)?
        };
        self.group_out(outs);
        self.group_view(&g)
    }

    /// A node with "groups: no" (D-233) is in no group: it neither makes one nor joins one.
    fn groups_allowed(&self) -> Result<()> {
        if self.cfg.no_groups {
            return Err(Error::new(
                code::FORBIDDEN,
                "this node takes no groups (antennad --no-groups, or a service node without --groups)",
            ));
        }
        Ok(())
    }

    /// `group_decline`: the invitation is forgotten here.
    pub(crate) fn group_decline(self: &Arc<Self>, group: &str) -> Result<GroupView> {
        let g = self.group_id(group)?;
        let before = self.group_view(&g)?;
        let outs = {
            let mut db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            groups::decline(&mut db, &g)?
        };
        self.group_out(outs);
        Ok(GroupView {
            status: "declined".into(),
            ..before
        })
    }

    /// `group_send`.
    pub(crate) fn group_send(
        self: &Arc<Self>,
        group: &str,
        text: &str,
        reply_to: Option<&str>,
    ) -> Result<GroupSent> {
        self.group_send_marked(group, text, reply_to, false)
    }

    /// `group_send` with the message it answers (CONTROL §49) or the forward mark (`forward`).
    pub(crate) fn group_send_marked(
        self: &Arc<Self>,
        group: &str,
        text: &str,
        reply_to: Option<&str>,
        fwd: bool,
    ) -> Result<GroupSent> {
        let g = self.group_id(group)?;
        let (id, outs) = {
            let mut db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            let reply = match reply_to {
                Some(r) => {
                    let me = groups::my_member(&db, &g)?;
                    Some(crate::msgactions::group_reply_ref(db.conn(), &g, r, &me.0)?)
                }
                None => None,
            };
            groups::send_text_marked(&mut db, &g, text, groups::Marks { reply, fwd })?
        };
        self.group_out(outs);
        self.group_message_event(&g, &id);
        Ok(GroupSent {
            group_id: hex(&g.0),
            id: id.to_hex(),
            file_id: None,
        })
    }

    /// `group_remove`: `member` is a contact bound to a member, or a member ID (hex, a unique prefix of 8+).
    pub(crate) fn group_remove(self: &Arc<Self>, group: &str, member: &str) -> Result<GroupView> {
        let g = self.group_id(group)?;
        let m = self.group_member(&g, member)?;
        let v = self.group_view(&g)?;
        let seq = v.members.iter().find(|r| r.sequencer);
        if seq.is_some_and(|r| r.member_id == hex(&m.0)) {
            return Err(Error::new(
                code::BAD_REQUEST,
                "the group's creator cannot be removed",
            ));
        }
        // An admin that is not the sequencer asks it (PROTOCOL §28.9); the member goes with its commit
        if !v.sequencer {
            if !v.admin {
                return Err(Error::new(
                    code::FORBIDDEN,
                    "only the group's admins remove members",
                ));
            }
            self.group_ask_removal(&g, &m)?;
            return Ok(v);
        }
        let outs = {
            let mut db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            groups::remove(&mut db, &g, &m)?
        };
        self.group_out(outs);
        self.group_event(&g, "members", None);
        // The removed member's link serves none of the group's files any more (D-172)
        tokio::spawn(self.clone().group_prune_serving(g));
        self.group_view(&g)
    }

    /// `group_leave`: the leave proposal goes out; the sequencer's commit makes it final.
    pub(crate) fn group_leave(self: &Arc<Self>, group: &str) -> Result<GroupView> {
        let g = self.group_id(group)?;
        let outs = {
            let mut db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            groups::leave(&mut db, &g)?
        };
        self.group_out(outs);
        self.group_view(&g)
    }

    /// `group_list`.
    pub(crate) fn group_list(&self) -> Result<Vec<GroupView>> {
        let ids: Vec<GroupId> = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            groups::list(&db)?.into_iter().map(|i| i.id).collect()
        };
        ids.iter().map(|g| self.group_view(g)).collect()
    }

    /// `group_messages`.
    pub(crate) fn group_messages(
        &self,
        group: &str,
        limit: Option<u32>,
    ) -> Result<GroupMessagesReply> {
        let g = self.group_id(group)?;
        let limit = limit.unwrap_or(MESSAGES_DEFAULT).clamp(1, MESSAGES_MAX);
        let (lines, me) = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            (
                groups::events::timeline(&db, &g, limit)?,
                groups::my_member_id(&db, &g)?,
            )
        };
        let own: Vec<_> = lines
            .iter()
            .filter_map(|l| match l {
                groups::events::Line::Message(m) if m.own => Some(m.id),
                _ => None,
            })
            .collect();
        let mut counts = self.group_delivery_counts(&g, &own);
        Ok(GroupMessagesReply {
            group_id: hex(&g.0),
            messages: lines
                .into_iter()
                .map(|l| match l {
                    groups::events::Line::Message(m) => {
                        let d = counts.remove(&m.id);
                        self.message_view(&g, m, d)
                    }
                    groups::events::Line::Event(e) => Ok(Some(self.line_view(e, me.as_ref()))),
                })
                .filter_map(Result::transpose)
                .collect::<Result<_>>()?,
        })
    }
}

/// The messages a frame (or the frames it unblocked) stored.
fn stored(db: &Db, g: &GroupId, arrived: &[Arrived]) -> Result<Vec<groups::GroupMessage>> {
    let mut out = Vec::new();
    for a in arrived {
        if let Arrived::Message(id) = a
            && let Some(m) = groups::message_by_id(db, g, id)?
        {
            out.push(m);
        }
    }
    Ok(out)
}

pub(super) fn member_by_prefix(
    members: &[(MemberId, Option<LinkId>)],
    s: &str,
) -> Result<MemberId> {
    let s = s.trim().to_ascii_lowercase();
    if s.len() < 8 || !s.bytes().all(|c| c.is_ascii_hexdigit()) {
        return Err(Error::new(
            code::NOT_FOUND,
            "no such member: name a contact in the group or a member ID (hex, 8+ characters)",
        ));
    }
    let found: Vec<MemberId> = members
        .iter()
        .map(|(m, _)| *m)
        .filter(|m| hex(&m.0).starts_with(&s))
        .collect();
    match found.as_slice() {
        [one] => Ok(*one),
        [] => Err(Error::new(code::NOT_FOUND, "no such member")),
        _ => Err(Error::new(
            code::BAD_REQUEST,
            "more than one member starts with that: give more characters",
        )),
    }
}

impl LinkShared {
    /// `group_frame` from the contact (a node without `groups-mbx/1`): processed at once.
    pub(super) async fn on_group_frame(self: &Arc<Self>, f: GroupFrame) -> LinkResponse {
        if !f.valid() {
            return LinkResponse::Rejected {
                reason: "malformed".into(),
            };
        }
        match self.group_process(f, None).await {
            Ok(true) => LinkResponse::Duplicate,
            Ok(false) => LinkResponse::Ok,
            Err(e) => LinkResponse::Rejected {
                reason: e.code.into(),
            },
        }
    }

    /// Processes one frame from the contact: a bare `group_frame` (`seq: None`), or item `seq` of the contact's
    /// numbering, marked processed in the same transaction (D-177). What it produces (relays, the sequencer's commit
    /// of a leave) goes to the session to send. `Ok(true)`: a duplicate of a stored message.
    pub(super) async fn group_process(
        self: &Arc<Self>,
        f: GroupFrame,
        seq: Option<u64>,
    ) -> Result<bool> {
        let me = self.clone();
        let r = tokio::task::spawn_blocking(move || {
            let mut db = me.db.lock().unwrap_or_else(PoisonError::into_inner);
            let (arrived, mut outs) = match seq {
                Some(seq) => groups::on_item_frame(&mut db, &me.link_id, seq, &f)?,
                None => groups::on_frame(&mut db, &me.link_id, &f)?,
            };
            // A member asked to leave: the sequencer commits it at once (a no-op elsewhere)
            let mut committed = false;
            if arrived.contains(&Arrived::Proposal) {
                match groups::commit_pending(&mut db, &f.group) {
                    Ok(more) => {
                        committed = !more.is_empty();
                        outs.extend(more);
                    }
                    Err(e) => tracing::warn!("group: the leave was not committed: {}", e.code),
                }
            }
            // An admin asked for a removal (D-197): only this node, the sequencer, commits it
            for a in &arrived {
                if let Arrived::RemoveAsked(m) = a {
                    match groups::remove(&mut db, &f.group, m) {
                        Ok(more) => {
                            committed = true;
                            outs.extend(more);
                        }
                        Err(e) => {
                            tracing::warn!("group: the removal was not committed: {}", e.code)
                        }
                    }
                }
            }
            // Another admin's role or name change (PROTOCOL §28.9): this node, the sequencer, settles it for everyone
            for a in &arrived {
                if let Arrived::Settle(s) | Arrived::Stale(s) = a {
                    match groups::settle(&mut db, &f.group, s) {
                        Ok(more) => {
                            committed |= !more.is_empty();
                            outs.extend(more);
                        }
                        Err(e) => tracing::warn!("group: a change was not settled: {}", e.code),
                    }
                }
            }
            let messages = stored(&db, &f.group, &arrived)?;
            Ok::<_, Error>((f.group, arrived, outs, messages, f.frame, committed))
        })
        .await;
        match r {
            Ok(Ok((g, arrived, outs, messages, frame, committed))) => {
                // The links this node passed the frame itself on to (the sequencer, D-156): a file in it is passed
                // on to them too
                let relay: Vec<LinkId> = outs
                    .iter()
                    .filter_map(|o| match o {
                        Out::Frame { link, frame: f } if f.frame == frame => Some(*link),
                        _ => None,
                    })
                    .collect();
                if !outs.is_empty() {
                    let _ = self.groups_tx.send(GroupWork::Out(outs));
                }
                // A frame of an epoch this node has not reached: the commit that opens it may be lost (D-177)
                if arrived.contains(&Arrived::Held) {
                    let _ = self.groups_tx.send(GroupWork::WantOut(g));
                }
                self.group_files_in(g, &arrived, &messages, Some((self.link_id, relay)));
                self.group_events(g, &arrived, messages);
                // The sequencer's own commit of a leave: its window and its serving rules see the member go
                if committed {
                    let _ = self.groups_tx.send(GroupWork::Members(g));
                    self.send_group_event(&g, "members", None);
                }
                Ok(arrived.first() == Some(&Arrived::Duplicate))
            }
            Ok(Err(e)) => {
                tracing::debug!("link {}: group frame refused: {}", self.short(), e.code);
                Err(e)
            }
            Err(_) => Err(Error::internal("group frame task")),
        }
    }

    /// The contact's group control bodies, after their message was stored.
    pub(super) fn on_group_bodies(self: &Arc<Self>, bodies: Vec<Body>) {
        let me = self.clone();
        let blocked = self.closeness() == antenna_proto::closeness::Closeness::Blocked;
        tokio::task::spawn_blocking(move || {
            for body in bodies {
                let r = {
                    let mut db = me.db.lock().unwrap_or_else(PoisonError::into_inner);
                    let r = match &body {
                        Body::GroupInvite(i) => {
                            // The group of a link this node opened is asked about at once, never joined by itself
                            // (D-197, amended 2026-12-07); never marked from a blocked contact
                            let opened = if blocked {
                                None
                            } else {
                                groups::link::opened_here(db.conn(), &me.link_id).unwrap_or(None)
                            };
                            groups::link::on_invite(
                                &mut db,
                                &me.link_id,
                                i,
                                opened,
                                crate::now_ms(),
                            )
                            .and_then(|taken| match taken {
                                // "Groups: no" (D-233): the node itself declines what it was offered, by a group's
                                // link too; the inviter is told, as when an owner declines
                                Taken::Waiting | Taken::Asking if me.cfg.no_groups => {
                                    groups::decline(&mut db, &i.group)
                                        .map(|outs| (i.group, "declined", outs, Vec::new()))
                                }
                                taken => Ok(match taken {
                                    Taken::NotShown => (i.group, "", Vec::new(), Vec::new()),
                                    // The window reads the group again: the claim's line, or its name on the invitation
                                    Taken::Claimed => (i.group, "claimed", Vec::new(), Vec::new()),
                                    Taken::Waiting | Taken::Asking => {
                                        (i.group, "invited", Vec::new(), Vec::new())
                                    }
                                }),
                            })
                        }
                        Body::GroupKeyPackage(k) => groups::on_key_package(&mut db, &me.link_id, k)
                            .map(|outs| (k.group, "members", outs, Vec::new())),
                        Body::GroupWelcome(w) => groups::on_welcome(&mut db, &me.link_id, w)
                            .map(|arrived| (w.group, "joined", Vec::new(), arrived)),
                        Body::GroupDecline(d) => groups::on_decline(&mut db, &me.link_id, d)
                            .map(|()| (d.group, "declined", Vec::new(), Vec::new())),
                        // A member's word (PROTOCOL §28.12): checked by the session; never from a contact that is
                        // blocked or not accepted yet
                        Body::GroupContact(c) => {
                            if !blocked && !me.held() {
                                let _ = me.groups_tx.send(GroupWork::Word(me.link_id, c.clone()));
                            }
                            continue;
                        }
                        _ => continue,
                    };
                    // Messages that waited for the Welcome, for the events
                    r.and_then(|(g, change, outs, arrived)| {
                        let messages = stored(&db, &g, &arrived)?;
                        Ok((g, change, outs, arrived, messages))
                    })
                };
                match r {
                    Ok((g, change, outs, arrived, messages)) => {
                        if !outs.is_empty() {
                            let _ = me.groups_tx.send(GroupWork::Out(outs));
                        }
                        me.group_files_in(g, &arrived, &messages, None);
                        if change == "members" {
                            let _ = me.groups_tx.send(GroupWork::Members(g));
                            let _ = me.groups_tx.send(GroupWork::Added(g));
                        }
                        // A member now: the contacts who are members too may recognise it (PROTOCOL §28.12)
                        if change == "joined" {
                            let _ = me.groups_tx.send(GroupWork::HelloGroup(g));
                        }
                        if !change.is_empty() {
                            me.send_group_event(&g, change, None);
                        }
                        me.group_events(g, &arrived, messages);
                    }
                    Err(e) => tracing::warn!(
                        "link {}: a group message was not applied: {}",
                        me.short(),
                        e.code
                    ),
                }
            }
        });
    }

    fn send_group_event(&self, g: &GroupId, change: &str, message: Option<GroupMessageView>) {
        super::group_calls::after_event(&self.groups_tx, g, change);
        let _ = self.events.send(NodeEvent::Group(Box::new(GroupEventBody {
            group_id: hex(&g.0),
            change: change.into(),
            message,
            delivery: None,
            epoch: None,
            call: None,
            call_step: None,
        })));
    }

    /// Hands the members' files among `messages` to the session (D-172), and a membership change to the serving
    /// rules. `frame`: the link this frame came over and the links it was passed on to; the first message stored is
    /// the frame's own, the rest were held and only now applied.
    fn group_files_in(
        &self,
        g: GroupId,
        arrived: &[Arrived],
        messages: &[groups::GroupMessage],
        frame: Option<(LinkId, Vec<LinkId>)>,
    ) {
        let own_id = match arrived.first() {
            Some(Arrived::Message(id)) => Some(*id),
            _ => None,
        };
        for m in messages {
            if m.own || !matches!(m.body, GroupBody::File(_)) {
                continue;
            }
            let (from, relay) = match &frame {
                Some((from, relay)) if own_id == Some(m.id) => (Some(*from), relay.clone()),
                Some((from, _)) => (Some(*from), Vec::new()),
                None => (None, Vec::new()),
            };
            let _ = self.groups_tx.send(GroupWork::FileIn {
                group: g,
                id: m.id,
                from,
                relay,
            });
        }
        if arrived.iter().any(|a| matches!(a, Arrived::Changed { .. })) {
            let _ = self.groups_tx.send(GroupWork::Members(g));
        }
    }

    fn group_events(&self, g: GroupId, arrived: &[Arrived], messages: Vec<groups::GroupMessage>) {
        let link_of = |author: &MemberId| -> Option<LinkId> {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            groups::contacts_of(&db, &g)
                .ok()?
                .into_iter()
                .find(|(id, _)| id == author)
                .and_then(|(_, l)| l)
        };
        let label_of = |link: &LinkId| -> Option<String> {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            db.link(link).ok().map(|r| r.label)
        };
        for m in messages {
            let (kind, text, file_name, file) = match m.body {
                GroupBody::Text(t) => ("text", Some(t), None, None),
                // The name or the photo changed: the window reads the group again (D-175)
                GroupBody::Details(d) => {
                    if d.photo.is_some() {
                        let _ = self.groups_tx.send(GroupWork::PhotoCheck);
                    }
                    self.send_group_event(&g, "details", None);
                    continue;
                }
                // A role changed (D-197): the window reads the group and its lines again
                GroupBody::Role(_) => {
                    self.send_group_event(&g, "members", None);
                    continue;
                }
                // Read marks move the counts of this node's messages (the marks' reporter, D-198)
                GroupBody::Read(_) => continue,
                // An edit or a deletion (PROTOCOL §34): the message it names, as it shows now
                GroupBody::Edit(e) => {
                    crate::msgactions::emit_group_changed(&self.db, &self.events, &g, &e.reference);
                    continue;
                }
                GroupBody::Delete(d) => {
                    crate::msgactions::emit_group_changed(&self.db, &self.events, &g, &d.reference);
                    continue;
                }
                // A step of a group call (D-210): the call as it is now; a member's start rings
                GroupBody::Call(c) => {
                    let e = {
                        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
                        super::group_calls::call_event(&db, &g, &m.author, &c, crate::now_ms())
                    };
                    match e {
                        Ok(e) => {
                            let _ = self.events.send(NodeEvent::Group(Box::new(e)));
                        }
                        Err(e) => tracing::warn!("group call: no event: {}", e.code),
                    }
                    continue;
                }
                GroupBody::File(f) => {
                    let src = if m.own {
                        None
                    } else {
                        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
                        groups::files::source(&db, &g, &m.author)
                            .ok()
                            .flatten()
                            .as_ref()
                            .and_then(groups::files::record_link)
                    };
                    (
                        "file",
                        None,
                        Some(f.manifest.name.clone()),
                        Some(super::group_files::file_view(&f, src.as_ref())),
                    )
                }
            };
            let link = if m.own { None } else { link_of(&m.author) };
            let mut view = GroupMessageView {
                id: m.id.to_hex(),
                author: hex(&m.author.0),
                contact: link.as_ref().and_then(label_of),
                link_id: link.as_ref().map(LinkId::to_hex),
                own: m.own,
                ts: m.ts,
                kind: kind.into(),
                text,
                file_name,
                file,
                event: None,
                delivery: None,
                reply: None,
                forwarded: false,
                edited_ms: None,
                deleted: false,
            };
            let label = |a: &str| {
                let link = {
                    let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
                    groups::contacts_of(&db, &g)
                        .ok()?
                        .into_iter()
                        .find(|(m, _)| hex(&m.0) == a)
                        .and_then(|(_, l)| l)
                }?;
                label_of(&link)
            };
            let kept = crate::msgactions::group_view_actions(
                &self.db, &g, &mut view, m.reply, m.fwd, label,
            );
            if !matches!(kept, Ok(true)) {
                continue;
            }
            self.send_group_event(&g, "message", Some(view));
        }
        for a in arrived {
            match a {
                Arrived::Changed {
                    self_removed: true, ..
                } => self.send_group_event(&g, "left", None),
                Arrived::Changed { .. } => self.send_group_event(&g, "members", None),
                _ => {}
            }
        }
    }
}
