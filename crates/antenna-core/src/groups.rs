// SPDX-License-Identifier: AGPL-3.0-only
//! Group conversations (PROTOCOL §28, DECISIONS D-153…D-156, design `docs/proposals/GROUPS.md`; experimental).
//!
//! The conversation model on top of the MLS engine (`antenna-groups`): the owner's operations (create, invite,
//! accept, send, remove, leave), what arrives from contacts (an invitation, a KeyPackage, a Welcome, group frames),
//! and the encrypted storage (SQLCipher, schemas 20 and 21). Each operation runs in one transaction that writes the engine
//! state together with the messages, and returns what the node must send ([`Out`]); the node carries those over the
//! links (`groups/0`), so this module does no I/O and is tested with three databases passing values by hand.
//!
//! Delivery in this stage (D-156) is a star around the sequencer: the sequencer added every member over its own link,
//! so it has a link with each of them; a member sends its frames to the sequencer with `relay_to` naming the members
//! it has no link with, and the sequencer passes them on. Frames are MLS ciphertexts; the sequencer is a member and
//! learns nothing new by relaying.
//!
//! Every frame for a member's link is written to that link's outbox in the operation's transaction ([`outbox`], D-177):
//! the node delivers it directly or through the contact's mailbox and drops it once acknowledged.
//!
//! Not here yet (GROUPS.md §8): trust levels and taint for group messages (G3; no agent API reaches groups at all),
//! history summaries across members (G2, D-177 says what replaces them for now), the sequencer handover command (G5).

use antenna_groups::{Group, Invitee, Received, Suite};
use antenna_proto::control::code;
use antenna_proto::envelope::{LinkId, MessageId};
use antenna_proto::group::{
    GROUP_MESSAGE_ID_CONTEXT, GroupBody, GroupDecline, GroupDetails, GroupEnvelope,
    GroupEnvelopeCore, GroupFile, GroupFrame, GroupId, GroupInvite, GroupKeyPackage,
    GroupMessageType, GroupRole, GroupWelcome, MAX_KEY_PACKAGE, MAX_READ_REFS, MAX_WELCOME,
    MemberId, MemberRole, group_signed_bytes,
};
use rusqlite::{Connection, OptionalExtension, params};

use crate::error::{Error, Result};
use crate::store::Db;

/// Where a group stands on this node.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Status {
    /// A contact invited this node; its owner has not answered.
    Invited,
    /// The owner accepted; the KeyPackage went to the inviter and the Welcome has not come yet.
    Joining,
    /// A member.
    Member,
    /// This node left or was removed: the conversation stays as read-only history.
    Left,
}

impl Status {
    fn as_str(self) -> &'static str {
        match self {
            Status::Invited => "invited",
            Status::Joining => "joining",
            Status::Member => "member",
            Status::Left => "left",
        }
    }

    fn parse(s: &str) -> Result<Self> {
        Ok(match s {
            "invited" => Status::Invited,
            "joining" => Status::Joining,
            "member" => Status::Member,
            "left" => Status::Left,
            _ => return Err(Error::internal(format!("db: group status {s:?}"))),
        })
    }
}

/// A link control body this module asks the node to send (a signed link message of type `control`, only to a contact
/// whose node announced `groups/0`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LinkBody {
    /// An invitation.
    Invite(GroupInvite),
    /// The invitee's KeyPackage.
    KeyPackage(GroupKeyPackage),
    /// The Welcome for the invitee.
    Welcome(GroupWelcome),
    /// The invitee declined.
    Decline(GroupDecline),
    /// A member's word that it is the node at the other end of the link (PROTOCOL §28.12, D-224).
    Contact(antenna_proto::group::GroupContact),
}

/// Something the node must send after an operation.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Out {
    /// A control body inside the link with this contact.
    Link {
        /// The link.
        link: LinkId,
        /// What to send.
        body: LinkBody,
    },
    /// A group frame over the link with this contact (link request `group_frame`).
    Frame {
        /// The link.
        link: LinkId,
        /// The frame.
        frame: GroupFrame,
    },
}

/// A group in the list.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GroupInfo {
    /// The group.
    pub id: GroupId,
    /// Its name.
    pub name: String,
    /// Where it stands.
    pub status: Status,
    /// Members in the current epoch (0 before joining).
    pub members: usize,
    /// The current epoch (0 before joining).
    pub epoch: u64,
    /// True when this node orders membership changes.
    pub sequencer: bool,
}

/// A stored group message.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GroupMessage {
    /// Its ID.
    pub id: MessageId,
    /// The author.
    pub author: MemberId,
    /// True when this node wrote it.
    pub own: bool,
    /// The author's clock.
    pub ts: u64,
    /// The content.
    pub body: GroupBody,
    /// The message it answers, as its core carries it (PROTOCOL §34).
    pub reply: Option<antenna_proto::msgaction::ReplyRef>,
    /// Marked forwarded in its core (§34).
    pub fwd: bool,
}

/// The reply and forward marks of a message this node writes (PROTOCOL §34, D-215).
#[derive(Debug, Clone, Default)]
pub struct Marks {
    /// The message of the group it answers.
    pub reply: Option<antenna_proto::msgaction::ReplyRef>,
    /// Forwarded.
    pub fwd: bool,
}

/// What a received group frame did, for the window's events.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Arrived {
    /// A new message was stored.
    Message(MessageId),
    /// A duplicate of a stored message.
    Duplicate,
    /// Membership changed (a commit).
    Changed {
        /// Members added.
        added: usize,
        /// Members removed.
        removed: usize,
        /// This node was removed.
        self_removed: bool,
    },
    /// A member asked to leave; the sequencer commits it.
    Proposal,
    /// The frame came before what it depends on (a commit before its proposal, a frame of a later epoch): kept and
    /// applied when the group changes (PROTOCOL §28.3).
    Held,
    /// An admin asked for this member's removal (PROTOCOL §28.9): the sequencer commits it ([`remove`]).
    RemoveAsked(MemberId),
    /// This node, the sequencer, applied a role or name change of another admin: it settles that change for every
    /// member with its own ([`settle`], PROTOCOL §28.9).
    Settle(Settle),
    /// A role or name change of an admin this node, the sequencer, already took back, written before the author knew:
    /// not stored and not passed on; the sequencer settles what it was about with its own change ([`settle`]).
    Stale(Settle),
}

/// What the sequencer settles for every member: where admins' changes made at once were taken in different orders, its
/// own change, later than both, leaves every member with the sequencer's outcome (PROTOCOL §28.9).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Settle {
    /// This member's role (`admin` or `member`).
    Role(MemberId),
    /// The group's name.
    Name,
}

/// What became of a contact's invitation ([`on_invite`]).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Invited {
    /// Offered to the owner (new, or a repeated one that refreshes it).
    Offered,
    /// Not offered: the same contact's invitation to a group this node is in, left or blocked.
    Known,
    /// Another contact's invitation claims the ID of a group this node already knows (pending, joined or left): kept
    /// as a conflict the owner sees, never opened and never in place of the first (GROUPS.md §6).
    Claimed,
}

fn engine(e: antenna_groups::Error) -> Error {
    use antenna_groups::code as g;
    let c = match e.code {
        g::MALFORMED | g::UNSUPPORTED_SUITE => code::BAD_REQUEST,
        g::UNDECRYPTABLE => code::REJECTED,
        g::NOT_SEQUENCER | g::NOT_ALLOWED => code::FORBIDDEN,
        g::UNKNOWN_MEMBER => code::NOT_FOUND,
        g::INACTIVE => code::READ_ONLY,
        _ => code::INTERNAL,
    };
    Error::new(c, format!("group: {}", e.message))
}

fn not_found() -> Error {
    Error::new(code::NOT_FOUND, "no such group")
}

fn gid(bytes: Vec<u8>) -> Result<GroupId> {
    Ok(GroupId(bytes.try_into().map_err(|_| {
        Error::internal("db: group id is not 32 bytes")
    })?))
}

struct Row {
    name: String,
    suite: u16,
    status: Status,
    via_link: Option<LinkId>,
    state: Option<Vec<u8>>,
    my_n: u64,
}

fn row(conn: &Connection, g: &GroupId) -> Result<Option<Row>> {
    let r = conn
        .query_row(
            "SELECT name, suite, status, via_link, state, my_n FROM groups WHERE group_id = ?1",
            params![&g.0[..]],
            |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, i64>(1)?,
                    r.get::<_, String>(2)?,
                    r.get::<_, Option<Vec<u8>>>(3)?,
                    r.get::<_, Option<Vec<u8>>>(4)?,
                    r.get::<_, i64>(5)?,
                ))
            },
        )
        .optional()?;
    let Some((name, suite, status, via, state, my_n)) = r else {
        return Ok(None);
    };
    let via_link = match via {
        Some(v) => {
            Some(LinkId(v.try_into().map_err(|_| {
                Error::internal("db: link id is not 32 bytes")
            })?))
        }
        None => None,
    };
    Ok(Some(Row {
        name,
        suite: u16::try_from(suite).map_err(|_| Error::internal("db: suite"))?,
        status: Status::parse(&status)?,
        via_link,
        state,
        my_n: u64::try_from(my_n).map_err(|_| Error::internal("db: my_n"))?,
    }))
}

