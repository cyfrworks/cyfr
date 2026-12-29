// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What is kept of the counters of a home's Locus, how far its reports are
//! read, and how much of them anyone is told.
//!
//! What counts there says of each counter all there was since it started,
//! and gives every change of any of them the next number of one row. A
//! report is what changed after the number it is asked after. So a counter
//! read twice says what it said, and one after a new start of what counts is
//! another counter.

use prima::locus::instance;
use prima::locus::pool::HolderKind;
use prima::{AthanorId, HomeId};

const DAY_MS: u64 = 24 * 60 * 60 * 1_000;
/// How long a day is kept, that day among them.
const KEPT_DAYS: u64 = 90;
/// The most counters what counts in a Locus has at once.
pub(crate) const MAX_COUNTERS: u64 = 16_384;

/// One counter, as a report has it. Of what it says, this is what a home
/// keeps.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Counter {
    /// The number its last change took.
    pub(crate) rev: u64,
    /// Since 1970-01-01, by UTC.
    pub(crate) day: i64,
    /// Whose it is, as the wire writes an athanor.
    pub(crate) athanor: Option<String>,
    pub(crate) kind: HolderKind,
    /// What the role that counted knows it by, where it is one of several.
    pub(crate) subject: Option<String>,
    /// Mebibytes held, times the milliseconds they were held.
    pub(crate) mib_ms: u64,
}

/// What a home keeps of a counter.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Use {
    pub(crate) athanor: AthanorId,
    pub(crate) day: u64,
    pub(crate) kind: HolderKind,
    /// Empty for what is one of nothing.
    pub(crate) subject: String,
    /// Megabytes held, times the seconds they were held.
    pub(crate) amount: u64,
}

/// The day at `ms`, in Unix milliseconds.
pub(crate) const fn day_at(ms: u64) -> u64 {
    ms / DAY_MS
}

/// Some days, one after the other.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Days {
    pub(crate) first: u64,
    pub(crate) last: u64,
}

impl Days {
    /// `days` of them, up to `last` and that day among them.
    pub(crate) const fn upto(last: u64, days: u64) -> Self {
        Self {
            first: last.saturating_sub(days.saturating_sub(1)),
            last,
        }
    }

    /// Those a home keeps when it is `today`, and the next one: the clock of
    /// what counts may be ahead of the home's.
    pub(crate) const fn kept(today: u64) -> Self {
        Self {
            last: today.saturating_add(1),
            ..Self::upto(today, KEPT_DAYS)
        }
    }

    fn find(self, day: i64) -> Option<u64> {
        let day = u64::try_from(day).ok()?;
        (self.first..=self.last).contains(&day).then_some(day)
    }
}

/// The home and the athanor that `wire` says a counter is of.
fn whose(wire: &str) -> Option<(HomeId, AthanorId)> {
    let (home, athanor) = instance::decode(wire).ok()?;
    Some((home, AthanorId::parse(athanor).ok()?))
}

/// Whether `counter` is one that `home` may be told of: an athanor's that says
/// it is `home`'s, or nobody's. Whoever tells it any other tells homes of each
/// other.
pub(crate) fn is_told(counter: &Counter, home: HomeId) -> bool {
    let of = |wire: &str| whose(wire).is_some_and(|(of, _)| of == home);
    counter.athanor.as_deref().is_none_or(of)
}

/// What `home` keeps of `counter`, if it is of some work of an athanor that
/// says it is `home`'s, on one of `days`, and of anything that comes to an
/// amount. Whether the home has that athanor is its own to look up.
pub(crate) fn kept(counter: &Counter, home: HomeId, days: Days) -> Option<Use> {
    // What waits for a run is nobody's.
    if counter.kind == HolderKind::Warm {
        return None;
    }
    let (of, athanor) = whose(counter.athanor.as_deref()?)?;
    let amount = counter.mib_ms / 1_000;
    (of == home && amount > 0).then_some(Use {
        athanor,
        day: days.find(counter.day)?,
        kind: counter.kind,
        subject: counter.subject.clone().unwrap_or_default(),
        amount,
    })
}

