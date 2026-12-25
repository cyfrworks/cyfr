// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a home says to whoever supervises it: one JSON object a line, over
//! a pipe it was started with. A home nobody supervises says nothing.
//!
//! When the reader of that pipe is gone, so is the supervisor, and no home
//! runs on without one.

use std::fs::File;
use std::io::Write as _;

use arca::WallTime;
use prima::{Activation, Generation};
use serde::Serialize;
use tokio::io::Interest;
use tokio::net::unix::pipe::Sender;

use crate::description::descriptor;
use crate::opening::Stop;

/// The pipe, to write to, and the same one to be told by that its reader is
/// gone.
pub(crate) struct Status(Option<(File, Sender)>);

/// What is said, as `contracts/vectors/host_control.json` has it. A member
/// that is not there is left out, and never null.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[cfg_attr(test, derive(serde::Deserialize))]
#[serde(tag = "t", rename_all = "snake_case", deny_unknown_fields)]
pub(crate) enum Line {
    /// The home is open. It is at work until it says that it rests.
    Ready { activation: Activation },
    /// It is at work again.
    Busy {},
    /// It rests: whoever supervises it may close it.
    Idle {
        /// When the next thing is due that it does by itself.
        #[serde(skip_serializing_if = "Option::is_none")]
        #[cfg_attr(test, serde(default, deserialize_with = "tests::there"))]
        next_wake: Option<WallTime>,
    },
    /// It has closed cleanly, and let go of its folder.
    Exit {
        #[serde(skip_serializing_if = "Option::is_none")]
        #[cfg_attr(test, serde(default, deserialize_with = "tests::there"))]
        next_wake: Option<WallTime>,
        /// The highest it held.
        generation: Generation,
    },
}

impl Status {
    /// Over the descriptor `number`, or none.
    pub(crate) fn open(number: Option<u32>) -> Result<Self, Stop> {
        let Some(number) = number else {
            return Ok(Self(None));
        };
        let opened = descriptor(number, File::options().write(true))?;
        let no_pipe = |_| Stop::Refused(format!("the description: status_fd {number} is no pipe"));
        let told = opened.try_clone().map_err(no_pipe)?;
        // From here on neither waits for the reader.
        let sender = Sender::from_file(told).map_err(no_pipe)?;
        Ok(Self(Some((opened, sender))))
    }

    /// Writes one line whole, or none of it: a pipe takes so little in one
    /// piece. A reader that is gone is found so by `reader_gone`.
    fn say(&self, line: &Line) {
        if let (Some((pipe, _)), Ok(mut line)) = (&self.0, serde_json::to_vec(line)) {
            line.push(b'\n');
            let mut pipe = pipe;
            let _ = pipe.write(&line);
        }
    }

    /// The home is open, and lets people in. Whoever hears it takes it to be
    /// at work until it says that it rests.
    pub(crate) fn ready(&self, activation: Activation) {
        self.say(&Line::Ready { activation });
    }

    /// The home is at work again, having said that it rests.
    #[cfg_attr(not(test), expect(dead_code, reason = "see `idle`"))]
    pub(crate) fn busy(&self) {
        self.say(&Line::Busy {});
    }

    /// The home rests, until `next_wake` if anything of its own is due.
    #[cfg_attr(
        not(test),
        expect(
            dead_code,
            reason = "no domain says yet whether a run or a consumer of its is at work, and a \
                      home that said it rests while one is would be closed under it"
        )
    )]
    pub(crate) fn idle(&self, next_wake: Option<WallTime>) {
        self.say(&Line::Idle { next_wake });
    }

    /// The home has closed cleanly, having let go of its folder.
    pub(crate) fn exit(&self, next_wake: Option<WallTime>, generation: Generation) {
        self.say(&Line::Exit {
            next_wake,
            generation,
        });
    }

    /// Ready once nobody reads what is said here. Never for a home nobody
    /// supervises.
    pub(crate) async fn reader_gone(&self) {
        if let Some((_, sender)) = &self.0
            && sender.ready(Interest::ERROR).await.is_ok()
        {
            return;
        }
        std::future::pending().await
    }
}

#[cfg(test)]
#[path = "../tests/unit/status.rs"]
mod tests;
