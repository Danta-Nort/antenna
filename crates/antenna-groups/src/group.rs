// SPDX-License-Identifier: AGPL-3.0-only
//! One node's state in one MLS group, and the node's state while it waits for a Welcome.
//!
//! The rules this file adds on top of RFC 9420 (GROUPS.md §2.5, DECISIONS D-154):
//! - **One sequencer orders membership.** Its member ID is the group context extension
//!   [`SEQUENCER_EXTENSION`]; members process a commit only when its sender is the sequencer's leaf, so two
//!   commits for one epoch cannot exist among honest members. The creator is the first sequencer; the role moves by a
//!   commit that changes the extension.
//! - **Others propose only for themselves.** A member who is not the sequencer may propose its own removal (leaving)
//!   or an update of its own leaf (post-compromise healing); every other proposal is refused by every member.
//! - **A leaf's member ID never changes, and no ID is on two leaves** (D-229): Updates, UpdatePaths, Adds and a
//!   Welcome's tree are checked in [`crate::identity`], since openmls leaves this to the application.
//! - **Every handshake and application message is a ciphertext** (`PURE_CIPHERTEXT` wire format), so a mailbox or a
//!   relay that stores group frames learns neither the contents nor who joined or left.

use crate::provider::{self, Provider};
use openmls::prelude::tls_codec::{Deserialize as _, Serialize as _};
use openmls::prelude::{
    BasicCredential, Capabilities, CredentialType, CredentialWithKey, Extension, ExtensionType,
    Extensions, GroupId, KeyPackage, LeafNodeIndex, MlsGroup, MlsGroupCreateConfig,
    MlsGroupJoinConfig, MlsMessageBodyIn, MlsMessageIn, MlsMessageOut,
    PURE_CIPHERTEXT_WIRE_FORMAT_POLICY, ProcessMessageError, ProcessedMessageContent, Proposal,
    ProtocolMessage, ProtocolVersion, RequiredCapabilitiesExtension, Sender,
    SenderRatchetConfiguration, StageCommitError, StagedWelcome, UnknownExtension,
};
use openmls_traits::OpenMlsProvider;
use openmls_traits::crypto::OpenMlsCrypto;
use openmls_traits::random::OpenMlsRand;
use openmls_traits::signatures::Signer;
use zeroize::Zeroizing;

use crate::error::{Error, Result, code};
use crate::identity;
use crate::signer::GroupSigner;
use crate::state;
use crate::{MAX_FRAME, MEMBER_ID_LEN, MemberId, SEQUENCER_EXTENSION, Suite};

/// How many past epochs keep their message keys, so a message sent just before a commit and delivered just after it
/// still decrypts (fan-out through mailboxes reorders frames across a commit). Two epochs bound how long an old key
/// lives; RFC 9420 §15.2 leaves the number to the application.
const MAX_PAST_EPOCHS: usize = 2;
/// The label prefix of everything [`Group::sign_app`] signs.
const APP_LABEL_PREFIX: &[u8] = b"x/group/";
/// Frames are padded to a multiple of this many bytes, so lengths leak less about short texts.
const PADDING: usize = 64;
/// Out-of-order tolerance and the furthest jump forward in one sender's chain within an epoch.
const OUT_OF_ORDER: u32 = 32;
const MAX_FORWARD: u32 = 1000;

/// A commit made by the sequencer: the frame every remaining member processes, the Welcome for the members it adds
/// (sent to each of them inside their pairwise link, never through a group mailbox: GROUPS.md §2.3), and who changed.
#[derive(Debug, Clone)]
pub struct Commit {
    /// The MLS commit frame for the members of the old epoch (including the members it removes).
    pub frame: Vec<u8>,
    /// The Welcome frame for the added members, when the commit adds anyone.
    pub welcome: Option<Vec<u8>>,
    /// The epoch the commit opens.
    pub epoch: u64,
    /// Member IDs it adds.
    pub added: Vec<MemberId>,
    /// Member IDs it removes.
    pub removed: Vec<MemberId>,
}

