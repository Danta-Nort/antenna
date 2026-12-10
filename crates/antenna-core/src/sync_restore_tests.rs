// SPDX-License-Identifier: AGPL-3.0-only
// Restoring a contact's lost history only with the owner's consent (D-164 amended 2026-12-07): the serving side's
// decisions. Included in `sync::tests`.
mod restore {
    use super::*;
    use crate::restore::{
        ALLOW_MS, ASK_EVERY_MS, Asked, Gate, Held, PENDING_MS, info, split_want,
    };

    /// Four of my messages, my copy checked, and the contact's real summary (equal to mine).
    fn four() -> (TestDb, Index, Vec<MessageId>, SyncSummary) {
        let (d, mut db, link, seed, own, peer) = db_with_link();
        for i in 0..4 {
            add(&mut db, &link, &seed, own, peer, &format!("private {i}"));
        }
        let a = audit(&mut db, &link, own, peer).unwrap();
        let heads = Db::heads(db.conn(), &link).unwrap();
        let real = summary(&a.index, &heads, AuditState::Ok, LinkState::Ok);
        ((d, db, link, seed, own, peer), a.index, heads, real)
    }

    /// The holder of a seized phone's receive store (the link keys, no history) claims none of my messages and more of
    /// its own than I have, so it does not look rolled back. The contact had proved holding all four: nothing is
    /// resent; the four wait as a restore for the owner.
    #[test]
    fn a_contact_that_confirmed_my_messages_gets_none_resent_without_consent() {
        let ((_d, db, link, _seed, own, _peer), index, heads, real) = four();
        let c = compare(
            db.conn(),
            &link,
            &index,
            &heads,
            &AuditState::Ok,
            &real,
            Held::default(),
        )
        .unwrap();
        assert!(c.equal);
        assert_eq!(c.proven, Held { mine: 4, theirs: 0 });
        let mut forged = real.clone();
        forged.heads = vec![];
        for au in &mut forged.authors {
            if au.author == own {
                au.count = 0;
                au.tip = history::CHAIN_ZERO;
            } else {
                au.count = 1 << 40;
                au.tip = [0xab; 32];
            }
        }
        let c = compare(
            db.conn(),
            &link,
            &index,
            &heads,
            &AuditState::Ok,
            &forged,
            c.proven,
        )
        .unwrap();
        assert!(
            c.push.is_empty() && !c.peer_rolled_back,
            "a contact that confirmed 4 of my messages and now claims none gets them resent without consent: push {:?}",
            c.push.iter().map(|(_, f, t)| (*f, *t)).collect::<Vec<_>>()
        );
        assert_eq!(c.restore, vec![(own, 1, 4)]);
    }

    /// Messages the contact never confirmed (it was offline, a message got lost) flow as before, with no prompt; only
    /// the part it had confirmed is held.
    #[test]
    fn messages_the_contact_never_confirmed_flow_without_a_prompt() {
        let ((_d, db, link, _seed, own, _peer), index, heads, real) = four();
        let at = |n: u64| index.mine.at(db.conn(), &link, &own, n).unwrap();
        let mut two = real.clone();
        two.heads = vec![];
        two.authors[0].count = 2;
        two.authors[0].tip = at(2);
        // It proved holding 2 earlier: 3..4 are ordinary catch-up
        let c = compare(
            db.conn(),
            &link,
            &index,
            &heads,
            &AuditState::Ok,
            &two,
            Held { mine: 2, theirs: 0 },
        )
        .unwrap();
        assert_eq!((c.push.clone(), c.restore.clone()), (vec![(own, 3, 4)], vec![]));
        assert_eq!(c.proven.mine, 2);
        // Nothing proven before (a link older than this gate): everything flows as it always did
        let c = compare(
            db.conn(),
            &link,
            &index,
            &heads,
            &AuditState::Ok,
            &two,
            Held::default(),
        )
        .unwrap();
        assert_eq!((c.push.clone(), c.restore.clone()), (vec![(own, 3, 4)], vec![]));
        // It proved 3 and now says 1: 2..3 is a restore, 4 still flows
        let mut one = two.clone();
        one.authors[0].count = 1;
        one.authors[0].tip = at(1);
        let c = compare(
            db.conn(),
            &link,
            &index,
            &heads,
            &AuditState::Ok,
            &one,
            Held { mine: 3, theirs: 0 },
        )
        .unwrap();
        assert_eq!(
            (c.push.clone(), c.restore.clone()),
            (vec![(own, 4, 4)], vec![(own, 2, 3)])
        );
        // A summary that proves less never lowers what was proven (the caller keeps the maximum)
        let mut held = Held { mine: 3, theirs: 0 };
        assert!(!held.raise(c.proven));
        assert_eq!(held.mine, 3);
    }

