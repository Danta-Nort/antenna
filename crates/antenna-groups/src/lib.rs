// SPDX-License-Identifier: AGPL-3.0-only
//! Group conversations of Antenna on MLS (RFC 9420), through `openmls` (SPEC §7, §14;
//! DECISIONS D-153…D-156; design: `docs/proposals/GROUPS.md`).
//!
//! **Experimental** (`docs/STACK.md` "Principle: proven technology first", GROUPS.md §8): the first ciphersuite is classical
//! (`MLS_128_DHKEMX25519_CHACHA20POLY1305_SHA256_Ed25519`), so group frames stored on a mailbox are **not
//! post-quantum at rest**; the Welcome and KeyPackages travel inside the post-quantum pairwise links. The suite is a
//! group parameter ([`Suite`]), never a constant, so the default moves to a PQ suite when WATCHLIST W-09 is met.
//!
//! This crate is the engine only: it holds no network, no database and no policy beyond the MLS rules of the
//! sequencer (D-154). The core binds member IDs to contacts, stores [`Group::save`] in SQLCipher, carries frames and
//! applies trust levels.

pub mod calls;
mod error;
mod group;
mod identity;
mod provider;
mod signer;
mod state;

pub use calls::{CallKeys, CallMember, SframeSuite};
pub use error::{Error, Result, code};
pub use group::{Commit, Group, Invitee, ProposalKind, Received};

use openmls::prelude::Ciphersuite;

/// A member's ID in one group: 32 random bytes, the identity of its MLS basic credential. Never derived from, or
/// reused with, any link key (GROUPS.md §2.2).
pub type MemberId = [u8; MEMBER_ID_LEN];

/// Length of a [`MemberId`].
pub const MEMBER_ID_LEN: usize = 32;

/// The group context extension that names the sequencer (a private-use extension type of RFC 9420 §17.3; its data is
/// the sequencer's 32-byte member ID).
pub const SEQUENCER_EXTENSION: u16 = 0xff41;

/// The largest group frame accepted for decoding (1 MiB); anything larger is refused before openmls parses it.
pub const MAX_FRAME: usize = 1 << 20;

/// The MLS ciphersuite of a group.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Suite {
    /// `MLS_128_DHKEMX25519_CHACHA20POLY1305_SHA256_Ed25519` (0x0003): classical, the default of the experimental
    /// stage (D-153).
    Classic,
}

impl Suite {
    /// The openmls ciphersuite.
    pub(crate) fn ciphersuite(self) -> Ciphersuite {
        match self {
            Suite::Classic => Ciphersuite::MLS_128_DHKEMX25519_CHACHA20POLY1305_SHA256_Ed25519,
        }
    }

    /// The suite's registry code point (`0x0003` for [`Suite::Classic`]).
    pub fn code(self) -> u16 {
        u16::from(self.ciphersuite())
    }

    /// The suite with this code point, if this build supports it.
    pub fn from_code(code: u16) -> Result<Self> {
        // The draft PQ suites of openmls (`draft-ietf-mls-pq-ciphersuites` feature) join this list when W-09 is met;
        // enabling that feature today pulls `openmls_sqlite_storage` and a second SQLite into the lockfile.
        let all = [Suite::Classic];
        all.into_iter().find(|s| s.code() == code).ok_or_else(|| {
            Error::new(
                error::code::UNSUPPORTED_SUITE,
                format!("ciphersuite {code:#06x}"),
            )
        })
    }
}
