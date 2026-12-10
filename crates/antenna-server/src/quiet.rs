// SPDX-License-Identifier: AGPL-3.0-only
//! Quiet frames in memory only (MAILBOX §4.11, D-231): a frame put with `qput` is held for a reader that polls its
//! mailbox now (or polled within the last [`HOLD_S`] seconds, the moment between two long polls), for at most
//! [`HOLD_S`] seconds, and dropped otherwise. Nothing here touches the store, the disk or the log; the map is keyed by
//! the mailbox's read ID (the hash the store keeps, never a capability) and forgets a mailbox [`HOLD_S`] seconds after
//! its last reader went.

use std::collections::{HashMap, VecDeque};

use antenna_proto::quiet::{HOLD_PER_BOX, HOLD_S};

/// Mailboxes the hub keeps at once; past it a new reader is not registered (its poll still works, without quiet
/// frames) and a frame for an unregistered mailbox is dropped.
const MAX_BOXES: usize = 200_000;

#[derive(Default)]
struct Slot {
    /// Open polls that asked for quiet frames.
    open: u32,
    /// When the last such poll ended (or began), seconds.
    seen: u64,
    /// Held frames with the second they came.
    frames: VecDeque<(u64, Vec<u8>)>,
}

impl Slot {
    fn listened(&self, now: u64) -> bool {
        self.open > 0 || now <= self.seen.saturating_add(HOLD_S)
    }
}

/// The frames held for readers, by read ID.
#[derive(Default)]
pub struct Hub {
    boxes: HashMap<[u8; 32], Slot>,
    /// When the hub last forgot what nobody polls, seconds: it does so itself at most once a minute.
    swept: u64,
}

impl Hub {
    /// A poll that asks for quiet frames opens on these mailboxes.
    pub fn listen(&mut self, rids: &[[u8; 32]], now: u64) {
        if now >= self.swept.saturating_add(60) || self.boxes.len() >= MAX_BOXES {
            self.sweep(now);
        }
        for rid in rids {
            if !self.boxes.contains_key(rid) && self.boxes.len() >= MAX_BOXES {
                continue;
            }
            let s = self.boxes.entry(*rid).or_default();
            s.open = s.open.saturating_add(1);
            s.seen = now;
        }
    }

    /// That poll ended.
    pub fn unlisten(&mut self, rids: &[[u8; 32]], now: u64) {
        for rid in rids {
            if let Some(s) = self.boxes.get_mut(rid) {
                s.open = s.open.saturating_sub(1);
                s.seen = now;
            }
        }
    }

    /// A frame for the mailbox `rid`: held when a reader polls it (or did a moment ago), dropped otherwise. Whether it
    /// was held is for the server only, never for the writer's answer.
    pub fn offer(&mut self, rid: &[u8; 32], blob: Vec<u8>, now: u64) -> bool {
        let Some(s) = self.boxes.get_mut(rid) else {
            return false;
        };
        if !s.listened(now) {
            return false;
        }
        s.frames.retain(|(t, _)| now <= t.saturating_add(HOLD_S));
        while s.frames.len() >= HOLD_PER_BOX {
            s.frames.pop_front();
        }
        s.frames.push_back((now, blob));
        true
    }

    /// The frames held for `rid` that are still fresh, oldest first; they are gone from the hub after this.
    pub fn take(&mut self, rid: &[u8; 32], now: u64) -> Vec<Vec<u8>> {
        let Some(s) = self.boxes.get_mut(rid) else {
            return vec![];
        };
        s.frames
            .drain(..)
            .filter(|(t, _)| now <= t.saturating_add(HOLD_S))
            .map(|(_, b)| b)
            .collect()
    }

    /// Forgets mailboxes nobody polls any more and frames past their hold.
    pub fn sweep(&mut self, now: u64) {
        self.swept = now;
        self.boxes.retain(|_, s| {
            s.frames.retain(|(t, _)| now <= t.saturating_add(HOLD_S));
            s.listened(now) || !s.frames.is_empty()
        });
    }

    /// How many mailboxes the hub keeps (tests).
    pub fn len(&self) -> usize {
        self.boxes.len()
    }

    /// The hub keeps nothing.
    pub fn is_empty(&self) -> bool {
        self.boxes.is_empty()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const R: [u8; 32] = [7; 32];

    #[test]
    fn a_frame_without_a_reader_is_dropped_and_one_with_a_reader_is_held_five_seconds() {
        let mut h = Hub::default();
        assert!(!h.offer(&R, vec![1], 100), "nobody polls: dropped");
        assert!(h.take(&R, 100).is_empty());
        h.listen(&[R], 100);
        assert!(h.offer(&R, vec![2], 101));
        assert_eq!(h.take(&R, 101), vec![vec![2]]);
        assert!(h.take(&R, 101).is_empty(), "taken once");
        // Held between two polls, at most HOLD_S
        h.unlisten(&[R], 102);
        assert!(h.offer(&R, vec![3], 103), "the reader polled a moment ago");
        assert!(h.take(&R, 103 + HOLD_S + 1).is_empty(), "past its hold");
        assert!(
            !h.offer(&R, vec![4], 102 + HOLD_S + 1),
            "the reader is gone"
        );
        h.sweep(200);
        assert!(h.is_empty(), "nothing kept once the reader went");
    }

    #[test]
    fn a_mailbox_holds_a_few_frames_the_newest_ones() {
        let mut h = Hub::default();
        h.listen(&[R], 0);
        for i in 0..(HOLD_PER_BOX as u8 + 3) {
            assert!(h.offer(&R, vec![i], 0));
        }
        let got = h.take(&R, 0);
        assert_eq!(got.len(), HOLD_PER_BOX);
        assert_eq!(got.last(), Some(&vec![HOLD_PER_BOX as u8 + 2]));
    }
}
