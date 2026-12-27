// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a home says to whoever supervises it: one JSON object a line, over
//! a pipe it was started with. A home nobody supervises says nothing.
//!
//! When the reader of that pipe is gone, so is the supervisor, and no home
//! runs on without one.

use std::cell::RefCell;
use std::convert::Infallible;
use std::fs::File;
use std::io::{self, ErrorKind, Write as _};

use arca::WallTime;
use prima::{Activation, Generation};
use serde::Serialize;
use tokio::io::Interest;
use tokio::net::unix::pipe::Sender;
use tokio::sync::Notify;

use crate::description::{End, descriptor};
use crate::opening::Stop;

/// The pipe, for a home that somebody supervises.
pub(crate) struct Status(Option<Pipe>);

struct Pipe {
    to: File,
    /// The same, to wait by for room in it, and for its reader to be gone.
    waits: Sender,
    /// What it had no room for, in its order.
    left: RefCell<Vec<Line>>,
    /// Told once there is any.
    is_left: Notify,
}

impl Pipe {
    /// Writes what is left for as long as there is room. A line is written
    /// whole or not at all: a pipe takes so little in one piece.
    fn writes(&self) -> io::Result<()> {
        let mut left = self.left.borrow_mut();
        while let Some(line) = left.first() {
            let mut line = serde_json::to_vec(line)?;
            line.push(b'\n');
            match (&self.to).write(&line) {
                Err(why) if why.kind() == ErrorKind::WouldBlock => return Err(why),
                // One whose reader is gone is told to nobody (`reader_gone`).
                _ => drop(left.remove(0)),
            }
        }
        Ok(())
    }
}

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
        let to = descriptor(number, End::Written)?;
        let no_pipe = |_| Stop::Refused(format!("the description: status_fd {number} is no pipe"));
        let same = to.try_clone().map_err(no_pipe)?;
        Ok(Self(Some(Pipe {
            to,
            // From here on neither waits for the reader.
            waits: Sender::from_file(same).map_err(no_pipe)?,
            left: RefCell::default(),
            is_left: Notify::new(),
        })))
    }

    /// Says `line`, once the pipe has room for it (`delivers`). Whoever is
    /// behind is told what the home is at by then, and not what it was at
    /// meanwhile.
    pub(crate) fn say(&self, line: Line) {
        if let Some(pipe) = &self.0 {
            let passes = |line: &Line| matches!(line, Line::Busy {} | Line::Idle { .. });
            pipe.left.borrow_mut().retain(|line| !passes(line));
            pipe.left.borrow_mut().push(line);
            if pipe.writes().is_err() {
                pipe.is_left.notify_one();
            }
        }
    }

    /// Ready once all that was said is written.
    pub(crate) async fn is_told(&self) {
        if let Some(pipe) = &self.0 {
            while !pipe.left.borrow().is_empty() && pipe.waits.writable().await.is_ok() {
                let _ = pipe.waits.try_io(|| pipe.writes());
            }
        }
    }

    /// Writes what there was no room for as soon as there is.
    pub(crate) async fn delivers(&self) -> Infallible {
        loop {
            self.is_told().await;
            match &self.0 {
                Some(pipe) => pipe.is_left.notified().await,
                None => std::future::pending().await,
            }
        }
    }

    /// Whether anybody hears what is said.
    pub(crate) fn is_heard(&self) -> bool {
        self.0.is_some()
    }

    /// Ready once nobody reads what is said here. Never for a home nobody
    /// supervises.
    pub(crate) async fn reader_gone(&self) {
        if let Some(pipe) = &self.0
            && pipe.waits.ready(Interest::ERROR).await.is_ok()
        {
            return;
        }
        std::future::pending().await
    }
}

#[cfg(test)]
#[path = "../tests/unit/status.rs"]
mod tests;