/// A membership change a member asks the sequencer to commit.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ProposalKind {
    /// The member leaves the group.
    Leave,
    /// The member refreshes its own leaf keys.
    Update,
}

/// What an incoming group frame turned out to be.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Received {
    /// Application data from a member in the current or a recent epoch.
    Application {
        /// The author's member ID, authenticated by MLS.
        from: MemberId,
        /// The epoch the message was sent in.
        epoch: u64,
        /// The plaintext: the caller's group envelope.
        data: Vec<u8>,
    },
    /// A proposal the rules allow, stored until the sequencer commits it.
    Proposal {
        /// Who proposes.
        from: MemberId,
        /// What.
        kind: ProposalKind,
    },
    /// A commit from the sequencer, already applied.
    Commit {
        /// The epoch it opened.
        epoch: u64,
        /// Who was added.
        added: Vec<MemberId>,
        /// Who was removed.
        removed: Vec<MemberId>,
        /// True when this node was removed: the group is now read-only history here.
        self_removed: bool,
        /// The sequencer after the commit.
        sequencer: MemberId,
    },
}

/// A node that prepared to join a group: it holds the private keys of the KeyPackage it gave the adder and waits for
/// the Welcome.
pub struct Invitee {
    provider: Provider,
    signer: GroupSigner,
    member_id: MemberId,
    suite: Suite,
}

/// This node's state in one group.
pub struct Group {
    // Crate-visible for `calls`, which keys group calls from this state (the exporter and the leaves).
    pub(crate) provider: Provider,
    signer: GroupSigner,
    member_id: MemberId,
    suite: Suite,
    pub(crate) group: MlsGroup,
}

fn provider() -> Result<Provider> {
    Ok(provider::new())
}

fn new_member_id(provider: &Provider) -> Result<MemberId> {
    provider
        .rand()
        .random_array::<MEMBER_ID_LEN>()
        .map_err(|e| Error::internal("random", e))
}

fn capabilities(suite: Suite) -> Capabilities {
    Capabilities::new(
        None,
        Some(&[suite.ciphersuite()]),
        Some(&[ExtensionType::Unknown(SEQUENCER_EXTENSION)]),
        None,
        Some(&[CredentialType::Basic]),
    )
}

fn credential(member_id: &MemberId, signer: &GroupSigner) -> CredentialWithKey {
    CredentialWithKey {
        credential: BasicCredential::new(member_id.to_vec()).into(),
        signature_key: signer.public().to_vec().into(),
    }
}

fn join_config() -> MlsGroupJoinConfig {
    MlsGroupJoinConfig::builder()
        .wire_format_policy(PURE_CIPHERTEXT_WIRE_FORMAT_POLICY)
        .padding_size(PADDING)
        .max_past_epochs(MAX_PAST_EPOCHS)
        .sender_ratchet_configuration(SenderRatchetConfiguration::new(OUT_OF_ORDER, MAX_FORWARD))
        .use_ratchet_tree_extension(true)
        .build()
}

/// The group context extensions: the sequencer, and the requirement that every member understands that extension
/// (RFC 9420 §11.1), without which a commit that hands the role over is invalid.
fn sequencer_extensions(
    sequencer: &MemberId,
) -> Result<Extensions<openmls::prelude::GroupContext>> {
    Extensions::from_vec(vec![
        Extension::RequiredCapabilities(RequiredCapabilitiesExtension::new(
            &[ExtensionType::Unknown(SEQUENCER_EXTENSION)],
            &[],
            &[CredentialType::Basic],
        )),
        Extension::Unknown(SEQUENCER_EXTENSION, UnknownExtension(sequencer.to_vec())),
    ])
    .map_err(|e| Error::internal("extensions", e))
}

fn to_bytes(msg: &MlsMessageOut) -> Result<Vec<u8>> {
    msg.tls_serialize_detached()
        .map_err(|e| Error::internal("encode", e))
}

