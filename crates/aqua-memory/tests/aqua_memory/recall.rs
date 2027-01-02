// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What is found, listed and forgotten, and by whom: whoever loses a seat
//! finds nothing that was learned there, and nothing of their own that was
//! written from it.

use std::collections::BTreeSet;
use std::sync::Arc;

use aqua_memory::testkit::{FakeCaptureSource, drawn_from, message_of, remembers};
use aqua_memory::{AquaMemory, MAX_HITS, Meaning, Memory, RecallQuery};
use prima::{Class, PersonId, Refusal, ScopeId, ScopeSet, SharedThreadId, TurnId};
use proptest::prelude::*;
use proptest::sample::subsequence;
use proptest::test_runner::{Config, TestRunner};
use sanctum::Caller;
use sanctum::testing::{athanor_of, people, person};
use serde_json::json;

use crate::support::*;

/// Four things about milk: one said in the studio, and three of one's own,
/// of which two were written from a thread.
async fn remembering(home: &Home) -> Arc<AquaMemory> {
    let source = FakeCaptureSource::default()
        .message(own(), message_of(1, "own milk", ScopeSet::new()))
        .message(
            own(),
            message_of(2, "studio's milk, noted", drawn_from([studio()])),
        )
        .message(
            own(),
            message_of(3, "both threads' milk", drawn_from([studio(), pair()])),
        )
        .message(
            ScopeId::Shared(studio()),
            message_of(4, "milk said in the studio", ScopeSet::from_iter([own()])),
        );
    let memory = home.memory(source);
    home.says(own(), (1..=3).map(message_id)).await;
    home.says(ScopeId::Shared(studio()), [message_id(4)]).await;
    memory.catches_up().await.unwrap();
    memory
}

/// Losing a seat deletes nothing: what it cut off is there again with it.
#[tokio::test]
async fn a_lost_seat_cuts_off_what_was_learned_there_and_what_was_written_from_it() {
    let home = Home::new().await;
    let memory = remembering(&home).await;
    let all = [
        "both threads' milk",
        "milk said in the studio",
        "own milk",
        "studio's milk, noted",
    ];
    assert_eq!(home.texts(&memory, me(), "milk").await, all);
    let listed = async || {
        let (listed, next) = home.lists(&memory, me(), json!({})).await.unwrap();
        assert_eq!(next, None);
        listed.into_iter().map(|it| it.text).collect::<Vec<_>>()
    };
    assert_eq!(listed().await, [all[0], all[3], all[2]]);

    home.rights.unseat(me(), studio());
    assert_eq!(home.texts(&memory, me(), "milk").await, ["own milk"]);
    assert_eq!(listed().await, ["own milk"]);
    let there = json!({ "thread": studio() });
    assert_eq!(
        home.lists(&memory, me(), there).await.err(),
        Some(Class::NotFound)
    );
    // Whoever sits there still finds what was said, and none of what someone
    // else wrote of it. It was drawn from an athanor that is not theirs, and
    // was cleared for them as it was said.
    let theirs = home.texts(&memory, people().seated[1], "milk").await;
    assert_eq!(theirs, ["milk said in the studio"]);

    home.rights.seat_again(me(), studio());
    assert_eq!(home.texts(&memory, me(), "milk").await, all);
}

/// A person's own thing among more than any search looks through that they may
/// not see now, all of which would be found before it, by its words and by
/// what it means.
#[tokio::test]
async fn what_may_be_shown_is_not_crowded_out_by_what_may_not() {
    const MINE: &str = "Buy milk for the pancakes on Sunday, and some eggs too";
    let home = Home::new().await;
    home.commits(|tx| {
        let grant = arca::testkit::athanor(tx, mine());
        let rows = tx.athanor(&grant);
        // The first of all, so that it is the last of the newest.
        remembers(tx, &rows, message_of(1, MINE, ScopeSet::new()))?;
        (2..=1_102).try_for_each(|number| {
            remembers(
                tx,
                &rows,
                message_of(number, "milk", drawn_from([studio()])),
            )
        })
    })
    .await;
    let finds = async |words: &str, meaning: Option<Meaning>, seated: bool| {
        let query = RecallQuery {
            words: words.to_owned(),
            meaning,
            limit: 5,
        };
        let found = home.sanctum.store().read(move |tx| {
            let grant = arca::testkit::athanor(tx, mine());
            let seat = arca::testkit::seated(tx, studio(), me());
            let seated: Vec<_> = seated.then(|| tx.shared(&seat)).into_iter().collect();
            Memory::recall(&tx.athanor(&grant), &seated, |_| true, &query)
        });
        let found = found.await.unwrap().into_iter();
        found.map(|hit| hit.text).collect::<Vec<_>>()
    };
    let meaning = || Meaning::new(aqua_memory::testkit::REMEMBERED_BY, &[1.0]);
    // With the seat they do come first.
    assert_eq!(finds("milk", None, true).await, ["milk"; 5]);
    assert_eq!(finds("milk", None, false).await, [MINE]);
    assert_eq!(finds("", meaning(), false).await, [MINE]);
    assert_eq!(finds("milk", meaning(), false).await, [MINE]);
}

