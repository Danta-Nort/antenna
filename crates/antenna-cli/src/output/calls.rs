// SPDX-License-Identifier: AGPL-3.0-only
//! Calls and relays (x-control/7, CONTROL §35) for humans. No secret is in these replies; credentials of ICE servers
//! are not printed either (`--json` has them for a program that needs them).

use antenna_proto::control::{CallInfo, CallServers, CallsReply, RelayGrants};

use super::clean;

pub(super) fn servers(s: &CallServers) {
    outln!("ICE servers ({} transport):", s.policy);
    for t in &s.servers {
        outln!(
            "  {} (until {})",
            t.urls
                .iter()
                .map(|u| clean(u))
                .collect::<Vec<_>>()
                .join(" "),
            t.expires
        );
    }
    if s.servers.is_empty() {
        outln!("  none: add a relay (antenna call-relay add) or ask a contact to share one");
    }
}

pub(super) fn call(c: &CallInfo) {
    let reason = c
        .reason
        .map(|r| {
            format!(
                " ({})",
                serde_json::to_value(r)
                    .unwrap_or_default()
                    .as_str()
                    .unwrap_or("")
            )
        })
        .unwrap_or_default();
    outln!(
        "{} {:?} call {} {}: {:?}{}{}",
        c.call,
        c.media,
        if matches!(c.direction, antenna_proto::control::CallDirection::Outgoing) {
            "to"
        } else {
            "from"
        },
        clean(&c.contact),
        c.phase,
        reason,
        if c.relay_only { ", relay only" } else { "" }
    );
}

pub(super) fn calls(c: &CallsReply) {
    if c.calls.is_empty() {
        outln!("no calls");
    }
    for x in &c.calls {
        call(x);
    }
}

pub(super) fn relays(g: &RelayGrants) {
    if g.own.is_empty() && g.received.is_empty() {
        outln!("no relays: add yours with antenna call-relay add (packaging/relay sets one up)");
    }
    for r in &g.own {
        outln!(
            "{} (yours, revision {}): {}",
            clean(&r.id),
            r.rev,
            r.urls
                .iter()
                .map(|u| clean(u))
                .collect::<Vec<_>>()
                .join(" ")
        );
        for s in &r.shared {
            outln!(
                "  shared with {} ({:?}){}",
                clean(&s.contact),
                s.scope,
                if s.delivered {
                    ""
                } else {
                    ", not delivered yet"
                }
            );
        }
    }
    for r in &g.received {
        outln!(
            "{} (from {}, {:?}): {}",
            clean(&r.id),
            clean(r.from.as_deref().unwrap_or("")),
            r.scope,
            r.urls
                .iter()
                .map(|u| clean(u))
                .collect::<Vec<_>>()
                .join(" ")
        );
    }
}

/// A recording of a call (x-control/9, CONTROL §43): the CLI has no recording commands, but `--json`-less output of a
/// raw request or an event still reads.
pub(super) fn recording(r: &antenna_proto::control::RecordingInfo) {
    let word = |v: serde_json::Value| v.as_str().unwrap_or("").to_string();
    outln!(
        "{} recording with {}: {}{}",
        r.call,
        clean(&r.contact),
        word(serde_json::to_value(r.phase).unwrap_or_default()),
        r.reason
            .map(|x| format!(" ({})", word(serde_json::to_value(x).unwrap_or_default())))
            .unwrap_or_default()
    );
}

/// The recordings.
pub(super) fn recordings(r: &antenna_proto::control::RecordingsReply) {
    if r.recordings.is_empty() {
        outln!("no recordings");
    }
    for x in &r.recordings {
        recording(x);
    }
}