fn parse(frame: &[u8]) -> Result<MlsMessageBodyIn> {
    if frame.len() > MAX_FRAME {
        return Err(Error::new(code::MALFORMED, "group frame too large"));
    }
    let msg = MlsMessageIn::tls_deserialize_exact(frame)
        .map_err(|_| Error::new(code::MALFORMED, "group frame does not decode"))?;
    Ok(msg.extract())
}

pub(crate) fn member_id_of(bytes: &[u8]) -> Result<MemberId> {
    bytes
        .try_into()
        .map_err(|_| Error::new(code::MALFORMED, "member ID is not 32 bytes"))
}

impl Invitee {
    /// Prepares to join a group of `suite`: a fresh member ID and signature key, and a KeyPackage frame for the adder.
    pub fn new(suite: Suite) -> Result<(Self, Vec<u8>)> {
        let provider = provider()?;
        let signer =
            GroupSigner::generate(provider.crypto(), suite.ciphersuite().signature_algorithm())?;
        let member_id = new_member_id(&provider)?;
        let bundle = KeyPackage::builder()
            .leaf_node_capabilities(capabilities(suite))
            .build(
                suite.ciphersuite(),
                &provider,
                &signer,
                credential(&member_id, &signer),
            )
            .map_err(|e| Error::internal("key package", e))?;
        let frame = to_bytes(&MlsMessageOut::from(bundle.key_package().clone()))?;
        Ok((
            Self {
                provider,
                signer,
                member_id,
                suite,
            },
            frame,
        ))
    }

    /// The member ID this node will have in the group.
    pub fn member_id(&self) -> MemberId {
        self.member_id
    }

    /// Joins with the Welcome the sequencer made for this node's KeyPackage.
    pub fn join(self, welcome: &[u8]) -> Result<Group> {
        let MlsMessageBodyIn::Welcome(welcome) = parse(welcome)? else {
            return Err(Error::new(code::MALFORMED, "not a Welcome"));
        };
        let staged = StagedWelcome::new_from_welcome(&self.provider, &join_config(), welcome, None)
            .map_err(|e| Error::new(code::UNDECRYPTABLE, format!("welcome: {e:?}")))?;
        // Who made the Welcome: the member that signed its GroupInfo (openmls checked that signature)
        let maker = staged
            .welcome_sender()
            .map_err(|e| Error::internal("welcome sender", e))
            .and_then(|leaf| member_id_of(leaf.credential().serialized_content()))?;
        // Every member ID once (D-229): a tree with an ID on two leaves would leave this node unable to tell
        // which leaf speaks for that member
        identity::check_tree(staged.members())?;
        let group = staged
            .into_group(&self.provider)
            .map_err(|e| Error::internal("join", e))?;
        if group.ciphersuite() != self.suite.ciphersuite() {
            return Err(Error::new(
                code::UNSUPPORTED_SUITE,
                "the Welcome uses another ciphersuite",
            ));
        }
        let joined = Group {
            provider: self.provider,
            signer: self.signer,
            member_id: self.member_id,
            suite: self.suite,
            group,
        };
        // A group without a valid sequencer has nobody who may commit: refuse it now rather than hang later.
        // Only the sequencer adds (D-155), so the Welcome must be its own: one made by another member (an add the
        // other members would refuse as a fork) or naming someone else, this joiner included, as the sequencer
        // would have the joiner bind that sequencer to the link of whoever sent the Welcome (GROUPS.md §6).
        if joined.sequencer()? != maker {
            return Err(Error::new(
                code::NOT_ALLOWED,
                "the Welcome was not made by the group's sequencer",
            ));
        }
        Ok(joined)
    }

    /// The state to keep in the encrypted store until the Welcome arrives. Contains private keys.
    pub fn save(&self) -> Result<Zeroizing<Vec<u8>>> {
        state::encode(
            &self.provider,
            &self.signer,
            &self.member_id,
            self.suite,
            None,
        )
    }

    /// Reads back a state written by [`Invitee::save`].
    pub fn restore(bytes: &[u8]) -> Result<Self> {
        let s = state::decode(bytes)?;
        if s.group_id.is_some() {
            return Err(Error::new(
                code::STATE,
                "a joined group's state, not an invitee's",
            ));
        }
        Ok(Self {
            provider: s.provider,
            signer: s.signer,
            member_id: s.member_id,
            suite: s.suite,
        })
    }
}

