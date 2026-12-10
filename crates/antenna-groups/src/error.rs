// SPDX-License-Identifier: AGPL-3.0-only
//! Typed errors of the group engine: callers match on [`Error::code`], never on the message text.

use std::fmt;

/// Error codes of the group engine.
pub mod code {
    /// A group frame, KeyPackage or Welcome could not be decoded, or is larger than the caps allow.
    pub const MALFORMED: &str = "group_malformed";
    /// MLS refused the message: a wrong epoch, a bad signature, a message for another group, or this node is no
    /// longer a member and holds no key for it.
    pub const UNDECRYPTABLE: &str = "group_undecryptable";
    /// The operation needs the sequencer, and this node is not it (DECISIONS D-154).
    pub const NOT_SEQUENCER: &str = "group_not_sequencer";
    /// A commit or proposal that the group's rules refuse: a commit from a leaf other than the sequencer, a proposal
    /// to add or remove someone else from a member who is not the sequencer.
    pub const NOT_ALLOWED: &str = "group_not_allowed";
    /// The frame cannot be processed yet: it belongs to a later epoch, or it is a commit naming a proposal this node
    /// has not received. Nothing changed; the caller keeps the frame and offers it again after the group changes.
    pub const HOLD: &str = "group_hold";
    /// The member ID is not in the group.
    pub const UNKNOWN_MEMBER: &str = "group_unknown_member";
    /// This node has left or was removed: the group is read-only history.
    pub const INACTIVE: &str = "group_inactive";
    /// The ciphersuite is not supported by this build.
    pub const UNSUPPORTED_SUITE: &str = "group_unsupported_suite";
    /// A stored group state could not be read back (a different format version or damaged bytes).
    pub const STATE: &str = "group_state";
    /// Everything else: a failure inside openmls or its provider that the caller cannot fix.
    pub const INTERNAL: &str = "internal";
}

/// An error of the group engine: a stable code and a short message without keys or message contents (SPEC §13).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Error {
    /// One of the constants in [`code`].
    pub code: &'static str,
    /// What happened, for logs and the owner; never contains secrets or plaintext.
    pub message: String,
}

impl Error {
    /// An error with a code and a message.
    pub fn new(code: &'static str, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
        }
    }

    /// Wraps a foreign error as `internal` with a context prefix. Only the error's `Debug` form is kept; openmls
    /// errors carry no key material or plaintext.
    pub(crate) fn internal(context: &str, err: impl fmt::Debug) -> Self {
        Self::new(code::INTERNAL, format!("{context}: {err:?}"))
    }
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}: {}", self.code, self.message)
    }
}

impl std::error::Error for Error {}

/// The result type of this crate.
pub type Result<T> = std::result::Result<T, Error>;
