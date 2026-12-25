// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What holds of every sequence, tried on many that nobody thought of. Each
//! is made from its number alone, so that one that fails is run again.

use std::collections::btree_map::Entry;
use std::collections::{BTreeMap, BTreeSet};
use std::sync::Arc;

use arca::{BlobRef, Changed, HolderId, Quota};
use prima::digest::Digest;
use prima::limits::CapacityCeiling;
use prima::task::BoxFuture;

use super::*;

/// Numbers that look like none was chosen (xorshift64*).
struct Dice(u64);

impl Dice {
    fn of(run: u64) -> Self {
        Self((run + 1).wrapping_mul(0x9e37_79b9_7f4a_7c15))
    }

    /// One below `sides`.
    fn roll(&mut self, sides: u64) -> u64 {
        self.0 ^= self.0 >> 12;
        self.0 ^= self.0 << 25;
        self.0 ^= self.0 >> 27;
        (self.0.wrapping_mul(0x2545_f491_4f6c_dd1d) >> 32) % sides
    }
}

const ATHANORS: usize = 2;
const PEOPLE_THERE: u8 = 3;

fn person(number: u8) -> PersonId {
    PersonId::mint(1, [20 + number; 10])
}

/// Two athanors, and two threads in which everyone sits.
fn place(number: usize) -> ScopeId {
    match number {
        0 => ScopeId::Athanor(ids().0),
        1 => ScopeId::Athanor(other()),
        _ => ScopeId::Shared(SharedThreadId::mint(1, [number as u8; 10])),
    }
}

/// What each scope should hold: its notes, and in a thread its offers, each
/// from one person to another.
#[derive(Default, Clone)]
struct Held {
    notes: BTreeMap<i64, String>,
    offers: BTreeMap<i64, (u8, u8)>,
}

/// Does one thing to `rows`, and to what is `held` there.
fn act(
    dice: &mut Dice,
    rows: &impl ScopedTx,
    held: &mut Held,
    seat: Option<u8>,
) -> Result<(), StoreError> {
    let number = 1 + dice.roll(4) as i64;
    let body = format!("word{} by {}", dice.roll(3), dice.roll(1_000));
    let there = held.notes.contains_key(&number);
    let said = [
        ("seq", Value::Integer(number)),
        ("body", Value::Text(&body)),
    ];
    let whether = |changed: Changed| assert_eq!(changed.0, u64::from(there));
    match dice.roll(6) {
        0 | 1 => match add(rows, number, &body) {
            Ok(()) => assert!(held.notes.insert(number, body.clone()).is_none()),
            Err(why) => assert_eq!(
                (why, there),
                (StoreError::Constraint { statement: "ADD" }, true)
            ),
        },
        2 => {
            whether(rows.run(EDIT, said)?);
            held.notes.entry(number).and_modify(|it| *it = body);
        }
        3 => {
            whether(rows.run(DROP, seq(number))?);
            held.notes.remove(&number);
        }
        4 => {
            rows.run(DROP_UNTAGGED, ())?;
            held.notes.clear();
        }
        _ => {
            let Some(me) = seat else {
                // An athanor has no offers, whoever asks for them.
                assert_eq!(rows.many::<_, Num>(OFFERS, ()), Err(StoreError::Internal));
                return Ok(());
            };
            let offer = [("offer", Value::Integer(number))];
            if dice.roll(2) == 0 {
                let mine = held
                    .offers
                    .get(&number)
                    .is_some_and(|(from, _)| *from == me);
                let gone = rows.run(WITHDRAW, offer)?;
                assert_eq!(gone.0, u64::from(mine));
                if mine {
                    held.offers.remove(&number);
                }
            } else if let Entry::Vacant(free) = held.offers.entry(number) {
                let to = dice.roll(PEOPLE_THERE.into()) as u8;
                let (from, recipient) = (person(me).to_string(), person(to).to_string());
                let offer = [
                    offer[0],
                    ("sender", Value::Text(&from)),
                    ("recipient", Value::Text(&recipient)),
                ];
                rows.run(OFFER, offer)?;
                free.insert((me, to));
            }
        }
    }
    Ok(())
}

