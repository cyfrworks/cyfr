// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Shared threads in a home: who sits where, and what a seat opens.

use arca::testkit::delivered;
use arca::{
    BlobColumn, Domain, Migration, OutboxRecord, RecordKind, ScopedTx as _, SearchIndex, Table,
    TableScope,
};
use prima::op::{Lane as StreamLane, StreamDecl, StreamKind};
use prima::{Revision, ScopeId, SharedThreadId, StreamName};
use sanctum::ops::settings::Caps;
use sanctum::ops::{
    SharedThreadAdd, SharedThreadCreate, SharedThreadHandlers, SharedThreadList, SharedThreadPair,
    SharedThreadPeople, SharedThreadRemove, SharedThreadUpdate,
};
use sanctum::testing::{KeptThread, by_device, cap, erasing, kept_threads, neighbour, unseated};
use sanctum::{Entered, Grant, SEAT_CHANGED, SHARED_THREADS, SeatChanged, Unseated};

use super::heard::Owed;
use super::*;

/// What is said in a shared thread, as whoever keeps it streams it.
pub(super) struct Said;

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct SaidIn {
    thread: SharedThreadId,
}

impl Bounded for SaidIn {
    fn check(&self) -> Result<(), OutOfBounds> {
        Ok(())
    }
}

impl Stream for Said {
    const NAME: StreamName = StreamName::declared("test.said");
    const DECL: &'static StreamDecl = &StreamDecl {
        name: Self::NAME,
        owner: "test",
        lane: StreamLane::Interactive,
        kind: StreamKind::Journal,
        replay_items: 0,
        planes: &[Plane::External],
        caller: CallerClass::Any,
        scope: ScopeClass::Shared,
        kernel_only: false,
    };
    type Subject = SaidIn;
    type Item = ();

    fn thread(subject: &SaidIn) -> Option<ThreadRef> {
        Some(ThreadRef::Shared(subject.thread))
    }
}

fn no_caps() -> Caps {
    Caps {
        athanor_bytes: None,
        pairs_per_person: None,
        seats_per_thread: None,
        shared_threads_made: None,
    }
}

/// What a caller with no seat is told, whatever they asked of whichever
/// thread.
fn nowhere() -> (Class, String, Stage) {
    at(Class::NotFound, "not_found", Stage::Where)
}

fn refused_by_owner(class: Class, reason: &str) -> (Class, String, Stage) {
    at(class, reason, Stage::Handler)
}

fn seated(people: &[PersonId]) -> Vec<(PersonId, bool, bool)> {
    let mut people = people.to_vec();
    people.sort();
    people.into_iter().map(|it| (it, false, false)).collect()
}

/// A group with these people, each seated once and nobody gone since.
fn a_group(title: &str, people: &[PersonId]) -> KeptThread {
    KeptThread {
        pair: false,
        title: title.to_owned(),
        open: true,
        closed_at: None,
        audience_rev: people.len() as u64,
        rev: people.len() as u64,
        seats: seated(people),
    }
}

impl Home {
    /// Makes one call of the family by its operation's last word.
    pub(super) async fn thread(&self, caller: &Caller, named: &str, raw: RawCall) -> Outcome {
        let gate = self.sanctum.gate();
        macro_rules! by {
            ($op:ty, $first:ident) => {{
                let first = self.sanctum.clone();
                gate.answer::<$op>(
                    caller,
                    raw,
                    move |call| {
                        Box::pin(async move { SharedThreadHandlers::$first(&*first, call).await })
                    },
                    sanctum::unrepeatable,
                )
                .await
            }};
            ($op:ty, $first:ident, $repeat:ident) => {{
                let (first, again) = (self.sanctum.clone(), self.sanctum.clone());
                gate.answer::<$op>(
                    caller,
                    raw,
                    move |call| {
                        Box::pin(async move { SharedThreadHandlers::$first(&*first, call).await })
                    },
                    move |call| Box::pin(async move { again.$repeat(call).await }),
                )
                .await
            }};
        }
        match named {
            "add" => by!(SharedThreadAdd, add),
            "list" => by!(SharedThreadList, list),
            "create" => by!(SharedThreadCreate, create, create_repeat),
            "pair" => by!(SharedThreadPair, pair, pair_repeat),
            "people" => by!(SharedThreadPeople, people),
            "remove" => by!(SharedThreadRemove, remove),
            "update" => by!(SharedThreadUpdate, update),
            _ => panic!("the family has no {named}"),
        }
    }

    pub(super) async fn makes(&self, caller: &Caller, title: &str) -> SharedThreadId {
        let made = self.thread(caller, "create", raw(json!({ "title": title })));
        id_of(&answer(made.await)["created"])
    }

    pub(super) async fn pairs_up(&self, caller: &Caller, person: PersonId) -> SharedThreadId {
        let made = self.thread(caller, "pair", raw(json!({ "person": person })));
        id_of(&answer(made.await)["paired"])
    }

    pub(super) async fn adds(
        &self,
        caller: &Caller,
        thread: SharedThreadId,
        person: PersonId,
    ) -> Outcome {
        let args = json!({ "thread": thread, "person": person });
        self.thread(caller, "add", raw(args)).await
    }

    /// Takes a seat away, and answers whether anyone still sits there.
    pub(super) async fn removes(
        &self,
        caller: &Caller,
        thread: SharedThreadId,
        person: PersonId,
    ) -> Outcome {
        let args = json!({ "thread": thread, "person": person });
        self.thread(caller, "remove", raw(args)).await
    }

    async fn kept(&self, thread: SharedThreadId) -> KeptThread {
        let mut kept = kept_threads(&self.sanctum, vec![thread]).await;
        kept.remove(&thread).expect("the thread is kept")
    }

    /// A group of `maker`'s with everyone of `others`.
    pub(super) async fn group(&self, maker: &Caller, others: &[PersonId]) -> SharedThreadId {
        let thread = self.makes(maker, "Studio").await;
        for person in others {
            answer(self.adds(maker, thread, *person).await);
        }
        thread
    }

    async fn listens(
        &self,
        caller: &Caller,
        thread: SharedThreadId,
    ) -> Result<Grant<Said>, Refusal> {
        let subject = serde_json::value::to_raw_value(&json!({ "thread": thread })).unwrap();
        let subject = RawSubject(subject.into());
        self.sanctum.gate().open::<Said>(caller, subject).await
    }
}

fn id_of(made: &Value) -> SharedThreadId {
    serde_json::from_value(made["thread"].clone()).unwrap()
}

fn left(thread: SharedThreadId, person: PersonId, open: bool) -> Value {
    json!({ "unseated": { "thread": thread, "person": person, "open": open } })
}

/// Two people of a home beside its administrator, and each as a caller.
pub(super) async fn two(home: &Home) -> [(Caller, PersonId); 2] {
    let [one, other] = [
        neighbour(&home.sanctum, 1).await,
        neighbour(&home.sanctum, 2).await,
    ];
    [(by_device(one), one), (by_device(other), other)]
}

