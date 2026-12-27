// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the host asks of the machine it is on: the time, and randomness.
//! Every rule takes both from here, so a test hands it a clock and a draw
//! of its own.

use std::time::{SystemTime, UNIX_EPOCH};

/// Milliseconds since the Unix epoch.
pub type Millis = u64;

pub trait Clock: Send + Sync {
    fn now(&self) -> Millis;
}

/// Random bytes nobody can foretell.
pub trait Draw: Send + Sync {
    fn fill(&self, bytes: &mut [u8]);
}

impl dyn Draw + '_ {
    pub fn bytes<const N: usize>(&self) -> [u8; N] {
        let mut bytes = [0; N];
        self.fill(&mut bytes);
        bytes
    }
}

/// The machine's own clock.
pub struct SystemClock;

impl Clock for SystemClock {
    fn now(&self) -> Millis {
        let since = SystemTime::now().duration_since(UNIX_EPOCH);
        since.map_or(0, |since| {
            u64::try_from(since.as_millis()).unwrap_or(u64::MAX)
        })
    }
}

/// The machine's own randomness.
pub struct SystemDraw;

impl Draw for SystemDraw {
    /// A machine that has none to give can hold no key and make no token,
    /// so nothing goes on without it.
    fn fill(&self, bytes: &mut [u8]) {
        getrandom::fill(bytes).expect("the system draws random bytes");
    }
}