fn load_group(conn: &Connection, g: &GroupId) -> Result<(Row, Group)> {
    let r = row(conn, g)?.ok_or_else(not_found)?;
    if r.status != Status::Member && r.status != Status::Left {
        return Err(Error::new(
            code::FORBIDDEN,
            "not a member of this group yet",
        ));
    }
    let state = r
        .state
        .as_deref()
        .ok_or_else(|| Error::internal("db: group without state"))?;
    let group = Group::restore(state).map_err(engine)?;
    Ok((r, group))
}

fn save_group(conn: &Connection, g: &GroupId, group: &Group, status: Status) -> Result<()> {
    let state = group.save().map_err(engine)?;
    conn.execute(
        "UPDATE groups SET state = ?2, status = ?3 WHERE group_id = ?1",
        params![&g.0[..], &state[..], status.as_str()],
    )?;
    Ok(())
}

fn bind(conn: &Connection, g: &GroupId, member: &MemberId, link: Option<&LinkId>) -> Result<()> {
    conn.execute(
        "INSERT INTO group_members(group_id, member_id, link_id) VALUES (?1, ?2, ?3)
         ON CONFLICT(group_id, member_id) DO UPDATE SET link_id = coalesce(excluded.link_id, link_id)",
        params![&g.0[..], &member.0[..], link.map(|l| l.0.to_vec())],
    )?;
    Ok(())
}

fn member_links(conn: &Connection, g: &GroupId) -> Result<Vec<(MemberId, Option<LinkId>)>> {
    let mut st =
        conn.prepare("SELECT member_id, link_id FROM group_members WHERE group_id = ?1")?;
    let rows = st.query_map(params![&g.0[..]], |r| {
        Ok((r.get::<_, Vec<u8>>(0)?, r.get::<_, Option<Vec<u8>>>(1)?))
    })?;
    let mut out = Vec::new();
    for r in rows {
        let (m, l) = r?;
        let m = MemberId(m.try_into().map_err(|_| Error::internal("db: member id"))?);
        let l = match l {
            Some(l) => Some(LinkId(
                l.try_into().map_err(|_| Error::internal("db: link id"))?,
            )),
            None => None,
        };
        out.push((m, l));
    }
    Ok(out)
}

/// Frames of one MLS message to every other current member (or, for a commit, also to the members it removes):
/// over the link where there is one; to the sequencer with `relay_to` for the rest (D-156). Each frame is written to
/// its link's outbox in the caller's transaction (D-177), so it survives a restart and waits for the contact.
fn fan_out(
    conn: &Connection,
    g: &GroupId,
    group: &Group,
    to: &[MemberId],
    frame: &[u8],
) -> Result<Vec<Out>> {
    let out = fan_out_plan(conn, g, group, to, frame)?;
    persist(conn, &out, None)?;
    Ok(out)
}

/// Writes the frames among `outs` to their links' outboxes; `need`: a feature the contact must list.
fn persist(conn: &Connection, outs: &[Out], need: Option<&str>) -> Result<()> {
    for o in outs {
        if let Out::Frame { link, frame } = o {
            outbox::enqueue(conn, link, frame, need)?;
        }
    }
    Ok(())
}

fn fan_out_plan(
    conn: &Connection,
    g: &GroupId,
    group: &Group,
    to: &[MemberId],
    frame: &[u8],
) -> Result<Vec<Out>> {
    let links = member_links(conn, g)?;
    let link_of = |m: &MemberId| links.iter().find(|(id, _)| id == m).and_then(|(_, l)| *l);
    let me = MemberId(group.member_id());
    let mut out = Vec::new();
    let mut relay = Vec::new();
    for m in to.iter().filter(|m| **m != me) {
        match link_of(m) {
            Some(link) => out.push(Out::Frame {
                link,
                frame: GroupFrame {
                    group: *g,
                    frame: frame.to_vec(),
                    relay_to: Vec::new(),
                },
            }),
            None => relay.push(*m),
        }
    }
    if !relay.is_empty() {
        let seq = MemberId(group.sequencer().map_err(engine)?);
        let link = link_of(&seq)
            .ok_or_else(|| Error::new(code::NOT_FOUND, "no link with the group's sequencer"))?;
        // One frame per link: when the sequencer gets the frame anyway, the relay list rides on that frame.
        let direct = out.iter_mut().find_map(|o| match o {
            Out::Frame { link: l, frame } if *l == link => Some(frame),
            _ => None,
        });
        match direct {
            Some(f) => f.relay_to = relay,
            None => out.push(Out::Frame {
                link,
                frame: GroupFrame {
                    group: *g,
                    frame: frame.to_vec(),
                    relay_to: relay,
                },
            }),
        }
    }
    Ok(out)
}

fn members(group: &Group) -> Vec<MemberId> {
    group.members().into_iter().map(MemberId).collect()
}

/// Creates a group with this node as its only member and its sequencer. Returns its ID.
pub fn create(db: &mut Db, name: &str) -> Result<GroupId> {
    check_name(name)?;
    let group = Group::create(Suite::Classic).map_err(engine)?;
    let id = gid(group.id())?;
    let tx = db.tx()?;
    tx.execute(
        "INSERT INTO groups(group_id, name, suite, status, created_ms) VALUES (?1, ?2, ?3, 'member', ?4)",
        params![&id.0[..], name, group.suite().code(), crate::now_ms() as i64],
    )?;
    let me = MemberId(group.member_id());
    bind(&tx, &id, &me, None)?;
    save_group(&tx, &id, &group, Status::Member)?;
    admins::set_creator(&tx, &id, &me)?;
    events::record(&tx, &id, events::Change::Created, &me, None, None, None)?;
    tx.commit()?;
    Ok(id)
}

fn check_name(name: &str) -> Result<()> {
    let inv = GroupInvite {
        group: GroupId([0; 32]),
        name: name.to_owned(),
        suite: 0,
        members: 0,
        by_link: false,
    };
    inv.check().map_err(|_| {
        Error::new(
            code::BAD_REQUEST,
            "a group name is 1…128 bytes without control characters",
        )
    })
}

/// The sequencer invites a contact (D-155: only the sequencer adds, and only its own contacts). `by_link`: the contact
/// opened this group's link, and its node joins at once ([`link`]); only for a node with `groups-link/1`.
pub fn invite(db: &mut Db, g: &GroupId, link: &LinkId, by_link: bool) -> Result<Vec<Out>> {
    let tx = db.tx()?;
    let (r, group) = load_group(&tx, g)?;
    if !group.is_active() {
        return Err(Error::new(code::READ_ONLY, "not a member any more"));
    }
    if !group.is_sequencer() {
        return Err(Error::new(
            code::FORBIDDEN,
            "only the group's sequencer adds members",
        ));
    }
    tx.execute(
        "INSERT OR REPLACE INTO group_invites(group_id, link_id, created_ms) VALUES (?1, ?2, ?3)",
        params![&g.0[..], &link.0[..], crate::now_ms() as i64],
    )?;
    tx.commit()?;
    let members = u32::try_from(group.members().len()).unwrap_or(u32::MAX);
    Ok(vec![Out::Link {
        link: *link,
        body: LinkBody::Invite(GroupInvite {
            group: *g,
            name: r.name,
            suite: group.suite().code(),
            members,
            by_link,
        }),
    }])
}

/// A contact's invitation arrived over its link. Stored for the owner's answer; nothing is sent.
///
/// A group ID is the creator's word: anyone who learned one can invite to a group of their own under it. So an
/// invitation to an ID this node already knows from another contact (or made itself) never replaces the first one (the
/// KeyPackage would go to that contact) and is never dropped unseen: it is kept as a claim, one line per contact
/// ([`Invited::Claimed`]).
pub fn on_invite(db: &mut Db, from: &LinkId, inv: &GroupInvite) -> Result<Invited> {
    inv.check()
        .map_err(|_| Error::new(code::BAD_REQUEST, "group invitation out of bounds"))?;
    Suite::from_code(inv.suite).map_err(engine)?;
    let tx = db.tx()?;
    if let Some(r) = row(&tx, &inv.group)? {
        if r.via_link.as_ref() != Some(from) {
            events::record_claim(&tx, &inv.group, from)?;
            tx.commit()?;
            return Ok(Invited::Claimed);
        }
        // A repeated invitation refreshes a pending one; a group this node is in, or left, is not reopened by it.
        if r.status != Status::Invited {
            return Ok(Invited::Known);
        }
    }
    tx.execute(
        "INSERT INTO groups(group_id, name, suite, status, via_link, created_ms, invite_members)
         VALUES (?1, ?2, ?3, 'invited', ?4, ?5, ?6)
         ON CONFLICT(group_id) DO UPDATE SET name = excluded.name, invite_members = excluded.invite_members",
        params![
            &inv.group.0[..],
            inv.name,
            inv.suite,
            &from.0[..],
            crate::now_ms() as i64,
            inv.members
        ],
    )?;
    tx.commit()?;
    Ok(Invited::Offered)
}

