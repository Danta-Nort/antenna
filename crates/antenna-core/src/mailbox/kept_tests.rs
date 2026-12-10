// SPDX-License-Identifier: AGPL-3.0-only
//! A call on a locked phone and what waited for the history (D-217 with D-164 as amended 2026-12-06): the phone's
//! link on a split store, opened on the receive store alone, takes the contact's text and then a call's turns, each a
//! step of the ratchet; once the history opens, the text is there.

use std::{
    sync::{Arc, Mutex},
    time::Duration,
};

use antenna_proto::{Body, LinkId, MessageType, RoutingBlob, call::CallMessage, mailbox::MbxCall};
use zeroize::Zeroizing;

use crate::{
    crypto,
    e2e::{self, PairingE2e, address_names, new_identity},
    history,
    linksync::Via,
    mailbox::{self, kept},
    node::{LinkShared, NodeConfig},
    statefile::StateFile,
    store::{Db, NewLink, PairRole},
    transport::{NetConfig, RelayConfig},
};

const TEXT: &str = "call me when you can";

/// The phone's folder with one link, its store split (the app unlocked once since the update), and the contact's
/// side of the link's ratchet with the contact's link-root seed.
struct Setup {
    dir: tempfile::TempDir,
    key: crypto::Secret32,
    history_key: crypto::Secret32,
    link: LinkId,
    local: String,
    remote: String,
    phone_root: [u8; 32],
    contact: PairingE2e,
    contact_seed: crypto::Secret32,
    contact_root: [u8; 32],
}

fn setup() -> Setup {
    let link = LinkId([0x52; 32]);
    let (cn, pn) = address_names(&link);
    let (c_id, c_reg) = new_identity();
    let (p_id, p_reg) = new_identity();
    let c_pub = c_id.identity_key().serialize().to_vec();
    let p_pub = p_id.identity_key().serialize().to_vec();
    let mut contact = PairingE2e::new(c_id, c_reg, &cn, &pn, &p_pub).unwrap();
    let mut phone = PairingE2e::new(p_id, p_reg, &pn, &cn, &c_pub).unwrap();
    phone
        .process_bundle(&contact.make_bundle().unwrap())
        .unwrap();
    let m = phone.encrypt(b"init").unwrap();
    contact.decrypt(m.kind, &m.bytes).unwrap();
    let m = contact.encrypt(b"ack").unwrap();
    phone.decrypt(m.kind, &m.bytes).unwrap();
    let ex = phone.export().unwrap();

    let dir = tempfile::tempdir().unwrap();
    let key = crypto::random_secret();
    let history_key = crypto::random_secret();
    let phone_seed = crypto::random_secret();
    let phone_root = history::public_key(&phone_seed);
    let contact_seed = crypto::random_secret();
    let contact_root = history::public_key(&contact_seed);
    {
        let mut db = Db::open(&dir.path().join(crate::store::FILE_NAME), &key).unwrap();
        db.insert_link(
            &NewLink {
                link_id: link,
                role: PairRole::Joiner,
                label: Some("alice".into()),
                trust: 3,
                pair_version: 1,
                via: crate::contacts::Via::Code,
                verified: true,
                state: crate::contacts::ContactState::Active,
                accept_trust: None,
                transcript_hash: [1; 32],
                pairing_kx: "X25519MLKEM768".into(),
                local_secret: crypto::random_secret(),
                peer_endpoint: history::public_key(&crypto::random_secret()),
                peer_addrs: Default::default(),
                root_ed25519_seed: phone_seed,
                root_ed25519_pk: phone_root,
                root_mldsa_seed: crypto::random_secret(),
                root_mldsa_vk: vec![4; 1952],
                peer_root_ed25519: contact_root,
                peer_root_mldsa: vec![6; 1952],
                sig_local_addr: pn.clone(),
                sig_remote_addr: cn.clone(),
                sig_identity_keypair: ex.identity_keypair,
                sig_registration_id: ex.registration_id,
                sig_remote_identity: ex.remote_identity,
                sig_session_record: ex.session_record,
            },
            crate::now_ms(),
        )
        .unwrap();
    }
    crate::store::split::migrate(dir.path(), &key, &history_key).unwrap();
    Setup {
        dir,
        key,
        history_key,
        link,
        local: pn,
        remote: cn,
        phone_root,
        contact,
        contact_seed,
        contact_root,
    }
}

/// The phone's link over `db`, as a session holds it (no endpoint, nobody listening to what follows a message).
fn link_over(s: &Setup, db: Db) -> (Arc<Mutex<Db>>, Arc<LinkShared>) {
    let row = db.link(&s.link).unwrap();
    let mbx = mailbox::MbxShared::load(
        &db,
        mailbox::MailboxConfig {
            wait: Duration::ZERO,
            http_loopback: false,
            get_boxes: mailbox::GET_BOXES,
            test_via: None,
        },
    );
    let db = Arc::new(Mutex::new(db));
    let cfg = Arc::new(NodeConfig::new(
        s.dir.path().to_path_buf(),
        NetConfig {
            relay: RelayConfig::Disabled,
            bind_ip: None,
        },
    ));
    let statefile = Arc::new(StateFile::load(s.dir.path(), Zeroizing::new([9; 32])));
    let link = LinkShared::offline(&row, db.clone(), statefile, cfg, mbx).unwrap();
    (db, link)
}

/// The contact's `plaintext` under the link's ratchet, as it lands in the phone's mailbox.
fn from_contact(s: &mut Setup, plaintext: &[u8]) -> RoutingBlob {
    let enc = s.contact.encrypt(plaintext).unwrap();
    history::seal_blob(&s.link, &enc).unwrap()
}