impl Group {
    /// Creates a group with this node as its only member and its sequencer.
    pub fn create(suite: Suite) -> Result<Self> {
        let provider = provider()?;
        let signer =
            GroupSigner::generate(provider.crypto(), suite.ciphersuite().signature_algorithm())?;
        let member_id = new_member_id(&provider)?;
        let group_id = provider
            .rand()
            .random_vec(32)
            .map_err(|e| Error::internal("random", e))?;
        let config = MlsGroupCreateConfig::builder()
            .ciphersuite(suite.ciphersuite())
            .wire_format_policy(PURE_CIPHERTEXT_WIRE_FORMAT_POLICY)
            .padding_size(PADDING)
            .max_past_epochs(MAX_PAST_EPOCHS)
            .sender_ratchet_configuration(SenderRatchetConfiguration::new(
                OUT_OF_ORDER,
                MAX_FORWARD,
            ))
            .use_ratchet_tree_extension(true)
            .capabilities(capabilities(suite))
            .with_group_context_extensions(sequencer_extensions(&member_id)?)
            .build();
        let group = MlsGroup::new_with_group_id(
            &provider,
            &signer,
            &config,
            GroupId::from_slice(&group_id),
            credential(&member_id, &signer),
        )
        .map_err(|e| Error::internal("create", e))?;
        Ok(Self {
            provider,
            signer,
            member_id,
            suite,
            group,
        })
    }

    /// The group ID (random, 32 bytes): the same for every member.
    pub fn id(&self) -> Vec<u8> {
        self.group.group_id().as_slice().to_vec()
    }

    /// The current epoch.
    pub fn epoch(&self) -> u64 {
        self.group.epoch().as_u64()
    }

    /// The epoch a group ciphertext frame claims, read before any decryption: anyone can write any number there, so it
    /// only bounds what a node keeps for later (PROTOCOL §28.3), never decides what the frame is.
    pub fn claimed_epoch(frame: &[u8]) -> Result<u64> {
        match parse(frame)? {
            MlsMessageBodyIn::PrivateMessage(m) => Ok(m.epoch().as_u64()),
            _ => Err(Error::new(code::MALFORMED, "not a group ciphertext")),
        }
    }

    /// The ciphersuite of the group.
    pub fn suite(&self) -> Suite {
        self.suite
    }

    /// This node's member ID in the group.
    pub fn member_id(&self) -> MemberId {
        self.member_id
    }

    /// False once this node has left or was removed.
    pub fn is_active(&self) -> bool {
        self.group.is_active()
    }

    /// The member IDs of the current epoch, in leaf order.
    pub fn members(&self) -> Vec<MemberId> {
        self.group
            .members()
            .filter_map(|m| member_id_of(m.credential.serialized_content()).ok())
            .collect()
    }

    /// The epoch authenticator: equal on every member that holds the same epoch; a value to compare out of band.
    pub fn epoch_authenticator(&self) -> Vec<u8> {
        self.group.epoch_authenticator().as_slice().to_vec()
    }

    /// The sequencer's member ID, from the group context.
    pub fn sequencer(&self) -> Result<MemberId> {
        let ext = self
            .group
            .extensions()
            .unknown(SEQUENCER_EXTENSION)
            .ok_or_else(|| Error::new(code::NOT_ALLOWED, "the group names no sequencer"))?;
        member_id_of(&ext.0)
    }

    /// True when this node is the sequencer.
    pub fn is_sequencer(&self) -> bool {
        self.sequencer().is_ok_and(|s| s == self.member_id)
    }

    fn require_sequencer(&self) -> Result<()> {
        if !self.is_active() {
            return Err(Error::new(code::INACTIVE, "not a member any more"));
        }
        if !self.is_sequencer() {
            return Err(Error::new(
                code::NOT_SEQUENCER,
                "only the sequencer changes membership",
            ));
        }
        Ok(())
    }

