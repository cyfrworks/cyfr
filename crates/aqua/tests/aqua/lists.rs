// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person hears of their threads and those they share: that one of the
//! lists may be another, and nothing of what; and what of them they have not
//! seen.

use std::collections::BTreeSet;
use std::sync::Arc;

use aqua::ops::thread::{Lists, Unread};
use aqua::ops::{
    CrewHandlers, CrewSet, MessageSendAnswer, ThreadChanges, ThreadCreate, ThreadCreateAnswer,
    ThreadHandlers, ThreadSeen, ThreadUnread, ThreadUnreadAnswer, ThreadUpdate,
};
use opus::RunState;
use opus::testkit::Scripted;
use prima::op::Projected;
use prima::task::BoxFuture;
use prima::{Class, SharedThreadId, ThreadRef};
use sanctum::ops::{
    DecisionHandlers, DecisionList, DecisionListAnswer, SharedThreadAdd, SharedThreadCreate,
    SharedThreadCreateAnswer, SharedThreadHandlers, SharedThreadRemove, SharedThreadUpdate,
};
use sanctum::testing::{
    Directory, LiveGate, Parts, alice, bob, let_in, neighbour, numbered, person, sits,
};
use sanctum::{Caller, Event, RawSubject, Source};
use serde_json::json;
use serde_json::value::to_raw_value;

use super::live::{live, say, signs_in};
use super::turns::{Home, calls, ended, home, home_of, me, raw, says, until_it_waits, waiting};

type Changes = Source<Event<Projected<Lists>>>;

async fn listens(home: &Home, who: &Caller) -> Changes {
    let subject = RawSubject(to_raw_value(&json!({})).unwrap().into());
    let grant = home.sanctum.gate().open::<ThreadChanges>(who, subject);
    let changes = ThreadHandlers::changes(&*home.aqua, grant.await.unwrap(), None);
    changes.await.unwrap()
}

/// The numbers `changes` has to say by now, each with whether it is the one it
/// began with. None once it ended.
async fn heard(changes: &mut Changes) -> Option<Vec<(bool, u64)>> {
    let mut heard = Vec::new();
    loop {
        let mut next: BoxFuture<'_, _> = Box::pin(changes.next());
        let Some(event) = until_it_waits(&mut next).await else {
            return Some(heard);
        };
        match event?.data {
            Projected::Item { refresh, data } => heard.push((refresh, data.change)),
            Projected::Snapshot { .. } => assert_eq!(heard, [(true, 1)]),
            Projected::Resync {} => panic!("it was never read before"),
        }
    }
}

/// Whether `changes` said, once and by the next number after `last`, that the
/// lists may be others.
async fn rose(changes: &mut Changes, last: &mut u64) -> bool {
    match heard(changes).await.unwrap()[..] {
        [] => false,
        [(false, now)] => {
            *last += 1;
            assert_eq!(now, *last);
            true
        }
        ref more => panic!("{more:?}"),
    }
}

/// What `$who` is answered as they call `$op`.
macro_rules! done {
    ($home:ident.$owner:ident, $who:expr, $handlers:ident :: $method:ident, $op:ty, $args:expr) => {{
        let call = $home
            .sanctum
            .gate()
            .admit::<$op>($who, raw(&$args, stringify!($op)));
        let call = call.await.unwrap();
        $handlers::$method(&*$home.$owner, call).await.unwrap()
    }};
}

