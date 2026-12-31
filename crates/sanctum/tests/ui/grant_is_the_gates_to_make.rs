// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Only the Gate makes the right to read a stream.

use sanctum::ops::{SystemCards, SystemCardsSubject};

fn forge(subject: SystemCardsSubject) -> sanctum::Grant<SystemCards> {
    sanctum::Grant { subject }
}

fn main() {}
