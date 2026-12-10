// SPDX-License-Identifier: AGPL-3.0-only
//! "Typing" through the mailbox (PROTOCOL §35, MAILBOX §4.11, CONTROL §52, D-231; experimental): a quiet frame
//! `typing {on|off}` from this node to a contact, and the contact's shown here.
//!
//! **Who gets it** is this node's rule: only a contact it shows its presence to (D-174, [`crate::closeness::
//! shares_presence`]: level 3 and up, or kept Close or Family, never Limited or Blocked), that is an accepted contact,
//! and whose node lists [`FEATURE_TYPING`]; nobody else gets anything. **How often**: at most one frame per
//! [`TYPING_EVERY_MS`] per contact; a change asked for inside that window goes when it ends, the newest one only.
//! **The receiver** shows it until a newer frame says off, a message of the contact arrives, or
//! [`TYPING_OFF_AFTER_MS`] pass without a new one; it drops a frame from a contact it keeps Blocked, from a contact
//! that is not accepted yet, and one that is older than the last or too far from its clock (a replay by the server).
//!
//! The rules are pure functions over explicit times here, so the tests run on a fake clock; the link
//! ([`crate::node::LinkShared`]) drives them with the real one.

use antenna_proto::closeness::Closeness;
use antenna_proto::quiet::{MAX_SKEW_MS, TYPING_EVERY_MS, TYPING_OFF_AFTER_MS};

/// What became of an owner's `typing` (the reply's `outcome`, CONTROL §52).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Outcome {
    /// It goes now.
    Sent,
    /// It goes when the 5 s since the last frame are over.
    Later,
    /// The contact already sees this.
    Unchanged,
    /// This node shows the contact no presence (D-174): nothing goes.
    Presence,
    /// The contact's node does not list `typing/1`: nothing goes.
    Update,
    /// No mailbox of the contact this node may write to: nothing goes.
    Mailbox,
    /// A message request, or a contact that has not accepted yet: nothing goes.
    NotAccepted,
}

impl Outcome {
    /// The wire word.
    pub(crate) fn as_str(self) -> &'static str {
        match self {
            Outcome::Sent => "sent",
            Outcome::Later => "later",
            Outcome::Unchanged => "unchanged",
            Outcome::Presence => "presence",
            Outcome::Update => "update",
            Outcome::Mailbox => "mailbox",
            Outcome::NotAccepted => "not_accepted",
        }
    }
}

/// Whether this node may tell the contact it types: the contact is accepted, this node shows it presence (D-174), and
/// its node takes the frame. `Err` says why not.
pub(crate) fn may_send(
    accepted: bool,
    trust: u8,
    closeness: Closeness,
    peer_typing: bool,
) -> Result<(), Outcome> {
    if !accepted {
        return Err(Outcome::NotAccepted);
    }
    if !crate::closeness::shares_presence(trust, closeness) {
        return Err(Outcome::Presence);
    }
    if !peer_typing {
        return Err(Outcome::Update);
    }
    Ok(())
}

/// Whether this node shows a contact's typing: not from a contact it keeps Blocked (nothing of it is shown, D-174),
/// nor one that is not accepted yet (a stranger's request shows nothing live).
pub(crate) fn may_show(accepted: bool, closeness: Closeness) -> bool {
    accepted && closeness != Closeness::Blocked
}

/// What the sender does now.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Step {
    /// Send a frame saying this, now.
    Now(bool),
    /// Send the newest wish at this time (ms); nothing now.
    At(u64),
    /// Nothing: the contact already sees this.
    Nothing,
}

/// The sender's side of one link: what the contact was last told and when.
#[derive(Debug, Default)]
pub(crate) struct Out {
    /// When the last frame went, ms.
    last_ms: Option<u64>,
    /// What the contact sees now, as far as this side knows.
    shown: bool,
    /// A wish that waits for the window to end.
    pending: Option<bool>,
}

