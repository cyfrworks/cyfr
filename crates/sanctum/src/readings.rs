// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Which readings of an account began before the home heard that it is closed.
//!
//! A reading waits for a directory, and others of the same account go on
//! meanwhile. One that began before the account was closed opens nothing once
//! that was heard, whether or not the home has met the account, and however
//! often it was opened and closed since. What is kept of an account is kept for
//! as long as a reading of it is under way, so accounts nobody has cost nothing.

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

#[derive(Default)]
pub(crate) struct Readings(Mutex<BTreeMap<String, UnderWay>>);

/// The readings of one account that are under way.
#[derive(Default)]
struct UnderWay {
    readings: usize,
    /// How often the account was closed since the first of them began.
    closings: u64,
}

impl Readings {
    fn held(&self) -> MutexGuard<'_, BTreeMap<String, UnderWay>> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Begins a reading of `account`, before anything it goes by is looked at:
    /// the home's own rows, and what the directory answers.
    pub(crate) fn begin(self: &Arc<Self>, account: &str) -> Arc<Began> {
        let mut held = self.held();
        let under_way = held.entry(account.to_owned()).or_default();
        under_way.readings += 1;
        Arc::new(Began {
            readings: self.clone(),
            account: account.to_owned(),
            closings: under_way.closings,
        })
    }

    /// Has every reading of `account` that is under way open nothing. The
    /// transaction that closes the account says so, and whatever a reading
    /// opens asks in one of its own (`Began::is_outdated`), so each comes
    /// before the other or after it. One that closes and does not commit has
    /// readings refused that could have stood, and they are made again.
    pub(crate) fn close(&self, account: &str) {
        if let Some(under_way) = self.held().get_mut(account) {
            under_way.closings += 1;
        }
    }
}

/// A reading that is under way, until this is dropped.
pub(crate) struct Began {
    readings: Arc<Readings>,
    account: String,
    closings: u64,
}

impl Began {
    /// Whether the account was closed since.
    pub(crate) fn is_outdated(&self) -> bool {
        let held = self.readings.held();
        let under_way = held.get(&self.account);
        under_way.is_none_or(|it| it.closings != self.closings)
    }
}

impl Drop for Began {
    fn drop(&mut self) {
        let mut held = self.readings.held();
        if let Some(under_way) = held.get_mut(&self.account) {
            under_way.readings -= 1;
            if under_way.readings == 0 {
                held.remove(&self.account);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_closing_outdates_what_began_before_it_and_nothing_of_another_account() {
        let readings = Arc::new(Readings::default());
        let (first, other) = (readings.begin("one"), readings.begin("other"));
        assert!(!first.is_outdated());
        readings.close("one");
        let second = readings.begin("one");
        let outdated = || [&first, &second, &other].map(|it| it.is_outdated());
        assert_eq!(outdated(), [true, false, false]);
        readings.close("one");
        assert_eq!(outdated(), [true, true, false]);
    }

    #[test]
    fn nothing_is_kept_of_an_account_no_reading_of_is_under_way() {
        let readings = Arc::new(Readings::default());
        for number in 0..1_000 {
            readings.close(&format!("nobody {number}"));
        }
        assert!(readings.held().is_empty());
        let (first, second) = (readings.begin("one"), readings.begin("one"));
        readings.close("one");
        drop(first);
        // What is left began before the closing yet.
        assert!(second.is_outdated());
        assert_eq!(readings.held().len(), 1);
        drop(second);
        assert!(readings.held().is_empty());
        assert!(!readings.begin("one").is_outdated());
    }
}
