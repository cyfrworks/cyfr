// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use prima::Generation;

use super::*;
use crate::locus::attempt_id;

#[test]
fn a_runner_that_a_locus_names_nothing_of_is_gone_with_all_it_had() {
    let home = HomeId::mint([1; 10]);
    let claimed = |run: u8, runner: &str| Claimed {
        run: RunId::mint(1, [run; 10]),
        fence: Generation::FIRST,
        runner: runner.to_owned(),
        athanor: prima::AthanorId::mint(1, [1; 10]),
    };
    // The second has a run that the first of its runs began.
    let held = [claimed(1, "one"), claimed(2, "two"), claimed(3, "two")];
    let named = |run: u8, fence: u64| attempt_id(home, RunId::mint(1, [run; 10]), fence);
    let run = |run: u8| (RunId::mint(1, [run; 10]), 1);
    assert_eq!(gone(home, &held, &[]), [run(1), run(2), run(3)]);
    assert_eq!(gone(home, &held, &[named(2, 1)]), [run(1)]);
    assert_eq!(gone(home, &held, &[named(1, 1)]), [run(2), run(3)]);
    // Another attempt of a run is not that one, nor is another home's.
    let other = attempt_id(HomeId::mint([2; 10]), RunId::mint(1, [2; 10]), 1);
    assert_eq!(gone(home, &held, &[named(2, 2), other]).len(), 3);
    // One that names no more than it may says nothing of the rest.
    let full = vec![named(9, 1); MAX_WELCOMED];
    assert_eq!(gone(home, &held, &full), []);
}

#[test]
fn the_wait_before_a_dial_is_between_the_least_and_the_most() {
    let (least, most) = AGAIN_AFTER_MS;
    let mut seen = BTreeSet::new();
    for _ in 0..1_000 {
        assert_eq!(again_after(least), Duration::from_millis(least));
        let wait = again_after(most).as_millis() as u64;
        assert!((least..=most).contains(&wait), "{wait}");
        seen.insert(wait);
    }
    assert!(seen.len() > 100, "{}", seen.len());
}
