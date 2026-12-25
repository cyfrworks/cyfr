// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A secret is no key of a map: nothing hashes one.

fn keyed<T: std::hash::Hash>(_key: &T) {}

fn main() {
    keyed(&prima::Secret::new(vec![1u8]));
}
