// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A secret is no text: it is neither written down as one nor shown.

use prima::secret::Secret;

fn remembers(secret: Secret<String>) -> aqua_memory::RecallQuery {
    aqua_memory::RecallQuery {
        words: secret,
        meaning: None,
        limit: 1,
    }
}

fn writes(secret: &Secret<String>) -> String {
    format!("{secret}")
}

fn main() {}
