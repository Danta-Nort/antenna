// SPDX-License-Identifier: AGPL-3.0-only
//! Message actions: reply, forward, edit, delete (`docs/PROTOCOL.md` §34, `docs/CONTROL.md` §49, D-215).
//!
//! What a chat shows of a message after these actions is derived state, never the source of truth: the signed history
//! keeps every message as it was written (its `body` and `core` columns stay what the copy check expects, PROTOCOL
//! §16), and `msg_actions` keeps, per message of a chat (a link or a group), the reply and forward marks this node
//! wrote, the newest edit, a deletion for everyone and a deletion for me. Every view applies it the same way
//! ([`Session::fill_actions`] for a link's history, [`Session::group_actions`] for a group's messages):
//!
//! - an edit or a deletion counts only when its signer wrote the original (an agent only its own messages; a side's
//!   link-root edits its own and deletes its own and its agents'; in a group the same member), only on a text (an
//!   edit) or a text or file (a deletion), and only within the window of PROTOCOL §34 by the author's clock. The check
//!   runs when the action arrives (a link refuses it, the ratchet untouched) and again whenever it is shown, so an
//!   action that came before its message (out of order through a mailbox) is judged once the message is here;
//! - a message deleted for me is left out; one deleted for everyone shows no text, no quote and no reactions;
//! - a quote shows this node's own copy of the message answered when it has one, and the author's snippet otherwise.

use std::sync::PoisonError;

use antenna_proto::{
    Body, LinkId, MessageId, MessageType,
    control::{HistoryItem, MessageChange, ReplyView, code},
    envelope::EnvelopeCore,
    group::{GroupBody, GroupEnvelope, GroupEnvelopeCore, GroupId},
    msgaction::{
        DELETE_WINDOW_MS, DeleteBody, EDIT_WINDOW_MS, EditBody, ReplyRef, in_time, snippet_of,
    },
};
use rusqlite::{Connection, OptionalExtension, params};

use crate::{
    error::{Error, Result},
    events::NodeEvent,
    node::{LinkShared, Session},
};

/// One row per message that has a mark or an action. `chat` is the link ID or the group ID; `*_by` is the key that
/// signed the action (a link-root or agent key, or a group member ID); `*_ts` the action's author clock, `*_ms` this
/// node's.
pub(crate) const SCHEMA: &str = "
CREATE TABLE IF NOT EXISTS msg_actions(
  chat BLOB NOT NULL,
  id BLOB NOT NULL,
  reply_id BLOB,
  reply_snippet TEXT,
  fwd INTEGER NOT NULL DEFAULT 0,
  edit_text TEXT,
  edit_n INTEGER,
  edit_by BLOB,
  edit_ts INTEGER,
  edited_ms INTEGER,
  del_by BLOB,
  del_ts INTEGER,
  deleted_ms INTEGER,
  hidden INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY(chat, id)
);
";

/// An edit or a deletion for everyone.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Act {
    /// A new text.
    Edit,
    /// Deleted for everyone.
    Delete,
}

/// Who wrote a message and when, as the receiver judges an action on it.
#[derive(Debug, Clone)]
pub(crate) struct Original {
    /// The key that signed it: an agent key, or the side's link-root; in a group, the member.
    pub(crate) signer: [u8; 32],
    /// The side's link-root (in a group, the member again).
    pub(crate) root: [u8; 32],
    /// `text`, `file`, …
    pub(crate) kind: String,
    /// The author's clock.
    pub(crate) ts: u64,
}

/// Whether `by` may do `act` on `o` at its clock `ts` (PROTOCOL §34). The reason when not.
pub(crate) fn allowed(
    o: &Original,
    act: Act,
    by: &[u8; 32],
    ts: u64,
) -> std::result::Result<(), &'static str> {
    let kind = match act {
        Act::Edit => o.kind == "text",
        Act::Delete => o.kind == "text" || o.kind == "file",
    };
    if !kind {
        return Err(match act {
            Act::Edit => "only a text is edited",
            Act::Delete => "only a text, photo, voice message or file is deleted",
        });
    }
    // A side's link-root deletes its agents' messages too; an agent only its own; nobody another side's
    let whose = *by == o.signer || (act == Act::Delete && *by == o.root);
    if !whose {
        return Err("only its author changes a message");
    }
    let window = match act {
        Act::Edit => EDIT_WINDOW_MS,
        Act::Delete => DELETE_WINDOW_MS,
    };
    if !in_time(o.ts, ts, window) {
        return Err(match act {
            Act::Edit => "a message is edited within 24 hours",
            Act::Delete => "a message is deleted for everyone within 24 hours",
        });
    }
    Ok(())
}

fn arr32(v: Vec<u8>) -> Result<[u8; 32]> {
    v.try_into()
        .map_err(|_| Error::internal("db: a key is not 32 bytes"))
}

/// A message of a link, as [`allowed`] judges it.
pub(crate) fn link_original(
    conn: &Connection,
    link: &LinkId,
    id: &MessageId,
) -> Result<Option<Original>> {
    let r = conn
        .query_row(
            "SELECT author, agent_key, kind, ts FROM messages WHERE link_id = ?1 AND id = ?2",
            params![&link.0[..], &id.0[..]],
            |r| {
                Ok((
                    r.get::<_, Vec<u8>>(0)?,
                    r.get::<_, Option<Vec<u8>>>(1)?,
                    r.get::<_, String>(2)?,
                    r.get::<_, i64>(3)?,
                ))
            },
        )
        .optional()?;
    let Some((author, agent, kind, ts)) = r else {
        return Ok(None);
    };
    let root = arr32(author)?;
    Ok(Some(Original {
        signer: agent.map(arr32).transpose()?.unwrap_or(root),
        root,
        kind,
        ts: ts.max(0) as u64,
    }))
}

/// A message of a group, as [`allowed`] judges it.
pub(crate) fn group_original(
    conn: &Connection,
    g: &GroupId,
    id: &MessageId,
) -> Result<Option<Original>> {
    let r = conn
        .query_row(
            "SELECT author, kind, ts FROM group_messages WHERE group_id = ?1 AND id = ?2",
            params![&g.0[..], &id.0[..]],
            |r| {
                Ok((
                    r.get::<_, Vec<u8>>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, i64>(2)?,
                ))
            },
        )
        .optional()?;
    let Some((author, kind, ts)) = r else {
        return Ok(None);
    };
    let a = arr32(author)?;
    Ok(Some(Original {
        signer: a,
        root: a,
        kind,
        ts: ts.max(0) as u64,
    }))
}

/// The action a body carries, and the message it is about.
fn act_of(body: &Body) -> Option<(Act, MessageId)> {
    match body {
        Body::Edit(e) => Some((Act::Edit, e.reference)),
        Body::Delete(d) => Some((Act::Delete, d.reference)),
        _ => None,
    }
}