impl Out {
    /// The owner (or the node's program) types (`on`) or stopped.
    pub(crate) fn want(&mut self, on: bool, now: u64) -> Step {
        let open = self
            .last_ms
            .is_none_or(|t| now >= t.saturating_add(TYPING_EVERY_MS));
        if open {
            // Off to a contact that sees nothing changes nothing; on again refreshes the contact's 15 s
            if !on && !self.shown {
                self.pending = None;
                return Step::Nothing;
            }
            self.send(on, now);
            return Step::Now(on);
        }
        if on == self.shown {
            self.pending = None;
            return Step::Nothing;
        }
        self.pending = Some(on);
        Step::At(self.last_ms.unwrap_or(now).saturating_add(TYPING_EVERY_MS))
    }

    /// The window ended: the wish that waited, if it still changes anything.
    pub(crate) fn due(&mut self, now: u64) -> Option<bool> {
        let on = self.pending?;
        if self
            .last_ms
            .is_some_and(|t| now < t.saturating_add(TYPING_EVERY_MS))
        {
            return None;
        }
        self.pending = None;
        if on == self.shown {
            return None;
        }
        self.send(on, now);
        Some(on)
    }

    /// A message went to the contact: its arrival turns typing off there, so nothing is shown and nothing waits.
    pub(crate) fn message_sent(&mut self) {
        self.shown = false;
        self.pending = None;
    }

    fn send(&mut self, on: bool, now: u64) {
        self.last_ms = Some(now);
        self.shown = on;
        self.pending = None;
    }
}

/// The receiver's side of one link.
#[derive(Debug, Default)]
pub(crate) struct In {
    /// While on: when it goes off by itself, ms.
    until: Option<u64>,
    /// The newest frame's `ts`: an older or equal one is a replay.
    last_ts: u64,
}

impl In {
    /// A frame with the sender's `ts` says `on`. Returns the new state when it changed (an event to send).
    pub(crate) fn frame(&mut self, ts: u64, on: bool, now: u64) -> Option<bool> {
        if ts <= self.last_ts || ts.abs_diff(now) > MAX_SKEW_MS {
            return None;
        }
        self.last_ts = ts;
        let was = self.until.is_some();
        self.until = on.then(|| now.saturating_add(TYPING_OFF_AFTER_MS));
        (was != on).then_some(on)
    }

    /// The time passed: `true` when typing went off by itself now (an event to send).
    pub(crate) fn expire(&mut self, now: u64) -> bool {
        if self.until.is_some_and(|u| now >= u) {
            self.until = None;
            return true;
        }
        false
    }

    /// A message of the contact arrived: `true` when typing was on and is off now.
    pub(crate) fn message(&mut self) -> bool {
        self.until.take().is_some()
    }

    /// When it goes off by itself, if on.
    pub(crate) fn until(&self) -> Option<u64> {
        self.until
    }

