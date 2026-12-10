// SPDX-License-Identifier: AGPL-3.0-only
//! Adding contacts (D-171, `docs/proposals/CONTACTS.md`; PROTOCOL §29, CONTROL §41; experimental): how a link was
//! made, whether its keys were verified, and where it stands as a message request.

use crate::error::{Error, Result};

pub mod catalog;
pub mod db;
pub mod directory;
pub(crate) mod held;
pub(crate) mod inbox;
mod lookup;
mod public_profile;
mod requests;
pub(crate) mod run;
pub mod saved;
pub mod short_qr;
pub mod support;
pub(crate) mod username;

pub(crate) use run::{ContactsState, Job, hold_send, state_of};

/// The link an event is about, if any: an event about a link that is not an ordinary contact yet is not an agent's
/// business (CONTACTS §6.4).
pub(crate) fn event_link(ev: &crate::events::NodeEvent) -> Option<antenna_proto::LinkId> {
    use crate::events::NodeEvent as E;
    match ev {
        E::Message { link, .. }
        | E::Status { link, .. }
        | E::Contact { link, .. }
        | E::History { link, .. }
        | E::File { link, .. }
        | E::Rekey { link, .. }
        | E::Stream { link, .. }
        | E::Device { link, .. }
        | E::Reactions { link, .. }
        | E::Typing { link, .. }
        | E::ContactAccepted { link, .. } => Some(*link),
        E::ContactState { link, .. } | E::MessageChanged { link, .. } => *link,
        _ => None,
    }
}

/// The control protocol version that knows message requests and the contact fields (`x-control/9`, CONTROL §41).
pub const CONTROL_SINCE: u8 = 9;

/// How a link was made (PROTOCOL §29, CONTACTS §4).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Via {
    /// Pairing v1: the owners compared the code before the link worked.
    Code,
    /// Pairing v2 through a link (`link` invite).
    Link,
    /// Pairing v2 through a QR code scanned in person (`qr` invite).
    Qr,
    /// Pairing v2 through a published `@name` (`address` invite).
    Username,
}

impl Via {
    /// Name in the DB and on the control socket.
    pub fn as_str(self) -> &'static str {
        match self {
            Via::Code => "code",
            Via::Link => "link",
            Via::Qr => "qr",
            Via::Username => "username",
        }
    }

    /// From the DB.
    pub fn parse(s: &str) -> Result<Self> {
        match s {
            "code" => Ok(Via::Code),
            "link" => Ok(Via::Link),
            "qr" => Ok(Via::Qr),
            "username" => Ok(Via::Username),
            _ => Err(Error::internal("db: bad via")),
        }
    }
}

/// Where a contact stands (CONTACTS §6.1).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ContactState {
    /// The adder's side: no pairing yet; messages wait in the adder's store.
    Pending,
    /// The adder's side: paired, waiting for the other side to accept.
    Requested,
    /// The receiver's side: paired, shown under "Message requests"; nothing reaches chats, agents or notifications.
    Request,
    /// An ordinary contact.
    Active,
}

impl ContactState {
    /// Name in the DB and on the control socket.
    pub fn as_str(self) -> &'static str {
        match self {
            ContactState::Pending => "pending",
            ContactState::Requested => "requested",
            ContactState::Request => "request",
            ContactState::Active => "active",
        }
    }

    /// From the DB.
    pub fn parse(s: &str) -> Result<Self> {
        match s {
            "pending" => Ok(ContactState::Pending),
            "requested" => Ok(ContactState::Requested),
            "request" => Ok(ContactState::Request),
            "active" => Ok(ContactState::Active),
            _ => Err(Error::internal("db: bad contact state")),
        }
    }
}

/// Kind of an invite (CONTACTS §4.1).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum InviteKind {
    /// A link that lives up to 7 days, one use; the contact is added at once (the owner chose whom to give it, D-206).
    Link,
    /// The "My QR code" screen: 10 minutes, one use; the contact is added at once and verified.
    Qr,
    /// Pairing v1: the owners compare a 6-digit code.
    Code,
    /// The address invite behind a published `@name` (CONTACTS §4.1): many uses, v2 only, a request each time.
    Address,
}

