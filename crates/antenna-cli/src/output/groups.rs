// SPDX-License-Identifier: AGPL-3.0-only
//! `antenna group …` for humans (CONTROL §40): a group as a header and its members, messages one per line. Names and
//! texts are contact data and are escaped.

use antenna_proto::control::{
    GroupCallJoined, GroupCallKeys, GroupCallSfu, GroupCallView, GroupCallsReply, GroupEventBody,
    GroupLineView, GroupMessageStatus, GroupMessageView, GroupMessagesReply, GroupView,
};

use super::clean;

/// `group_create`, `group_invite`, `group_accept`, `group_decline`, `group_remove`, `group_leave`, `group_rename`,
/// `group_photo`.
pub(super) fn group(g: &GroupView) {
    let mut head = format!("{}  {}  {}", g.group_id, clean(&g.name), g.status);
    if let Some(by) = &g.invited_by {
        head.push_str(&format!(" (from {})", clean(by)));
    }
    if g.status == "member" {
        head.push_str(&format!(", epoch {}", g.epoch));
    }
    if g.held > 0 {
        head.push_str(&format!(", {} frame(s) waiting", g.held));
    }
    if g.waiting > 0 {
        head.push_str(&format!(
            ", {} of yours not yet with the members ({} in their mailboxes)",
            g.waiting, g.in_mailbox
        ));
    }
    if g.photo.is_some() {
        head.push_str(", has a photo");
    }
    outln!("{head}");
    for m in &g.members {
        let who = if m.you {
            "you".to_string()
        } else {
            m.contact
                .as_deref()
                .map(clean)
                .unwrap_or_else(|| "(no link with you)".into())
        };
        let role = if m.sequencer {
            "  orders membership"
        } else {
            ""
        };
        outln!("  {}  {who}{role}", &m.member_id[..16]);
    }
}

/// `group_list`.
pub(super) fn groups(gs: &[GroupView]) {
    if gs.is_empty() {
        outln!("no groups (`antenna group create <name>`)");
    }
    for g in gs {
        let count = if g.members.is_empty() {
            String::new()
        } else {
            format!(", {} member(s)", g.members.len())
        };
        outln!(
            "{}  {}  {}{count}",
            &g.group_id[..16],
            clean(&g.name),
            g.status
        );
    }
}

/// A system line: "— Alice added Bob".
fn event_line(e: &GroupLineView) -> String {
    let name = |you: bool, contact: Option<&String>, id: Option<&String>| {
        if you {
            "you".to_string()
        } else {
            contact.map(|c| clean(c)).unwrap_or_else(|| {
                id.map(|i| format!("member {}", &i[..i.len().min(8)]))
                    .unwrap_or_default()
            })
        }
    };
    let member = name(e.you, e.contact.as_ref(), Some(&e.member));
    let by = name(e.by_you, e.by_contact.as_ref(), e.by.as_ref());
    match e.change.as_str() {
        "created" => format!("— {member} created the group"),
        "added" => format!("— {by} added {member}"),
        "joined" => format!("— {member} joined (added by {by})"),
        "removed" => format!("— {by} removed {member}"),
        "left" => format!("— {member} left"),
        "renamed" => match &e.name {
            Some(n) => format!("— {member} renamed the group to {}", clean(n)),
            None => format!("— {member} renamed the group"),
        },
        "photo" => format!("— {member} changed the group's photo"),
        "photo_removed" => format!("— {member} removed the group's photo"),
        other => format!("— {member}: {}", clean(other)),
    }
}

fn line(m: &GroupMessageView) -> String {
    if let Some(e) = &m.event {
        return event_line(e);
    }
    let who = if m.own {
        "you".to_string()
    } else {
        m.contact
            .as_deref()
            .map(clean)
            .unwrap_or_else(|| m.author[..8].to_string())
    };
    let what = match (&m.text, &m.file_name) {
        (Some(t), _) => clean(t),
        (None, Some(f)) => match &m.file {
            Some(v) => format!(
                "file: {} ({} bytes{}, id {})",
                clean(f),
                v.size,
                if v.original { ", original" } else { "" },
                &v.id[..v.id.len().min(16)]
            ),
            None => format!("file: {}", clean(f)),
        },
        _ => String::new(),
    };
    match &m.delivery {
        Some(d) => format!(
            "{who}: {what}  (delivered to {} of {})",
            d.delivered_to, d.recipients
        ),
        None => format!("{who}: {what}"),
    }
}

/// `group_messages`.
pub(super) fn messages(r: &GroupMessagesReply) {
    if r.messages.is_empty() {
        outln!("no messages");
    }
    for m in &r.messages {
        outln!("{}", line(m));
    }
}

