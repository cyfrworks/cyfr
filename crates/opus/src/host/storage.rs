// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The files a run reaches: those of its person, under `data/`, at the paths
//! and by the acts its manifest names, each as its person allows.
//!
//! What is decided here is whether an act is done, of what, and what its
//! guest is told. How a file is kept is its tree's (`Tree`).

use std::sync::Arc;

use arca::{AthanorGrant, AthanorTx, Charge, ScopedRead, WriteTx};
use compendium::Runnable;
use prima::digest::Digest;
use prima::json::{Members, Value, object};
use prima::locus::host_api::{Callback, MAX_ANSWER_BYTES};
use prima::seal::sealed_len;
use prima::task::BoxFuture;
use prima::{Class, Reason, Refusal, RunId, ScopeSet, b64};
use sanctum::cards::{LineKind, StorageAction};

use super::{Gone, Guard, Guarded, Halt, Live, Looked, Of, Step, answered, denied, once, unread};
use crate::core::storage::{Act, covering, may, path_of};
use crate::core::{Standing, standing};
use crate::files::{KEEPS_CHANGING, TRIES};
use crate::locus::calls::{Stored, read_storage};
use crate::locus::host::Answer;
use crate::rows::Known;
use crate::{Opus, rows};

/// The attempt whose act a tree performs.
#[derive(Clone)]
pub(crate) struct By(Of);

impl By {
    /// Lets it into the athanor its files are in, if in `tx` the attempt is
    /// still the one open and answered for. A tree enters by this in every
    /// transaction that performs some of the act, and by nothing else.
    pub(crate) fn enter<'x>(&self, tx: &WriteTx<'x>) -> Result<AthanorGrant<'x>, Refusal> {
        const OVER: Refusal = Refusal::new(
            Class::Stale,
            Reason::new("attempt_over"),
            "What asked for this has ended.",
        );
        match self.0.live(tx, false) {
            Ok(live) => Ok(live.grant),
            Err(Gone::Failed(why)) => Err(why),
            Err(Gone::Lost | Gone::Ended) => Err(OVER),
        }
    }

    /// Whose act it is, for what the act's answer has it read.
    pub(crate) fn run(&self) -> RunId {
        self.0.run
    }
}

/// A file, as a tree finds it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Found {
    Nothing,
    /// So many bytes, which is more than was asked for: none of them is read.
    TooLarge(u64),
    Contents {
        bytes: Vec<u8>,
        /// Everything that whoever wrote them had read. It is so of whoever
        /// reads them.
        drew_on: ScopeSet,
    },
}

/// Room for what a file is to have, which its person is charged for until it
/// is written or this is gone.
#[derive(Default)]
#[must_use]
pub(crate) struct Room {
    charge: Option<Charge>,
    /// The revision of the file it goes behind, by which there is as much room
    /// as it takes. None where whatever is there goes.
    behind: Option<u64>,
}

impl Room {
    pub(crate) const fn charged(charge: Charge, behind: Option<u64>) -> Self {
        let charge = Some(charge);
        Self { charge, behind }
    }

    /// The charge it is, if that is for `size` bytes. One for another size
    /// is given back.
    pub(crate) fn of(self, size: u64) -> Option<Charge> {
        self.charge.filter(|charge| charge.bytes() == size)
    }
}

/// A person's files. A folder's path ends in `/`, and a path is one
/// `core::storage::path_of` answered. Each act is performed whole or not at
/// all, in a transaction the attempt still enters (`By::enter`); one that may
/// or may not have been is refused as `Class::Uncertain`.
pub(crate) trait Tree: Send + Sync {
    /// The revision of the file at `path` as `rows`, its person's own, have
    /// it, which no other file ever has. It is 0 where there is none.
    fn stands(&self, rows: &AthanorTx<'_, '_>, path: &str) -> Result<u64, Refusal>;