#[tokio::test]
async fn words_are_found_as_people_write_them() {
    let home = Home::new().await;
    let source = FakeCaptureSource::default()
        .message(
            own(),
            message_of(1, "My sister is called Ada", ScopeSet::new()),
        )
        .message(own(), message_of(2, "It's raining", ScopeSet::new()));
    let memory = home.memory(source);
    home.says(own(), [message_id(1), message_id(2)]).await;
    memory.catches_up().await.unwrap();
    for about in [
        "sister",
        "sister's name",
        "sister\u{2019}s",
        "(sister)/brother",
        "what's-her-name, my sister?",
    ] {
        let found = home.texts(&memory, me(), about).await;
        assert_eq!(found, ["My sister is called Ada"], "{about}");
    }
}

/// Writing that puts nothing between its words is one word from one mark to the
/// next: it is found by all of that or by how it begins, and by no word within.
#[tokio::test]
async fn what_is_written_without_spaces_is_found_from_where_it_begins() {
    const SAID: &str = "覚えて、明日は歯医者に行く";
    let home = Home::new().await;
    let source = FakeCaptureSource::default();
    let source = source.message(own(), message_of(1, SAID, ScopeSet::new()));
    let memory = home.memory(source);
    home.says(own(), [message_id(1)]).await;
    memory.catches_up().await.unwrap();
    for about in ["覚えて", "明日は歯医者に行く", "明日は歯医者"] {
        assert_eq!(home.texts(&memory, me(), about).await, [SAID], "{about}");
    }
    assert!(home.texts(&memory, me(), "歯医者").await.is_empty());
}

/// Where a person does not have their Aqua listen, nothing that was said there
/// is found for it, by its words or by what it means. The thread's Memory is
/// everyone's who sits there: it is kept whoever listens, somebody else's Aqua
/// finds it all the same, and a person reads it themselves.
#[tokio::test]
async fn what_was_said_where_an_aqua_does_not_listen_is_not_recalled_for_it() {
    const SAID: &str = "milk said in the studio";
    let home = Home::new().await;
    let [first, second, _] = people().seated;
    home.rights.listens(first, studio(), false);
    // It is said and remembered with their Aqua not listening.
    let memory = remembering(&home).await;
    // What they noted themselves is their own, wherever they had it from.
    let own = ["both threads' milk", "own milk", "studio's milk, noted"];
    let of_a_turn = home.turn(TurnId::mint(1, [5; 10]), None);
    let recalls = async |caller: &Caller| {
        let (found, read) = home.recalls(&memory, caller, "milk").await;
        let mut texts: Vec<_> = found.into_iter().map(|it| it.text).collect();
        texts.sort();
        (texts, read)
    };
    for caller in [&person(first), &of_a_turn] {
        assert_eq!(recalls(caller).await.0, own);
    }
    assert_eq!(home.texts(&memory, second, "milk").await, [SAID]);
    let there = json!({ "thread": studio() });
    let (listed, _) = home.lists(&memory, first, there).await.unwrap();
    let listed: Vec<_> = listed.into_iter().map(|it| it.text).collect();
    assert_eq!(listed, [SAID]);

    // Asked beside that very thread it was asked about it, and about no other.
    let beside = home.turn(TurnId::mint(1, [6; 10]), Some(studio()));
    let (found, read) = recalls(&beside).await;
    assert!(found.contains(&SAID.to_owned()), "{found:?}");
    assert!(read.contains(&ScopeId::Shared(studio())));
    let elsewhere = home.turn(TurnId::mint(1, [7; 10]), Some(pair()));
    assert_eq!(recalls(&elsewhere).await.0, own);

    // They say so, and it is found: nothing of it was lost meanwhile.
    home.rights.listens(first, studio(), true);
    for caller in [&person(first), &of_a_turn] {
        assert!(recalls(caller).await.0.contains(&SAID.to_owned()));
    }
    home.rights.listens(first, studio(), false);
    assert_eq!(recalls(&of_a_turn).await.0, own);
}