/// The owner accepts an invitation: a fresh member key and KeyPackage for this group go to the inviter.
pub fn accept(db: &mut Db, g: &GroupId) -> Result<Vec<Out>> {
    let tx = db.tx()?;
    let r = row(&tx, g)?.ok_or_else(not_found)?;
    if r.status != Status::Invited {
        return Err(Error::new(
            code::BAD_REQUEST,
            "no pending invitation to this group",
        ));
    }
    let link = r
        .via_link
        .ok_or_else(|| Error::internal("db: invitation without a link"))?;
    let suite = Suite::from_code(r.suite).map_err(engine)?;
    let (invitee, kp) = Invitee::new(suite).map_err(engine)?;
    let state = invitee.save().map_err(engine)?;
    tx.execute(
        "UPDATE groups SET status = 'joining', state = ?2 WHERE group_id = ?1",
        params![&g.0[..], &state[..]],
    )?;
    tx.commit()?;
    Ok(vec![Out::Link {
        link,
        body: LinkBody::KeyPackage(GroupKeyPackage {
            group: *g,
            key_package: kp,
        }),
    }])
}

/// The owner declines an invitation.
pub fn decline(db: &mut Db, g: &GroupId) -> Result<Vec<Out>> {
    let tx = db.tx()?;
    let r = row(&tx, g)?.ok_or_else(not_found)?;
    if r.status != Status::Invited {
        return Err(Error::new(
            code::BAD_REQUEST,
            "no pending invitation to this group",
        ));
    }
    // A phone's split store keeps these in the history's file, where no cascade from `groups` reaches (D-164)
    for t in ["group_messages", "group_events", "group_pending"] {
        tx.execute(
            &format!("DELETE FROM {t} WHERE group_id = ?1"),
            params![&g.0[..]],
        )?;
    }
    tx.execute("DELETE FROM groups WHERE group_id = ?1", params![&g.0[..]])?;
    tx.commit()?;
    Ok(r.via_link
        .map(|link| Out::Link {
            link,
            body: LinkBody::Decline(GroupDecline { group: *g }),
        })
        .into_iter()
        .collect())
}

/// The sequencer received a KeyPackage over the link it invited: it commits the add, sends the commit to the members
/// and the Welcome back over the same link. A KeyPackage from a link that was not invited is refused.
pub fn on_key_package(db: &mut Db, from: &LinkId, kp: &GroupKeyPackage) -> Result<Vec<Out>> {
    if kp.key_package.len() > MAX_KEY_PACKAGE {
        return Err(Error::new(code::TOO_LARGE, "key package too large"));
    }
    let tx = db.tx()?;
    let invited = tx
        .query_row(
            "SELECT 1 FROM group_invites WHERE group_id = ?1 AND link_id = ?2",
            params![&kp.group.0[..], &from.0[..]],
            |_| Ok(()),
        )
        .optional()?
        .is_some();
    if !invited {
        return Err(Error::new(
            code::FORBIDDEN,
            "no invitation to this group went to this contact",
        ));
    }
    let (_, mut group) = load_group(&tx, &kp.group)?;
    let before = members(&group);
    let commit = group.add(&[&kp.key_package]).map_err(engine)?;
    let welcome = commit
        .welcome
        .clone()
        .ok_or_else(|| Error::internal("add without a Welcome"))?;
    let me = MemberId(group.member_id());
    for m in &commit.added {
        bind(&tx, &kp.group, &MemberId(*m), Some(from))?;
        events::record(
            &tx,
            &kp.group,
            events::Change::Added,
            &MemberId(*m),
            Some(from),
            Some(&me),
            None,
        )?;
    }
    tx.execute(
        "DELETE FROM group_invites WHERE group_id = ?1 AND link_id = ?2",
        params![&kp.group.0[..], &from.0[..]],
    )?;
    save_group(&tx, &kp.group, &group, Status::Member)?;
    outbox::keep_commit(&tx, &kp.group, group.epoch(), &commit.frame)?;
    let mut out = fan_out(&tx, &kp.group, &group, &before, &commit.frame)?;
    tx.commit()?;
    out.push(Out::Link {
        link: *from,
        body: LinkBody::Welcome(GroupWelcome {
            group: kp.group,
            welcome,
        }),
    });
    Ok(out)
}

/// The Welcome arrived from the contact this node sent its KeyPackage to: the node joins. Only the sequencer invites,
/// over its own link, and adds (D-155), so the inviter is bound as the sequencer's member; a Welcome the named
/// sequencer did not make itself (another member's add, or one naming this node or a non-member as the sequencer) is
/// refused by the engine (`Invitee::join`, GROUPS.md §6) and the invitation keeps waiting.
///
/// Frames that came while this node was joining (the link's control message and the group's frames travel apart) are
/// applied now, in arrival order; what they did is returned.
pub fn on_welcome(db: &mut Db, from: &LinkId, w: &GroupWelcome) -> Result<Vec<Arrived>> {
    if w.welcome.len() > MAX_WELCOME {
        return Err(Error::new(code::TOO_LARGE, "welcome too large"));
    }
    let tx = db.tx()?;
    let r = row(&tx, &w.group)?.ok_or_else(not_found)?;
    if r.status != Status::Joining || r.via_link.as_ref() != Some(from) {
        return Err(Error::new(
            code::FORBIDDEN,
            "no KeyPackage for this group went to this contact",
        ));
    }
    let invitee = Invitee::restore(r.state.as_deref().unwrap_or_default()).map_err(engine)?;
    let group = invitee.join(&w.welcome).map_err(engine)?;
    if gid(group.id())? != w.group {
        return Err(Error::new(
            code::BAD_REQUEST,
            "the Welcome is for another group",
        ));
    }
    let seq = MemberId(group.sequencer().map_err(engine)?);
    for m in members(&group) {
        bind(&tx, &w.group, &m, (m == seq).then_some(from))?;
    }
    admins::set_creator(&tx, &w.group, &seq)?;
    events::record(
        &tx,
        &w.group,
        events::Change::Joined,
        &MemberId(group.member_id()),
        None,
        Some(&seq),
        Some(from),
    )?;
    let mut group = group;
    let mut arrived = Vec::new();
    held::replay(&tx, &w.group, &mut group, &mut arrived)?;
    let status = if group.is_active() {
        Status::Member
    } else {
        Status::Left
    };
    save_group(&tx, &w.group, &group, status)?;
    tx.commit()?;
    Ok(arrived)
}

/// The invitee's owner declined: the sequencer forgets the pending invitation.
pub fn on_decline(db: &mut Db, from: &LinkId, d: &GroupDecline) -> Result<()> {
    db.conn().execute(
        "DELETE FROM group_invites WHERE group_id = ?1 AND link_id = ?2",
        params![&d.group.0[..], &from.0[..]],
    )?;
    Ok(())
}

fn last_message(conn: &Connection, g: &GroupId) -> Result<Option<(MessageId, u64)>> {
    let r = conn
        .query_row(
            "SELECT id, lamport FROM group_messages WHERE group_id = ?1 AND kind != 'read'
             ORDER BY lamport DESC, seq DESC LIMIT 1",
            params![&g.0[..]],
            |r| Ok((r.get::<_, Vec<u8>>(0)?, r.get::<_, i64>(1)?)),
        )
        .optional()?;
    match r {
        Some((id, l)) => Ok(Some((
            MessageId(
                id.try_into()
                    .map_err(|_| Error::internal("db: message id"))?,
            ),
            u64::try_from(l).map_err(|_| Error::internal("db: lamport"))?,
        ))),
        None => Ok(None),
    }
}