/// A live edit or deletion from the contact, signed by `by`: refused (rolled back, the ratchet untouched) when the
/// message it names is here and is not that key's to change, or is too old; and when the message is not here though
/// the receiver has the action's whole past. With a parent missing the message may still come (out of order through
/// a mailbox): kept, and judged when shown.
pub(crate) fn check_incoming(
    conn: &Connection,
    link: &LinkId,
    core: &EnvelopeCore,
    by: &[u8; 32],
) -> Result<()> {
    let Some((act, r)) = act_of(&core.body) else {
        return Ok(());
    };
    if let Some(o) = link_original(conn, link, &r)? {
        return allowed(&o, act, by, core.ts)
            .map_err(|w| Error::bad_request(format!("message action: {w}")));
    }
    let mut st = conn.prepare_cached("SELECT 1 FROM messages WHERE link_id = ?1 AND id = ?2")?;
    for p in &core.parents {
        if !st.exists(params![&link.0[..], &p.0[..]])? {
            return Ok(());
        }
    }
    Err(Error::bad_request(
        "message action: no such message in the link",
    ))
}

/// An edit or a deletion as it is kept: the message it names, the key that signed it, its author clock and counter,
/// and an edit's text.
#[derive(Debug, Clone, Copy)]
pub(crate) struct Action<'a> {
    /// Edit or delete.
    pub(crate) act: Act,
    /// The message it names.
    pub(crate) r: MessageId,
    /// The key that signed it (a link-root or agent key, or a group member).
    pub(crate) by: [u8; 32],
    /// Its author clock.
    pub(crate) ts: u64,
    /// Its author counter.
    pub(crate) n: u64,
    /// An edit's text.
    pub(crate) text: Option<&'a str>,
}

/// Keeps an edit or a deletion of a message of `chat`. With the original at hand (`original`) one that is not its
/// author's is not kept, and a kept one that is not (it came before its message) gives way to the author's; of the
/// author's edits the newest by `n` is kept. Returns whether what is kept changed.
pub(crate) fn store_action(
    conn: &Connection,
    chat: &[u8],
    a: &Action<'_>,
    original: Option<&Original>,
) -> Result<bool> {
    if let Some(o) = original
        && allowed(o, a.act, &a.by, a.ts).is_err()
    {
        return Ok(false);
    }
    conn.execute(
        "INSERT INTO msg_actions(chat, id) VALUES (?1, ?2) ON CONFLICT(chat, id) DO NOTHING",
        params![chat, &a.r.0[..]],
    )?;
    let cur = row(conn, chat, &a.r)?.unwrap_or_default();
    let stands =
        |by: &[u8; 32], ts: u64| original.is_some_and(|o| allowed(o, a.act, by, ts).is_ok());
    let replace = match a.act {
        Act::Edit => match &cur.edit {
            None => true,
            Some((_, by, ts, _)) => {
                let kept_n: Option<i64> = conn.query_row(
                    "SELECT edit_n FROM msg_actions WHERE chat = ?1 AND id = ?2",
                    params![chat, &a.r.0[..]],
                    |r| r.get(0),
                )?;
                !stands(by, *ts) || kept_n.is_none_or(|k| k < a.n as i64)
            }
        },
        Act::Delete => match &cur.del {
            None => true,
            Some((by, ts)) => !stands(by, *ts),
        },
    };
    if !replace {
        return Ok(false);
    }
    let now = crate::now_ms() as i64;
    match a.act {
        Act::Edit => conn.execute(
            "UPDATE msg_actions SET edit_text = ?3, edit_n = ?4, edit_by = ?5, edit_ts = ?6, edited_ms = ?7
             WHERE chat = ?1 AND id = ?2",
            params![chat, &a.r.0[..], a.text, a.n as i64, &a.by[..], a.ts as i64, now],
        )?,
        Act::Delete => conn.execute(
            "UPDATE msg_actions SET del_by = ?3, del_ts = ?4, deleted_ms = ?5 WHERE chat = ?1 AND id = ?2",
            params![chat, &a.r.0[..], &a.by[..], a.ts as i64, now],
        )?,
    };
    Ok(true)
}

/// An action of a link message this node received or wrote: kept. Returns the message whose view changed.
pub(crate) fn store_link(
    conn: &Connection,
    link: &LinkId,
    core: &EnvelopeCore,
    by: &[u8; 32],
) -> Result<Option<MessageId>> {
    let Some((act, r)) = act_of(&core.body) else {
        return Ok(None);
    };
    let text = match &core.body {
        Body::Edit(e) => Some(e.text.as_str()),
        _ => None,
    };
    let a = Action {
        act,
        r,
        by: *by,
        ts: core.ts,
        n: core.n,
        text,
    };
    let o = link_original(conn, link, &r)?;
    Ok(store_action(conn, &link.0, &a, o.as_ref())?.then_some(r))
}

/// An edit or deletion of a group message this node received or wrote: kept whoever sent it (it is judged when shown,
/// [`allowed`]). Returns the message whose view may have changed.
pub(crate) fn store_group(
    conn: &Connection,
    g: &GroupId,
    core: &GroupEnvelopeCore,
) -> Result<Option<MessageId>> {
    let (act, r, text) = match &core.body {
        GroupBody::Edit(e) => (Act::Edit, e.reference, Some(e.text.as_str())),
        GroupBody::Delete(d) => (Act::Delete, d.reference, None),
        _ => return Ok(None),
    };
    let a = Action {
        act,
        r,
        by: core.author.0,
        ts: core.ts,
        n: core.n,
        text,
    };
    let o = group_original(conn, g, &r)?;
    Ok(store_action(conn, &g.0, &a, o.as_ref())?.then_some(r))
}

/// The marks of one of this node's own messages, kept here whether or not they went on the wire (an older contact
/// gets a plain message, PROTOCOL §34).
pub(crate) fn record_meta(
    conn: &Connection,
    chat: &[u8],
    id: &MessageId,
    reply: Option<&ReplyRef>,
    fwd: bool,
) -> Result<()> {
    conn.execute(
        "INSERT INTO msg_actions(chat, id, reply_id, reply_snippet, fwd) VALUES (?1, ?2, ?3, ?4, ?5)
         ON CONFLICT(chat, id) DO UPDATE SET reply_id = excluded.reply_id, reply_snippet = excluded.reply_snippet,
           fwd = excluded.fwd",
        params![
            chat,
            &id.0[..],
            reply.map(|r| r.id.0.to_vec()),
            reply.map(|r| r.snippet.as_str()),
            fwd
        ],
    )?;
    Ok(())
}

/// Deleted for me: no view of this node shows it again.
pub(crate) fn hide(conn: &Connection, chat: &[u8], id: &MessageId) -> Result<()> {
    conn.execute(
        "INSERT INTO msg_actions(chat, id, hidden) VALUES (?1, ?2, 1)
         ON CONFLICT(chat, id) DO UPDATE SET hidden = 1",
        params![chat, &id.0[..]],
    )?;
    Ok(())
}

/// A chat's marks and actions go with its history.
pub(crate) fn forget_chat(conn: &Connection, chat: &[u8]) -> Result<()> {
    conn.execute("DELETE FROM msg_actions WHERE chat = ?1", params![chat])?;
    Ok(())
}

/// The raw row of a message.
#[derive(Debug, Default)]
struct Row {
    reply: Option<ReplyRef>,
    fwd: bool,
    edit: Option<(String, [u8; 32], u64, u64)>,
    del: Option<([u8; 32], u64)>,
    hidden: bool,
}