impl InviteKind {
    /// Name in the DB and on the control socket.
    pub fn as_str(self) -> &'static str {
        match self {
            InviteKind::Link => "link",
            InviteKind::Qr => "qr",
            InviteKind::Code => "code",
            InviteKind::Address => "address",
        }
    }

    /// From a request or the DB.
    pub fn parse(s: &str) -> Result<Self> {
        match s {
            "link" => Ok(InviteKind::Link),
            "qr" => Ok(InviteKind::Qr),
            "code" => Ok(InviteKind::Code),
            _ => Err(Error::bad_request("invite kind must be link, qr or code")),
        }
    }

    /// The default lifetime of this kind.
    pub fn default_ttl(self) -> std::time::Duration {
        match self {
            InviteKind::Link => LINK_TTL_MAX,
            InviteKind::Qr | InviteKind::Code | InviteKind::Address => {
                std::time::Duration::from_secs(600)
            }
        }
    }

    /// The longest lifetime of this kind.
    pub fn max_ttl(self) -> std::time::Duration {
        match self {
            InviteKind::Link => LINK_TTL_MAX,
            InviteKind::Qr => std::time::Duration::from_secs(600),
            InviteKind::Code => crate::pairing::MAX_TTL,
            InviteKind::Address => std::time::Duration::from_secs(3600),
        }
    }
}

/// The longest life of a `link` invite: 7 days (CONTACTS §4.1).
pub const LINK_TTL_MAX: std::time::Duration = std::time::Duration::from_secs(7 * 24 * 3600);

/// How a v2 pairing ends for each side: the state, the trust it is held at, and the trust it takes on acceptance.
pub(crate) struct Outcome {
    pub state: ContactState,
    pub hold_trust: u8,
    pub accept_trust: Option<u8>,
}

/// The inviter's outcome (CONTACTS §4.1, §6.4): an invite the owner shared (`link`, `qr`; `code` pairs with v1) is
/// consent, so the contact is added at once (D-206); only the address behind a published `@name`, which anyone may
/// find, makes a message request held at level 1; v1 is as before.
pub(crate) fn inviter_outcome(version: u16, kind: InviteKind, trust: u8) -> Outcome {
    if version == antenna_proto::pairing::V1 || kind != InviteKind::Address {
        Outcome {
            state: ContactState::Active,
            hold_trust: trust,
            accept_trust: None,
        }
    } else {
        Outcome {
            state: ContactState::Request,
            hold_trust: 1,
            accept_trust: Some(trust),
        }
    }
}

/// The joiner's outcome (CONTACTS §6.2): after v2 the adder waits for the inviter's `accepted`, relay only (levels
/// 1–2, SPEC §4), and takes its chosen level once it comes. The joiner cannot tell the invite's kind (the link does not
/// carry it) nor whether the inviter is a release before D-206, which still holds a `link` as a request; an inviter
/// that adds the contact at once sends `accepted` right after the pairing.
pub(crate) fn joiner_outcome(version: u16, trust: u8) -> Outcome {
    if version == antenna_proto::pairing::V1 {
        Outcome {
            state: ContactState::Active,
            hold_trust: trust,
            accept_trust: None,
        }
    } else {
        Outcome {
            state: ContactState::Requested,
            hold_trust: trust.min(2),
            accept_trust: Some(trust),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use antenna_proto::pairing::{V1, V2};

    /// D-206: an invite the owner shared adds the contact at once on the inviter's side, at the level it was made
    /// with; only the `@name` address makes a request held at level 1.
    #[test]
    fn a_shared_invite_is_consent_and_only_an_address_makes_a_request() {
        for kind in [InviteKind::Link, InviteKind::Qr, InviteKind::Code] {
            let o = inviter_outcome(V2, kind, 4);
            assert_eq!(
                (o.state, o.hold_trust, o.accept_trust),
                (ContactState::Active, 4, None),
                "{kind:?}"
            );
        }
        let o = inviter_outcome(V2, InviteKind::Address, 4);
        assert_eq!(
            (o.state, o.hold_trust, o.accept_trust),
            (ContactState::Request, 1, Some(4))
        );
        assert_eq!(
            inviter_outcome(V1, InviteKind::Address, 3).state,
            ContactState::Active
        );
        let j = joiner_outcome(V2, 4);
        assert_eq!(
            (j.state, j.hold_trust, j.accept_trust),
            (ContactState::Requested, 2, Some(4))
        );
    }
}