    /// The leaf of `id`; an ID on two leaves is refused (D-229), never resolved to the first.
    fn leaf_of(&self, id: &MemberId) -> Result<Option<LeafNodeIndex>> {
        Ok(identity::member_by_id(self.group.members(), id)?.map(|m| m.index))
    }

    fn id_at(&self, leaf: LeafNodeIndex) -> Result<MemberId> {
        let cred = self
            .group
            .member(leaf)
            .ok_or_else(|| Error::new(code::UNKNOWN_MEMBER, "no member at that leaf"))?;
        member_id_of(cred.serialized_content())
    }

    fn finish_commit(
        &mut self,
        frame: MlsMessageOut,
        welcome: Option<MlsMessageOut>,
        before: &[MemberId],
    ) -> Result<Commit> {
        // This node's own commit passes the checks every member makes before merging (D-229), or is dropped here
        let own = self.group.own_leaf_index();
        if let Some(staged) = self.group.pending_commit()
            && let Err(e) = identity::check_commit(&self.group, own, staged)
        {
            self.group
                .clear_pending_commit(self.provider.storage())
                .map_err(|e| Error::internal("clear commit", e))?;
            return Err(e);
        }
        self.group
            .merge_pending_commit(&self.provider)
            .map_err(|e| Error::internal("merge", e))?;
        let after = self.members();
        Ok(Commit {
            frame: to_bytes(&frame)?,
            welcome: welcome.as_ref().map(to_bytes).transpose()?,
            epoch: self.epoch(),
            added: after
                .iter()
                .filter(|m| !before.contains(m))
                .copied()
                .collect(),
            removed: before
                .iter()
                .filter(|m| !after.contains(m))
                .copied()
                .collect(),
        })
    }

    /// Adds the members whose KeyPackage frames are given (sequencer only). Each KeyPackage must have come to this
    /// node inside the pairwise link with that contact: the link is what vouches for the key (GROUPS.md §2.3).
    pub fn add(&mut self, key_packages: &[&[u8]]) -> Result<Commit> {
        self.require_sequencer()?;
        let mut kps = Vec::with_capacity(key_packages.len());
        for frame in key_packages {
            let MlsMessageBodyIn::KeyPackage(kp) = parse(frame)? else {
                return Err(Error::new(code::MALFORMED, "not a KeyPackage"));
            };
            let kp = kp
                .validate(self.provider.crypto(), ProtocolVersion::Mls10)
                .map_err(|e| Error::new(code::MALFORMED, format!("key package: {e:?}")))?;
            if kp.ciphersuite() != self.suite.ciphersuite() {
                return Err(Error::new(
                    code::UNSUPPORTED_SUITE,
                    "key package for another ciphersuite",
                ));
            }
            let id = member_id_of(kp.leaf_node().credential().serialized_content())?;
            if self.leaf_of(&id)?.is_some() {
                return Err(Error::new(
                    code::NOT_ALLOWED,
                    "member ID already in the group",
                ));
            }
            kps.push(kp);
        }
        let before = self.members();
        let (frame, welcome, _info) = self
            .group
            .add_members(&self.provider, &self.signer, &kps)
            .map_err(|e| Error::internal("add", e))?;
        self.finish_commit(frame, Some(welcome), &before)
    }

    /// Removes members (sequencer only). The removed members can process this commit, learn that they are out, and
    /// decrypt nothing of the new epoch.
    pub fn remove(&mut self, ids: &[MemberId]) -> Result<Commit> {
        self.require_sequencer()?;
        let mut leaves = Vec::with_capacity(ids.len());
        for id in ids {
            if *id == self.member_id {
                return Err(Error::new(
                    code::NOT_ALLOWED,
                    "the sequencer hands the role over before it leaves",
                ));
            }
            leaves.push(
                self.leaf_of(id)?
                    .ok_or_else(|| Error::new(code::UNKNOWN_MEMBER, "not a member"))?,
            );
        }
        let before = self.members();
        let (frame, welcome, _info) = self
            .group
            .remove_members(&self.provider, &self.signer, &leaves)
            .map_err(|e| Error::internal("remove", e))?;
        self.finish_commit(frame, welcome, &before)
    }