fn row(conn: &Connection, chat: &[u8], id: &MessageId) -> Result<Option<Row>> {
    let r = conn
        .prepare_cached(
            "SELECT reply_id, reply_snippet, fwd, edit_text, edit_by, edit_ts, edited_ms, del_by, del_ts, hidden
             FROM msg_actions WHERE chat = ?1 AND id = ?2",
        )?
        .query_row(params![chat, &id.0[..]], |r| {
            Ok((
                r.get::<_, Option<Vec<u8>>>(0)?,
                r.get::<_, Option<String>>(1)?,
                r.get::<_, bool>(2)?,
                r.get::<_, Option<String>>(3)?,
                r.get::<_, Option<Vec<u8>>>(4)?,
                r.get::<_, Option<i64>>(5)?,
                r.get::<_, Option<i64>>(6)?,
                r.get::<_, Option<Vec<u8>>>(7)?,
                r.get::<_, Option<i64>>(8)?,
                r.get::<_, bool>(9)?,
            ))
        })
        .optional()?;
    let Some((rid, snip, fwd, et, eb, ets, ems, db, dts, hidden)) = r else {
        return Ok(None);
    };
    let reply = match rid {
        Some(rid) => Some(ReplyRef {
            id: MessageId(arr32(rid)?),
            snippet: snip.unwrap_or_default(),
        }),
        None => None,
    };
    let edit = match (et, eb, ets, ems) {
        (Some(t), Some(b), Some(ts), Some(ms)) => {
            Some((t, arr32(b)?, ts.max(0) as u64, ms.max(0) as u64))
        }
        _ => None,
    };
    let del = match (db, dts) {
        (Some(b), Some(ts)) => Some((arr32(b)?, ts.max(0) as u64)),
        _ => None,
    };
    Ok(Some(Row {
        reply,
        fwd,
        edit,
        del,
        hidden,
    }))
}

/// What a message shows now.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub(crate) struct Shown {
    /// The message it answers.
    pub(crate) reply: Option<ReplyRef>,
    /// Forwarded.
    pub(crate) fwd: bool,
    /// Its newest text and when it came here.
    pub(crate) edit: Option<(String, u64)>,
    /// Deleted for everyone.
    pub(crate) deleted: bool,
    /// Deleted for me.
    pub(crate) hidden: bool,
}

/// What message `id` of `chat` shows, its original judged by `original`; `wire` are the marks its own core carries.
fn shown(
    conn: &Connection,
    chat: &[u8],
    id: &MessageId,
    original: Option<&Original>,
    wire: (Option<ReplyRef>, bool),
) -> Result<Shown> {
    let r = row(conn, chat, id)?.unwrap_or_default();
    let mut s = Shown {
        reply: r.reply.or(wire.0),
        fwd: r.fwd || wire.1,
        hidden: r.hidden,
        ..Shown::default()
    };
    if let Some(o) = original {
        if let Some((by, ts)) = r.del
            && allowed(o, Act::Delete, &by, ts).is_ok()
        {
            s.deleted = true;
            s.reply = None;
        }
        if !s.deleted
            && let Some((text, by, ts, ms)) = r.edit
            && allowed(o, Act::Edit, &by, ts).is_ok()
        {
            s.edit = Some((text, ms));
        }
    }
    Ok(s)
}

/// What a link message shows (its core read for the marks it carries).
pub(crate) fn link_shown(conn: &Connection, link: &LinkId, id: &MessageId) -> Result<Shown> {
    let core: Option<Vec<u8>> = conn
        .query_row(
            "SELECT core FROM messages WHERE link_id = ?1 AND id = ?2",
            params![&link.0[..], &id.0[..]],
            |r| r.get(0),
        )
        .optional()?;
    let wire = core
        .and_then(|c| antenna_proto::from_cbor::<EnvelopeCore>(&c).ok())
        .map(|c| (c.reply, c.fwd == Some(true)))
        .unwrap_or_default();
    let o = link_original(conn, link, id)?;
    shown(conn, &link.0, id, o.as_ref(), wire)
}

/// What a group message shows.
pub(crate) fn group_shown(
    conn: &Connection,
    g: &GroupId,
    id: &MessageId,
    reply: Option<ReplyRef>,
    fwd: bool,
) -> Result<Shown> {
    let o = group_original(conn, g, id)?;
    shown(conn, &g.0, id, o.as_ref(), (reply, fwd))
}

/// The snippet of a text or file message in its link: the newest text, or the file's name.
fn link_quote(conn: &Connection, link: &LinkId, r: &ReplyRef) -> Result<ReplyView> {
    let m: Option<(String, String, Vec<u8>)> = conn
        .query_row(
            "SELECT direction, kind, core FROM messages WHERE link_id = ?1 AND id = ?2 AND hidden = 0",
            params![&link.0[..], &r.id.0[..]],
            |x| Ok((x.get(0)?, x.get(1)?, x.get(2)?)),
        )
        .optional()?;
    let mut v = ReplyView {
        id: r.id.to_hex(),
        snippet: r.snippet.clone(),
        own: false,
        found: false,
        author: None,
        contact: None,
    };
    let Some((direction, kind, core)) = m else {
        return Ok(v);
    };
    v.own = direction == "out";
    let s = link_shown(conn, link, &r.id)?;
    if s.deleted || s.hidden {
        v.snippet = String::new();
        return Ok(v);
    }
    v.found = kind == "text" || kind == "file";
    if let Some((t, _)) = s.edit {
        v.snippet = snippet_of(&t);
    } else if let Ok(c) = antenna_proto::from_cbor::<EnvelopeCore>(&core) {
        v.snippet = match &c.body {
            Body::Text(t) => snippet_of(t),
            Body::File(o) => {
                antenna_proto::from_cbor::<antenna_proto::files::Manifest>(&o.manifest.body)
                    .map(|m| snippet_of(&m.name))
                    .unwrap_or_default()
            }
            _ => v.snippet,
        };
    }
    Ok(v)
}

/// The quote of a group message: the newest text or the file's name, and who wrote it.
pub(crate) fn group_quote(
    conn: &Connection,
    g: &GroupId,
    r: &ReplyRef,
    me: &[u8; 32],
) -> Result<ReplyView> {
    let env: Option<Vec<u8>> = conn
        .query_row(
            "SELECT envelope FROM group_messages WHERE group_id = ?1 AND id = ?2 AND kind IN ('text', 'file')",
            params![&g.0[..], &r.id.0[..]],
            |x| x.get(0),
        )
        .optional()?;
    let mut v = ReplyView {
        id: r.id.to_hex(),
        snippet: r.snippet.clone(),
        own: false,
        found: false,
        author: None,
        contact: None,
    };
    let Some(core) = env
        .and_then(|e| antenna_proto::from_cbor::<GroupEnvelope>(&e).ok())
        .and_then(|e| antenna_proto::from_cbor::<GroupEnvelopeCore>(&e.core).ok())
    else {
        return Ok(v);
    };
    v.author = Some(data_encoding::HEXLOWER.encode(&core.author.0));
    v.own = core.author.0 == *me;
    let s = group_shown(conn, g, &r.id, None, false)?;
    if s.deleted || s.hidden {
        v.snippet = String::new();
        return Ok(v);
    }
    v.found = true;
    v.snippet = match (&s.edit, &core.body) {
        (Some((t, _)), _) => snippet_of(t),
        (None, GroupBody::Text(t)) => snippet_of(t),
        (None, GroupBody::File(f)) => snippet_of(&f.manifest.name),
        _ => v.snippet,
    };
    Ok(v)
}

