// SPDX-License-Identifier: AGPL-3.0-only
//! The member's signature key in one group.
//!
//! Every group gets a fresh key (GROUPS.md §2.2): two groups cannot link a member by key, and no link key is reused.
//! Key generation and signing are the provider's (`provider.rs`); this file only keeps the key and hands it to
//! openmls through its `Signer` trait. Nothing cryptographic is implemented here (SPEC §15).

use crate::provider::{self, Crypto};
use openmls::prelude::SignatureScheme;
use openmls_traits::crypto::OpenMlsCrypto;
use openmls_traits::signatures::{Signer, SignerError};
use zeroize::Zeroizing;

use crate::error::{Error, Result};

/// A group signature key pair. The private half is wiped from memory on drop.
pub(crate) struct GroupSigner {
    scheme: SignatureScheme,
    private: Zeroizing<Vec<u8>>,
    public: Vec<u8>,
}

impl GroupSigner {
    /// A new key pair from the provider's random source.
    pub(crate) fn generate(crypto: &Crypto, scheme: SignatureScheme) -> Result<Self> {
        let (private, public) = crypto
            .signature_key_gen(scheme)
            .map_err(|e| Error::internal("signature key", e))?;
        Ok(Self {
            scheme,
            private: Zeroizing::new(private),
            public,
        })
    }

    /// A key pair read back from a stored state.
    pub(crate) fn from_parts(scheme: SignatureScheme, private: Vec<u8>, public: Vec<u8>) -> Self {
        Self {
            scheme,
            private: Zeroizing::new(private),
            public,
        }
    }

    pub(crate) fn public(&self) -> &[u8] {
        &self.public
    }

    pub(crate) fn private(&self) -> &[u8] {
        &self.private
    }
}

impl Signer for GroupSigner {
    fn sign(&self, payload: &[u8]) -> std::result::Result<Vec<u8>, SignerError> {
        // A fresh crypto provider per signature: it holds only a random source, and openmls's `Signer` gives no
        // access to the group's provider here.
        let crypto = provider::crypto();
        crypto
            .sign(self.scheme, payload, &self.private)
            .map_err(|_| SignerError::SigningError)
    }

    fn signature_scheme(&self) -> SignatureScheme {
        self.scheme
    }
}