/// The same of what it means, where nothing is said of its words.
#[tokio::test]
async fn what_an_aqua_does_not_hear_is_not_found_by_what_it_means_either() {
    let home = Home::new().await;
    home.commits(|tx| {
        let seat = arca::testkit::seated(tx, studio(), me());
        remembers(
            tx,
            &tx.shared(&seat),
            message_of(1, "milk", ScopeSet::new()),
        )
    })
    .await;
    let finds = async |heard: bool| {
        let found = home.sanctum.store().read(move |tx| {
            let grant = arca::testkit::athanor(tx, mine());
            let seat = arca::testkit::seated(tx, studio(), me());
            let query = RecallQuery {
                words: String::new(),
                meaning: Meaning::new(aqua_memory::testkit::REMEMBERED_BY, &[1.0]),
                limit: 5,
            };
            Memory::recall(&tx.athanor(&grant), &[tx.shared(&seat)], |_| heard, &query)
        });
        found.await.unwrap().len()
    };
    assert_eq!((finds(true).await, finds(false).await), (1, 0));
}

/// Whoever is answered has read what each was written from: a turn's own
/// list of that grows by all of it.
#[tokio::test]
async fn a_turn_that_recalls_has_read_what_it_was_written_from() {
    let home = Home::new().await;
    let memory = remembering(&home).await;
    let turn = TurnId::mint(1, [5; 10]);
    let caller = home.turn(turn, None);
    let (found, read) = home.recalls(&memory, &caller, "own").await;
    assert_eq!(found.len(), 1);
    assert_eq!(read, ScopeSet::from_iter([own()]));
    let (found, read) = home.recalls(&memory, &caller, "threads").await;
    assert_eq!(found.len(), 1);
    let threads = [studio(), pair()].map(ScopeId::Shared);
    assert_eq!(read, ScopeSet::from_iter([own(), threads[0], threads[1]]));
}

#[tokio::test]
async fn nothing_a_person_types_breaks_the_search() {
    let home = Home::new().await;
    let memory = remembering(&home).await;
    for odd in [
        "\"",
        "NEAR(",
        "milk\"*",
        "a:b",
        "- ^ * ( )",
        "text : own",
        "\u{0}",
        "milk AND",
    ] {
        drop(home.texts(&memory, me(), odd).await);
    }
    assert_eq!(home.texts(&memory, me(), "MILK?!").await.len(), 4);
    assert!(home.texts(&memory, me(), "?!").await.is_empty());
}

/// As many as a page has are one page, and long ones are as many pages as
/// they need for each to be sent.
#[tokio::test]
async fn the_last_page_says_that_it_is_and_long_ones_are_on_more() {
    let word = "說".repeat(1_990);
    for (long, sizes) in [("", vec![50, 50]), (word.as_str(), vec![40, 40, 20])] {
        let home = Home::new().await;
        let mut source = FakeCaptureSource::default();
        for number in 1..=100 {
            let text = format!("{number:>3} {long}");
            source = source.message(own(), message_of(number, &text, drawn_from(None)));
        }
        let memory = home.memory(source);
        home.says(own(), (1..=100).map(message_id)).await;
        memory.catches_up().await.unwrap();
        let (mut listed, mut args) = (Vec::new(), json!({}));
        loop {
            let (page, next) = home.lists(&memory, me(), args).await.unwrap();
            assert!(prima::answer::bytes(&page) <= prima::answer::TO_A_PERSON);
            listed.push(page.len());
            match next {
                Some(next) => args = json!({ "before": next }),
                None => break,
            }
        }
        assert_eq!((listed.iter().sum::<usize>(), listed), (100, sizes));
    }
}

