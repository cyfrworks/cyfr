// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Shared threads by a test's Gate: another crate's tests make, join and
//! leave them as people of a home do, over the threads of `people()`.

use arca::testkit::delivered;
use arca::{Lane, OutboxRecord, RecordKind, WriteTx};
use prima::{
    Class, PersonId, Reason, Refusal, Revision, ScopeId, ScopeSet, ShareId, SharedThreadId,
};
use sanctum::ops::{
    SharedThreadCreate, SharedThreadHandlers, SharedThreadList, SharedThreadPair,
    SharedThreadPeople, SharedThreadRemove, SharedThreadUpdate,
};
use sanctum::testing::{self, AllowGate, Parts, RefuseGate, Rights, people};
use sanctum::{Admitted, Caller, Entered, RawCall, Sanctum, SharedThreads, Unseated, unrepeatable};
use serde_json::{Value, json};

use super::raw;

struct Tried {
    sanctum: Sanctum,
    rights: Rights,
}

fn tried() -> Tried {
    let gate = AllowGate::default();
    let rights = gate.rights.clone();
    let sanctum = gate.sanctum(Parts::default());
    Tried { sanctum, rights }
}

impl Tried {
    /// What `person` does in one transaction with a call of theirs.
    async fn does<T: Send + 'static>(
        &self,
        person: PersonId,
        act: impl for<'x> FnOnce(
            &SharedThreads,
            &WriteTx<'x>,
            &Admitted<SharedThreadCreate>,
        ) -> Result<T, Refusal>
        + Send
        + 'static,
    ) -> Result<T, Refusal> {
        let caller = testing::person(person);
        let call = raw(json!({ "title": "Studio" }));
        let call = self.sanctum.gate().admit(&caller, call).await;
        let call = call.map_err(|why| why.refusal().clone())?;
        let threads = self.sanctum.shared_threads();
        let store = self.sanctum.store();
        store
            .write(Lane::Normal, move |tx| act(&threads, tx, &call))
            .await
    }

    async fn sitting(
        &self,
        person: PersonId,
        thread: SharedThreadId,
    ) -> Result<Vec<PersonId>, Class> {
        let read = self.does(person, move |threads, tx, call| {
            threads.people(tx, &call.seat(tx, thread)?)
        });
        read.await.map_err(|why| why.class)
    }

    /// Whose seats a consumer of a record in `thread`'s scope is given.
    async fn entered(&self, thread: SharedThreadId) -> Vec<PersonId> {
        let reactions = self.sanctum.reactions();
        let entered = self.sanctum.store().write(Lane::Normal, move |tx| {
            let record = OutboxRecord {
                kind: RecordKind::new("a.test.record"),
                source_id: "1".to_owned(),
                source_revision: Revision(1),
                payload: Value::Null,
            };
            let record = delivered(tx, Some(ScopeId::Shared(thread)), record);
            match reactions.enter(tx, &record)? {
                Entered::Seats(seats) => Ok(seats.iter().map(|seat| seat.person()).collect()),
                Entered::Athanor(_) | Entered::Nothing => panic!("it is entered by its seats"),
            }
        });
        entered.await.map_err(|why: Refusal| why).unwrap()
    }
}

#[tokio::test]
async fn a_group_is_made_joined_and_left_until_nobody_sits_there() {
    let tried = tried();
    let [me, other, third] = people().seated;
    let thread = tried.does(me, |threads, tx, call| {
        threads.make(tx, &call.enter(tx)?, "Studio", call.key())
    });
    let thread = thread.await.unwrap();
    assert_eq!(tried.sitting(me, thread).await, Ok(vec![me]));
    assert_eq!(tried.sitting(other, thread).await, Err(Class::NotFound));

    let added = tried.does(me, move |threads, tx, call| {
        let seat = call.seat(tx, thread)?;
        threads.rename(tx, &seat, "Garden")?;
        threads.add(tx, &seat, other)?;
        // A seat that was read before is good for nothing after.
        let stale = threads.add(tx, &seat, third).map_err(|why| why.class);
        assert_eq!(stale, Err(Class::Stale));
        // Someone who sits there already is seated.
        threads.add(tx, &call.seat(tx, thread)?, other)
    });
    assert_eq!(added.await, Ok(()));
    assert_eq!(tried.sitting(other, thread).await, Ok(vec![me, other]));
    assert_eq!(tried.entered(thread).await, [me, other]);
    // Someone nobody knows, and someone the home lets in no more.
    tried.rights.deny(third);
    for person in [PersonId::mint(1, [9; 10]), third] {
        let added = tried.does(me, move |threads, tx, call| {
            threads.add(tx, &call.seat(tx, thread)?, person)
        });
        let refused = added.await.unwrap_err();
        assert_eq!(refused.reason.as_str(), "person_not_found");
    }

    let removed = tried.does(other, move |threads, tx, call| {
        threads.remove(tx, &call.seat(tx, thread)?, me)
    });
    assert_eq!(removed.await, Ok(Unseated { open: true }));
    assert_eq!(tried.sitting(me, thread).await, Err(Class::NotFound));
    let left = tried.does(other, move |threads, tx, call| {
        let seat = call.seat(tx, thread)?;
        threads.leave(tx, seat)
    });
    assert_eq!(left.await, Ok(Unseated { open: false }));
    assert_eq!(tried.sitting(other, thread).await, Err(Class::NotFound));
    assert_eq!(tried.entered(thread).await, []);
}

