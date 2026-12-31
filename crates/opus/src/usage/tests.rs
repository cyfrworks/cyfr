// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a home keeps of its Locus's counters, where a test stands between the
//! two halves of a poll or looks at rows nobody is told of.

use std::sync::Arc;

use arca::testkit::{Clock, athanor, clock, delivered, opening_in, opening_with_domains};
use arca::{OutboxRecord, PurgeCap, Store};
use compendium::Compendium;
use compendium::testkit::FakeBuilds;
use prima::{HomeId, Revision, SharedThreadId};
use sanctum::testing::{AllowGate, Inline, NoQuota, Outside, Parts, athanor_of, people};

use super::*;
use crate::core::usage::Counter;
use crate::loci::rows::is_on;
use crate::purge;
use crate::testkit::Scripted;
use crate::testkit::locus::pool::uses;
use crate::triggers::tests::Folder;

const DOMAINS: [arca::DomainSpec; 3] = [sanctum::DOMAIN, compendium::DOMAIN, crate::DOMAIN];
const RUNTIME: Role = Role::Runtime;

/// The athanors of the first people of a test's home.
pub(crate) fn athanors() -> [AthanorId; 3] {
    people().seated.map(athanor_of)
}

/// One of them, and its person.
fn whose(athanor: AthanorId) -> (AthanorId, PersonId) {
    let found = people().seated.into_iter();
    let person = { found }.find(|it| athanor_of(*it) == athanor);
    (athanor, person.expect("it is one of theirs"))
}

/// An Opus of a home that has them.
struct Opened {
    opus: Arc<Opus>,
    clock: Clock,
    tasks: Arc<Inline>,
}

async fn opened() -> Opened {
    let (clock, tasks) = (clock(), Arc::new(Inline::default()));
    let parts = Parts {
        clock: clock.clone(),
        tasks: tasks.clone(),
        ..Parts::default()
    };
    let parts = parts.with_domains(&DOMAINS[1..]);
    let sanctum = Arc::new(AllowGate::default().sanctum(parts));
    let (builds, quota) = (Arc::new(FakeBuilds::default()), Arc::new(NoQuota));
    let compendium = Compendium::new(
        sanctum.clone(),
        builds,
        Arc::new(Outside::default()),
        quota,
        Vec::new(),
    );
    let opus = Scripted::default().opus(sanctum, Arc::new(compendium));
    has_them(opus.sanctum.store()).await;
    Opened {
        opus: Arc::new(opus),
        clock,
        tasks,
    }
}

async fn has_them(store: &Store) {
    let written = store.write(Lane::Normal, |tx| {
        let home = tx.home();
        let mut people = people().seated.into_iter();
        people.try_for_each(|it| counts(&home, athanor_of(it), it))
    });
    written.await.unwrap();
}

/// A counter of so many megabytes for a second.
fn counter(home: HomeId, rev: u64, of: AthanorId, day: u64, amount: u64) -> Counter {
    Counter {
        rev,
        day: day as i64,
        athanor: Some(format!("{home}/{of}")),
        kind: HolderKind::Run,
        subject: None,
        mib_ms: amount * 1_000,
    }
}

fn page(boot: &str, counters: Vec<Counter>) -> Option<Report> {
    Some(Report {
        boot: boot.to_owned(),
        counters,
        more: false,
    })
}

fn at(boot: &str, seen: u64) -> Place {
    Place {
        boot: boot.to_owned(),
        seen,
    }
}

/// What each athanor of the home used on any day, by its amounts.
pub(crate) async fn used(store: &Store) -> [Vec<u64>; 3] {
    let every = Days {
        first: 0,
        last: u64::MAX,
    };
    let read = store.read(move |tx| {
        let of = |id| {
            let took = of_one(&tx.athanor(&athanor(tx, id)), every)?;
            Ok(took.into_iter().map(|took| took.amount).collect())
        };
        let [one, two, three] = athanors().map(of);
        Ok::<_, StoreError>([one?, two?, three?])
    });
    read.await.unwrap()
}

/// Both ask from the same place, and the page of whoever is second to write
/// it down is not written: not when it says the same, and not when it is an
/// older one that says less.
#[tokio::test]
async fn of_two_polls_that_overlap_one_is_written_down() {
    let home = opened().await;
    let (usage, store) = (home.opus.usage(), home.opus.sanctum.store());
    let (this, day) = (store.home(), day_at(home.clock.now().0));
    let [me, ..] = athanors();
    let one = |rev, amount| vec![counter(this, rev, me, day, amount)];
    let keep = async |asked: Option<Place>, report: Option<Report>| {
        usage.keep(RUNTIME, asked, report.unwrap()).await.unwrap()
    };
    let went = |seen| {
        Some(Went {
            place: at("a", seen),
            more: false,
        })
    };
    // The first page there is, by both.
    assert_eq!(keep(None, page("a", one(2, 7))).await, went(2));
    assert_eq!(keep(None, page("a", one(2, 7))).await, None);
    assert_eq!(used(store).await[0], [7]);
    // The slower of two that go on from it has the older page.
    let from = Some(at("a", 2));
    assert_eq!(keep(from.clone(), page("a", one(9, 20))).await, went(9));
    assert_eq!(keep(from, page("a", one(5, 11))).await, None);
    assert_eq!(used(store).await[0], [20]);
    assert_eq!(usage.place(RUNTIME).await.unwrap(), Some(at("a", 9)));
    // Each role is read by itself.
    assert_eq!(usage.place(Role::Builds).await.unwrap(), None);
}

