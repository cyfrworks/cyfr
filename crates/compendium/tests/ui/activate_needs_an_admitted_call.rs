// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A version runs because somebody's admitted call chose it, and arguments
//! nobody admitted choose none.

use compendium::ops::EntryActivateArgs;

fn choose(entries: &compendium::Entries, args: EntryActivateArgs) {
    let _ = entries.activate(args);
}

fn main() {}