    /// Room for the file at `path` once `act` has brought it so many
    /// `bytes`. It is refused as the act would be: where there is none, and
    /// where no such file may be. Nothing is written.
    fn room<'a>(
        &'a self,
        by: &'a By,
        path: &'a str,
        act: Act,
        bytes: u64,
    ) -> BoxFuture<'a, Result<Room, Refusal>>;

    /// The file at `path`, if it has no more than `most` bytes.
    fn read<'a>(
        &'a self,
        by: &'a By,
        path: &'a str,
        most: u64,
    ) -> BoxFuture<'a, Result<Found, Refusal>>;

    /// Has the file at `path` be `contents`, whatever it was, in the `room`
    /// there is for them. Whoever reads them reads what `drew_on` names.
    fn write<'a>(
        &'a self,
        by: &'a By,
        path: &'a str,
        contents: Vec<u8>,
        drew_on: &'a ScopeSet,
        room: Room,
    ) -> BoxFuture<'a, Result<(), Refusal>>;

    /// Has `contents` follow what the file at `path` has, or be all of it
    /// where there is none. What was there keeps what it drew on.
    fn append<'a>(
        &'a self,
        by: &'a By,
        path: &'a str,
        contents: Vec<u8>,
        drew_on: &'a ScopeSet,
        room: Room,
    ) -> BoxFuture<'a, Result<(), Refusal>>;

    /// The names directly in `folder`, each folder's with its slash.
    fn list<'a>(
        &'a self,
        by: &'a By,
        folder: &'a str,
    ) -> BoxFuture<'a, Result<Vec<String>, Refusal>>;

    /// Whether there was a file at `path` to delete, which was at the revision
    /// `seen`. One that was written there since is refused, and stays.
    fn delete<'a>(
        &'a self,
        by: &'a By,
        path: &'a str,
        seen: u64,
    ) -> BoxFuture<'a, Result<bool, Refusal>>;

    fn exists<'a>(&'a self, by: &'a By, path: &'a str) -> BoxFuture<'a, Result<bool, Refusal>>;
}

/// The act as a line asks about it. Whether a file is there is a thing one
/// learns by reading, and adding to a file is writing it.
const fn asked(act: Act) -> StorageAction {
    match act {
        Act::Read | Act::Exists => StorageAction::Read,
        Act::Write | Act::Append => StorageAction::Write,
        Act::List => StorageAction::List,
        Act::Delete => StorageAction::Delete,
    }
}

/// An act that its person allowed, once.
struct Allowed {
    path: String,
    /// The most bytes its answer has of a file or a listing.
    most: u64,
    /// Everything the run had read as it asked.
    drew_on: ScopeSet,
    /// The revision of what is deleted, and 0 of any other act.
    stands: u64,
}

/// The most bytes of a file that one sealed answer carries as base64, beside
/// its other members and a path of `path` bytes.
fn carried(path: &str) -> u64 {
    let room = |bytes: usize| sealed_len(bytes.div_ceil(3) * 4 + path.len() * 2 + 128);
    let (mut fits, mut past) = (0, MAX_ANSWER_BYTES);
    while past - fits > 1 {
        let half = fits + (past - fits) / 2;
        if room(half) <= MAX_ANSWER_BYTES {
            fits = half;
        } else {
            past = half;
        }
    }
    fits as u64
}

fn too_large(what: &str, bytes: u64, most: u64) -> Answer {
    let message = format!("The {what} has {bytes} bytes, and no more than {most} are carried.");
    Answer::guest("response_too_large", &message)
}

/// What a guest is told of an act that was not done, or nothing where nobody
/// can say.
fn refused(why: &Refusal) -> Answer {
    let kind = match why.class {
        Class::Uncertain => return Answer::Unsure,
        Class::NotFound => "not_found",
        Class::Conflict | Class::Stale => "storage_conflict",
        Class::InvalidArgument => "invalid_request",
        Class::Forbidden | Class::RateLimited => "storage_quota_exceeded",
        Class::Unauthenticated
        | Class::ConfirmationRequired
        | Class::SetupRequired
        | Class::NotOwner
        | Class::Unavailable
        | Class::Corrupt
        | Class::Timeout
        | Class::Cancelled
        | Class::Internal => return Answer::refused("unavailable"),
    };
    Answer::guest(kind, &why.message)
}

