// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What Aqua's outbox records say. Each names what happened by its id, and
//! holds nothing a person wrote: whoever hears of it reads the row.

use prima::{MessageId, ThreadRef, TurnId};
use serde::{Deserialize, Serialize};

/// A message was committed, in the scope the record is of.
pub const MESSAGE_POSTED: &str = "aqua.message.posted";
/// A turn ended, in its person's athanor.
pub const TURN_ENDED: &str = "aqua.turn.ended";

/// What a `MESSAGE_POSTED` record says.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct MessagePosted {
    pub thread: ThreadRef,
    pub message: MessageId,
}

/// What a `TURN_ENDED` record says. Its revision is that of the carrying of
/// the turn that ended: one that goes on from a settled card ends again.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TurnEnded {
    pub turn: TurnId,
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
        let ended = TurnEnded {
            turn: TurnId::mint(1, [3; 10]),
        };
        assert_eq!(
            stored(&ended),
            r#"{"turn":"turn_00000000-0001-7303-8303-030303030303"}"#
        );
    }
}
