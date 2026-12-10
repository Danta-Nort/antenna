// SPDX-License-Identifier: AGPL-3.0-only
//! Typed errors of the mailbox API (MAILBOX §4.6): every error answer is `{ "error": code }` with the HTTP status the
//! code maps to. Messages are for the server's own log; they never carry capabilities or blob bytes (SPEC §13).

use std::fmt;

/// Error codes of the mailbox API (MAILBOX §4.6, "Errors").
pub mod code {
    /// The request is not valid CBOR of the expected shape, has unknown fields, trailing bytes or a wrong size (400).
    pub const BAD_REQUEST: &str = "bad_request";
    /// No such mailbox, or a wrong capability: the two are never told apart (404).
    pub const UNKNOWN: &str = "unknown";
    /// A path the server does not serve (404).
    pub const NOT_FOUND: &str = "not_found";
    /// The method is not allowed on this path (405).
    pub const METHOD: &str = "method_not_allowed";
    /// `create` came without a proof of work (403).
    pub const POW_REQUIRED: &str = "pow_required";
    /// The proof of work is stale, too weak, for another request or already used (403).
    pub const POW_INVALID: &str = "pow_invalid";
    /// A mailbox with this read or write ID already exists; the recipient takes a new seed (409).
    pub const EXISTS: &str = "exists";
    /// The body or the blob is larger than the server accepts (413).
    pub const TOO_LARGE: &str = "too_large";
    /// Too many requests from this address prefix or for this mailbox; `Retry-After` says when to try again (429).
    pub const RATE_LIMITED: &str = "rate_limited";
    /// The mailbox is full (507); the sender keeps the blob in its outbox.
    pub const QUOTA: &str = "quota";
    /// The server's storage is at the operator's threshold, or it is shutting down (503).
    pub const BUSY: &str = "busy";
    /// A fault of the server itself (500).
    pub const INTERNAL: &str = "internal";
    /// The push target is no longer valid: the platform refused the device's token, or the handle expired (410,
    /// MAILBOX §6.3); a mailbox removes its push target. Also a write to the held address of a request inbox that
    /// went (MAILBOX §4.6): the adder fetches the name's card again.
    pub const GONE: &str = "gone";
    /// The push gateway's code for this token is wrong or expired (403).
    pub const FORBIDDEN: &str = "forbidden";
    /// The platform's push service could not be reached or refused for another reason (502).
    pub const PUSH_FAILED: &str = "push_failed";
    /// Directory: the signature does not verify under the record's key (a `PUT`) or the stored record's key (a
    /// `DELETE`) (403).
    pub const BAD_SIGNATURE: &str = "bad_signature";
    /// Directory: the name has a record of another key, or is held for another key (409).
    pub const TAKEN: &str = "taken";
    /// Directory: `seq` is not higher than the key's last one (409); a replayed or out-of-order change.
    pub const STALE: &str = "stale";
    /// The request's body did not arrive within its deadline (408); the connection is closed after the answer.
    pub const TIMEOUT: &str = "timeout";
}

/// An error of the mailbox server: a code from [`code`] and a message for the log.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Error {
    /// One of the [`code`] constants; callers match on it.
    pub code: &'static str,
    /// A short description for the server's log, never a capability or blob bytes.
    pub message: String,
    /// Seconds to wait, for [`code::RATE_LIMITED`].
    pub retry_after: Option<u64>,
}

impl Error {
    /// An error with this code and message.
    pub fn new(code: &'static str, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
            retry_after: None,
        }
    }

    /// [`code::BAD_REQUEST`].
    pub fn bad(message: impl Into<String>) -> Self {
        Self::new(code::BAD_REQUEST, message)
    }

    /// [`code::UNKNOWN`]: the same answer for a missing mailbox and a wrong capability.
    pub fn unknown() -> Self {
        Self::new(code::UNKNOWN, "no such mailbox")
    }

    /// [`code::RATE_LIMITED`] with the seconds until the window resets.
    pub fn rate_limited(what: &str, retry_after: u64) -> Self {
        Self {
            code: code::RATE_LIMITED,
            message: format!("rate limited: {what}"),
            retry_after: Some(retry_after.max(1)),
        }
    }

    /// [`code::INTERNAL`] with a short context prefix (`db: …`).
    pub fn internal(context: &str, err: impl fmt::Display) -> Self {
        Self::new(code::INTERNAL, format!("{context}: {err}"))
    }

    /// The HTTP status of this error (MAILBOX §4.6).
    pub fn status(&self) -> u16 {
        match self.code {
            code::BAD_REQUEST => 400,
            code::UNKNOWN | code::NOT_FOUND => 404,
            code::METHOD => 405,
            code::POW_REQUIRED | code::POW_INVALID | code::FORBIDDEN | code::BAD_SIGNATURE => 403,
            code::GONE => 410,
            code::PUSH_FAILED => 502,
            code::EXISTS | code::TAKEN | code::STALE => 409,
            code::TOO_LARGE => 413,
            code::RATE_LIMITED => 429,
            code::QUOTA => 507,
            code::BUSY => 503,
            code::TIMEOUT => 408,
            _ => 500,
        }
    }
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}: {}", self.code, self.message)
    }
}

impl std::error::Error for Error {}

impl From<rusqlite::Error> for Error {
    fn from(e: rusqlite::Error) -> Self {
        Self::internal("db", e)
    }
}

/// Result of the mailbox server.
pub type Result<T> = std::result::Result<T, Error>;