/// Holds what `rows` shows, in every way there is to ask, to what is held.
fn shows(rows: &impl ScopedRead, held: &Held, seat: Option<u8>) -> Result<(), StoreError> {
    assert_eq!(notes(rows)?, held.notes.keys().copied().collect::<Vec<_>>());
    let count = held.notes.len() as i64;
    assert_eq!(rows.one(COUNT, ())?, Some(Num(count)));
    for number in 1..=4 {
        let body: Option<Body> = rows.one(BODY, seq(number))?;
        assert_eq!(
            body.map(|Body(body)| body),
            held.notes.get(&number).cloned()
        );
    }
    for word in ["word0", "word1", "word2"] {
        let found: Vec<Num> = rows.many(FIND, [("words", Value::Text(word))])?;
        let found: BTreeSet<_> = found.into_iter().map(|Num(number)| number).collect();
        let words = held.notes.iter().filter(|(_, body)| body.starts_with(word));
        assert_eq!(found, words.map(|(number, _)| *number).collect());
    }
    if let Some(me) = seat {
        let offers: Vec<Num> = rows.many(OFFERS, ())?;
        let mine = held
            .offers
            .iter()
            .filter(|(_, (from, to))| [from, to].contains(&&me));
        let mine: Vec<_> = mine.map(|(number, _)| Num(*number)).collect();
        assert_eq!(offers, mine);
    }
    Ok(())
}

/// Whatever is done in one scope, by whoever sits there, each other shows
/// what was done in it and nothing else; and what comes to nothing did
/// nothing.
#[tokio::test]
async fn no_sequence_shows_or_changes_another_scope() {
    for run in 0..40 {
        let store = home(&testkit::clock()).await.store;
        let mut held: [Held; 4] = std::array::from_fn(|_| Held::default());
        let mut dice = Dice::of(run);
        for step in 0..25 {
            let (mut next, before) = (held.clone(), held.clone());
            let (mut rolls, stays) = (Dice(dice.0), dice.roll(4) > 0);
            let done = store.write(Lane::Normal, move |tx| {
                for _ in 0..1 + rolls.roll(3) {
                    let (at, me) = (rolls.roll(4) as usize, rolls.roll(3) as u8);
                    match place(at) {
                        ScopeId::Athanor(athanor) => {
                            let grant = testkit::athanor(tx, athanor);
                            act(&mut rolls, &tx.athanor(&grant), &mut next[at], None)?;
                        }
                        ScopeId::Shared(thread) => {
                            let seat = testkit::seated(tx, thread, person(me));
                            act(&mut rolls, &tx.shared(&seat), &mut next[at], Some(me))?;
                        }
                    }
                }
                if stays {
                    Ok(next)
                } else {
                    Err(StoreError::Unavailable)
                }
            });
            held = match done.await {
                Ok(next) => next,
                Err(why) => {
                    assert!(
                        !stays && why == StoreError::Unavailable,
                        "{run} at {step}: {why}"
                    );
                    before
                }
            };
            let expected = held.clone();
            let read = store.read(move |tx| {
                for (at, held) in expected.iter().enumerate() {
                    match place(at) {
                        ScopeId::Athanor(athanor) => {
                            let grant = testkit::athanor(tx, athanor);
                            shows(&tx.athanor(&grant), held, None)?;
                        }
                        ScopeId::Shared(thread) => {
                            for me in 0..PEOPLE_THERE {
                                let seat = testkit::seated(tx, thread, person(me));
                                shows(&tx.shared(&seat), held, Some(me))?;
                            }
                        }
                    }
                }
                Ok::<_, StoreError>(())
            });
            assert_eq!(read.await, Ok(()), "{run} at {step}");
        }
        assert!(held.iter().any(|held| !held.notes.is_empty()) || run > 0);
    }
}

struct Ceiling(u64);

impl Quota for Ceiling {
    fn ceiling(&self, _payer: AthanorId) -> BoxFuture<'_, Result<CapacityCeiling, Refusal>> {
        Box::pin(async { Ok(CapacityCeiling::At(self.0)) })
    }
}

