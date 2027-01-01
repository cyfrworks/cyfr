// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a page is kept from by the windows the shell makes, tried on each
//! system as they run: by the screen's own pointer and keys, and seen on the
//! screen. Each try is a process of its own, so nothing one leaves open is in
//! the way of the next. On Linux the screen is that of a desktop of its own
//! (`tests/prism-app-proof/slice.sh`), and never that of whoever runs this.
#![forbid(unsafe_code)]

mod tries;

fn main() {
    if cfg!(target_os = "linux") && std::env::var_os("PRISM_WALL").is_none() {
        println!("tried at a desktop of its own: tests/prism-app-proof/slice.sh");
        return;
    }
    tries::main();
}
