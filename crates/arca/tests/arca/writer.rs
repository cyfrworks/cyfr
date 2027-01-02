// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Transactions: what one leaves behind, and what it sees of others.

use std::sync::{Arc, Mutex, mpsc};
use std::time::{Duration, Instant};

use super::*;

/// Runs `f` on one athanor's rows, as one transaction.
async fn on_mine<T: Send + 'static>(
    store: &Store,
    f: impl for<'t, 'x> FnOnce(&arca::AthanorTx<'t, 'x>) -> Result<T, StoreError> + Send + 'static,
) -> Result<T, StoreError> {
    let athanor = ids().0;
    let done = store.write(Lane::Normal, move |tx| {
        f(&tx.athanor(&testkit::athanor(tx, athanor)))
    });
    done.await
}

async fn seen(store: &Store) -> Result<Vec<i64>, StoreError> {
    let athanor = ids().0;
    let read = store.read(move |tx| notes(&tx.athanor(&testkit::athanor(tx, athanor))));
    read.await
}

#[tokio::test]
async fn a_transaction_stays_whole_or_not_at_all() {
    let store = home(&testkit::clock()).await.store;
    let failed = on_mine(&store, |mine| {
        add(mine, 1, "a")?;
        Err::<(), _>(StoreError::Unavailable)
    });
    assert_eq!(failed.await, Err(StoreError::Unavailable));
    let panicked = on_mine(&store, |mine| {
        add(mine, 2, "b")?;
        if notes(mine)? == [2] {
            panic!("half way");
        }
        Ok(())
    });
    assert_eq!(panicked.await, Err(StoreError::Internal));
    assert_eq!(seen(&store).await, Ok(vec![]));
    // The writer goes on.
    assert_eq!(on_mine(&store, |mine| add(mine, 3, "c")).await, Ok(()));
    assert_eq!(seen(&store).await, Ok(vec![3]));
}

enum Endless {}
impl Domain for Endless {
    const PREFIX: &'static str = "endless_";
    const AFTER: &'static [&'static str] = &[];
    const MIGRATIONS: &'static [Migration] = &[Migration {
        name: "0001_rows",
        sql: "CREATE TABLE endless_rows (n INTEGER NOT NULL PRIMARY KEY) STRICT",
    }];
    const TABLES: &'static [Table] = &[Table {
        name: "endless_rows",
        scope: TableScope::Home,
    }];
    const SEARCH: &'static [arca::SearchIndex] = &[];
}
arca::statements! { Endless;
    ALL = query "WITH RECURSIVE e (i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM e)
        SELECT count(*) AS n FROM e";
    GROW = insert endless_rows (n);
    SPIN = update endless_rows
        set "n = (WITH RECURSIVE e (i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM e) SELECT max(i) FROM e)"
        where "n = :n";
    ROWS = query "SELECT count(*) AS n FROM endless_rows";
    COUNTS = query "WITH RECURSIVE e (i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM e WHERE i < 5000)
        SELECT count(*) AS n FROM e";
}
const ENDLESS: &[DomainSpec] = &[DomainSpec::of::<Endless>()];

