// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Canvas's handlers on rows of a home's own store, behind the Gate that
//! ships: who is let in, seated and asked is decided by Sanctum's rows.

mod canvas {
    mod acts;
    mod answers;
    mod assets;
    mod bounds;
    mod conformance;
    mod destination;
    mod double;
    mod orders;
    mod presence;
    mod purge;
    mod reading;
    mod shared;
    pub(crate) mod support;
}
