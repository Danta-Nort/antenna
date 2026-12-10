// SPDX-License-Identifier: AGPL-3.0-only
//! Per-member delivery marks of this node's group messages for the owner (CONTROL §40, D-191; experimental): the
//! counts in `group_messages`, `group_message_status` with each member, and the `group` event `delivery` when a mark
//! moves. The marks themselves are `groups::marks`, read from the acknowledgements of the group outbox (D-177) and the
//! members' signed messages; nothing here touches the wire.

use std::collections::HashMap;
use std::sync::{Mutex as StdMutex, PoisonError, Weak};
use std::time::Duration;

use antenna_proto::control::{
    GroupDeliveryView, GroupEventBody, GroupMessageStatus, GroupRecipientView,
};
use antenna_proto::envelope::{LinkId, MessageId};
use antenna_proto::group::GroupId;
use tokio::sync::broadcast;

use super::{NodeEvent, Session};
use crate::error::{Error, Result};
use crate::groups::{self, marks};
use crate::store::Db;
use antenna_proto::control::code;

fn hex(b: &[u8]) -> String {
    data_encoding::HEXLOWER.encode(b)
}

fn view(id: &MessageId, c: marks::Counts) -> GroupDeliveryView {
    GroupDeliveryView {
        id: id.to_hex(),
        delivered_to: c.delivered,
        recipients: c.recipients,
        read_by: c.read,
    }
}

impl Session {
    /// The counts of this node's messages among `ids` (a page of `group_messages`), by message.
    pub(super) fn group_delivery_counts(
        &self,
        g: &GroupId,
        ids: &[MessageId],
    ) -> HashMap<MessageId, GroupDeliveryView> {
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        match marks::counts(&db, g, ids) {
            Ok(c) => c.into_iter().map(|(id, n)| (id, view(&id, n))).collect(),
            Err(e) => {
                tracing::debug!("group: delivery counts: {}", e.code);
                HashMap::new()
            }
        }
    }

    /// `group_message_status`.
    pub(crate) fn group_message_status(
        &self,
        group: &str,
        id: Option<&str>,
    ) -> Result<GroupMessageStatus> {
        let g = self.group_id(group)?;
        let (id, marks, members) = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            let id = marks::own_message(&db, &g, id)?;
            let marks = marks::of_message(&db, &g, &id)?.ok_or_else(|| {
                Error::new(code::NOT_FOUND, "no such message of yours in this group")
            })?;
            (id, marks, groups::detail(&db, &g)?.members)
        };
        let c = marks::Counts::of(&marks);
        Ok(GroupMessageStatus {
            group_id: hex(&g.0),
            id: id.to_hex(),
            delivered_to: c.delivered,
            recipients: c.recipients,
            read_by: c.read,
            members: marks
                .iter()
                .map(|m| {
                    let row = members.iter().find(|r| r.id == m.member);
                    let link: Option<LinkId> = row.and_then(|r| r.link);
                    GroupRecipientView {
                        member_id: hex(&m.member.0),
                        contact: link.as_ref().and_then(|l| self.member_label(l)),
                        link_id: link.as_ref().map(LinkId::to_hex),
                        state: m.state.as_str().into(),
                        at: m.at,
                        read_at: m.read_at,
                        sequencer: row.is_some_and(|r| r.sequencer),
                    }
                })
                .collect(),
        })
    }
}

/// How long a woken reporter waits for the rest of a burst (an acknowledgement covers many messages at once).
const BATCH: Duration = Duration::from_millis(200);

/// The session's reporter: woken by [`marks::MOVED`] wherever a mark moved (an acknowledgement in an item, a direct
/// answer, a member's message naming one of this node's), it tells the window of each message once. Ends with the
/// session.
pub(super) async fn marks_loop(session: Weak<Session>) {
    // Registered before each report, so a move while reporting wakes the next round rather than being lost
    let mut moved = Box::pin(marks::MOVED.notified());
    loop {
        match session.upgrade() {
            Some(s) => report(&s.db, &s.events),
            None => return,
        }
        moved.as_mut().await;
        moved = Box::pin(marks::MOVED.notified());
        tokio::time::sleep(BATCH).await;
    }
}

/// One `group` event `delivery` per message whose marks moved since the last report.
fn report(db: &StdMutex<Db>, events: &broadcast::Sender<NodeEvent>) {
    let out: Vec<(GroupId, GroupDeliveryView)> = {
        let db = db.lock().unwrap_or_else(PoisonError::into_inner);
        let changed = match marks::take_changed(db.conn()) {
            Ok(c) => c,
            Err(e) => {
                tracing::debug!("group: delivery marks: {}", e.code);
                return;
            }
        };
        changed
            .into_iter()
            .filter_map(|(g, id)| {
                let m = marks::of_message(&db, &g, &id).ok().flatten()?;
                Some((g, view(&id, marks::Counts::of(&m))))
            })
            .collect()
    };
    for (g, d) in out {
        let _ = events.send(NodeEvent::Group(Box::new(GroupEventBody {
            group_id: hex(&g.0),
            change: "delivery".into(),
            message: None,
            delivery: Some(d),
            epoch: None,
            call: None,
            call_step: None,
        })));
    }
}
