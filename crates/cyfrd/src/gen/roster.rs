// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Every operation and stream of the catalog, bound to whoever answers it.

use crate::roster::{Owners, Table};

include!(concat!(env!("OUT_DIR"), "/roster.rs"));
