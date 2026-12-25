// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Transactions: what one leaves behind, and what it sees of others.

use std::sync::mpsc;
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

/// The one test that waits: a transaction has a quarter of a second.
#[tokio::test]
async fn a_transaction_that_runs_too_long_is_stopped_and_undone() {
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
        const BLOBS: &'static [(&'static str, &'static str)] = &[];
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
    }
    const ENDLESS: &[DomainSpec] = &[DomainSpec::of::<Endless>()];

    let folder = Folder::new();
    let opening = Store::open(&folder, None, ENDLESS).await.unwrap();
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
    let left = store.read(|tx| tx.home::<Endless>().one(ROWS, ()));
    assert_eq!(left.await, Ok(Some(Num(0))));
    opening.lease.release().await.unwrap();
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