/// A counter goes only up while what counts it goes on, and one of a new
/// start is counted beside it.
#[tokio::test]
async fn a_counter_read_again_is_counted_once_and_one_that_begins_again_is_added() {
    let home = opened().await;
    let (usage, store) = (home.opus.usage(), home.opus.sanctum.store());
    let (this, day) = (store.home(), day_at(home.clock.now().0));
    let [me, ..] = athanors();
    for (asked, boot, rev, amount, all) in [
        (None, "a", 1, 10, vec![10]),
        (Some(at("a", 1)), "a", 2, 25, vec![25]),
        // It says less than it did, which no counter does.
        (Some(at("a", 2)), "a", 3, 4, vec![25]),
        // The start after: this page may leave some of it out.
        (Some(at("a", 3)), "b", 4, 9, vec![25]),
        (Some(at("b", 0)), "b", 4, 9, vec![34]),
    ] {
        let report = page(boot, vec![counter(this, rev, me, day, amount)]).unwrap();
        let went = usage.keep(RUNTIME, asked, report).await.unwrap();
        assert!(went.is_some());
        assert_eq!(used(store).await[0], all, "{boot} {rev}");
    }
}

/// What leads no further is not asked again at once, whatever it says.
#[tokio::test]
async fn a_page_that_goes_nowhere_ends_the_turn() {
    let home = opened().await;
    let usage = home.opus.usage();
    let says_more = |counters| Report {
        boot: "a".to_owned(),
        counters,
        more: true,
    };
    let (this, day) = (home.opus.sanctum.store().home(), day_at(home.clock.now().0));
    let one = vec![counter(this, 3, athanors()[0], day, 1)];
    let first = usage.keep(RUNTIME, None, says_more(one.clone())).await;
    assert!(first.unwrap().unwrap().more);
    for counters in [Vec::new(), one] {
        let again = usage.keep(RUNTIME, Some(at("a", 3)), says_more(counters));
        assert!(!again.await.unwrap().unwrap().more);
    }
}

/// A Locus that names ever more counters fills no disk: a day has as many
/// rows of a role as what counts there has counters, and each still goes up.
#[tokio::test]
async fn a_day_has_no_more_rows_of_a_role_than_it_has_counters() {
    let home = opened().await;
    let store = home.opus.sanctum.store();
    let of = |subject: &str, amount| Use {
        athanor: athanors()[0],
        day: 7,
        kind: HolderKind::Program,
        subject: subject.to_owned(),
        amount,
    };
    let uses = [of("one", 1), of("two", 2), of("one", 5)];
    let written = store.write(Lane::Normal, move |tx| {
        let home = tx.home();
        let mut counting = Counting {
            of: &Role::Backends.into(),
            boot: "a",
            heard: BTreeMap::new(),
            held: BTreeMap::from([(7, MAX_COUNTERS - 1)]),
        };
        uses.iter()
            .try_for_each(|used| counting.count(&home, used))?;
        Ok::<_, StoreError>(counting.held)
    });
    assert_eq!(written.await.unwrap(), BTreeMap::from([(7, MAX_COUNTERS)]));
    assert_eq!(used(store).await[0], [5]);
}

