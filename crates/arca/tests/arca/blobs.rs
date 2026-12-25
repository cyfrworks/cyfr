// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Bytes that are kept for whoever holds them, and for no longer.

use std::os::unix::fs::PermissionsExt as _;
use std::sync::Arc;

use arca::{BlobRef, Blobs, Charge, HolderId, PurgeTx, Purged, Quota, SharedTx, StagedBlob};
use prima::digest::Digest;
use prima::limits::CapacityCeiling;
use prima::task::BoxFuture;
use prima::{Class, Reason};

use super::*;

/// The same for everyone.
struct Ceiling(CapacityCeiling);

impl Quota for Ceiling {
    fn ceiling(&self, _payer: AthanorId) -> BoxFuture<'_, Result<CapacityCeiling, Refusal>> {
        Box::pin(async { Ok(self.0) })
    }
}

fn blobs(store: &Store, ceiling: CapacityCeiling) -> Blobs {
    store.blobs(Arc::new(Ceiling(ceiling)))
}

fn unlimited(store: &Store) -> Blobs {
    blobs(store, CapacityCeiling::Unlimited)
}

fn holder(name: &str) -> HolderId {
    HolderId(name.to_owned())
}

fn reason<T>(refused: Result<T, Refusal>) -> (Class, Reason) {
    let why = refused.err().expect("it is refused");
    (why.class, why.reason)
}

/// Two people who sit in one thread, each with an athanor to pay from.
fn members() -> [(PersonId, AthanorId); 2] {
    [(ids().2, ids().0), (PersonId::mint(1, [8; 10]), other())]
}

fn thread_scope() -> ScopeId {
    ScopeId::Shared(ids().1)
}

/// A home with a folder, which is gone with it.
struct Placed {
    folder: Folder,
    clock: Clock,
    opening: Opening,
}

impl Placed {
    async fn new() -> Self {
        let (folder, clock) = (Folder::new(), testkit::clock());
        let opening = testkit::opening_in(&folder, None, DOMAINS, &clock).unwrap();
        let opening = admitted(opening).await;
        Self {
            folder,
            clock,
            opening,
        }
    }

    async fn again(self) -> Self {
        let Self {
            folder,
            clock,
            opening,
        } = self;
        opening.lease.release().await.unwrap();
        let opening = testkit::opening_in(&folder, None, DOMAINS, &clock).unwrap();
        Self {
            folder,
            clock,
            opening,
        }
    }

    fn store(&self) -> &Store {
        &self.opening.store
    }

    /// Every file of a blob there is, whole or not.
    fn files(&self) -> Vec<String> {
        files_of(&self.folder)
    }
}

/// The files in `blobs`, each by its folder and its name.
pub(super) fn files_of(folder: &Path) -> Vec<String> {
    let mut found = Vec::new();
    for scope in std::fs::read_dir(folder.join("blobs")).unwrap() {
        let scope = scope.unwrap();
        for file in std::fs::read_dir(scope.path()).unwrap() {
            let names = [scope.file_name(), file.unwrap().file_name()];
            found.push(names.map(|name| name.into_string().unwrap()).join("/"));
        }
    }
    found.sort();
    found
}

fn file(scope: ScopeId, bytes: &[u8]) -> String {
    format!("{scope}/{}", Digest::of(bytes).hex())
}

/// Writes a note that refers to what was staged, held by `note-<seq>`.
fn attach(
    rows: &impl ScopedTx,
    seq: i64,
    staged: StagedBlob,
    charge: Charge,
) -> Result<BlobRef, StoreError> {
    let blob = rows.publish_blob(staged, holder(&format!("note-{seq}")), charge)?;
    refer(rows, seq, &blob.digest.to_string())?;
    Ok(blob)
}

fn refer(rows: &impl ScopedTx, seq: i64, digest: &str) -> Result<(), StoreError> {
    let row = [
        ("seq", Value::Integer(seq)),
        ("body", Value::Text("")),
        ("body_blob", Value::Text(digest)),
    ];
    rows.run(ATTACH, row).map(drop)
}

/// Deletes that note, and lets go of what it held.
fn detach(rows: &impl ScopedTx, number: i64) -> Result<(), StoreError> {
    rows.run(DROP, seq(number))?;
    rows.release_blob(holder(&format!("note-{number}")))
}