/// A message of a link this node shows, as `reply_to` names it: a text or file, neither deleted nor hidden.
pub(crate) fn link_reply_ref(conn: &Connection, link: &LinkId, id: &str) -> Result<ReplyRef> {
    let id = parse_id(id)?;
    let shown = link_shown(conn, link, &id)?;
    let q = link_quote(
        conn,
        link,
        &ReplyRef {
            id,
            snippet: String::new(),
        },
    )?;
    if !q.found || shown.deleted || shown.hidden {
        return Err(Error::new(
            code::NOT_FOUND,
            "reply_to: no text, photo or file with this ID in the chat",
        ));
    }
    Ok(ReplyRef {
        id,
        snippet: q.snippet,
    })
}

/// A message of a group this node shows, as `reply_to` names it.
pub(crate) fn group_reply_ref(
    conn: &Connection,
    g: &GroupId,
    id: &str,
    me: &[u8; 32],
) -> Result<ReplyRef> {
    let id = parse_id(id)?;
    let q = group_quote(
        conn,
        g,
        &ReplyRef {
            id,
            snippet: String::new(),
        },
        me,
    )?;
    if !q.found {
        return Err(Error::new(
            code::NOT_FOUND,
            "reply_to: no text, photo or file with this ID in the group",
        ));
    }
    Ok(ReplyRef {
        id,
        snippet: q.snippet,
    })
}

/// A message ID in hex.
pub(crate) fn parse_id(id: &str) -> Result<MessageId> {
    data_encoding::HEXLOWER_PERMISSIVE
        .decode(id.trim().as_bytes())
        .ok()
        .and_then(|v| <[u8; 32]>::try_from(v).ok())
        .map(MessageId)
        .ok_or_else(|| Error::bad_request("the message ID is 64 hex digits"))
}

/// Applies what is shown to a link's history items: hidden ones go, deleted ones lose their text, edited ones show the
/// newest text, and each gets its quote and forward mark.
pub(crate) fn fill_link(
    conn: &Connection,
    link: &LinkId,
    items: &mut Vec<HistoryItem>,
) -> Result<()> {
    let mut out = Vec::with_capacity(items.len());
    for mut it in std::mem::take(items) {
        if it.kind != "text" && it.kind != "file" {
            out.push(it);
            continue;
        }
        let Ok(id) = parse_id(&it.id) else {
            out.push(it);
            continue;
        };
        let s = link_shown(conn, link, &id)?;
        if s.hidden {
            continue;
        }
        apply_to_item(conn, link, &mut it, s)?;
        out.push(it);
    }
    *items = out;
    Ok(())
}

/// [`fill_link`] for one new item (a message just written or received): it is never hidden.
pub(crate) fn fill_one(conn: &Connection, link: &LinkId, it: &mut HistoryItem) -> Result<()> {
    if it.kind != "text" && it.kind != "file" {
        return Ok(());
    }
    let Ok(id) = parse_id(&it.id) else {
        return Ok(());
    };
    let s = link_shown(conn, link, &id)?;
    apply_to_item(conn, link, it, s)
}

fn apply_to_item(conn: &Connection, link: &LinkId, it: &mut HistoryItem, s: Shown) -> Result<()> {
    it.forwarded = s.fwd;
    if s.deleted {
        it.deleted = true;
        it.text = String::new();
        it.reactions = Vec::new();
        it.reply = None;
        return Ok(());
    }
    if let Some((t, ms)) = s.edit {
        it.text = t;
        it.edited_ms = Some(ms);
    }
    it.reply = match &s.reply {
        Some(r) => Some(link_quote(conn, link, r)?),
        None => None,
    };
    Ok(())
}

/// What a link message is now, for the `message_changed` reply and event.
pub(crate) fn link_change(
    conn: &Connection,
    link: &LinkId,
    label: &str,
    id: &MessageId,
) -> Result<MessageChange> {
    let s = link_shown(conn, link, id)?;
    Ok(change(s, id, Some((label, link)), None))
}

/// What a group message is now.
pub(crate) fn group_change(
    conn: &Connection,
    g: &GroupId,
    id: &MessageId,
) -> Result<MessageChange> {
    let s = group_shown(conn, g, id, None, false)?;
    Ok(change(s, id, None, Some(g)))
}

fn change(
    s: Shown,
    id: &MessageId,
    link: Option<(&str, &LinkId)>,
    g: Option<&GroupId>,
) -> MessageChange {
    MessageChange {
        contact: link.map(|(l, _)| l.to_string()),
        link_id: link.map(|(_, l)| l.to_hex()),
        group: g.map(|g| data_encoding::HEXLOWER.encode(&g.0)),
        id: id.to_hex(),
        text: s.edit.as_ref().filter(|_| !s.deleted).map(|e| e.0.clone()),
        edited_ms: s.edit.as_ref().filter(|_| !s.deleted).map(|e| e.1),
        deleted: s.deleted,
        hidden: s.hidden,
    }
}

impl LinkShared {
    /// The contact's node takes replies, forwards, edits and deletions (`msg-actions/0`, PROTOCOL §34).
    pub(crate) fn peer_supports_msg_actions(&self) -> bool {
        self.peer_feat.load(std::sync::atomic::Ordering::SeqCst) & crate::node::FEAT_MSG_ACTIONS
            != 0
    }

    /// Owner subscriptions hear that message `id` changed (never an agent's).
    pub(crate) fn emit_changed(&self, id: &MessageId) {
        let c = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            link_change(db.conn(), &self.link_id, &self.label, id)
        };
        match c {
            Ok(change) => {
                let _ = self.events.send(NodeEvent::MessageChanged {
                    link: Some(self.link_id),
                    change: Box::new(change),
                });
            }
            Err(e) => tracing::warn!("link {}: message change: {e}", self.short()),
        }
    }
}

/// Exactly one of a contact and a group.
pub(crate) enum Chat {
    /// A contact's chat (label or link ID).
    Contact(String),
    /// A group (ID or prefix).
    Group(String),
}

impl Chat {
    /// From the two optional request fields.
    pub(crate) fn of(contact: Option<String>, group: Option<String>, what: &str) -> Result<Chat> {
        match (contact, group) {
            (Some(c), None) => Ok(Chat::Contact(c)),
            (None, Some(g)) => Ok(Chat::Group(g)),
            _ => Err(Error::bad_request(format!(
                "{what}: one of a contact and a group"
            ))),
        }
    }
}

/// Who acts on a link message: the owner, or one of the owner's agents by its name.
#[derive(Debug, Clone, Copy)]
pub(crate) enum Actor<'a> {
    /// The owner.
    Owner,
    /// An agent of this node.
    Agent(&'a str),
}

impl Session {
    /// The marks and actions on an owner's history page (CONTROL §49).
    pub(crate) fn fill_actions(&self, link: &LinkId, items: &mut Vec<HistoryItem>) -> Result<()> {
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        fill_link(db.conn(), link, items)
    }