/// Stores a message with the clock this node orders it by (`clock`, §28.4: the one it computed, not the author's word).
fn store_message(
    conn: &Connection,
    g: &GroupId,
    env: &GroupEnvelope,
    core: &GroupEnvelopeCore,
    clock: u64,
    epoch: u64,
) -> Result<bool> {
    let kind = match core.kind {
        GroupMessageType::Text => "text",
        GroupMessageType::File => "file",
        GroupMessageType::Details => "details",
        GroupMessageType::Role => "role",
        GroupMessageType::Read => "read",
        GroupMessageType::Call => "call",
        GroupMessageType::Edit => "edit",
        GroupMessageType::Delete => "delete",
    };
    let n = conn.execute(
        "INSERT OR IGNORE INTO group_messages(group_id, id, author, n, lamport, epoch, ts, kind, envelope)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
        params![
            &g.0[..],
            &env.id.0[..],
            &core.author.0[..],
            core.n as i64,
            i64::try_from(clock).unwrap_or(i64::MAX),
            epoch as i64,
            core.ts as i64,
            kind,
            antenna_proto::to_cbor(env)?,
        ],
    )?;
    Ok(n == 1)
}

/// Writes, signs and encrypts one message of this node; `need`: a feature a member link must list for the frame to
/// go to it (D-175).
fn send(
    db: &mut Db,
    g: &GroupId,
    kind: GroupMessageType,
    body: GroupBody,
    need: Option<&str>,
) -> Result<(MessageId, Vec<Out>)> {
    send_marked(db, g, kind, body, need, Marks::default())
}

/// Every member link this node has lists `feature` (a member reached only through the sequencer counts as its link).
fn members_take(db: &Db, g: &GroupId, feature: &str) -> Result<bool> {
    let (_, group) = load_group(db.conn(), g)?;
    let me = MemberId(group.member_id());
    for (m, link) in member_links(db.conn(), g)? {
        if m == me {
            continue;
        }
        let Some(link) = link else { continue };
        if !db
            .peer_features(&link)?
            .is_some_and(|f| f.iter().any(|x| x == feature))
        {
            return Ok(false);
        }
    }
    Ok(true)
}

/// [`send`] with the reply and forward marks (PROTOCOL §34): in the core only when every member's node takes them (an
/// older one would refuse the whole message); this node keeps them in its own view either way.
fn send_marked(
    db: &mut Db,
    g: &GroupId,
    kind: GroupMessageType,
    body: GroupBody,
    need: Option<&str>,
    marks: Marks,
) -> Result<(MessageId, Vec<Out>)> {
    let marked = marks.reply.is_some() || marks.fwd;
    let wire = marked && members_take(db, g, antenna_proto::msgaction::FEATURE_MSG_ACTIONS)?;
    let tx = db.tx()?;
    let (r, mut group) = load_group(&tx, g)?;
    let author = MemberId(group.member_id());
    let last = last_message(&tx, g)?;
    let n = r
        .my_n
        .checked_add(1)
        .ok_or_else(|| Error::internal("group counter"))?;
    let sequencer = group.sequencer().ok().map(MemberId);
    // A role or details change also names the change it replaces: every member that has it orders this one after it
    // (§28.4); its clock is at most the newest's, so the clock below stays 1 + the newest
    let mut parents: Vec<MessageId> = last.map(|(id, _)| vec![id]).unwrap_or_default();
    if let Some(r) = clock::replaces(&tx, g, &body, sequencer.as_ref())?
        && !parents.contains(&r)
    {
        parents.push(r);
        parents.sort_by_key(|m| m.0);
    }
    let core = GroupEnvelopeCore {
        salt: antenna_files::crypt::random_bytes::<32>(),
        group: *g,
        author,
        parents,
        // Never past the bound, so a group whose clock reached it still writes (§28.4)
        lamport: antenna_proto::group::send_clock(last.map(|(_, l)| l)),
        ts: crate::now_ms(),
        n,
        kind,
        body,
        reply: marks.reply.clone().filter(|_| wire),
        fwd: (marks.fwd && wire).then_some(true),
    };
    core.check()
        .map_err(|e| Error::new(code::BAD_REQUEST, format!("group message: {e:?}")))?;
    let core_bytes = antenna_proto::to_cbor(&core)?;
    let id = MessageId(blake3::derive_key(GROUP_MESSAGE_ID_CONTEXT, &core_bytes));
    let sig = group
        .sign_app(&group_signed_bytes(g, n, &core_bytes))
        .map_err(engine)?;
    let env = GroupEnvelope {
        id,
        core: core_bytes,
        sig,
    };
    let frame = group
        .encrypt(&antenna_proto::to_cbor(&env)?)
        .map_err(engine)?;
    store_message(&tx, g, &env, &core, core.lamport, group.epoch())?;
    if marked {
        crate::msgactions::record_meta(&tx, &g.0, &id, marks.reply.as_ref(), marks.fwd)?;
    }
    crate::msgactions::store_group(&tx, g, &core)?;
    let change = clock::Change::new(
        core.lamport,
        &author,
        sequencer.as_ref(),
        &id,
        &core.parents,
    );
    details::apply(&tx, g, &core, &change, None, true)?;
    admins::apply(&tx, g, &core, &change, &member_links(&tx, g)?)?;
    tx.execute(
        "UPDATE groups SET my_n = ?2 WHERE group_id = ?1",
        params![&g.0[..], n as i64],
    )?;
    save_group(&tx, g, &group, Status::Member)?;
    let out = fan_out_plan(&tx, g, &group, &members(&group), &frame)?;
    // Texts and files carry delivery marks (D-191); details, roles and read marks are not shown as messages
    if matches!(core.kind, GroupMessageType::Text | GroupMessageType::File) {
        marks::persist(&tx, g, &id, &author, &out)?;
    } else {
        persist(&tx, &out, need)?;
    }
    tx.commit()?;
    Ok((id, out))
}

/// Sends a text to the group.
pub fn send_text(db: &mut Db, g: &GroupId, text: &str) -> Result<(MessageId, Vec<Out>)> {
    send_text_marked(db, g, text, Marks::default())
}

/// Sends a text to the group that answers a message of it or was forwarded (PROTOCOL §34).
pub fn send_text_marked(
    db: &mut Db,
    g: &GroupId,
    text: &str,
    marks: Marks,
) -> Result<(MessageId, Vec<Out>)> {
    send_marked(
        db,
        g,
        GroupMessageType::Text,
        GroupBody::Text(text.to_owned()),
        None,
        marks,
    )
}

/// The author's new text of one of its texts, or its deletion for everyone (PROTOCOL §34, D-215): the caller checked
/// whose message it is and that it is in time. Goes only over links whose node lists `msg-actions/0`.
pub fn send_action(db: &mut Db, g: &GroupId, body: GroupBody) -> Result<(MessageId, Vec<Out>)> {
    let kind = match &body {
        GroupBody::Edit(_) => GroupMessageType::Edit,
        GroupBody::Delete(_) => GroupMessageType::Delete,
        _ => return Err(Error::internal("not an edit or a deletion")),
    };
    {
        let (_, group) = load_group(db.conn(), g)?;
        if !group.is_active() {
            return Err(Error::new(code::READ_ONLY, "not a member any more"));
        }
    }
    send(
        db,
        g,
        kind,
        body,
        Some(antenna_proto::msgaction::FEATURE_MSG_ACTIONS),
    )
}

/// This node's member ID in the group.
pub fn my_member(db: &Db, g: &GroupId) -> Result<MemberId> {
    let (_, group) = load_group(db.conn(), g)?;
    Ok(MemberId(group.member_id()))
}

/// The admin renames the group, sets its photo or removes it (PROTOCOL §28.8, D-175). Only the sequencer; the frame
/// goes only over links whose node lists `groups-details/1` (an older member would refuse the unknown body: it keeps
/// the old name until it updates). `photo`: the JPEG the node already rebuilt from the owner's file.
pub fn send_details(
    db: &mut Db,
    g: &GroupId,
    details: GroupDetails,
) -> Result<(MessageId, Vec<Out>)> {
    if !details.valid() {
        return Err(Error::new(
            code::BAD_REQUEST,
            "a group name is 1…128 bytes without control characters, a photo at most 64 KiB",
        ));
    }
    let need = {
        let (_, group) = load_group(db.conn(), g)?;
        let me = MemberId(group.member_id());
        let sequencer = group.sequencer().ok().map(MemberId);
        if !admins::is_admin(db.conn(), g, &me, sequencer.as_ref())? {
            return Err(Error::new(
                code::FORBIDDEN,
                "only the group's admins change its name and photo",
            ));
        }
        // A node without groups-info/1 takes details only from the sequencer (D-197)
        if group.is_sequencer() {
            antenna_proto::group::FEATURE_GROUPS_DETAILS
        } else {
            antenna_proto::group::FEATURE_GROUPS_INFO
        }
    };
    send(
        db,
        g,
        GroupMessageType::Details,
        GroupBody::Details(Box::new(details)),
        Some(need),
    )
}

