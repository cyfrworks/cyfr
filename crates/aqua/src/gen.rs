// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The operations and streams this crate owns, generated from
//! `contracts/catalog/`. The build script finds the fragments beside this
//! file, so adding a family touches nothing here.

include!(concat!(env!("OUT_DIR"), "/gen.rs"));