/// How far a role's report was read.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Place {
    /// The start of what counts there that said so.
    pub(crate) boot: String,
    /// Every change up to this number was read.
    pub(crate) seen: u64,
}

/// What a page of a report is to whoever asked for it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Page {
    /// It goes on from where the last one ended. Its counters are kept, and
    /// everything up to this place is read then.
    Next(Place),
    /// What counts started again since the last page. The number asked after
    /// was of the start before, so this page may leave out what the new one
    /// counted first: nothing of it is kept, and the new start is read from
    /// this place.
    Anew(Place),
}

/// What the page that says it is of `boot` and ends with the change `last`
/// is, when it was asked for from `asked`.
pub(crate) fn follow(asked: Option<&Place>, boot: &str, last: Option<u64>) -> Page {
    let place = |seen| Place {
        boot: boot.to_owned(),
        seen,
    };
    match asked {
        Some(asked) if asked.boot != boot && asked.seen > 0 => Page::Anew(place(0)),
        // A page never goes back, whatever it says.
        Some(asked) => Page::Next(place(last.unwrap_or_default().max(asked.seen))),
        None => Page::Next(place(last.unwrap_or_default())),
    }
}

/// What `amount` of `people` together is told as, to someone who is none of
/// them. A total of one of them is that one's own use, so it is told of two
/// or more: in a home of two nobody is told anything of the other, on any
/// day, and nothing says whether there was anything to tell.
pub(crate) fn told_together(amount: u64, people: u64) -> Option<u64> {
    (people >= 2).then_some(amount)
}

/// As many whole days of `rows` as one answer of at most `most` holds. They
/// are in order of their day, the last first. A day that does not fit goes
/// with every day before it, and is there for whoever asks up to it. A day
/// that is more than an answer all alone is as much of it as fits.
pub(crate) fn whole_days<T>(mut rows: Vec<T>, day: impl Fn(&T) -> u64, most: usize) -> Vec<T> {
    if let Some(past) = rows.get(most) {
        let cut = day(past);
        let whole = rows.iter().take_while(|row| day(row) != cut).count();
        rows.truncate(if whole == 0 { most } else { whole });
    }
    rows
}

#[cfg(test)]
mod tests {
    use super::*;

    const TODAY: u64 = 20_000;

    fn home(n: u8) -> HomeId {
        HomeId::mint([n; 10])
    }

    fn counter(home: HomeId, kind: HolderKind) -> Counter {
        Counter {
            rev: 1,
            day: TODAY as i64,
            athanor: Some(format!("{home}/{}", AthanorId::mint(1, [3; 10]))),
            kind,
            subject: None,
            mib_ms: 5_000,
        }
    }

    #[test]
    fn a_home_keeps_its_own_counters_and_no_other() {
        let days = Days::kept(TODAY);
        let of = |change: &dyn Fn(&mut Counter)| {
            let mut counter = counter(home(1), HolderKind::Run);
            change(&mut counter);
            (is_told(&counter, home(1)), kept(&counter, home(1), days))
        };
        let mine = Use {
            athanor: AthanorId::mint(1, [3; 10]),
            day: TODAY,
            kind: HolderKind::Run,
            subject: String::new(),
            amount: 5,
        };
        assert_eq!(of(&|_| {}), (true, Some(mine)));
        for (why, told, change) in [
            (
                "another home's",
                false,
                &(|it: &mut Counter| {
                    it.athanor = counter(home(2), HolderKind::Run).athanor;
                }) as &dyn Fn(&mut Counter),
            ),
            ("nobody's", true, &|it| it.athanor = None),
            ("an athanor of no home", false, &|it| {
                it.athanor = Some(AthanorId::mint(1, [3; 10]).to_string());
            }),
            ("something else of this home", false, &|it| {
                it.athanor = Some(format!("{}/thr_1", home(1)));
            }),
            ("a runner that waits", true, &|it| {
                (it.athanor, it.kind) = (None, HolderKind::Warm);
            }),
            ("under a whole amount", true, &|it| it.mib_ms = 999),
        ] {
            assert_eq!(of(change), (told, None), "{why}");
        }
    }