/// Sends a file to the group: its ciphertext was made and stored once (`xfile/0`, §19); here only the manifest and
/// the secret go out, in one MLS message every member decrypts (PROTOCOL §28.5, D-156). `fwd`: forwarded (§34).
pub fn send_file(
    db: &mut Db,
    g: &GroupId,
    file: GroupFile,
    fwd: bool,
) -> Result<(MessageId, Vec<Out>)> {
    send_marked(
        db,
        g,
        GroupMessageType::File,
        GroupBody::File(Box::new(file)),
        None,
        Marks { reply: None, fwd },
    )
}

/// An admin sets a member's role, or asks for their removal (PROTOCOL §28.9, D-197). Only an admin; never against the
/// sequencer (the creator stays an admin); goes only over links whose node lists `groups-info/1`. A removal by the
/// sequencer itself is [`remove`], not a message.
pub fn send_role(
    db: &mut Db,
    g: &GroupId,
    member: &MemberId,
    role: MemberRole,
) -> Result<(MessageId, Vec<Out>)> {
    {
        let conn = db.conn();
        let (_, group) = load_group(conn, g)?;
        if !group.is_active() {
            return Err(Error::new(code::READ_ONLY, "not a member any more"));
        }
        let me = MemberId(group.member_id());
        let sequencer = group.sequencer().ok().map(MemberId);
        if !admins::is_admin(conn, g, &me, sequencer.as_ref())? {
            return Err(Error::new(
                code::FORBIDDEN,
                "only the group's admins do that",
            ));
        }
        if !members(&group).contains(member) {
            return Err(Error::new(code::NOT_FOUND, "no such member"));
        }
        if sequencer.as_ref() == Some(member) && role != MemberRole::Admin {
            return Err(Error::new(
                code::BAD_REQUEST,
                "the group's creator is always an admin",
            ));
        }
        if *member == me && role == MemberRole::Removed {
            return Err(Error::new(code::BAD_REQUEST, "to go, leave the group"));
        }
    }
    send(
        db,
        g,
        GroupMessageType::Role,
        GroupBody::Role(GroupRole {
            member: *member,
            role,
        }),
        Some(antenna_proto::group::FEATURE_GROUPS_INFO),
    )
}

/// The sequencer tells the members it just added who the other admins are (they see no older messages, GROUPS.md §5):
/// the `role` of each admin again. Nothing when there is none.
pub fn reannounce_admins(db: &mut Db, g: &GroupId) -> Result<Vec<Out>> {
    let made = {
        let (_, group) = load_group(db.conn(), g)?;
        if !group.is_sequencer() || !group.is_active() {
            return Ok(Vec::new());
        }
        let current = members(&group);
        admins::made_admins(db.conn(), g)?
            .into_iter()
            .filter(|m| current.contains(m))
            .collect::<Vec<_>>()
    };
    let mut outs = Vec::new();
    for m in made {
        outs.extend(send_role(db, g, &m, MemberRole::Admin)?.1);
    }
    Ok(outs)
}

/// The sequencer settles another admin's change for every member (PROTOCOL §28.9): it writes, as its own, the role
/// or the name that holds on this node now. A member's node authorizes an admin's change against the admins it knows
/// when the change arrives, so two admins who change each other's roles at once are taken in different orders on
/// different nodes; the sequencer's change comes after both (its clock is newer, and it names the change it replaces),
/// and every member, of this release or an older one, applies it, so all end with the sequencer's outcome. Nothing when
/// this node is not the sequencer, the member is gone, or the role is the sequencer's own.
pub fn settle(db: &mut Db, g: &GroupId, what: &Settle) -> Result<Vec<Out>> {
    let (member, role, name) = {
        let conn = db.conn();
        let (r, group) = load_group(conn, g)?;
        if !group.is_sequencer() || !group.is_active() {
            return Ok(Vec::new());
        }
        let me = MemberId(group.member_id());
        match what {
            Settle::Role(m) => {
                if *m == me || !members(&group).contains(m) {
                    return Ok(Vec::new());
                }
                let role = if admins::is_admin(conn, g, m, Some(&me))? {
                    MemberRole::Admin
                } else {
                    MemberRole::Member
                };
                (Some(*m), role, None)
            }
            Settle::Name => (None, MemberRole::Member, Some(r.name)),
        }
    };
    match (member, name) {
        (Some(m), _) => Ok(send_role(db, g, &m, role)?.1),
        (None, Some(name)) => Ok(send_details(
            db,
            g,
            GroupDetails {
                name: Some(name),
                photo: None,
                photo_removed: false,
            },
        )?
        .1),
        (None, None) => Ok(Vec::new()),
    }
}

/// The owner's opened chat showed the members' messages up to `up_to` (CONTROL §40 `group_read`): a `read` message
/// names those not told yet, the newest [`MAX_READ_REFS`] of them (PROTOCOL §28.10, D-198). `None`: nothing new to tell.
/// Goes only over links whose node lists `groups-info/1`.
pub fn send_read(
    db: &mut Db,
    g: &GroupId,
    up_to: &MessageId,
) -> Result<Option<(MessageId, Vec<Out>)>> {
    let (told, through, ids) = {
        let conn = db.conn();
        let (_, group) = load_group(conn, g)?;
        if !group.is_active() {
            return Ok(None);
        }
        let me = MemberId(group.member_id());
        let through: i64 = conn
            .query_row(
                "SELECT seq FROM group_messages WHERE group_id = ?1 AND id = ?2",
                params![&g.0[..], &up_to.0[..]],
                |r| r.get(0),
            )
            .optional()?
            .ok_or_else(|| Error::new(code::NOT_FOUND, "no such message in this group"))?;
        let told: i64 = conn.query_row(
            "SELECT read_told FROM groups WHERE group_id = ?1",
            params![&g.0[..]],
            |r| r.get(0),
        )?;
        let mut st = conn.prepare(
            "SELECT id FROM group_messages WHERE group_id = ?1 AND seq > ?2 AND seq <= ?3 AND author != ?4
             AND kind IN ('text', 'file') ORDER BY seq DESC LIMIT ?5",
        )?;
        let mut ids: Vec<MessageId> = st
            .query_map(
                params![&g.0[..], told, through, &me.0[..], MAX_READ_REFS as i64],
                |r| r.get::<_, Vec<u8>>(0),
            )?
            .map(|r| {
                r.map_err(Error::from).and_then(|b| {
                    Ok(MessageId(b.try_into().map_err(|_| {
                        Error::internal("db: message id is not 32 bytes")
                    })?))
                })
            })
            .collect::<Result<_>>()?;
        ids.sort_by_key(|m| m.0);
        (told, through, ids)
    };
    if through <= told {
        return Ok(None);
    }
    // Switched off (D-200): what is read now counts as told and is never sent
    let sent = if ids.is_empty() || !crate::profile::receipts_on(db.conn()) {
        None
    } else {
        Some(send(
            db,
            g,
            GroupMessageType::Read,
            GroupBody::Read(ids),
            Some(antenna_proto::group::FEATURE_GROUPS_INFO),
        )?)
    };
    db.conn().execute(
        "UPDATE groups SET read_told = max(read_told, ?2) WHERE group_id = ?1",
        params![&g.0[..], through],
    )?;
    Ok(sent)
}

/// The owner mutes or blocks the group (CONTROL §40 `group_set`, D-197). Blocking leaves a group this node is in (the
/// leave proposal goes out), declines an invitation (the inviter is told) and keeps the group as left history, so a
/// new invitation to it is refused; it also mutes. Returns what to send.
pub fn set_flags(
    db: &mut Db,
    g: &GroupId,
    muted: Option<bool>,
    blocked: Option<bool>,
) -> Result<Vec<Out>> {
    let r = row(db.conn(), g)?.ok_or_else(not_found)?;
    let mut outs = Vec::new();
    if blocked == Some(true) {
        match r.status {
            Status::Member => {
                if load_group(db.conn(), g)?.1.is_active() {
                    outs = leave(db, g)?;
                }
            }
            Status::Invited => {
                outs = r
                    .via_link
                    .map(|link| Out::Link {
                        link,
                        body: LinkBody::Decline(GroupDecline { group: *g }),
                    })
                    .into_iter()
                    .collect();
                db.conn().execute(
                    "UPDATE groups SET status = 'left' WHERE group_id = ?1",
                    params![&g.0[..]],
                )?;
            }
            Status::Joining | Status::Left => {}
        }
    }
    let conn = db.conn();
    if let Some(b) = blocked {
        conn.execute(
            "UPDATE groups SET blocked = ?2 WHERE group_id = ?1",
            params![&g.0[..], b],
        )?;
    }
    let mute = muted.or(blocked.filter(|b| *b));
    if let Some(m) = mute {
        conn.execute(
            "UPDATE groups SET muted = ?2 WHERE group_id = ?1",
            params![&g.0[..], m],
        )?;
    }
    Ok(outs)
}

