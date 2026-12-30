// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The files a run reaches: those of its person, under `data/`, at the paths
//! and by the acts its manifest names, each as its person allows.
//!
//! What is decided here is whether an act is done, of what, and what its
//! guest is told. How a file is kept is its tree's (`Tree`).

use std::sync::{Arc, Mutex, PoisonError};

use arca::{AthanorGrant, AthanorTx, Charge, ScopedRead, StoreError, WriteTx};
use compendium::Runnable;
use prima::digest::Digest;
use prima::json::{Members, Value, object};
use prima::locus::host_api::{Callback, MAX_ANSWER_BYTES};
use prima::seal::sealed_len;
use prima::task::BoxFuture;
use prima::teller::MAX_FORM_BYTES;
use prima::{Class, Reason, Refusal, RunId, ScopeSet, b64};
use sanctum::cards::{LineKind, StorageAction};

use super::shown::Stopped;
use super::{Gone, Guarded, Halt, Live, Looked, Of, Step, answered, denied, once, unread};
use crate::core::storage::{Act, covering, may, path_of};
use crate::core::{Asked, Line, Standing, standing};
use crate::files::{KEEPS_CHANGING, TRIES};
use crate::locus::calls::{Stored, read_storage};
use crate::locus::host::Answer;
use crate::rows::Known;
use crate::{Opus, rows};

/// The attempt whose act a tree performs.
#[derive(Clone)]
pub(crate) struct By {
    of: Of,
    opus: Opus,
    /// Whether it was shown a credential by when it asked for the act. What
    /// it brings was said before that, or it is looked through.
    is_shown: bool,
}

/// Why a write was not done that would have left a credential in a file, as
/// the run's person reads it among what the run did.
const CREDENTIAL_IN_FILE: &str = "file_holds_credential";

/// What a file was to have holds a credential that the run which writes it
/// was shown. None of it is stored.
const HOLDS_WHAT_WAS_SHOWN: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new(CREDENTIAL_IN_FILE),
    "This holds a credential the run was shown, which is written to no file.",
);

/// Where what stood in a file and the last `brought` bytes of `whole`, which
/// are new, meet: the bytes before the join that a form could begin in and
/// go on into what is new, and those behind it that such a form could end
/// in. That is the longest form any credential may have, less one byte, on
/// either side: the home is told of no credential how long it is.
fn joined(whole: &[u8], brought: usize) -> &[u8] {
    let (stood, reach) = (whole.len() - brought, MAX_FORM_BYTES - 1);
    &whole[stood.saturating_sub(reach)..whole.len().min(stood + reach)]
}

/// The run was shown a credential since what it brings was looked through.
/// It is looked through again, for that one too.
const SHOWN_SINCE: Refusal = Refusal::new(
    Class::Stale,
    Reason::new("shown_since_looked"),
    "The run was shown a credential while this was on its way.",
);

/// The teller could not look through what a file was to have, so nobody can
/// say what is in it. None of it is stored.
const UNLOOKED: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("file_unlooked"),
    "Nobody could look through this just now, and it was not written.",
);

impl By {
    /// The attempt, if in `tx` it is still the one open and answered for.
    fn live<'t, 'x>(&self, tx: &'t WriteTx<'x>) -> Result<Live<'t, 'x>, Refusal> {
        const OVER: Refusal = Refusal::new(
            Class::Stale,
            Reason::new("attempt_over"),
            "What asked for this has ended.",
        );
        match self.of.live(tx, false) {
            Ok(live) => Ok(live),
            Err(Gone::Failed(why)) => Err(why),
            Err(Gone::Lost | Gone::Ended) => Err(OVER),
        }
    }

