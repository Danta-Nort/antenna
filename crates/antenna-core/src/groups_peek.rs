// SPDX-License-Identifier: AGPL-3.0-only
//! What a group item from the mailbox is, for the phone's notification (D-164, MAILBOX §6.5): who wrote what in which
//! group, read in the Notification Service Extension without keeping anything.
//!
//! The extension never processes a group frame for good: the app does that in the contact's order (D-177), with what
//! follows it (the sequencer's relays and commits, a file's pipeline, the window's events). So the frame is applied
//! inside a savepoint that is always rolled back: the MLS state, the stored message, the held frames and the outbox
//! are as before, and the app applies the same frame again when it opens. Without this a group message woke the phone
//! with the push's own "New message" and the app's name, never the person and the text.

use antenna_proto::envelope::LinkId;
use antenna_proto::group::{GroupBody, GroupEnvelope, GroupEnvelopeCore, GroupId, GroupItem};
use antenna_proto::group_call::CallStep;
use rusqlite::{Connection, OptionalExtension, params};

use super::{Arrived, frame_in, member_links, row};
use crate::linksync::Glance;

/// What a group item is, as far as a notification may tell.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Seen {
    /// The group.
    pub group: GroupId,
    /// Its name as this node knows it.
    pub name: String,
    /// The link with the author's node, when the author is a contact here; `None`: a member this node has no link
    /// with (the notification names the group only).
    pub author: Option<LinkId>,
    /// The message: its text or the kind of its file; `None`: a message this run could not read (a frame of an epoch
    /// not reached yet), or a group call that starts.
    pub what: Option<Glance>,
    /// Nothing a person reads: a read mark, a rename, a role, a membership change, a call's join or leave, a message
    /// already here, or a group the owner muted or blocked. The notification shows nothing.
    pub quiet: bool,
}

/// The savepoint the peek runs in; always rolled back.
const SAVEPOINT: &str = "group_peek";

