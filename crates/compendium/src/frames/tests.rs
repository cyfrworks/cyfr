// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a run or a turn writes where others read, and a shared thread's own
//! page. Whoever clears a write is a test's here: that Sanctum's own flow
//! decides by who is seated is Sanctum's to show.

use arca::testkit::{clock, opening_with_domains, seated};
use arca::{Lane, Store};
use prima::{Actor, Generation, PersonId, TurnId};
use sanctum::testing::{NoQuota, athanor_of, people};

use super::*;
use crate::bundle::{self, Files};

fn home() -> Store {
    opening_with_domains(&clock(), &[sanctum::DOMAIN, crate::DOMAIN]).store
}

fn thread() -> SharedThreadId {
    people().thread
}

fn me() -> PersonId {
    people().seated[0]
}

/// What a turn of `me` says it writes, having read all of its person's own.
fn said(digest: Digest) -> Said {
    Said {
        by: Actor::Turn {
            id: TurnId::mint(1, [1; 10]),
            person: me(),
        },
        fence: Generation::FIRST,
        manifest: Digest::of(b"the reagent that says it"),
        read_scopes: [ScopeId::Athanor(athanor_of(me()))].into_iter().collect(),
        digest,
    }
}

fn widening(audience_rev: u64) -> Widening {
    Widening {
        thread: thread(),
        sources: said(Digest::of(b"")).read_scopes,
        audience_rev: Revision(audience_rev),
    }
}

fn key() -> StateKey {
    StateKey::parse("plan").unwrap()
}

/// `f` in a transaction of whoever sits third.
async fn in_thread<T: Send + 'static>(
    store: &Store,
    f: impl FnOnce(&SharedTx<'_, '_>) -> Result<T, Refusal> + Send + 'static,
) -> Result<T, Refusal> {
    let done = store.write(Lane::Normal, move |tx| {
        let seat = seated(tx, thread(), people().seated[2]);
        f(&tx.shared(&seat))
    });
    done.await
}

fn kept(rows: &SharedTx<'_, '_>) -> Result<Vec<(Option<String>, ScopeSet)>, Refusal> {
    let binding = Binding::Shared(thread()).text();
    let from = [
        ("binding", Column::Text(&binding)),
        ("after", Column::Integer(0)),
    ];
    let found: Vec<StateRow> = rows.many(STATE_AFTER, from)?;
    Ok(found
        .into_iter()
        .map(|row| (row.value, row.sources))
        .collect())
}

#[tokio::test]
async fn what_a_turn_writes_is_cleared_as_it_commits_and_is_the_threads_from_then_on() {
    let store = home();
    let value = Value::from(7_u64);
    let digest = Frames::said(thread(), &key(), &value, Revision(0)).unwrap();

    // Someone seated could not have read it: nothing is written, and the
    // whole of why is handed back for its person to be asked with.
    let refused = in_thread(&store, move |tx| {
        let (value, said) = (Value::from(7_u64), said(digest));
        let write = (&key(), &value, Revision(0));
        let came = write_shared(tx, Writer::Flow(&said), write, |_| Ok(Some(widening(3))))?;
        Ok((came, kept(tx)?))
    });
    let (came, rows) = refused.await.unwrap();
    assert_eq!(came, StateWrite::Widening(widening(3)));
    assert!(rows.is_empty());

    // Cleared for everyone seated there, it is the thread's from then on,
    // and of nothing else: what it was drawn from stays with its writer.
    let written = in_thread(&store, move |tx| {
        let (value, said) = (Value::from(7_u64), said(digest));
        let write = (&key(), &value, Revision(0));
        let came = write_shared(tx, Writer::Flow(&said), write, |asked| {
            assert_eq!(*asked, said);
            Ok(None)
        })?;
        Ok((came, kept(tx)?))
    });
    let (came, rows) = written.await.unwrap();
    assert_eq!(
        came,
        StateWrite::Written {
            revision: Revision(1)
        }
    );
    assert!(
        !said(digest)
            .read_scopes
            .contains(&ScopeId::Shared(thread()))
    );
    let here = ScopeSet::from_iter([ScopeId::Shared(thread())]);
    assert_eq!(rows, [(Some("7".to_owned()), here)]);
}

#[tokio::test]
async fn a_turn_writes_exactly_what_it_said_it_writes() {
    let store = home();
    let digest = Frames::said(thread(), &key(), &Value::from(7_u64), Revision(0)).unwrap();
    let other = StateKey::parse("other").unwrap();
    for (key, value, at) in [(key(), 8_u64, 0), (other, 7, 0)] {
        let refused = in_thread(&store, move |tx| {
            let (value, said) = (Value::from(value), said(digest));
            let write = (&key, &value, Revision(at));
            write_shared(tx, Writer::Flow(&said), write, |_| {
                panic!("nobody is asked")
            })
        });
        assert_eq!(refused.await, Err(NOT_SAID));
    }
}

