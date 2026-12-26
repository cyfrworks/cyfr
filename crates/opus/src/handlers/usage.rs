// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use std::collections::BTreeMap;

use arca::ReadTx;
use prima::locus::pool::HolderKind;
use prima::task::BoxFuture;
use prima::{AthanorId, PersonId, Refusal};
use sanctum::{Admitted, Sanctum};

use crate::Opus;
use crate::core::usage::{Days, day_at};
use crate::ops::{UsageHandlers, UsageRead, UsageReadAnswer, usage};
use crate::usage::{Took, of_each, of_one, of_others};

/// How many days are told of when nobody says how many.
const DAYS: u64 = 7;

/// A kind as each list of an answer has it. A runner that waits is nobody's,
/// and is in no list.
macro_rules! kind {
    ($of:ty) => {
        impl $of {
            fn of(kind: HolderKind) -> Option<Self> {
                Some(match kind {
                    HolderKind::Warm => return None,
                    HolderKind::Run => Self::Run,
                    HolderKind::Build => Self::Build,
                    HolderKind::Program => Self::Program,
                    HolderKind::Terminal => Self::Terminal,
                    HolderKind::Computer => Self::Computer,
                })
            }
        }
    };
}

kind!(usage::UsedKind);
kind!(usage::TheirsKind);

/// Whose each athanor of the home is, if `call` is made in `tx` by an
/// administrator of the home, and nothing if it is by anyone else.
///
/// Sanctum alone knows either, and it tells no other crate: nobody is taken
/// for an administrator here.
fn administered(
    sanctum: &Sanctum,
    tx: &ReadTx<'_>,
    call: &Admitted<UsageRead>,
) -> Result<Option<BTreeMap<AthanorId, PersonId>>, Refusal> {
    let _ = (sanctum, tx, call);
    Ok(None)
}

/// What each of `people` used, by who they are.
fn theirs(
    took: Vec<(AthanorId, Took)>,
    people: &BTreeMap<AthanorId, PersonId>,
) -> Vec<usage::Theirs> {
    let theirs = |(athanor, took): (AthanorId, Took)| {
        Some(usage::Theirs {
            person: *people.get(&athanor)?,
            day: took.day,
            kind: usage::TheirsKind::of(took.kind)?,
            program: took.program,
            amount: took.amount,
        })
    };
    took.into_iter().filter_map(theirs).collect()
}

impl UsageHandlers for Opus {
    fn read(&self, call: Admitted<UsageRead>) -> BoxFuture<'_, Result<UsageReadAnswer, Refusal>> {
        let sanctum = self.sanctum.clone();
        Box::pin(self.sanctum.store().read(move |tx| {
            let rows = tx.athanor(&call.enter(tx)?);
            let (args, home) = (call.args(), tx.home());
            let until = args.until.unwrap_or_else(|| day_at(tx.now().0));
            let days = Days::upto(until, args.days.unwrap_or(DAYS));
            let me = arca::ScopedRead::scope(&rows);
            // Whoever administers a home does it themselves: what acts for
            // them is told what anyone is.
            let people = match call.standing() {
                None => administered(&sanctum, tx, &call)?,
                Some(_) => None,
            };
            let people = people.map(|people| {
                let took = of_each(&home, me, days)?;
                Ok::<_, Refusal>(theirs(took, &people))
            });
            let used = |took: Took| {
                Some(usage::Used {
                    day: took.day,
                    kind: usage::UsedKind::of(took.kind)?,
                    program: took.program,
                    amount: took.amount,
                })
            };
            let total = |(day, amount)| usage::Total { day, amount };
            Ok(UsageReadAnswer::Usage {
                yours: of_one(&rows, days)?.into_iter().filter_map(used).collect(),
                others: of_others(&home, me, days)?.into_iter().map(total).collect(),
                people: people.transpose()?,
            })
        }))
    }
}

#[cfg(test)]
mod tests {
    use arca::testkit::{clock, opening_with_domains};
    use arca::{ScopedRead, StoreError};
    use sanctum::testing::people;

    use super::*;
    use crate::testkit::locus::pool::uses;
    use crate::usage::tests::athanors;

    /// An administrator is told of everyone but themselves by who they are,
    /// day and kind: of an athanor nobody says is anyone's, nothing.
    #[tokio::test]
    async fn an_administrator_is_told_of_each_person_and_of_no_program() {
        let domains = [sanctum::DOMAIN, compendium::DOMAIN, crate::DOMAIN];
        let store = opening_with_domains(&clock(), &domains).store;
        let [me, one, other] = athanors();
        for (of, day, kind, subject, amount) in [
            (me, 9, HolderKind::Run, "", 100),
            (one, 9, HolderKind::Run, "", 1),
            (one, 9, HolderKind::Program, "mcp_1", 4),
            (one, 9, HolderKind::Program, "mcp_2", 5),
            (one, 8, HolderKind::Computer, "", 6),
            (one, 1, HolderKind::Computer, "", 7),
            (other, 9, HolderKind::Build, "", 3),
        ] {
            uses(&store, of, day, (kind, subject), amount)
                .await
                .unwrap();
        }
        let [_, person, gone] = people().seated;
        let mut everyone = BTreeMap::from([(one, person), (other, gone)]);
        let mut told = async || {
            let read = store.read(move |tx| {
                let mine = arca::testkit::athanor(tx, me);
                let me = tx.athanor(&mine).scope();
                of_each(&tx.home(), me, Days::upto(9, 7))
            });
            let took: Result<_, StoreError> = read.await;
            let told = theirs(took.unwrap(), &everyone);
            everyone.remove(&other);
            told
        };
        let of = |person, day, kind, amount| usage::Theirs {
            person,
            day,
            kind,
            program: None,
            amount,
        };
        let all = [
            of(person, 9, usage::TheirsKind::Program, 9),
            of(gone, 9, usage::TheirsKind::Build, 3),
            of(person, 9, usage::TheirsKind::Run, 1),
            of(person, 8, usage::TheirsKind::Computer, 6),
        ];
        assert!(told().await == all);
        let left: Vec<_> = all.into_iter().filter(|it| it.person == person).collect();
        assert!(told().await == left);
    }
}
