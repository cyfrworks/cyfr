// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What may be said where others read.

use std::collections::BTreeSet;

use arca::testkit::seated;
use prima::flow::Widening;
use prima::{Revision, ScopeId, ScopeSet, SharedThreadId};
use sanctum::testing::orders::after;
use sanctum::testing::{RefuseGate, athanor_of, closes, known, people, person, sits};
use sanctum::{Clearance, Said};

use super::*;

const WORDS: &str = "I looked at my notes: Tuesday.";

fn thread(n: u8) -> SharedThreadId {
    SharedThreadId::mint(1, [n; 10])
}

fn turn(n: u8) -> TurnId {
    TurnId::mint(1, [n; 10])
}

/// Alice's Aqua about to speak in a thread, having read `read`.
fn says(me: PersonId, read: &[ScopeId], words: &str) -> Said {
    Said {
        by: Actor::Turn {
            id: turn(1),
            person: me,
        },
        fence: Generation::FIRST,
        chain: Chain::whole(Digest::of(b"her Aqua's soul")),
        read_scopes: ScopeSet::from_iter(read.iter().copied()),
        digest: Digest::of(words.as_bytes()),
        asked: None,
    }
}

/// The line that asks to say it.
fn asks(said: &Said, number: u64, widening: Widening) -> Line {
    Line {
        by: said.by,
        fence: said.fence,
        number,
        // A run is of an entry.
        chain: match (said.by, said.chain.links()) {
            (Actor::Run { .. }, [Link { code, entry: None }]) => reagents([(REAGENT, *code)]),
            _ => said.chain.clone(),
        },
        digest: said.digest,
        kind: LineKind::Aloud { widening },
        facts: vec![Fact {
            label: "Message".to_owned(),
            value: WORDS.to_owned(),
            untrusted: true,
            kind: FactKind::Plain,
        }],
        until: None,
    }
}

/// What is decided of `said` in `place`, in a commit of its own: none when it
/// is cleared, and what it would widen otherwise.
async fn clears(
    sanctum: &Sanctum,
    (place, seat): (SharedThreadId, PersonId),
    said: &Said,
) -> Result<Option<Widening>, Refusal> {
    let (flow, said) = (sanctum.flow(), said.clone());
    let decided = sanctum.store().write(Lane::Normal, move |tx| {
        let seat = seated(tx, place, seat);
        Ok::<_, Refusal>(match flow.clear(&tx.shared(&seat), &said)? {
            Clearance::Wider(widening) => Some(widening),
            Clearance::Cleared(cleared) => {
                assert_eq!((cleared.thread(), cleared.digest()), (place, said.digest));
                None
            }
            Clearance::Refused(why) => return Err(why),
        })
    });
    decided.await
}

/// A home with Alice in it, and three others it knows, and Alice's own
/// athanor.
async fn studio() -> (Home, Caller, ScopeId, [PersonId; 3]) {
    studio_in(home()).await
}

async fn studio_in(home: Home) -> (Home, Caller, ScopeId, [PersonId; 3]) {
    let me = home.alice().await;
    let others = people().seated;
    let callers = others.map(person);
    known(&home.sanctum, &callers.each_ref()).await;
    let call = home.sanctum.gate().admit::<Probe>(&me, raw(json!({})));
    let call = call.await.unwrap();
    let store = home.sanctum.store();
    let own = store.read(move |tx| Ok::<_, Refusal>(call.enter(tx)?.athanor()));
    let own = ScopeId::Athanor(own.await.unwrap());
    (home, me, own, others)
}