/// Charges for `bytes`, stages them and attaches them to a note of `mine`.
async fn keep(blobs: &Blobs, store: &Store, seq: i64, bytes: &[u8]) -> Result<BlobRef, Refusal> {
    let mine = ids().0;
    let charge = blobs.charge(mine, bytes.len() as u64).await?;
    let staged = blobs.stage(athanor_scope(), &charge, bytes.to_owned());
    let staged = staged.await?;
    let kept = store.write(Lane::Normal, move |tx| {
        let grant = testkit::athanor(tx, mine);
        attach(&tx.athanor(&grant), seq, staged, charge)
    });
    Ok(kept.await?)
}

async fn mine<T: Send + 'static>(
    store: &Store,
    f: impl for<'t, 'x> FnOnce(&arca::AthanorTx<'t, 'x>) -> Result<T, StoreError> + Send + 'static,
) -> Result<T, StoreError> {
    let done = store.write(Lane::Normal, move |tx| {
        f(&tx.athanor(&testkit::athanor(tx, ids().0)))
    });
    done.await
}

async fn ours<T: Send + 'static>(
    store: &Store,
    who: PersonId,
    f: impl for<'t, 'x> FnOnce(&SharedTx<'t, 'x>) -> Result<T, StoreError> + Send + 'static,
) -> Result<T, StoreError> {
    let done = store.write(Lane::Normal, move |tx| {
        f(&tx.shared(&testkit::seated(tx, ids().1, who)))
    });
    done.await
}

#[tokio::test]
async fn what_a_row_holds_is_read_back_until_it_is_let_go_of() {
    let placed = Placed::new().await;
    let in_memory = home(&testkit::clock()).await;
    for store in [placed.store(), &in_memory.store] {
        let blobs = unlimited(store);
        let kept = keep(&blobs, store, 1, b"a file").await.unwrap();
        assert_eq!((kept.scope, kept.size), (athanor_scope(), 6));
        assert_eq!(kept.digest, Digest::of(b"a file"));
        // What the row says is all there is to find it by.
        let said: Option<Body> = mine(store, |rows| rows.one(ATTACHED, seq(1)))
            .await
            .unwrap();
        assert_eq!(said, Some(Body(kept.digest.to_string())));
        assert_eq!(blobs.read(&kept).await.unwrap(), b"a file");
        assert_eq!(store.collect().await, Ok(0));
        assert_eq!(blobs.read(&kept).await.unwrap(), b"a file");

        let elsewhere = BlobRef {
            scope: thread_scope(),
            ..kept
        };
        let missing = (Class::NotFound, Reason::new("blob_not_found"));
        assert_eq!(reason(blobs.read(&elsewhere).await), missing);
        mine(store, |rows| detach(rows, 1)).await.unwrap();
        // Nobody reads it from then on, though its bytes are there still.
        assert_eq!(reason(blobs.read(&kept).await), missing);
        assert_eq!(store.collect().await, Ok(1));
        assert_eq!(store.collect().await, Ok(0));
    }
    assert_eq!(placed.files(), [""; 0]);
}

#[tokio::test]
async fn a_blob_is_for_its_homes_user_alone_and_leaves_nothing_beside_it() {
    let placed = Placed::new().await;
    let store = placed.store();
    keep(&unlimited(store), store, 1, b"a file").await.unwrap();
    let kept = file(athanor_scope(), b"a file");
    assert_eq!(placed.files(), [kept.as_str()]);
    let blobs = placed.folder.join("blobs");
    let mode = |path: &Path| path.metadata().unwrap().permissions().mode() & 0o777;
    assert_eq!(mode(&blobs), 0o700);
    assert_eq!(mode(blobs.join(&kept).parent().unwrap()), 0o700);
    assert_eq!(mode(&blobs.join(&kept)), 0o600);
}