/// The owner's flags of a group: muted, blocked.
pub fn flags(db: &Db, g: &GroupId) -> Result<(bool, bool)> {
    Ok(db.conn().query_row(
        "SELECT muted, blocked FROM groups WHERE group_id = ?1",
        params![&g.0[..]],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )?)
}

/// The sequencer removes a member. The commit goes to every member of the old epoch, the removed one included.
pub fn remove(db: &mut Db, g: &GroupId, member: &MemberId) -> Result<Vec<Out>> {
    let tx = db.tx()?;
    let (_, mut group) = load_group(&tx, g)?;
    let before = members(&group);
    let commit = group.remove(&[member.0]).map_err(engine)?;
    save_group(&tx, g, &group, Status::Member)?;
    outbox::keep_commit(&tx, g, group.epoch(), &commit.frame)?;
    let out = fan_out(&tx, g, &group, &before, &commit.frame)?;
    removal_lines(&tx, g, &commit.removed, &MemberId(group.member_id()))?;
    forget(&tx, g, &commit.removed)?;
    tx.commit()?;
    Ok(out)
}

/// The sequencer refreshes its own leaf (GROUPS.md §2.5, post-compromise healing): a commit that opens a new epoch
/// for every member and changes nobody. The daily schedule is stage G5; here it is the operation, also what tests use
/// to move a group through epochs.
pub fn update_keys(db: &mut Db, g: &GroupId) -> Result<Vec<Out>> {
    let tx = db.tx()?;
    let (_, mut group) = load_group(&tx, g)?;
    if !group.is_sequencer() {
        return Err(Error::new(
            code::FORBIDDEN,
            "only the group's sequencer commits",
        ));
    }
    let commit = group.self_update().map_err(engine)?;
    save_group(&tx, g, &group, Status::Member)?;
    outbox::keep_commit(&tx, g, group.epoch(), &commit.frame)?;
    let out = fan_out(&tx, g, &group, &members(&group), &commit.frame)?;
    tx.commit()?;
    Ok(out)
}

/// A member asks to leave: the proposal goes to the sequencer, which passes it on to every member and commits it.
/// `relay_to` names every other member, so a sequencer of an older build, which passes a frame on only to the members
/// named, still reaches everyone; a direct copy to a member who is a contact would only come twice (D-167 as amended
/// 2026-12-07).
pub fn leave(db: &mut Db, g: &GroupId) -> Result<Vec<Out>> {
    let tx = db.tx()?;
    let (_, mut group) = load_group(&tx, g)?;
    let frame = group.propose_leave().map_err(engine)?;
    save_group(&tx, g, &group, Status::Member)?;
    let me = MemberId(group.member_id());
    events::mark_leaving(&tx, g, &me)?;
    let seq = MemberId(group.sequencer().map_err(engine)?);
    let link = member_links(&tx, g)?
        .into_iter()
        .find(|(m, _)| *m == seq)
        .and_then(|(_, l)| l)
        .ok_or_else(|| Error::new(code::NOT_FOUND, "no link with the group's sequencer"))?;
    let out = vec![Out::Frame {
        link,
        frame: GroupFrame {
            group: *g,
            frame,
            relay_to: members(&group)
                .into_iter()
                .filter(|m| *m != me && *m != seq)
                .collect(),
        },
    }];
    persist(&tx, &out, None)?;
    tx.commit()?;
    Ok(out)
}

/// The sequencer commits the stored proposals (members who asked to leave). The node calls it after a frame
/// returned [`Arrived::Proposal`].
pub fn commit_pending(db: &mut Db, g: &GroupId) -> Result<Vec<Out>> {
    let tx = db.tx()?;
    let (_, mut group) = load_group(&tx, g)?;
    if !group.is_sequencer() {
        return Ok(Vec::new());
    }
    let before = members(&group);
    let Some(commit) = group.commit_pending().map_err(engine)? else {
        return Ok(Vec::new());
    };
    save_group(&tx, g, &group, Status::Member)?;
    outbox::keep_commit(&tx, g, group.epoch(), &commit.frame)?;
    let out = fan_out(&tx, g, &group, &before, &commit.frame)?;
    removal_lines(&tx, g, &commit.removed, &MemberId(group.member_id()))?;
    forget(&tx, g, &commit.removed)?;
    tx.commit()?;
    Ok(out)
}

/// The system lines of a commit's removals, before [`forget`] drops the members' links. `by`: the sequencer.
fn removal_lines(
    conn: &Connection,
    g: &GroupId,
    removed: &[antenna_groups::MemberId],
    by: &MemberId,
) -> Result<()> {
    let links = member_links(conn, g)?;
    let link_of = |m: &MemberId| links.iter().find(|(id, _)| id == m).and_then(|(_, l)| *l);
    let by_link = link_of(by);
    for m in removed {
        let m = MemberId(*m);
        events::record_removal(conn, g, &m, link_of(&m).as_ref(), by, by_link.as_ref())?;
    }
    Ok(())
}

/// Drops removed members from the delivery list (after the commit that removes them went out to them).
fn forget(conn: &Connection, g: &GroupId, removed: &[antenna_groups::MemberId]) -> Result<()> {
    admins::forget(
        conn,
        g,
        &removed.iter().map(|m| MemberId(*m)).collect::<Vec<_>>(),
    )?;
    for m in removed {
        conn.execute(
            "DELETE FROM group_members WHERE group_id = ?1 AND member_id = ?2",
            params![&g.0[..], &m[..]],
        )?;
        contacts::forget(conn, g, &MemberId(*m))?;
    }
    Ok(())
}

/// A group frame arrived over the link with `from`. Processes it (when this node is a member) and, at the sequencer,
/// once it applied, passes it on to the members in `relay_to` (current members only, never back to the sender's link). What it did
/// comes first in the list; frames held earlier that it unblocked follow, in the order they apply.
pub fn on_frame(db: &mut Db, from: &LinkId, f: &GroupFrame) -> Result<(Vec<Arrived>, Vec<Out>)> {
    let tx = db.tx()?;
    let r = frame_in(&tx, from, f)?;
    tx.commit()?;
    Ok(r)
}

/// [`on_frame`] for item `seq` of the contact's numbering (D-177): applied and marked processed in one transaction.
/// A refusal for good marks it processed too (it would be refused the same way again) and is returned; a temporary
/// one ([`temporary`]) leaves it waiting.
pub fn on_item_frame(
    db: &mut Db,
    from: &LinkId,
    seq: u64,
    f: &GroupFrame,
) -> Result<(Vec<Arrived>, Vec<Out>)> {
    let tx = db.tx()?;
    match frame_in(&tx, from, f) {
        Ok(r) => {
            outbox::done_in(&tx, from, seq)?;
            tx.commit()?;
            Ok(r)
        }
        Err(e) => {
            drop(tx);
            if !temporary(&e) {
                outbox::done_in(db.conn(), from, seq)?;
            }
            Err(e)
        }
    }
}

/// A refusal that means "not now": the held frames are at their bound, or the database failed. The item waits.
pub fn temporary(e: &Error) -> bool {
    e.code == code::TOO_LARGE || e.code == code::INTERNAL
}

/// Whether a contact's item waits behind an earlier item of its own group that waits (`waiting`: those groups, each
/// with this node's epoch of it when its item had to wait, `None` when unknown). An item of an epoch the node has
/// reached goes on: the items that wait claim later epochs or name a proposal that has not come, so it cannot depend
/// on them, and it may be what they wait for (a proposal or a commit resent on `want`). An item whose epoch cannot be
/// read goes on to be refused (D-167 as amended 2026-12-07).
pub fn waits(waiting: &[(GroupId, Option<u64>)], f: &GroupFrame) -> bool {
    waiting.iter().any(|(g, epoch)| {
        *g == f.group
            && match epoch {
                None => true,
                Some(e) => Group::claimed_epoch(&f.frame).is_ok_and(|c| c > *e),
            }
    })
}