    /// Hands the sequencer role to another member (sequencer only; D-154: by the owner's command).
    pub fn hand_over(&mut self, to: &MemberId) -> Result<Commit> {
        self.require_sequencer()?;
        if self.leaf_of(to)?.is_none() {
            return Err(Error::new(code::UNKNOWN_MEMBER, "not a member"));
        }
        let before = self.members();
        let (frame, welcome, _info) = self
            .group
            .update_group_context_extensions(
                &self.provider,
                sequencer_extensions(to)?,
                &self.signer,
            )
            .map_err(|e| Error::internal("hand over", e))?;
        self.finish_commit(frame, welcome, &before)
    }

    /// A fresh leaf key for this node, committed at once (sequencer only; others use [`Group::propose_update`]).
    pub fn self_update(&mut self) -> Result<Commit> {
        self.require_sequencer()?;
        let before = self.members();
        let bundle = self
            .group
            .self_update(&self.provider, &self.signer, Default::default())
            .map_err(|e| Error::internal("self update", e))?;
        let (frame, welcome, _info) = bundle.into_messages();
        self.finish_commit(frame, welcome, &before)
    }

    /// Asks the sequencer to remove this node. The proposal frame goes to every member (they all store it, so the
    /// sequencer's commit that references it can be processed by everyone).
    pub fn propose_leave(&mut self) -> Result<Vec<u8>> {
        if !self.is_active() {
            return Err(Error::new(code::INACTIVE, "not a member any more"));
        }
        if self.is_sequencer() {
            return Err(Error::new(
                code::NOT_ALLOWED,
                "the sequencer hands the role over before it leaves",
            ));
        }
        let frame = self
            .group
            .leave_group(&self.provider, &self.signer)
            .map_err(|e| Error::internal("leave", e))?;
        to_bytes(&frame)
    }

    /// Asks the sequencer to commit a fresh leaf key for this node (post-compromise healing).
    pub fn propose_update(&mut self) -> Result<Vec<u8>> {
        if !self.is_active() {
            return Err(Error::new(code::INACTIVE, "not a member any more"));
        }
        let (frame, _) = self
            .group
            .propose_self_update(&self.provider, &self.signer, Default::default())
            .map_err(|e| Error::internal("propose update", e))?;
        to_bytes(&frame)
    }

    /// Commits the stored proposals (sequencer only); `None` when there are none.
    pub fn commit_pending(&mut self) -> Result<Option<Commit>> {
        self.require_sequencer()?;
        // An Update that renames its leaf is never committed (D-229): `receive` refuses one, and one already in the
        // store (kept by an older build) is dropped here, so it cannot stop every later commit
        let renaming: Vec<_> = self
            .group
            .pending_proposals()
            .filter(|p| identity::renames(&self.group, p))
            .map(|p| p.proposal_reference_ref().clone())
            .collect();
        for r in &renaming {
            self.group
                .remove_pending_proposal(self.provider.storage(), r)
                .map_err(|e| Error::internal("drop proposal", e))?;
        }
        if self.group.pending_proposals().next().is_none() {
            return Ok(None);
        }
        let before = self.members();
        let (frame, welcome, _info) = self
            .group
            .commit_to_pending_proposals(&self.provider, &self.signer)
            .map_err(|e| Error::internal("commit", e))?;
        self.finish_commit(frame, welcome, &before).map(Some)
    }

    /// Encrypts application data (the caller's group envelope) for the current epoch.
    pub fn encrypt(&mut self, plaintext: &[u8]) -> Result<Vec<u8>> {
        if !self.is_active() {
            return Err(Error::new(code::INACTIVE, "not a member any more"));
        }
        let frame = self
            .group
            .create_message(&self.provider, &self.signer, plaintext)
            .map_err(|e| Error::internal("encrypt", e))?;
        to_bytes(&frame)
    }