    /// `message_edit` (CONTROL §49).
    pub(crate) async fn message_edit(
        self: &std::sync::Arc<Self>,
        chat: Chat,
        id: &str,
        text: &str,
    ) -> Result<MessageChange> {
        match chat {
            Chat::Contact(c) => {
                let row = self.find_link(&c)?;
                self.link_act(&row, id, Some(text), Actor::Owner).await
            }
            Chat::Group(g) => self.group_act(&g, id, Some(text)),
        }
    }

    /// `message_delete` (CONTROL §49): for everyone, or for me.
    pub(crate) async fn message_delete(
        self: &std::sync::Arc<Self>,
        chat: Chat,
        id: &str,
        everyone: bool,
    ) -> Result<MessageChange> {
        if everyone {
            return match chat {
                Chat::Contact(c) => {
                    let row = self.find_link(&c)?;
                    self.link_act(&row, id, None, Actor::Owner).await
                }
                Chat::Group(g) => self.group_act(&g, id, None),
            };
        }
        let mid = parse_id(id)?;
        match chat {
            Chat::Contact(c) => {
                let row = self.find_link(&c)?;
                let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
                if link_original(db.conn(), &row.link_id, &mid)?.is_none() {
                    return Err(Error::new(code::NOT_FOUND, "no such message in the chat"));
                }
                hide(db.conn(), &row.link_id.0, &mid)?;
                let change = link_change(db.conn(), &row.link_id, &row.label, &mid)?;
                drop(db);
                let _ = self.events.send(NodeEvent::MessageChanged {
                    link: Some(row.link_id),
                    change: Box::new(change.clone()),
                });
                Ok(change)
            }
            Chat::Group(g) => {
                let g = self.group_id(&g)?;
                let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
                if group_original(db.conn(), &g, &mid)?.is_none() {
                    return Err(Error::new(code::NOT_FOUND, "no such message in the group"));
                }
                hide(db.conn(), &g.0, &mid)?;
                let change = group_change(db.conn(), &g, &mid)?;
                drop(db);
                let _ = self.events.send(NodeEvent::MessageChanged {
                    link: None,
                    change: Box::new(change.clone()),
                });
                Ok(change)
            }
        }
    }