fn frame_in(tx: &Connection, from: &LinkId, f: &GroupFrame) -> Result<(Vec<Arrived>, Vec<Out>)> {
    // Accepted, the Welcome not here yet: the inviter's first frames may overtake it (they travel apart from the link's
    // messages). Kept, bounded, and applied when the Welcome comes; a frame to pass on is not this node's to take.
    if row(tx, &f.group)?.is_some_and(|r| r.status == Status::Joining) {
        if !f.relay_to.is_empty() {
            return Err(Error::new(
                code::FORBIDDEN,
                "only the sequencer passes frames on",
            ));
        }
        held::keep(tx, &f.group, from, &f.frame, None)?;
        return Ok((vec![Arrived::Held], Vec::new()));
    }
    let (_, mut group) = load_group(tx, &f.group)?;
    // The sender must be a member this node knows the link of: frames from other contacts are not this group's.
    let links = member_links(tx, &f.group)?;
    if !links.iter().any(|(_, l)| l.as_ref() == Some(from)) {
        return Err(Error::new(
            code::FORBIDDEN,
            "group frame from a contact who is not a member",
        ));
    }
    if !f.relay_to.is_empty()
        && (!group.is_sequencer() || f.relay_to.len() > antenna_proto::group::MAX_RELAY_TO)
    {
        return Err(Error::new(
            code::FORBIDDEN,
            "only the sequencer passes frames on",
        ));
    }
    // The members of the epoch the frame came in, the ones it is passed on to
    let current = members(&group);
    let epoch = group.epoch();
    let mut arrived = Vec::new();
    let mut proposal = false;
    let applied = match apply(tx, &f.group, &mut group, &f.frame)? {
        Some(a) => {
            proposal = a.contains(&Arrived::Proposal);
            let changed = a
                .iter()
                .any(|a| matches!(a, Arrived::Changed { .. } | Arrived::Proposal));
            // What the sequencer did not store, it does not pass on either
            let stale = a.iter().any(|a| matches!(a, Arrived::Stale(_)));
            arrived.extend(a);
            if changed {
                held::replay(tx, &f.group, &mut group, &mut arrived)?;
            }
            !stale
        }
        // The sequencer makes every commit, so it is at the group's newest epoch: a frame it would have to keep (of a
        // later epoch, or a commit naming a proposal it has not seen) is no member's. Kept and passed on, it would let
        // one member fill what every member keeps (PROTOCOL §28.3).
        None if group.is_sequencer() => {
            return Err(Error::new(
                code::BAD_REQUEST,
                "a group frame the sequencer cannot apply",
            ));
        }
        None => {
            held::keep(tx, &f.group, from, &f.frame, Some(group.epoch()))?;
            arrived.push(Arrived::Held);
            false
        }
    };
    // Passed on only once applied: what the sequencer relays is a frame MLS authenticated as a member's, never bytes
    // it could not read. A member's proposal goes to every current member whatever `relay_to` says: the sequencer
    // commits it by reference, and a member without it could not process that commit (RFC 9420 §12.4), so the
    // proposer cannot leave anyone behind by naming no one. It is kept with the commits, for a `want` (D-167 as
    // amended 2026-12-07).
    let to: Vec<MemberId> = if proposal && group.is_sequencer() {
        outbox::keep_proposal(tx, &f.group, epoch, &f.frame)?;
        let me = MemberId(group.member_id());
        current.iter().filter(|m| **m != me).copied().collect()
    } else {
        f.relay_to.clone()
    };
    let mut out = Vec::new();
    if applied {
        for m in &to {
            let link = links.iter().find(|(id, _)| id == m).and_then(|(_, l)| *l);
            if let Some(link) = link.filter(|l| l != from && current.contains(m)) {
                out.push(Out::Frame {
                    link,
                    frame: GroupFrame {
                        group: f.group,
                        frame: f.frame.clone(),
                        relay_to: Vec::new(),
                    },
                });
            }
        }
    }
    let status = if group.is_active() {
        Status::Member
    } else {
        Status::Left
    };
    save_group(tx, &f.group, &group, status)?;
    persist(tx, &out, None)?;
    Ok((arrived, out))
}

/// A member over `from` asks for the sequencer's commits from `want.epoch` on (GROUPS.md §2.4): the ones this node
/// kept go into that link's outbox again, each after the members' proposals it names. Only the sequencer answers, only
/// a current member's link, at most once per [`outbox::WANT_ANSWER_MS`], and a frame still waiting in that link's
/// outbox is not queued again (PROTOCOL §28.7); a commit the member already applied is refused by its node as of a past
/// epoch, so a repeated answer does no harm.
pub fn on_want(
    db: &mut Db,
    from: &LinkId,
    want: &antenna_proto::group::GroupWant,
) -> Result<Vec<Out>> {
    on_want_at(db, from, want, crate::now_ms())
}

/// [`on_want`] at `now_ms`.
pub(crate) fn on_want_at(
    db: &mut Db,
    from: &LinkId,
    want: &antenna_proto::group::GroupWant,
    now_ms: u64,
) -> Result<Vec<Out>> {
    let tx = db.tx()?;
    let (_, group) = load_group(&tx, &want.group)?;
    if !group.is_sequencer() || !group.is_active() {
        return Ok(Vec::new());
    }
    let current = members(&group);
    let member = member_links(&tx, &want.group)?
        .into_iter()
        .any(|(m, l)| l.as_ref() == Some(from) && current.contains(&m));
    if !member {
        return Err(Error::new(
            code::FORBIDDEN,
            "a want from a contact who is not a member",
        ));
    }
    if !outbox::want_due(&tx, &want.group, from, now_ms)? {
        tx.commit()?;
        return Ok(Vec::new());
    }
    let mut out = Vec::new();
    for (epoch, commit) in outbox::commits_from(&tx, &want.group, want.epoch)? {
        let mut frames = outbox::proposals_of(&tx, &want.group, epoch.saturating_sub(1))?;
        frames.push(commit);
        for frame in frames {
            let frame = GroupFrame {
                group: want.group,
                frame,
                relay_to: Vec::new(),
            };
            if !outbox::waiting(&tx, from, &frame)? {
                out.push(Out::Frame { link: *from, frame });
            }
        }
    }
    persist(&tx, &out, None)?;
    tx.commit()?;
    Ok(out)
}

/// The current epoch of a group this node is in, for a `want`.
pub fn epoch_of(db: &Db, g: &GroupId) -> Result<u64> {
    let (_, group) = load_group(db.conn(), g)?;
    Ok(group.epoch())
}

/// The link with the group's sequencer, if this node has one (a member always has: the sequencer added it).
pub fn sequencer_link(db: &Db, g: &GroupId) -> Result<Option<LinkId>> {
    let (_, group) = load_group(db.conn(), g)?;
    if group.is_sequencer() {
        return Ok(None);
    }
    let seq = MemberId(group.sequencer().map_err(engine)?);
    Ok(member_links(db.conn(), g)?
        .into_iter()
        .find(|(m, _)| *m == seq)
        .and_then(|(_, l)| l))
}