#[tokio::test]
async fn the_people_of_a_test_have_the_pair_they_are_said_to() {
    let tried = tried();
    let people = people();
    let [me, other, third] = people.seated;
    let pairs = |one: PersonId, with: PersonId| {
        tried.does(one, move |threads, tx, call| {
            threads.pair(tx, &call.enter(tx)?, with)
        })
    };
    assert_eq!(pairs(me, other).await, Ok(people.pair));
    assert_eq!(pairs(other, me).await, Ok(people.pair));
    let made = pairs(third, me).await.unwrap();
    assert!(![people.pair, people.thread].contains(&made));
    assert_eq!(pairs(me, third).await, Ok(made));
    assert_eq!(tried.sitting(me, made).await, Ok(vec![me, third]));
    let alone = pairs(me, me).await.unwrap_err();
    assert_eq!(alone.reason.as_str(), "pair_of_one");

    let pair = people.pair;
    let changed = tried.does(me, move |threads, tx, call| {
        let refused = [
            threads.add(tx, &call.seat(tx, pair)?, third),
            threads.remove(tx, &call.seat(tx, pair)?, other).map(drop),
            threads.leave(tx, call.seat(tx, pair)?).map(drop),
        ];
        Ok(refused.map(|it| it.unwrap_err().reason.as_str().to_owned()))
    });
    assert_eq!(changed.await.unwrap(), ["pair_is_of_two"; 3]);
    // What a test takes away and gives back is what its gate has.
    tried.rights.unseat(me, people.thread);
    assert_eq!(
        tried.sitting(other, people.thread).await,
        Ok(vec![other, third])
    );
    tried.rights.seat_again(me, people.thread);
    let all = Ok(vec![me, other, third]);
    assert_eq!(tried.sitting(me, people.thread).await, all);
    // Whoever is let in no more sits nowhere.
    tried.rights.deny(third);
    assert_eq!(tried.entered(people.thread).await, [me, other]);
}

#[tokio::test]
async fn whoever_uses_a_share_opens_no_thread_in_its_owners_name() {
    let tried = tried();
    let [owner, user, third] = people().seated;
    let share = ShareId::mint(1, [4; 10]);
    tried.rights.share(share, owner, [user]);
    let (shares, threads) = (tried.sanctum.shares(), tried.sanctum.shared_threads());
    let used = tried.sanctum.store().write(Lane::Normal, move |tx| {
        let used = shares.enter(tx, user, share)?;
        Ok::<_, Refusal>([
            threads.make(tx, used.grant(), "Theirs", None),
            threads.pair(tx, used.grant(), third),
        ])
    });
    for refused in used.await.unwrap() {
        let refused = refused.unwrap_err();
        let met = (refused.class, refused.reason.as_str());
        assert_eq!(met, (Class::Forbidden, "not_the_persons_own"));
    }
}