/// The one test that waits. A transaction has a quarter of a second: a
/// statement of it that still runs then is stopped, unless it says that its
/// statements need longer. One that comes to its end later than that is
/// written all the same, and none that takes longer than two seconds is.
#[tokio::test]
async fn a_transaction_that_runs_too_long_is_stopped_and_undone() {
    let folder = Folder::new();
    let opening = Store::open(&folder, prima::HomeId::mint([1; 10]), None, ENDLESS, None)
        .await
        .unwrap();
    let store = opening.store;
    let one = [("n", Value::Integer(1))];
    let grow = move |n| [("n", Value::Integer(n))];
    // SQLite ends the transaction of a write it stopped. One that goes on
    // as if it had not been writes nothing, and does not commit.
    let spun = store.write(Lane::Normal, move |tx| {
        let rows = tx.home::<Endless>();
        rows.run(GROW, one)?;
        assert_eq!(rows.run(SPIN, one), Err(StoreError::Timeout));
        assert_eq!(rows.run(GROW, grow(2)), Err(StoreError::Timeout));
        Ok::<_, StoreError>(())
    });
    assert_eq!(spun.await, Err(StoreError::Timeout));
    let began = Instant::now();
    let read = store.read(|tx| tx.home::<Endless>().one::<Num>(ALL, ()));
    assert_eq!(read.await, Err(StoreError::Timeout));
    assert!(began.elapsed() < Duration::from_secs(10));
    // Nor does one that asks for a little at a time, over and over: it has
    // until the two seconds, and begins no statement after them.
    let many = store.write(Lane::Normal, |tx| {
        let rows = tx.home::<Endless>();
        for n in 1.. {
            rows.run(GROW, [("n", Value::Integer(n))])?;
        }
        Ok::<_, StoreError>(())
    });
    assert_eq!(soon(many).await, Err(StoreError::Timeout));
    // One whose statement needs longer says so and has it, and none has
    // longer than two seconds.
    let spins = |budget| {
        let began = Instant::now();
        let all = |tx: &WriteTx<'_>| tx.home::<Endless>().one::<Num>(ALL, ());
        let stopped = store.write_within(Lane::Normal, budget, all);
        async move { (soon(stopped).await, began.elapsed()) }
    };
    let (stopped, took) = spins(Duration::from_secs(1)).await;
    assert_eq!(stopped, Err(StoreError::Timeout));
    assert!(took >= Duration::from_secs(1), "{took:?}");
    let (stopped, took) = spins(Duration::from_secs(3_600)).await;
    assert_eq!(stopped, Err(StoreError::Timeout));
    assert!(took >= Duration::from_secs(2), "{took:?}");
    // SQLite sees nothing of the time between two statements. One that is
    // at its end by the two seconds is what it says, in time or late:
    // nothing is gained by undoing what is done.
    const GREW: Head = Head::new("endless.grew");
    let heard = store.signal(GREW);
    let told = Arc::new(Mutex::new(0));
    let slow = |n: i64, waits: Duration, says: Result<(), StoreError>| {
        let tells = told.clone();
        store.write(Lane::Normal, move |tx| {
            let rows = tx.home::<Endless>();
            rows.run(GROW, grow(n))?;
            rows.signal(GREW);
            tx.after_commit(move || *tells.lock().unwrap() += 1);
            std::thread::sleep(waits);
            says
        })
    };
    let left = || store.read(|tx| tx.home::<Endless>().one(ROWS, ()));
    let (late, failed) = (Duration::from_millis(260), Err(StoreError::Unavailable));
    assert_eq!(slow(1, late, failed.clone()).await, failed);
    assert_eq!((*heard.borrow(), *told.lock().unwrap()), (0, 0));
    assert_eq!(slow(1, late, Ok(())).await, Ok(()));
    assert_eq!((left().await, *heard.borrow()), (Ok(Some(Num(1))), 1));
    assert_eq!(*told.lock().unwrap(), 1);
    // The control: the same in time.
    assert_eq!(slow(2, Duration::ZERO, failed.clone()).await, failed);
    assert_eq!(slow(2, Duration::ZERO, Ok(())).await, Ok(()));
    assert_eq!((left().await, *heard.borrow()), (Ok(Some(Num(2))), 2));
    assert_eq!(*told.lock().unwrap(), 2);
    // One that is not at its end by then is undone, whatever it says, and
    // begins no statement after it.
    let over = Duration::from_millis(2_050);
    assert_eq!(slow(3, over, Ok(())).await, Err(StoreError::Timeout));
    let goes_on = store.write(Lane::Normal, move |tx| {
        let rows = tx.home::<Endless>();
        rows.run(GROW, grow(3))?;
        std::thread::sleep(over);
        assert_eq!(rows.run(GROW, grow(4)), Err(StoreError::Timeout));
        Ok::<_, StoreError>(())
    });
    assert_eq!(goes_on.await, Err(StoreError::Timeout));
    assert_eq!((left().await, *heard.borrow()), (Ok(Some(Num(2))), 2));
    assert_eq!(*told.lock().unwrap(), 2);
    opening.lease.release().await.unwrap();
}

/// A statement has its time from when it begins itself. SQLite looks at the
/// clock in one of many steps: late in a transaction that one is not stopped
/// for the time that passed before it. One that does not end is stopped a
/// quarter second after it began, and none goes on past the two seconds the
/// transaction has.
#[tokio::test]
async fn a_statement_has_its_own_time_within_the_transactions() {
    let store = timed();
    // Many steps, later than the transaction's quarter second, and later
    // than the second another asked for.
    let counted = Ok(Some(Num(5_000)));
    assert_eq!(asks_after(&store, (1, 300), COUNTS, None).await.0, counted);
    let late = asks_after(&store, (2, 1_100), COUNTS, Some(1_000)).await;
    assert_eq!(late.0, counted);
    let rows = store.read(|tx| tx.home::<Endless>().one(ROWS, ()));
    assert_eq!(rows.await, Ok(Some(Num(2))));
    // One that does not end is stopped a quarter second after it began.
    let (stopped, took) = asks_after(&store, (3, 300), ALL, None).await;
    assert_eq!(stopped, Err(StoreError::Timeout));
    assert!(took >= Duration::from_millis(550), "{took:?}");
    // It has no more than the transaction has left: two seconds of its own
    // would end it a second later than this.
    let (stopped, took) = asks_after(&store, (3, 1_000), ALL, Some(2_000)).await;
    assert_eq!(stopped, Err(StoreError::Timeout));
    let (least, most) = (Duration::from_secs(2), Duration::from_millis(2_900));
    assert!(least <= took && took < most, "{took:?}");
}

/// Adds the row `n`, waits, and asks `statement`, in one transaction whose
/// statements have `has`, or a quarter second. It says what that came to,
/// and how long it took.
async fn asks_after(
    store: &Store,
    (n, waits): (i64, u64),
    statement: &'static arca::Query<Endless>,
    has: Option<u64>,
) -> (Result<Option<Num>, StoreError>, Duration) {
    let began = Instant::now();
    let work = move |tx: &WriteTx<'_>| {
        let rows = tx.home::<Endless>();
        rows.run(GROW, [("n", Value::Integer(n))])?;
        std::thread::sleep(Duration::from_millis(waits));
        rows.one::<Num>(statement, ())
    };
    let asked = match has.map(Duration::from_millis) {
        Some(has) => soon(store.write_within(Lane::Normal, has, work)).await,
        None => soon(store.write(Lane::Normal, work)).await,
    };
    (asked, began.elapsed())
}