/// An athanor that is erased leaves nothing in any table of its use, and what
/// is counted of it afterwards is not kept either. The others keep theirs.
#[tokio::test]
async fn an_erased_athanor_leaves_nothing_of_its_use() {
    let clock = clock();
    let opening = opening_with_domains(&clock, &DOMAINS);
    let (store, cap) = (opening.store, Arc::new(opening.cap));
    has_them(&store).await;
    let [gone, stays, _] = athanors();
    let day = day_at(clock.now().0);
    let counted = async |of: AthanorId| {
        for work in [(HolderKind::Run, ""), (HolderKind::Program, "mcp_1")] {
            uses(&store, whose(of), day, work, 3).await.unwrap();
        }
    };
    for of in [gone, stays] {
        counted(of).await;
    }
    let read = store.write(Lane::Normal, |tx| read_to(&tx.home(), RUNTIME, &at("a", 4)));
    read.await.unwrap();
    assert_eq!(used(&store).await, [vec![3, 3], vec![3, 3], vec![]]);
    let scope = ScopeId::Athanor(gone);
    let erased = store.write(Lane::Normal, move |tx| {
        purge::batch(tx, &PurgeCap::mint(&cap, tx, scope), 500)
    });
    assert_eq!(erased.await.unwrap(), Reaction::Done);
    // What counts there has it for a while yet.
    let late = store.write(Lane::Normal, move |tx| {
        let used = Use {
            athanor: gone,
            day,
            kind: HolderKind::Run,
            subject: String::new(),
            amount: 9,
        };
        writes(&tx.home(), RUNTIME, "a", [used])
    });
    late.await.unwrap();
    assert_eq!(used(&store).await, [vec![], vec![3, 3], vec![]]);
    let left = store.read(move |tx| {
        let home = tx.home::<OpusTables>();
        let (stays, gone) = (stays.to_string(), gone.to_string());
        let all = [
            ("athanor_id", Value::Text(&stays)),
            ("first", stored(0)),
            ("last", stored(u64::MAX)),
        ];
        let of_others: Vec<Together> = home.many(USE_OF_OTHERS, all)?;
        let known: Option<Count> = home.one(HAS_ATHANOR, [("athanor_id", Value::Text(&gone))])?;
        let role = [("role", Value::Text(RUNTIME.name()))];
        let read: Option<Place> = home.one(READ_TO, role)?;
        let known = known.map(|known| known.0);
        Ok::<_, StoreError>((of_others.len(), known, read.is_some()))
    });
    // Of anyone but who stays there is no counter left, and how far the role
    // was read is nobody's.
    assert_eq!(left.await.unwrap(), (0, Some(0), true));
}

/// The record of an athanor says it is there to be counted, and one of a
/// thread says nothing of anyone. Nothing is written down of an athanor that is
/// gone by then, or never was.
#[tokio::test]
async fn an_athanor_is_counted_from_when_it_is_made() {
    let home = crate::files::home::live_home().await;
    let (sanctum, store) = (home.opus.sanctum.clone(), home.opus.sanctum.store());
    let [made, other, _] = athanors();
    let gone = athanor_of(PersonId::mint(9, [9; 10]));
    let thread = SharedThreadId::mint(1, [1; 10]);
    let record = || OutboxRecord {
        kind: ATHANOR_MADE,
        source_id: String::new(),
        source_revision: Revision(1),
        payload: serde_json::to_value(AthanorMade {
            person: people().seated[0],
        })
        .unwrap(),
    };
    let found = store.write(Lane::Normal, move |tx| {
        for of in [
            // It is told again when its place was not written down.
            Some(ScopeId::Athanor(made)),
            Some(ScopeId::Athanor(made)),
            Some(ScopeId::Athanor(gone)),
            Some(ScopeId::Shared(thread)),
            None,
        ] {
            let done = Counted(sanctum.clone()).react(tx, &delivered(tx, of, record()))?;
            assert_eq!(done, Reaction::Done);
        }
        let home = tx.home();
        Ok::<_, Refusal>([has(&home, made)?, has(&home, other)?, has(&home, gone)?])
    });
    assert_eq!(found.await.unwrap(), [true, false, false]);
}

/// The work Opus starts lets go of old days as it begins and as each day
/// does, and ends when it is told to.
#[tokio::test(start_paused = true)]
async fn a_day_goes_once_it_was_kept_long_enough() {
    let home = opened().await;
    let (usage, store) = (home.opus.usage(), home.opus.sanctum.store());
    let this = store.home();
    let today = day_at(home.clock.now().0);
    let first = Days::kept(today).first;
    let days = [first - 1, first, first + 1, today, today + 1, today + 2];
    let counters = (1..).zip(days);
    let counters = counters.map(|(rev, day)| counter(this, rev, athanors()[0], day, rev));
    let kept = usage.keep(RUNTIME, None, page("a", counters.collect()).unwrap());
    kept.await.unwrap();
    // A day past either end was never kept.
    assert_eq!(used(store).await[0], [5, 4, 3, 2]);

    home.opus.start();
    let (stop, work) = home.tasks.take("opus.usage_reports").unwrap();
    let mut work = std::pin::pin!(work);
    let mut rounds = async |rounds: u32| {
        let waited = tokio::time::timeout(POLL_EVERY * rounds, &mut work).await;
        assert!(waited.is_err(), "it goes on until it is told to stop");
    };
    rounds(2).await;
    assert_eq!(used(store).await[0], [5, 4, 3, 2]);
    home.clock.advance_ms(24 * 60 * 60 * 1_000);
    rounds(2).await;
    assert_eq!(used(store).await[0], [5, 4, 3]);
    stop.cancel();
    assert_eq!(work.await, Exit::Done);
}

