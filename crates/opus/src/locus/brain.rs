// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The brain wire: what the home and the driver of a program used as a
//! brain say to each other (`brain_wire.json`).
//!
//! Each way it is one JSON object a line, over a `run` session of the
//! backends role, which hands over whole lines. The home writes `Command`s
//! and reads `Event`s, and `Session` holds what may be said when: whoever
//! drives one passes it each line and the time, and writes what it answers.
//!
//! Every line that comes is the program's word, since the program runs as
//! the driver does and can write as it does. A line is read whole or not at
//! all: its members exactly its message's, each of its type and within its
//! bound. One that does not read ends the session. None of it is trusted
//! further than that, and nothing here prints what a line says.

pub(crate) mod command;
pub(crate) mod event;
pub(crate) mod question;
pub(crate) mod reason;
pub(crate) mod relay;
pub(crate) mod session;
#[cfg(test)]
mod tests;
pub(crate) mod value;

/// The wire's version. A driver names its own in its first line, and one of
/// another version is never written to.
pub(crate) const VERSION: u64 = 23;
/// The most bytes of one line, either way.
pub(crate) const MAX_LINE_BYTES: usize = 1_048_576;
/// The most values of one line, either way.
const MAX_LINE_VALUES: usize = 1 << 18;
pub(crate) const MAX_ID_BYTES: usize = 256;
/// The most bytes of what a run of the program's own tool does, and of a
/// program's words for why it stopped.
pub(crate) const MAX_DETAIL_BYTES: usize = 2_048;
/// The most bytes of each text of a question.
pub(crate) const MAX_QUESTION_BYTES: usize = 8_192;
/// The most options of a question, fields of a form and options of a field.
pub(crate) const MAX_OPTIONS: usize = 16;
/// How long a driver gives its program to name its version,
pub(crate) const VERSION_WAIT_MS: u64 = 60_000;
/// and the program's updater or installer to end.
pub(crate) const UPDATE_WAIT_MS: u64 = 600_000;
/// How long a driver takes for a whole status.
pub(crate) const STATUS_WAIT_MS: u64 = 50_000;
/// How long one takes to list its program's models.
pub(crate) const MODELS_WAIT_MS: u64 = 15_000;
/// The one word after a program's command, on a terminal, that runs its own
/// sign-in in its place. No message of the wire is a sign-in.
pub(crate) const SIGN_IN_WORD: &str = "cyfr-sign-in";

/// Why a line does not read.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Unread {
    /// It is no message, or one whose members are not its own.
    Unreadable,
    /// It names a message its side does not say.
    Unknown,
    TooLarge,
}

impl Unread {
    /// The reason as the wire's vectors name it.
    pub(crate) const fn word(self) -> &'static str {
        match self {
            Self::Unreadable => "unreadable",
            Self::Unknown => "unknown",
            Self::TooLarge => "too_large",
        }
    }
}