/// The contact's text (its first history message on the link), signed by its link-root.
fn text(s: &mut Setup) -> RoutingBlob {
    let (bytes, _, _) = history::build(history::NewMessage {
        link: &s.link,
        seed: &s.contact_seed,
        author: s.contact_root,
        recipient: s.phone_root,
        parents: vec![],
        lamport: 1,
        ts: crate::now_ms(),
        n: 1,
        kind: MessageType::Text,
        body: Body::Text(TEXT.into()),
    })
    .unwrap();
    from_contact(s, &bytes)
}

/// The text, then `turns` turns of a call on the locked phone (the contact's step taken, the phone's answer read by the
/// contact), then the history opens. Whether the text is in it.
fn text_after_a_locked_call(turns: usize) -> bool {
    let mut s = setup();
    let mut spool: Vec<RoutingBlob> = vec![];
    {
        let (db, phone) = link_over(&s, Db::open_receive(s.dir.path(), &s.key).unwrap());
        let blob = text(&mut s);
        let r = phone.receive_deliver_via(&blob, Via::Locked).unwrap();
        // What the session cannot keep without the history waits in the spool, as the mailbox reader leaves it
        if !r.kept {
            spool.push(blob);
        }
        for i in 0..turns {
            let step = antenna_proto::to_cbor(&MbxCall {
                call: CallMessage::RelayRevoke {
                    id: format!("turn{i}"),
                },
            })
            .unwrap();
            let blob = from_contact(&mut s, &step);
            let r = phone.receive_deliver_via(&blob, Via::Locked).unwrap();
            assert!(r.call.is_some(), "turn {i}: the call's step is taken");
            // The phone's answer, committed with its ratchet step, read by the contact
            let answer = {
                let mut g = db.lock().unwrap();
                let tx = g.tx().unwrap();
                let enc = e2e::encrypt(&tx, &s.link, &s.local, &s.remote, b"answer").unwrap();
                tx.commit().unwrap();
                enc
            };
            s.contact.decrypt(answer.kind, &answer.bytes).unwrap();
        }
    }
    // The call ended, the phone unlocked: the session opens with the history and takes what waited, in order
    let (db, phone) = link_over(
        &s,
        Db::open_split(s.dir.path(), &s.key, &s.history_key).unwrap(),
    );
    let waiting = kept::waiting(db.lock().unwrap().conn()).unwrap();
    for (id, l) in waiting {
        assert_eq!(l, s.link);
        let _ = phone.receive_kept(id);
    }
    for blob in &spool {
        let _ = phone.receive_deliver_via(blob, Via::Mailbox);
    }
    let g = db.lock().unwrap();
    let n: i64 = g
        .conn()
        .query_row(
            "SELECT count(*) FROM messages WHERE body = ?1",
            [TEXT],
            |r| r.get(0),
        )
        .unwrap();
    let left = kept::waiting(g.conn()).unwrap().len();
    assert_eq!(left, 0, "nothing is left kept after the history took it");
    n == 1
}

/// Every turn of a call is a step of the ratchet (a new receiving chain), and libsignal keeps five old ones: a text the
/// locked phone left undecrypted before the call no longer decrypted after six turns, was refused when the history
/// opened, and never reached the chat. Kept decrypted with its ratchet step, it lands in the history after any number
/// of turns.
#[test]
fn a_text_that_waited_through_a_locked_call_lands_in_the_history() {
    let lost: Vec<usize> = (0..=12)
        .chain([50])
        .filter(|t| !text_after_a_locked_call(*t))
        .collect();
    assert!(
        lost.is_empty(),
        "the text that waited does not reach the history after a locked call of N turns, N in {lost:?}"
    );
}

/// What the locked session keeps is in the receive store only: the history's tables stay empty until the history
/// opens, and the kept row is what an extraction of the receive store would have read from the spool anyway.
#[test]
fn a_locked_session_keeps_the_text_in_the_receive_store_and_commits_nothing_of_the_history() {
    let mut s = setup();
    {
        let (db, phone) = link_over(&s, Db::open_receive(s.dir.path(), &s.key).unwrap());
        let blob = text(&mut s);
        let r = phone.receive_deliver_via(&blob, Via::Locked).unwrap();
        assert!(r.kept && !r.deferred, "kept with its ratchet step");
        let g = db.lock().unwrap();
        assert_eq!(kept::waiting(g.conn()).unwrap().len(), 1);
        // A repeat of the blob (the mailbox read twice) is a duplicate to the ratchet: kept once
        drop(g);
        let r = phone.receive_deliver_via(&blob, Via::Locked).unwrap();
        assert!(!r.kept, "a repeat is not kept again");
        assert_eq!(kept::waiting(db.lock().unwrap().conn()).unwrap().len(), 1);
    }
    let (db, phone) = link_over(
        &s,
        Db::open_split(s.dir.path(), &s.key, &s.history_key).unwrap(),
    );
    let (id, _) = kept::waiting(db.lock().unwrap().conn()).unwrap()[0];
    let r = phone.receive_kept(id).unwrap();
    assert_eq!(r.items.len(), 1, "the text is a new history message");
    assert_eq!(r.items[0].text, TEXT);
    assert!(kept::waiting(db.lock().unwrap().conn()).unwrap().is_empty());
    // Taken twice (a kill between the commit and the drain's own removal): nothing happens the second time
    let again = phone.receive_kept(id).unwrap();
    assert!(again.items.is_empty());
}
