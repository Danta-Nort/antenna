// SPDX-License-Identifier: AGPL-3.0-only
//! Core of the `antennad` daemon (SPEC §3): keys, encrypted store, transport, pairing, E2E, control socket.
//!
//! v0.1 MVP: slice 1 "link" (Argon2id keystore, SQLCipher, pairwise iroh endpoints with an accept-list, pairing,
//! libsignal Triple Ratchet, send queue), slice 2 "agents and permissions" (tokens, policy engine, taint, approval,
//! control protocol), slice 3 "history and integrity" (message signatures, history verification, rollback protection,
//! rekey, receipts in the shared DAG, owner session). Files are slice 4 (the `antenna-files` crate).
//! No custom cryptography (SPEC §7, §15): only audited crates, listed in `docs/PROTOCOL.md` §2.

pub mod addressing;
pub mod agent_api;
mod agent_dir;
mod agent_stop;
pub mod agentid;
pub mod agents;
mod app_hosts;
pub mod approvals;
pub mod autoupdate;
pub mod calls;
pub mod chats;
mod closeness;
pub mod connections;
pub mod contacts;
/// The English BIP-0039 word list moved to `antenna-files` together with the secret scanner (slice 4).
pub use antenna_files::bip39_english;
pub mod control;
pub mod crypto;
#[cfg(windows)]
pub mod data_folder;
pub mod data_lock;
pub mod delegation;
pub mod devices;
pub mod e2e;
pub mod error;
pub mod escalations;
pub mod events;
pub mod extension;
mod file_fate;
mod file_notices;
mod file_prefs;
pub mod files;
mod folders;
pub mod groups;
pub mod history;
pub mod invites;
pub mod keystore;
pub mod lan;
pub mod linksync;
mod live;
pub mod local;
pub mod local_routes;
pub mod mailbox;
pub mod media_info;
pub mod media_play;
mod msgactions;
mod msgforward;
pub mod node;
mod notes;
pub mod owner;
pub mod owner_keys;
mod owner_only;
pub mod pairing;
pub mod pictures;
pub mod policy;
pub mod procinfo;
mod profile;
mod reactions;
pub mod resident;
mod resident_park;
pub mod restore;
pub mod sandbox;
pub mod search;
mod sent_files;
pub mod statefile;
pub mod store;
pub mod stream;
pub mod sync;
pub mod teams;
pub mod transport;
mod typing;
mod urgent;
pub mod wake;

pub use antenna_proto::ProtocolVersion;

/// Protocol version implemented by this core build.
pub const PROTOCOL_VERSION: ProtocolVersion = ProtocolVersion::CURRENT;

/// Current time, Unix milliseconds.
pub fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

/// The stack of the node's runtime threads (`antennad`, the phone's core): 8 MiB instead of tokio's 2 MiB. The control
/// handler's futures are large (one arm per owner command, the contact paths with pairing, address cards and mailboxes
/// inside), and polled on a worker thread they overflowed 2 MiB as features were added (adding Support, then adding by
/// `@name`, on 2026-12-02's night builds). The memory is reserved, not used: a thread touches only what it needs.
pub const RUNTIME_THREAD_STACK: usize = 8 * 1024 * 1024;