/// Whoever holds which bytes, in any order: they are there for as long as
/// one does, are gone once none does, and each payer is charged for what
/// their own hold.
#[tokio::test]
async fn bytes_are_kept_exactly_while_somebody_holds_them() {
    const LIMIT: u64 = 1_000;
    // Each as long as no other, so that a sum says which they are.
    let bytes = |which: u64| vec![which as u8; 1 << which];
    let scopes: [ScopeId; 3] = [0, 1, 2].map(place);
    for run in 0..30 {
        let clock = testkit::clock();
        let folder = Folder::new();
        // Some of them in a folder, whose files are looked at too. Those wait
        // for the disk.
        let on_disk = run % 15 == 0;
        let opening = if on_disk {
            let opening = testkit::opening_in(&folder, None, DOMAINS, &clock).unwrap();
            admitted(opening).await
        } else {
            home(&clock).await
        };
        let store = opening.store;
        let blobs = store.blobs(Arc::new(Ceiling(LIMIT)));
        let mut dice = Dice::of(run);
        // By its scope and its number: what a note holds, and who pays.
        let mut held: BTreeMap<(usize, i64), (u64, usize)> = BTreeMap::new();
        for step in 0..40 {
            let (at, number) = (dice.roll(3) as usize, dice.roll(5) as i64);
            let (which, payer) = (dice.roll(4), dice.roll(ATHANORS as u64) as usize);
            let (stays, says) = (dice.roll(4) > 0, dice.roll(3) > 0);
            let ScopeId::Athanor(pays) = place(payer) else {
                unreachable!("the first two are athanors");
            };
            let there = held.contains_key(&(at, number));
            // A holder that does not say it let go is found once nothing of
            // its scope refers to the same bytes, and until then is charged.
            let alike = |it: &(&(usize, i64), &(u64, usize))| {
                let mine = held.get(&(at, number)).map(|(which, _)| *which);
                it.0.0 == at && Some(it.1.0) == mine
            };
            let says = says || held.iter().filter(alike).count() > 1;
            let staged = if there {
                None
            } else {
                let charge = blobs.charge(pays, 1 << which).await.unwrap();
                let staged = blobs.stage(scopes[at], &charge, bytes(which)).await;
                Some((staged.unwrap(), charge))
            };
            let change = move |rows: &dyn Fn(
                Option<(arca::StagedBlob, arca::Charge)>,
            ) -> Result<(), StoreError>| {
                rows(staged)?;
                if stays {
                    Ok(())
                } else {
                    Err(StoreError::Unavailable)
                }
            };
            fn one(
                rows: &impl ScopedTx,
                number: i64,
                says: bool,
                staged: Option<(arca::StagedBlob, arca::Charge)>,
            ) -> Result<(), StoreError> {
                let holder = HolderId(number.to_string());
                let Some((staged, charge)) = staged else {
                    // One that does not say so is found by the collector.
                    rows.run(DROP, seq(number))?;
                    return if says {
                        rows.release_blob(holder)
                    } else {
                        Ok(())
                    };
                };
                let digest = rows.publish_blob(staged, holder, charge)?.digest;
                let row = [
                    ("seq", Value::Integer(number)),
                    ("body", Value::Text("")),
                    ("body_blob", Value::Text(&digest.to_string())),
                ];
                rows.run(ATTACH, row).map(drop)
            }
            let scope = scopes[at];
            let done = store.write(Lane::Normal, move |tx| match scope {
                ScopeId::Athanor(athanor) => {
                    let grant = testkit::athanor(tx, athanor);
                    change(&|staged| one(&tx.athanor(&grant), number, says, staged))
                }
                ScopeId::Shared(thread) => {
                    let seat = testkit::seated(tx, thread, person(0));
                    change(&|staged| one(&tx.shared(&seat), number, says, staged))
                }
            });
            assert_eq!(done.await.is_ok(), stays, "{run} at {step}");
            if stays {
                match there {
                    true => drop(held.remove(&(at, number))),
                    false => drop(held.insert((at, number), (which, payer))),
                }
            }
            // Before anything of the scope refers to the same bytes again.
            let unsaid = there && stays && !says;
            if dice.roll(3) > 0 && !unsaid {
                continue;
            }
            store.collect().await.unwrap();
            let kept: BTreeSet<_> = held
                .iter()
                .map(|((at, _), (which, _))| (*at, *which))
                .collect();
            for (at, which) in (0..3).flat_map(|at| (0..4).map(move |which| (at, which))) {
                let blob = BlobRef {
                    scope: scopes[at],
                    digest: Digest::of(&bytes(which)),
                    size: 1 << which,
                };
                let read = blobs.read(&blob).await;
                let expected = kept.contains(&(at, which)).then(|| bytes(which));
                assert_eq!(read.ok(), expected, "{run} at {step}: {which} in {at}");
            }
            if on_disk {
                assert_eq!(
                    blobs::files_of(&folder).len(),
                    kept.len(),
                    "{run} at {step}"
                );
            }
            for (payer, scope) in scopes.iter().enumerate().take(ATHANORS) {
                let ScopeId::Athanor(pays) = *scope else {
                    unreachable!("the first two are athanors");
                };
                let theirs = held.values().filter(|(_, by)| *by == payer);
                let left = LIMIT - theirs.map(|(which, _)| 1 << which).sum::<u64>();
                assert!(blobs.charge(pays, left).await.is_ok(), "{run} at {step}");
                assert!(
                    blobs.charge(pays, left + 1).await.is_err(),
                    "{run} at {step}"
                );
            }
        }
    }
}