/// Both offer the very same bytes. There is one file, each is charged for
/// it, and it goes with whichever offer ends last.
#[tokio::test]
async fn bytes_two_members_hold_stay_until_both_let_go_in_either_order() {
    const BYTES: &[u8] = b"the same photograph";
    let size = BYTES.len() as u64;
    let bytes = file(thread_scope(), BYTES);
    for first in [0, 1] {
        let placed = Placed::new().await;
        let in_memory = home(&testkit::clock()).await;
        for (store, on_disk) in [(placed.store(), true), (&in_memory.store, false)] {
            // Enough for this once, and for nothing else.
            let blobs = blobs(store, CapacityCeiling::At(size));
            let mut kept = None;
            for (seq, (person, payer)) in (0..).zip(members()) {
                let charge = blobs.charge(payer, size).await.unwrap();
                assert_eq!((charge.payer(), charge.bytes()), (payer, size));
                let staged = blobs.stage(thread_scope(), &charge, BYTES.to_owned());
                let staged = staged.await.unwrap();
                let offered = ours(store, person, move |rows| attach(rows, seq, staged, charge));
                kept = Some(offered.await.unwrap());
            }
            let kept = kept.unwrap();
            let full = (Class::Forbidden, Reason::new("storage_quota_reached"));
            for (_, payer) in members() {
                assert_eq!(reason(blobs.charge(payer, 1).await), full);
            }
            for (left, who) in [(1, first), (0, 1 - first)] {
                assert_eq!(blobs.read(&kept).await.unwrap(), BYTES);
                if on_disk {
                    assert_eq!(placed.files(), [bytes.as_str()]);
                }
                let seq = i64::try_from(who).unwrap();
                let (person, payer) = members()[who];
                ours(store, person, move |rows| detach(rows, seq))
                    .await
                    .unwrap();
                // Its own payer has the room again, and the other not.
                assert!(blobs.charge(payer, size).await.is_ok());
                let (_, others) = members()[1 - who];
                let still = blobs.charge(others, size).await.is_err();
                assert_eq!(still, left == 1, "{who} let go");
                assert_eq!(store.collect().await, Ok(1 - left));
            }
            if on_disk {
                assert_eq!(placed.files(), [""; 0]);
            }
        }
    }
}

#[tokio::test]
async fn one_charge_covers_both_copies_of_a_move_and_no_third() {
    let store = home(&testkit::clock()).await.store;
    let blobs = blobs(&store, CapacityCeiling::At(12));
    let payer = ids().0;
    let mut charge = blobs.charge(payer, 12).await.unwrap();
    // The payer has nothing left while it is held, though nothing is stored.
    let full = (Class::Forbidden, Reason::new("storage_quota_reached"));
    assert_eq!(reason(blobs.charge(payer, 1).await), full);
    let second = charge.part(6).unwrap();
    assert_eq!((charge.bytes(), second.bytes()), (6, 6));
    let custody = blobs.stage(athanor_scope(), &charge, b"a file".to_vec());
    let custody = custody.await.unwrap();
    // It was for these two, and is not good for more.
    let uncharged = (Class::Internal, Reason::new("storage_not_charged"));
    let third = blobs.stage(athanor_scope(), &charge, b"x".to_vec()).await;
    assert_eq!(reason(third), uncharged);
    assert_eq!(reason(charge.part(1)), uncharged);
    let accepted = mine(&store, move |rows| attach(rows, 1, custody, charge));
    accepted.await.unwrap();
    assert_eq!(reason(blobs.charge(payer, 1).await), full);
    let placed = blobs.stage(athanor_scope(), &second, b"a file".to_vec());
    let placed = placed.await.unwrap();
    let completed = mine(&store, move |rows| {
        attach(rows, 2, placed, second)?;
        detach(rows, 1)
    });
    completed.await.unwrap();
    // The one that is left is charged once.
    assert_eq!(reason(blobs.charge(payer, 7).await), full);
    assert!(blobs.charge(payer, 6).await.is_ok());
    assert_eq!(store.collect().await, Ok(0));
}

#[tokio::test]
async fn a_payer_is_charged_no_more_than_their_ceiling_whoever_asks_at_once() {
    let store = home(&testkit::clock()).await.store;
    let payer = ids().0;
    let limited = blobs(&store, CapacityCeiling::At(10));
    let (one, two) = tokio::join!(limited.charge(payer, 6), limited.charge(payer, 6));
    assert_eq!(one.is_ok() as u8 + two.is_ok() as u8, 1);
    // Each payer has a ceiling of their own.
    assert!(limited.charge(other(), 10).await.is_ok());
    // What nobody drew is given back.
    drop((one, two));
    assert!(limited.charge(payer, 10).await.is_ok());
    assert!(limited.charge(payer, 11).await.is_err());
    assert!(limited.charge(payer, u64::MAX).await.is_err());
    // At zero nothing may start, however small.
    let none = blobs(&store, CapacityCeiling::At(0));
    assert!(none.charge(payer, 0).await.is_err());
    assert!(unlimited(&store).charge(payer, 1 << 50).await.is_ok());
}