/// What a transaction saw is still so as it is written, late or not. One
/// that came to its end late is written while the home is its opening's: that
/// is the control. It is not once the time came to take the home for lost
/// while it was at work.
#[tokio::test]
async fn a_late_transaction_is_not_written_once_its_lease_ran_out_meanwhile() {
    let clock = testkit::clock();
    let mut opening = home(&clock).await;
    let store = opening.store.clone();
    testkit::keeps_time(&store);
    let heard = Heard::default();
    testkit::says_to(&store, heard.clone());
    let told = Arc::new(Mutex::new(0));
    let late = |n: i64, passes: u64| {
        let (clock, tells) = (clock.clone(), told.clone());
        store.write(Lane::Normal, move |tx| {
            add(&tx.athanor(&testkit::athanor(tx, ids().0)), n, "a")?;
            tx.after_commit(move || *tells.lock().unwrap() += 1);
            std::thread::sleep(Duration::from_millis(260));
            clock.pass_ms(passes);
            Ok::<_, StoreError>(())
        })
    };
    assert_eq!(late(1, 0).await, Ok(()));
    assert_eq!(
        (seen(&store).await, *told.lock().unwrap()),
        (Ok(vec![1]), 1)
    );
    // Its lease is not renewed while it is at work, and is taken for lost
    // a second before it ends. Nothing of it is committed, and the opening
    // holds the home for nobody after that.
    assert_eq!(late(2, 14_500).await, Err(StoreError::NotOwner));
    assert_eq!(*told.lock().unwrap(), 1);
    let renewed = opening.lease.renew().await;
    assert!(
        matches!(renewed, Err(arca::LeaseLost::StoodStill { .. })),
        "{renewed:?}"
    );
    assert_eq!(seen(&store).await, Err(StoreError::NotOwner));
    // The log says of each what came of it.
    let said = [
        "arca: a write (Write, Normal) took N ms of 250 ms, at note_ADD: written",
        "arca: a write (Write, Normal) took N ms of 250 ms, at note_ADD: undone, this opening \
         does not hold the home",
    ];
    assert_eq!(heard.lines(2).await, said);
}

/// What a test hears of the home's log.
#[derive(Clone, Default)]
struct Heard(Arc<Mutex<Vec<u8>>>);

impl std::io::Write for Heard {
    fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
        self.0.lock().unwrap().extend_from_slice(bytes);
        Ok(bytes.len())
    }

    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

