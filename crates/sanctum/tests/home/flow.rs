// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What may be said where others read.

use arca::testkit::seated;
use prima::flow::Widening;
use prima::{Revision, ScopeId, ScopeSet, SharedThreadId};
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
        manifest: Digest::of(b"her Aqua's soul"),
        read_scopes: ScopeSet::from_iter(read.iter().copied()),
        digest: Digest::of(words.as_bytes()),
    }
}

/// The line that asks to say it.
fn asks(said: &Said, number: u64, widening: Widening) -> Line {
    let of_run = matches!(said.by, Actor::Run { .. });
    Line {
        by: said.by,
        fence: said.fence,
        number,
        entry: of_run.then(|| EntryRef::parse(REAGENT).unwrap()),
        manifest: said.manifest,
        digest: said.digest,
        kind: LineKind::Aloud { widening },
        facts: vec![Fact {
            label: "Words".to_owned(),
            value: WORDS.to_owned(),
            untrusted: true,
        }],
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
        })
    });
    decided.await
}

/// A home with Alice in it, and three others it knows, and Alice's own
/// athanor.
async fn studio() -> (Home, Caller, ScopeId, [PersonId; 3]) {
    let home = home();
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
    let facts: Vec<_> = shown
        .facts
        .iter()
        .map(|fact| (&*fact.label, &*fact.value, fact.untrusted))
        .collect();
    assert_eq!(
        facts,
        [
            ("Asked by", "Your Aqua", false),
            ("In", "Studio", true),
            ("Read by", &*readers, false),
            ("Draws on", "Athanor", false),
            ("Draws on", "Studio", true),
            ("Words", WORDS, true),
            (
                "Always allows",
                "What draws on the same, said to the same readers",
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
    assert_eq!(clears(sanctum, at, &said).await, Ok(Some(wider.clone())));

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

/// Whoever is asked reads who hears it by the names everyone here reads: two who
/// are called alike are told apart, and past the first few they are counted. None
/// of it is what is asked: with another name it is the same question.
#[tokio::test]
async fn a_card_names_whoever_reads_what_is_said() {
    let home = home();
    let caller = home.alice().await;
    let (sanctum, me) = (&home.sanctum, person_of(&caller));
    let mut others = Vec::new();
    for (number, name) in [
        (4001, "sam"),
        (4002, "sam"),
        (4003, "kim"),
        (4004, "lou"),
        (4005, "max"),
    ] {
        let person = testing::neighbour(sanctum, number).await;
        testing::comes(sanctum, person).await;
        home.directory
            .names(&format!("neighbour-{number}.dir.test"), name);
        others.push((person, name));
    }
    testing::reads_names(sanctum).await;
    let own = ScopeId::Athanor(athanor_of(me));
    let said = says(me, &[own], WORDS);
    let reads = async |place, number, count: usize| {
        let mut all = vec![me];
        all.extend(others.iter().take(count).map(|(person, _)| *person));
        sits(sanctum, place, &all).await;
        let wider = clears(sanctum, (place, me), &said).await.unwrap().unwrap();
        let card = asked_card(home.checks(asks(&said, number, wider)).await);
        let facts = home.card(&caller, card).await.facts;
        let mut of = facts.into_iter().filter(|fact| fact.label == "Read by");
        let fact = of.next().unwrap();
        assert!(of.next().is_none() && !fact.untrusted);
        (card, fact.value)
    };
    let called = |at: usize| {
        let (person, name) = others[at];
        let id = person.to_string().replace('-', "");
        match name {
            "sam" => format!("@sam (…{})", &id[id.len() - 4..]),
            name => format!("@{name}"),
        }
    };
    let [few, many] = [1, 2].map(thread);
    let (card, named) = reads(few, 1, 2).await;
    let mut both = [called(0), called(1)];
    assert_ne!(both[0], both[1]);
    let mut listed: Vec<_> = named.split(", ").map(str::to_owned).collect();
    assert_eq!(listed.remove(0), "You");
    both.sort();
    listed.sort();
    assert_eq!(listed, both);

    let (_, named) = reads(many, 2, 5).await;
    assert!(
        named.starts_with("You, @") && named.ends_with(" and 2 more"),
        "{named}"
    );
    assert_eq!(named.matches('@').count(), 3);
    for account in ["did:", "per_", "usr_", ".dir.test"] {
        assert!(!named.contains(account), "{named}");
    }

    // One of them goes by another name since, and it is asked under this card.
    home.directory.names("neighbour-4001.dir.test", "ann");
    home.clock.advance_ms(25 * 60 * MINUTE_MS);
    testing::reads_names(sanctum).await;
    let (again, _) = reads(few, 1, 2).await;
    assert_eq!(again, card);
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
        manifest: Digest::of(b"another soul"),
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
    let by_run = |n, fence| Said {
        by: Actor::Run {
            id: RunId::mint(1, [n; 10]),
            principal: me,
        },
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
    for (asked, says, others) in [
        (
            by_turn(1, first),
            by_turn(1, next),
            [by_turn(2, first), by_run(1, first)],
        ),
        (
            by_run(1, first),
            by_run(1, first),
            [by_run(1, next), by_run(2, first)],
        ),
    ] {
        allows(&asked, 1).await;
        let other_code = Said {
            manifest: Digest::of(b"another soul"),
            ..says.clone()
        };
        for other in others.iter().chain([&other_code]) {
            let decided = clears(sanctum, at, other).await;
            assert_eq!(decided, Ok(wider.clone()), "{other:?}");
        }
        home.clock.advance_ms(2 * MINUTE_MS - 1);
        assert_eq!(clears(sanctum, at, &says).await, Ok(None));
        assert_eq!(clears(sanctum, at, &says).await, Ok(wider.clone()));

        allows(&asked, 2).await;
        home.clock.advance_ms(2 * MINUTE_MS);
        assert_eq!(clears(sanctum, at, &says).await, Ok(wider.clone()));
    }
    // Nor is it said long after, when whoever allowed it has forgotten.
    home.clock.advance_ms(400 * 24 * 60 * MINUTE_MS);
    for says in [by_turn(1, next), by_run(1, first)] {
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
        manifest: Digest::of(b"another soul"),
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
