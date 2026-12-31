// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Only the Gate makes an admitted call.

use sanctum::ops::{ChannelPair, ChannelPairArgs};

fn forge(args: ChannelPairArgs) -> sanctum::Admitted<ChannelPair> {
    sanctum::Admitted { args }
}

fn main() {}