    #[test]
    fn a_day_is_kept_for_so_long_and_from_a_day_ahead() {
        let on = |day: i64| {
            let counter = Counter {
                day,
                ..counter(home(1), HolderKind::Build)
            };
            kept(&counter, home(1), Days::kept(TODAY)).map(|it| it.day)
        };
        let first = TODAY - KEPT_DAYS + 1;
        for day in [first, TODAY, TODAY + 1] {
            assert_eq!(on(day as i64), Some(day));
        }
        for day in [i64::MIN, -1, 0, first as i64 - 1, TODAY as i64 + 2] {
            assert_eq!(on(day), None, "{day}");
        }
        // The first days there are.
        assert_eq!(Days::kept(0), Days { first: 0, last: 1 });
        assert_eq!(Days::upto(3, 31), Days { first: 0, last: 3 });
        assert_eq!(Days::upto(u64::MAX, 1).first, u64::MAX);
        assert_eq!((day_at(DAY_MS - 1), day_at(DAY_MS)), (0, 1));
    }

    #[test]
    fn an_amount_is_whole_at_the_most_a_counter_says() {
        let most = Counter {
            mib_ms: prima::json::MAX_SAFE_INTEGER,
            ..counter(home(1), HolderKind::Computer)
        };
        let kept = kept(&most, home(1), Days::kept(TODAY)).unwrap();
        assert_eq!(kept.amount, 9_007_199_254_740);
    }

    #[test]
    fn a_report_is_read_on_and_from_its_first_after_a_new_start() {
        let at = |boot: &str, seen| Place {
            boot: boot.to_owned(),
            seen,
        };
        for (why, asked, boot, last, page) in [
            ("the first ever", None, "a", Some(7), Page::Next(at("a", 7))),
            ("nothing ever", None, "a", None, Page::Next(at("a", 0))),
            (
                "what changed since",
                Some(at("a", 7)),
                "a",
                Some(9),
                Page::Next(at("a", 9)),
            ),
            (
                "nothing since",
                Some(at("a", 7)),
                "a",
                None,
                Page::Next(at("a", 7)),
            ),
            (
                "a page that goes back",
                Some(at("a", 7)),
                "a",
                Some(3),
                Page::Next(at("a", 7)),
            ),
            (
                "a new start",
                Some(at("a", 7)),
                "b",
                Some(9),
                Page::Anew(at("b", 0)),
            ),
            // It was asked for from the first, and is all of it.
            (
                "a new start before anything was counted",
                Some(at("a", 0)),
                "b",
                Some(9),
                Page::Next(at("b", 9)),
            ),
        ] {
            assert_eq!(follow(asked.as_ref(), boot, last), page, "{why}");
        }
    }

    #[test]
    fn a_total_is_told_of_two_or_more() {
        assert_eq!([0, 1, 2, 3].map(|n| told_together(5, n)), {
            [None, None, Some(5), Some(5)]
        });
    }

    #[test]
    fn an_answer_has_whole_days_and_the_last_ones() {
        let days = |rows: &[u64], most| whole_days(rows.to_vec(), |day| *day, most);
        assert_eq!(days(&[3, 3, 2, 1], 4), [3, 3, 2, 1]);
        assert_eq!(days(&[3, 3, 2, 2, 1], 4), [3, 3, 2, 2]);
        // Half of the second day would be read as all of it.
        assert_eq!(days(&[3, 3, 2, 2, 2], 4), [3, 3]);
        assert_eq!(days(&[3, 3, 3, 3, 3], 4), [3, 3, 3, 3]);
        assert_eq!(days(&[], 4), [0; 0]);
    }
}
