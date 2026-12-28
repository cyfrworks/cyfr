// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What moves a home's keys to another machine's teller. The operator runs
//! this program for it, as the teller's own user, and no job of the home's
//! does any of it:
//!
//! ```text
//! cyfr-teller import-key  there: makes a key in an empty folder, and says it
//! cyfr-teller export      here: seals the floor, the keyring and the policy to it
//! cyfr-teller import      there: opens that, and puts each in its place
//! cyfr-teller custody     here: which files an export would seal
//! cyfr-teller follow      here: that, and again each time it is another
//! ```
//!
//! What a folder holds is read by the one process that holds it: this one,
//! or the teller that does already, which is asked (`control.rs`).

use std::collections::BTreeMap;
use std::io::{Read as _, Write as _};
use std::path::{Path, PathBuf};
use std::thread::sleep;
use std::time::{Duration, Instant};

use prima::teller::IntakeKey;
use prima::{Generation, HomeId};
use serde::{Deserialize, Serialize};
use serde_json::json;
use zeroize::Zeroizing;

use crate::control::{self, Asked};
use crate::custody::Custody;
use crate::floor::{self, Floor};
use crate::folder::Folder;
use crate::keyring::{self, Intake};
use crate::{Refused, Stop, options, policy, process};
use bundle::Bundle;

pub(crate) mod bundle;

/// The key a folder waits for its files with. While it is there, no teller
/// serves from the folder.
const PENDING: &str = "import.json";

/// Whose files are moved, and which move it is.
pub(crate) type Move<'a> = (HomeId, &'a str);

/// Why a move is not done, which doing it again will not help: a name, and
/// what it is in words.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Why(pub(crate) &'static str);

#[rustfmt::skip]
impl Why {
    pub(crate) const KEYRING_EXISTS: Self = Self("keyring_exists: --dir has a keyring, and no other takes its place");
    pub(crate) const NO_IMPORT_KEY: Self = Self("no_import_key: none was made in --dir for this transfer");
    pub(crate) const OTHER_HOME: Self = Self("other_home: it is another home's");
    pub(crate) const BUNDLE_UNOPENED: Self = Self("bundle_unopened: it is another transfer's, was sealed to another key or was changed");
    pub(crate) const BUNDLE_OLDER: Self = Self("bundle_older: --dir has what a later one held");
    pub(crate) const OTHER_TRANSFER: Self = Self("other_transfer: --dir waits for another");
    pub(crate) const NOT_EMPTY: Self = Self("folder_not_empty: --dir has files of something else");
    pub(crate) const PENDING: Self = Self("import_pending: --dir waits for its files, and serves nobody before");
    pub(crate) const NEVER_SERVED: Self = Self("never_served: --dir has no floor, and nothing to move");
    pub(crate) const UNREADABLE: Self = Self("custody_unreadable: a file in --dir is missing or does not read");
    pub(crate) const TOO_LARGE: Self = Self("custody_too_large: the files in --dir are too large to move");
    pub(crate) const NO_RECIPIENT: Self = Self("recipient_refused: what was handed in is no import key");
}

impl From<Why> for Stop {
    fn from(why: Why) -> Self {
        Refused::Transfer(why.0.to_owned()).into()
    }
}

/// The file of a folder that waits: whose files it waits for, by which move,
/// and the key they come sealed to.
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Pending<'a> {
    home: HomeId,
    transfer: &'a str,
    #[serde(borrow)]
    key: BTreeMap<&'a str, &'a str>,
}

/// The key `folder` waits with, if it does, for the files of `of`. For another
/// home's it is refused, and for another move of the home's as `other`.
fn pending(folder: &Folder, of: Move<'_>, other: Why) -> Result<Option<Intake>, Stop> {
    let text = folder.read(PENDING);
    let Some(text) = text.map_err(Stop::failed("reading import.json"))? else {
        return Ok(None);
    };
    let stored: Pending<'_> = serde_json::from_slice(&text).map_err(|_| Why::UNREADABLE)?;
    if (stored.home, stored.transfer) != of {
        let is_ours = stored.home == of.0;
        return Err(if is_ours { other } else { Why::OTHER_HOME }.into());
    }
    Ok(Some(Intake::read(&stored.key).ok_or(Why::UNREADABLE)?))
}

fn has(folder: &Folder, name: &str) -> Result<bool, Stop> {
    Ok(folder.names()?.iter().any(|it| it == name))
}

/// Fails while `folder` waits for an import: a teller that began there would
/// make keys of its own, or serve from a floor whose keyring is yet to come.
pub(crate) fn is_over(folder: &Folder) -> Result<(), Stop> {
    match has(folder, PENDING)? {
        true => Err(Why::PENDING.into()),
        false => Ok(()),
    }
}

/// Makes the key that files are to be sealed to on their way to `folder`, or
/// says it again.
fn import_key(folder: &Folder, of: Move<'_>) -> Result<IntakeKey, Stop> {
    if has(folder, keyring::FILE)? {
        return Err(Why::KEYRING_EXISTS.into());
    }
    if let Some(key) = pending(folder, of, Why::OTHER_TRANSFER)? {
        return Ok(key.public());
    }
    // One that was cut off may have left these, which are of no home.
    let left = |name: &String| name == control::SOCKET || *name == format!("{PENDING}.new");
    if !folder.names()?.iter().all(left) {
        return Err(Why::NOT_EMPTY.into());
    }
    let key = Intake::drawn();
    let private = key.write();
    let key_of = BTreeMap::from([(key.kid.as_str(), private.as_str())]);
    let stored = Pending {
        home: of.0,
        transfer: of.1,
        key: key_of,
    };
    let mut text = Zeroizing::new(Vec::with_capacity(512));
    serde_json::to_writer(&mut *text, &stored).map_err(Stop::failed("making a key"))?;
    let kept = folder.replace(PENDING, &text, 0o400);
    kept.map_err(Stop::failed("writing import.json"))?;
    Ok(key.public())
}