#[tokio::test]
async fn each_hears_of_a_change_in_their_own_lists_and_of_no_other() {
    let (home, _) = live(Scripted::default());
    let (alice, _) = signs_in(&home, &alice()).await;
    let_in(&home.sanctum, &bob()).await;
    let (bob, bobs) = signs_in(&home, &bob()).await;
    let a = alice.person().unwrap();
    let mut heard_by = [listens(&home, &alice).await, listens(&home, &bob).await];
    let mut counts = [1; 2];
    for changes in &mut heard_by {
        assert_eq!(heard(changes).await.unwrap(), [(true, 1)]);
    }
    // Whether Alice heard of it, and whether Bob did.
    let mut told = async || {
        let [hers, his] = &mut heard_by;
        [
            rose(hers, &mut counts[0]).await,
            rose(his, &mut counts[1]).await,
        ]
    };
    assert_eq!(told().await, [false, false]);

    // What is somebody's own is told to them alone.
    let ada = json!({ "name": "ada", "title": "Ada", "seen": 0, "text": "You count.", "brain": { "model": { "reagent": "r:local.openrouter", "model": "m-1" } } });
    done!(home.aqua, &bob, CrewHandlers::set, CrewSet, ada);
    let _ = told().await;
    let with = json!({ "title": "Sums", "member": "ada" });
    let ThreadCreateAnswer::Created { thread } =
        done!(home.aqua, &bob, ThreadHandlers::create, ThreadCreate, with);
    assert_eq!(told().await, [false, true]);
    for change in [json!({ "title": "Numbers" }), json!({ "archived": true })] {
        let mut args = change;
        args["thread"] = json!(thread);
        done!(home.aqua, &bob, ThreadHandlers::update, ThreadUpdate, args);
        assert_eq!(told().await, [false, true]);
    }
    let retired = json!({ "name": "ada", "title": "Ada", "seen": 1, "retired": true, "brain": { "model": { "reagent": "r:local.openrouter", "model": "m-1" } } });
    done!(home.aqua, &bob, CrewHandlers::set, CrewSet, retired);
    assert_eq!(told().await, [false, true]);
    // The first words of a day make its thread, and the next ones none.
    say(&home, &alice, "Hi").await;
    assert_eq!(told().await, [true, false]);
    say(&home, &alice, "Ho").await;
    assert_eq!(told().await, [false, false]);

    // Of one that they share each hears by themselves.
    let garden = json!({ "title": "Garden" });
    let SharedThreadCreateAnswer::Created { thread } = done!(
        home.sanctum,
        &bob,
        SharedThreadHandlers::create,
        SharedThreadCreate,
        garden
    );
    assert_eq!(told().await, [false, true]);
    let seat = json!({ "thread": thread, "person": a });
    done!(
        home.sanctum,
        &bob,
        SharedThreadHandlers::add,
        SharedThreadAdd,
        seat
    );
    assert_eq!(told().await, [true, true]);
    renames(&home, &bob, thread, "Orchard").await;
    assert_eq!(told().await, [true, true]);
    let away = json!({ "thread": thread, "archived": true });
    done!(
        home.sanctum,
        &alice,
        SharedThreadHandlers::update,
        SharedThreadUpdate,
        away
    );
    assert_eq!(told().await, [true, false]);
    done!(
        home.sanctum,
        &bob,
        SharedThreadHandlers::remove,
        SharedThreadRemove,
        seat
    );
    assert_eq!(told().await, [true, true]);
    // Whoever sits there no more hears nothing of it.
    renames(&home, &bob, thread, "Meadow").await;
    assert_eq!(told().await, [false, true]);

    // Given a seat again, she hears of it from then on, on what she had open.
    done!(
        home.sanctum,
        &bob,
        SharedThreadHandlers::add,
        SharedThreadAdd,
        seat
    );
    assert_eq!(told().await, [true, true]);
    renames(&home, &bob, thread, "Hedge").await;
    assert_eq!(told().await, [true, true]);
    // What comes before anyone looks is one change.
    for title in ["Farm", "Hedge", "Farm"] {
        renames(&home, &bob, thread, title).await;
    }
    assert_eq!(told().await, [true, true]);

    // It ends with the session it was opened in.
    let [mut hers, mut his] = heard_by;
    let people = home.sanctum.people();
    people
        .sign_out(&bobs, "https://home.example")
        .await
        .unwrap();
    assert_eq!(heard(&mut his).await, None);
    assert_eq!(heard(&mut hers).await, Some(Vec::new()));
    let subject = RawSubject(to_raw_value(&json!({})).unwrap().into());
    let refused = home.sanctum.gate().open::<ThreadChanges>(&bob, subject);
    let refused = refused.await.map(drop).unwrap_err();
    assert_eq!(refused.class, Class::Unauthenticated);
}

async fn renames(home: &Home, who: &Caller, thread: SharedThreadId, title: &str) {
    let args = json!({ "thread": thread, "title": title });
    done!(
        home.sanctum,
        who,
        SharedThreadHandlers::update,
        SharedThreadUpdate,
        args
    );
}

const NONE: Vec<usize> = Vec::new();

/// What `who` has not seen, by the threads' places among `of`.
async fn unread(home: &Home, who: &Caller, of: &[ThreadRef]) -> Vec<usize> {
    let ThreadUnreadAnswer::Unread { threads, more } = done!(
        home.aqua,
        who,
        ThreadHandlers::unread,
        ThreadUnread,
        json!({})
    );
    assert!(!more);
    let at = |news: &Unread| of.iter().position(|it| *it == news.thread).unwrap();
    let mut places: Vec<_> = threads.iter().map(at).collect();
    places.sort_unstable();
    places
}

