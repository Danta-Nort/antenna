// SPDX-License-Identifier: AGPL-3.0-only
//! The group's name and photo (PROTOCOL §28.8, D-175; experimental): a signed group message of type `details` that
//! only the group's admins may write (the sequencer, D-154, and since D-197 the members it made admins; the check is
//! `admins::authorize`). Every member checks the author when it applies the message, keeps the newest by the group
//! clock it computed (PROTOCOL §28.4), and writes its own system line. A photo is kept as received and shown only as
//! the JPEG this node rebuilt from it after its own file check, exactly like a contact's profile photo (PROTOCOL §25):
//! the node layer runs the check ([`pending_photos`], [`photo_checked`]).

use antenna_proto::envelope::LinkId;
use antenna_proto::group::{GroupBody, GroupDetails, GroupEnvelopeCore, GroupId, MemberId};
use antenna_proto::picture::PicturePhoto;
use rusqlite::{Connection, OptionalExtension, params};

use super::clock::{Change, Target};
use super::events::{self, Change as Event};
use crate::error::{Error, Result};

/// A group's photo as this node keeps it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Photo {
    /// The MIME type the admin declared.
    pub mime: String,
    /// The bytes as received (never shown).
    pub data: Vec<u8>,
    /// `unchecked`, `ok`, `refused`, `withheld` (the admin's link is at level 1: no files, SPEC §9).
    pub state: String,
    /// The JPEG this node rebuilt after the check, for `ok`.
    pub shown: Option<Vec<u8>>,
    /// The admin who set it (D-224): it is checked at that member's level. `None` for a photo kept before this was
    /// recorded, which is checked as a stranger's.
    pub author: Option<MemberId>,
}

/// Applies a stored details message: the newest by the group clock this node computed wins, then the sequencer's,
/// then the larger message ID (PROTOCOL §28.4, [`Order`](super::clock::Order)); an older one that comes late changes
/// nothing but is kept in the history. `own`: this node wrote it, so its photo is already the rebuilt one.
pub(super) fn apply(
    conn: &Connection,
    g: &GroupId,
    core: &GroupEnvelopeCore,
    change: &Change<'_>,
    author_link: Option<&LinkId>,
    own: bool,
) -> Result<()> {
    let GroupBody::Details(d) = &core.body else {
        return Ok(());
    };
    if !change.wins(conn, g, Target::Details)? {
        return Ok(());
    }
    let lamport = change.order.clock();
    conn.execute(
        "UPDATE groups SET details_lamport = ?2 WHERE group_id = ?1",
        params![&g.0[..], lamport],
    )?;
    let GroupDetails {
        name,
        photo,
        photo_removed,
    } = d.as_ref();
    // A line only when the name changes: the sequencer settling an admin's rename repeats it (PROTOCOL §28.9)
    let before: Option<String> = conn
        .query_row(
            "SELECT name FROM groups WHERE group_id = ?1",
            params![&g.0[..]],
            |r| r.get(0),
        )
        .optional()?;
    if let Some(name) = name.as_ref().filter(|n| before.as_ref() != Some(*n)) {
        conn.execute(
            "UPDATE groups SET name = ?2 WHERE group_id = ?1",
            params![&g.0[..], name],
        )?;
        events::record_details(
            conn,
            g,
            Event::Renamed,
            &core.author,
            author_link,
            Some(name),
        )?;
    }
    if let Some(PicturePhoto { mime, data }) = photo {
        let (state, shown) = if own {
            ("ok", Some(data.as_slice()))
        } else {
            ("unchecked", None)
        };
        conn.execute(
            "UPDATE groups SET photo = ?2, photo_mime = ?3, photo_state = ?4, photo_shown = ?5, photo_author = ?6
             WHERE group_id = ?1",
            params![&g.0[..], data, mime, state, shown, &core.author.0[..]],
        )?;
        events::record_details(conn, g, Event::Photo, &core.author, author_link, None)?;
    } else if *photo_removed {
        conn.execute(
            "UPDATE groups SET photo = NULL, photo_mime = NULL, photo_state = NULL, photo_shown = NULL,
             photo_author = NULL WHERE group_id = ?1",
            params![&g.0[..]],
        )?;
        events::record_details(
            conn,
            g,
            Event::PhotoRemoved,
            &core.author,
            author_link,
            None,
        )?;
    }
    Ok(())
}

