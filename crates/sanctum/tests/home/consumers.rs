// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What Sanctum does about the records it is owed.

use arca::{
    Domain, Migration, OutboxRecord, RecordKind, SearchIndex, Statement, Statements, Table,
};
use prima::teller::SessionOwner;
use prima::{Generation, Revision};
use sanctum::testing::{archive, athanor_kept, entry_changed, sealed, shown_to, work_ended};
use sanctum::{
    ENTRY_ACTIVATED, ENTRY_REMOVED, EntryActivated, EntryRemoved, PROGRAM_SESSION_ENDED,
    ProgramSessionEnded, ProgramVersion, RUN_ENDED, Reader, RunEnded, TURN_ENDED, TurnEnded,
};
use serde::Serialize;

use super::frames::{ARGS, Apps, Pin, apps_of, owes};
use super::*;

/// Whoever owns entries, runs and turns: it keeps nothing, and owes the
/// records they do.
enum Others {}

impl Domain for Others {
    const PREFIX: &'static str = "others_";
    const AFTER: &'static [&'static str] = &["sanctum_"];
    const MIGRATIONS: &'static [Migration] = &[];
    const TABLES: &'static [Table] = &[];
    const SEARCH: &'static [SearchIndex] = &[];
}

impl Statements for Others {
    const ALL: &'static [Statement] = &[];
}

const OTHERS: DomainSpec = DomainSpec::of::<Others>().emitting(&[
    ENTRY_ACTIVATED,
    ENTRY_REMOVED,
    RUN_ENDED,
    PROGRAM_SESSION_ENDED,
    TURN_ENDED,
]);

/// The one tincture and whichever manifest is its active version's.
struct Active(Mutex<Option<Digest>>);

impl EntryFacts for Active {
    fn manifest(
        &self,
        _rows: &AthanorRead<'_, '_>,
        _entry: &EntryRef,
    ) -> Result<Option<Digest>, Refusal> {
        Ok(*self.0.lock().unwrap())
    }

    fn frame(
        &self,
        _rows: &AthanorRead<'_, '_>,
        _entry: &EntryRef,
    ) -> Result<Option<FrameFacts>, Refusal> {
        let active = *self.0.lock().unwrap();
        Ok(active.map(|manifest| FrameFacts {
            manifest,
            invokes: Vec::new(),
            requests: vec![Pin::NAME],
        }))
    }

    /// The thread's page was just copied from the active version.
    fn page(&self, _rows: &SharedTx<'_, '_>) -> Result<Option<FrameFacts>, Refusal> {
        let active = *self.0.lock().unwrap();
        Ok(active.map(|manifest| FrameFacts {
            manifest,
            invokes: Vec::new(),
            requests: Vec::new(),
        }))
    }
}

/// A home that hears what others owe.
fn hearing() -> (Apps, Arc<Active>) {
    let active = Arc::new(Active(Mutex::new(Some(manifest()))));
    let entries = active.clone();
    let apps = apps_of(|parts| {
        let parts = Parts { entries, ..parts };
        LiveGate.sanctum(parts.with_domains(&[OTHERS]))
    });
    (apps, active)
}

/// Owes the `nth` record of `kind`, which says `said`.
async fn owed(home: &Home, me: &Caller, nth: u64, kind: RecordKind, said: impl Serialize) {
    let record = OutboxRecord {
        kind,
        source_id: "of the test".to_owned(),
        source_revision: Revision(nth),
        payload: serde_json::to_value(said).unwrap(),
    };
    owes(home, me, record).await;
}

/// Hands each consumer all it is owed.
async fn heard(home: &Home) {
    while entry_changed(&home.sanctum).await.unwrap() != Delivery::Idle {}
    while work_ended(&home.sanctum).await.unwrap() != Delivery::Idle {}
}

async fn waiting(home: &Home, me: &Caller) -> BTreeSet<CardId> {
    home.waiting(me).await.iter().map(|it| it.card).collect()
}

/// A line of the code whose manifest is `manifest`.
fn of_code(me: &Caller, number: u64, host: &str, manifest: Digest) -> Line {
    let line = http(RunId::mint(1, [1; 10]), person_of(me), number, "");
    Line {
        manifest,
        kind: LineKind::Http {
            host: host.to_owned(),
        },
        ..line
    }
}

async fn allowed(home: &Home, line: Line) -> bool {
    matches!(home.checks(line).await, Checked::Allowed(_))
}