async fn sees(home: &Home, who: &Caller, thread: ThreadRef, seq: u64) {
    let args = json!({ "thread": thread, "seq": seq });
    done!(home.aqua, who, ThreadHandlers::seen, ThreadSeen, args);
}

#[tokio::test]
async fn what_others_said_is_unread_until_its_person_has_seen_it_and_nobody_else_is_told() {
    let (home, _) = live(Scripted::default());
    let (alice, _) = signs_in(&home, &alice()).await;
    let_in(&home.sanctum, &bob()).await;
    let (bob, _) = signs_in(&home, &bob()).await;
    let people = [alice.person().unwrap(), bob.person().unwrap()];
    let shared = SharedThreadId::mint(1, numbered(7));
    sits(&home.sanctum, shared, &people).await;
    let of = [ThreadRef::Shared(shared)];
    let says = async |who: &Caller, key: &str| {
        let said = home.send(who, key, json!({ "body": key, "thread": shared }));
        let MessageSendAnswer::Sent { seq, .. } = said.await.unwrap();
        seq
    };
    let both = async || {
        [
            unread(&home, &alice, &of).await,
            unread(&home, &bob, &of).await,
        ]
    };
    let mut hers = listens(&home, &alice).await;
    let mut his = listens(&home, &bob).await;
    let told = async |hers: &mut Changes, his: &mut Changes| {
        let mut count = [0; 2];
        for (nth, changes) in [hers, his].into_iter().enumerate() {
            count[nth] = heard(changes).await.unwrap().len();
        }
        count
    };
    assert_eq!(told(&mut hers, &mut his).await, [1, 1]);
    assert_eq!(both().await, [NONE, NONE]);

    // What one says is news to the others, and none to themselves. That
    // something was said is heard by whoever sits there.
    let first = says(&bob, "One").await;
    assert_eq!(both().await, [vec![0], NONE]);
    assert_eq!(told(&mut hers, &mut his).await, [1, 1]);
    let second = says(&bob, "Two").await;
    assert_eq!(told(&mut hers, &mut his).await, [1, 1]);

    // Seen as far as the first, there is the second still. That she saw it is
    // heard on her own pages alone.
    sees(&home, &alice, of[0], first).await;
    assert_eq!(both().await, [vec![0], NONE]);
    sees(&home, &alice, of[0], second).await;
    assert_eq!(both().await, [NONE, NONE]);
    assert_eq!(told(&mut hers, &mut his).await, [1, 0]);
    // It never goes back, and nobody sees what is not there yet.
    sees(&home, &alice, of[0], first).await;
    assert_eq!(both().await, [NONE, NONE]);
    sees(&home, &bob, of[0], 1_000_000).await;
    says(&alice, "Three").await;
    assert_eq!(both().await, [NONE, vec![0]]);

    // Whoever sits there no more has nothing there to see.
    sits(&home.sanctum, shared, &people[..1]).await;
    assert_eq!(unread(&home, &bob, &of).await, NONE);
    let args = json!({ "thread": shared, "seq": 1 });
    let refused = home
        .sanctum
        .gate()
        .admit::<ThreadSeen>(&bob, raw(&args, "k"));
    assert_eq!(
        refused.await.map(drop).unwrap_err().class(),
        Class::NotFound
    );
}

#[tokio::test]
async fn what_ones_aqua_answers_is_unread_once_it_stands_and_an_answer_that_failed_is_too() {
    let script = Scripted::default()
        .then(Ok(RunState::Running))
        .then(ended(&json!({ "nothing": "that reads" })));
    let (home, _) = live(script);
    let (me, _) = signs_in(&home, &alice()).await;
    let mut changes = listens(&home, &me).await;
    let thread = say(&home, &me, "Hi").await;
    let of = [ThreadRef::Own(thread)];
    // Their own words are no news, nor is it that it is being answered.
    let mut carried = home.carried().unwrap();
    assert_eq!(until_it_waits(&mut carried).await, None);
    assert_eq!(unread(&home, &me, &of).await, NONE);
    heard(&mut changes).await;

    home.answers(0, &says("Hello.")).await;
    carried.await;
    assert_eq!(unread(&home, &me, &of).await, [0]);
    assert_eq!(heard(&mut changes).await.unwrap().len(), 1);
    let read = async || waiting(&mut home.events(&me, thread, None).await.unwrap()).await;
    let last = read().await.last().unwrap().0;
    sees(&home, &me, of[0], last).await;
    assert_eq!(unread(&home, &me, &of).await, NONE);

    say(&home, &me, "Ho").await;
    home.carry().await;
    let read = read().await;
    assert!(read.last().unwrap().1.starts_with("Failed"), "{read:?}");
    assert_eq!(unread(&home, &me, &of).await, [0]);
}