    /// Lets it into the athanor its files are in, if in `tx` the attempt is
    /// still the one open and answered for. A tree enters by this in every
    /// transaction that performs some of the act, and by nothing else.
    pub(crate) fn enter<'x>(&self, tx: &WriteTx<'x>) -> Result<AthanorGrant<'x>, Refusal> {
        Ok(self.live(tx)?.grant)
    }

    /// Whose act it is, for what the act's answer has it read.
    pub(crate) fn run(&self) -> RunId {
        self.of.run
    }

    /// Whether what the attempt brings may go behind what a file has:
    /// `whole`, of which the last `brought` bytes are new. All that is new
    /// was looked through before its person was asked (`Opus::brought`). So
    /// an attempt that was shown a credential has the teller look where the
    /// two meet, through the bytes on either side that one form could be in,
    /// and is refused where masking would change any of them. What stood
    /// further back was looked through when it was written, or is not of
    /// this run. A tree asks this before it stores any of what it adds to a
    /// file, so no form of what a run was shown is whole in a file by what
    /// the run wrote there, in however many writes.
    pub(crate) async fn joins(&self, whole: &[u8], brought: usize) -> Result<(), Refusal> {
        if !self.is_shown || whole.len() == brought {
            return Ok(());
        }
        self.opus.unshown(&self.of, joined(whole, brought)).await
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
pub(crate) struct Room(Option<Charge>);

impl Room {
    pub(crate) const fn charged(charge: Charge) -> Self {
        Self(Some(charge))
    }

    /// The charge it is, if that is for `size` bytes. One for another size
    /// is given back.
    pub(crate) fn of(self, size: u64) -> Option<Charge> {
        self.0.filter(|charge| charge.bytes() == size)
    }
}

/// Puts what was brought in its place, in the transaction that decides that it
/// may be there. Whoever reads it reads what the scopes name. It is refused as
/// `KEEPS_CHANGING` where the file it was to go behind is another by then.
pub(crate) type Puts = Box<dyn FnOnce(&AthanorTx<'_, '_>, &ScopeSet) -> Result<(), Refusal> + Send>;

/// A person's files. A folder's path ends in `/`, and a path is one
/// `core::storage::path_of` answered. Each act is performed whole or not at
/// all, in a transaction the attempt still enters (`By::enter`), and what
/// changes a file in the very one that decides it.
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

    /// Stores what the file at `path` is to have, in the `room` there is for
    /// it: `contents`, whatever it has now, or those behind that where `act`
    /// adds to it, which keeps what it drew on. Nothing is stored of what is
    /// added to a file before the attempt may put it behind what is there
    /// (`By::joins`), and it is in no file until it is put there.
    fn brings<'a>(
        &'a self,
        by: &'a By,
        path: &'a str,
        act: Act,
        contents: Vec<u8>,
        room: Room,
    ) -> BoxFuture<'a, Result<Puts, Refusal>>;

    /// Whether there was a file at `path` to delete, and what whoever is told
    /// so has read by it.
    fn delete(&self, rows: &AthanorTx<'_, '_>, path: &str) -> Result<(bool, ScopeSet), Refusal>;

    /// The file at `path`, if it has no more than `most` bytes.
    fn read<'a>(
        &'a self,
        by: &'a By,
        path: &'a str,
        most: u64,
    ) -> BoxFuture<'a, Result<Found, Refusal>>;

    /// The names directly in `folder`, each folder's with its slash.
    fn list<'a>(
        &'a self,
        by: &'a By,
        folder: &'a str,
    ) -> BoxFuture<'a, Result<Vec<String>, Refusal>>;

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

