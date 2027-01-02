// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What Aqua's record of a message says. It names the message by its id, and
//! holds nothing a person wrote: whoever hears of it reads the row.

use prima::{MessageId, ThreadRef};
use serde::{Deserialize, Serialize};

/// A message was committed, in the scope the record is of.
pub const MESSAGE_POSTED: &str = "aqua.message.posted";

/// What a `MESSAGE_POSTED` record says.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct MessagePosted {
    pub thread: ThreadRef,
    pub message: MessageId,
}

#[cfg(test)]
mod tests {
    use prima::ThreadId;
    use prima::testkit::{read_back, stored};

    use super::*;

    #[test]
    fn a_record_is_written_as_ids_and_read_back() {
        let thread = ThreadRef::Own(ThreadId::mint(1, [1; 10]));
        let posted = MessagePosted {
            thread,
            message: MessageId::mint(1, [2; 10]),
        };
        let text = stored(&posted);
        assert_eq!(read_back::<MessagePosted>(&text), posted);
    }
}
