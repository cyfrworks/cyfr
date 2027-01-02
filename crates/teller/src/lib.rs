// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The one process in which a stored credential is ever plain.
//!
//! It is asked for one job on each connection to its own socket
//! (`prima::teller`), for many at once, runs as a user of its own, and decides nothing about
//! people: it holds a request to what the secret was sealed for.
//!
//! Started, it is cold: it listens, and has read no key. The first job
//! reads them, and once no job was under way for a while the process ends
//! and its supervisor starts it cold again: what the libraries it speaks
//! TLS and HTTP with left in memory ends with it.
//!
//! What it keeps goes to another machine's teller by `cyfr-teller import-key`,
//! `export` and `import`, which are its operator's (`transfer.rs`).
//!
//! `cyfr-teller --self-test` seals, reseals and opens a throwaway secret
//! under a throwaway key, for whoever built it to see that it can.
#![forbid(unsafe_code)]

#[cfg(all(feature = "testkit", not(debug_assertions)))]
compile_error!("teller's `testkit` feature is for tests: a release build must not enable it");

mod control;
mod custody;
mod disclose;
mod document;
mod envelope;
mod exchange;
mod floor;
mod folder;
mod http;
mod hybrid;
mod intake;
mod keyring;
mod leaving;
mod loci;
mod log;
mod masking;
mod policy;
mod process;
#[cfg(test)]
mod properties;
mod request;
mod self_test;
mod send;
mod socket;
mod teller;
#[cfg(test)]
mod testing;
#[cfg(feature = "testkit")]
pub mod testkit;
mod transfer;
mod verify;
mod vouch;
mod websocket;
mod wire;

use std::fmt::Display;
use std::path::PathBuf;

pub use process::serve;
pub use self_test::self_test;
pub use transfer::run;

/// How it is started: `cyfr-teller --dir <folder> --socket <path>
/// --home-uid <uid> --locus-identities <file>`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Config {
    /// Its own folder, which nobody else may read.
    pub dir: PathBuf,
    pub socket: PathBuf,
    /// The one user whose jobs it does, and never the one it runs as.
    pub home_uid: u32,
    /// The file that says who the home's Loci are. A teller that is given none
    /// discloses nothing.
    pub locus_identities: Option<PathBuf>,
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
    /// What a move of its files is refused for.
    Transfer(String),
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
            Self::Transfer(why) => f.write_str(why),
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

/// What `args` say after each of `names`, which are all there may be and are
/// each there once at the most.
fn options<const N: usize>(
    names: [&str; N],
    args: impl IntoIterator<Item = String>,
) -> Result<[Option<String>; N], Refused> {
    let mut values = [const { None }; N];
    let mut args = args.into_iter();
    while let Some(name) = args.next() {
        let value = args.next().filter(|value| !value.is_empty());
        let slot = names.iter().position(|it| *it == name);
        match slot.map(|at| &mut values[at]) {
            Some(slot @ None) if value.is_some() => *slot = value,
            _ => return Err(Refused::Argument(name)),
        }
    }
    Ok(values)
}

impl Config {
    /// The configuration `args`, without the program's own name, spell.
    pub fn read(args: impl IntoIterator<Item = String>) -> Result<Self, Refused> {
        let names = ["--dir", "--socket", "--home-uid", "--locus-identities"];
        let [dir, socket, home_uid, locus_identities] = options(names, args)?;
        let argument = |name: &str| Refused::Argument(name.to_owned());
        let need = |value: Option<String>, name: &str| value.ok_or_else(|| argument(name));
        let home_uid = need(home_uid, "--home-uid")?;
        Ok(Self {
            dir: need(dir, "--dir")?.into(),
            socket: need(socket, "--socket")?.into(),
            home_uid: home_uid.parse().map_err(|_| argument("--home-uid"))?,
            locus_identities: locus_identities.map(PathBuf::from),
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
            (config.home_uid, config.dir, config.locus_identities),
            (1000, PathBuf::from("/teller"), None)
        );
        let at = "--dir /t --socket /s --home-uid 1 --locus-identities /l/locus.json";
        let named = read(at).unwrap().locus_identities;
        assert_eq!(named, Some(PathBuf::from("/l/locus.json")));
        for (args, named) in [
            ("", "--home-uid"),
            ("--dir /t --home-uid 1", "--socket"),
            ("--dir /t --socket /s --home-uid me", "--home-uid"),
            ("--dir /t --socket /s --home-uid 1 --dir /u", "--dir"),
            ("--dir /t --socket /s --home-uid", "--home-uid"),
            ("--dir /t --socket /s --home-uid 1 --debug", "--debug"),
            (
                "--dir /t --socket /s --home-uid 1 --locus-identities",
                "--locus-identities",
            ),
            (
                "--dir /t --socket /s --home-uid 1 --idle-secs 2",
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
