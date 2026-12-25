// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The one process in which a stored credential is ever plain.
//!
//! It is asked for one job at a time over its own socket
//! (`prima::teller`), runs as a user of its own, and decides nothing about
//! people: it holds a request to what the secret was sealed for.
//!
//! Started, it is cold: it listens, and has read no key. The first job
//! reads them, and once no job was under way for a while the process ends
//! and its supervisor starts it cold again: what the libraries it speaks
//! TLS and HTTP with left in memory ends with it.
#![forbid(unsafe_code)]

#[cfg(all(feature = "testkit", not(debug_assertions)))]
compile_error!("teller's `testkit` feature is for tests: a release build must not enable it");

mod envelope;
mod floor;
mod folder;
mod http;
mod intake;
mod keyring;
mod log;
mod mask;
mod policy;
mod process;
mod request;
mod teller;
#[cfg(test)]
mod testing;
#[cfg(feature = "testkit")]
pub mod testkit;
mod wire;

use std::fmt::Display;
use std::path::PathBuf;
use std::time::Duration;

pub use process::serve;

/// How long after its last job a teller ends, unless it is told another.
const IDLE: Duration = Duration::from_secs(60);

/// How it is started: `cyfr-teller --dir <folder> --socket <path>
/// --home-uid <uid> [--idle-secs <seconds>]`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Config {
    /// Its own folder, which nobody else may read.
    pub dir: PathBuf,
    pub socket: PathBuf,
    /// The one user whose jobs it does, and never the one it runs as.
    pub home_uid: u32,
    /// How long after its last job it ends.
    pub idle: Duration,
}

/// A configuration it does not start under.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Refused {
    /// An argument that is missing, unknown, given twice or not what it
    /// should be.
    Argument(String),
    /// It would run as the home's own user, this one.
    SameUser(u32),
    /// Its folder is not a private one of its own.
    Folder(String),
    /// Something that is no socket is where its socket goes.
    Socket,
    /// Its `policy.json` does not read as one.
    Policy(String),
}

impl std::fmt::Display for Refused {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Argument(name) => write!(f, "{name} is not given as it should be"),
            Self::SameUser(uid) => write!(
                f,
                "it runs as user {uid}, which is the home's: it needs a user of its own"
            ),
            Self::Folder(why) => write!(f, "--dir {why}"),
            Self::Socket => f.write_str("--socket names a file that is no socket"),
            Self::Policy(why) => write!(f, "policy.json {why}"),
        }
    }
}

impl std::error::Error for Refused {}

/// Why it does not serve, or no longer.
#[derive(Debug)]
pub enum Stop {
    /// A person has to change something first.
    Refused(Refused),
    /// The machine did not do what was asked of it.
    Failed(String),
}

impl Stop {
    fn failed<E: Display>(doing: &'static str) -> impl FnOnce(E) -> Self {
        move |why| Self::Failed(format!("{doing}: {why}"))
    }
}

impl From<Refused> for Stop {
    fn from(why: Refused) -> Self {
        Self::Refused(why)
    }
}

impl Display for Stop {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Refused(why) => why.fmt(f),
            Self::Failed(why) => f.write_str(why),
        }
    }
}

impl std::error::Error for Stop {}

impl Config {
    /// The configuration `args`, without the program's own name, spell.
    pub fn read(args: impl IntoIterator<Item = String>) -> Result<Self, Refused> {
        let (mut dir, mut socket, mut home_uid, mut idle) = (None, None, None, None);
        let mut args = args.into_iter();
        while let Some(name) = args.next() {
            let slot = match name.as_str() {
                "--dir" => &mut dir,
                "--socket" => &mut socket,
                "--home-uid" => &mut home_uid,
                "--idle-secs" => &mut idle,
                _ => return Err(Refused::Argument(name)),
            };
            let value = args.next().filter(|value| !value.is_empty());
            if value.is_none() || slot.is_some() {
                return Err(Refused::Argument(name));
            }
            *slot = value;
        }
        let argument = |name: &str| Refused::Argument(name.to_owned());
        let need = |value: Option<String>, name: &str| value.ok_or_else(|| argument(name));
        let home_uid = need(home_uid, "--home-uid")?;
        let idle = match idle.map(|seconds| seconds.parse::<u32>()) {
            None => IDLE,
            Some(Ok(seconds @ 1..)) => Duration::from_secs(seconds.into()),
            Some(_) => return Err(argument("--idle-secs")),
        };
        Ok(Self {
            dir: need(dir, "--dir")?.into(),
            socket: need(socket, "--socket")?.into(),
            home_uid: home_uid.parse().map_err(|_| argument("--home-uid"))?,
            idle,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn read(args: &str) -> Result<Config, Refused> {
        Config::read(args.split_whitespace().map(str::to_owned))
    }

    #[test]
    fn it_starts_with_what_it_needs_and_nothing_else() {
        let config = read("--socket /run/cyfr/teller.sock --home-uid 1000 --dir /teller").unwrap();
        assert_eq!(
            (config.home_uid, config.dir, config.idle),
            (1000, PathBuf::from("/teller"), IDLE)
        );
        let short = read("--dir /t --socket /s --home-uid 1 --idle-secs 2").unwrap();
        assert_eq!(short.idle, Duration::from_secs(2));
        for (args, named) in [
            ("", "--home-uid"),
            ("--dir /t --home-uid 1", "--socket"),
            ("--dir /t --socket /s --home-uid me", "--home-uid"),
            ("--dir /t --socket /s --home-uid 1 --dir /u", "--dir"),
            ("--dir /t --socket /s --home-uid", "--home-uid"),
            ("--dir /t --socket /s --home-uid 1 --debug", "--debug"),
            (
                "--dir /t --socket /s --home-uid 1 --idle-secs 0",
                "--idle-secs",
            ),
        ] {
            assert_eq!(
                read(args),
                Err(Refused::Argument(named.to_owned())),
                "{args}"
            );
        }
    }
}