    /// The newest frame's `ts` taken.
    pub(crate) fn last_ts(&self) -> u64 {
        self.last_ts
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const T: u64 = 1_800_000_000_000;

    #[test]
    fn a_contact_the_presence_rule_excludes_or_an_old_node_gets_nothing() {
        // D-174: level 3 and up, or Close and Family whatever the level; never Limited or Blocked
        assert_eq!(may_send(true, 3, Closeness::Normal, true), Ok(()));
        assert_eq!(may_send(true, 1, Closeness::Close, true), Ok(()));
        assert_eq!(may_send(true, 2, Closeness::Family, true), Ok(()));
        assert_eq!(
            may_send(true, 2, Closeness::Normal, true),
            Err(Outcome::Presence)
        );
        assert_eq!(
            may_send(true, 5, Closeness::Limited, true),
            Err(Outcome::Presence)
        );
        assert_eq!(
            may_send(true, 5, Closeness::Blocked, true),
            Err(Outcome::Presence)
        );
        // A node without `typing/1` gets nothing, even from a close contact
        assert_eq!(
            may_send(true, 5, Closeness::Family, false),
            Err(Outcome::Update)
        );
        // Nor a contact that has not accepted
        assert_eq!(
            may_send(false, 5, Closeness::Family, true),
            Err(Outcome::NotAccepted)
        );
        assert!(may_show(true, Closeness::Limited));
        assert!(!may_show(true, Closeness::Blocked));
        assert!(!may_show(false, Closeness::Family));
    }

    #[test]
    fn at_most_one_frame_per_five_seconds_the_newest_wish_after() {
        let mut o = Out::default();
        assert_eq!(o.want(true, T), Step::Now(true));
        // Typing goes on: nothing more inside the window
        assert_eq!(o.want(true, T + 1_000), Step::Nothing);
        assert_eq!(o.want(true, T + 4_999), Step::Nothing);
        // The refresh after it, so the contact's 15 s never run out while typing goes on
        assert_eq!(o.want(true, T + 5_000), Step::Now(true));
        // Off inside the window waits for its end; on again cancels it
        assert_eq!(o.want(false, T + 6_000), Step::At(T + 10_000));
        assert_eq!(o.due(T + 9_999), None, "not before the window ends");
        assert_eq!(o.want(true, T + 7_000), Step::Nothing);
        assert_eq!(o.due(T + 10_000), None, "nothing waited");
        assert_eq!(o.want(false, T + 8_000), Step::At(T + 10_000));
        assert_eq!(o.due(T + 10_000), Some(false));
        assert_eq!(o.due(T + 10_001), None, "once");
        // Off to a contact that sees nothing sends nothing
        assert_eq!(o.want(false, T + 20_000), Step::Nothing);
        // In any 5 s there is one frame at most: count them over a burst of wishes
        let mut o = Out::default();
        let mut sent = vec![];
        for i in 0..200u64 {
            let now = T + i * 100;
            if let Step::Now(_) = o.want(i % 3 != 0, now) {
                sent.push(now);
            }
            if o.due(now).is_some() {
                sent.push(now);
            }
        }
        for w in sent.windows(2) {
            assert!(w[1] - w[0] >= TYPING_EVERY_MS, "{sent:?}");
        }
    }

    #[test]
    fn a_message_sent_means_the_contact_sees_typing_off() {
        let mut o = Out::default();
        assert_eq!(o.want(true, T), Step::Now(true));
        o.message_sent();
        // Off after the message changes nothing; typing again waits for the window
        assert_eq!(o.want(false, T + 1_000), Step::Nothing);
        assert_eq!(o.want(true, T + 2_000), Step::At(T + 5_000));
        assert_eq!(o.due(T + 5_000), Some(true));
    }

    #[test]
    fn the_receiver_turns_typing_off_after_fifteen_seconds_or_on_a_message() {
        let mut i = In::default();
        assert_eq!(i.frame(T, true, T), Some(true));
        assert!(!i.expire(T + TYPING_OFF_AFTER_MS - 1));
        // A refresh extends it, with no new event
        assert_eq!(i.frame(T + 5_000, true, T + 5_000), None);
        assert!(!i.expire(T + TYPING_OFF_AFTER_MS + 1));
        assert!(i.expire(T + 5_000 + TYPING_OFF_AFTER_MS));
        assert!(!i.until().is_some());
        assert!(!i.expire(T + 60_000), "once");
        // A message of the contact turns it off at once
        assert_eq!(i.frame(T + 61_000, true, T + 61_000), Some(true));
        assert!(i.message());
        assert!(!i.message());
        // Off by the frame
        assert_eq!(i.frame(T + 62_000, true, T + 62_000), Some(true));
        assert_eq!(i.frame(T + 63_000, false, T + 63_000), Some(false));
        assert_eq!(i.until(), None);
    }

    #[test]
    fn the_receiver_drops_a_replayed_or_stale_frame() {
        let mut i = In::default();
        assert_eq!(i.frame(T, true, T), Some(true));
        assert_eq!(i.frame(T + 1, false, T + 1), Some(false));
        // The server plays the old "on" again
        assert_eq!(i.frame(T, true, T + 2), None);
        assert!(!i.until().is_some());
        // Too far from this clock, either way
        assert_eq!(i.frame(T + 10, true, T + 10 + MAX_SKEW_MS + 1), None);
        assert_eq!(i.frame(T + 10 + MAX_SKEW_MS + 1, true, T), None);
    }
}