impl Heard {
    /// Its first lines, once there are so many, each without how long its
    /// transaction took. A thread of the log's own writes them, a while
    /// after they were said.
    async fn lines(&self, many: usize) -> Vec<String> {
        let whole = soon(async {
            loop {
                let so_far = String::from_utf8(self.0.lock().unwrap().clone()).unwrap();
                if so_far.matches('\n').count() >= many {
                    return so_far;
                }
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        });
        let timeless = |line: &str| {
            let (what, rest) = line.split_once(" took ").unwrap();
            let (_, rest) = rest.split_once(" ms of ").unwrap();
            format!("{what} took N ms of {rest}")
        };
        whole.await.lines().map(timeless).collect()
    }
}

/// A log that nobody can write: one whose writing never returns while the
/// test goes on, and one that fails.
enum Unwritten {
    Hangs(mpsc::Receiver<()>),
    Fails,
}

impl std::io::Write for Unwritten {
    fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
        match self {
            Self::Hangs(until) => drop(until.recv()),
            Self::Fails => return Err(std::io::ErrorKind::BrokenPipe.into()),
        }
        Ok(bytes.len())
    }

    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

/// A home whose transactions keep their times, and that has rows to grow.
fn timed() -> Store {
    let store = testkit::opening_with_domains(&testkit::clock(), ENDLESS).store;
    testkit::keeps_time(&store);
    store
}

/// Adds the row `n`, and is at its end later than a transaction has.
fn grows_late(
    store: &Store,
    n: i64,
    says: Result<(), StoreError>,
) -> impl Future<Output = Result<(), StoreError>> {
    store.write(Lane::Normal, move |tx| {
        tx.home::<Endless>().run(GROW, [("n", Value::Integer(n))])?;
        std::thread::sleep(Duration::from_millis(260));
        says
    })
}

/// The home's log says of each transaction that took longer than it had what
/// it was, the last statement of its own that it began, and what came of it,
/// once that is so. It says nothing of one that was in time.
#[tokio::test]
async fn the_log_says_what_came_of_a_transaction_that_took_longer() {
    let store = timed();
    let heard = Heard::default();
    testkit::says_to(&store, heard.clone());
    let one = [("n", Value::Integer(1))];
    let in_time = store.write(Lane::Normal, move |tx| tx.home::<Endless>().run(GROW, one));
    assert_eq!(in_time.await.map(drop), Ok(()));
    assert_eq!(grows_late(&store, 2, Ok(())).await, Ok(()));
    let refused = Err(StoreError::Unavailable);
    assert_eq!(grows_late(&store, 3, refused.clone()).await, refused);
    // The statement that was stopped is the last it began: none is after it.
    let spun = store.write(Lane::Normal, move |tx| {
        let rows = tx.home::<Endless>();
        assert_eq!(rows.run(SPIN, one), Err(StoreError::Timeout));
        assert_eq!(rows.run(GROW, one), Err(StoreError::Timeout));
        Ok::<_, StoreError>(())
    });
    assert_eq!(spun.await, Err(StoreError::Timeout));
    let read = store.read(|tx| tx.home::<Endless>().one::<Num>(ALL, ()));
    assert_eq!(read.await, Err(StoreError::Timeout));
    let panicked = store.write(Lane::Normal, move |tx| -> Result<(), StoreError> {
        tx.home::<Endless>().run(GROW, [("n", Value::Integer(4))])?;
        std::thread::sleep(Duration::from_millis(260));
        panic!("half way");
    });
    assert_eq!(panicked.await, Err(StoreError::Internal));
    let said = [
        "arca: a write (Write, Normal) took N ms of 250 ms, at endless_GROW: written",
        "arca: a write (Write, Normal) took N ms of 250 ms, at endless_GROW: undone, as it \
         answered",
        "arca: a write (Write, Normal) took N ms of 250 ms, at endless_SPIN: undone, the \
         transaction ran past its time",
        "arca: a read took N ms of 250 ms, at endless_ALL: not answered, the transaction ran \
         past its time",
        "arca: a write (Write, Normal) took N ms of 250 ms, at endless_GROW: undone, the \
         transaction failed",
    ];
    assert_eq!(heard.lines(5).await, said);
}

/// Nothing that becomes of the log changes an answer or keeps a write
/// waiting: with a log whose writing never returns, and with one that fails,
/// each late transaction is written and answered as it is with one that
/// works.
#[tokio::test]
async fn a_log_that_nobody_can_write_changes_no_answer_and_holds_up_no_write() {
    let (_until, over) = mpsc::channel();
    for log in [Unwritten::Hangs(over), Unwritten::Fails] {
        let store = timed();
        testkit::says_to(&store, log);
        for n in 1..=3 {
            assert_eq!(soon(grows_late(&store, n, Ok(()))).await, Ok(()), "{n}");
        }
        let rows = store.read(|tx| tx.home::<Endless>().one(ROWS, ()));
        assert_eq!(soon(rows).await, Ok(Some(Num(3))));
    }
}

/// A home of the kit lets a transaction take as long as it takes, until a
/// test has it keep the time a home that is served has.
#[tokio::test]
async fn a_home_of_the_kit_keeps_time_once_a_test_asks_it_to() {
    let store = timed();
    let began = Instant::now();
    let spins = store.write(Lane::Normal, |tx| tx.home::<Endless>().one::<Num>(ALL, ()));
    assert_eq!(soon(spins).await, Err(StoreError::Timeout));
    assert!(began.elapsed() < Duration::from_secs(2), "{began:?}");
    let in_time = store.write(Lane::Normal, |tx| tx.home::<Endless>().one(ROWS, ()));
    assert_eq!(in_time.await, Ok(Some(Num(0))));
}

#[tokio::test]
async fn a_write_nobody_waits_for_any_more_is_still_done() {
    let folder = Folder::new();
    let opening = testkit::opening_in(&folder, None, DOMAINS, &testkit::clock()).unwrap();
    let store = admitted(opening).await.store;
    let (held, go) = mpsc::channel::<()>();
    let (at_work, working) = mpsc::channel();
    let mut first = Box::pin(on_mine(&store, move |mine| {
        at_work.send(()).unwrap();
        go.recv().unwrap();
        add(mine, 1, "a")
    }));
    let polled =
        std::future::poll_fn(|cx| std::task::Poll::Ready(first.as_mut().poll(cx).is_pending()));
    assert!(polled.await);
    working.recv().unwrap();
    drop(first);
    held.send(()).unwrap();
    // What is asked after it is done after it.
    on_mine(&store, |mine| add(mine, 2, "b")).await.unwrap();
    assert_eq!(seen(&store).await, Ok(vec![1, 2]));
}

#[tokio::test]
async fn a_commit_is_told_of_before_the_next_begins_whoever_waits_for_it() {
    const HEAD: Head = Head::new("note.told");
    let folder = Folder::new();
    let opening = testkit::opening_in(&folder, None, DOMAINS, &testkit::clock()).unwrap();
    let store = admitted(opening).await.store;
    let (held, go) = mpsc::channel::<()>();
    let (at_work, working) = mpsc::channel();
    let heard = store.signal(HEAD);
    let told = Arc::new(Mutex::new(Vec::new()));
    let (athanor, tells, rose) = (ids().0, told.clone(), heard.clone());
    let mut first = Box::pin(store.write(Lane::Normal, move |tx| {
        at_work.send(()).unwrap();
        go.recv().unwrap();
        let mine = tx.athanor(&testkit::athanor(tx, athanor));
        mine.signal(HEAD);
        // One that panics takes nothing from the commit, nor from the rest.
        tx.after_commit(|| panic!("told badly"));
        tx.after_commit(move || tells.lock().unwrap().push(*rose.borrow()));
        add(&mine, 1, "a")
    }));
    let polled =
        std::future::poll_fn(|cx| std::task::Poll::Ready(first.as_mut().poll(cx).is_pending()));
    assert!(polled.await);
    working.recv().unwrap();
    // Nobody waits for it any more, and it has not committed.
    drop(first);
    assert!(told.lock().unwrap().is_empty());
    let known = told.clone();
    let mut next = Box::pin(on_mine(&store, move |mine| {
        Ok((notes(mine)?, known.lock().unwrap().clone()))
    }));
    let polled =
        std::future::poll_fn(|cx| std::task::Poll::Ready(next.as_mut().poll(cx).is_pending()));
    assert!(polled.await);
    held.send(()).unwrap();
    // It was told once, before the head it raised rose and before the next
    // write began.
    assert_eq!(next.await, Ok((vec![1], vec![0])));
    assert_eq!((*heard.borrow(), told.lock().unwrap().len()), (1, 1));
}

#[tokio::test]
async fn nothing_is_told_of_what_did_not_commit() {
    let folder = Folder::new();
    let opening = testkit::opening_in(&folder, None, DOMAINS, &testkit::clock()).unwrap();
    let store = admitted(opening).await.store;
    let told = Arc::new(Mutex::new(Vec::new()));
    let (athanor, tells) = (ids().0, told.clone());
    let write = |seq: i64, does: fn() -> Result<(), StoreError>| {
        let tells = tells.clone();
        store.write(Lane::Normal, move |tx| {
            tx.after_commit(move || tells.lock().unwrap().push(seq));
            add(&tx.athanor(&testkit::athanor(tx, athanor)), seq, "a")?;
            does()
        })
    };
    let refused = write(1, || Err(StoreError::Unavailable)).await;
    assert_eq!(refused, Err(StoreError::Unavailable));
    let panicked = write(2, || panic!("half way")).await;
    assert_eq!(panicked, Err(StoreError::Internal));
    // The commit itself fails, once everything before it went well.
    testkit::by_hand(
        &folder,
        "ALTER TABLE note_items ADD COLUMN never TEXT
            REFERENCES sanctum_athanors (athanor_id) DEFERRABLE INITIALLY DEFERRED;
         CREATE TRIGGER never_commits AFTER INSERT ON note_items BEGIN
            UPDATE note_items SET never = 'nobody' WHERE seq = NEW.seq; END;",
    );
    let failed = write(3, || Ok(())).await;
    assert_eq!(
        failed,
        Err(StoreError::Constraint {
            statement: "commit"
        })
    );
    assert_eq!(seen(&store).await, Ok(vec![]));
    assert!(told.lock().unwrap().is_empty());
    // The control: the same with nothing in its way.
    testkit::by_hand(&folder, "DROP TRIGGER never_commits");
    assert_eq!(write(4, || Ok(())).await, Ok(()));
    assert_eq!(seen(&store).await, Ok(vec![4]));
    assert_eq!(*told.lock().unwrap(), [4]);
}

#[tokio::test]
async fn a_snapshot_stays_as_it_was_while_others_write() {
    let clock = testkit::clock();
    let folder = Folder::new();
    let opening = testkit::opening_in(&folder, None, DOMAINS, &clock).unwrap();
    let opening = admitted(opening).await;
    let store = opening.store.clone();
    on_mine(&store, |mine| add(mine, 1, "a")).await.unwrap();
    let (began, reading) = tokio::sync::oneshot::channel();
    let (wrote, written) = mpsc::channel();
    let reader = store.clone();
    let snapshot = tokio::spawn(async move {
        let athanor = ids().0;
        let read = reader.read(move |tx| {
            let grant = testkit::athanor(tx, athanor);
            let mine = tx.athanor(&grant);
            let first = notes(&mine)?;
            began.send(()).unwrap();
            written.recv().unwrap();
            Ok::<_, StoreError>((first, notes(&mine)?))
        });
        read.await
    });
    reading.await.unwrap();
    on_mine(&store, |mine| add(mine, 2, "b")).await.unwrap();
    // Another reads the new one while the first still has the old.
    assert_eq!(seen(&store).await, Ok(vec![1, 2]));
    wrote.send(()).unwrap();
    assert_eq!(snapshot.await.unwrap(), Ok((vec![1], vec![1])));
    opening.lease.release().await.unwrap();
}

/// How long the journal may be before it is folded into the file.
const LONG: u64 = 4 * 1024 * 1024;

/// Offers with a body long enough that a few make the journal long.
fn offers(tx: &WriteTx<'_>, numbers: std::ops::Range<i64>) -> Result<(), StoreError> {
    let (_, thread, person) = ids();
    let seat = testkit::seated(tx, thread, person);
    let rows = tx.shared(&seat);
    let long = "x".repeat(256 * 1024);
    for number in numbers {
        let offer = [
            ("offer", Value::Integer(number)),
            ("sender", Value::Text(&long)),
            ("recipient", Value::Text(&person.to_string())),
        ];
        rows.run(OFFER, offer)?;
    }
    Ok(())
}

/// Offers of which each is looked for by its number alone.
async fn offered(store: &Store) -> usize {
    let (_, thread, person) = ids();
    let read = store.read(move |tx| {
        let seat = testkit::seated(tx, thread, person);
        tx.shared(&seat).many::<_, Num>(OFFERS, ())
    });
    read.await.unwrap().len()
}

#[tokio::test]
async fn the_journal_is_folded_in_its_turn_and_lets_the_lease_past() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let opening = testkit::opening_in(&folder, None, DOMAINS, &clock).unwrap();
    let store = opening.store.clone();
    let [file, journal] = ["home.db", "home.db-wal"].map(|name| folder.join(name));
    let length = move || journal.metadata().unwrap().len();
    let few = store.write(Lane::Normal, |tx| offers(tx, 0..8));
    few.await.unwrap();
    let before = length();
    assert!((2 * 1024 * 1024..LONG).contains(&before), "{before}");