#[tokio::test]
async fn everyone_seated_in_a_group_does_there_what_anyone_seated_does() {
    let home = home();
    let me = home.alice().await;
    let [(bob, b), (carol, c)] = two(&home).await;
    let a = person_of(&me);

    let thread = home.makes(&me, "Studio").await;
    assert_eq!(home.kept(thread).await, a_group("Studio", &[a]));
    let added = answer(home.adds(&me, thread, b).await);
    assert_eq!(
        added,
        json!({ "seated": { "thread": thread, "person": b } })
    );
    // Whoever was seated by another seats the next.
    answer(home.adds(&bob, thread, c).await);
    let all = a_group("Studio", &[a, b, c]);
    assert_eq!(home.kept(thread).await, all);
    // Someone who sits there already is seated, and nothing changes.
    answer(home.adds(&carol, thread, a).await);
    assert_eq!(home.kept(thread).await, all);

    // The title is everyone's, and how one sits there is their own.
    let args = json!({ "thread": thread, "title": "Garden", "aqua_listens": true });
    let updated = answer(home.thread(&carol, "update", raw(args)).await);
    assert_eq!(updated, json!({ "updated": { "thread": thread } }));
    let args = json!({ "thread": thread, "archived": true });
    answer(home.thread(&bob, "update", raw(args)).await);
    let mut changed = a_group("Garden", &[a, b, c]);
    for (person, listens, archived) in &mut changed.seats {
        (*listens, *archived) = (*person == c, *person == b);
    }
    assert_eq!(home.kept(thread).await, changed);
    // What is left out stays as it is.
    let nothing = json!({ "thread": thread });
    answer(home.thread(&bob, "update", raw(nothing)).await);
    let args = json!({ "thread": thread, "aqua_listens": false });
    answer(home.thread(&carol, "update", raw(args)).await);
    changed.seats.iter_mut().for_each(|seat| seat.1 = false);
    assert_eq!(home.kept(thread).await, changed);

    // Whoever made it is taken out by whoever did not, and is no audience
    // that was not one before.
    let gone = answer(home.removes(&carol, thread, a).await);
    assert_eq!(gone, left(thread, a, true));
    changed.seats.retain(|(person, ..)| *person != a);
    changed.rev += 1;
    assert_eq!(home.kept(thread).await, changed);
    // Someone with no seat has none after, and nothing changes.
    let none = answer(home.removes(&carol, thread, a).await);
    assert_eq!(none, left(thread, a, true));
    assert_eq!(home.kept(thread).await, changed);
    // Seated again, they are another audience.
    answer(home.adds(&bob, thread, a).await);
    let again = home.kept(thread).await;
    assert_eq!((again.audience_rev, again.rev), (4, 5));
}

#[tokio::test]
async fn whoever_is_not_let_in_is_seated_nowhere() {
    let home = home();
    let me = home.alice().await;
    let [(_, denied), (_, archived)] = two(&home).await;
    testing::deny(&home.sanctum, denied).await;
    testing::archive(&home.sanctum, archived).await;
    let thread = home.makes(&me, "Studio").await;
    let before = home.kept(thread).await;
    let nobody = refused_by_owner(Class::NotFound, "person_not_found");
    for person in [denied, archived, PersonId::mint(1, [9; 10])] {
        assert_eq!(why(home.adds(&me, thread, person).await), nobody);
        let args = raw(json!({ "person": person }));
        assert_eq!(why(home.thread(&me, "pair", args).await), nobody);
    }
    assert_eq!(home.kept(thread).await, before);
}

/// Every operation and stream that reaches a shared thread, asked by
/// `caller` of `thread`: each refusal whole.
async fn refusals(home: &Home, caller: &Caller, thread: SharedThreadId) -> Vec<Refusal> {
    let person = person_of(caller);
    let mut refused = Vec::new();
    for (named, args) in [
        ("add", json!({ "thread": thread, "person": person })),
        ("remove", json!({ "thread": thread, "person": person })),
        ("update", json!({ "thread": thread, "title": "Mine" })),
        ("people", json!({ "thread": thread })),
    ] {
        let answered = home.thread(caller, named, raw(args)).await;
        refused.push(answered.unwrap_err().refusal().clone());
    }
    refused.push(home.listens(caller, thread).await.map(drop).unwrap_err());
    // And in a transaction of an admitted call.
    let gate = home.sanctum.gate();
    let call = gate.admit::<Probe>(caller, raw(json!({}))).await.unwrap();
    let seat = home.sanctum.store().read(move |tx| {
        let seat = call.seat(tx, thread);
        Ok::<_, Refusal>(seat.map(drop))
    });
    refused.push(seat.await.unwrap().unwrap_err());
    refused
}

#[tokio::test]
async fn whoever_has_no_seat_is_told_what_they_are_of_a_thread_that_is_not_there() {
    let home = home();
    let administrator = home.alice().await;
    let [(bob, b), (carol, c)] = two(&home).await;
    let group = home.group(&bob, &[c]).await;
    let pair = home.pairs_up(&bob, c).await;
    let closed = home.makes(&carol, "Over").await;
    answer(home.removes(&carol, closed, c).await);
    let missing = SharedThreadId::mint(1, [9; 10]);
    let nothing = refusals(&home, &administrator, missing).await;
    let met = |why: &Refusal| (why.class, why.reason.as_str().to_owned(), why.stage);
    assert_eq!(nothing.len(), 6);
    assert!(nothing.iter().all(|why| met(why) == nowhere()));
    for thread in [group, pair, closed] {
        assert_eq!(refusals(&home, &administrator, thread).await, nothing);
    }
    // Whoever sat there before is told the same.
    answer(home.removes(&bob, group, c).await);
    assert_eq!(refusals(&home, &carol, group).await, nothing);
    assert_eq!(refusals(&home, &carol, closed).await, nothing);
    assert_eq!(home.kept(group).await.seats, seated(&[b]));
}

/// Whoever was seated by someone else finds the thread among theirs, as they
/// sit in it, and finds no other.
#[tokio::test]
async fn a_person_is_told_of_every_open_thread_they_sit_in_and_of_no_other() {
    let home = home();
    let [(bob, b), (carol, c)] = two(&home).await;
    let lists = async |caller: &Caller, after: Option<String>| {
        let args = after.map_or_else(|| json!({}), |after| json!({ "after": after }));
        let listed = answer(home.thread(caller, "list", raw(args)).await);
        let more = listed["threads"]["more"].as_bool().unwrap();
        (
            listed["threads"]["threads"].as_array().unwrap().clone(),
            more,
        )
    };
    assert_eq!(lists(&carol, None).await, (vec![], false));

    let group = home.makes(&bob, "Garden").await;
    answer(home.adds(&bob, group, c).await);
    let pair = home.pairs_up(&bob, c).await;
    home.makes(&bob, "Bob's").await;
    let closed = home.group(&bob, &[c]).await;
    sanctum::testing::closes(&home.sanctum, closed).await;
    let put_away = json!({ "thread": group, "archived": true, "aqua_listens": true });
    answer(home.thread(&carol, "update", raw(put_away)).await);
    let mut hers = [
        // Each says how many sit there and who else does, by their ids alone.
        json!({
            "thread": group, "kind": "group", "title": "Garden", "seated": 2, "others": [b],
            "archived": true, "aqua_listens": true,
        }),
        // Two people's has no title, and is known by the other one.
        json!({
            "thread": pair, "kind": "pair", "seated": 2, "others": [b],
            "archived": false, "aqua_listens": false,
        }),
    ];
    hers.sort_by_key(|it| it["thread"].as_str().unwrap().to_owned());
    assert_eq!(lists(&carol, None).await, (hers.to_vec(), false));
    // How she sits there is hers alone.
    let bobs = lists(&bob, None).await.0;
    let his = bobs.iter().find(|it| it["thread"] == json!(group)).unwrap();
    assert_eq!(his["archived"], json!(false));
    assert_eq!(bobs.len(), 3);

    answer(home.removes(&bob, group, c).await);
    let left: Vec<_> = lists(&carol, None).await.0;
    assert_eq!(left.len(), 1);
    assert_eq!(left[0]["thread"], json!(pair));

    // A page at a time, in one order, each once.
    for number in 0..101 {
        home.makes(&carol, &format!("Thread {number}")).await;
    }
    let (first, more) = lists(&carol, None).await;
    assert_eq!((first.len(), more), (100, true));
    let last = first[99]["thread"].as_str().unwrap().to_owned();
    let (second, more) = lists(&carol, Some(last)).await;
    assert_eq!((second.len(), more), (2, false));
    let every = first.iter().chain(&second);
    let every: Vec<_> = every.map(|it| it["thread"].as_str().unwrap()).collect();
    assert!(every.is_sorted_by(|one, next| one < next));
    // A place that is no thread's is a place all the same.
    assert_eq!(lists(&carol, Some("~".to_owned())).await, (vec![], false));
}

