// SPDX-License-Identifier: AGPL-3.0-only
//! Note to Self for humans (CONTROL §46, D-196): one line per note. Texts and names are the owner's own but may have
//! come from another device, so they are escaped like contact data.

use antenna_proto::control::{NoteEventBody, NoteView, NotesReply};

use super::clean;

/// One note: its ID, where it was written, and its text or file.
pub(super) fn note(n: &NoteView) {
    let from = n
        .from
        .as_deref()
        .map(|f| format!(" (from {})", clean(f)))
        .unwrap_or_default();
    let what = match (&n.text, &n.file) {
        (Some(t), _) => clean(t),
        (None, Some(f)) => match &f.path {
            Some(p) => format!(
                "{} ({} bytes, {}) at {}",
                clean(&f.name),
                f.size,
                f.state,
                clean(p)
            ),
            None => format!("{} ({} bytes, {})", clean(&f.name), f.size, f.state),
        },
        (None, None) => String::new(),
    };
    let synced = if n.synced > 0 {
        format!(", on {} other device(s)", n.synced)
    } else {
        String::new()
    };
    outln!("{}{from}{synced}  {what}", n.id);
}

/// `notes`: oldest first.
pub(super) fn notes(r: &NotesReply) {
    if r.notes.is_empty() {
        outln!("no notes");
    }
    for n in &r.notes {
        note(n);
    }
    outln!("notes go to {} other device(s) of yours", r.devices);
}

/// The `note` event.
pub(super) fn event(e: &NoteEventBody) {
    match &e.note {
        Some(n) => {
            outln!("note {}:", clean(&e.change));
            note(n);
        }
        None => outln!("note {}: {}", clean(&e.change), e.id),
    }
}