#[tokio::test]
async fn what_everyone_seated_could_have_read_is_said_and_nothing_wider() {
    let (home, me, own, [bea, cy, _]) = studio().await;
    let (sanctum, me) = (&home.sanctum, person_of(&me));
    let [here, both, some, left, closed] = [1, 2, 3, 4, 5].map(thread);
    sits(sanctum, here, &[me, bea, cy]).await;
    sits(sanctum, both, &[me, bea, cy]).await;
    sits(sanctum, some, &[me, bea]).await;
    // Everyone sat here once, and only Alice does now.
    sits(sanctum, left, &[me, bea, cy]).await;
    sits(sanctum, left, &[me]).await;
    // And they all still have a seat in one that nobody reads any more.
    sits(sanctum, closed, &[me, bea, cy]).await;
    closes(sanctum, closed).await;
    let never = thread(9);
    let theirs = ScopeId::Athanor(athanor_of(bea));
    let shared = |of| ScopeId::Shared(of);

    for (read, wider) in [
        (vec![], vec![]),
        (vec![shared(here)], vec![]),
        (vec![shared(here), shared(both)], vec![]),
        (vec![own], vec![own]),
        (vec![theirs], vec![theirs]),
        (vec![shared(both), shared(some)], vec![shared(some)]),
        (vec![shared(left), own], vec![own, shared(left)]),
        (vec![shared(closed)], vec![shared(closed)]),
        (vec![shared(never)], vec![shared(never)]),
    ] {
        let expected = (!wider.is_empty()).then(|| Widening {
            thread: here,
            sources: wider.iter().copied().collect(),
            audience_rev: Revision(3),
        });
        let decided = clears(sanctum, (here, me), &says(me, &read, WORDS)).await;
        assert_eq!(decided, Ok(expected), "{read:?}");
    }
    // Alone there, she tells nobody anything.
    let alone = clears(sanctum, (left, me), &says(me, &[own], WORDS)).await;
    assert_eq!(alone, Ok(None));

    // It is a run's or a turn's own question, asked from its person's seat in
    // a thread that is there.
    let said = says(me, &[], WORDS);
    let refused = |by, at: (SharedThreadId, PersonId)| {
        let said = Said { by, ..said.clone() };
        async move { clears(sanctum, at, &said).await.unwrap_err().reason }
    };
    let direct = refused(Actor::Person(me), (here, me)).await;
    assert_eq!(direct.as_str(), "line_without_asker");
    assert_eq!(refused(said.by, (here, bea)).await.as_str(), "not_found");
    for nowhere in [never, closed] {
        let refused = refused(said.by, (nowhere, me)).await;
        assert_eq!(refused.as_str(), "not_found");
    }
}

#[tokio::test]
async fn what_its_person_allowed_is_said_once_to_the_audience_they_were_shown() {
    let (home, caller, own, [bea, cy, dot]) = studio().await;
    let (sanctum, me) = (&home.sanctum, person_of(&caller));
    let [here, some] = [1, 2].map(thread);
    sits(sanctum, here, &[me, bea, cy]).await;
    sits(sanctum, some, &[me, bea]).await;
    let read = [own, ScopeId::Shared(some)];
    let said = says(me, &read, WORDS);
    let at = (here, me);

    let wider = clears(sanctum, at, &said).await.unwrap().unwrap();
    let card = asked_card(home.checks(asks(&said, 1, wider.clone())).await);
    let shown = home.card(&caller, card).await;
    assert_eq!(
        (shown.kind, shown.line),
        (CardKind::Line, Some(sanctum::ops::system::CardLine::Aloud))
    );
    // Nobody but her has a name, and no two end alike.
    let ends = |id: PersonId| {
        let id = id.to_string().replace('-', "");
        format!("Someone (…{})", &id[id.len() - 4..])
    };
    let mut others = [bea, cy];
    others.sort_by_key(ToString::to_string);
    let readers = format!("You, {}, {}", ends(others[0]), ends(others[1]));
    let with = |others: &[PersonId]| {
        let others: Vec<_> = others.iter().map(|id| ends(*id)).collect();
        format!("Group with {}: “Studio”", others.join(", "))
    };
    // It says all of that by itself: it is read without its card in the list of
    // what she allowed.
    let for_good = format!(
        "Anything your Aqua says in this thread until someone joins it: {}. Based on: your own threads, files and memory; {}.",
        with(&others),
        with(&[bea]),
    );
    let facts: Vec<_> = shown
        .facts
        .iter()
        .map(|fact| (&*fact.label, &*fact.value, fact.untrusted))
        .collect();
    assert_eq!(
        facts,
        [
            ("Asked by", "Your Aqua", false),
            ("In", &*with(&others), true),
            ("Read by", &*readers, false),
            ("Based on", "Your own threads, files and memory", false),
            ("Based on", &*with(&[bea]), true),
            ("Message", WORDS, true),
            ("Always allow covers", &*for_good, false),
            (
                "Always allow counts for",
                "Cards already waiting for the same too",
                false
            ),
        ]
    );
    // Nothing is said while it waits, nor once it is denied.
    assert_eq!(
        clears(sanctum, at, &said).await,
        Ok(Some(wider.clone())),
        "it waits"
    );
    answer(home.says(&caller, card, "deny").await);
    let no = clears(sanctum, at, &said).await.unwrap_err();
    assert_eq!(no.reason.as_str(), "line_denied");

    let card = asked_card(home.checks(asks(&said, 2, wider.clone())).await);
    answer(home.says(&caller, card, "allow_once").await);
    // Other words, a source they were not shown, and another thread are none
    // of what was allowed.
    let others = [
        (here, says(me, &read, "Something else.")),
        (
            here,
            says(
                me,
                &[own, ScopeId::Shared(some), ScopeId::Shared(thread(9))],
                WORDS,
            ),
        ),
        (some, says(me, &[own], WORDS)),
    ];
    for (place, other) in others {
        let decided = clears(sanctum, (place, me), &other).await;
        assert!(decided.unwrap().is_some(), "{other:?}");
    }
    assert_eq!(clears(sanctum, at, &said).await, Ok(None));
    // The answer was for once.
    assert_eq!(clears(sanctum, at, &said).await, Ok(Some(wider.clone())));

    // It draws on less than they were shown, which tells nobody more.
    let card = asked_card(home.checks(asks(&said, 7, wider.clone())).await);
    answer(home.says(&caller, card, "allow_once").await);
    let less = says(me, &[own], WORDS);
    assert_eq!(clears(sanctum, at, &less).await, Ok(None));

    // Someone leaves before it is said: fewer read it than were shown.
    let card = asked_card(home.checks(asks(&said, 3, wider.clone())).await);
    answer(home.says(&caller, card, "allow_once").await);
    sits(sanctum, here, &[me, bea]).await;
    assert_eq!(clears(sanctum, at, &said).await, Ok(None));

    // Someone is seated before it is said: they are another audience, though
    // they sat there before, and are asked about anew.
    let wider = clears(sanctum, at, &said).await.unwrap().unwrap();
    let card = asked_card(home.checks(asks(&said, 4, wider.clone())).await);
    answer(home.says(&caller, card, "allow_once").await);
    sits(sanctum, here, &[me, bea, dot]).await;
    let anew = clears(sanctum, at, &said).await.unwrap().unwrap();
    assert_eq!(anew.audience_rev, Revision(wider.audience_rev.0 + 1));
    // Nobody is asked about an audience that is gone, or from no seat.
    let stale = refused(home.checks(asks(&said, 5, wider)).await);
    assert_eq!(stale, "audience_changed");
    let card = asked_card(home.checks(asks(&said, 5, anew.clone())).await);
    answer(home.says(&caller, card, "allow_once").await);
    assert_eq!(clears(sanctum, at, &said).await, Ok(None));
    sits(sanctum, here, &[bea, dot]).await;
    let unseated = refused(home.checks(asks(&said, 6, anew)).await);
    assert_eq!(unseated, "not_found");
}

