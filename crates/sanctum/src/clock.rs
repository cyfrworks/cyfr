// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the home holds to a time in its own memory, by a clock that may be put back.

/// Whether what ends at `until`, and was given `lasts` and no more, holds at `now`. One
/// that ends further off than that is over: the clock was put back since, and it would
/// go on for longer than was said.
pub(crate) const fn holds(now: u64, until: u64, lasts: u64) -> bool {
    now < until && until - now <= lasts
}