/// Puts what `bundle` holds in its place in `folder`. The floor is there
/// first and the keyring last, and the folder waits until all of it is: cut
/// off anywhere, it is done again whole.
fn import(folder: &Folder, of: Move<'_>, bundle: &[u8]) -> Result<Generation, Stop> {
    let Some(key) = pending(folder, of, Why::NO_IMPORT_KEY)? else {
        let is_there = has(folder, keyring::FILE)?;
        return Err(if is_there {
            Why::KEYRING_EXISTS
        } else {
            Why::NO_IMPORT_KEY
        }
        .into());
    };
    let custody = Bundle::open(bundle, &key, of)?;
    let floor = Floor::load(folder).map_err(|_| Why::UNREADABLE)?;
    if floor.probe(of.0).map_err(|_| Why::OTHER_HOME)? > Some(custody.generation) {
        return Err(Why::BUNDLE_OLDER.into());
    }
    let writes = || {
        folder.replace(floor::FILE, &custody.floor, 0o600)?;
        match &custody.policy {
            Some(policy) => folder.replace(policy::FILE, policy, 0o600)?,
            None => folder.remove(policy::FILE)?,
        }
        folder.replace(keyring::FILE, &custody.keyring, 0o400)?;
        folder.remove(PENDING)
    };
    writes().map_err(Stop::failed("writing --dir"))?;
    Ok(custody.generation)
}

/// `CYFR_<name>=<what>`, as whoever runs this reads it.
fn line(name: &str, what: &impl Serialize) -> String {
    format!("CYFR_{name}={}", json!(what))
}

/// What is said of `custody`, a line each: which it is, and that sealed to
/// whoever is to have it.
pub(crate) fn said(custody: &Custody, asked: &Asked) -> Result<Vec<String>, Why> {
    let (generation, revision) = (custody.generation, custody.revision());
    let which = json!({ "generation": generation, "revision": revision });
    let mut said = vec![line("CUSTODY", &which)];
    if let Some(to) = &asked.to {
        let bundle = Bundle::seal(custody, (asked.home, &asked.transfer), to)?;
        said.push(line("BUNDLE", &bundle));
    }
    Ok(said)
}

fn say(line: &str) -> Result<(), Stop> {
    let mut out = std::io::stdout().lock();
    let said = writeln!(out, "{line}").and_then(|()| out.flush());
    said.map_err(Stop::failed("answering"))
}

/// Says what the folder's holder has to say of it: this process, or else the
/// teller that is there. One that comes or goes meanwhile is asked again.
fn asks(dir: &Path, own: u32, asked: &Asked) -> Result<(), Stop> {
    let until = Instant::now() + Duration::from_secs(5);
    loop {
        let (folder, held) = Folder::reach(dir, own)?;
        if held {
            is_over(&folder)?;
            let said = said(&Custody::read(&folder, asked.home)?, asked)?;
            return said.iter().try_for_each(|line| say(line));
        }
        if control::ask(&folder, asked, say)? {
            return Ok(());
        }
        if Instant::now() > until {
            let why = "the teller that holds --dir does not answer";
            return Err(Stop::Failed(why.to_owned()));
        }
        sleep(Duration::from_millis(50));
    }
}

/// All of standard input, or its beginning where that is longer than `most`.
fn handed(most: usize) -> Result<Vec<u8>, Stop> {
    let mut text = Vec::new();
    let read = std::io::stdin()
        .take(most as u64 + 1)
        .read_to_end(&mut text);
    read.map_err(Stop::failed("reading standard input"))?;
    Ok(text)
}

/// Does what `name` asks, with the arguments after it.
pub fn run(name: &str, args: Vec<String>) -> Result<(), Stop> {
    process::harden()?;
    let [uid, dir, home, transfer] =
        options(["--home-uid", "--dir", "--home", "--transfer"], args)?;
    let wrong = |name: &str| Refused::Argument(name.to_owned());
    let uid = uid.and_then(|uid| uid.parse().ok());
    let own = process::own_user(uid.ok_or_else(|| wrong("--home-uid"))?)?;
    let dir = PathBuf::from(dir.ok_or_else(|| wrong("--dir"))?);
    let home = home.and_then(|home| HomeId::parse(&home).ok());
    let home = home.ok_or_else(|| wrong("--home"))?;
    let transfer = transfer.unwrap_or_default();
    let of_a_name = |b: u8| b.is_ascii_alphanumeric() || b == b'-' || b == b'_';
    let is_a_name = transfer.len() <= 64 && transfer.bytes().all(of_a_name);
    if transfer.is_empty() != matches!(name, "custody" | "follow") || !is_a_name {
        return Err(wrong("--transfer").into());
    }
    let to = match name {
        "import-key" => {
            let key = import_key(&Folder::open(&dir, own)?, (home, &transfer))?;
            return say(&line("IMPORT_KEY", &key));
        }
        "import" => {
            let bundle = handed(bundle::MAX_BYTES)?;
            let generation = import(&Folder::open(&dir, own)?, (home, &transfer), &bundle)?;
            return say(&line("IMPORTED", &json!({ "generation": generation })));
        }
        "export" => Some(serde_json::from_slice(&handed(1024)?).map_err(|_| Why::NO_RECIPIENT)?),
        "custody" | "follow" => None,
        _ => return Err(wrong(name).into()),
    };
    let follow = name == "follow";
    let asked = Asked {
        home,
        transfer,
        to,
        follow,
    };
    asks(&dir, own, &asked)
}

#[cfg(test)]
mod tests;
