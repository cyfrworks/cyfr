// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `cyfr-fixture`: what a real-stack proof starts from, written before the
//! programs that will be released open it (VERIFICATION §4.7).
//!
//! It goes through the doors a home has and no other. Whoever it puts in a
//! home comes in by their device's hello, with the setup token or an
//! invitation, and their account's log is verified as it is anywhere; what
//! they made they made through the Gate. So it writes no row a home would
//! refuse, and there are things it does not do:
//!
//! - It signs nobody in. A home it wrote has no session, and a proof signs in
//!   at the home itself, with the keys it is handed here.
//! - It holds no credential of anyone's. The teller makes its own keys when it
//!   first starts, and a proof stores a credential as its person does.
//!
//! Each command reads one JSON object on its standard input, closed: a member
//! it does not have is refused by name. It answers one line of JSON, and says
//! on its standard error why it did not, exit 1, or 64 on usage.
//!
//! ```text
//! cyfr-fixture cell       makes a home's folders and its description
//!   cell         the folder to make them in, from the root
//!   directory    the account directory's address
//!   description  whatever else home.json says (listeners, prism, seed, ...)
//!   policy       the teller's policy.json
//! cyfr-fixture accounts   makes accounts, or finds the ones it made
//!   file         where they are kept with their keys, for this user alone
//!   directory    the directory's address, which each account's log names
//!   stand_in     where the directory is written to, or left out for nowhere
//!   names        what the proof calls them
//! cyfr-fixture seed       writes the home's file, which must not be there yet
//!   cell         as above
//!   accounts     the file of the accounts
//!   administrator, people   who is in the home, by those names
//!   allowed      whom the door lets in, who have not come yet
//!   shared_threads   each { title, by, with }
//!   pairs        each two names, the first of whom opened the thread
//!   entries      each { person, entry, from }: a tincture's source folder
//! ```
#![forbid(unsafe_code)]

mod accounts;
mod cell;
mod home;
mod seed;
mod stand_in;

use std::fmt;
use std::io::Read as _;
use std::process::ExitCode;

use serde::de::DeserializeOwned;

const USAGE: &str = "usage: cyfr-fixture <cell, accounts or seed>, with its JSON on standard input";

/// Why a command did not do what it was asked.
#[derive(Debug)]
pub(crate) struct Failed(String);

impl fmt::Display for Failed {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

/// `why` something failed, behind what it was.
pub(crate) fn failed<E: fmt::Display>(what: impl fmt::Display) -> impl FnOnce(E) -> Failed {
    move |why| Failed(format!("{what}: {why}"))
}

/// So many bytes that nobody can guess.
pub(crate) fn random<const N: usize>() -> Result<[u8; N], Failed> {
    let mut drawn = [0; N];
    getrandom::fill(&mut drawn).map_err(failed("no random bytes"))?;
    Ok(drawn)
}

/// What the command was asked, from its standard input.
fn asked<T: DeserializeOwned>() -> Result<T, Failed> {
    let mut said = String::new();
    let read = std::io::stdin().read_to_string(&mut said);
    read.map_err(failed("standard input"))?;
    serde_json::from_str(&said).map_err(failed("what was asked does not read"))
}

fn main() -> ExitCode {
    let arguments: Vec<String> = std::env::args().skip(1).collect();
    let done = match arguments.iter().map(String::as_str).collect::<Vec<_>>()[..] {
        ["cell"] => asked().and_then(|it| cell::make(&it)),
        ["accounts"] => asked().and_then(|it| accounts::make(&it)),
        ["seed"] => asked().and_then(|it| seed::seed(&it)),
        _ => {
            eprintln!("{USAGE}");
            return ExitCode::from(64);
        }
    };
    match done {
        Ok(answer) => {
            println!("{answer}");
            ExitCode::SUCCESS
        }
        Err(why) => {
            eprintln!("cyfr-fixture: {why}");
            ExitCode::FAILURE
        }
    }
}