#[tokio::test]
async fn where_a_title_stands_a_pair_nobody_titled_says_what_it_is_and_never_whom_it_is_with() {
    let home = home();
    let me = home.alice().await;
    let a = person_of(&me);
    let [(_, b), _] = two(&home).await;
    let pair = home.pairs_up(&me, b).await;
    let group = home.makes(&me, "Garden").await;
    let title = async |thread: SharedThreadId| {
        let threads = home.sanctum.shared_threads();
        let read = home
            .sanctum
            .store()
            .read(move |tx| threads.title(tx, thread, a));
        read.await.unwrap()
    };
    assert_eq!(title(group).await, "Garden");
    // Neither a name nor an account of the other one stands there.
    assert_eq!(title(pair).await, "Two people");
    let args = json!({ "thread": pair, "title": "Ours" });
    answer(home.thread(&me, "update", raw(args)).await);
    assert_eq!(title(pair).await, "Ours");
}

#[tokio::test]
async fn a_thread_is_made_with_everyone_named_in_it_or_not_at_all() {
    let home = home();
    let me = home.alice().await;
    let a = person_of(&me);
    let [(bob, b), (_, c)] = two(&home).await;
    let makes = async |people: Vec<PersonId>| {
        let args = json!({ "title": "Studio", "people": people });
        home.thread(&me, "create", raw(args)).await
    };
    // Whoever makes it sits there once, though they name themselves too.
    let thread = id_of(&answer(makes(vec![b, a, c, b]).await)["created"]);
    let kept = home.kept(thread).await;
    assert_eq!(kept.seats, seated(&[a, b, c]));
    let people = raw(json!({ "thread": thread }));
    let there = answer(home.thread(&bob, "people", people).await);
    let mut all = [a, b, c];
    all.sort();
    assert_eq!(there, json!({ "people": { "people": all, "more": false } }));

    // One of them the home lets in no more, and there is no thread.
    let sits_in = async || {
        let listed = answer(home.thread(&me, "list", raw(json!({}))).await);
        listed["threads"]["threads"].as_array().unwrap().len()
    };
    let (_, denied) = (testing::deny(&home.sanctum, c).await, c);
    let nobody = refused_by_owner(Class::NotFound, "person_not_found");
    assert_eq!(why(makes(vec![b, denied]).await), nobody);
    // More than a thread seats, and there is none either.
    let two_at_most = Caps {
        seats_per_thread: Some(2),
        ..no_caps()
    };
    cap(&home.sanctum, two_at_most).await;
    let third = neighbour(&home.sanctum, 3).await;
    let full = refused_by_owner(Class::Conflict, "seats_at_cap");
    assert_eq!(why(makes(vec![b, third]).await), full);
    assert_eq!(sits_in().await, 1);
    answer(makes(vec![b]).await);
    assert_eq!(sits_in().await, 2);
}

#[tokio::test]
async fn a_row_of_the_list_counts_everyone_and_names_the_first_eight_others() {
    let home = home();
    let me = home.alice().await;
    let mut others = Vec::new();
    for number in 1..=10 {
        others.push(neighbour(&home.sanctum, number).await);
    }
    others.sort();
    let args = json!({ "title": "Everyone", "people": others });
    let thread = id_of(&answer(home.thread(&me, "create", raw(args)).await)["created"]);
    let listed = answer(home.thread(&me, "list", raw(json!({}))).await);
    let row = json!({
        "thread": thread, "kind": "group", "title": "Everyone",
        "seated": 11, "others": others[..8],
        "archived": false, "aqua_listens": false,
    });
    assert_eq!(
        listed,
        json!({ "threads": { "threads": [row], "more": false } })
    );
}

/// Every seat of a person's at once is what asking for each would answer.
#[tokio::test]
async fn a_call_has_its_persons_seat_in_every_open_thread_they_sit_in() {
    let home = home();
    let [(bob, b), (carol, c)] = two(&home).await;
    let group = home.group(&bob, &[c]).await;
    let left = home.group(&bob, &[c]).await;
    let closed = home.group(&bob, &[c]).await;
    let others = home.makes(&bob, "Bob's").await;
    let pair = home.pairs_up(&bob, c).await;
    answer(home.removes(&bob, left, c).await);
    sanctum::testing::closes(&home.sanctum, closed).await;
    let seats = async |caller: &Caller| {
        let gate = home.sanctum.gate();
        let call = gate.admit::<Probe>(caller, raw(json!({}))).await.unwrap();
        let person = person_of(caller);
        let seats = home.sanctum.store().read(move |tx| {
            let seats = call.seats(tx)?;
            for seat in &seats {
                let one = call.seat(tx, seat.thread())?;
                assert_eq!((one.person(), one.standing()), (person, seat.standing()));
            }
            Ok::<_, Refusal>(seats.iter().map(arca::SeatCheck::thread).collect())
        });
        let seats: Vec<SharedThreadId> = seats.await.unwrap();
        assert!(seats.is_sorted());
        BTreeSet::from_iter(seats)
    };
    assert_eq!(seats(&carol).await, BTreeSet::from([group, pair]));
    assert_eq!(
        seats(&bob).await,
        BTreeSet::from([group, left, others, pair])
    );
    unseated(&home.sanctum, b).await;
    assert_eq!(seats(&bob).await, BTreeSet::new());
    assert_eq!(seats(&carol).await, BTreeSet::from([group]));
}

