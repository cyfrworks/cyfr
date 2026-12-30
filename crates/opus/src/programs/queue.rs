// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A queue that is counted by what it takes counts its places before it has
//! them.

use std::collections::VecDeque;

/// How many places `queue` has once it keeps one more.
pub(super) fn places<T>(queue: &VecDeque<T>) -> usize {
    let places = queue.capacity();
    if places > queue.len() {
        places
    } else {
        (2 * places).max(4)
    }
}

/// Keeps `it` behind the others, in as many places as that says and no more.
pub(super) fn keeps<T>(queue: &mut VecDeque<T>, it: T) {
    queue.reserve_exact(places(queue) - queue.len());
    queue.push_back(it);
}