/// Alice, and others the home let in, who are called `names`.
async fn called(names: &[&str]) -> (Home, Caller, Vec<PersonId>) {
    let home = home();
    let caller = home.alice().await;
    let mut others = Vec::new();
    for (number, name) in (4001..).zip(names) {
        let person = testing::neighbour(&home.sanctum, number).await;
        testing::comes(&home.sanctum, person).await;
        home.directory
            .names(&format!("neighbour-{number}.dir.test"), name);
        others.push(person);
    }
    testing::reads_names(&home.sanctum).await;
    (home, caller, others)
}

/// What the card says under `label`, in as many facts as that takes.
fn under(card: &sanctum::ops::system::Card, label: &str) -> String {
    let facts = card.facts.iter();
    let of_it = facts.filter(|it| it.label.trim_end_matches(", continued") == label);
    of_it.map(|it| &*it.value).collect::<Vec<_>>().join(", ")
}

/// Whoever is asked reads everybody who hears it, by the names everyone here
/// reads: two who are called alike are told apart, and none is only counted.
/// Two groups of one title are told apart as well.
#[tokio::test]
async fn a_card_names_everybody_who_reads_what_is_said() {
    let names: Vec<_> = (0..40)
        .map(|at| format!("reader-with-a-name-{at}"))
        .collect();
    let mut names: Vec<_> = names.iter().map(|name| &**name).collect();
    (names[3], names[4]) = ("sam", "sam");
    let (home, caller, others) = called(&names).await;
    let (sanctum, me) = (&home.sanctum, person_of(&caller));
    let said = says(me, &[ScopeId::Athanor(athanor_of(me))], WORDS);
    let mut shown = Vec::new();
    // Two groups whose first few are the same, and one of everybody.
    for (at, some) in [
        (1, [&others[..5], &others[6..7]].concat()),
        (2, [&others[..5], &others[7..8]].concat()),
        (3, others.clone()),
    ] {
        sits(sanctum, thread(at), &[&[me], &*some].concat()).await;
        let place = (thread(at), me);
        let wider = clears(sanctum, place, &said).await.unwrap().unwrap();
        let card = asked_card(home.checks(asks(&said, u64::from(at), wider)).await);
        let card = home.card(&caller, card).await;
        let read_by = under(&card, "Read by");
        let named: BTreeSet<_> = read_by.split(", ").collect();
        assert_eq!(
            (read_by.split(", ").count(), named.len()),
            (some.len() + 1, some.len() + 1)
        );
        assert!(
            named.contains("You") && !read_by.contains("more"),
            "{read_by}"
        );
        for account in ["did:", "per_", "usr_", ".dir.test"] {
            assert!(!read_by.contains(account), "{read_by}");
        }
        shown.push((under(&card, "In"), read_by));
    }
    let sams = shown[0].1.matches("@sam (…").count();
    assert_eq!(sams, 2, "{}", shown[0].1);
    assert_ne!(shown[0].0, shown[1].0, "two groups of one title");
    assert_ne!(shown[0].1, shown[1].1);
}