#[tokio::test]
async fn code_that_is_no_longer_active_keeps_no_answer_and_asks_nothing() {
    let entry = EntryRef::parse(TINCTURE).unwrap();
    let other = Digest::of(b"another entry's manifest");
    let next = Digest::of(b"the next version's");
    let (apps, active) = hearing();
    let home = &apps.home;
    let me = home.alice().await;
    let (mut number, mut nth) = (0, 0);
    // The version there is is replaced, and the next one is removed.
    for (removed, now) in [(false, manifest()), (true, next)] {
        let other = Digest::of(format!("{other}, {now}").as_bytes());
        // The old code and another entry's each have an answer for good, a
        // card that waits and one that was left.
        let (mut of_old, mut of_other) = (BTreeSet::new(), BTreeSet::new());
        let before = waiting(home, &me).await;
        for (code, cards) in [(now, &mut of_old), (other, &mut of_other)] {
            for (host, then) in [
                ("always.example", "allow"),
                ("open.example", ""),
                ("left.example", "leave"),
            ] {
                number += 1;
                let card = asked_card(home.checks(of_code(&me, number, host, code)).await);
                if then == "allow" {
                    answer(home.says(&me, card, "allow_always").await);
                    continue;
                }
                cards.insert(card);
                if then == "leave" {
                    let given = home.sanctum.cards();
                    let left = move |tx: &arca::WriteTx<'_>| given.leave(tx, card);
                    let store = home.sanctum.store();
                    store.write(Lane::Normal, left).await.unwrap();
                }
            }
        }
        let frame = apps.showing(&me, now).await;
        // A shared thread's page is that thread's, whatever becomes of what
        // it was copied from.
        let thread = SharedThreadId::mint(nth, [9; 10]);
        testing::seat(&home.sanctum, thread, person_of(&me)).await;
        let of_thread = apps.at_page(&me, thread, now).await;
        of_old.insert(apps.asks(&me, frame, Pin::NAME, ARGS).await.unwrap());
        of_other.extend(before);
        let all: BTreeSet<_> = of_old.union(&of_other).copied().collect();
        assert_eq!(waiting(home, &me).await, all);

        // A record of what is active all the same takes nothing away.
        let replaced = EntryActivated {
            entry: entry.clone(),
            manifest: next,
            replaced: Some(now),
        };
        nth += 1;
        owed(home, &me, nth, ENTRY_ACTIVATED, &replaced).await;
        heard(home).await;
        assert_eq!(waiting(home, &me).await, all);
        number += 1;
        assert!(allowed(home, of_code(&me, number, "always.example", now)).await);
        assert!(apps.enters(frame).await.is_ok());

        nth += 1;
        if removed {
            *active.0.lock().unwrap() = None;
            let gone = EntryRemoved {
                entry: entry.unversioned(),
                manifests: vec![manifest(), next],
            };
            owed(home, &me, nth, ENTRY_REMOVED, &gone).await;
        } else {
            *active.0.lock().unwrap() = Some(next);
            owed(home, &me, nth, ENTRY_ACTIVATED, &replaced).await;
        }
        heard(home).await;
        assert_eq!(waiting(home, &me).await, of_other, "removed: {removed}");
        assert!(apps.enters(frame).await.is_err());
        assert!(apps.enters(of_thread).await.is_ok());
        // It asks anew, and nobody else does.
        number += 2;
        let anew = of_code(&me, number - 1, "always.example", now);
        let card = asked_card(home.checks(anew).await);
        answer(home.says(&me, card, "deny").await);
        assert!(allowed(home, of_code(&me, number, "always.example", other)).await);
    }
}

#[tokio::test]
async fn an_entry_of_an_archived_athanor_is_cleaned_up_all_the_same() {
    let (apps, _) = hearing();
    let home = &apps.home;
    let me = home.alice().await;
    let card = home.checks(of_code(&me, 1, "open.example", manifest()));
    asked_card(card.await);
    let gone = EntryRemoved {
        entry: EntryRef::parse(TINCTURE).unwrap(),
        manifests: vec![manifest()],
    };
    owed(home, &me, 1, ENTRY_REMOVED, &gone).await;
    let before = home.owed();
    archive(&home.sanctum, person_of(&me)).await;
    heard(home).await;
    assert_eq!(home.owed(), before + 1);
}

