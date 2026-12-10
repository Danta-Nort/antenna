// SPDX-License-Identifier: AGPL-3.0-only
//! The one place that names the openmls crypto provider (D-153).
//!
//! The RustCrypto provider (`openmls_rust_crypto`) is used today. The libcrux provider, the first choice, cannot be
//! built into the daemon yet: it enables the `rand` feature of `libcrux-ml-kem` 0.0.10, whose `incremental` module
//! (which SPQR needs) does not compile with that feature against rand 0.10, and both `libcrux-kem` 0.0.9 and SPQR
//! 1.6/1.7 pin `libcrux-ml-kem` 0.0.10 (TROUBLESHOOTING "openmls with the libcrux provider in the daemon"). Swapping
//! back is this file only: the stored state is openmls's own storage map and does not depend on the provider.

/// The openmls provider: crypto, randomness and the in-memory storage this crate snapshots.
pub(crate) type Provider = openmls_rust_crypto::OpenMlsRustCrypto;
/// The provider's crypto half, for the group signature key.
pub(crate) type Crypto = openmls_rust_crypto::RustCrypto;

/// A fresh provider with an empty storage.
pub(crate) fn new() -> Provider {
    Provider::default()
}

/// A fresh crypto provider (signing outside a group's provider).
pub(crate) fn crypto() -> Crypto {
    Crypto::default()
}