#[tokio::test]
async fn a_call_under_its_key_is_answered_with_the_thread_it_made() {
    let home = home();
    let me = home.alice().await;
    let [(bob, b), _] = two(&home).await;
    let a_thread = || json!({ "title": "Studio" });
    let first = home.thread(&me, "create", keyed("one", a_thread())).await;
    let first = answer(first);
    let again = home.thread(&me, "create", keyed("one", a_thread())).await;
    assert_eq!(answer(again), first);
    // Another key, another person's same key and none each make another.
    let others = [
        answer(home.thread(&me, "create", keyed("two", a_thread())).await),
        answer(home.thread(&bob, "create", keyed("one", a_thread())).await),
        answer(home.thread(&me, "create", raw(a_thread())).await),
        answer(home.thread(&me, "create", raw(a_thread())).await),
    ];
    let made: BTreeSet<_> = others.iter().map(|it| id_of(&it["created"])).collect();
    let first = id_of(&first["created"]);
    assert!(made.len() == 4 && !made.contains(&first));
    // It was made, whether or not whoever asks still sits there.
    answer(home.removes(&me, first, person_of(&me)).await);
    let again = home.thread(&me, "create", keyed("one", a_thread())).await;
    assert_eq!(id_of(&answer(again)["created"]), first);

    let a_pair = || json!({ "person": b });
    let paired = home.thread(&me, "pair", keyed("three", a_pair())).await;
    let paired = answer(paired);
    unseated(&home.sanctum, b).await;
    let closed = home.kept(id_of(&paired["paired"])).await;
    // A repeat does nothing: what has closed since stays closed.
    let again = home.thread(&me, "pair", keyed("three", a_pair())).await;
    assert_eq!(answer(again), paired);
    assert_eq!(home.kept(id_of(&paired["paired"])).await, closed);
}

#[tokio::test]
async fn two_people_have_one_pair_which_stays_the_two_it_is_of() {
    let home = home();
    let me = home.alice().await;
    let a = person_of(&me);
    let [(bob, b), (carol, c)] = two(&home).await;
    let myself = home.thread(&me, "pair", raw(json!({ "person": a }))).await;
    let of_one = refused_by_owner(Class::InvalidArgument, "pair_of_one");
    assert_eq!(why(myself), of_one);

    let pair = home.pairs_up(&me, b).await;
    let of_two = KeptThread {
        pair: true,
        ..a_group("", &[a, b])
    };
    assert_eq!(home.kept(pair).await, of_two);
    // Whichever of them asks, and with others beside it.
    assert_eq!(home.pairs_up(&bob, a).await, pair);
    assert_ne!(home.pairs_up(&me, c).await, pair);
    assert_ne!(home.pairs_up(&carol, b).await, pair);
    assert_eq!(home.kept(pair).await, of_two);

    let stays = refused_by_owner(Class::Conflict, "pair_is_of_two");
    for person in [a, b, c] {
        assert_eq!(why(home.adds(&me, pair, person).await), stays);
        assert_eq!(why(home.removes(&me, pair, person).await), stays);
    }
    let call = home.sanctum.gate().admit::<Probe>(&me, raw(json!({})));
    let (call, threads) = (call.await.unwrap(), home.sanctum.shared_threads());
    let leaves = home.sanctum.store().write(Lane::Normal, move |tx| {
        let seat = call.seat(tx, pair)?;
        threads.leave(tx, seat)
    });
    assert_eq!(leaves.await.unwrap_err().reason.as_str(), "pair_is_of_two");
    assert_eq!(home.kept(pair).await, of_two);
    // It has a title as any thread does.
    let args = json!({ "thread": pair, "title": "Us" });
    answer(home.thread(&bob, "update", raw(args)).await);
    assert_eq!(home.kept(pair).await.title, "Us");
}

#[tokio::test]
async fn a_person_who_goes_closes_their_pairs_and_the_groups_nobody_is_left_in() {
    let home = home();
    let me = home.alice().await;
    let a = person_of(&me);
    let [(bob, b), (_, c)] = two(&home).await;
    let pair = home.pairs_up(&me, b).await;
    let beside = home.pairs_up(&me, c).await;
    let alone = home.makes(&bob, "Alone").await;
    let shared = home.group(&bob, &[a]).await;
    let untouched = home.kept(beside).await;
    home.clock.advance_ms(5);
    let now = Some(home.sanctum.store().now().0);
    unseated(&home.sanctum, b).await;

    let closed = KeptThread {
        pair: true,
        open: false,
        closed_at: now,
        rev: 4,
        seats: Vec::new(),
        ..a_group("", &[a, b])
    };
    assert_eq!(home.kept(pair).await, closed);
    let empty = KeptThread {
        open: false,
        closed_at: now,
        rev: 2,
        seats: Vec::new(),
        ..a_group("Alone", &[b])
    };
    assert_eq!(home.kept(alone).await, empty);
    let left = KeptThread {
        rev: 3,
        seats: seated(&[a]),
        ..a_group("Studio", &[a, b])
    };
    assert_eq!(home.kept(shared).await, left);
    assert_eq!(home.kept(beside).await, untouched);

    // The same two pair again, and it is the thread they had: to another
    // audience, with both seated as if for the first time.
    assert_eq!(home.pairs_up(&bob, a).await, pair);
    let again = KeptThread {
        pair: true,
        audience_rev: 4,
        rev: 6,
        ..a_group("", &[a, b])
    };
    assert_eq!(home.kept(pair).await, again);
    // Nothing opens a group again.
    assert_eq!(why(home.adds(&bob, alone, b).await), nowhere());
}

#[tokio::test]
async fn each_cap_holds_at_its_number_and_none_is_no_cap() {
    let home = home();
    let me = home.alice().await;
    let a = person_of(&me);
    let [(bob, b), (carol, c)] = two(&home).await;
    let d = neighbour(&home.sanctum, 3).await;
    let made = Caps {
        shared_threads_made: Some(2),
        ..no_caps()
    };
    cap(&home.sanctum, made).await;
    let first = home.makes(&me, "One").await;
    home.makes(&me, "Two").await;
    let a_third = || home.thread(&me, "create", raw(json!({ "title": "Three" })));
    let enough = refused_by_owner(Class::Conflict, "shared_threads_at_cap");
    assert_eq!(why(a_third().await), enough);
    // One that closed is still theirs until it is erased, and a pair is
    // none. Whoever else makes one is held to their own.
    answer(home.removes(&me, first, a).await);
    assert_eq!(why(a_third().await), enough);
    home.pairs_up(&me, b).await;
    home.makes(&bob, "Bob's").await;

    let seats = Caps {
        seats_per_thread: Some(3),
        ..no_caps()
    };
    cap(&home.sanctum, seats).await;
    // The cap that is left out holds nothing any more.
    let thread = home.group(&me, &[b, c]).await;
    let full = refused_by_owner(Class::Conflict, "seats_at_cap");
    let before = home.kept(thread).await;
    assert_eq!(why(home.adds(&bob, thread, d).await), full);
    // Someone who sits there already takes no more room.
    answer(home.adds(&bob, thread, c).await);
    assert_eq!(home.kept(thread).await, before);
    answer(home.removes(&bob, thread, c).await);
    answer(home.adds(&bob, thread, d).await);

    // Alice has the one with Bob. Neither of the two of a pair has more
    // than the cap, whichever of them asks.
    let pairs = Caps {
        pairs_per_person: Some(1),
        ..no_caps()
    };
    cap(&home.sanctum, pairs).await;
    let enough = refused_by_owner(Class::Conflict, "pairs_at_cap");
    let with = |person: PersonId| raw(json!({ "person": person }));
    assert_eq!(why(home.thread(&me, "pair", with(c)).await), enough);
    assert_eq!(why(home.thread(&carol, "pair", with(a)).await), enough);
    // The one they have is found all the same.
    let pair = home.pairs_up(&bob, a).await;
    home.pairs_up(&carol, d).await;
    // One that closed is no pair of theirs, until it opens again.
    unseated(&home.sanctum, d).await;
    home.pairs_up(&by_device(d), c).await;
    unseated(&home.sanctum, b).await;
    unseated(&home.sanctum, d).await;
    home.pairs_up(&me, c).await;
    assert_eq!(why(home.thread(&bob, "pair", with(a)).await), enough);
    assert!(!home.kept(pair).await.open);

    cap(&home.sanctum, no_caps()).await;
    assert_eq!(home.pairs_up(&bob, a).await, pair);
    home.makes(&me, "Three").await;
    answer(home.adds(&me, thread, c).await);
    assert_eq!(home.kept(thread).await.seats, seated(&[a, c]));
}