/// Applies one MLS frame to the group: what it did (the sequencer may also have a change to settle), `None` when it has
/// to wait (`group_hold` of the engine).
fn apply(
    conn: &Connection,
    g: &GroupId,
    group: &mut Group,
    frame: &[u8],
) -> Result<Option<Vec<Arrived>>> {
    // The commit's sender: the sequencer before it applies (D-154; a handover names the next one only after)
    let sequencer = group.sequencer().ok().map(MemberId);
    let received = match group.receive(frame) {
        Ok(r) => r,
        Err(e) if e.code == antenna_groups::code::HOLD => return Ok(None),
        Err(e) => return Err(engine(e)),
    };
    Ok(Some(match received {
        Received::Application {
            from: author,
            epoch,
            data,
        } => {
            let env: GroupEnvelope = antenna_proto::from_cbor(&data)?;
            let core: GroupEnvelopeCore = antenna_proto::from_cbor(&env.core)?;
            core.check()
                .map_err(|e| Error::new(code::BAD_REQUEST, format!("group message: {e:?}")))?;
            // MLS authenticated the sender; the envelope must name the same member and the same group, and carry that
            // member's signature, so it stays the author's when it is resent later (GROUPS.md §5).
            if core.author.0 != author || core.group != *g {
                return Err(Error::new(
                    code::UNKNOWN_AUTHOR,
                    "group envelope names another author or group",
                ));
            }
            if env.id.0 != blake3::derive_key(GROUP_MESSAGE_ID_CONTEXT, &env.core) {
                return Err(Error::new(
                    code::BAD_REQUEST,
                    "group message id does not match",
                ));
            }
            group
                .verify_app(&author, &group_signed_bytes(g, core.n, &env.core), &env.sig)
                .map_err(|_| Error::new(code::BAD_SIGNATURE, "group message signature"))?;
            let current = members(group);
            if let Err(e) = admins::authorize(conn, g, &core, sequencer.as_ref(), &current) {
                // An admin taken back here wrote it before it knew: members that had its change first applied it, so
                // the sequencer settles what it was about rather than only refusing it (PROTOCOL §28.9)
                if group.is_sequencer()
                    && let Some(s) = admins::stale(conn, g, &core, sequencer.as_ref(), &current)?
                {
                    return Ok(Some(vec![Arrived::Stale(s)]));
                }
                return Err(e);
            }
            let clock = clock::received(conn, g, &core)?;
            if store_message(conn, g, &env, &core, clock, epoch)? {
                // An edit or a deletion (PROTOCOL §34): kept, and shown only when its member wrote the original
                crate::msgactions::store_group(conn, g, &core)?;
                // The author's node had the messages it names: this node's among them are with that member (D-191)
                marks::parents(conn, g, &core.author, &core.parents)?;
                let links = member_links(conn, g)?;
                let link = links
                    .iter()
                    .find(|(m, _)| *m == core.author)
                    .and_then(|(_, l)| *l);
                let change = clock::Change::new(
                    clock,
                    &core.author,
                    sequencer.as_ref(),
                    &env.id,
                    &core.parents,
                );
                details::apply(conn, g, &core, &change, link.as_ref(), false)?;
                if let GroupBody::Read(ids) = &core.body {
                    marks::read(conn, g, &core.author, ids)?;
                }
                match admins::apply(conn, g, &core, &change, &links)? {
                    // Only the sequencer commits (D-154); the others wait for its commit
                    Some(m) if group.is_sequencer() => vec![Arrived::RemoveAsked(m)],
                    _ => {
                        let mut a = vec![Arrived::Message(env.id)];
                        // Another admin's change: the sequencer's own settles it everywhere (PROTOCOL §28.9)
                        if group.is_sequencer() && sequencer.as_ref() != Some(&core.author) {
                            a.extend(admins::to_settle(&core.body).map(Arrived::Settle));
                        }
                        a
                    }
                }
            } else {
                vec![Arrived::Duplicate]
            }
        }
        Received::Proposal { from, kind } => {
            if kind == antenna_groups::ProposalKind::Leave {
                events::mark_leaving(conn, g, &MemberId(from))?;
            }
            vec![Arrived::Proposal]
        }
        Received::Commit {
            added,
            removed,
            self_removed,
            ..
        } => {
            let by = sequencer.ok_or_else(|| Error::internal("group without a sequencer"))?;
            let by_link = member_links(conn, g)?
                .into_iter()
                .find(|(m, _)| *m == by)
                .and_then(|(_, l)| l);
            for m in &added {
                bind(conn, g, &MemberId(*m), None)?;
                events::record(
                    conn,
                    g,
                    events::Change::Added,
                    &MemberId(*m),
                    None,
                    Some(&by),
                    by_link.as_ref(),
                )?;
            }
            removal_lines(conn, g, &removed, &by)?;
            forget(conn, g, &removed)?;
            vec![Arrived::Changed {
                added: added.len(),
                removed: removed.len(),
                self_removed,
            }]
        }
    }))
}

/// The groups of this node, newest first.
pub fn list(db: &Db) -> Result<Vec<GroupInfo>> {
    let conn = db.conn();
    let mut st = conn.prepare("SELECT group_id FROM groups ORDER BY created_ms DESC")?;
    let ids: Vec<Vec<u8>> = st
        .query_map([], |r| r.get(0))?
        .collect::<rusqlite::Result<_>>()?;
    let mut out = Vec::with_capacity(ids.len());
    for id in ids {
        let id = gid(id)?;
        let r = row(conn, &id)?.ok_or_else(not_found)?;
        let (members, epoch, sequencer) = match (r.status, r.state.as_deref()) {
            (Status::Member | Status::Left, Some(s)) => {
                let g = Group::restore(s).map_err(engine)?;
                (
                    if g.is_active() { g.members().len() } else { 0 },
                    g.epoch(),
                    g.is_sequencer(),
                )
            }
            _ => (0, 0, false),
        };
        out.push(GroupInfo {
            id,
            name: r.name,
            status: r.status,
            members,
            epoch,
            sequencer,
        });
    }
    Ok(out)
}

/// This node's member ID in a group it is in or left; `None` before it joined.
pub fn my_member_id(db: &Db, g: &GroupId) -> Result<Option<MemberId>> {
    let r = row(db.conn(), g)?.ok_or_else(not_found)?;
    match (r.status, r.state.as_deref()) {
        (Status::Member | Status::Left, Some(s)) => Ok(Some(MemberId(
            Group::restore(s).map_err(engine)?.member_id(),
        ))),
        _ => Ok(None),
    }
}

/// The members of a group as this node knows them: member ID and the link with that contact, if any.
pub fn members_of(db: &Db, g: &GroupId) -> Result<Vec<(MemberId, Option<LinkId>)>> {
    member_links(db.conn(), g)
}

/// The members of a group with the contact this node knows each one as: the link bound to it (at a member's node, the
/// sequencer's) or, for a member recognised as a contact over its own link (PROTOCOL §28.12, D-224), that link. A
/// member's name, files and level come from it; frames still travel by [`members_of`].
pub fn contacts_of(db: &Db, g: &GroupId) -> Result<Vec<(MemberId, Option<LinkId>)>> {
    contact_links(db.conn(), g)
}

fn contact_links(conn: &Connection, g: &GroupId) -> Result<Vec<(MemberId, Option<LinkId>)>> {
    let known = contacts::recognised(conn, g)?;
    let mut links = member_links(conn, g)?;
    for (m, l) in &mut links {
        if l.is_none() {
            *l = known.iter().find(|(k, _)| k == m).map(|(_, l)| *l);
        }
    }
    Ok(links)
}

/// The latest `limit` messages of a group, oldest first.
pub fn messages(db: &Db, g: &GroupId, limit: u32) -> Result<Vec<GroupMessage>> {
    Ok(messages_with_seq(db.conn(), g, limit)?
        .into_iter()
        .map(|(_, m)| m)
        .collect())
}

/// [`messages`] with each message's place in this node's store (`group_messages.seq`, the arrival order).
fn messages_with_seq(
    conn: &Connection,
    g: &GroupId,
    limit: u32,
) -> Result<Vec<(i64, GroupMessage)>> {
    let (_, group) = load_group(conn, g)?;
    let me = MemberId(group.member_id());
    let mut st = conn.prepare(
        "SELECT seq, envelope FROM (SELECT seq, envelope FROM group_messages WHERE group_id = ?1
         AND kind IN ('text', 'file') ORDER BY lamport DESC, seq DESC LIMIT ?2) ORDER BY seq ASC",
    )?;
    let envs: Vec<(i64, Vec<u8>)> = st
        .query_map(params![&g.0[..], limit], |r| Ok((r.get(0)?, r.get(1)?)))?
        .collect::<rusqlite::Result<_>>()?;
    let mut out = Vec::with_capacity(envs.len());
    for (seq, e) in envs {
        let env: GroupEnvelope = antenna_proto::from_cbor(&e)?;
        let core: GroupEnvelopeCore = antenna_proto::from_cbor(&env.core)?;
        out.push((
            seq,
            GroupMessage {
                id: env.id,
                author: core.author,
                own: core.author == me,
                ts: core.ts,
                body: core.body,
                reply: core.reply,
                fwd: core.fwd == Some(true),
            },
        ));
    }
    Ok(out)
}

#[path = "groups_admins.rs"]
mod admins;
#[path = "groups_calls.rs"]
pub mod calls;
#[path = "groups_clock.rs"]
pub(crate) mod clock;
#[path = "groups_contacts.rs"]
pub mod contacts;
#[path = "groups_details.rs"]
pub mod details;
#[path = "groups_events.rs"]
pub mod events;
#[path = "groups_files.rs"]
pub mod files;
#[path = "groups_held.rs"]
mod held;
#[path = "groups_link.rs"]
pub mod link;
#[path = "groups_marks.rs"]
pub mod marks;
#[path = "groups_outbox.rs"]
pub mod outbox;
#[path = "groups_peek.rs"]
pub mod peek;
#[path = "groups_view.rs"]
mod view;
pub use view::{Detail, MemberRow, detail, message_by_id};

#[cfg(test)]
#[path = "groups_admins_tests.rs"]
mod admins_tests;
#[cfg(test)]
#[path = "groups_calls_tests.rs"]
mod calls_tests;
#[cfg(test)]
#[path = "groups_contacts_tests.rs"]
mod contacts_tests;
#[cfg(test)]
#[path = "groups_files_tests.rs"]
mod files_tests;
#[cfg(test)]
#[path = "groups_held_tests.rs"]
mod held_tests;
#[cfg(test)]
#[path = "groups_invite_tests.rs"]
mod invite_tests;
#[cfg(test)]
#[path = "groups_marks_tests.rs"]
mod marks_tests;
#[cfg(test)]
#[path = "groups_outbox_tests.rs"]
mod outbox_tests;
#[cfg(test)]
#[path = "groups_tests.rs"]
mod tests;