#[tokio::test]
async fn a_turn_that_is_behind_reads_again_before_anyone_is_asked() {
    let store = home();
    let write = |value: u64, at: u64| {
        in_thread(&store, move |tx| {
            let value = Value::from(value);
            let digest = Frames::said(thread(), &key(), &value, Revision(at))?;
            let said = said(digest);
            let mut asked = false;
            let came = write_shared(
                tx,
                Writer::Flow(&said),
                (&key(), &value, Revision(at)),
                |_| {
                    asked = true;
                    Ok(None)
                },
            )?;
            Ok((came, asked))
        })
    };
    let written = StateWrite::Written {
        revision: Revision(1),
    };
    assert_eq!(write(1, 0).await, Ok((written, true)));
    let conflict = StateWrite::Conflict {
        current: Value::from(1_u64),
        revision: Revision(1),
    };
    assert_eq!(write(2, 0).await, Ok((conflict, false)));
}

fn canvas(version: &str) -> Manifest {
    let entry = EntryRef::parse(&format!("t:local.board:{version}")).unwrap();
    let text = format!(
        r#"{{"name":"board","publisher":"local","version":"{version}",
            "tincture":{{"entry":"index.html","canvas":{{"data":["cards.changes"]}}}}}}"#
    );
    Manifest::read(&entry, text.as_bytes()).unwrap()
}

async fn staged(store: &Store, version: &str) -> StagedPage {
    let blobs = store.blobs(Arc::new(NoQuota));
    let page = ("index.html".to_owned(), version.as_bytes().to_vec());
    let files = bundle::write(&Files::from([page]));
    let charge = blobs
        .charge(athanor_of(me()), files.len() as u64)
        .await
        .unwrap();
    let scope = ScopeId::Shared(thread());
    let staged = blobs.stage(scope, &charge, files).await.unwrap();
    StagedPage {
        manifest: canvas(version),
        staged,
        charge,
    }
}

/// What a run or a turn says needs no call, and this one is never made.
struct NoCall;

impl Operation for NoCall {
    const NAME: prima::OpName = FramePut::NAME;
    const DECL: &'static prima::op::OpDecl = FramePut::DECL;
    type Args = <FramePut as Operation>::Args;
    type Answer = ();

    fn thread(args: &Self::Args) -> Option<ThreadRef> {
        args.thread
    }
}

impl SetsPage for NoCall {
    fn sets(_args: &Self::Args) -> PageSet<'_> {
        unreachable!("nobody makes it")
    }
}

#[tokio::test]
async fn a_shared_threads_page_is_its_own_and_is_replaced_at_the_revision_read() {
    let store = home();
    let sets = async |version: &'static str, at: u64, wide: bool| {
        let page = staged(&store, version).await;
        let set = in_thread(&store, move |tx| {
            let said = said(page.digest(thread(), Revision(at))?);
            let by = PageWriter::<NoCall>::Flow(&said);
            copy_page(
                tx,
                by,
                page,
                Revision(at),
                |_| Ok(wide.then(|| widening(1))),
            )
        });
        set.await.unwrap()
    };
    let stands = async || {
        let read = in_thread(&store, |tx| {
            let found = super::page(tx)?;
            Ok(found.map(|(row, serving)| {
                (row.manifest.entry.to_string(), row.revision, serving.files)
            }))
        });
        read.await.unwrap()
    };
    assert_eq!(
        sets("1.0.0", 0, true).await,
        StateWrite::Widening(widening(1))
    );
    assert!(stands().await.is_none());

    let written = |revision| StateWrite::Written {
        revision: Revision(revision),
    };
    assert_eq!(sets("1.0.0", 0, false).await, written(1));
    let (entry, revision, first) = stands().await.unwrap();
    assert_eq!(
        (entry.as_str(), revision),
        ("t:local.board:1.0.0", Revision(1))
    );
    // Its bytes are the thread's own, and in no member's athanor.
    assert_eq!(first.scope, ScopeId::Shared(thread()));
    let conflict = StateWrite::Conflict {
        current: "t:local.board:1.0.0".into(),
        revision: Revision(1),
    };
    assert_eq!(sets("2.0.0", 0, false).await, conflict);
    assert_eq!(sets("2.0.0", 1, false).await, written(2));
    let (entry, _, second) = stands().await.unwrap();
    assert_eq!(entry, "t:local.board:2.0.0");
    // What the page before it was made of is nobody's any more.
    store.collect().await.unwrap();
    let blobs = store.blobs(Arc::new(NoQuota));
    assert!(blobs.read(&first).await.is_err() && blobs.read(&second).await.is_ok());
}

#[tokio::test]
async fn a_binding_is_reached_by_the_rows_it_is_kept_in_and_no_other() {
    let shared = Binding::Shared(thread());
    let own = Binding::Thread(ThreadId::mint(1, [1; 10]));
    let athanor = ScopeId::Athanor(athanor_of(me()));
    let other = ScopeId::Shared(people().pair);
    assert!(placed(ScopeId::Shared(thread()), &shared).is_ok() && placed(athanor, &own).is_ok());
    for (scope, binding) in [(athanor, &shared), (other, &shared), (other, &own)] {
        assert_eq!(placed(scope, binding), Err(NOT_FOUND));
    }
}