/// Every operation of the family, as another crate's test asks for it.
#[tokio::test]
async fn each_operation_is_answered_by_a_tests_gate() {
    let sanctum = std::sync::Arc::new(tried().sanctum);
    let people = people();
    let [me, other, third] = people.seated;
    let caller = testing::person(me);
    macro_rules! asks {
        ($op:ty, $first:ident, $args:expr) => {{
            let call = sanctum.gate().admit::<$op>(&caller, raw($args)).await;
            let answered = SharedThreadHandlers::$first(&*sanctum, call.unwrap()).await;
            serde_json::to_value(answered.unwrap()).unwrap()
        }};
    }
    let thread = people.thread;
    let known = |person| json!({ "person": person, "account": format!("{person}.dir.test") });
    let everyone = [me, other, third].map(known);
    let there = json!({ "people": { "people": everyone, "more": false } });
    let asked = asks!(SharedThreadPeople, people, json!({ "thread": thread }));
    assert_eq!(asked, there);
    let listed = asks!(SharedThreadList, list, json!({}));
    let group = json!({
        "thread": thread, "kind": "group", "title": "A shared thread",
        "archived": false, "aqua_listens": false,
    });
    let pair = json!({
        "thread": people.pair, "kind": "pair", "with": known(other),
        "archived": false, "aqua_listens": false,
    });
    let mut both = [(thread, group), (people.pair, pair)];
    both.sort_by_key(|(id, _)| *id);
    let both = both.map(|(_, sitting)| sitting);
    assert_eq!(
        listed,
        json!({ "threads": { "threads": both, "more": false } })
    );
    let args = json!({ "thread": thread, "title": "Garden", "archived": true });
    let updated = asks!(SharedThreadUpdate, update, args);
    assert_eq!(updated, json!({ "updated": { "thread": thread } }));
    let args = json!({ "thread": thread, "person": other });
    let gone = asks!(SharedThreadRemove, remove, args.clone());
    let left = json!({ "unseated": { "thread": thread, "person": other, "open": true } });
    assert_eq!(gone, left);
    let added = asks!(sanctum::ops::SharedThreadAdd, add, args);
    assert_eq!(
        added,
        json!({ "seated": { "thread": thread, "person": other } })
    );

    // A keyed call that is made again is answered as it was.
    let keyed = |key: &str, args: Value| RawCall {
        idem: Some(key.to_owned()),
        ..raw(args)
    };
    let mut answers = Vec::new();
    for _ in 0..2 {
        let (first, again) = (sanctum.clone(), sanctum.clone());
        let made = sanctum.gate().answer::<SharedThreadCreate>(
            &caller,
            keyed("one", json!({ "title": "Studio" })),
            move |call| Box::pin(async move { first.create(call).await }),
            move |call| Box::pin(async move { again.create_repeat(call).await }),
        );
        let made = made.await.unwrap().get().to_owned();
        let (first, again) = (sanctum.clone(), sanctum.clone());
        let paired = sanctum.gate().answer::<SharedThreadPair>(
            &caller,
            keyed("two", json!({ "person": third })),
            move |call| Box::pin(async move { SharedThreadHandlers::pair(&*first, call).await }),
            move |call| Box::pin(async move { again.pair_repeat(call).await }),
        );
        answers.push((made, paired.await.unwrap().get().to_owned()));
    }
    assert_eq!(answers[0], answers[1]);

    // An answer names the thread it was read from.
    let asked = sanctum.clone();
    let there = sanctum.gate().answer::<SharedThreadPeople>(
        &caller,
        raw(json!({ "thread": thread })),
        move |call| Box::pin(async move { SharedThreadHandlers::people(&*asked, call).await }),
        unrepeatable,
    );
    let read = there.await.unwrap().read;
    assert_eq!(read, ScopeSet::from_iter([ScopeId::Shared(thread)]));
}

#[tokio::test]
async fn a_gate_that_refuses_refuses_a_consumer_its_seats() {
    let refusal = Refusal::new(Class::Unavailable, Reason::new("asleep"), "Not now.");
    let sanctum = RefuseGate(refusal.clone()).sanctum(Parts::default());
    let reactions = sanctum.reactions();
    let entered = sanctum.store().write(Lane::Normal, move |tx| {
        let record = OutboxRecord {
            kind: RecordKind::new("a.test.record"),
            source_id: "1".to_owned(),
            source_revision: Revision(1),
            payload: Value::Null,
        };
        let record = delivered(tx, Some(ScopeId::Shared(people().thread)), record);
        reactions.enter(tx, &record).map(drop)
    });
    assert_eq!(entered.await, Err(refusal.clone()));
    let caller: Caller = testing::person(people().seated[0]);
    let call = raw(json!({ "title": "Studio" }));
    let admitted = sanctum.gate().admit::<SharedThreadCreate>(&caller, call);
    assert_eq!(admitted.await.map(drop).unwrap_err().refusal(), &refusal);
}