/// More people than a card can name are not asked about: it says how many they
/// are, and nobody can say yes to them.
#[tokio::test]
async fn nobody_is_asked_about_more_readers_than_a_card_can_name() {
    let (home, caller, _) = called(&[]).await;
    let (sanctum, me) = (&home.sanctum, person_of(&caller));
    let mut all = vec![me];
    for number in 0..999_u16 {
        let [high, low] = number.to_be_bytes();
        let person = PersonId::mint(2, [high, low, high, low, high, low, high, low, high, low]);
        testing::resident(sanctum, person).await;
        all.push(person);
    }
    sits(sanctum, thread(1), &all).await;
    let said = says(me, &[ScopeId::Athanor(athanor_of(me))], WORDS);
    let wider = clears(sanctum, (thread(1), me), &said)
        .await
        .unwrap()
        .unwrap();
    let Checked::Refused(why) = home.checks(asks(&said, 1, wider)).await else {
        panic!("somebody was asked")
    };
    assert_eq!(why.reason.as_str(), "audience_not_shown");
    assert!(
        why.message.starts_with("1000 people can read this thread"),
        "{}",
        why.message
    );

    // Where it is the words that are too long, it says so, and counts nobody.
    sits(sanctum, thread(1), &all[..101]).await;
    let wider = clears(sanctum, (thread(1), me), &said).await;
    let long = Line {
        facts: Fact::whole("Message", &"x".repeat(512 * 28)),
        ..asks(&said, 2, wider.unwrap().unwrap())
    };
    assert_eq!(refused(home.checks(long).await), "line_not_shown");
}

/// Whoever was seated last is on the card that is raised since somebody else
/// reads there: a yes, for good too, is to nobody that it did not name.
#[tokio::test]
async fn whoever_was_seated_since_is_on_the_next_card() {
    let (home, caller, others) = called(&["ann", "bea", "cyd", "dot", "mallory"]).await;
    let (sanctum, me) = (&home.sanctum, person_of(&caller));
    let said = says(me, &[ScopeId::Athanor(athanor_of(me))], WORDS);
    let place = (thread(1), me);
    let asked = async |number: u64, count: usize| {
        sits(sanctum, place.0, &[&[me], &others[..count]].concat()).await;
        let wider = clears(sanctum, place, &said).await.unwrap().unwrap();
        let card = asked_card(home.checks(asks(&said, number, wider)).await);
        (card, under(&home.card(&caller, card).await, "Read by"))
    };
    let (first, before) = asked(1, 4).await;
    let (second, after) = asked(2, 5).await;
    assert_ne!(first, second);
    assert_eq!(before, "You, @ann, @bea, @cyd, @dot");
    assert_eq!(after, "You, @ann, @bea, @cyd, @dot, @mallory");
    answer(home.says(&caller, second, "allow_always").await);
    let stands = home.stands(&caller).await;
    let about = stands[0]["about"].as_str().unwrap();
    assert!(
        about.starts_with(
            "Anything your Aqua says in this thread until someone joins it: Group with "
        ) && about.contains(". Based on: "),
        "{about}"
    );
    assert_eq!(clears(sanctum, place, &said).await, Ok(None));
}

/// Somebody joined while she was asked, and the same is asked about anew: the first
/// card waits no more, and nobody said no to it. Whatever waits there is told to ask
/// again, and has the card there is.
#[tokio::test]
async fn a_card_for_those_who_read_there_before_is_gone_once_it_is_asked_anew() {
    let (home, caller, own, [bea, cy, _]) = studio_in(home_in_a_file()).await;
    let (sanctum, me) = (&home.sanctum, person_of(&caller));
    let said = says(me, &[own], WORDS);
    let at = (thread(1), me);
    let asked = async |number| {
        let wider = clears(sanctum, at, &said).await.unwrap().unwrap();
        asked_card(home.checks(asks(&said, number, wider)).await)
    };
    sits(sanctum, at.0, &[me, bea]).await;
    let first = asked(1).await;
    sits(sanctum, at.0, &[me, bea, cy]).await;
    let second = asked(2).await;
    assert!(after(sanctum, None, &[first, second]).await.waits);

    let told = home.records(sanctum::CARD_SETTLED, 0);
    let told: Vec<_> = told.iter().map(|it| &it.said).collect();
    assert_eq!(
        told,
        [&json!({ "card": first, "allowed": false, "gone": true })]
    );
    let (cards, store) = (home.sanctum.clone(), home.sanctum.store());
    let became = store.write(Lane::Normal, move |tx| cards.cards().settled(tx, first));
    let became = became.await.unwrap().unwrap();
    assert_eq!(became.answer(), sanctum::CardAnswer::AsksAgain);
    assert_eq!(asked(2).await, second);
}

