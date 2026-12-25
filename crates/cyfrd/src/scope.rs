// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Everything `cyfrd` does in the background, each part under a name and a
//! policy, ended in the reverse of the order it began.

use prima::task::{BoxFuture, Tasks, Work};

pub(crate) struct Scope {
    name: &'static str,
}

impl Scope {
    /// The scope every other is inside. A fault past its limit ends the
    /// process.
    pub(crate) fn root() -> Self {
        Self { name: "home" }
    }
}

impl Tasks for Scope {
    fn effect(&self, name: &'static str, work: BoxFuture<'static, ()>) {
        todo!()
    }

    fn run(&self, name: &'static str, work: Work) {
        todo!()
    }
}
