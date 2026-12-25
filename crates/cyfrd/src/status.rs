// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a home says to whoever supervises it: one JSON object a line, over
//! a pipe it was started with. A home nobody supervises says nothing.
//!
//! When the reader of that pipe is gone, so is the supervisor, and no home
//! runs on without one.

use std::fs::File;
use std::io::Write as _;

use prima::{Activation, Generation};
use serde::Serialize;
use tokio::io::Interest;
use tokio::net::unix::pipe::Sender;

use crate::description::descriptor;
use crate::opening::Stop;

/// The pipe, to write to, and the same one to be told by that its reader is
/// gone.
pub(crate) struct Status(Option<(File, Sender)>);

#[derive(Serialize)]
#[serde(tag = "t", rename_all = "snake_case")]
enum Line {
    Ready { activation: Activation },
    Exit { generation: Generation },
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

    /// The home is open, and lets people in.
    pub(crate) fn ready(&self, activation: Activation) {
        self.say(&Line::Ready { activation });
    }

    /// The home has closed cleanly, having let go of its folder.
    pub(crate) fn exit(&self, generation: Generation) {
        self.say(&Line::Exit { generation });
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
mod tests {
    use std::io::{BufRead as _, BufReader};
    use std::os::fd::AsRawFd as _;
    use std::time::Duration;

    use tokio::time::timeout;

    use super::*;

    #[tokio::test]
    async fn a_supervisor_is_told_in_lines_and_missed_once_it_is_gone() {
        let (read, write) = std::io::pipe().unwrap();
        let number = write.as_raw_fd().unsigned_abs();
        let status = Status::open(Some(number)).ok().unwrap();
        let activation = Activation::mint(1, [1; 10]);
        // At once, with nothing awaited in between.
        status.ready(activation);
        status.exit(Generation::new(7).unwrap());
        let mut lines = BufReader::new(&read).lines();
        let mut line = || lines.next().unwrap().unwrap();
        assert_eq!(
            line(),
            format!(r#"{{"t":"ready","activation":"{activation}"}}"#)
        );
        assert_eq!(line(), r#"{"t":"exit","generation":7}"#);

        let soon = Duration::from_millis(50);
        assert!(timeout(soon, status.reader_gone()).await.is_err());
        drop(read);
        let gone = timeout(Duration::from_secs(10), status.reader_gone());
        assert!(gone.await.is_ok());
        // What is said then is said to nobody, and stops nothing.
        status.ready(activation);
    }

    #[tokio::test]
    async fn a_home_nobody_supervises_misses_nobody() {
        let status = Status::open(None).ok().unwrap();
        status.ready(Activation::mint(1, [1; 10]));
        let soon = Duration::from_millis(20);
        assert!(timeout(soon, status.reader_gone()).await.is_err());
        let file = File::open("/proc/self/exe").unwrap();
        let refused = Status::open(Some(file.as_raw_fd().unsigned_abs()));
        assert!(matches!(refused, Err(Stop::Refused(_))));
    }
}
