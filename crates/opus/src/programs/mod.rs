// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Programs a person runs apart from the home, and their sessions.
//!
//! A program is a command its person signed for, run by the backends service
//! of the home's Locus (`definitions`). A session of one is one process of
//! it, written down before it is asked for, held by one at a time, and ended
//! in one place (`sessions`). It is used at its terminal (`terminal`), as a
//! server of tools (`server`), as what a person's Aqua thinks with (`brain`)
//! or as the browser it uses (`browser`). What it asks a provider with a key
//! goes from here, and the program never has the key (`keys`).
//!
//! One opening of the home speaks for its programs to the service
//! (`controller`), which believes nobody else. A program that waits may sleep
//! with its virtual machine, and is gone on with only on the Locus's word that
//! it is where it was (`resume`). What is owed to the service
//! stays owed until it says that it is done: a process that is to end is a
//! row, and a folder that is to go is one the service has and no row keeps.

mod brain;
mod browser;
mod controller;
mod definitions;
mod environment;
mod held;
mod keys;
mod output;
mod packs;
mod resume;
pub(crate) mod rows;
mod server;
mod sessions;
mod terminal;
mod user;
mod yields;

use prima::{Class, Reason, Refusal};

use crate::Opus;
use crate::locus::backends::Code;

pub use brain::{
    Brain, BrainAccount, BrainAnswer, BrainAsks, BrainBegan, BrainBlock, BrainCall, BrainChoice,
    BrainCounts, BrainFailure, BrainField, BrainFormat, BrainLeft, BrainModel, BrainModels,
    BrainNo, BrainOption, BrainOver, BrainPost, BrainPosted, BrainProgram, BrainQuestion,
    BrainRefused, BrainReply, BrainRun, BrainSaid, BrainSession, BrainStart, BrainStatus,
    BrainStop, BrainTakes, BrainTool, BrainToolKind, BrainUpdated, BrainUse, BrainWoke,
};
pub use browser::{
    Browser, BrowserAct, BrowserAsk, BrowserFailed, BrowserFile, BrowserHears, BrowserLeft,
    BrowserOver, BrowserPage, BrowserPerson, BrowserSaid, BrowserTabBy, BrowserTabs,
};
pub(crate) use held::Held;
pub use sessions::{PROGRAMS_CHANGED, SESSION_ENDED, SESSION_ENDS};
pub(crate) use sessions::{ends_under, entering, holds, written_down};
pub use terminal::Acted;
pub use user::ProgramUser;

/// The programs of the home's people.
pub struct Programs<'o> {
    pub(crate) opus: &'o Opus,
}

const NO_PROGRAM: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("program_not_found"),
    "You have no program of this name.",
);
const NO_SESSION: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("session_not_found"),
    "The program has no such session.",
);
/// The service was not heard to do it, and may have.
const NOT_KNOWN: Refusal = Refusal::new(
    Class::Uncertain,
    Reason::new("program_uncertain"),
    "It is not known whether the program was given this.",
);
const UNANSWERED: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("programs_unavailable"),
    "Programs cannot be run just now.",
);
const BROKEN: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("program_not_run"),
    "Something went wrong.",
);

/// Why the service did not do something it was asked for a session that goes
/// on, for its person.
const fn not_done(code: Code) -> Refusal {
    let (class, reason, sentence) = match code {
        Code::Capacity => (
            Class::Unavailable,
            "program_no_room",
            "There is no room to run it just now. End something else, or try again later.",
        ),
        Code::HomeOverCap => (
            Class::Conflict,
            "program_folder_full",
            "The program's folder is full. Give it more room to run it again.",
        ),
        Code::ProgramFailed => (
            Class::Conflict,
            "program_failed",
            "The program ended badly too often. Change it to try again.",
        ),
        Code::HostsUnresolved => (
            Class::Unavailable,
            "program_hosts_not_found",
            "None of the hosts the program may reach was found.",
        ),
        Code::Uncertain => return NOT_KNOWN,
        // A Locus that does not know the home, or not by what it signs with, is
        // one that is not there for it, and may be the next time.
        Code::Unauthorized
        | Code::Unavailable
        | Code::GuardUnavailable
        | Code::NonceCacheFull
        | Code::Replay => return UNANSWERED,
        _ => return BROKEN,
    };
    Refusal::new(class, Reason::new(reason), sentence)
}