#[tokio::test]
async fn what_is_remembered_is_listed_a_page_at_a_time() {
    let home = Home::new().await;
    let mut source = FakeCaptureSource::default();
    for number in 1..=120 {
        // Every other one was written from the studio.
        let sources = drawn_from((number % 2 == 0).then_some(studio()));
        source = source.message(
            own(),
            message_of(number, &format!("note {number}"), sources),
        );
    }
    let memory = home.memory(source);
    home.says(own(), (1..=120).map(message_id)).await;
    memory.catches_up().await.unwrap();
    let pages = async || {
        let (mut sizes, mut numbers, mut before) = (Vec::new(), Vec::new(), None);
        loop {
            let args = before.map_or(json!({}), |before: u64| json!({ "before": before }));
            let (listed, next) = home.lists(&memory, me(), args).await.unwrap();
            sizes.push(listed.len());
            numbers.extend(listed.into_iter().map(|it| it.text));
            before = next;
            if before.is_none() {
                return (sizes, numbers);
            }
        }
    };
    let notes = |step| (1..=120).rev().skip(step - 1).step_by(step);
    let named = |of: &mut dyn Iterator<Item = u32>| of.map(|it| format!("note {it}")).collect();
    let all: Vec<String> = named(&mut notes(1));
    assert_eq!(pages().await, (vec![50, 50, 20], all));
    // What is not shown takes no place on a page.
    home.rights.unseat(me(), studio());
    let odd: Vec<String> = named(&mut notes(2));
    assert_eq!(pages().await, (vec![50, 10], odd));
}

#[tokio::test]
async fn one_thing_is_forgotten_by_whoever_may_open_it() {
    let home = Home::new().await;
    let memory = remembering(&home).await;
    let [mine, noted, shared] = [1, 2, 4].map(|number| message_id(number).to_string());
    let other = people().seated[1];
    let own_one = json!({ "memory": mine });
    // Someone else has nothing of that name, and neither has the thread.
    assert_eq!(
        home.forgets(&memory, other, own_one.clone()).await,
        Ok(false)
    );
    let there = json!({ "memory": mine, "thread": studio() });
    assert_eq!(home.forgets(&memory, me(), there).await, Ok(false));
    assert_eq!(home.forgets(&memory, me(), own_one.clone()).await, Ok(true));
    assert_eq!(home.forgets(&memory, me(), own_one).await, Ok(false));
    assert!(home.texts(&memory, me(), "own").await.is_empty());

    // Whoever sits in a thread may have it forgotten there, and nobody else.
    let of_thread = json!({ "memory": shared, "thread": studio() });
    let nobody = people().administrator;
    let refused = home.forgets(&memory, nobody, of_thread.clone()).await;
    assert_eq!(refused, Err(Class::NotFound));
    assert_eq!(home.forgets(&memory, other, of_thread).await, Ok(true));
    assert!(home.texts(&memory, me(), "said").await.is_empty());
    // One's own is theirs to throw away, though they cannot read it now.
    home.rights.unseat(me(), studio());
    let unseen = json!({ "memory": noted });
    assert_eq!(home.forgets(&memory, me(), unseen).await, Ok(true));
}

/// What is learned once something was forgotten may have the number of its set:
/// it is shown by what itself was written from.
#[tokio::test]
async fn what_was_forgotten_says_nothing_of_what_is_learned_since() {
    let home = Home::new().await;
    let source = FakeCaptureSource::default()
        .message(
            own(),
            message_of(1, "from the studio", drawn_from([studio()])),
        )
        .message(own(), message_of(2, "from the pair", drawn_from([pair()])))
        .message(own(), message_of(3, "from nowhere", ScopeSet::new()))
        .message(
            own(),
            message_of(4, "from the studio again", drawn_from([studio()])),
        );
    let memory = home.memory(source);
    home.says(own(), [message_id(1), message_id(2)]).await;
    memory.catches_up().await.unwrap();
    let this = json!({ "memory": message_id(2).to_string() });
    assert_eq!(home.forgets(&memory, me(), this).await, Ok(true));
    home.says(own(), [message_id(3), message_id(4)]).await;
    memory.catches_up().await.unwrap();
    let found = ["from nowhere", "from the studio", "from the studio again"];
    assert_eq!(home.texts(&memory, me(), "from").await, found);
    home.rights.unseat(me(), studio());
    assert_eq!(home.texts(&memory, me(), "from").await, found[..1]);
}

#[tokio::test]
async fn no_more_is_found_than_was_asked_for() {
    let home = Home::new().await;
    let mut source = FakeCaptureSource::default();
    for number in 1..=60 {
        source = source.message(own(), message_of(number, "milk", ScopeSet::new()));
    }
    let memory = home.memory(source);
    home.says(own(), (1..=60).map(message_id)).await;
    memory.catches_up().await.unwrap();
    assert_eq!(home.texts(&memory, me(), "milk").await.len(), 10);
    let found = home.sanctum.store().read(move |tx| {
        let grant = arca::testkit::athanor(tx, mine());
        let query = RecallQuery {
            words: "milk".to_owned(),
            meaning: None,
            limit: usize::MAX,
        };
        Memory::recall(&tx.athanor(&grant), &[], |_| true, &query)
    });
    assert_eq!(found.await.unwrap().len(), MAX_HITS);
}