    let (free, held) = mpsc::channel::<()>();
    let (at_work, working) = tokio::sync::oneshot::channel();
    let grows = store.write(Lane::Normal, move |tx| {
        at_work.send(()).unwrap();
        held.recv().unwrap();
        offers(tx, 8..24)
    });
    let seen = length.clone();
    let asks = async {
        working.await.unwrap();
        // Asked for while that is at work, and so before the fold it leads
        // to.
        let urgent = store.write(Lane::Control, move |_| {
            Ok::<_, StoreError>((seen(), file.metadata().unwrap().len()))
        });
        let frees = async { free.send(()).unwrap() };
        tokio::join!(urgent, frees).0
    };
    let (grown, at_urgent) = tokio::join!(grows, asks);
    grown.unwrap();
    let (journal, file) = at_urgent.unwrap();
    assert!(journal >= LONG && file < 1024 * 1024, "{journal} {file}");
    // What comes after it finds the journal empty, and every row there.
    let seen = length.clone();
    let after = store.write(Lane::Normal, move |_| Ok::<_, StoreError>(seen()));
    assert_eq!(after.await, Ok(0));
    assert_eq!(offered(&store).await, 24);
    assert!(folder.join("home.db").metadata().unwrap().len() > 6 * 1024 * 1024);
    opening.lease.release().await.unwrap();
}

