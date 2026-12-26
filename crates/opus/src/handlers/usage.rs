// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use prima::locus::pool::HolderKind;
use prima::task::BoxFuture;
use prima::{PersonId, Refusal};
use sanctum::Admitted;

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

/// What one person used, for an administrator.
fn theirs((person, took): (PersonId, Took)) -> Option<usage::Theirs> {
    Some(usage::Theirs {
        person,
        day: took.day,
        kind: usage::TheirsKind::of(took.kind)?,
        amount: took.amount,
    })
}

impl UsageHandlers for Opus {
    fn read(&self, call: Admitted<UsageRead>) -> BoxFuture<'_, Result<UsageReadAnswer, Refusal>> {
        Box::pin(self.sanctum.store().read(move |tx| {
            let rows = tx.athanor(&call.enter(tx)?);
            let (args, home) = (call.args(), tx.home());
            let until = args.until.unwrap_or_else(|| day_at(tx.now().0));
            let days = Days::upto(until, args.days.unwrap_or(DAYS));
            let me = arca::ScopedRead::scope(&rows);
            // Whoever administers a home does it themselves: what acts for
            // them is told what anyone is.
            let people = match call.administers(tx)? {
                true => Some(of_each(&home, me, days)?),
                false => None,
            };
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
                people: people.map(|each| each.into_iter().filter_map(theirs).collect()),
            })
        }))
    }
}