/// A tile that a turn puts down is no news before that turn is done.
#[tokio::test]
async fn what_a_turn_puts_down_is_unread_once_the_turn_ended() {
    let script = Scripted::default().then(ended(&calls(
        "put_tiles",
        r#"{"tiles":[{"tile_kind":"task","title":"Water them"}]}"#,
    )));
    let home = home(script.then(Ok(RunState::Running)));
    let me = person(me());
    let sent = home.send(&me, "k1", json!({ "body": "Remind me" })).await;
    let MessageSendAnswer::Sent { thread, .. } = sent.unwrap();
    let mut carried = home.carried().unwrap();
    assert_eq!(until_it_waits(&mut carried).await, None);
    let ThreadRef::Own(own) = thread else {
        panic!("their own")
    };
    let so_far = home.read(me.person().unwrap(), own).await;
    assert!(
        so_far.iter().any(|(_, said)| said.starts_with("tile")),
        "{so_far:?}"
    );
    assert_eq!(unread(&home, &me, &[thread]).await, NONE);
    home.answers(1, &says("Done.")).await;
    carried.await;
    assert_eq!(unread(&home, &me, &[thread]).await, [0]);
}

/// Each is told with the place of the last of what is unread there, and with
/// whether its person has put it away; and none is left out, however many
/// there are.
#[tokio::test]
async fn every_thread_with_something_unread_is_named_in_pages_and_where_it_stands() {
    let (home, _) = live(Scripted::default());
    let (alice, _) = signs_in(&home, &alice()).await;
    let_in(&home.sanctum, &bob()).await;
    let (bob, _) = signs_in(&home, &bob()).await;
    let people = [alice.person().unwrap(), bob.person().unwrap()];
    let shared = |nth| SharedThreadId::mint(1, numbered(nth));
    let says = async |key: String, thread: SharedThreadId| {
        let said = home.send(&bob, &key, json!({ "body": "Hello", "thread": thread }));
        let MessageSendAnswer::Sent { seq, .. } = said.await.unwrap();
        seq
    };
    for nth in 0..3 {
        sits(&home.sanctum, shared(nth), &people).await;
        says(format!("a{nth}"), shared(nth)).await;
    }
    let last = says("b".to_owned(), shared(1)).await;
    let away = json!({ "thread": shared(1), "archived": true });
    done!(
        home.sanctum,
        &alice,
        SharedThreadHandlers::update,
        SharedThreadUpdate,
        away
    );
    let page = async |args| {
        let ThreadUnreadAnswer::Unread { threads, more } = done!(
            home.aqua,
            &alice,
            ThreadHandlers::unread,
            ThreadUnread,
            args
        );
        assert!(!more);
        let threads = threads.into_iter();
        let said = threads.map(|it| (it.thread, it.seq, it.archived));
        said.collect::<Vec<_>>()
    };
    let all = [
        (ThreadRef::Shared(shared(0)), 1, false),
        (ThreadRef::Shared(shared(1)), last, true),
        (ThreadRef::Shared(shared(2)), 1, false),
    ];
    assert_eq!(page(json!({})).await, all);
    assert_eq!(page(json!({ "after": shared(0) })).await, all[1..]);
    // Whoever has seen as far as it says has nothing unread there.
    sees(&home, &alice, ThreadRef::Shared(shared(1)), last).await;
    assert_eq!(page(json!({})).await, [all[0], all[2]]);
}

/// The next of numbers that look drawn, and are the same each time.
fn rolls(last: &mut u64, sides: u64) -> u64 {
    *last ^= *last << 13;
    *last ^= *last >> 7;
    *last ^= *last << 17;
    *last % sides
}

