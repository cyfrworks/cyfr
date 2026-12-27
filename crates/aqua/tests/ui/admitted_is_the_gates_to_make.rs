// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Only the Gate makes an admitted call: a message is posted by nothing
//! else.

use aqua::ops::{MessageSend, MessageSendArgs};

fn forge(args: MessageSendArgs) -> sanctum::Admitted<MessageSend> {
    sanctum::Admitted { args }
}

fn main() {}