/// It would be collected as if it had been let go of.
#[tokio::test]
async fn a_blob_no_row_refers_to_is_not_published() {
    let store = home(&testkit::clock()).await.store;
    let blobs = unlimited(&store);
    let staged = |bytes: &'static [u8]| {
        let blobs = &blobs;
        async move {
            let charge = blobs.charge(ids().0, bytes.len() as u64).await.unwrap();
            let staged = blobs.stage(athanor_scope(), &charge, bytes.to_owned());
            (staged.await.unwrap(), charge)
        }
    };
    let (lost, charge) = staged(b"lost").await;
    let published = mine(&store, move |rows| {
        rows.publish_blob(lost, holder("nobody"), charge)
    });
    assert_eq!(published.await, Err(StoreError::Internal));
    // One of another scope refers to its own scope's and not to this.
    let (lost, charge) = staged(b"lost").await;
    let published = store.write(Lane::Normal, move |tx| {
        let digest = lost.blob().digest.to_string();
        refer(&tx.athanor(&testkit::athanor(tx, other())), 1, &digest)?;
        let grant = testkit::athanor(tx, ids().0);
        tx.athanor(&grant)
            .publish_blob(lost, holder("nobody"), charge)
    });
    assert_eq!(published.await, Err(StoreError::Internal));
    // One that is let go of in the same transaction needs none.
    let (brief, charge) = staged(b"brief").await;
    let published = mine(&store, move |rows| {
        rows.publish_blob(brief, holder("brief"), charge)?;
        rows.release_blob(holder("brief"))
    });
    assert_eq!(published.await, Ok(()));
    assert_eq!(store.collect().await, Ok(2));
}

#[tokio::test]
async fn what_was_staged_is_published_where_and_for_whom_it_was_and_nowhere_else() {
    let clock = testkit::clock();
    let (here, elsewhere) = (home(&clock).await.store, home(&clock).await.store);
    let blobs = unlimited(&here);
    let of = async |payer: AthanorId| {
        let charge = blobs.charge(payer, 1).await.unwrap();
        let staged = blobs.stage(athanor_scope(), &charge, b"a".to_vec());
        (staged.await.unwrap(), charge)
    };
    // In another scope.
    let (staged, charge) = of(ids().0).await;
    let wrong = ours(&here, ids().2, move |rows| attach(rows, 1, staged, charge));
    assert_eq!(wrong.await, Err(StoreError::Internal));
    // In another opening.
    let (staged, charge) = of(ids().0).await;
    let wrong = mine(&elsewhere, move |rows| attach(rows, 1, staged, charge));
    assert_eq!(wrong.await, Err(StoreError::Internal));
    // On another's charge.
    let ((staged, _own), (_, others)) = (of(ids().0).await, of(other()).await);
    let wrong = mine(&here, move |rows| attach(rows, 1, staged, others));
    assert_eq!(wrong.await, Err(StoreError::Internal));
    // As what it is called while nobody holds it.
    let (staged, charge) = of(ids().0).await;
    let wrong = mine(&here, move |rows| {
        rows.publish_blob(staged, holder("staged:x"), charge)
    });
    assert_eq!(wrong.await, Err(StoreError::Internal));
    // The control.
    let (staged, charge) = of(ids().0).await;
    let right = mine(&here, move |rows| attach(rows, 1, staged, charge));
    assert!(right.await.is_ok());
}

#[tokio::test]
async fn a_transaction_that_comes_to_nothing_holds_and_lets_go_of_nothing() {
    let placed = Placed::new().await;
    let store = placed.store();
    let blobs = unlimited(store);
    let kept = keep(&blobs, store, 1, b"kept").await.unwrap();
    let undone = mine(store, |rows| {
        detach(rows, 1)?;
        Err::<(), _>(StoreError::Unavailable)
    });
    assert!(undone.await.is_err());
    let charge = blobs.charge(ids().0, 4).await.unwrap();
    let staged = blobs.stage(athanor_scope(), &charge, b"lost".to_vec());
    let staged = staged.await.unwrap();
    // Somebody has it still.
    assert_eq!(store.collect().await, Ok(0));
    let undone = mine(store, move |rows| {
        attach(rows, 2, staged, charge)?;
        Err::<(), _>(StoreError::Unavailable)
    });
    assert!(undone.await.is_err());
    assert_eq!(store.collect().await, Ok(1));
    assert_eq!(placed.files(), [file(athanor_scope(), b"kept")]);
    assert_eq!(blobs.read(&kept).await.unwrap(), b"kept");
}