/// A snapshot needs the journal as it was when it began.
#[tokio::test]
async fn a_long_snapshot_holds_up_the_fold_and_not_the_writer() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let opening = testkit::opening_in(&folder, None, DOMAINS, &clock).unwrap();
    let store = opening.store.clone();
    let journal = folder.join("home.db-wal");
    let length = || journal.metadata().unwrap().len();
    let (free, held) = mpsc::channel::<()>();
    let (began, reading) = tokio::sync::oneshot::channel();
    let reader = store.clone();
    let snapshot = tokio::spawn(async move {
        let read = reader.read(move |tx| {
            let (_, thread, person) = ids();
            let seat = testkit::seated(tx, thread, person);
            let rows = tx.shared(&seat);
            let first = rows.many::<_, Num>(OFFERS, ())?.len();
            began.send(()).unwrap();
            held.recv().unwrap();
            Ok::<_, StoreError>((first, rows.many::<_, Num>(OFFERS, ())?.len()))
        });
        read.await
    });
    reading.await.unwrap();
    for batch in 0..3 {
        let grows = store.write(Lane::Normal, move |tx| {
            offers(tx, batch * 10..batch * 10 + 10)
        });
        grows.await.unwrap();
    }
    assert!(length() >= LONG);
    free.send(()).unwrap();
    assert_eq!(snapshot.await.unwrap(), Ok((0, 0)));
    // The next write that is kept finds it long still. The fold is asked for
    // once that has answered, so the one after it may come before the fold,
    // and the third does not.
    for _ in 0..3 {
        let next = store.write(Lane::Normal, |tx| Ok::<_, StoreError>(tx.now()));
        next.await.unwrap();
    }
    assert_eq!(offered(&store).await, 30);
    assert!(length() < LONG, "{}", length());
    opening.lease.release().await.unwrap();
}

/// A panic is an accident once. What panics at the same statement again so
/// soon would go on, and the home is let go of by whoever has it.
#[tokio::test]
async fn a_second_panic_at_the_same_statement_ends_the_opening() {
    let clock = testkit::clock();
    async fn panics(store: &Store, at: fn(&arca::AthanorTx<'_, '_>)) {
        let done = on_mine(store, move |mine| -> Result<(), StoreError> {
            at(mine);
            panic!("half way");
        });
        assert_eq!(done.await, Err(StoreError::Internal));
    }
    let count = |mine: &arca::AthanorTx<'_, '_>| drop(mine.one::<_, Num>(COUNT, ()));
    let list = |mine: &arca::AthanorTx<'_, '_>| drop(notes(mine));
    let mut opening = home(&clock).await;
    let store = opening.store.clone();
    panics(&store, count).await;
    // Another statement is another accident, and so is one much later.
    panics(&store, list).await;
    for _ in 0..6 {
        clock.pass_ms(10_000);
        opening.lease.renew().await.unwrap();
    }
    panics(&store, list).await;
    panics(&store, count).await;
    on_mine(&store, |mine| add(mine, 1, "a")).await.unwrap();
    // One that failed otherwise in between is none.
    let failed = on_mine(&store, |mine| add(mine, 1, "a")).await;
    assert_eq!(failed, Err(StoreError::Constraint { statement: "ADD" }));
    clock.pass_ms(1);
    // Whatever else panicked in between.
    panics(&store, list).await;
    assert_eq!(seen(&store).await, Err(StoreError::NotOwner));
    let more = on_mine(&store, |mine| add(mine, 2, "b")).await;
    assert_eq!(more, Err(StoreError::NotOwner));
    // Its keeper ends the process at the next renewal.
    assert_eq!(opening.lease.renew().await, Err(arca::LeaseLost::GaveUp));
}

/// A domain that has a statement by the name of one of the notes'.
mod beside {
    use super::{Domain, Migration, Table, TableScope};

    pub(super) enum Other {}

    impl Domain for Other {
        const PREFIX: &'static str = "other_";
        const AFTER: &'static [&'static str] = &[];
        const MIGRATIONS: &'static [Migration] = &[Migration {
            name: "0001_rows",
            sql: "CREATE TABLE other_rows (n INTEGER NOT NULL PRIMARY KEY) STRICT",
        }];
        const TABLES: &'static [Table] = &[Table {
            name: "other_rows",
            scope: TableScope::Home,
        }];
        const SEARCH: &'static [arca::SearchIndex] = &[];
    }

    arca::statements! { Other;
        COUNT = query "SELECT count(*) AS n FROM other_rows";
    }
}

