// SPDX-License-Identifier: AGPL-3.0-only
//! The stored form of a group or invitee state.
//!
//! openmls keeps its state (tree, epoch secrets, pending proposals, KeyPackage private keys) in a key-value storage
//! provider. We use its in-memory provider and write the whole map, with this node's group signature key, as one CBOR
//! value that the core keeps in its SQLCipher database (GROUPS.md §5 "Storage"): the database is the only place it
//! is ever written, and restoring an old database is caught there by the state counter (PROTOCOL §17).
//!
//! Format version 1: a CBOR map `{v, suite, member_id, sig_private, sig_public, group_id?, storage: [[key, value]…]}`
//! with the storage entries sorted by key, so the same state always encodes to the same bytes.

use crate::provider::{self, Provider};
use openmls::prelude::GroupId;
use openmls_traits::OpenMlsProvider;
use serde::{Deserialize, Serialize};
use serde_bytes::ByteBuf;
use zeroize::{Zeroize, Zeroizing};

use crate::error::{Error, Result, code};
use crate::signer::GroupSigner;
use crate::{MemberId, Suite};

const VERSION: u8 = 1;

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Stored {
    v: u8,
    suite: u16,
    member_id: ByteBuf,
    sig_private: ByteBuf,
    sig_public: ByteBuf,
    group_id: Option<ByteBuf>,
    storage: Vec<(ByteBuf, ByteBuf)>,
}

impl Drop for Stored {
    fn drop(&mut self) {
        self.sig_private.as_mut_slice().zeroize();
        for (_, v) in &mut self.storage {
            v.as_mut_slice().zeroize();
        }
    }
}

pub(crate) struct Decoded {
    pub(crate) provider: Provider,
    pub(crate) signer: GroupSigner,
    pub(crate) member_id: MemberId,
    pub(crate) suite: Suite,
    pub(crate) group_id: Option<Vec<u8>>,
}

pub(crate) fn encode(
    provider: &Provider,
    signer: &GroupSigner,
    member_id: &MemberId,
    suite: Suite,
    group_id: Option<&GroupId>,
) -> Result<Zeroizing<Vec<u8>>> {
    let mut storage: Vec<(ByteBuf, ByteBuf)> = {
        let map = provider
            .storage()
            .values
            .read()
            .map_err(|_| Error::new(code::INTERNAL, "storage lock poisoned"))?;
        map.iter()
            .map(|(k, v)| (ByteBuf::from(k.clone()), ByteBuf::from(v.clone())))
            .collect()
    };
    storage.sort_by(|a, b| a.0.cmp(&b.0));
    let stored = Stored {
        v: VERSION,
        suite: suite.code(),
        member_id: ByteBuf::from(member_id.to_vec()),
        sig_private: ByteBuf::from(signer.private().to_vec()),
        sig_public: ByteBuf::from(signer.public().to_vec()),
        group_id: group_id.map(|g| ByteBuf::from(g.as_slice().to_vec())),
        storage,
    };
    let mut out = Zeroizing::new(Vec::new());
    ciborium::into_writer(&stored, &mut *out).map_err(|e| Error::internal("state encode", e))?;
    Ok(out)
}

pub(crate) fn decode(bytes: &[u8]) -> Result<Decoded> {
    let mut stored: Stored = ciborium::from_reader(bytes)
        .map_err(|_| Error::new(code::STATE, "group state does not decode"))?;
    if stored.v != VERSION {
        return Err(Error::new(
            code::STATE,
            format!("group state version {} is not supported", stored.v),
        ));
    }
    let suite = Suite::from_code(stored.suite)?;
    let member_id: MemberId = stored
        .member_id
        .as_slice()
        .try_into()
        .map_err(|_| Error::new(code::STATE, "member ID is not 32 bytes"))?;
    let provider = provider::new();
    {
        let mut map = provider
            .storage()
            .values
            .write()
            .map_err(|_| Error::new(code::INTERNAL, "storage lock poisoned"))?;
        for (k, v) in &stored.storage {
            map.insert(k.to_vec(), v.to_vec());
        }
    }
    let signer = GroupSigner::from_parts(
        suite.ciphersuite().signature_algorithm(),
        std::mem::take(&mut stored.sig_private).into_vec(),
        stored.sig_public.to_vec(),
    );
    let group_id = stored.group_id.as_ref().map(|g| g.to_vec());
    Ok(Decoded {
        provider,
        signer,
        member_id,
        suite,
        group_id,
    })
}
