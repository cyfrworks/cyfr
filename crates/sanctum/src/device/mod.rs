// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What one end of a person's sign-in alone reads: the app's own passkey
//! sign-in on the account service's page, and the recovery code a person
//! keeps. What a home and a device both read is `prima::device`.

pub mod app_sign_in;
pub mod recovery;

#[cfg(test)]
#[path = "../../tests/vectors/mod.rs"]
mod vectors;
