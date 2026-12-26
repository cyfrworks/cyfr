// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A handler takes what the Gate admitted, and never the arguments alone.

use sanctum::ops::{ChannelHandlers, ChannelPairArgs};

fn raw(home: &sanctum::Sanctum, args: ChannelPairArgs) {
    let _ = home.pair(args);
}

fn main() {}
