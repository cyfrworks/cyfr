// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a test's gates say of standings: whoever keeps a schedule, a webhook
//! or a feed tests against them what a home does.

use prima::op::Effect;
use prima::secret::Secret;
use prima::{EntryId, Ingress, PersonId, Reason};
use sanctum::authority::StandingKind;
use sanctum::{Ceiling, Standings};

use super::*;

type Why = (Class, String);

fn short(why: Refusal) -> Why {
    (why.class, why.reason.as_str().to_owned())
}

/// What `ask` comes to in `person`'s own athanor.
async fn own<T: Send + 'static>(
    sanctum: &Arc<Sanctum>,
    person: PersonId,
    ask: impl for<'x> FnOnce(
        &arca::WriteTx<'x>,
        &Standings,
        &arca::AthanorGrant<'x>,
    ) -> Result<T, Refusal>
    + Send
    + 'static,
) -> Result<T, Why> {
    let (gate, caller) = (sanctum.gate(), testing::person(person));
    let call = gate.admit::<ChannelPair>(&caller, raw(pair()));
    let call = call.await.unwrap_or_else(|why| panic!("{why}"));
    let held = sanctum.clone();
    let asked = sanctum.store().write(Lane::Normal, move |tx| {
        ask(tx, &held.standings(), &call.enter(tx)?)
    });
    asked.await.map_err(short)
}

async fn holds(sanctum: &Arc<Sanctum>, id: StandingId) -> Result<(PersonId, Ceiling), Why> {
    let standings = sanctum.standings();
    let held = sanctum.store().write(Lane::Normal, move |tx| {
        let live = standings.hold(tx, id)?;
        Ok::<_, Refusal>((live.person(), live.ceiling().clone()))
    });
    held.await.map_err(short)
}

#[tokio::test]
async fn a_tests_gate_moves_a_standing_as_a_home_does() {
    let sanctum = Arc::new(AllowGate::default().sanctum(Parts::default()));
    let [me, other, _] = people().seated;
    let nobody = Err((Class::Unauthenticated, "not_signed_in".to_owned()));
    let effects = || vec![Effect::Execute];
    for kind in StandingKind::ALL {
        let made = own(&sanctum, me, move |tx, standings, me| {
            let effects = effects();
            standings.mint(tx, me, Ceiling { kind, effects })
        });
        let made = made.await;
        if matches!(kind, StandingKind::Key | StandingKind::Channel) {
            let refused = "standing_made_by_its_own_operation".to_owned();
            assert_eq!(made, Err((Class::InvalidArgument, refused)));
            continue;
        }
        let id = made.unwrap();
        let held = Ceiling {
            kind,
            effects: Vec::new(),
        };
        assert_eq!(holds(&sanctum, id).await, Ok((me, held.clone())));

        type Ask = for<'x> fn(
            &arca::WriteTx<'x>,
            &Standings,
            &arca::AthanorGrant<'x>,
            StandingId,
        ) -> Result<(), Refusal>;
        let pause: Ask = |tx, standings, me, id| standings.suspend(tx, me, id);
        let give_back: Ask = |tx, standings, me, id| standings.reenable(tx, me, id, None);
        let end: Ask = |tx, standings, me, id| standings.revoke(tx, me, id);
        let bind: Ask =
            |tx, standings, me, id| standings.sign_with(tx, me, id, EntryId::mint(1, [1; 10]));
        let signed = own(&sanctum, me, move |tx, it, me| bind(tx, it, me, id)).await;
        assert_eq!(signed.is_ok(), kind == StandingKind::Webhook);

        let not_moved = Err((Class::Conflict, "standing_not_moved".to_owned()));
        for (nth, (ask, answers, acts, moves)) in [
            (give_back, Ok(()), true, false),
            (pause, Ok(()), false, true),
            (pause, Ok(()), false, false),
            (give_back, Ok(()), true, true),
            (end, Ok(()), false, true),
            (end, Ok(()), false, false),
            (pause, not_moved.clone(), false, false),
            (give_back, not_moved, false, false),
        ]
        .into_iter()
        .enumerate()
        {
            let started = sanctum.watch_execution(me, Some(id));
            // Nobody but its person finds it.
            let theirs = own(&sanctum, other, move |tx, it, owner| ask(tx, it, owner, id));
            let not_found = (Class::NotFound, "standing_not_found".to_owned());
            assert_eq!(theirs.await, Err(not_found));
            let asked = own(&sanctum, me, move |tx, it, me| ask(tx, it, me, id));
            assert_eq!(asked.await, answers, "{kind:?} {nth}");
            let expected = if acts {
                Ok((me, held.clone()))
            } else {
                nobody.clone()
            };
            assert_eq!(holds(&sanctum, id).await, expected, "{kind:?} {nth}");
            assert_eq!(started.is_cancelled(), moves, "{kind:?} {nth}");
        }
    }
}

#[tokio::test]
async fn a_tests_gate_knows_the_keys_a_test_tells_it_of() {
    let gate = AllowGate::default();
    let rights = gate.rights.clone();
    let sanctum = gate.sanctum(Parts::default());
    let person = people().seated[0];
    let by = async |token: &str| {
        let token = Secret::new(token.to_owned());
        let caller = sanctum.standings().key(&token, Ingress::Tunnel).await;
        let caller = caller.map(|it| (it.standing(), it.person()));
        caller.map_err(short)
    };
    let nobody = Err((Class::Unauthenticated, "not_signed_in".to_owned()));
    let [key, chat] = [1, 2].map(|n| StandingId::mint(1, [n; 10]));
    for (standing, kind) in [(key, StandingKind::Key), (chat, StandingKind::Channel)] {
        let effects = vec![Effect::Read];
        rights.stand(standing, person, Ceiling { kind, effects });
    }
    assert_eq!(by("a key").await, nobody);
    rights.key(key, "a key");
    rights.key(chat, "a chat");
    assert_eq!(by("a key").await, Ok((Some(key), Some(person))));
    for none in ["a chat", "another", ""] {
        assert_eq!(by(none).await, nobody);
    }
    rights.end_standing(key);
    assert_eq!(by("a key").await, nobody);
}

/// A gate that refuses everyone refuses whoever presents a key, as told.
#[tokio::test]
async fn a_gate_that_refuses_refuses_a_key_so() {
    let why = Refusal::new(Class::Unavailable, Reason::new("closed"), "Closed.");
    let sanctum = RefuseGate(why.clone()).sanctum(Parts::default());
    let token = Secret::new("a key".to_owned());
    let refused = sanctum.standings().key(&token, Ingress::Loopback).await;
    assert_eq!(refused.map(drop), Err(why));
}
