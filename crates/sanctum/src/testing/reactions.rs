// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How a test's gates decide for a consumer of records.

use super::*;
use crate::reactions::Reacting;

impl Reacting for Allow {}

impl Reacting for Refuse {}
