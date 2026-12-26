// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How a test's gates decide of the vault.

use super::*;
use crate::vault::Keeping;

impl Keeping for Allow {}

impl Keeping for Refuse {}