    /// An edit (`text`) or a deletion for everyone (`None`) of one of `actor`'s own messages on a link: checked here as
    /// the contact will check it, sent as a signed message of the history (PROTOCOL §34), applied here at once.
    pub(crate) async fn link_act(
        &self,
        row: &crate::store::LinkRow,
        id: &str,
        text: Option<&str>,
        actor: Actor<'_>,
    ) -> Result<MessageChange> {
        let mid = parse_id(id)?;
        let act = if text.is_some() {
            Act::Edit
        } else {
            Act::Delete
        };
        if let Some(t) = text {
            crate::node::check_text(t)?;
        }
        if self.link_held(&row.link_id) {
            return Err(Error::new(
                code::NOT_ACCEPTED,
                "this contact is not added yet: edits and deletions come after the request is accepted",
            ));
        }
        let rt = self.rt(&row.link_id)?;
        // TESTS ONLY (debug builds): an owner who skips the sender's checks, so the test sees the receiver's rule hold
        if matches!(actor, Actor::Owner)
            && self.cfg.pairing_tamper == crate::pairing::Tamper::ActAnyway
        {
            let root = rt.shared.own_root;
            return self
                .link_act_send(row, &rt, mid, act, text, root, None, "text")
                .await;
        }
        let (o, agent_of) = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            let o = link_original(db.conn(), &row.link_id, &mid)?;
            let agent_of: Option<Option<String>> = db
                .conn()
                .query_row(
                    "SELECT agent FROM messages WHERE link_id = ?1 AND id = ?2 AND direction = 'out' AND hidden = 0",
                    params![&row.link_id.0[..], &mid.0[..]],
                    |r| r.get(0),
                )
                .optional()?;
            (o, agent_of)
        };
        let (Some(o), Some(agent_of)) = (o, agent_of) else {
            return Err(Error::new(
                code::NOT_FOUND,
                "no message of yours with this ID in the chat",
            ));
        };
        // The key the action is signed with: the original's own (an agent's for its messages, the link-root for the
        // owner's); the owner deletes an agent's message with the link-root
        let by = match (actor, &agent_of) {
            (Actor::Owner, None) => rt.shared.own_root,
            (Actor::Owner, Some(_)) if act == Act::Delete => rt.shared.own_root,
            (Actor::Agent(name), Some(a)) if *a == self.agent_public_name(name, &row.link_id) => {
                o.signer
            }
            _ => {
                return Err(Error::new(
                    code::FORBIDDEN,
                    "only its author edits or deletes a message",
                ));
            }
        };
        allowed(&o, act, &by, crate::now_ms()).map_err(|w| Error::new(code::FORBIDDEN, w))?;
        // The owner's new text passes the secret scanner as `send` does (SPEC §9); an edit is never held for an
        // approval, so one that would need it is refused (to the owner's own computer, level 5, it goes, D-99)
        if let (Actor::Owner, Some(t)) = (actor, text) {
            let reasons: Vec<String> = crate::policy::scan_secrets(t)
                .into_iter()
                .map(|k| format!("secret:{k}"))
                .collect();
            let reasons = self.waive_level_5(row, row.trust, "owner", "send_message", reasons);
            if !reasons.is_empty() {
                return Err(Error::new(
                    code::FORBIDDEN,
                    "the new text holds what looks like a secret: send it as a new message, where you can approve it",
                ));
            }
        }
        {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            if link_shown(db.conn(), &row.link_id, &mid)?.deleted {
                return Err(Error::new(
                    code::FORBIDDEN,
                    "the message is already deleted",
                ));
            }
        }
        let agent = match actor {
            Actor::Agent(name) => Some(self.agent_public_name(name, &row.link_id)),
            Actor::Owner => None,
        };
        self.link_act_send(row, &rt, mid, act, text, by, agent, &o.kind)
            .await
    }

    /// Sends a checked edit or deletion and applies it here.
    #[allow(
        clippy::too_many_arguments,
        reason = "the action's chat, message, kind, text, signer and the original's kind, all checked by the caller"
    )]
    async fn link_act_send(
        &self,
        row: &crate::store::LinkRow,
        rt: &crate::node::LinkRt,
        mid: MessageId,
        act: Act,
        text: Option<&str>,
        by: [u8; 32],
        agent: Option<String>,
        original_kind: &str,
    ) -> Result<MessageChange> {
        rt.shared
            .learn_features(std::time::Duration::from_secs(3))
            .await;
        if !rt.shared.peer_supports_msg_actions() {
            return Err(Error::new(
                code::FORBIDDEN,
                "the contact's Antenna does not take edits and deletions yet: it needs an update",
            ));
        }
        let (kind, body) = match text {
            Some(t) => (
                MessageType::Control,
                Body::Edit(EditBody {
                    reference: mid,
                    text: t.to_string(),
                }),
            ),
            None => (
                MessageType::Tombstone,
                Body::Delete(DeleteBody { reference: mid }),
            ),
        };
        let sh = rt.shared.clone();
        // Signed with the original's own key: an agent's with its key in the link (PROTOCOL §21), the owner's with
        // the link-root
        let appended = tokio::task::spawn_blocking(move || {
            sh.append_as(
                kind,
                body,
                None,
                agent.as_deref(),
                &crate::addressing::Addr::default(),
            )
        })
        .await
        .map_err(|e| Error::internal(format!("message action: {e}")))??;
        let change = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            let n: i64 = db.conn().query_row(
                "SELECT n FROM messages WHERE id = ?1",
                params![&appended.id.0[..]],
                |r| r.get(0),
            )?;
            let a = Action {
                act,
                r: mid,
                by,
                ts: appended.item.ts,
                n: n.max(0) as u64,
                text,
            };
            let o = link_original(db.conn(), &row.link_id, &mid)?;
            store_action(db.conn(), &row.link_id.0, &a, o.as_ref())?;
            link_change(db.conn(), &row.link_id, &row.label, &mid)?
        };
        // A sent file the contact has not taken yet stops being offered (PROTOCOL §19 withdrawal)
        if act == Act::Delete && original_kind == "file" {
            let _ = self.owner_file_withdraw(&mid.to_hex()).await;
        }
        rt.shared.want_dial();
        rt.shared.mbx_own_action();
        rt.shared.kick.notify_one();
        let _ = self.events.send(NodeEvent::MessageChanged {
            link: Some(row.link_id),
            change: Box::new(change.clone()),
        });
        Ok(change)
    }

    /// The agent's `message_edit` (CONTROL §49): only its own text; the new text passes the same policy and secret
    /// scanner as `send`, and what would need the owner's approval is refused (an edit is never held for approval).
    pub async fn agent_message_edit(
        &self,
        ctx: &crate::agents::AgentCtx,
        contact: &str,
        id: &str,
        text: &str,
    ) -> Result<MessageChange> {
        let agent = self.agent_row(ctx)?;
        let row = self.scoped(&agent, contact)?;
        crate::node::check_text(text)?;
        let reasons = self.agent_outflow_reasons(ctx, &row, text)?;
        let reasons = self.waive_level_5(&row, row.trust, &agent.name, "send_message", reasons);
        if !reasons.is_empty() {
            return Err(Error::new(
                code::FORBIDDEN,
                format!(
                    "this edit would need the owner's approval ({}): send it as a new message instead",
                    reasons.join(", ")
                ),
            ));
        }
        self.link_act(&row, id, Some(text), Actor::Agent(&agent.name))
            .await
    }

    /// The agent's `message_delete` (CONTROL §49): only its own message, for everyone.
    pub async fn agent_message_delete(
        &self,
        ctx: &crate::agents::AgentCtx,
        contact: &str,
        id: &str,
    ) -> Result<MessageChange> {
        let agent = self.agent_row(ctx)?;
        let row = self.scoped(&agent, contact)?;
        self.link_act(&row, id, None, Actor::Agent(&agent.name))
            .await
    }

    /// The agent's `forward` (CONTROL §49): a text it can read in its own history of `contact` (reading it there
    /// taints the session as `history` does), sent to `to_contact` as the agent's `send` sends anything.
    pub async fn agent_forward(
        &self,
        ctx: &crate::agents::AgentCtx,
        contact: &str,
        id: &str,
        to_contact: &str,
    ) -> Result<antenna_proto::control::ForwardedReply> {
        let mid = parse_id(id)?;
        let agent = self.agent_row(ctx)?;
        let row = self.scoped(&agent, contact)?;
        let seq: Option<i64> = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            db.conn()
                .query_row(
                    "SELECT seq FROM messages WHERE link_id = ?1 AND id = ?2 AND kind = 'text'",
                    params![&row.link_id.0[..], &mid.0[..]],
                    |r| r.get(0),
                )
                .optional()?
        };
        let gone = || {
            Error::new(
                code::NOT_FOUND,
                "no text you can read with this ID in the chat",
            )
        };
        let seq = seq.ok_or_else(gone)?;
        // Exactly that message, through the agent's own view of the history (its visibility rule and its taint)
        let page = self.agent_history(ctx, contact, Some(seq + 1), Some(1))?;
        let item = page
            .messages
            .into_iter()
            .find(|m| m.id == mid.to_hex() && !m.deleted)
            .ok_or_else(gone)?;
        let req = crate::addressing::AddrReq {
            fwd: true,
            ..crate::addressing::AddrReq::default()
        };
        let sent = self
            .agent_send(
                ctx,
                to_contact,
                &item.text,
                std::time::Duration::ZERO,
                None,
                &req,
            )
            .await?;
        Ok(antenna_proto::control::ForwardedReply {
            id: sent.id,
            contact: Some(to_contact.to_string()),
            group: None,
        })
    }

    /// An edit or a deletion for everyone of one of this node's own messages of a group (PROTOCOL §34).
    fn group_act(
        self: &std::sync::Arc<Self>,
        group: &str,
        id: &str,
        text: Option<&str>,
    ) -> Result<MessageChange> {
        let g = self.group_id(group)?;
        let mid = parse_id(id)?;
        let act = if text.is_some() {
            Act::Edit
        } else {
            Act::Delete
        };
        if let Some(t) = text
            && (t.is_empty() || t.len() > antenna_proto::group::MAX_GROUP_TEXT)
        {
            return Err(Error::bad_request("a group text is 1…65536 bytes"));
        }
        let (outs, change) = {
            let mut db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            let me = crate::groups::my_member(&db, &g)?;
            let o = group_original(db.conn(), &g, &mid)?
                .filter(|o| o.signer == me.0)
                .ok_or_else(|| {
                    Error::new(
                        code::NOT_FOUND,
                        "no message of yours with this ID in the group",
                    )
                })?;
            allowed(&o, act, &me.0, crate::now_ms()).map_err(|w| Error::new(code::FORBIDDEN, w))?;
            if group_shown(db.conn(), &g, &mid, None, false)?.deleted {
                return Err(Error::new(
                    code::FORBIDDEN,
                    "the message is already deleted",
                ));
            }
            let body = match text {
                Some(t) => GroupBody::Edit(EditBody {
                    reference: mid,
                    text: t.to_string(),
                }),
                None => GroupBody::Delete(DeleteBody { reference: mid }),
            };
            let (_, outs) = crate::groups::send_action(&mut db, &g, body)?;
            (outs, group_change(db.conn(), &g, &mid)?)
        };
        self.group_out(outs);
        let _ = self.events.send(NodeEvent::MessageChanged {
            link: None,
            change: Box::new(change.clone()),
        });
        Ok(change)
    }

    /// The marks and actions of a group message view (CONTROL §49): `false` when it is deleted for me.
    pub(crate) fn group_actions(
        &self,
        g: &GroupId,
        view: &mut antenna_proto::control::GroupMessageView,
        reply: Option<ReplyRef>,
        fwd: bool,
    ) -> Result<bool> {
        group_view_actions(&self.db, g, view, reply, fwd, |a| {
            self.group_member_label(g, a)
        })
    }
}