/// A day that had more counters than go in one commit goes whole.
#[tokio::test]
async fn however_much_was_counted_goes_with_its_day() {
    let home = opened().await;
    let (usage, store) = (home.opus.usage(), home.opus.sanctum.store());
    let today = day_at(home.clock.now().0);
    let first = Days::kept(today).first;
    let written = store.write(Lane::Normal, move |tx| {
        let (rows, athanor) = (tx.home::<OpusTables>(), athanors()[0].to_string());
        let old = (0..=SWEPT).map(|n| (first - 1, n));
        for (day, boot) in old.chain([(first, 0)]) {
            let boot = boot.to_string();
            let row = [
                ("athanor_id", Value::Text(&athanor)),
                ("day", stored(day)),
                ("role", Value::Text(RUNTIME.name())),
                ("boot", Value::Text(&boot)),
                ("kind", Value::Text(HolderKind::Run.name())),
                ("subject", Value::Text("")),
                ("amount", stored(1)),
            ];
            rows.run(ADD_USE, row)?;
        }
        Ok::<_, StoreError>(())
    });
    written.await.unwrap();
    assert_eq!(used(store).await[0], [1, SWEPT + 1]);
    usage.sweep(today).await.unwrap();
    assert_eq!(used(store).await[0], [1]);
}

/// A program is told by the name its own person gave it, for as long as they
/// have it, and never by another's of the same id.
#[tokio::test]
async fn a_program_s_name_is_read_from_its_person_s_own_row() {
    let folder = Folder::new();
    let clock = clock();
    let day = day_at(clock.now().0);
    let [me, other, _] = athanors();
    let home = opening_in(&folder.0, None, &DOMAINS, &clock).unwrap();
    for (of, subject, amount) in [
        (me, "mcp_1", 7),
        (me, "mcp_2", 5),
        (me, "mcp_3", 4),
        (other, "mcp_1", 2),
        (other, "mcp_2", 1),
    ] {
        let work = (HolderKind::Program, subject);
        uses(&home.store, whose(of), day, work, amount)
            .await
            .unwrap();
    }
    for (of, name, server) in [(me, "claude", "mcp_1"), (other, "theirs", "mcp_2")] {
        let row = format!(
            "INSERT INTO opus_programs (athanor_id, name, server_id, way, definition, revision, epoch, \
             faults, faulted_at, fault_no) \
             VALUES ('{of}', '{name}', '{server}', 'mcp', '{{}}', 1, 1, 0, 0, 0)"
        );
        arca::testkit::by_hand(&folder.0, &row);
    }
    let read = home.store.read(move |tx| {
        let told = |of| {
            let took = of_one(&tx.athanor(&athanor(tx, of)), Days::upto(day, 1))?;
            let took = took.into_iter().map(|took| (took.program, took.amount));
            Ok::<_, StoreError>(took.collect::<Vec<_>>())
        };
        Ok::<_, StoreError>((told(me)?, told(other)?))
    });
    let named = |name: &str, amount| (Some(name.to_owned()), amount);
    // What is no program of theirs is told together, with no name.
    let (mine, theirs) = read.await.unwrap();
    assert_eq!(mine, [(None, 9), named("claude", 7)]);
    assert_eq!(theirs, [(None, 2), named("theirs", 1)]);
    drop(home);
}

/// Two nodes that call their starts by one name have rows of their own, each of
/// whom it has: one raises nothing of the other's, and takes no room of its day
/// however much it says.
#[tokio::test]
async fn what_a_node_counted_is_its_own() {
    let home = opened().await;
    let store = home.opus.sanctum.store();
    let [mine, theirs, _] = athanors();
    let day = day_at(home.clock.now().0);
    let of = move |athanor, subject: String, amount| Use {
        athanor,
        day,
        kind: HolderKind::Program,
        subject,
        amount,
    };
    let written = store.write(Lane::Normal, move |tx| {
        let home = tx.home::<OpusTables>();
        assert!(is_on(&home, mine, "one")? && is_on(&home, theirs, "two")?);
        let [one, two] = ["one", "two"].map(|node| Told::at(Some(node), Role::Backends));
        writes(&home, one.clone(), "a", [of(mine, String::new(), 5)])?;
        // It says more than a day may have, and something of who is at the first.
        let much = (0..MAX_COUNTERS + 9).map(|nth| of(theirs, format!("s{nth}"), 1));
        writes(&home, two.clone(), "a", much)?;
        writes(&home, two, "a", [of(mine, String::new(), 9)])?;
        writes(&home, one, "a", [of(mine, "later".to_owned(), 7)])
    });
    written.await.unwrap();
    let [mine, theirs, nobody] = used(store).await;
    assert_eq!(
        (mine, theirs, nobody),
        (vec![12], vec![MAX_COUNTERS], vec![])
    );
}
