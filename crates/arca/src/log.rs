// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The home's log, as the store says a line of it: off whoever says it.

use std::io::Write;
use std::sync::OnceLock;
use std::sync::mpsc::{SyncSender, sync_channel};
use std::thread;

/// How many lines wait to be written at most. One that finds no room is lost.
const WAITING: usize = 64;

/// Where the store says a line of the home's log. A thread of its own writes
/// them, so whoever says one waits for nothing and is told nothing: a log
/// that nobody reads, or that cannot be written, changes no answer and holds
/// up nobody. A line that finds no room, or no thread, is lost.
#[derive(Clone)]
pub(crate) struct Log(SyncSender<String>);

impl Log {
    /// The process's standard error, through one thread for all its homes.
    pub(crate) fn stderr() -> Self {
        static LOG: OnceLock<Log> = OnceLock::new();
        LOG.get_or_init(|| Self::to(std::io::stderr())).clone()
    }

    /// Whatever `sink` is, a line at a time.
    pub(crate) fn to(mut sink: impl Write + Send + 'static) -> Self {
        let (lines, said) = sync_channel::<String>(WAITING);
        let writes = move || {
            for line in said {
                // Nobody is there to be told that it could not be written.
                let _ = writeln!(sink, "{line}");
            }
        };
        // Without a thread nobody takes a line, and each is lost.
        drop(
            thread::Builder::new()
                .name("arca-log".to_owned())
                .spawn(writes),
        );
        Self(lines)
    }

    pub(crate) fn says(&self, line: String) {
        let _ = self.0.try_send(line);
    }
}

#[cfg(test)]
mod tests {
    use std::sync::mpsc::{Receiver, channel};
    use std::time::Duration;

    use super::*;

    /// A sink that hands on what it is written, or fails, or never returns.
    enum Sink {
        Hands(std::sync::mpsc::Sender<String>),
        Fails,
        Hangs(Receiver<()>),
    }

    impl Write for Sink {
        fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
            match self {
                Self::Hands(to) => drop(to.send(String::from_utf8_lossy(bytes).into_owned())),
                Self::Fails => return Err(std::io::ErrorKind::BrokenPipe.into()),
                // Until the test is over, which drops the other end.
                Self::Hangs(until) => drop(until.recv()),
            }
            Ok(bytes.len())
        }

        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }

    /// A line is written as it was said, with its end.
    #[test]
    fn a_line_is_written_by_a_thread_of_its_own() {
        let (to, written) = channel();
        Log::to(Sink::Hands(to)).says("arca: a line".to_owned());
        let mut line = String::new();
        while !line.ends_with('\n') {
            line += &written.recv_timeout(Duration::from_secs(20)).unwrap();
        }
        assert_eq!(line, "arca: a line\n");
    }

    /// Whoever says a line waits for nothing, though nobody takes what the
    /// log writes: more lines than wait at once are said, and the rest is
    /// lost. Nor is anybody told that a line could not be written.
    #[test]
    fn a_log_that_hangs_or_fails_holds_up_nobody() {
        let (_until, over) = channel();
        for sink in [Sink::Hangs(over), Sink::Fails] {
            let log = Log::to(sink);
            for nth in 0..4 * WAITING {
                log.says(format!("arca: line {nth}"));
            }
        }
    }
}