/// A chat is told who reads there as a page is, on a card of what was begun from
/// it, and by no id or account of anybody.
#[tokio::test]
async fn a_chat_is_told_who_reads_what_was_begun_from_it() {
    let (home, caller, others) = called(&["ann", "bea"]).await;
    let (sanctum, me) = (&home.sanctum, person_of(&caller));
    home.stores(&caller, a_key("Telegram bot", "chat", BOT, 1))
        .await;
    let (standing, code) = home.pairs(&caller).await;
    let chat = home.redeems(&code).await.unwrap();
    sits(sanctum, thread(1), &[&[me], &*others].concat()).await;
    let said = says(me, &[ScopeId::Athanor(athanor_of(me))], WORDS);
    for (number, begun_there) in [(1, true), (2, false)] {
        home.begins_by(match begun_there {
            true => sanctum::BegunBy::Standing(standing),
            false => sanctum::BegunBy::Person,
        });
        let wider = clears(sanctum, (thread(1), me), &said)
            .await
            .unwrap()
            .unwrap();
        let card = asked_card(home.checks(asks(&said, number, wider)).await);
        let told = home.card(&chat, card).await;
        let named = if begun_there { "You, @ann, @bea" } else { "" };
        assert_eq!(under(&told, "Read by"), named);
        let all = serde_json::to_string(&told.facts).unwrap();
        for hidden in ["per_", "usr_", ".dir.test"] {
            assert!(!all.contains(hidden), "{all}");
        }
    }
}

/// A card of what is said aloud holds as much of it as there is room for: what always
/// allowing that counts for it says itself, and no room is kept for more.
#[tokio::test]
async fn what_is_said_aloud_has_all_the_room_there_is_on_its_card() {
    let (home, caller, own, [bea, _, _]) = studio().await;
    let (sanctum, me) = (&home.sanctum, person_of(&caller));
    sits(sanctum, thread(1), &[me, bea]).await;
    let said = says(me, &[own], WORDS);
    let wider = clears(sanctum, (thread(1), me), &said).await;
    let wider = wider.unwrap().unwrap();
    // Beside who asks, where, who reads it, what it is based on and what always
    // allowing it covers and counts for.
    for (number, pieces) in [(1, 26), (2, 27)] {
        let line = Line {
            facts: Fact::whole("Message", &"x".repeat(512 * pieces)),
            ..asks(&said, number, wider.clone())
        };
        let checked = home.checks(line).await;
        if pieces == 27 {
            assert_eq!(refused(checked), "line_not_shown");
            continue;
        }
        let card = home.card(&caller, asked_card(checked)).await;
        assert_eq!(card.facts.len(), 32);
        assert_eq!(card.facts[31].label, "Always allow counts for");
    }
}

/// What always allowing it covers is said whole, on its card and in the list of
/// what was allowed, however many threads it draws on and whatever they are
/// called: when it ends stands first, and those there is no room for are counted.
/// It is for all of them.
#[tokio::test]
async fn an_answer_for_good_is_said_whole_whatever_it_draws_on() {
    let (home, caller, own, [bea, cy, _]) = studio().await;
    let (sanctum, me) = (&home.sanctum, person_of(&caller));
    let mut read = vec![own];
    sits(sanctum, thread(1), &[me, bea, cy]).await;
    for number in 2..19 {
        sits(sanctum, thread(number), &[me, bea]).await;
        read.push(ScopeId::Shared(thread(number)));
    }
    let long = "t".repeat(119);
    for number in 1..19 {
        testing::titles(sanctum, thread(number), &long).await;
    }
    let at = (thread(1), me);
    let said = says(me, &read, WORDS);
    let wider = clears(sanctum, at, &said).await.unwrap().unwrap();
    let card = asked_card(home.checks(asks(&said, 1, wider)).await);
    let shown = home.card(&caller, card).await;
    let always = shown
        .facts
        .iter()
        .filter(|fact| fact.label.starts_with("Always allow covers"));
    let always: String = always.map(|fact| &*fact.value).collect();
    answer(home.says(&caller, card, "allow_always").await);
    let stands = home.stands(&caller).await;
    assert_eq!(stands[0]["about"].as_str(), Some(&*always));
    // There the Aqua alone speaks.
    assert_eq!(stands[0]["caller"], "Your Aqua");
    assert!(always.starts_with("Anything your Aqua says in this thread until someone joins it: "));
    let (_, from) = always.split_once(". Based on: ").unwrap();
    let from: Vec<_> = from.strip_suffix('.').unwrap().split("; ").collect();
    let (more, named) = from.split_last().unwrap();
    assert_eq!(named[0], "your own threads, files and memory");
    assert!(named.len() > 3, "{always}");
    assert!(named[1..].iter().all(|it| it.contains(&long)), "{always}");
    assert_eq!(*more, format!("{} more", 18 - named.len()));
    assert_eq!(clears(sanctum, at, &said).await, Ok(None));
}

