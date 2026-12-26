// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The rules of Opus that need nothing but their arguments: no row, no
//! clock, no connection and nothing to wait for.

pub(crate) mod budget;
pub(crate) mod egress;
mod line;
pub(crate) mod question;
pub(crate) mod run;
pub(crate) mod storage;
pub(crate) mod unsaid;
mod url;

pub(crate) use line::{Asked, Line, Standing, standing};
pub(crate) use url::Url;
