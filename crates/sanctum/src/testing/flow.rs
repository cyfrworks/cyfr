// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How a test's gates decide of what is said aloud.

use super::*;
use crate::flow::Speaking;

impl Speaking for Allow {}

impl Speaking for Refuse {}