/// Whoever stages and stops waiting leaves nothing that stays.
#[tokio::test]
async fn a_staging_nobody_waits_for_is_collected() {
    let placed = Placed::new().await;
    let store = placed.store();
    let blobs = unlimited(store);
    let charge = blobs.charge(ids().0, 4).await.unwrap();
    let mut staging = Box::pin(blobs.stage(athanor_scope(), &charge, b"left".to_vec()));
    let begun =
        std::future::poll_fn(|cx| std::task::Poll::Ready(staging.as_mut().poll(cx).is_pending()));
    begun.await;
    drop(staging);
    // It ends by itself, and the collector finds it whenever that is.
    let gone = async { while store.collect().await != Ok(1) {} };
    soon(gone).await;
    assert_eq!(placed.files(), [""; 0]);
}

#[tokio::test]
async fn a_holder_that_holds_the_same_bytes_again_is_charged_once() {
    let store = home(&testkit::clock()).await.store;
    let blobs = blobs(&store, CapacityCeiling::At(10));
    let bytes = || b"12345".to_vec();
    for round in 0..3 {
        let charge = blobs.charge(ids().0, 5).await.unwrap();
        let staged = blobs.stage(athanor_scope(), &charge, bytes()).await;
        let staged = staged.unwrap();
        let again = mine(&store, move |rows| {
            // Let go of or not, before it is held again.
            if round == 1 {
                rows.release_blob(holder("file"))?;
            }
            let blob = rows.publish_blob(staged, holder("file"), charge)?;
            if round == 0 {
                refer(rows, 1, &blob.digest.to_string())?;
            }
            Ok(blob)
        });
        let blob = again.await.unwrap();
        assert_eq!(store.collect().await, Ok(0));
        assert_eq!(blobs.read(&blob).await.unwrap(), bytes());
    }
    assert!(blobs.charge(ids().0, 5).await.is_ok());
    assert!(blobs.charge(ids().0, 6).await.is_err());
}

#[tokio::test]
async fn the_collector_finds_what_no_row_holds_however_it_came_to_be() {
    let placed = Placed::new().await;
    let store = placed.store();
    let blobs = unlimited(store);
    let kept = keep(&blobs, store, 1, b"kept").await.unwrap();
    // A domain that deleted its row and did not say what the row held.
    keep(&blobs, store, 2, b"forgotten").await.unwrap();
    mine(store, |rows| rows.run(DROP, seq(2)).map(drop))
        .await
        .unwrap();
    // What an opening staged that is gone.
    let charge = blobs.charge(ids().0, 5).await.unwrap();
    let staged = blobs.stage(athanor_scope(), &charge, b"stale".to_vec());
    std::mem::forget(staged.await.unwrap());
    drop((charge, blobs));
    // What it was writing then, and what it wrote and had no row for.
    let folder = placed.folder.join("blobs");
    std::fs::write(folder.join("staging/half"), "ha").unwrap();
    let stray = folder.join(file(thread_scope(), b"stray"));
    std::fs::create_dir(stray.parent().unwrap()).unwrap();
    std::fs::write(&stray, "stray").unwrap();
    assert_eq!(placed.files().len(), 5);
    let placed = placed.again().await;
    let store = placed.store();
    assert_eq!(placed.files().len(), 4);
    assert_eq!(store.collect().await, Ok(3));
    assert_eq!(placed.files(), [file(athanor_scope(), b"kept")]);
    assert!(!stray.parent().unwrap().exists());
    assert_eq!(unlimited(store).read(&kept).await.unwrap(), b"kept");
}

