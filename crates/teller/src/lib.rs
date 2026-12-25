// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The one process in which a stored credential is ever plain.
//!
//! It is asked for one job at a time over its own socket
//! (`prima::teller`), runs as a user of its own, and decides nothing about
//! people: it holds a request to what the secret was sealed for.
#![forbid(unsafe_code)]
#![expect(
    unused_variables,
    reason = "a signature whose body is `todo!()` uses none of them"
)]

use std::path::PathBuf;

use prima::teller::{Answer, Job};

/// How it is started: `cyfr-teller --dir <folder> --socket <path>
/// --home-uid <uid>`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Config {
    /// Its own folder, which nobody else may read.
    pub dir: PathBuf,
    pub socket: PathBuf,
    /// The one user whose jobs it does, and never the one it runs as.
    pub home_uid: u32,
}

/// A configuration it does not start under.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Refused {
    /// An argument that is missing, unknown, given twice or not what it
    /// should be.
    Argument(String),
}

impl std::fmt::Display for Refused {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Argument(name) => write!(f, "{name} is not given as it should be"),
        }
    }
}

impl std::error::Error for Refused {}

impl Config {
    /// The configuration `args`, without the program's own name, spell.
    pub fn read(args: impl IntoIterator<Item = String>) -> Result<Self, Refused> {
        let (mut dir, mut socket, mut home_uid) = (None, None, None);
        let mut args = args.into_iter();
        while let Some(name) = args.next() {
            let slot = match name.as_str() {
                "--dir" => &mut dir,
                "--socket" => &mut socket,
                "--home-uid" => &mut home_uid,
                _ => return Err(Refused::Argument(name)),
            };
            let value = args.next().filter(|value| !value.is_empty());
            if value.is_none() || slot.is_some() {
                return Err(Refused::Argument(name));
            }
            *slot = value;
        }
        let need = |value: Option<String>, name: &str| {
            value.ok_or_else(|| Refused::Argument(name.to_owned()))
        };
        let home_uid = need(home_uid, "--home-uid")?;
        Ok(Self {
            dir: need(dir, "--dir")?.into(),
            socket: need(socket, "--socket")?.into(),
            home_uid: home_uid
                .parse()
                .map_err(|_| Refused::Argument("--home-uid".to_owned()))?,
        })
    }
}

/// Does jobs until nobody has asked for one in a while.
pub fn serve(config: &Config) -> Result<(), Refused> {
    todo!()
}

/// The first thing one job is answered. A job it does not do is answered
/// `Refused`, with the rule it met.
pub fn answer(config: &Config, job: Job) -> Answer {
    todo!()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn read(args: &str) -> Result<Config, Refused> {
        Config::read(args.split_whitespace().map(str::to_owned))
    }

    #[test]
    fn it_starts_with_all_three_and_nothing_else() {
        let config = read("--socket /run/cyfr/teller.sock --home-uid 1000 --dir /teller").unwrap();
        assert_eq!(
            (config.home_uid, config.dir),
            (1000, PathBuf::from("/teller"))
        );
        for (args, named) in [
            ("", "--home-uid"),
            ("--dir /t --home-uid 1", "--socket"),
            ("--dir /t --socket /s --home-uid me", "--home-uid"),
            ("--dir /t --socket /s --home-uid 1 --dir /u", "--dir"),
            ("--dir /t --socket /s --home-uid", "--home-uid"),
            ("--dir /t --socket /s --home-uid 1 --debug", "--debug"),
        ] {
            assert_eq!(
                read(args),
                Err(Refused::Argument(named.to_owned())),
                "{args}"
            );
        }
    }
}
