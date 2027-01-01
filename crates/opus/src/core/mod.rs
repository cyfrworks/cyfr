// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The rules of Opus that need nothing but their arguments: no row, no
//! clock, no connection and nothing to wait for.

pub(crate) mod budget;
pub(crate) mod credential;
pub(crate) mod egress;
pub(crate) mod feed;
pub(crate) mod files;
pub(crate) mod fire;
mod line;
pub(crate) mod packs;
pub(crate) mod pictures;
pub(crate) mod program;
pub(crate) mod question;
pub(crate) mod run;
pub(crate) mod session;
pub(crate) mod shape;
pub(crate) mod storage;
pub(crate) mod told;
pub(crate) mod tools;
pub(crate) mod unsaid;
mod url;
pub(crate) mod usage;

pub(crate) use line::{Asked, Line, Standing, standing};
pub(crate) use url::{Url, authority};