#[tokio::test]
async fn a_thread_that_is_being_erased_is_entered_by_nobody_and_opens_no_more() {
    let home = home();
    let me = home.alice().await;
    let [(bob, b), _] = two(&home).await;
    let missing = SharedThreadId::mint(1, [9; 10]);
    let nothing = refusals(&home, &me, missing).await;
    let thread = home.group(&me, &[b]).await;
    let pair = home.pairs_up(&me, b).await;
    for gone in [thread, pair] {
        erasing(&home.sanctum, gone).await;
        assert_eq!(refusals(&home, &me, gone).await, nothing);
    }
    // Neither of the two is given another until theirs is gone.
    let again = home.thread(&bob, "pair", raw(json!({ "person": person_of(&me) })));
    let erased = refused_by_owner(Class::Unavailable, "thread_being_erased");
    assert_eq!(why(again.await), erased);
    // It is no longer one of those its maker made.
    let one = Caps {
        shared_threads_made: Some(1),
        ..no_caps()
    };
    cap(&home.sanctum, one).await;
    home.makes(&me, "Another").await;
    let past = home.thread(&me, "create", raw(json!({ "title": "Past" })));
    let enough = refused_by_owner(Class::Conflict, "shared_threads_at_cap");
    assert_eq!(why(past.await), enough);
}

#[tokio::test]
async fn of_two_who_remove_each_other_the_second_finds_their_seat_gone() {
    let home = home();
    let me = home.alice().await;
    let a = person_of(&me);
    let [(bob, b), _] = two(&home).await;
    let thread = home.group(&me, &[b]).await;
    // Both are let through before either is done.
    let gate = home.sanctum.gate();
    let removal = |person| raw(json!({ "thread": thread, "person": person }));
    let mine = gate.admit::<SharedThreadRemove>(&me, removal(b)).await;
    let theirs = gate.admit::<SharedThreadRemove>(&bob, removal(a)).await;
    let first = SharedThreadHandlers::remove(&*home.sanctum, mine.unwrap()).await;
    assert_eq!(
        serde_json::to_value(first.unwrap()).unwrap(),
        left(thread, b, true)
    );
    let second = SharedThreadHandlers::remove(&*home.sanctum, theirs.unwrap()).await;
    let refused = second.map(drop).unwrap_err();
    assert_eq!(
        refused,
        home.listens(&bob, thread).await.map(drop).unwrap_err()
    );
    assert_eq!(
        (refused.class, refused.stage),
        (Class::NotFound, Stage::Where)
    );
    let kept = KeptThread {
        rev: 3,
        seats: seated(&[a]),
        ..a_group("Studio", &[a, b])
    };
    assert_eq!(home.kept(thread).await, kept);
}

#[tokio::test]
async fn the_last_to_leave_closes_the_thread() {
    let home = home();
    let me = home.alice().await;
    let a = person_of(&me);
    let [(bob, b), _] = two(&home).await;
    let thread = home.group(&me, &[b]).await;
    let gate = home.sanctum.gate();
    let leaving = |person| raw(json!({ "thread": thread, "person": person }));
    let mine = gate.admit::<SharedThreadRemove>(&me, leaving(a)).await;
    let theirs = gate.admit::<SharedThreadRemove>(&bob, leaving(b)).await;
    for (call, person, open) in [(mine, a, true), (theirs, b, false)] {
        let gone = SharedThreadHandlers::remove(&*home.sanctum, call.unwrap()).await;
        let gone = serde_json::to_value(gone.unwrap()).unwrap();
        assert_eq!(gone, left(thread, person, open));
    }
    let closed = KeptThread {
        open: false,
        closed_at: Some(home.sanctum.store().now().0),
        rev: 4,
        seats: Vec::new(),
        ..a_group("Studio", &[a, b])
    };
    assert_eq!(home.kept(thread).await, closed);
    assert_eq!(why(home.removes(&bob, thread, b).await), nowhere());
}

#[tokio::test]
async fn a_seat_that_was_read_is_good_until_who_sits_there_changes() {
    let home = home();
    let me = home.alice().await;
    let a = person_of(&me);
    let [(_, b), (_, c)] = two(&home).await;
    let thread = home.group(&me, &[b]).await;
    let call = home.sanctum.gate().admit::<Probe>(&me, raw(json!({})));
    let call = Arc::new(call.await.unwrap());
    let (used, threads) = (call.clone(), home.sanctum.shared_threads());
    let changed = home.sanctum.store().write(Lane::Normal, move |tx| {
        let stale = |why: Refusal| (why.class, why.reason.as_str() == "seats_changed");
        let before = used.seat(tx, thread)?;
        // A new title is no change of who sits there.
        threads.rename(tx, &before, "Garden")?;
        assert_eq!(threads.people(tx, &before)?.len(), 2);
        threads.add(tx, &before, c)?;
        for refused in [
            threads.add(tx, &before, b),
            threads.rename(tx, &before, "Late"),
            threads.remove(tx, &before, b).map(drop),
            threads.people(tx, &before).map(drop),
        ] {
            assert_eq!(refused.map_err(stale), Err((Class::Stale, true)));
        }
        let now = used.seat(tx, thread)?;
        assert_ne!(now.standing(), before.standing());
        let mut everyone = vec![a, b, c];
        everyone.sort();
        assert_eq!(threads.people(tx, &now)?, everyone);
        // One of the two leaves by a seat, and another they had is no seat.
        let beside = used.seat(tx, thread)?;
        assert_eq!(threads.leave(tx, now)?, Unseated { open: true });
        let gone = threads.rename(tx, &beside, "Late").unwrap_err();
        assert_eq!((gone.class, gone.stage), (Class::NotFound, Stage::Where));
        Ok::<_, Refusal>(())
    });
    changed.await.unwrap();
    assert_eq!(home.kept(thread).await.title, "Garden");
    let later = home.sanctum.store();
    let later = later.read(move |tx| call.seat(tx, thread).map(drop));
    assert_eq!(later.await.unwrap_err().class, Class::NotFound);
}