/// The group's photo, if it has one.
pub fn photo(conn: &Connection, g: &GroupId) -> Result<Option<Photo>> {
    let r = conn
        .query_row(
            "SELECT photo, photo_mime, photo_state, photo_shown, photo_author FROM groups WHERE group_id = ?1",
            params![&g.0[..]],
            |r| {
                Ok((
                    r.get::<_, Option<Vec<u8>>>(0)?,
                    r.get::<_, Option<String>>(1)?,
                    r.get::<_, Option<String>>(2)?,
                    r.get::<_, Option<Vec<u8>>>(3)?,
                    r.get::<_, Option<Vec<u8>>>(4)?,
                ))
            },
        )
        .optional()?;
    Ok(match r {
        Some((Some(data), Some(mime), state, shown, author)) => Some(Photo {
            mime,
            data,
            state: state.unwrap_or_else(|| "unchecked".into()),
            shown,
            author: author
                .and_then(|a| <[u8; 32]>::try_from(a).ok())
                .map(MemberId),
        }),
        _ => None,
    })
}

/// Groups whose photo waits for this node's check.
pub fn pending_photos(conn: &Connection) -> Result<Vec<GroupId>> {
    let mut st = conn.prepare(
        "SELECT group_id FROM groups WHERE photo IS NOT NULL AND photo_state = 'unchecked'",
    )?;
    let rows: Vec<Vec<u8>> = st
        .query_map([], |r| r.get(0))?
        .collect::<rusqlite::Result<_>>()?;
    rows.into_iter()
        .map(|g| {
            Ok(GroupId(g.try_into().map_err(|_| {
                Error::internal("db: group id is not 32 bytes")
            })?))
        })
        .collect()
}

/// The check of the photo `data` ended: `state` and, for `ok`, the rebuilt JPEG. A newer photo that replaced it
/// meanwhile is left for its own check. Whether it applied.
pub fn photo_checked(
    conn: &Connection,
    g: &GroupId,
    data: &[u8],
    state: &str,
    shown: Option<&[u8]>,
) -> Result<bool> {
    Ok(conn.execute(
        "UPDATE groups SET photo_state = ?3, photo_shown = ?4 WHERE group_id = ?1 AND photo = ?2",
        params![&g.0[..], data, state, shown],
    )? > 0)
}

/// Every rebuilt group photo this node shows, for `picture_photo`.
pub fn shown_photos(conn: &Connection) -> Result<Vec<Vec<u8>>> {
    let mut st = conn.prepare(
        "SELECT photo_shown FROM groups WHERE photo_state = 'ok' AND photo_shown IS NOT NULL",
    )?;
    Ok(st
        .query_map([], |r| r.get(0))?
        .collect::<rusqlite::Result<_>>()?)
}

#[cfg(test)]
mod tests {
    use super::super::tests::{L_AB, Net};
    use super::super::*;
    use super::*;

    fn details(name: Option<&str>, photo: Option<&[u8]>, removed: bool) -> GroupDetails {
        GroupDetails {
            name: name.map(str::to_string),
            photo: photo.map(|b| PicturePhoto {
                mime: "image/jpeg".into(),
                data: b.to_vec(),
            }),
            photo_removed: removed,
        }
    }

    fn name(net: &Net, n: usize) -> String {
        list(&net.dbs[n]).expect("list")[0].name.clone()
    }

    fn frame_to(outs: &[Out], link: &LinkId) -> GroupFrame {
        outs.iter()
            .find_map(|o| match o {
                Out::Frame { link: l, frame } if l == link => Some(frame.clone()),
                _ => None,
            })
            .expect("a frame over the link")
    }