/// What she said on the card of a step that says something there comes before what
/// she always allows there, as it does for any step: her no, and that she said
/// nothing in time, also where somebody joined them since. A run says the same again
/// as another step, which is held to no answer of the first.
#[tokio::test]
async fn a_no_to_what_is_said_aloud_stays_a_no_though_she_always_allows_it_since() {
    for (verdict, comes_to) in [(Some("deny"), "line_denied"), (None, "line_unanswered")] {
        for (is_run, joins) in [(false, false), (false, true), (true, false), (true, true)] {
            let (home, caller, own, [bea, cy, _]) = studio().await;
            let (sanctum, me) = (&home.sanctum, person_of(&caller));
            sits(sanctum, thread(1), &[me, bea]).await;
            let at = (thread(1), me);
            let by = if is_run {
                Actor::Run {
                    id: RunId::mint(1, [3; 10]),
                    principal: me,
                }
            } else {
                says(me, &[own], WORDS).by
            };
            let says = |words, asked| Said {
                by,
                asked,
                ..says(me, &[own], words)
            };
            let first = says(WORDS, None);
            let wider = clears(sanctum, at, &first).await.unwrap().unwrap();
            let card = asked_card(home.checks(asks(&first, 1, wider)).await);
            if let Some(verdict) = verdict {
                answer(home.says(&caller, card, verdict).await);
            }
            if joins {
                sits(sanctum, thread(1), &[me, bea, cy]).await;
            }
            let other = says("Something else.", None);
            let wider = clears(sanctum, at, &other).await.unwrap().unwrap();
            let another = asked_card(home.checks(asks(&other, 2, wider)).await);
            if verdict.is_none() {
                home.clock.advance_ms(sanctum::WAITS_MS - 1);
            }
            // The card of the first is over by the time that it is asked for again.
            if verdict.is_some() {
                answer(home.says(&caller, another, "allow_always").await);
            } else {
                home.clock.advance_ms(1);
                let wider = clears(sanctum, at, &says("A third.", None)).await;
                let line = asks(&says("A third.", None), 3, wider.unwrap().unwrap());
                let third = asked_card(home.checks(line).await);
                answer(home.says(&caller, third, "allow_always").await);
            }
            let asked = is_run.then_some(1);
            let again = clears(sanctum, at, &says(WORDS, asked)).await;
            assert_eq!(again.unwrap_err().reason.as_str(), comes_to, "{is_run}");
            if is_run {
                assert_eq!(clears(sanctum, at, &says(WORDS, None)).await, Ok(None));
            }
            assert_eq!(
                clears(sanctum, at, &says("A fourth.", None)).await,
                Ok(None)
            );
        }
    }
}

/// Words that she allowed once were not said in their time, and were asked about
/// anew: she said no. That is what she said last, also once the older yes is taken
/// back with what she always allowed there, and she always allows it again.
#[tokio::test]
async fn what_was_said_last_is_on_the_card_that_was_made_last() {
    let (home, caller, own, [bea, ..]) = studio().await;
    let (sanctum, me) = (&home.sanctum, person_of(&caller));
    sits(sanctum, thread(1), &[me, bea]).await;
    let at = (thread(1), me);
    let answers = async |words: &str, number, verdict| {
        let said = says(me, &[own], words);
        let wider = clears(sanctum, at, &said).await.unwrap().unwrap();
        let card = asked_card(home.checks(asks(&said, number, wider)).await);
        answer(home.says(&caller, card, verdict).await);
    };
    answers(WORDS, 1, "allow_once").await;
    home.clock.advance_ms(sanctum::TURN_USE_MS);
    answers(WORDS, 2, "deny").await;
    answers("Something else.", 3, "allow_always").await;
    let stands = home.stands(&caller).await;
    let id = stands[0]["answer"].as_str().unwrap();
    answer(home.forget(&caller, id).await);
    answers("A third.", 4, "allow_always").await;
    let again = clears(sanctum, at, &says(me, &[own], WORDS)).await;
    assert_eq!(again.unwrap_err().reason.as_str(), "line_denied");
}