    /// Processes an incoming group frame: decrypts application data, stores an allowed proposal, or applies a commit
    /// from the sequencer. Anything else is refused and changes nothing.
    pub fn receive(&mut self, frame: &[u8]) -> Result<Received> {
        if !self.is_active() {
            return Err(Error::new(code::INACTIVE, "not a member any more"));
        }
        let msg: ProtocolMessage = match parse(frame)? {
            // A frame of a later epoch: a commit this node has not seen yet comes before it. Kept by the caller and
            // offered again after the next commit (PROTOCOL §28.3).
            MlsMessageBodyIn::PrivateMessage(m) if m.epoch().as_u64() > self.epoch() => {
                return Err(Error::new(
                    code::HOLD,
                    "a frame of a later epoch than this node's",
                ));
            }
            MlsMessageBodyIn::PrivateMessage(m) => m.into(),
            // Plaintext handshake frames are refused by the PURE_CIPHERTEXT policy anyway; refusing here keeps the
            // reason clear.
            _ => return Err(Error::new(code::MALFORMED, "not a group ciphertext")),
        };
        let processed = self
            .group
            .process_message(&self.provider, msg)
            .map_err(|e| match e {
                // A commit that names a proposal this node has not received yet (a member's leave that went over
                // another link): kept by the caller until the proposal arrives (PROTOCOL §28.3).
                ProcessMessageError::InvalidCommit(StageCommitError::MissingProposal) => {
                    Error::new(code::HOLD, "a commit whose proposal has not arrived yet")
                }
                e => Error::new(code::UNDECRYPTABLE, format!("{e:?}")),
            })?;
        let Sender::Member(sender_leaf) = *processed.sender() else {
            return Err(Error::new(code::NOT_ALLOWED, "sender is not a member"));
        };
        let from = member_id_of(processed.credential().serialized_content())?;
        let epoch = processed.epoch().as_u64();
        match processed.into_content() {
            ProcessedMessageContent::ApplicationMessage(app) => {
                // openmls decrypts a message of a past epoch (MAX_PAST_EPOCHS) when its sender was a member then. A
                // member removed since could keep writing in the old epoch with keys it still holds: its messages
                // count only while it is still a member (GROUPS.md §6, "a removed member's write is unknown").
                if epoch < self.epoch() && !self.members().contains(&from) {
                    return Err(Error::new(
                        code::NOT_ALLOWED,
                        "message from a member removed since its epoch",
                    ));
                }
                Ok(Received::Application {
                    from,
                    epoch,
                    data: app.into_bytes(),
                })
            }
            ProcessedMessageContent::ProposalMessage(queued) => {
                let kind = match queued.proposal() {
                    Proposal::Remove(r) if r.removed() == sender_leaf => ProposalKind::Leave,
                    // Fresh keys for the sender's own leaf, under the same member ID (D-229)
                    Proposal::Update(u) => {
                        identity::check_update(
                            &self.group,
                            &Sender::Member(sender_leaf),
                            u.leaf_node(),
                        )?;
                        ProposalKind::Update
                    }
                    _ => {
                        return Err(Error::new(
                            code::NOT_ALLOWED,
                            "members propose only their own leave or update",
                        ));
                    }
                };
                if self.is_sequencer() && from == self.member_id {
                    return Err(Error::new(code::NOT_ALLOWED, "own proposal echoed back"));
                }
                self.group
                    .store_pending_proposal(self.provider.storage(), *queued)
                    .map_err(|e| Error::internal("store proposal", e))?;
                Ok(Received::Proposal { from, kind })
            }
            ProcessedMessageContent::StagedCommitMessage(staged) => {
                let sequencer = self.sequencer()?;
                if self.id_at(sender_leaf)? != sequencer {
                    // Not merged: the group stays in its epoch, as if the frame never came (D-154).
                    return Err(Error::new(
                        code::NOT_ALLOWED,
                        "commit from a member who is not the sequencer",
                    ));
                }
                // Not merged either: a commit that renames a leaf or adds an ID twice (D-229)
                identity::check_commit(&self.group, sender_leaf, &staged)?;
                // Who the commit adds and removes, read before merging (after it, a removed leaf is gone).
                let mut removed = Vec::new();
                for r in staged.remove_proposals() {
                    removed.push(self.id_at(r.remove_proposal().removed())?);
                }
                let mut added = Vec::new();
                for a in staged.add_proposals() {
                    added.push(member_id_of(
                        a.add_proposal()
                            .key_package()
                            .leaf_node()
                            .credential()
                            .serialized_content(),
                    )?);
                }
                let self_removed = staged.self_removed();
                self.group
                    .merge_staged_commit(&self.provider, *staged)
                    .map_err(|e| Error::internal("merge", e))?;
                let sequencer = if self_removed {
                    sequencer
                } else {
                    self.sequencer()?
                };
                Ok(Received::Commit {
                    epoch: self.epoch(),
                    added,
                    removed,
                    self_removed,
                    sequencer,
                })
            }
            // This node's own frames echoed back by a mailbox or a relay: already applied when they were made.
            ProcessedMessageContent::OwnPendingCommit
            | ProcessedMessageContent::OwnPrivateMessage => {
                Err(Error::new(code::NOT_ALLOWED, "own frame echoed back"))
            }
            ProcessedMessageContent::ExternalJoinProposalMessage(_) => {
                Err(Error::new(code::NOT_ALLOWED, "external joins are not used"))
            }
        }
    }