#[tokio::test]
async fn what_a_seat_opened_ends_with_it_and_nothing_else_does() {
    let home = home();
    let me = home.alice().await;
    let a = person_of(&me);
    let [(bob, b), _] = two(&home).await;
    let thread = home.group(&bob, &[a]).await;
    let beside = home.group(&bob, &[a]).await;
    let mine = home.listens(&me, thread).await.unwrap();
    let elsewhere = home.listens(&me, beside).await.unwrap();
    let theirs = home.listens(&bob, thread).await.unwrap();
    let work = home.sanctum.watch_execution(a, None);
    let mut heads =
        [Head::of(SEAT_CHANGED), SHARED_THREADS].map(|head| home.sanctum.store().signal(head));
    heads.iter_mut().for_each(|head| {
        head.borrow_and_update();
    });
    // Whoever waits is told nothing by a removal that did not happen.
    let refused = home.removes(&bob, SharedThreadId::mint(1, [9; 10]), a);
    assert_eq!(why(refused.await), nowhere());
    assert!(!mine.revoked().is_cancelled());
    assert!(heads.iter().all(|head| !head.has_changed().unwrap()));

    answer(home.removes(&bob, thread, a).await);
    let ended = [&mine, &elsewhere, &theirs].map(|it| it.revoked().is_cancelled());
    assert_eq!(ended, [true, false, false]);
    assert!(!work.is_cancelled());
    assert!(heads.iter().all(|head| head.has_changed().unwrap()));
    // The grant of whoever still sits there reads that thread.
    let read = home.sanctum.store();
    let read = read.read(move |tx| Ok::<_, Refusal>(theirs.read(tx)?.scope()));
    assert_eq!(read.await, Ok(ScopeId::Shared(thread)));

    // Seated again, they are ended by nothing that was before, and by their
    // own place in the home.
    answer(home.adds(&bob, thread, a).await);
    let again = home.listens(&me, thread).await.unwrap();
    assert!(!again.revoked().is_cancelled() && mine.revoked().is_cancelled());
    testing::deny(&home.sanctum, a).await;
    assert!(again.revoked().is_cancelled() && elsewhere.revoked().is_cancelled());
    assert_eq!(home.kept(thread).await.seats.len(), 2);
    unseated(&home.sanctum, a).await;
    assert_eq!(home.kept(thread).await.seats, seated(&[b]));
}

#[tokio::test]
async fn each_change_tells_whoever_watches() {
    let home = home();
    let me = home.alice().await;
    let [(_, b), _] = two(&home).await;
    let mut heads =
        [Head::of(SEAT_CHANGED), SHARED_THREADS].map(|head| home.sanctum.store().signal(head));
    let mut rose = || {
        heads.each_mut().map(|head| {
            let rose = head.has_changed().unwrap();
            head.borrow_and_update();
            rose
        })
    };
    rose();
    let thread = home.makes(&me, "Studio").await;
    assert_eq!(rose(), [true; 2]);
    answer(home.adds(&me, thread, b).await);
    assert_eq!(rose(), [true; 2]);
    answer(home.adds(&me, thread, b).await);
    assert_eq!(rose(), [false; 2]);
    for change in [json!({ "title": "Garden" }), json!({ "archived": true })] {
        let mut args = change;
        args["thread"] = json!(thread);
        answer(home.thread(&me, "update", raw(args)).await);
        assert_eq!(rose(), [false, true]);
    }
    home.pairs_up(&me, b).await;
    assert_eq!(rose(), [true; 2]);
    home.pairs_up(&me, b).await;
    assert_eq!(rose(), [false; 2]);
    unseated(&home.sanctum, b).await;
    assert_eq!(rose(), [true; 2]);
}

/// Each seat that is given or taken away is owed once to whoever reacts to
/// it, in the scope of its thread, whatever took it away. Every other change
/// owes none, and neither does a commit that fails.
#[tokio::test]
async fn each_seat_that_changes_owes_one_record() {
    let home = home_in_a_file();
    let me = home.alice().await;
    let [(bob, b), (_, c)] = two(&home).await;
    let a = person_of(&me);
    let mut earlier = 0;
    let mut owed = || {
        let owed = home.records(SEAT_CHANGED, earlier);
        earlier += owed.len();
        owed
    };
    let changed = |thread: SharedThreadId, revision: u64, person: PersonId, seated: bool| Owed {
        scope: thread.to_string(),
        source: thread.to_string(),
        revision,
        said: json!({ "thread": thread, "person": person, "seated": seated }),
    };

    let group = home.makes(&me, "Studio").await;
    assert_eq!(owed(), [changed(group, 1, a, true)]);
    answer(home.adds(&me, group, b).await);
    answer(home.adds(&me, group, b).await);
    assert_eq!(owed(), [changed(group, 2, b, true)]);
    let named = json!({ "thread": group, "title": "Garden", "archived": true });
    answer(home.thread(&me, "update", raw(named)).await);
    assert_eq!(owed(), []);
    let before = home.kept(group).await.rev;

    // It is owed by the commit that takes the seat, and by no other.
    let call = home.sanctum.gate().admit::<Probe>(&me, raw(json!({})));
    let (call, threads) = (call.await.unwrap(), home.sanctum.shared_threads());
    let undone = home.sanctum.store().write(Lane::Normal, move |tx| {
        let seat = call.seat(tx, group)?;
        threads.add(tx, &seat, c)?;
        Err::<(), _>(Refusal::new(
            Class::Conflict,
            prima::Reason::new("undone"),
            "",
        ))
    });
    assert_eq!(undone.await.unwrap_err().reason.as_str(), "undone");
    assert_eq!(owed(), []);

    // The last who leaves closes it.
    answer(home.removes(&bob, group, a).await);
    answer(home.removes(&bob, group, a).await);
    assert_eq!(owed(), [changed(group, before + 1, a, false)]);
    answer(home.removes(&bob, group, b).await);
    assert!(!home.kept(group).await.open);
    assert_eq!(owed(), [changed(group, before + 2, b, false)]);

    // Someone the home lets in no more leaves each thread, and both leave a
    // pair, all in one commit.
    let mut sits: Vec<_> = Vec::new();
    for other in [b, c] {
        sits.push(home.pairs_up(&me, other).await);
        home.pairs_up(&me, other).await;
    }
    let studio = home.group(&me, &[b, c]).await;
    let (with_b, with_c) = (sits[0], sits[1]);
    let mut seated = owed();
    let mut expected: Vec<_> = [(with_b, b), (with_c, c)]
        .into_iter()
        .flat_map(|(pair, other)| [changed(pair, 1, a, true), changed(pair, 2, other, true)])
        .collect();
    expected.extend([
        changed(studio, 1, a, true),
        changed(studio, 2, b, true),
        changed(studio, 3, c, true),
    ]);
    let by = |owed: &mut Vec<Owed>| owed.sort_by_key(|it| (it.source.clone(), it.revision));
    by(&mut seated);
    by(&mut expected);
    assert_eq!(seated, expected);

    let sanctum = home.sanctum.clone();
    let gone = home
        .sanctum
        .store()
        .write(Lane::Control, move |tx| testing::departs(&sanctum, tx, b));
    gone.await.unwrap();
    let mut left = owed();
    let mut expected = vec![
        changed(with_b, 3, b, false),
        changed(with_b, 4, a, false),
        changed(studio, 4, b, false),
    ];
    by(&mut left);
    by(&mut expected);
    assert_eq!(left, expected);
}

