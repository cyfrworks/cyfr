// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Only a signature that was used up makes a confirmation.

use prima::PersonId;
use prima::digest::Digest;
use sanctum::cards::Confirmed;

fn forge(person: PersonId, digest: Digest) -> Confirmed<'static> {
    Confirmed { person, digest }
}

fn main() {}