    /// The other path: `chain` with step 1 gives the IDs, `want` asks for them. Inside the proven prefix nothing is
    /// resent without the owner's consent, either author's messages alike; outside it, and while restoring is allowed,
    /// they are. One message at a place this side knows differs (divergence evidence, repair) is served as before.
    #[test]
    fn chain_and_want_get_nothing_the_contact_had_confirmed_without_consent() {
        let ((_d, db, link, _seed, own, _peer), index, _heads, _real) = four();
        let q = ChainQuery {
            author: own,
            from: 1,
            to: 4,
            step: 1,
        };
        let points = chain_points(db.conn(), &link, &index, &q, |_| [0; 32]).unwrap();
        let ids: Vec<MessageId> = points.iter().filter_map(|p| p.id).collect();
        assert_eq!(ids.len(), 4);
        let msgs = || {
            ids.iter()
                .map(|id| Db::message_by_id(db.conn(), &link, id).unwrap().unwrap())
                .collect::<Vec<_>>()
        };
        let held = Held { mine: 4, theirs: 0 };
        let s = split_want(msgs(), &own, held, false, &[], true);
        assert!(
            s.serve.is_empty(),
            "want resends {} message(s) the contact had confirmed holding, without the owner's consent",
            s.serve.len()
        );
        assert_eq!(s.restore.len(), 4);
        // Allowed: everything
        let s = split_want(msgs(), &own, held, true, &[], true);
        assert_eq!((s.serve.len(), s.restore.len()), (4, 0));
        // Only 2 were proven: 3 and 4 are ordinary, 1 and 2 wait
        let s = split_want(msgs(), &own, Held { mine: 2, theirs: 0 }, false, &[], true);
        let served: Vec<u64> = s.serve.iter().map(|m| m.n).collect();
        assert_eq!((served, s.restore.len()), (vec![3, 4], 2));
        // One message at a known divergence: served, once the daily allowance permits
        let one = || msgs().into_iter().filter(|m| m.n == 2).collect::<Vec<_>>();
        let s = split_want(one(), &own, held, false, &[(own, 2)], true);
        assert!(s.free_used && s.serve.len() == 1);
        let s = split_want(one(), &own, held, false, &[(own, 2)], false);
        assert_eq!((s.serve.len(), s.restore.len()), (0, 1));
        // Not at the divergence, or more than one: a restore
        let s = split_want(one(), &own, held, false, &[(own, 3)], true);
        assert_eq!((s.serve.len(), s.restore.len()), (0, 1));
        let s = split_want(msgs(), &own, held, false, &[(own, 2)], true);
        assert_eq!((s.serve.len(), s.restore.len()), (0, 4));
    }

    /// One request per link, counted and dated; it grows, it is not raised again within a day (a declined one counts),
    /// it goes after a week; allowing opens the link for a while.
    #[test]
    fn a_restore_request_is_one_per_link_and_rate_limited() {
        let ((_d, db, link, _seed, own, peer), _index, _heads, _real) = four();
        let t0 = 1_000_000_000_000;
        let mut g = Gate::default();
        assert_eq!(g.ask(t0, true, (2, 3)), Asked::Raised);
        assert_eq!(g.ask(t0 + 1, true, (2, 3)), Asked::Quiet);
        assert_eq!(g.ask(t0 + 2, true, (1, 4)), Asked::Grew);
        g.save(db.conn(), &link).unwrap();
        let g2 = Gate::load(db.conn(), &link).unwrap();
        assert_eq!(g2, g);
        let r = info(db.conn(), &link, &own, &peer, g.pending.as_ref().unwrap()).unwrap();
        assert_eq!((r.count, r.from_ms, r.to_ms, r.at_ms), (4, 5, 5, t0));
        assert_eq!(r.expires_ms, t0 + PENDING_MS);
        // Declined: nothing new for a day, then a new request
        g.decline(t0 + 10);
        assert!(g.pending.is_none() && !g.allowed(t0 + 11));
        assert_eq!(g.ask(t0 + 20, true, (1, 4)), Asked::Quiet);
        assert!(g.pending.is_none());
        assert_eq!(g.ask(t0 + 10 + ASK_EVERY_MS, true, (1, 4)), Asked::Raised);
        // Unanswered for a week: dropped
        assert!(g.expire(t0 + 10 + ASK_EVERY_MS + PENDING_MS));
        // Allowed: the link restores freely for a while
        let t1 = t0 + 100 * ASK_EVERY_MS;
        assert_eq!(g.ask(t1, true, (1, 4)), Asked::Raised);
        g.allow(t1);
        assert!(g.pending.is_none() && g.allowed(t1 + ALLOW_MS - 1) && !g.allowed(t1 + ALLOW_MS));
    }
}