impl Opus {
    /// One act on one path of the run's person's files.
    ///
    /// What it would write is charged for before its person is asked, as
    /// nobody is asked about what there is no room for. A guest that is told
    /// so has asked nothing: its number is as it was, and so is a yes to it
    /// that was not used. The charge is given back where a card is raised, and
    /// where the file it was to go behind is another by the time it is decided:
    /// there may be no room behind that.
    ///
    /// A delete is asked about as the file is. Once it is another its person is
    /// asked again.
    pub(super) async fn stored(&self, of: Of, args: &Members) -> Answer {
        let Some(stored) = read_storage(args) else {
            return unread();
        };
        let (act, named) = (stored.act, stored.path.clone());
        let contents = stored.contents.clone().unwrap_or_default();
        let bytes = contents.len() as u64;
        let (ask_no, stored) = (stored.ask_no, Arc::new(stored));
        let (by, tree) = (By(of.clone()), self.tree.clone());
        let (mut decided, mut room) = (None, Room::default());
        for _ in 0..TRIES {
            if act.brings_contents() {
                let (at, asked, tree) = (of.clone(), stored.clone(), tree.clone());
                let undecided = self.step(move |tx| Self::undecided(tx, &at, &asked, &*tree));
                let undecided = match undecided.await {
                    Ok(undecided) => undecided,
                    Err(answer) => return answer,
                };
                if let Some(path) = undecided {
                    room = match self.tree.room(&by, &path, act, bytes).await {
                        Ok(room) => room,
                        // Nothing was to be done yet, so that none of it was
                        // is in no doubt.
                        Err(why) if why.class == Class::Uncertain => {
                            return Answer::refused("unavailable");
                        }
                        Err(why) => return self.undone(of, &why).await,
                    };
                }
            }
            let (at, asked, tree) = (of.clone(), stored.clone(), tree.clone());
            let behind = room.behind;
            let reached = move |tx: &WriteTx<'_>, by: &Looked| {
                Self::reached(tx, &at, &asked, by, (&*tree, behind))
            };
            decided = match self.guarded(&of, reached).await {
                Ok(decided) => decided,
                Err(stopped) => return stopped.answer(ask_no),
            };
            if decided.is_some() {
                break;
            }
        }
        let Some(Allowed {
            path,
            most,
            drew_on,
            stands,
        }) = decided
        else {
            return self.undone(of, &KEEPS_CHANGING).await;
        };
        let member = |name: &str, value: Value| {
            let said = object([("path", named.as_str().into()), (name, value)]);
            Answer::Ok(said)
        };
        let written = |name: &str| {
            Answer::Ok(object([
                ("path", named.as_str().into()),
                ("size", bytes.into()),
                (name, Value::Bool(true)),
            ]))
        };
        let done = match act {
            Act::Read => match tree.read(&by, &path, most).await {
                Ok(Found::Contents { bytes, drew_on }) => {
                    return self.file_read(of, &named, &bytes, drew_on).await;
                }
                Ok(Found::TooLarge(bytes)) => Ok(too_large("file", bytes, most)),
                Ok(Found::Nothing) => Ok(Answer::guest(
                    "not_found",
                    &format!("There is no file {named}."),
                )),
                Err(why) => Err(why),
            },
            Act::Write => {
                let done = tree.write(&by, &path, contents, &drew_on, room).await;
                done.map(|()| written("written"))
            }
            Act::Append => {
                let done = tree.append(&by, &path, contents, &drew_on, room).await;
                done.map(|()| written("appended"))
            }
            Act::List => tree.list(&by, &path).await.map(|files| {
                let size: usize = files.iter().map(|name| name.len() + 3).sum();
                if size as u64 > most {
                    return too_large("listing", size as u64, most);
                }
                let files = files.iter().map(|name| name.as_str().into());
                member("files", Value::List(files.collect()))
            }),
            Act::Delete => {
                let done = tree.delete(&by, &path, stands).await;
                done.map(|was| member("deleted", Value::Bool(was)))
            }
            Act::Exists => {
                let done = tree.exists(&by, &path).await;
                done.map(|is| member("exists", Value::Bool(is)))
            }
        };
        let why = match done {
            Ok(answer) => return answer,
            Err(why) => why,
        };
        if why.class == Class::Uncertain {
            // It stays with the run, however it ends: an append that is made
            // again would be there twice.
            let post = of.post(Callback::Storage);
            self.came(&of, post, Known::Unknown).await;
            return Answer::Unsure;
        }
        self.undone(of, &why).await
    }

    /// What its guest is told of an act that was not done, for `why`.
    /// Refused because the attempt is over, it is told so by its rows.
    async fn undone(&self, of: Of, why: &Refusal) -> Answer {
        let still = self.step(move |tx| Ok(of.live(tx, false).map(drop)?));
        match still.await {
            Ok(()) => refused(why),
            Err(answer) => answer,
        }
    }

    /// The path the run asks to write to, where it is still to be decided
    /// whether it may. A number that needs no decision is answered as it
    /// stands, whether or not there is room by now.
    fn undecided(
        tx: &WriteTx<'_>,
        of: &Of,
        stored: &Stored,
        tree: &dyn Tree,
    ) -> Step<Option<String>> {
        let live = of.live(tx, false)?;
        let (path, guarded) = Self::question(&live, &live.runnable(of)?, stored, tree)?;
        let line = rows::line(&live.rows, of.run, stored.ask_no)?;
        let stands = standing(line.as_ref(), guarded.digest);
        Ok((stands == Standing::Decide).then_some(path))
    }

    /// Whether the run may do what it asks, as its manifest says and as its
    /// person answers. Its number is used up by it. None, and nothing is
    /// decided, where the file it goes `behind` is another by now.
    fn reached(
        tx: &WriteTx<'_>,
        of: &Of,
        stored: &Stored,
        looked: &Looked,
        (tree, behind): (&dyn Tree, Option<u64>),
    ) -> Guard<Option<Allowed>> {
        let live = of.live(tx, false)?;
        let runnable = live.runnable(of)?;
        let (path, guarded) = Self::question(&live, &runnable, stored, tree)?;
        if let Some(behind) = behind
            && tree.stands(&live.rows, &path)? != behind
        {
            return Ok(None);
        }
        let stands = guarded.stands.unwrap_or_default();
        // Its permission carries nothing, and is used here.
        drop(once(tx, of, &live, &runnable, looked, guarded)?);
        Ok(Some(Allowed {
            most: runnable.limits.max_response_size.min(carried(&path)),
            path,
            drew_on: live.run.read_scopes.clone(),
            stands,
        }))
    }

    /// The path that is reached, and what its person is asked about it, if
    /// the manifest has the run ask at all.
    fn question<S>(
        live: &Live<'_, '_>,
        runnable: &Runnable,
        stored: &Stored,
        tree: &dyn Tree,
    ) -> Result<(String, Guarded), Halt<S>> {
        let refused = |message: &str| {
            denied(live, "storage_denied")?;
            answered(Answer::guest("storage_denied", message))
        };
        let act = stored.act;
        if !may(&runnable.storage, act) {
            return refused(&format!(
                "The manifest does not name {} of files.",
                act.name()
            ));
        }
        let path = path_of(act, &stored.path);
        let declared = path.and_then(|path| Some((covering(&runnable.storage, &path)?, path)));
        let Some((declared, path)) = declared else {
            return refused("The path is outside what the manifest names.");
        };
        let most = runnable.limits.max_request_size;
        let contents = stored.contents.as_deref().unwrap_or_default();
        if contents.len() as u64 > most {
            let message = format!(
                "The contents have {} bytes, and no more than {most} are taken.",
                contents.len(),
            );
            return answered(Answer::guest("request_too_large", &message));
        }
        // A file is written with what it was given and nothing else.
        let digest = format!(
            "storage\n{}\n{path}\n{}",
            act.name(),
            stored
                .contents
                .as_deref()
                .map_or(String::new(), |it| Digest::of(it).to_string())
        );
        let stands = (act == Act::Delete).then(|| tree.stands(&live.rows, &path));
        let guarded = Guarded {
            ask_no: stored.ask_no,
            digest: Digest::of(digest.as_bytes()),
            kind: LineKind::Storage {
                path: path.clone(),
                action: asked(act),
                declared,
            },
            facts: Vec::new(),
            written: vec![stored.path.clone()],
            stands: stands.transpose()?,
        };
        Ok((path, guarded))
    }

    /// Answers a file's contents, once the run is written down as having
    /// read the athanor they are of and all that they were written from.
    async fn file_read(&self, of: Of, named: &str, bytes: &[u8], drew_on: ScopeSet) -> Answer {
        let joined = self.step(move |tx| {
            let live = of.live(tx, false)?;
            let mut drew_on = drew_on;
            drew_on.insert(live.rows.scope());
            rows::reads(&live.rows, &live.run, &drew_on)?;
            Ok(())
        });
        if let Err(answer) = joined.await {
            return answer;
        }
        Answer::Ok(object([
            ("content", b64::encode(bytes).as_str().into()),
            ("encoding", "base64".into()),
            ("path", named.into()),
            ("size", (bytes.len() as u64).into()),
        ]))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_file_is_read_only_as_large_as_one_answer_carries() {
        let most = carried("data/a.md");
        assert!((2_900_000..3_000_000).contains(&most), "{most}");
        let answer = |bytes: u64| {
            let answer = object([
                (
                    "content",
                    b64::encode(&vec![0; bytes as usize]).as_str().into(),
                ),
                ("encoding", "base64".into()),
                ("path", "data/a.md".into()),
                ("size", bytes.into()),
            ]);
            sealed_len(prima::locus::envelope::write_ok(&answer).len())
        };
        assert!(answer(most) <= MAX_ANSWER_BYTES);
        assert!(answer(most + 200) > MAX_ANSWER_BYTES);
    }

    #[test]
    fn an_act_nobody_can_vouch_for_is_answered_nothing() {
        for class in Class::ALL {
            let why = Refusal::new(class, Reason::new("as_told"), "No.");
            let unsure = matches!(refused(&why), Answer::Unsure);
            assert_eq!(unsure, class == Class::Uncertain, "{class:?}");
        }
    }
}