#[tokio::test]
async fn everyone_who_sits_there_is_named_to_whoever_sits_there_a_page_at_a_time() {
    let home = home();
    let me = home.alice().await;
    let mut everyone = vec![person_of(&me)];
    let thread = home.makes(&me, "Everyone").await;
    for number in 1..=101 {
        let person = neighbour(&home.sanctum, number).await;
        answer(home.adds(&me, thread, person).await);
        everyone.push(person);
    }
    everyone.sort();
    let page = |after: Option<PersonId>| {
        let mut args = json!({ "thread": thread });
        if let Some(after) = after {
            args["after"] = json!(after);
        }
        home.thread(&me, "people", raw(args))
    };
    // Each is told by their id, and nobody's account.
    let known: Vec<Value> = everyone.iter().map(|person| json!(person)).collect();
    let of = |people: &[Value], more: bool| json!({ "people": { "people": people, "more": more } });
    assert_eq!(answer(page(None).await), of(&known[..100], true));
    let second = answer(page(Some(everyone[99])).await);
    assert_eq!(second, of(&known[100..], false));
    assert_eq!(
        answer(page(Some(everyone[1])).await),
        of(&known[2..], false)
    );
    assert_eq!(answer(page(Some(everyone[101])).await), of(&[], false));
}

#[tokio::test]
async fn work_that_goes_on_has_its_persons_seat_for_as_long_as_they_do() {
    let home = home();
    let me = home.alice().await;
    let [(bob, b), _] = two(&home).await;
    let thread = home.group(&bob, &[person_of(&me)]).await;
    let run = RunId::mint(1, [1; 10]);
    home.open.runs.lock().unwrap().insert((run, 1));
    let claim = Execution::Run {
        run,
        attempt: Generation::FIRST,
    };
    let seat = || {
        let sanctum = home.sanctum.clone();
        let seat = home.sanctum.store().write(Lane::Normal, move |tx| {
            let seat = sanctum.seat_execution(tx, b, claim, None, thread)?;
            Ok::<_, Refusal>((seat.person(), seat.thread()))
        });
        async { seat.await.map_err(|why| why.class) }
    };
    assert_eq!(seat().await, Ok((b, thread)));
    answer(home.removes(&me, thread, b).await);
    assert_eq!(seat().await, Err(Class::NotFound));
}

#[tokio::test]
async fn a_consumer_is_given_the_seat_of_everyone_who_sits_in_the_records_thread() {
    let home = home();
    let me = home.alice().await;
    let a = person_of(&me);
    let [(_, b), _] = two(&home).await;
    let thread = home.group(&me, &[b]).await;
    let seats = || {
        let sanctum = home.sanctum.clone();
        let entered = home.sanctum.store().write(Lane::Normal, move |tx| {
            let record = OutboxRecord {
                kind: RecordKind::new("a.test.record"),
                source_id: "1".to_owned(),
                source_revision: Revision(1),
                payload: Value::Null,
            };
            let record = delivered(tx, Some(ScopeId::Shared(thread)), record);
            let Entered::Seats(seats) = sanctum.reactions().enter(tx, &record)? else {
                panic!("a shared thread is entered by its seats")
            };
            // Each is a seat as good as one its person reads by.
            let threads = sanctum.shared_threads();
            for seat in &seats {
                assert_eq!(threads.people(tx, seat)?.len(), seats.len());
                assert_eq!(tx.shared(seat).scope(), ScopeId::Shared(thread));
            }
            Ok::<_, Refusal>(seats.iter().map(|seat| seat.person()).collect::<Vec<_>>())
        });
        async { entered.await.unwrap() }
    };
    let mut both = [a, b];
    both.sort();
    assert_eq!(seats().await, both);
    answer(home.removes(&me, thread, a).await);
    assert_eq!(seats().await, [b]);
    unseated(&home.sanctum, b).await;
    assert_eq!(seats().await, []);
}

#[tokio::test]
async fn a_depleted_home_takes_a_seat_away_and_gives_none() {
    let home = home();
    let me = home.alice().await;
    let [(_, b), (_, c)] = two(&home).await;
    let thread = home.group(&me, &[b]).await;
    home.clock.leave_free(0);
    arca::testkit::look_at_disk(home.sanctum.store());
    let refused = home.adds(&me, thread, c).await;
    assert_eq!(refused.unwrap_err().class(), Class::Unavailable);
    let gone = answer(home.removes(&me, thread, b).await);
    assert_eq!(gone, left(thread, b, true));
}

/// The next of a fixed run of numbers below `below`.
fn next(state: &mut u64, below: usize) -> usize {
    *state = state
        .wrapping_mul(6_364_136_223_846_793_005)
        .wrapping_add(1_442_695_040_888_963_407);
    (*state >> 33) as usize % below
}

/// Whatever the people of a home do with their threads, in whatever order:
/// one is open for as long as somebody sits there and for no longer, a pair
/// is both of its two or neither, whoever acted sat there, and an audience
/// is another only once somebody joined it.
#[tokio::test]
async fn an_open_thread_always_has_somebody_in_it() {
    let (home, mut state) = (home(), 1);
    let mut people = vec![person_of(&home.alice().await)];
    for number in 1..=3 {
        people.push(neighbour(&home.sanctum, number).await);
    }
    let mut threads: Vec<SharedThreadId> = Vec::new();
    let mut before = kept_threads(&home.sanctum, Vec::new()).await;
    for step in 0..240 {
        let actor = people[next(&mut state, people.len())];
        let other = people[next(&mut state, people.len())];
        let caller = by_device(actor);
        let some = threads.get(next(&mut state, threads.len().max(1))).copied();
        let act = next(&mut state, 8);
        let on = format!("step {step}");
        match (act, some) {
            (0, _) | (_, None) => threads.push(home.makes(&caller, "Studio").await),
            (1, _) if actor != other => {
                let pair = home.pairs_up(&caller, other).await;
                if !threads.contains(&pair) {
                    threads.push(pair);
                }
            }
            (2, _) => unseated(&home.sanctum, actor).await,
            (_, Some(thread)) => {
                let was = &before[&thread];
                let sat = was.seats.iter().any(|(person, ..)| *person == actor);
                let done = match act {
                    3 | 4 => home.adds(&caller, thread, other).await,
                    5 | 6 => home.removes(&caller, thread, other).await,
                    _ => home.removes(&caller, thread, actor).await,
                };
                assert_eq!(done.is_ok(), sat && !was.pair, "{on}");
            }
        }
        let after = kept_threads(&home.sanctum, threads.clone()).await;
        assert_eq!(after.len(), threads.len(), "{on}");
        for (id, now) in &after {
            assert_eq!(now.open, !now.seats.is_empty(), "{on}: {now:?}");
            assert_eq!(now.closed_at.is_none(), now.open, "{on}: {now:?}");
            assert!(
                !now.pair || [0, 2].contains(&now.seats.len()),
                "{on}: {now:?}"
            );
            let Some(was) = before.get(id) else {
                continue;
            };
            let joined = now.seats.iter().any(|seat| !was.seats.contains(seat));
            assert_eq!(now.audience_rev > was.audience_rev, joined, "{on}");
            assert_eq!(now.rev > was.rev, now.seats != was.seats, "{on}");
        }
        before = after;
    }
}

/// What somebody asks in a thread, until it is over.
enum Asks {}

impl Domain for Asks {
    const PREFIX: &'static str = "asks_";
    const AFTER: &'static [&'static str] = &["sanctum_"];
    const MIGRATIONS: &'static [Migration] = &[Migration {
        name: "0001_asks",
        sql: "CREATE TABLE asks_made (shared_thread_id TEXT NOT NULL, ask TEXT NOT NULL, \
              asker TEXT NOT NULL, state TEXT NOT NULL, begun INTEGER NOT NULL, \
              due INTEGER NOT NULL, picture TEXT, holder TEXT, \
              PRIMARY KEY (shared_thread_id, ask)) STRICT",
    }];
    const TABLES: &'static [Table] = &[Table {
        name: "asks_made",
        scope: TableScope::Shared,
    }];
    const BLOBS: &'static [BlobColumn] = &[BlobColumn {
        table: "asks_made",
        digest: "picture",
        holder: "holder",
    }];
    const SEARCH: &'static [SearchIndex] = &[];
}