    /// Signs application-layer bytes (the group envelope, PROTOCOL §28.4) with this node's group signature key.
    /// Only bytes under the `x/group/` label are signed, so this key never signs anything an MLS label could mean
    /// (all of RFC 9420's start with `MLS 1.0 `).
    pub fn sign_app(&self, bytes: &[u8]) -> Result<Vec<u8>> {
        if !bytes.starts_with(APP_LABEL_PREFIX) {
            return Err(Error::new(
                code::NOT_ALLOWED,
                "only x/group/ labelled bytes are signed",
            ));
        }
        self.signer
            .sign(bytes)
            .map_err(|e| Error::internal("sign", e))
    }

    /// Verifies a signature of [`Group::sign_app`] by a current member.
    pub fn verify_app(&self, author: &MemberId, bytes: &[u8], sig: &[u8]) -> Result<()> {
        if !bytes.starts_with(APP_LABEL_PREFIX) {
            return Err(Error::new(
                code::NOT_ALLOWED,
                "only x/group/ labelled bytes are verified",
            ));
        }
        let member = identity::member_by_id(self.group.members(), author)?
            .ok_or_else(|| Error::new(code::UNKNOWN_MEMBER, "the author is not a member"))?;
        self.provider
            .crypto()
            .verify_signature(
                self.suite.ciphersuite().signature_algorithm(),
                bytes,
                &member.signature_key,
                sig,
            )
            .map_err(|_| Error::new(code::NOT_ALLOWED, "bad signature"))
    }

    /// The state to keep in the encrypted store (SQLCipher), written in the same transaction as the group's messages.
    /// Contains private keys and epoch secrets.
    pub fn save(&self) -> Result<Zeroizing<Vec<u8>>> {
        state::encode(
            &self.provider,
            &self.signer,
            &self.member_id,
            self.suite,
            Some(self.group.group_id()),
        )
    }

    /// Reads back a state written by [`Group::save`].
    pub fn restore(bytes: &[u8]) -> Result<Self> {
        let s = state::decode(bytes)?;
        let group_id = s
            .group_id
            .ok_or_else(|| Error::new(code::STATE, "an invitee's state, not a group's"))?;
        let group = MlsGroup::load(s.provider.storage(), &GroupId::from_slice(&group_id))
            .map_err(|e| Error::new(code::STATE, format!("load: {e:?}")))?
            .ok_or_else(|| Error::new(code::STATE, "no group in the state"))?;
        Ok(Self {
            provider: s.provider,
            signer: s.signer,
            member_id: s.member_id,
            suite: s.suite,
            group,
        })
    }
}

#[cfg(test)]
#[path = "group_tests.rs"]
mod tests;