/// Owner subscriptions hear that group message `id` changed.
pub(crate) fn emit_group_changed(
    db: &std::sync::Mutex<crate::store::Db>,
    events: &tokio::sync::broadcast::Sender<NodeEvent>,
    g: &GroupId,
    id: &MessageId,
) {
    let c = {
        let db = db.lock().unwrap_or_else(PoisonError::into_inner);
        group_change(db.conn(), g, id)
    };
    match c {
        Ok(change) => {
            let _ = events.send(NodeEvent::MessageChanged {
                link: None,
                change: Box::new(change),
            });
        }
        Err(e) => tracing::warn!("group: message change: {e}"),
    }
}

/// Applies the marks and actions to a group message view; `label` names a member's contact. `false` when it is deleted
/// for me.
pub(crate) fn group_view_actions(
    db: &std::sync::Mutex<crate::store::Db>,
    g: &GroupId,
    view: &mut antenna_proto::control::GroupMessageView,
    reply: Option<ReplyRef>,
    fwd: bool,
    label: impl Fn(&str) -> Option<String>,
) -> Result<bool> {
    let Ok(id) = parse_id(&view.id) else {
        return Ok(true);
    };
    let (s, quote) = {
        let db = db.lock().unwrap_or_else(PoisonError::into_inner);
        let s = group_shown(db.conn(), g, &id, reply, fwd)?;
        let me = crate::groups::my_member(&db, g)?;
        let quote = match &s.reply {
            Some(r) if !s.deleted => Some(group_quote(db.conn(), g, r, &me.0)?),
            _ => None,
        };
        (s, quote)
    };
    if s.hidden {
        return Ok(false);
    }
    view.forwarded = s.fwd;
    if s.deleted {
        view.deleted = true;
        view.text = None;
        view.file = None;
        view.file_name = None;
        return Ok(true);
    }
    if let Some((t, ms)) = s.edit
        && view.kind == "text"
    {
        view.text = Some(t);
        view.edited_ms = Some(ms);
    }
    view.reply = quote.map(|mut q| {
        q.contact = q.author.as_deref().and_then(&label);
        q
    });
    Ok(true)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn db() -> Connection {
        let c = Connection::open_in_memory().unwrap();
        c.execute_batch(
            "CREATE TABLE messages(seq INTEGER PRIMARY KEY, id BLOB, link_id BLOB, direction TEXT, author BLOB,
               agent_key BLOB, agent TEXT, kind TEXT, ts INTEGER, core BLOB, hidden INTEGER NOT NULL DEFAULT 0);
             CREATE TABLE group_messages(seq INTEGER PRIMARY KEY, group_id BLOB, id BLOB, author BLOB, kind TEXT,
               ts INTEGER, envelope BLOB);",
        )
        .unwrap();
        c.execute_batch(SCHEMA).unwrap();
        c
    }

    const L: LinkId = LinkId([1; 32]);
    const ME: [u8; 32] = [10; 32];
    const PEER: [u8; 32] = [20; 32];
    const PEER_AGENT: [u8; 32] = [21; 32];
    const MY_AGENT: [u8; 32] = [11; 32];
    const T0: u64 = 1_790_000_000_000;

    fn core(kind: MessageType, body: Body, ts: u64, n: u64) -> EnvelopeCore {
        EnvelopeCore {
            salt: [0; 32],
            author: [0; 32],
            parents: vec![],
            lamport: 1,
            ts,
            n,
            kind,
            body,
            to: None,
            topic: None,
            urgent: None,
            reply: None,
            fwd: None,
        }
    }

    fn ins(c: &Connection, id: u8, incoming: bool, agent: Option<[u8; 32]>, kind: &str) {
        let body = if kind == "text" {
            Body::Text(format!("message {id}"))
        } else {
            Body::None
        };
        let k = if kind == "text" {
            MessageType::Text
        } else {
            MessageType::File
        };
        let core = antenna_proto::to_cbor(&core(k, body, T0, 1)).unwrap();
        c.execute(
            "INSERT INTO messages(id, link_id, direction, author, agent_key, kind, ts, core) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
            params![
                vec![id; 32],
                &L.0[..],
                if incoming { "in" } else { "out" },
                &(if incoming { PEER } else { ME })[..],
                agent.map(|a| a.to_vec()),
                kind,
                T0 as i64,
                core
            ],
        )
        .unwrap();
    }

    fn edit(r: u8, text: &str, ts: u64, n: u64) -> EnvelopeCore {
        core(
            MessageType::Control,
            Body::Edit(EditBody {
                reference: MessageId([r; 32]),
                text: text.into(),
            }),
            ts,
            n,
        )
    }

    fn delete(r: u8, ts: u64) -> EnvelopeCore {
        core(
            MessageType::Tombstone,
            Body::Delete(DeleteBody {
                reference: MessageId([r; 32]),
            }),
            ts,
            9,
        )
    }

    /// The class rule of PROTOCOL §34: only the author's own key changes a message. Negative control (seen failing
    /// once): with the `whose` check of `allowed` removed, the contact's deletion of my message and its agent's edit of
    /// the contact's own text were taken.
    #[test]
    fn only_the_author_edits_or_deletes() {
        let c = db();
        ins(&c, 1, false, None, "text"); // mine
        ins(&c, 2, true, None, "text"); // the contact's person's
        ins(&c, 3, true, Some(PEER_AGENT), "text"); // the contact's agent's
        ins(&c, 4, false, Some(MY_AGENT), "text"); // my agent's
        ins(&c, 5, true, None, "file");
        let err = |core: &EnvelopeCore, by: [u8; 32]| {
            check_incoming(&c, &L, core, &by).map_err(|e| e.code)
        };
        let ok = |core: &EnvelopeCore, by: [u8; 32]| check_incoming(&c, &L, core, &by).is_ok();
        // A contact cannot touch my messages
        assert_eq!(
            err(&delete(1, T0 + 5), PEER),
            Err(code::BAD_REQUEST),
            "the contact deletes mine"
        );
        assert_eq!(
            err(&edit(1, "x", T0 + 5, 9), PEER),
            Err(code::BAD_REQUEST),
            "the contact edits mine"
        );
        assert_eq!(
            err(&delete(4, T0 + 5), PEER),
            Err(code::BAD_REQUEST),
            "the contact deletes my agent's"
        );
        // An agent cannot touch its owner's messages, nor edit the person's
        assert_eq!(
            err(&delete(2, T0 + 5), PEER_AGENT),
            Err(code::BAD_REQUEST),
            "an agent deletes the owner's"
        );
        assert_eq!(
            err(&edit(2, "x", T0 + 5, 9), PEER_AGENT),
            Err(code::BAD_REQUEST),
            "an agent edits the owner's"
        );
        // The person edits only their own, deletes their own and their agent's; the agent its own
        assert!(ok(&edit(2, "fixed", T0 + 5, 9), PEER));
        assert_eq!(
            err(&edit(3, "x", T0 + 5, 9), PEER),
            Err(code::BAD_REQUEST),
            "the owner edits the agent's words"
        );
        assert!(
            ok(&delete(3, T0 + 5), PEER),
            "the owner deletes the agent's message"
        );
        assert!(ok(&edit(3, "fixed", T0 + 5, 9), PEER_AGENT));
        assert!(ok(&delete(5, T0 + 5), PEER), "a file is deleted");
        assert_eq!(
            err(&edit(5, "x", T0 + 5, 9), PEER),
            Err(code::BAD_REQUEST),
            "a file is not edited"
        );
        // Too late
        assert_eq!(
            err(&edit(2, "x", T0 + EDIT_WINDOW_MS + 1, 9), PEER),
            Err(code::BAD_REQUEST)
        );
        assert_eq!(
            err(&delete(2, T0 + DELETE_WINDOW_MS + 1), PEER),
            Err(code::BAD_REQUEST)
        );
        // Unknown with the past at hand: refused; with a parent missing: kept for later
        assert_eq!(err(&delete(7, T0), PEER), Err(code::BAD_REQUEST));
        let mut later = delete(7, T0);
        later.parents = vec![MessageId([99; 32])];
        assert!(ok(&later, PEER));
    }

    /// What is shown follows the same rule, also for an action kept before its message came: a forged deletion that
    /// arrived out of order is never applied.
    #[test]
    fn views_apply_only_the_authors_actions() {
        let c = db();
        ins(&c, 1, false, None, "text");
        ins(&c, 2, true, None, "text");
        // Forged: the contact "deletes" my message (kept as if pending), and edits it
        store_link(&c, &L, &delete(1, T0 + 1), &PEER).unwrap();
        store_link(&c, &L, &edit(1, "pwned", T0 + 1, 5), &PEER).unwrap();
        let s = link_shown(&c, &L, &MessageId([1; 32])).unwrap();
        assert!(!s.deleted && s.edit.is_none(), "{s:?}");
        // The contact's own edits: the newest by n wins, an older one after it changes nothing
        assert!(
            store_link(&c, &L, &edit(2, "second", T0 + 2, 7), &PEER)
                .unwrap()
                .is_some()
        );
        assert!(
            store_link(&c, &L, &edit(2, "first", T0 + 1, 6), &PEER)
                .unwrap()
                .is_none()
        );
        let s = link_shown(&c, &L, &MessageId([2; 32])).unwrap();
        assert_eq!(s.edit.map(|e| e.0), Some("second".to_string()));
        // Deleted: no text, no edit
        store_link(&c, &L, &delete(2, T0 + 3), &PEER).unwrap();
        let mut items = vec![item(1, "out", "message 1"), item(2, "in", "message 2")];
        fill_link(&c, &L, &mut items).unwrap();
        assert_eq!(items[1].text, "");
        assert!(items[1].deleted && items[1].edited_ms.is_none());
        assert!(!items[0].deleted && items[0].text == "message 1");
        // Deleted for me: gone from the view
        hide(&c, &L.0, &MessageId([1; 32])).unwrap();
        let mut items = vec![item(1, "out", "message 1"), item(2, "in", "message 2")];
        fill_link(&c, &L, &mut items).unwrap();
        assert_eq!(items.len(), 1);
    }

    #[test]
    fn quotes_follow_the_original() {
        let c = db();
        ins(&c, 1, true, None, "text");
        ins(&c, 2, false, None, "text");
        record_meta(
            &c,
            &L.0,
            &MessageId([2; 32]),
            Some(&ReplyRef {
                id: MessageId([1; 32]),
                snippet: "carried".into(),
            }),
            true,
        )
        .unwrap();
        let mut items = vec![item(2, "out", "message 2")];
        fill_link(&c, &L, &mut items).unwrap();
        let q = items[0].reply.clone().unwrap();
        assert!(q.found && !q.own && items[0].forwarded);
        assert_eq!(q.snippet, "message 1", "this node's own copy");
        // The original edited: the quote shows the newest; deleted: nothing of it
        store_link(&c, &L, &edit(1, "better", T0 + 1, 3), &PEER).unwrap();
        let mut items = vec![item(2, "out", "message 2")];
        fill_link(&c, &L, &mut items).unwrap();
        assert_eq!(items[0].reply.as_ref().unwrap().snippet, "better");
        store_link(&c, &L, &delete(1, T0 + 2), &PEER).unwrap();
        let mut items = vec![item(2, "out", "message 2")];
        fill_link(&c, &L, &mut items).unwrap();
        let q = items[0].reply.clone().unwrap();
        assert!(!q.found && q.snippet.is_empty());
        // Unknown here: the carried snippet
        record_meta(
            &c,
            &L.0,
            &MessageId([2; 32]),
            Some(&ReplyRef {
                id: MessageId([8; 32]),
                snippet: "carried".into(),
            }),
            false,
        )
        .unwrap();
        let mut items = vec![item(2, "out", "message 2")];
        fill_link(&c, &L, &mut items).unwrap();
        assert_eq!(items[0].reply.as_ref().unwrap().snippet, "carried");
        assert!(!items[0].forwarded);
        assert!(
            link_reply_ref(&c, &L, &"01".repeat(32)).is_err(),
            "a deleted message is not answered"
        );
        assert!(link_reply_ref(&c, &L, &"02".repeat(32)).is_ok());
    }

    #[test]
    fn group_actions_count_only_from_the_member_who_wrote_it() {
        use antenna_proto::group::GroupMessageType;
        let c = db();
        let g = GroupId([5; 32]);
        let alice = [1u8; 32];
        let bob = [2u8; 32];
        c.execute(
            "INSERT INTO group_messages(group_id, id, author, kind, ts) VALUES (?1, ?2, ?3, 'text', ?4)",
            params![&g.0[..], vec![1u8; 32], &alice[..], T0 as i64],
        )
        .unwrap();
        let gcore = |author: [u8; 32], body: GroupBody, kind: GroupMessageType| GroupEnvelopeCore {
            salt: [0; 32],
            group: g,
            author: antenna_proto::group::MemberId(author),
            parents: vec![],
            lamport: 2,
            ts: T0 + 10,
            n: 2,
            kind,
            body,
            reply: None,
            fwd: None,
        };
        let del = GroupBody::Delete(DeleteBody {
            reference: MessageId([1; 32]),
        });
        store_group(&c, &g, &gcore(bob, del.clone(), GroupMessageType::Delete)).unwrap();
        assert!(
            !group_shown(&c, &g, &MessageId([1; 32]), None, false)
                .unwrap()
                .deleted,
            "bob deletes alice's"
        );
        store_group(&c, &g, &gcore(alice, del, GroupMessageType::Delete)).unwrap();
        assert!(
            group_shown(&c, &g, &MessageId([1; 32]), None, false)
                .unwrap()
                .deleted
        );
    }

    fn item(id: u8, direction: &str, text: &str) -> HistoryItem {
        HistoryItem {
            seq: id as i64,
            id: MessageId([id; 32]).to_hex(),
            direction: direction.into(),
            kind: "text".into(),
            text: text.into(),
            ts: T0,
            local_ms: T0,
            lamport: 1,
            status: "received".into(),
            receipt: None,
            via_agent: None,
            to: None,
            to_agent: None,
            topic: None,
            unread: false,
            no_agent: false,
            urgent: false,
            wake: None,
            silent: false,
            read_ms: None,
            reactions: vec![],
            reply: None,
            forwarded: false,
            edited_ms: None,
            deleted: false,
        }
    }
}