    /// D-175: the admin renames the group and sets its photo; every member applies it and writes its own line; the
    /// frames need `groups-details/1` at the receiving node.
    #[test]
    fn the_admin_renames_the_group_and_sets_its_photo() {
        let mut net = Net::new();
        let g = net.family();
        let (_, outs) = send_details(&mut net.dbs[0], &g, details(Some("Smiths"), None, false))
            .expect("rename");
        let need: Vec<Option<String>> = outbox::pending(net.dbs[0].conn(), &L_AB, 100)
            .expect("pending")
            .into_iter()
            .map(|r| r.need)
            .collect();
        assert!(
            need.last()
                .is_some_and(|n| n.as_deref() == Some(antenna_proto::group::FEATURE_GROUPS_DETAILS))
        );
        net.run(0, outs);
        for n in 0..3 {
            assert_eq!(name(&net, n), "Smiths", "node {n}");
            let last = events::timeline(&net.dbs[n], &g, 100)
                .expect("timeline")
                .pop()
                .expect("a line");
            match last {
                events::Line::Event(e) => {
                    assert_eq!(e.change, events::Change::Renamed);
                    assert_eq!(e.detail.as_deref(), Some("Smiths"));
                }
                events::Line::Message(_) => panic!("the details message is not a message"),
            }
        }

        let (_, outs) = send_details(
            &mut net.dbs[0],
            &g,
            details(None, Some(&[0xff, 0xd8, 0xff, 1]), false),
        )
        .expect("photo");
        net.run(0, outs);
        let own = photo(net.dbs[0].conn(), &g).expect("photo").expect("one");
        assert_eq!((own.state.as_str(), own.shown.is_some()), ("ok", true));
        for n in [1, 2] {
            let p = photo(net.dbs[n].conn(), &g).expect("photo").expect("one");
            assert_eq!(
                (p.state.as_str(), p.shown),
                ("unchecked", None),
                "never shown unchecked"
            );
            assert_eq!(pending_photos(net.dbs[n].conn()).expect("pending"), vec![g]);
            assert!(
                !photo_checked(net.dbs[n].conn(), &g, b"another photo", "ok", Some(b"x"))
                    .expect("c")
            );
            assert!(photo_checked(net.dbs[n].conn(), &g, &p.data, "ok", Some(b"jpeg")).expect("c"));
            assert_eq!(
                shown_photos(net.dbs[n].conn()).expect("shown"),
                vec![b"jpeg".to_vec()]
            );
        }
        let (_, outs) =
            send_details(&mut net.dbs[0], &g, details(None, None, true)).expect("remove photo");
        net.run(0, outs);
        for n in 0..3 {
            assert_eq!(
                photo(net.dbs[n].conn(), &g).expect("photo"),
                None,
                "node {n}"
            );
        }
    }

    /// GROUPS.md §6 "a member forges …": a member who is not the admin is refused at its own node, and a message it
    /// forges past that is refused by every other member, so neither the name nor anything it relays changes.
    #[test]
    fn a_member_who_is_not_the_admin_cannot_rename_the_group() {
        let mut net = Net::new();
        let g = net.family();
        assert_eq!(
            send_details(
                &mut net.dbs[1],
                &g,
                details(Some("Bob's group"), None, false)
            )
            .expect_err("not the admin")
            .code,
            code::FORBIDDEN
        );
        // Bob's node made to sign and send one anyway
        let (_, outs) = send(
            &mut net.dbs[1],
            &g,
            GroupMessageType::Details,
            GroupBody::Details(Box::new(details(Some("Bob's group"), None, false))),
            None,
        )
        .expect("forged");
        let frame = frame_to(&outs, &L_AB);
        let err = on_frame(&mut net.dbs[0], &L_AB, &frame).expect_err("refused");
        assert_eq!(err.code, code::FORBIDDEN, "{err:?}");
        assert_eq!(name(&net, 0), "Family");
        assert!(
            outbox::pending(net.dbs[0].conn(), &super::super::tests::L_AC, 100)
                .expect("p")
                .iter()
                .all(|r| r.frame.frame != frame.frame),
            "nothing passed on to Carol"
        );
    }

    /// The newest details win by `lamport`, whatever order they arrive in.
    #[test]
    fn a_late_older_rename_changes_nothing() {
        let mut net = Net::new();
        let g = net.family();
        let (_, first) =
            send_details(&mut net.dbs[0], &g, details(Some("Older"), None, false)).expect("1");
        let (_, second) =
            send_details(&mut net.dbs[0], &g, details(Some("Newer"), None, false)).expect("2");
        on_frame(&mut net.dbs[1], &L_AB, &frame_to(&second, &L_AB)).expect("newer");
        on_frame(&mut net.dbs[1], &L_AB, &frame_to(&first, &L_AB)).expect("older");
        assert_eq!(name(&net, 1), "Newer");
    }
}