/// Its person lets something be written, which is not stored yet. Nothing of
/// that is kept, and nobody is told: it is decided again as it is written.
const NOTHING_BROUGHT: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("nothing_brought"),
    "There is nothing to write yet.",
);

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
    if *why == HOLDS_WHAT_WAS_SHOWN {
        return Answer::guest("storage_denied", &why.message);
    }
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
    /// The attempt `of`, as a tree performs its act.
    fn by(&self, of: &Of, is_shown: bool) -> By {
        By {
            of: of.clone(),
            opus: self.clone(),
            is_shown,
        }
    }

    /// Whether `bytes` hold nothing the attempt `of` was shown: the teller
    /// looks through them, and they are refused where masking would change
    /// any of them. A file is no text to mask a part of. Where the teller
    /// cannot look, nobody can say, and that is refused too.
    async fn unshown(&self, of: &Of, bytes: &[u8]) -> Result<(), Refusal> {
        match self.masked((of.run, of.fence), bytes, false).await {
            Ok(masked) if masked == bytes => Ok(()),
            Ok(_) => Err(HOLDS_WHAT_WAS_SHOWN),
            Err(_) => Err(UNLOOKED),
        }
    }

    /// One act on one path of the run's person's files.
    pub(super) async fn stored(&self, of: Of, args: &Members) -> Answer {
        let Some(stored) = read_storage(args) else {
            return unread();
        };
        let stored = Arc::new(stored);
        match stored.act {
            Act::Write | Act::Append => self.brought(of, &stored).await,
            Act::Delete => self.deleted(of, &stored).await,
            Act::Read | Act::List | Act::Exists => self.told(of, &stored).await,
        }
    }

    /// Writes a file, or adds to one.
    ///
    /// It is charged for before its person is asked, as nobody is asked about
    /// what there is no room for, and stored once they let it be written, as
    /// nothing is for what they are still asked about. The transaction that
    /// puts it in its place decides it anew and uses their yes up. So where it
    /// comes to nothing, their yes and its number are as they were.
    ///
    /// A yes to a write is to the file there was, and with another there its
    /// person is asked again. What is added goes behind the file there is.
    async fn brought(&self, of: Of, stored: &Arc<Stored>) -> Answer {
        let (tree, act) = (&self.tree, stored.act);
        let contents = stored.contents.clone().unwrap_or_default();
        let bytes = contents.len() as u64;
        // What the attempt had been shown when what it brings was last
        // looked through.
        let mut looked = None;
        for _ in 0..TRIES {
            let (at, asked, its) = (of.clone(), stored.clone(), tree.clone());
            let undecided = self.step(move |tx| Self::undecided(tx, &at, &asked, &*its));
            let (path, shown) = match undecided.await {
                Ok(undecided) => undecided,
                Err(answer) => return answer,
            };
            let by = self.by(&of, shown.is_some());
            // Nobody is asked about what is not written whatever they say.
            if path.is_some() && shown.is_some() && looked != shown {
                if let Err(why) = self.unshown(&of, &contents).await {
                    return self.not_brought(of, &why).await;
                }
                looked = shown;
            }
            // Whatever it was charged for before is given back by now.
            let room = match &path {
                Some(path) => tree.room(&by, path, act, bytes).await,
                None => Ok(Room::default()),
            };
            let room = match room {
                Ok(room) => room,
                Err(why) => return self.not_brought(of, &why).await,
            };
            match self.may_be_put(&of, stored, shown).await {
                Ok(()) => {}
                Err(Stopped::Undone(why)) if why == SHOWN_SINCE => continue,
                Err(stopped) => return stopped.answer(stored.ask_no),
            }
            // It was answered since it was found to need no decision.
            let Some(path) = path else { continue };
            let puts = match tree.brings(&by, &path, act, contents.clone(), room).await {
                Ok(puts) => puts,
                Err(why) if why == KEEPS_CHANGING => continue,
                Err(why) => return self.not_brought(of, &why).await,
            };
            match self.puts(&of, stored, shown, Some(puts)).await {
                Ok(()) => {
                    let done = if act == Act::Append {
                        "appended"
                    } else {
                        "written"
                    };
                    return Answer::Ok(object([
                        ("path", stored.path.as_str().into()),
                        ("size", bytes.into()),
                        (done, Value::Bool(true)),
                    ]));
                }
                Err(Stopped::Undone(why)) if why == KEEPS_CHANGING || why == SHOWN_SINCE => {}
                Err(stopped) => return self.stopped(of, stored.ask_no, stopped).await,
            }
        }
        self.undone(of, &KEEPS_CHANGING).await
    }

    /// Whether what the run is to bring may be put in its place, as things
    /// stand. Its person is asked where they have to be, and nothing is kept
    /// of it where it may.
    async fn may_be_put(
        &self,
        of: &Of,
        stored: &Arc<Stored>,
        shown: Option<u64>,
    ) -> Result<(), Stopped> {
        match self.puts(of, stored, shown, None).await {
            Err(Stopped::Undone(why)) if why == NOTHING_BROUGHT => Ok(()),
            decided => decided,
        }
    }

    /// Has what was brought put in its place, in the transaction that decides
    /// that it may be. Without any it comes to `NOTHING_BROUGHT` where it may.
    ///
    /// `shown` is what the attempt had been shown when what it brings was
    /// looked through. Shown more by now, it is `SHOWN_SINCE`, before anybody
    /// is asked and before anything is put: a credential that came while the
    /// write was on its way is looked for in it too.
    async fn puts(
        &self,
        of: &Of,
        stored: &Arc<Stored>,
        shown: Option<u64>,
        puts: Option<Puts>,
    ) -> Result<(), Stopped> {
        let (at, asked, tree) = (of.clone(), stored.clone(), self.tree.clone());
        let puts = Arc::new(Mutex::new(puts));
        let decided = move |tx: &WriteTx<'_>, looked: &Looked| {
            let live = at.live(tx, false)?;
            if Self::shown(&live, &at)? != shown {
                return Err(Halt::Undone(SHOWN_SINCE));
            }
            let runnable = live.runnable(&at)?;
            let (_, guarded) = Self::question(&live, &runnable, &asked, &*tree)?;
            // Its permission carries nothing, and is used here.
            drop(once(tx, &at, &live, &runnable, looked, guarded)?);
            let puts = puts.lock().unwrap_or_else(PoisonError::into_inner).take();
            let puts = puts.ok_or(NOTHING_BROUGHT).map_err(Halt::Undone)?;
            puts(&live.rows, &live.run.read_scopes).map_err(Halt::Undone)
        };
        self.guarded(of, decided).await
    }

    /// Deletes the file its person was asked about, in the transaction that
    /// finds it is that one still and uses their yes up. With another there
    /// they are asked again. Where it is gone by the time they said yes there
    /// is nothing left to ask, and nothing to delete.
    async fn deleted(&self, of: Of, stored: &Arc<Stored>) -> Answer {
        let (at, asked, tree) = (of.clone(), stored.clone(), self.tree.clone());
        let decided = move |tx: &WriteTx<'_>, looked: &Looked| {
            let live = at.live(tx, false)?;
            let runnable = live.runnable(&at)?;
            let (path, guarded) = Self::question(&live, &runnable, &asked, &*tree)?;
            let (ask_no, digest) = (asked.ask_no, guarded.digest);
            let allowed = Line {
                digest,
                state: Asked::Answered { allowed: true },
            };
            let line = rows::line(&live.rows, at.run, ask_no)?;
            if guarded.stands == Some(0) && line == Some(allowed) {
                let state = Asked::Spent;
                rows::decide(&live.rows, at.run, ask_no, &Line { digest, state })?;
                return Ok(false);
            }
            drop(once(tx, &at, &live, &runnable, looked, guarded)?);
            let gone = tree.delete(&live.rows, &path).map_err(Halt::Undone);
            let (was, drew_on) = gone?;
            rows::reads(&live.rows, &live.run, &drew_on)?;
            Ok(was)
        };
        match self.guarded(&of, decided).await {
            Ok(was) => Answer::Ok(object([
                ("deleted", Value::Bool(was)),
                ("path", stored.path.as_str().into()),
            ])),
            Err(stopped) => self.stopped(of, stored.ask_no, stopped).await,
        }
    }

    /// Tells what is there, once its person lets that be told.
    async fn told(&self, of: Of, stored: &Arc<Stored>) -> Answer {
        let (by, tree, named) = (self.by(&of, false), &self.tree, stored.path.as_str());
        let (at, asked, its) = (of.clone(), stored.clone(), tree.clone());
        let decided = move |tx: &WriteTx<'_>, looked: &Looked| {
            let live = at.live(tx, false)?;
            let runnable = live.runnable(&at)?;
            let (path, guarded) = Self::question(&live, &runnable, &asked, &*its)?;
            drop(once(tx, &at, &live, &runnable, looked, guarded)?);
            let most = runnable.limits.max_response_size.min(carried(&path));
            Ok((path, most))
        };
        let (path, most) = match self.guarded(&of, decided).await {
            Ok(allowed) => allowed,
            Err(stopped) => return stopped.answer(stored.ask_no),
        };
        let member = |name: &str, value: Value| {
            let said = object([("path", named.into()), (name, value)]);
            Answer::Ok(said)
        };
        let told = match stored.act {
            Act::Read => match tree.read(&by, &path, most).await {
                Ok(Found::Contents { bytes, drew_on }) => {
                    return self.file_read(of, named, &bytes, drew_on).await;
                }
                Ok(Found::TooLarge(bytes)) => Ok(too_large("file", bytes, most)),
                Ok(Found::Nothing) => Ok(Answer::guest(
                    "not_found",
                    &format!("There is no file {named}."),
                )),
                Err(why) => Err(why),
            },
            Act::List => tree.list(&by, &path).await.map(|files| {
                let size: usize = files.iter().map(|name| name.len() + 3).sum();
                if size as u64 > most {
                    return too_large("listing", size as u64, most);
                }
                let files = files.iter().map(|name| name.as_str().into());
                member("files", Value::List(files.collect()))
            }),
            _ => {
                let is = tree.exists(&by, &path).await;
                is.map(|is| member("exists", Value::Bool(is)))
            }
        };
        match told {
            Ok(answer) => answer,
            Err(why) => self.stopped(of, stored.ask_no, Stopped::Undone(why)).await,
        }
    }

    /// What its guest is told of an act that came to nothing, or nothing where
    /// nobody can say whether it did. That stays with the run, however it
    /// ends: an append that is made again would be there twice.
    async fn stopped(&self, of: Of, ask_no: u64, stopped: Stopped) -> Answer {
        match stopped {
            Stopped::Failed(why) | Stopped::Undone(why) if why.class == Class::Uncertain => {
                let post = of.post(Callback::Storage);
                self.came(&of, post, Known::Unknown).await;
                Answer::Unsure
            }
            Stopped::Undone(why) => self.undone(of, &why).await,
            stopped => stopped.answer(ask_no),
        }
    }

    /// The same where nothing was to be done yet, so that none of it was is in
    /// no doubt.
    async fn not_brought(&self, of: Of, why: &Refusal) -> Answer {
        if why.class == Class::Uncertain {
            return Answer::refused("unavailable");
        }
        self.undone(of, why).await
    }

    /// What its guest is told of an act that was not done, for `why`.
    /// Refused because the attempt is over, it is told so by its rows. That
    /// a file was to hold what the run was shown is said where the run's
    /// person reads what it does, by a reason of its own: it is no path that
    /// was denied.
    async fn undone(&self, of: Of, why: &Refusal) -> Answer {
        let told = *why == HOLDS_WHAT_WAS_SHOWN;
        let still = self.step(move |tx| {
            let live = of.live(tx, false)?;
            if told {
                denied(&live, CREDENTIAL_IN_FILE)?;
            }
            Ok(())
        });
        match still.await {
            Ok(()) => refused(why),
            Err(answer) => answer,
        }
    }

    /// The path the run asks to write to, where it is still to be decided
    /// whether it may, and what its attempt was shown. A number that needs no
    /// decision is answered as it stands, whether or not there is room by
    /// now.
    fn undecided(
        tx: &WriteTx<'_>,
        of: &Of,
        stored: &Stored,
        tree: &dyn Tree,
    ) -> Step<(Option<String>, Option<u64>)> {
        let live = of.live(tx, false)?;
        let (path, guarded) = Self::question(&live, &live.runnable(of)?, stored, tree)?;
        let line = rows::line(&live.rows, of.run, stored.ask_no)?;
        let stands = standing(line.as_ref(), guarded.digest);
        let shown = Self::shown(&live, of)?;
        Ok(((stands == Standing::Decide).then_some(path), shown))
    }

    /// What the attempt was shown, as far as what it brings is looked
    /// through for it: none before the first credential it asked for was
    /// answered, and from then on how many askings of its run were. Two
    /// that are the same say that nothing was shown between them.
    fn shown(live: &Live<'_, '_>, of: &Of) -> Result<Option<u64>, StoreError> {
        let answered = rows::shown(&live.rows, of.run)?;
        Ok((live.holder && answered > 0).then_some(answered))
    }

    /// The path that is reached, and what its person is asked about it, if
    /// the manifest has the run ask at all.
    fn question<S>(
        live: &Live<'_, '_>,
        runnable: &Runnable,
        stored: &Stored,
        tree: &dyn Tree,
    ) -> Result<(String, Guarded), Halt<S>> {
        let undeclared = |message: &str| {
            denied(live, "storage_denied")?;
            answered(Answer::guest("storage_denied", message))
        };
        let act = stored.act;
        if !may(&runnable.storage, act) {
            return undeclared(&format!(
                "The manifest does not name {} of files.",
                act.name()
            ));
        }
        let path = path_of(act, &stored.path);
        let declared = path.and_then(|path| Some((covering(&runnable.storage, &path)?, path)));
        let Some((declared, path)) = declared else {
            return undeclared("The path is outside what the manifest names.");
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
        let stands = match act {
            Act::Write | Act::Delete => match tree.stands(&live.rows, &path) {
                // No file can be there, and nobody is asked about one.
                Err(why) if why.class == Class::InvalidArgument => return answered(refused(&why)),
                stands => Some(stands?),
            },
            _ => None,
        };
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
            stands,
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

    /// A form that ends in the first byte that is new begins no further back
    /// than what is looked through does, and one that begins in the last byte
    /// that stood ends no later.
    #[test]
    fn where_what_is_added_meets_what_stood_all_one_form_could_be_in_is_looked_through() {
        let (form, around) = (vec![b'f'; MAX_FORM_BYTES], b"more".repeat(9));
        // The longest form there may be, with all but one byte of it in what
        // stood, and with all but one in what is new.
        let whole = [&around[..], &form[..], &around[..]].concat();
        let stood = around.len() + form.len() - 1;
        let looked = joined(&whole, whole.len() - stood);
        assert!(looked.starts_with(&form));
        let looked = joined(&whole, whole.len() - around.len() - 1);
        assert!(looked.ends_with(&form));
        assert!(looked.len() <= 2 * (MAX_FORM_BYTES - 1));
        // Of a file and an addition shorter than that, all of both.
        assert_eq!(joined(&around, 9), around);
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