/// What `item` from the contact over `from` is, without keeping anything (see the module). `None`: no frame in it, or
/// a group this node does not know.
pub fn item(conn: &Connection, from: &LinkId, item: &GroupItem) -> Option<Seen> {
    let f = item.frame.as_ref()?;
    let name = row(conn, &f.group).ok().flatten()?.name;
    let quiet = |what| Seen {
        group: f.group,
        name: name.clone(),
        author: None,
        what,
        quiet: true,
    };
    let (muted, blocked): (bool, bool) = conn
        .query_row(
            "SELECT muted, blocked FROM groups WHERE group_id = ?1",
            params![&f.group.0[..]],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .unwrap_or((false, false));
    // A muted or blocked group shows nothing; nor does an item the app already processed (it came directly too)
    let through = super::outbox::in_through(conn, from).unwrap_or(0);
    if muted || blocked || (item.seq > 0 && item.seq <= through) {
        return Some(quiet(None));
    }
    conn.execute_batch(&format!("SAVEPOINT {SAVEPOINT}")).ok()?;
    let read = read(conn, from, f);
    // Whatever happened above, nothing stays
    if let Err(e) = conn.execute_batch(&format!("ROLLBACK TO {SAVEPOINT}; RELEASE {SAVEPOINT}")) {
        tracing::warn!("group peek: the savepoint did not roll back: {e}");
    }
    let (author, body) = match read {
        Read::Message { author, own, body } => {
            if own {
                return Some(quiet(None));
            }
            (author, body)
        }
        Read::Nothing => return Some(quiet(None)),
        Read::Unknown => {
            return Some(Seen {
                group: f.group,
                name,
                author: None,
                what: None,
                quiet: false,
            });
        }
    };
    let what = match body {
        GroupBody::Text(t) => Some(Glance::Text(t)),
        GroupBody::File(file) => Some(Glance::of_file(
            &file.manifest.mime,
            &file.manifest.name,
            file.duration_ms,
        )),
        GroupBody::Call(c) if c.step == CallStep::Start => None,
        GroupBody::Call(_)
        | GroupBody::Details(_)
        | GroupBody::Role(_)
        | GroupBody::Read(_)
        | GroupBody::Edit(_)
        | GroupBody::Delete(_) => {
            return Some(quiet(None));
        }
    };
    Some(Seen {
        group: f.group,
        name,
        author,
        what,
        quiet: false,
    })
}

enum Read {
    /// A new message.
    Message {
        author: Option<LinkId>,
        own: bool,
        body: GroupBody,
    },
    /// A membership change, a duplicate: nothing to read.
    Nothing,
    /// The frame could not be applied now (held, refused): what it is is not known.
    Unknown,
}

fn read(conn: &Connection, from: &LinkId, f: &antenna_proto::group::GroupFrame) -> Read {
    let arrived = match frame_in(conn, from, f) {
        Ok((arrived, _)) => arrived,
        Err(e) => {
            tracing::debug!("group peek: {}", e.code);
            return Read::Unknown;
        }
    };
    let Some(id) = arrived.iter().find_map(|a| match a {
        Arrived::Message(id) => Some(*id),
        _ => None,
    }) else {
        return if arrived.contains(&Arrived::Held) {
            Read::Unknown
        } else {
            Read::Nothing
        };
    };
    let envelope: Option<Vec<u8>> = conn
        .query_row(
            "SELECT envelope FROM group_messages WHERE group_id = ?1 AND id = ?2",
            params![&f.group.0[..], &id.0[..]],
            |r| r.get(0),
        )
        .optional()
        .ok()
        .flatten();
    let Some(core) = envelope.and_then(|b| {
        let env: GroupEnvelope = antenna_proto::from_cbor(&b).ok()?;
        antenna_proto::from_cbor::<GroupEnvelopeCore>(&env.core).ok()
    }) else {
        return Read::Unknown;
    };
    let me = super::load_group(conn, &f.group)
        .ok()
        .map(|(_, g)| g.member_id());
    let author = member_links(conn, &f.group)
        .ok()
        .and_then(|m| m.into_iter().find(|(id, _)| *id == core.author))
        .and_then(|(_, l)| l);
    Read::Message {
        author,
        own: me == Some(core.author.0),
        body: core.body,
    }
}

#[cfg(test)]
mod tests {
    use super::super::tests::{L_AB, L_AC, Net};
    use super::super::*;
    use super::Seen;
    use crate::linksync::Glance;

    /// Carol has no link with Bob: his frame reaches her through Alice, the sequencer. What she would be shown, read
    /// before she applies it, and nothing of it kept.
    fn bobs_frame_at_carol(net: &mut Net, g: &GroupId, outs: Vec<Out>) -> (GroupFrame, LinkId) {
        // Alice relays it: the frame Carol gets over the link with Alice
        let Out::Frame { frame, .. } = outs.into_iter().next().expect("bob's frame") else {
            panic!("a frame");
        };
        let (_, relayed) = on_frame(&mut net.dbs[0], &L_AB, &frame).expect("alice applies");
        let to_carol = relayed
            .into_iter()
            .find_map(|o| match o {
                Out::Frame { link, frame } if link == L_AC => Some(frame),
                _ => None,
            })
            .expect("relayed to carol");
        assert_eq!(to_carol.group, *g);
        (to_carol, L_AC)
    }

    /// A group file of `mime` named `name`, 4 s long (a voice message's length).
    fn group_file(mime: &str, name: &str) -> GroupFile {
        use antenna_proto::files::{Manifest, SenderCheck, Verdict};
        GroupFile {
            manifest: Manifest {
                v: 0,
                file_id: [1; 16],
                name: name.into(),
                mime: mime.into(),
                size: 3,
                blake3: [2; 32],
                blob: [3; 32],
                blob_size: 3,
                sender_check: SenderCheck {
                    verdict: Verdict::Clean,
                    findings: vec![],
                },
                created_ms: crate::now_ms(),
            },
            secret: [4; 32],
            original: true,
            preview: None,
            dims: None,
            duration_ms: Some(4000),
        }
    }

    fn peek(net: &Net, at: usize, from: &LinkId, frame: &GroupFrame) -> Option<Seen> {
        let item = antenna_proto::group::GroupItem {
            seq: 1,
            from: 1,
            frame: Some(frame.clone()),
            ack: 0,
            want: None,
        };
        super::item(net.dbs[at].conn(), from, &item)
    }

    /// Negative control (seen failing once): with the savepoint's rollback removed, Carol's store already held Bob's
    /// message after the peek, and her real delivery of it was a duplicate.
    #[test]
    fn a_group_message_is_read_for_the_notification_and_nothing_is_kept() {
        let mut net = Net::new();
        let g = net.family();
        // Bob writes; Alice applies and relays to Carol
        let (_, outs) = send_text(&mut net.dbs[1], &g, "on my way").expect("send");
        let (frame, from) = bobs_frame_at_carol(&mut net, &g, outs);
        let seen = peek(&net, 2, &from, &frame).expect("seen");
        assert_eq!(seen.name, "Family");
        assert_eq!(seen.what, Some(Glance::Text("on my way".into())));
        assert!(!seen.quiet);
        assert_eq!(seen.author, None, "Carol has no link with Bob");
        assert!(
            messages(&net.dbs[2], &g, 10).expect("messages").is_empty(),
            "nothing kept"
        );
        // The real delivery afterwards stores it once
        let (arrived, _) = on_frame(&mut net.dbs[2], &from, &frame).expect("carol applies");
        assert!(
            matches!(arrived.first(), Some(Arrived::Message(_))),
            "{arrived:?}"
        );
        // At Alice (a contact of Bob's) the author is his link; the same frame again is quiet (already here)
        let (_, outs) = send_text(&mut net.dbs[1], &g, "five minutes").expect("send");
        let Out::Frame { frame, .. } = outs.into_iter().next().expect("frame") else {
            panic!("a frame");
        };
        let seen = peek(&net, 0, &L_AB, &frame).expect("seen");
        assert_eq!(seen.author, Some(L_AB));
        assert_eq!(seen.what, Some(Glance::Text("five minutes".into())));
        // Alice's app processes it as item 1 of Bob's numbering: the same item again shows nothing
        let item = antenna_proto::group::GroupItem {
            seq: 1,
            from: 1,
            frame: Some(frame.clone()),
            ack: 0,
            want: None,
        };
        outbox::take_in(net.dbs[0].conn(), &L_AB, &item).expect("take in");
        on_item_frame(&mut net.dbs[0], &L_AB, 1, &frame).expect("alice applies");
        assert!(
            peek(&net, 0, &L_AB, &frame).expect("seen").quiet,
            "already processed"
        );
    }

    #[test]
    fn a_read_mark_and_a_muted_group_are_quiet_and_a_file_says_what_it_is() {
        let mut net = Net::new();
        let g = net.family();
        // A read mark of Bob's: nothing to read
        let (id, outs) = send_text(&mut net.dbs[0], &g, "dinner at 8").expect("send");
        net.run(0, outs);
        let (_, outs) = send_read(&mut net.dbs[1], &g, &id)
            .expect("read")
            .expect("a read mark");
        let Some(Out::Frame { frame, .. }) = outs.into_iter().next() else {
            panic!("a frame");
        };
        assert!(peek(&net, 0, &L_AB, &frame).expect("seen").quiet);
        // A voice message and a document, by the sender's type
        for (mime, name, want) in [
            ("audio/mp4", "voice-1.m4a", Glance::Voice(Some(4000))),
            ("video/mp4", "circle-1.mp4", Glance::VideoNote(Some(4000))),
            ("image/jpeg", "IMG_1.jpg", Glance::Photo),
            (
                "application/pdf",
                "plan.pdf",
                Glance::File("plan.pdf".into()),
            ),
        ] {
            let (_, outs) =
                send_file(&mut net.dbs[1], &g, group_file(mime, name), false).expect("send file");
            let Out::Frame { frame, .. } = outs.into_iter().next().expect("frame") else {
                panic!("a frame");
            };
            assert_eq!(peek(&net, 0, &L_AB, &frame).expect("seen").what, Some(want));
            on_frame(&mut net.dbs[0], &L_AB, &frame).expect("apply");
        }
        // The owner muted the group: nothing shows
        set_flags(&mut net.dbs[0], &g, Some(true), None).expect("mute");
        let (_, outs) = send_text(&mut net.dbs[1], &g, "hello?").expect("send");
        let Out::Frame { frame, .. } = outs.into_iter().next().expect("frame") else {
            panic!("a frame");
        };
        assert!(peek(&net, 0, &L_AB, &frame).expect("seen").quiet);
    }
}