/// More than one page of rows and of files, half of which are held.
#[tokio::test]
async fn the_collector_goes_through_all_there_is_a_little_at_a_time() {
    let store = home(&testkit::clock()).await.store;
    let blobs = unlimited(&store);
    const MANY: i64 = 600;
    let mut kept = Vec::new();
    for number in 0..MANY {
        kept.push(
            keep(&blobs, &store, number, &number.to_le_bytes())
                .await
                .unwrap(),
        );
    }
    assert_eq!(store.collect().await, Ok(0));
    let half = mine(&store, |rows| {
        (0..MANY).step_by(2).try_for_each(|number| {
            // Said of some, and left to be found of others.
            if number % 4 == 0 {
                detach(rows, number)
            } else {
                rows.run(DROP, seq(number)).map(drop)
            }
        })
    });
    half.await.unwrap();
    assert_eq!(store.collect().await, Ok(300));
    for (number, blob) in kept.iter().enumerate() {
        assert_eq!(blobs.read(blob).await.is_ok(), number % 2 == 1, "{number}");
    }
}

#[tokio::test]
async fn a_purge_lets_go_of_a_scopes_blobs_and_of_no_others() {
    let placed = Placed::new().await;
    let store = &placed.store().clone();
    let blobs = unlimited(store);
    for number in 0..5 {
        keep(&blobs, store, number, &[number as u8]).await.unwrap();
    }
    let (person, payer) = members()[0];
    let charge = blobs.charge(payer, 1).await.unwrap();
    let staged = blobs.stage(thread_scope(), &charge, vec![1]).await.unwrap();
    let theirs = ours(store, person, move |rows| attach(rows, 1, staged, charge));
    let theirs = theirs.await.unwrap();
    let mut cap = placed.opening.cap;
    let mut rounds = 0;
    loop {
        let round = store.write(Lane::Control, move |tx| {
            let gone = PurgeCap::mint(&cap, tx, athanor_scope());
            let purge: PurgeTx<'_, '_> = tx.purge(&gone);
            Ok::<_, StoreError>((purge.rows::<NoteTables>(3)?, cap))
        });
        let (purged, back) = round.await.unwrap();
        (cap, rounds) = (back, rounds + 1);
        if purged == Purged::Done {
            break;
        }
    }
    // Five rows and five blobs, three at a time.
    assert_eq!(rounds, 4);
    assert_eq!(store.collect().await, Ok(5));
    let left = files_of(&placed.folder);
    assert_eq!(left, [file(thread_scope(), &[1])]);
    assert_eq!(blobs.read(&theirs).await.unwrap(), [1]);
}

#[tokio::test]
async fn bytes_the_disk_changed_are_not_given_out() {
    let placed = Placed::new().await;
    let store = placed.store();
    let blobs = unlimited(store);
    let kept = keep(&blobs, store, 1, b"as it was").await.unwrap();
    let on_disk = placed.folder.join("blobs").join(&placed.files()[0]);
    std::fs::write(&on_disk, b"as it is ").unwrap();
    let corrupt = (Class::Corrupt, Reason::new("store_corrupt"));
    assert_eq!(reason(blobs.read(&kept).await), corrupt);
    std::fs::remove_file(&on_disk).unwrap();
    assert_eq!(reason(blobs.read(&kept).await), corrupt);
}

/// An opening that lost the home neither stages, reads nor deletes.
#[tokio::test]
async fn an_opening_that_lost_the_home_is_no_longer_at_its_blobs() {
    let placed = Placed::new().await;
    let store = placed.store();
    let blobs = unlimited(store);
    let kept = keep(&blobs, store, 1, b"kept").await.unwrap();
    keep(&blobs, store, 2, b"gone").await.unwrap();
    mine(store, |rows| detach(rows, 2)).await.unwrap();
    let charge = blobs.charge(ids().0, 1).await.unwrap();
    placed.clock.pass_ms(15_000);
    let clock = &placed.clock;
    let next = testkit::opening_in(&placed.folder, None, DOMAINS, clock).unwrap();
    let lost = (Class::NotOwner, Reason::new("home_not_owned"));
    let staged = blobs.stage(athanor_scope(), &charge, vec![1]).await;
    assert_eq!(reason(staged), lost);
    assert_eq!(reason(blobs.read(&kept).await), lost);
    assert_eq!(store.collect().await, Err(StoreError::NotOwner));
    assert_eq!(placed.files().len(), 2);
    // The one that has it does.
    assert_eq!(next.store.collect().await, Ok(1));
    assert_eq!(unlimited(&next.store).read(&kept).await.unwrap(), b"kept");
}