/// `group_message_status` (D-191): the count, then one member per line.
pub(super) fn status(s: &GroupMessageStatus) {
    outln!(
        "{}  delivered to {} of {}",
        &s.id[..s.id.len().min(16)],
        s.delivered_to,
        s.recipients
    );
    for m in &s.members {
        let who = m
            .contact
            .as_deref()
            .map(clean)
            .unwrap_or_else(|| format!("member {}", &m.member_id[..m.member_id.len().min(8)]));
        let admin = if m.sequencer { " (admin)" } else { "" };
        let state = match m.state.as_str() {
            "delivered" => "delivered",
            "with_admin" => "with the admin, who passes it on",
            "sending" => "on its way",
            other => other,
        };
        outln!("  {who}{admin}: {state}");
    }
}

/// `group_call_keys` (D-202): the epoch, the check value, one member per line with its KID. The key never comes.
pub(super) fn call_keys(k: &GroupCallKeys) {
    outln!(
        "{}  epoch {}  suite {}  key fingerprint {}",
        &k.group_id[..k.group_id.len().min(16)],
        k.epoch,
        k.suite,
        k.fingerprint
    );
    for m in &k.members {
        let who = if m.you {
            "you".to_owned()
        } else {
            m.contact
                .as_deref()
                .map(clean)
                .unwrap_or_else(|| format!("member {}", &m.member_id[..m.member_id.len().min(8)]))
        };
        outln!("  {who}: leaf {}, kid {:#x}", m.index, m.kid);
    }
}

fn call_line(c: &GroupCallView) -> String {
    let who: Vec<String> = c
        .participants
        .iter()
        .map(|p| {
            if p.you {
                "you".to_owned()
            } else {
                p.contact.as_deref().map(clean).unwrap_or_else(|| {
                    format!("member {}", &p.member_id[..p.member_id.len().min(8)])
                })
            }
        })
        .collect();
    format!(
        "call {}  {}{}  {}",
        c.call_id,
        if c.video { "video" } else { "voice" },
        if c.running { "" } else { "  ended" },
        if who.is_empty() {
            "nobody in it".to_owned()
        } else {
            who.join(", ")
        }
    )
}

/// `group_call_start`, `group_call_join` (D-210): what a media client needs. The token is a credential: printed only
/// here, for the owner who asked, never in an event or a log.
pub(super) fn call_joined(j: &GroupCallJoined) {
    outln!("{}", call_line(&j.call));
    outln!(
        "  server: {}",
        j.call.sfu.as_deref().map(clean).unwrap_or_default()
    );
    outln!("  room: {}", j.call.room);
    outln!("  identity: {}  context: {}", j.identity, j.ctx);
    outln!("  token (until {}): {}", j.token_expires, j.token);
}

/// `group_calls` (D-210).
pub(super) fn calls(c: &GroupCallsReply) {
    if c.calls.is_empty() {
        outln!("no calls in the last 3 hours");
    }
    for call in &c.calls {
        outln!("{}", call_line(call));
    }
}

/// `group_call_sfu` (D-210): whether a server is set; never its URL, key or secret.
pub(super) fn call_sfu(s: &GroupCallSfu) {
    if s.sfu {
        outln!("a server for group calls is set on this device");
    } else {
        outln!("no server for group calls on this device");
    }
}

/// Event `group`.
pub(super) fn event(e: &GroupEventBody) {
    if let (Some(c), Some(s)) = (&e.call, &e.call_step) {
        let who = if s.you {
            "you".to_owned()
        } else {
            s.contact
                .as_deref()
                .map(clean)
                .unwrap_or_else(|| format!("member {}", &s.member_id[..s.member_id.len().min(8)]))
        };
        outln!(
            "group {}: {who} {} — {}",
            &e.group_id[..8],
            clean(&s.step),
            call_line(c)
        );
        return;
    }
    if let (None, None, Some(epoch)) = (&e.message, &e.delivery, e.epoch) {
        outln!("group {}: epoch {epoch}", &e.group_id[..8]);
        return;
    }
    match (&e.message, &e.delivery) {
        (Some(m), _) => outln!("group {}: {}", &e.group_id[..8], line(m)),
        (None, Some(d)) => outln!(
            "group {}: {} delivered to {} of {}",
            &e.group_id[..8],
            &d.id[..d.id.len().min(16)],
            d.delivered_to,
            d.recipients
        ),
        (None, None) => outln!("group {}: {}", &e.group_id[..8], e.change),
    }
}