arca::statements! { Asks;
    ASK = insert asks_made (ask, asker, state, begun, due);
    CLOSE = end asks_made by ask of (asker) from state "open" to "over"
        since begun until due letting go of picture held by holder;
}

/// Has `person` ask `ask` in `thread`, as it was at the revision `begun`, until
/// `due`.
async fn asks(
    home: &Home,
    (thread, person): (SharedThreadId, PersonId),
    ask: &'static str,
    (begun, due): (i64, u64),
) {
    let made = home.sanctum.store().write(Lane::Normal, move |tx| {
        let rows = tx.shared(&arca::testkit::seated(tx, thread, person));
        let person = person.to_string();
        let row = [
            ("ask", arca::Value::Text(ask)),
            ("asker", arca::Value::Text(&person)),
            ("state", arca::Value::Text("open")),
            ("begun", arca::Value::Integer(begun)),
            ("due", arca::Value::Integer(due.try_into().unwrap())),
        ];
        rows.run(ASK, row).map(drop)
    });
    made.await.unwrap();
}

/// What somebody began in a thread is ended as theirs, whoever sits there by
/// then, where its own row says in that commit that it is open: once its time
/// has come, or by the record that says they left, if it was there before they
/// did. Nothing is ended as anyone else's, by another record, or in a thread
/// that is not there or is being erased.
#[tokio::test]
async fn what_somebody_began_is_ended_as_theirs_where_its_own_row_says_so() {
    let home = home_of_parts(None, Directory::holding(&[&alice()]), |parts| {
        parts.with_domains(&[DomainSpec::of::<Asks>()])
    });
    let me = home.alice().await;
    let a = person_of(&me);
    let [(_, b), _] = two(&home).await;
    let thread = home.group(&me, &[b]).await;
    let other = home.group(&me, &[]).await;
    let nowhere = SharedThreadId::mint(1, [9; 10]);
    let stranger = PersonId::mint(1, [9; 10]);
    let now = home.sanctum.store().now().0;
    asks(&home, (thread, b), "late", (1, now)).await;
    asks(&home, (thread, b), "early", (2, now + 1)).await;
    asks(&home, (thread, stranger), "strange", (1, now)).await;
    asks(&home, (nowhere, b), "lost", (1, now)).await;

    // Whether the record says that somebody left, and that this ends by it.
    let left_by = |kind: RecordKind, scope: SharedThreadId, (person, seated), ask| {
        let sanctum = home.sanctum.clone();
        let left = home.sanctum.store().write(Lane::Normal, move |tx| {
            let said = SeatChanged {
                thread,
                person,
                seated,
            };
            let record = OutboxRecord {
                kind,
                source_id: thread.to_string(),
                source_revision: Revision(2),
                payload: serde_json::to_value(said).unwrap(),
            };
            let record = delivered(tx, Some(ScopeId::Shared(scope)), record);
            let Some(left) = sanctum.reactions().left(tx, &record)? else {
                return Ok(None);
            };
            assert_eq!(left.person(), person);
            Ok::<_, Refusal>(Some(left.ending(tx, CLOSE, ask)?.is_some()))
        });
        async { left.await.unwrap() }
    };
    let left = |person, ask| left_by(SEAT_CHANGED, thread, (person, false), ask);
    // Whether it is over by its time, and ends by that where `ends`.
    let in_time = |whose, ask, ends: bool| {
        let sanctum = home.sanctum.clone();
        let due = home.sanctum.store().write(Lane::Normal, move |tx| {
            let due = sanctum.shared_threads().due(tx, CLOSE, whose, ask)?;
            let is_due = due.is_some();
            if let Some(due) = due.filter(|_| ends) {
                tx.end(due)?;
            }
            Ok::<_, Refusal>(is_due)
        });
        async { due.await.unwrap() }
    };
    for is_empty in [false, true] {
        if is_empty {
            unseated(&home.sanctum, a).await;
        }
        for (person, ask, ends) in [
            (b, "late", true),
            // It was not there yet as they left.
            (b, "early", false),
            (b, "none", false),
            (a, "late", false),
        ] {
            assert_eq!(left(person, ask).await, Some(ends), "{ask} {is_empty}");
        }
        for (whose, ask, is_due) in [
            ((thread, b), "late", true),
            ((thread, b), "early", false),
            // Somebody the home knows, who began nothing there.
            ((thread, a), "late", false),
            ((other, b), "late", false),
            ((thread, stranger), "strange", false),
            ((nowhere, b), "lost", false),
        ] {
            assert_eq!(in_time(whose, ask, false).await, is_due, "{ask}");
        }
    }
    let another = RecordKind::new("a.test.record");
    for (kind, scope, seated) in [
        (another, thread, false),
        (SEAT_CHANGED, thread, true),
        (SEAT_CHANGED, other, false),
    ] {
        assert_eq!(left_by(kind, scope, (b, seated), "late").await, None);
    }

    // It is ended once.
    assert!(in_time((thread, b), "late", true).await);
    assert!(!in_time((thread, b), "late", true).await);
    assert_eq!(left(b, "late").await, Some(false));
    home.clock.advance_ms(1);
    assert!(in_time((thread, b), "early", false).await);
    erasing(&home.sanctum, thread).await;
    assert_eq!(left(b, "early").await, None);
    assert!(!in_time((thread, b), "early", false).await);
}

/// A seat is held since the revision of the thread that gave it: whoever left
/// and is back sits there anew, in the very instant they left, and nobody
/// else's seat is another by it.
#[tokio::test]
async fn whoever_is_back_in_a_thread_sits_there_anew() {
    let home = home();
    let me = home.alice().await;
    let a = person_of(&me);
    let [(_, b), (_, c)] = two(&home).await;
    let thread = home.group(&me, &[b, c]).await;
    let call = home.sanctum.gate().admit::<Probe>(&me, raw(json!({})));
    let call = call.await.unwrap();
    let threads = home.sanctum.shared_threads();
    let changed = home.sanctum.store().write(Lane::Normal, move |tx| {
        let seats = || {
            let seat = call.seat(tx, thread)?;
            let seats = threads.seats(tx, &seat)?.into_iter();
            let seats = seats.map(|it| (it.person, it.since));
            Ok::<_, Refusal>((seat.standing().0, seats.collect::<BTreeMap<_, _>>()))
        };
        let (_, before) = seats()?;
        threads.remove(tx, &call.seat(tx, thread)?, b)?;
        let (left, between) = seats()?;
        threads.add(tx, &call.seat(tx, thread)?, b)?;
        let (back, after) = seats()?;
        assert_eq!(
            between.keys().copied().collect::<BTreeSet<_>>(),
            [a, c].into()
        );
        assert!(before[&b] < left && left < after[&b] && after[&b] == back);
        for person in [a, c] {
            assert_eq!([before[&person], between[&person]], [after[&person]; 2]);
        }
        Ok::<_, Refusal>(())
    });
    changed.await.unwrap();
}