/// Two domains may each have a statement of the same name, and an accident at
/// each is one at each.
#[tokio::test]
async fn a_panic_is_counted_by_its_domains_statement() {
    let domains = [PEOPLE, NOTES, DomainSpec::of::<beside::Other>()];
    let store = testkit::opening_with_domains(&testkit::clock(), &domains).store;
    let notes = || {
        on_mine(&store, |mine| -> Result<(), StoreError> {
            let _: Option<Num> = mine.one(COUNT, ())?;
            panic!("half way");
        })
    };
    let others = || {
        store.write(Lane::Normal, |tx| -> Result<(), StoreError> {
            let _: Option<Num> = tx.home::<beside::Other>().one(beside::COUNT, ())?;
            panic!("half way");
        })
    };
    assert_eq!(notes().await, Err(StoreError::Internal));
    assert_eq!(others().await, Err(StoreError::Internal));
    assert_eq!(seen(&store).await, Ok(vec![]));
    // The control: a second at either.
    assert_eq!(others().await, Err(StoreError::Internal));
    assert_eq!(seen(&store).await, Err(StoreError::NotOwner));
}

/// Whoever reads has connections of their own, and they are the opening's too:
/// it serves nobody from the panic on, though its keeper asks much later.
#[tokio::test]
async fn an_opening_that_panics_again_ends_for_its_readers_too() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let opening = testkit::opening_in(&folder, None, DOMAINS, &clock).unwrap();
    let mut opening = admitted(opening).await;
    let store = opening.store.clone();
    on_mine(&store, |mine| add(mine, 1, "a")).await.unwrap();
    // One that began before that has read nothing either.
    let (began, reading) = tokio::sync::oneshot::channel();
    let (free, held) = mpsc::channel::<()>();
    let reads = store.clone();
    let reader = tokio::spawn(async move {
        let read = reads.read(move |tx| {
            let found = notes(&tx.athanor(&testkit::athanor(tx, ids().0)))?;
            began.send(()).unwrap();
            let _ = held.recv();
            Ok::<_, StoreError>(found)
        });
        read.await
    });
    reading.await.unwrap();
    for _ in 0..2 {
        assert_eq!(seen(&store).await, Ok(vec![1]));
        let panics = on_mine(&store, |mine| -> Result<(), StoreError> {
            notes(mine)?;
            panic!("half way");
        });
        assert_eq!(panics.await, Err(StoreError::Internal));
    }
    drop(free);
    assert_eq!(reader.await.unwrap(), Err(StoreError::NotOwner));
    // More of them than there are connections, so that each is asked.
    for _ in 0..12 {
        assert_eq!(seen(&store).await, Err(StoreError::NotOwner));
    }
    let more = on_mine(&store, |mine| add(mine, 2, "b")).await;
    assert_eq!(more, Err(StoreError::NotOwner));
    assert_eq!(opening.lease.renew().await, Err(arca::LeaseLost::GaveUp));
}

/// A test's home stops nobody by itself, and one that says how long its
/// statements have is held to that there as anywhere.
#[tokio::test]
async fn a_budget_that_is_given_holds_in_a_tests_home_too() {
    let store = testkit::opening_with_domains(&testkit::clock(), ENDLESS).store;
    let short = Duration::from_millis(10);
    let spins = |tx: &WriteTx<'_>| tx.home::<Endless>().one::<Num>(ALL, ());
    let stopped = store.write_within(Lane::Normal, short, spins).await;
    assert_eq!(stopped, Err(StoreError::Timeout));
    // What only comes to its end later than that is written.
    let slow = |tx: &WriteTx<'_>| {
        std::thread::sleep(Duration::from_millis(20));
        tx.home::<Endless>().run(GROW, [("n", Value::Integer(1))])
    };
    let late = store.write_within(Lane::Normal, short, slow).await;
    assert_eq!(late.map(drop), Ok(()));
    let rows = store.read(|tx| tx.home::<Endless>().one(ROWS, ()));
    assert_eq!(rows.await, Ok(Some(Num(1))));
}

/// Openings that never learn that they lost the home but by its row: each
/// goes on writing as fast as it can while the next ones take it.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn however_many_openings_write_at_once_none_writes_after_the_next() {
    const OPENINGS: u64 = 6;
    let (folder, clock) = (Folder::new(), testkit::clock());
    let mut writers = Vec::new();
    let mut openings = Vec::new();
    for turn in 1..=OPENINGS {
        // Whoever has it writes all along, so it may be busy just now.
        let opening = loop {
            match testkit::opening_in(&folder, None, DOMAINS, &clock) {
                Ok(opening) => break opening,
                Err(why) => assert_eq!(why, arca::OpenError::Held),
            }
        };
        assert_eq!(opening.store.generation().get(), turn);
        let store = opening.store.clone();
        openings.push(opening);
        let (began, begun) = tokio::sync::oneshot::channel();
        writers.push(tokio::spawn(async move {
            let mut began = Some(began);
            for number in 0.. {
                let record = changed(&format!("{turn} {number}"), turn.into());
                let owed = store.write(Lane::Control, move |tx| {
                    tx.athanor(&testkit::athanor(tx, ids().0)).emit(record)
                });
                match owed.await {
                    Ok(_) => drop(began.take().map(|began| began.send(()))),
                    // It is no more than lost, and the last one is told to
                    // stop so too.
                    Err(why) => {
                        assert_eq!(why, StoreError::NotOwner);
                        return number;
                    }
                }
            }
            unreachable!("it writes until it is refused")
        }));
        soon(begun).await.unwrap();
        clock.pass_ms(15_000);
    }
    let mut kept = 0;
    for writer in writers {
        kept += soon(writer).await.unwrap();
    }
    drop(openings);
    let file = rusqlite::Connection::open(folder.join("home.db")).unwrap();
    let mut rows = file
        .prepare("SELECT payload FROM outbox ORDER BY seq")
        .unwrap();
    let rows = rows.query_map([], |row| row.get::<_, String>(0)).unwrap();
    let turns: Vec<u64> = rows.map(|turn| turn.unwrap().parse().unwrap()).collect();
    // All that any was told is kept is there, each in its opening's turn.
    assert_eq!(turns.len(), kept);
    assert!(turns.is_sorted(), "{turns:?}");
    assert_eq!((turns[0], *turns.last().unwrap()), (1, OPENINGS));
}

