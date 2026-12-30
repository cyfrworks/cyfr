// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person hears of their threads and those they share: that one of the
//! lists is another, and nothing of what; and what of them they have not seen.

use aqua::ops::thread::Lists;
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
    SharedThreadAdd, SharedThreadCreate, SharedThreadCreateAnswer, SharedThreadHandlers,
    SharedThreadRemove, SharedThreadUpdate,
};
use sanctum::testing::{alice, bob, let_in, numbered, person, sits};
use sanctum::{Caller, Event, RawSubject, Source};
use serde_json::json;
use serde_json::value::to_raw_value;

use super::live::{live, say, signs_in};
use super::turns::{Home, calls, ended, home, me, raw, says, until_it_waits, waiting};

type Changes = Source<Event<Projected<Lists>>>;

async fn listens(home: &Home, who: &Caller) -> Changes {
    let subject = RawSubject(to_raw_value(&json!({})).unwrap().into());
    let grant = home.sanctum.gate().open::<ThreadChanges>(who, subject);
    let changes = ThreadHandlers::changes(&*home.aqua, grant.await.unwrap(), None);
    changes.await.unwrap()
}

/// The marks `changes` has to say by now, each with whether it is of the
/// picture it began with. None once it ended.
async fn heard(changes: &mut Changes) -> Option<Vec<(bool, String)>> {
    let mut heard = Vec::new();
    loop {
        let mut next: BoxFuture<'_, _> = Box::pin(changes.next());
        let Some(event) = until_it_waits(&mut next).await else {
            return Some(heard);
        };
        match event?.data {
            Projected::Item { refresh, data } => heard.push((refresh, data.mark)),
            Projected::Snapshot { .. } => assert!(matches!(heard[..], [(true, _)])),
            Projected::Resync {} => panic!("it was never read before"),
        }
    }
}

/// Whether `changes` said, once, that the lists are others than at `mark`.
async fn rose(changes: &mut Changes, mark: &mut String) -> bool {
    let mut heard = heard(changes).await.unwrap();
    let Some((refresh, now)) = heard.pop() else {
        return false;
    };
    assert!(heard.is_empty() && !refresh && now != *mark);
    *mark = now;
    true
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
    let mut marks = [const { String::new() }; 2];
    for (changes, mark) in heard_by.iter_mut().zip(&mut marks) {
        let [(true, first)] = &heard(changes).await.unwrap()[..] else {
            panic!("one mark")
        };
        first.clone_into(mark);
    }
    // Whether Alice heard of it, and whether Bob did.
    let mut told = async || {
        let [hers, his] = &mut heard_by;
        [
            rose(hers, &mut marks[0]).await,
            rose(his, &mut marks[1]).await,
        ]
    };
    assert_eq!(told().await, [false, false]);

    // What is somebody's own is told to them alone.
    let ada = json!({ "name": "ada", "seen": 0, "text": "You count." });
    done!(home.aqua, &bob, CrewHandlers::set, CrewSet, ada);
    let _ = told().await;
    let with = json!({ "title": "Sums", "member": "ada" });
    let ThreadCreateAnswer::Created { thread } =
        done!(home.aqua, &bob, ThreadHandlers::create, ThreadCreate, with);
    assert_eq!(told().await, [false, true]);
    for change in [json!({ "title": "Numbers" }), json!({ "archived": true })] {
        let mut args = change;
        args["thread"] = json!(thread);
        for is_other in [true, false] {
            let args = args.clone();
            done!(home.aqua, &bob, ThreadHandlers::update, ThreadUpdate, args);
            // The same again changes nothing.
            assert_eq!(told().await, [false, is_other]);
        }
    }
    let retired = json!({ "name": "ada", "seen": 1, "text": "You count.", "retired": true });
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

    // Whoever comes back knows by the mark whether they missed anything.
    let mut again = listens(&home, &alice).await;
    assert_eq!(heard(&mut again).await.unwrap(), [(true, marks[0].clone())]);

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
    let at = |thread: &ThreadRef| of.iter().position(|it| it == thread).unwrap();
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

    // What one says is news to the others, and none to themselves. The next
    // that is said changes nothing: it is unread already.
    let first = says(&bob, "One").await;
    assert_eq!(both().await, [vec![0], NONE]);
    assert_eq!(told(&mut hers, &mut his).await, [1, 0]);
    let second = says(&bob, "Two").await;
    assert_eq!(told(&mut hers, &mut his).await, [0, 0]);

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

/// A card that a turn puts down is no news before that turn is done.
#[tokio::test]
async fn what_a_turn_puts_down_is_unread_once_the_turn_ended() {
    let script = Scripted::default().then(ended(&calls(
        "put_cards",
        r#"{"cards":[{"card_kind":"task","title":"Water them"}]}"#,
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
        so_far.iter().any(|(_, said)| said.starts_with("card")),
        "{so_far:?}"
    );
    assert_eq!(unread(&home, &me, &[thread]).await, NONE);
    home.answers(1, &says("Done.")).await;
    carried.await;
    assert_eq!(unread(&home, &me, &[thread]).await, [0]);
}