/// Whatever others do and in whatever order, she hears of all that is of her
/// lists, once, and of nothing that happens where she does not sit or that is
/// another's alone.
#[tokio::test]
async fn in_any_order_each_change_of_her_lists_is_told_and_nothing_else() {
    let clock = arca::testkit::clock();
    let parts = Parts {
        directory: Arc::new(Directory::holding(&[&alice(), &bob()])),
        clock: clock.clone(),
        ..Parts::default()
    };
    let home = home_of(Scripted::default(), parts, |parts| LiveGate.sanctum(parts));
    let (alice, _) = signs_in(&home, &alice()).await;
    let_in(&home.sanctum, &bob()).await;
    let (bob, _) = signs_in(&home, &bob()).await;
    let (hers, third) = (alice.person().unwrap(), neighbour(&home.sanctum, 77).await);
    let mut threads = Vec::new();
    for nth in 0..3 {
        let title = json!({ "title": "Garden" });
        let call = home
            .sanctum
            .gate()
            .admit::<SharedThreadCreate>(&bob, raw(&title, &format!("t{nth}")));
        let made = SharedThreadHandlers::create(&*home.sanctum, call.await.unwrap());
        let SharedThreadCreateAnswer::Created { thread } = made.await.unwrap();
        threads.push(thread);
    }
    let (mut sits, mut third_sits) = ([false; 3], [false; 3]);
    let mut changes = listens(&home, &alice).await;
    let mut count = 1;
    assert_eq!(heard(&mut changes).await.unwrap(), [(true, 1)]);
    let mut dice = 0x9e37_79b9_7f4a_7c15;
    for _ in 0..400 {
        let (mut is_hers, mut what) = (false, Vec::new());
        for _ in 0..=rolls(&mut dice, 3) {
            // A person may do so much in a minute.
            clock.advance_ms(2_000);
            let at = rolls(&mut dice, 3) as usize;
            let (thread, does) = (threads[at], rolls(&mut dice, 6));
            let seat = |person| json!({ "thread": thread, "person": person });
            let sat = sits[at];
            let concerns = match does {
                0 | 1 if sat => {
                    let who = if does == 0 { &alice } else { &bob };
                    done!(
                        home.sanctum,
                        who,
                        SharedThreadHandlers::remove,
                        SharedThreadRemove,
                        seat(hers)
                    );
                    sits[at] = false;
                    true
                }
                0 | 1 => {
                    done!(
                        home.sanctum,
                        &bob,
                        SharedThreadHandlers::add,
                        SharedThreadAdd,
                        seat(hers)
                    );
                    sits[at] = true;
                    true
                }
                2 => {
                    if third_sits[at] {
                        done!(
                            home.sanctum,
                            &bob,
                            SharedThreadHandlers::remove,
                            SharedThreadRemove,
                            seat(third)
                        );
                    } else {
                        done!(
                            home.sanctum,
                            &bob,
                            SharedThreadHandlers::add,
                            SharedThreadAdd,
                            seat(third)
                        );
                    }
                    third_sits[at] = !third_sits[at];
                    sat
                }
                3 => {
                    renames(&home, &bob, thread, "Orchard").await;
                    sat
                }
                4 if sat => {
                    let away = json!({ "thread": thread, "archived": true });
                    done!(
                        home.sanctum,
                        &alice,
                        SharedThreadHandlers::update,
                        SharedThreadUpdate,
                        away
                    );
                    true
                }
                // How he sits there is his alone.
                _ => {
                    let away = json!({ "thread": thread, "archived": true });
                    done!(
                        home.sanctum,
                        &bob,
                        SharedThreadHandlers::update,
                        SharedThreadUpdate,
                        away
                    );
                    false
                }
            };
            is_hers |= concerns;
            what.push((does, at, concerns));
        }
        assert_eq!(rose(&mut changes, &mut count).await, is_hers, "{what:?}");
    }
}

/// Whoever wrote something learns by nothing of their own whether the other
/// has read it: their decisions are numbered for them alone.
#[tokio::test]
async fn ones_own_decisions_say_nothing_of_whether_another_has_read_what_one_wrote() {
    let (home, _) = live(Scripted::default());
    let (reader, _) = signs_in(&home, &alice()).await;
    let_in(&home.sanctum, &bob()).await;
    let (writer, _) = signs_in(&home, &bob()).await;
    let shared = SharedThreadId::mint(1, numbered(7));
    let people = [reader.person().unwrap(), writer.person().unwrap()];
    sits(&home.sanctum, shared, &people).await;
    let newest = async || {
        let DecisionListAnswer::Decisions { decisions } = done!(
            home.sanctum,
            &writer,
            DecisionHandlers::list,
            DecisionList,
            json!({ "limit": 1 })
        );
        decisions[0].decision
    };
    let mut further = BTreeSet::new();
    for (nth, reads) in (1..).zip([false, true, true, false, true]) {
        let asks = json!({ "body": "Did you see this?", "thread": shared });
        home.send(&writer, &format!("k{nth}"), asks).await.unwrap();
        let wrote = newest().await;
        if reads {
            sees(&home, &reader, ThreadRef::Shared(shared), nth).await;
        }
        // A call of their own that does nothing, and is recorded.
        sees(&home, &writer, ThreadRef::Shared(shared), 1).await;
        further.insert(newest().await - wrote);
        assert_eq!(further.len(), 1, "read: {reads}, {further:?}");
    }
}