#[tokio::test]
async fn an_answer_for_good_is_to_its_caller_its_sources_and_that_audience() {
    let (home, caller, own, [bea, cy, _]) = studio().await;
    let (sanctum, me) = (&home.sanctum, person_of(&caller));
    let [here, some] = [1, 2].map(thread);
    sits(sanctum, here, &[me, bea, cy]).await;
    sits(sanctum, some, &[me, bea]).await;
    let at = (here, me);
    let said = says(me, &[own], WORDS);
    let wider = clears(sanctum, at, &said).await.unwrap().unwrap();
    let card = asked_card(home.checks(asks(&said, 1, wider.clone())).await);
    answer(home.says(&caller, card, "allow_always").await);

    // Whatever it says from there, as often as it says it.
    for words in [WORDS, "Something else.", "Something else."] {
        let decided = clears(sanctum, at, &says(me, &[own], words)).await;
        assert_eq!(decided, Ok(None));
    }
    let more = says(me, &[own, ScopeId::Shared(some)], "Of both.");
    assert!(clears(sanctum, at, &more).await.unwrap().is_some());
    let another = Said {
        chain: Chain::whole(Digest::of(b"another soul")),
        ..says(me, &[own], "Something else.")
    };
    assert!(clears(sanctum, at, &another).await.unwrap().is_some());

    // Two answers for good cover what draws on both.
    let of_some = says(me, &[ScopeId::Shared(some)], "Of the other.");
    let widens = clears(sanctum, at, &of_some).await.unwrap().unwrap();
    let card = asked_card(home.checks(asks(&of_some, 2, widens)).await);
    answer(home.says(&caller, card, "allow_always").await);
    assert_eq!(clears(sanctum, at, &more).await, Ok(None));

    // Whoever is seated now was not among those it was given for.
    sits(sanctum, here, &[me, bea]).await;
    assert_eq!(clears(sanctum, at, &more).await, Ok(None));
    sits(sanctum, here, &[me, bea, cy]).await;
    let anew = clears(sanctum, at, &said).await.unwrap().unwrap();
    assert!(anew.audience_rev > wider.audience_rev);
    asked_card(home.checks(asks(&said, 3, anew)).await);
}

/// What a reagent may always say there it may not for another that started it, nor may
/// that one by itself: as the words are cleared, and as a card that waits is settled.
#[tokio::test]
async fn what_one_may_always_say_it_may_not_for_another_that_started_it() {
    let (home, caller, own, [bea, ..]) = studio().await;
    let (sanctum, me) = (&home.sanctum, person_of(&caller));
    sits(sanctum, thread(1), &[me, bea]).await;
    let at = (thread(1), me);
    let [weather, writer] = ["r:local.weather:1.0.0", "r:local.writer:1.0.0"]
        .map(|it| (it, Code::whole(Digest::of(it.as_bytes()))));
    let (alone, both) = (reagents([writer]), reagents([weather, writer]));
    for (nth, allowed) in [(1, &alone), (2, &both)] {
        let by = |run: u8, chain: &Chain, words: &str| Said {
            by: Actor::Run {
                id: RunId::mint(nth, [run; 10]),
                principal: me,
            },
            chain: chain.clone(),
            asked: Some(1),
            ..says(me, &[own], words)
        };
        let other = if nth == 1 { &both } else { &alone };
        let mut cards = Vec::new();
        for (run, chain) in [(1, other), (2, allowed), (3, allowed)] {
            let said = by(run, chain, WORDS);
            let wider = clears(sanctum, at, &said).await.unwrap().unwrap();
            cards.push(asked_card(home.checks(asks(&said, 1, wider)).await));
        }
        answer(home.says(&caller, cards[1], "allow_always").await);
        let waiting = home.waiting(&caller).await;
        let waiting: Vec<_> = waiting.iter().map(|it| it.card).collect();
        assert_eq!(waiting, [cards[0]], "{nth}");
        let said = by(4, allowed, "Something else.");
        assert_eq!(clears(sanctum, at, &said).await, Ok(None), "{nth}");
        let said = by(5, other, "Something else.");
        assert!(clears(sanctum, at, &said).await.unwrap().is_some(), "{nth}");
        answer(home.says(&caller, cards[0], "deny").await);
        for it in home.stands(&caller).await {
            answer(home.forget(&caller, it["answer"].as_str().unwrap()).await);
        }
    }
}

