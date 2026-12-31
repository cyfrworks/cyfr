// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The links that bring a person back from the system's browser. Each is the
//! host's to read, and reaches no WebView: none goes by an event of the
//! framework's, which every WebView could hear.

/// The link the program was started with, as its one argument.
pub(crate) fn first() -> Option<String> {
    std::env::args().nth(1)
}