/// The lease is renewed as soon as the writer is done with what it is at,
/// whatever waited before that was asked for and whatever comes first of it: no
/// flood of changes ends the home.
#[tokio::test]
async fn the_lease_is_renewed_before_all_that_waits() {
    let folder = Folder::new();
    let opening = testkit::opening_in(&folder, None, DOMAINS, &testkit::clock()).unwrap();
    let Opening {
        store, mut lease, ..
    } = opening;
    let mut first = Holds::the_writer(&store, Lane::Normal);
    soon(&mut first.begun).await.unwrap();
    let next = Holds::the_writer(&store, Lane::Control);
    waits_in(&store, &["control"], 1).await;
    let renewed = tokio::spawn(async move { lease.renew().await.map(|()| lease) });
    waits_in(&store, &["lease", "control"], 2).await;
    first.ends().await;
    // The next has the writer by then, or comes to it, and lets go of it once
    // the lease is renewed.
    let lease = soon(renewed).await.unwrap().unwrap();
    next.ends().await;
    lease.release().await.unwrap();
}

/// Decisions that wait to be written down are only so many. One more is
/// refused, and those that wait are not lost.
#[tokio::test]
async fn a_decision_that_cannot_be_written_down_is_refused() {
    let folder = Folder::new();
    let opening = testkit::opening_in(&folder, None, DOMAINS, &testkit::clock()).unwrap();
    let store = admitted(opening).await.store;
    let (free, held) = mpsc::channel::<()>();
    let (at_work, working) = tokio::sync::oneshot::channel();
    let holds = store.clone();
    let stuck = tokio::spawn(async move {
        let stuck = holds.write(Lane::Normal, move |_| {
            at_work.send(()).unwrap();
            let _ = held.recv();
            Ok::<_, StoreError>(())
        });
        stuck.await
    });
    working.await.unwrap();
    let order = Arc::new(Mutex::new(Vec::new()));
    let write = |lane, name: &'static str| {
        let order = order.clone();
        let mut asked = Box::pin(store.write(lane, move |_| {
            order.lock().unwrap().push(name);
            Ok::<_, StoreError>(())
        }));
        async move {
            // It is asked for as it is first polled.
            let first = std::future::poll_fn(|cx| std::task::Poll::Ready(asked.as_mut().poll(cx)));
            match first.await {
                std::task::Poll::Ready(refused) => Err(refused),
                std::task::Poll::Pending => Ok(asked),
            }
        }
    };
    let mut waiting = Vec::new();
    while waiting.len() < 1_024 {
        waiting.push(write(Lane::Audit, "audit").await.unwrap());
    }
    let refused = write(Lane::Audit, "audit").await.err();
    assert_eq!(refused, Some(Err(StoreError::Unavailable)));
    // Its lane is full and no other is.
    waiting.push(write(Lane::Normal, "normal").await.unwrap());
    waiting.push(write(Lane::Control, "control").await.unwrap());
    drop(free);
    stuck.await.unwrap().unwrap();
    for asked in waiting {
        asked.await.unwrap();
    }
    let order = order.lock().unwrap();
    assert_eq!(order[..3], ["control", "normal", "audit"]);
    assert_eq!(order.len(), 1_026);
}

/// What is asked to be done last commits with the rest or not at all, once
/// under a name, and sees whether anything was changed by then.
#[tokio::test]
async fn what_is_done_last_of_a_transaction_commits_with_it_or_not_at_all() {
    let store = home(&testkit::clock()).await.store;
    let athanor = ids().0;
    let last = |changes: bool, fails: bool| {
        store.write(Lane::Normal, move |tx| {
            for _ in 0..2 {
                tx.before_commit("test.last", move |tx| {
                    let mine = tx.athanor(&testkit::athanor(tx, athanor));
                    if tx.has_changed() {
                        add(&mine, 2, "last")?;
                    }
                    if fails {
                        return Err(StoreError::Unavailable);
                    }
                    Ok(())
                });
            }
            assert!(!tx.has_changed());
            if changes {
                add(&tx.athanor(&testkit::athanor(tx, athanor)), 1, "first")?;
            }
            Ok::<_, StoreError>(())
        })
    };
    assert_eq!(last(true, true).await, Err(StoreError::Unavailable));
    assert_eq!(seen(&store).await, Ok(vec![]));
    assert_eq!(last(false, false).await, Ok(()));
    assert_eq!(seen(&store).await, Ok(vec![]));
    assert_eq!(last(true, false).await, Ok(()));
    assert_eq!(seen(&store).await, Ok(vec![1, 2]));
}