/// What is allowed once is said once, by the attempt or the turn that asked
/// and by the code it was asked for, and within the time a signature has.
#[tokio::test]
async fn what_is_allowed_once_is_its_askers_and_its_codes_and_lapses() {
    let (home, caller, own, [bea, ..]) = studio().await;
    let (sanctum, me) = (&home.sanctum, person_of(&caller));
    let here = thread(1);
    sits(sanctum, here, &[me, bea]).await;
    let at = (here, me);
    let next = Generation::new(2).unwrap();
    let by_turn = |n, fence| Said {
        by: Actor::Turn {
            id: turn(n),
            person: me,
        },
        fence,
        ..says(me, &[own], WORDS)
    };
    // A run says which of its questions it is about.
    let by_run = |n, fence, asked| Said {
        by: Actor::Run {
            id: RunId::mint(1, [n; 10]),
            principal: me,
        },
        asked: Some(asked),
        ..by_turn(1, fence)
    };
    let first = Generation::FIRST;
    let wider = clears(sanctum, at, &by_turn(1, first)).await.unwrap();
    let allows = async |said: &Said, number| {
        let line = asks(said, number, wider.clone().unwrap());
        let card = asked_card(home.checks(line).await);
        answer(home.says(&caller, card, "allow_once").await);
    };
    // A turn is told the answer in a step of its own, and says it in another.
    // Another turn of its thread may go before the one that asked.
    for (asked, says, others, good_for) in [
        (
            by_turn(1, first),
            by_turn(1, next),
            [by_turn(2, first), by_run(1, first, 1)],
            60 * MINUTE_MS,
        ),
        (
            by_run(1, first, 1),
            by_run(1, first, 1),
            [by_run(1, next, 1), by_run(2, first, 1)],
            2 * MINUTE_MS,
        ),
    ] {
        allows(&asked, 1).await;
        let other_code = Said {
            chain: Chain::whole(Digest::of(b"another soul")),
            ..says.clone()
        };
        for other in others.iter().chain([&other_code]) {
            let decided = clears(sanctum, at, other).await;
            assert_eq!(decided, Ok(wider.clone()), "{other:?}");
        }
        home.clock.advance_ms(good_for - 1);
        assert_eq!(clears(sanctum, at, &says).await, Ok(None));
        assert_eq!(clears(sanctum, at, &says).await, Ok(wider.clone()));

        allows(&asked, 2).await;
        let says = Said {
            asked: says.asked.map(|_| 2),
            ..says
        };
        home.clock.advance_ms(good_for);
        assert_eq!(clears(sanctum, at, &says).await, Ok(wider.clone()));
    }
    // Nor is it said long after, when whoever allowed it has forgotten.
    home.clock.advance_ms(400 * 24 * 60 * MINUTE_MS);
    for says in [by_turn(1, next), by_run(1, first, 2)] {
        assert_eq!(clears(sanctum, at, &says).await, Ok(wider.clone()));
    }
}

/// The commit that takes an answer back is the last of it: neither the card
/// that left it nor any other of that caller's there says the words again.
#[tokio::test]
async fn an_answer_that_is_taken_back_clears_nothing_more() {
    let (home, caller, own, [bea, cy, _]) = studio().await;
    let (sanctum, me) = (&home.sanctum, person_of(&caller));
    let [here, some, there] = [1, 2, 3].map(thread);
    sits(sanctum, here, &[me, bea, cy]).await;
    sits(sanctum, some, &[me, bea]).await;
    sits(sanctum, there, &[me, bea]).await;
    let said = says(me, &[own], WORDS);
    let more = says(me, &[own, ScopeId::Shared(some)], WORDS);
    let of_others = Said {
        chain: Chain::whole(Digest::of(b"another soul")),
        ..said.clone()
    };
    let wider = async |place, said: &Said| {
        let decided = clears(sanctum, (place, me), said).await;
        decided.unwrap()
    };
    let (narrow, wide) = (wider(here, &said).await, wider(here, &more).await);
    let elsewhere = wider(there, &said).await;
    for (number, said, widening, verdict) in [
        (1, &said, &narrow, "allow_always"),
        (2, &more, &wide, "allow_once"),
        (3, &of_others, &narrow, "allow_once"),
        (4, &said, &elsewhere, "allow_once"),
    ] {
        let line = asks(said, number, widening.clone().unwrap());
        let card = asked_card(home.checks(line).await);
        answer(home.says(&caller, card, verdict).await);
    }

    let stands = home.stands(&caller).await;
    let [answered] = stands.as_slice() else {
        panic!("{stands:?}");
    };
    let id = answered["answer"].as_str().unwrap();
    answer(home.forget(&caller, id).await);
    assert_eq!(wider(here, &said).await, narrow);
    assert_eq!(wider(here, &more).await, wide);
    // What other code was allowed, and what was allowed elsewhere, is as it
    // was.
    assert_eq!(wider(here, &of_others).await, None);
    assert_eq!(wider(there, &said).await, None);
}

#[tokio::test]
async fn a_tests_gate_clears_everything_or_refuses_it() {
    let me = people().seated[0];
    let read = [ScopeId::Athanor(athanor_of(me))];
    let (at, said) = ((people().thread, me), says(me, &read, WORDS));
    let allows = AllowGate::default().sanctum(Parts::default());
    assert_eq!(clears(&allows, at, &said).await, Ok(None));
    let why = Refusal::new(Class::Forbidden, prima::Reason::new("as_told"), "No.");
    let refuses = RefuseGate(why.clone()).sanctum(Parts::default());
    assert_eq!(clears(&refuses, at, &said).await, Err(why));
}