/// One thing that is remembered, and where: of whose own, or in which thread.
#[derive(Debug, Clone)]
struct Kept {
    scope: ScopeId,
    sources: ScopeSet,
}

fn threads() -> [SharedThreadId; 4] {
    [1, 2, 3, 4].map(|n| SharedThreadId::mint(1, [n; 10]))
}

fn athanors() -> [ScopeId; 2] {
    let [one, other, _] = people().seated;
    [one, other].map(|person: PersonId| ScopeId::Athanor(athanor_of(person)))
}

/// Every scope there is: two athanors and four threads.
fn scopes() -> Vec<ScopeId> {
    let shared = threads().map(ScopeId::Shared);
    athanors().into_iter().chain(shared).collect()
}

fn kept() -> impl Strategy<Value = Kept> {
    let sources = subsequence(scopes(), 0..=3);
    (proptest::sample::select(scopes()), sources).prop_map(|(scope, sources)| Kept {
        scope,
        sources: sources.into_iter().collect(),
    })
}

/// Has a home remember `all`, and finds what the first person finds who sits
/// in `seated`: by words, by meaning and by both.
async fn finds(all: &[Kept], seated: Vec<SharedThreadId>) -> [BTreeSet<String>; 3] {
    let home = Home::new().await;
    let store = home.sanctum.store();
    let rows = all.to_vec();
    home.commits(move |tx| {
        for (number, item) in (1..).zip(&rows) {
            let said = message_of(number, "the same word", item.sources.clone());
            match item.scope {
                ScopeId::Athanor(athanor) => {
                    let grant = arca::testkit::athanor(tx, athanor);
                    aqua_memory::testkit::remembers(tx, &tx.athanor(&grant), said)?;
                }
                ScopeId::Shared(thread) => {
                    let seat = arca::testkit::seated(tx, thread, me());
                    aqua_memory::testkit::remembers(tx, &tx.shared(&seat), said)?;
                }
            }
        }
        Ok(())
    })
    .await;
    let found = store.read(move |tx| {
        let grant = arca::testkit::athanor(tx, mine());
        let seats = seated.iter().map(|it| arca::testkit::seated(tx, *it, me()));
        let seats: Vec<_> = seats.collect();
        let rows: Vec<_> = seats.iter().map(|seat| tx.shared(seat)).collect();
        let find = |words: &str, meaning| {
            let query = RecallQuery {
                words: words.to_owned(),
                meaning,
                limit: MAX_HITS,
            };
            let hits = Memory::recall(&tx.athanor(&grant), &rows, |_| true, &query)?;
            Ok::<_, Refusal>(hits.into_iter().map(|hit| hit.source).collect())
        };
        let meaning = || Meaning::new(aqua_memory::testkit::REMEMBERED_BY, &[1.0]);
        Ok::<_, Refusal>([
            find("word", None)?,
            find("", meaning())?,
            find("word", meaning())?,
        ])
    });
    found.await.unwrap()
}

/// Whatever is remembered and wherever somebody sits, they find all they may
/// open and nothing else, whichever way it is looked for: what was learned
/// in a scope of theirs now and, of their own, what was written from no
/// other.
#[test]
fn recall_never_reaches_past_the_scopes_that_are_open() {
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_time()
        .build()
        .unwrap();
    let mut runner = TestRunner::new(Config {
        cases: 96,
        failure_persistence: None,
        ..Config::default()
    });
    let cases = (
        prop::collection::vec(kept(), 0..24),
        subsequence(threads().to_vec(), 0..=4),
    );
    let holds = runner.run(&cases, |(all, seated)| {
        let mut open: ScopeSet = drawn_from(seated.iter().copied());
        open.insert(own());
        let shown = |item: &Kept| {
            let drawn = item.sources.iter().all(|scope| open.contains(scope));
            open.contains(&item.scope) && (matches!(item.scope, ScopeId::Shared(_)) || drawn)
        };
        let numbered = (1..).zip(&all).filter(|(_, item)| shown(item));
        let expected: BTreeSet<_> = numbered.map(|(n, _)| message_id(n).to_string()).collect();
        for found in runtime.block_on(finds(&all, seated)) {
            prop_assert_eq!(&found, &expected);
        }
        Ok(())
    });
    holds.unwrap();
}
