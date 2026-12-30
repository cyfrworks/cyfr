// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What reads `contracts/`: the generator of every language's side of the
//! catalog, and a home that answers by the catalog alone.
//!
//! The generator reads files under `contracts/` and nothing else: no clock,
//! network or environment. The same catalog gives the same bytes on any
//! machine. The tables of authority it holds a catalog to are those of the
//! tree it reads (`contracts/authority.json`), read each time a catalog is.
//! `diff` also reads the catalog as Git holds it at the revision named. No
//! program that ships has any of this.
#![forbid(unsafe_code)]

pub mod authority;
pub mod built;
pub mod diff;
pub mod digest;
pub mod emit;
pub mod load;
pub mod model;
mod refuse;
mod sha256;
pub mod shape;
pub mod stub_home;
pub mod tree;
pub mod written;