#[tokio::test]
async fn work_that_ended_asks_nothing_more_but_what_was_left_for_its_person() {
    let (apps, _) = hearing();
    let home = &apps.home;
    let me = home.alice().await;
    let (run, other) = (RunId::mint(1, [1; 10]), RunId::mint(1, [2; 10]));
    let turn = TurnId::mint(1, [1; 10]);
    let person = person_of(&me);
    let asks = |by: Actor, number: u64| Line {
        by,
        ..http(run, person, number, "the reagent")
    };
    let by_run = |id| Actor::Run {
        id,
        principal: person,
    };
    let by_turn = Actor::Turn { id: turn, person };
    let mut cards = Vec::new();
    for (by, number) in [
        (by_run(run), 1),
        (by_run(run), 2),
        (by_run(other), 1),
        (by_turn, 1),
        (by_turn, 2),
    ] {
        cards.push(asked_card(home.checks(asks(by, number)).await));
    }
    let [open, left, others, of_turn, left_of_turn] = cards[..] else {
        panic!("five cards")
    };
    for card in [left, left_of_turn] {
        let given = home.sanctum.cards();
        let leaves = move |tx: &arca::WriteTx<'_>| given.leave(tx, card);
        let store = home.sanctum.store();
        store.write(Lane::Normal, leaves).await.unwrap();
    }

    owed(home, &me, 1, RUN_ENDED, RunEnded { run }).await;
    heard(home).await;
    let still = BTreeSet::from([left, others, of_turn, left_of_turn]);
    assert_eq!(waiting(home, &me).await, still, "{open} ended with its run");
    owed(home, &me, 1, TURN_ENDED, TurnEnded { turn }).await;
    let ended = ProgramSessionEnded {
        session: "its owner's".to_owned(),
        over: None,
    };
    owed(home, &me, 1, PROGRAM_SESSION_ENDED, ended).await;
    heard(home).await;
    let still = BTreeSet::from([left, others, left_of_turn]);
    assert_eq!(waiting(home, &me).await, still);
}

#[tokio::test]
async fn a_replaced_credential_goes_with_the_last_that_read_it() {
    let (apps, _) = hearing();
    let home = &apps.home;
    let me = home.alice().await;
    let person = person_of(&me);
    let entry = EntryId::parse(KEY).unwrap();
    let run = RunId::mint(1, [1; 10]);
    let athanor = athanor_kept(&home.sanctum, person).await;
    let of_run = |attempt| Reader::Attempt {
        run,
        attempt: Generation::new(attempt).unwrap(),
    };
    // One version of a program, as two openings of the home had it at two
    // starts of its service.
    let of_program = |server: &str, epoch, generation| {
        Reader::Session(SessionOwner {
            athanor,
            server: server.to_owned(),
            generation,
            epoch,
            boot: format!("bb_{generation}"),
        })
    };
    let version = [1, 2].map(|generation| of_program("mcp_1", 3, generation));
    // Another version, and another program whose name begins the same.
    let beside = [of_program("mcp_1", 33, 1), of_program("mcp_12", 3, 1)];
    let [first, second] = version;
    for (revision, readers) in [
        (1, vec![of_run(1), first]),
        (2, vec![of_run(2), second]),
        (3, vec![of_run(3)]),
        (4, beside.to_vec()),
    ] {
        home.stores(&me, a_key("OpenAI", "api_key", KEY, revision))
            .await;
        for reader in readers {
            shown_to(&home.sanctum, person, &reader, (entry, revision)).await;
        }
    }
    let all = [1, 2, 3, 4].map(|revision| (entry, revision));
    assert_eq!(sealed(&home.sanctum, person).await.0, all);

    owed(home, &me, 1, RUN_ENDED, RunEnded { run }).await;
    heard(home).await;
    // The first two are still read by the program, and the last is the one
    // there is.
    let kept = [1, 2, 4].map(|revision| (entry, revision));
    let (still, readers) = sealed(&home.sanctum, person).await;
    assert_eq!((still, readers.len()), (kept.to_vec(), 4));

    // One session of the version ends while another goes on, which reads
    // what they were both shown.
    let ended = |over| ProgramSessionEnded {
        session: "its owner's".to_owned(),
        over,
    };
    owed(home, &me, 1, PROGRAM_SESSION_ENDED, ended(None)).await;
    heard(home).await;
    assert_eq!(sealed(&home.sanctum, person).await.0, kept);

    // With the last of them the version is over, wherever it ran.
    let over = ProgramVersion {
        server: "mcp_1".to_owned(),
        epoch: 3,
    };
    owed(home, &me, 2, PROGRAM_SESSION_ENDED, ended(Some(over))).await;
    heard(home).await;
    let (still, readers) = sealed(&home.sanctum, person).await;
    assert_eq!((still, readers.len()), (vec![(entry, 4)], 2));
}
