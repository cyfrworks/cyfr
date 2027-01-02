// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What Sanctum needs from above it. Each is handed to it when it is made,
//! holds no store of its own, and reads through the transaction it is
//! given.

use std::collections::BTreeMap;
use std::sync::Arc;

use arca::AthanorRead;
use prima::chat::{Need, Platform};
use prima::digest::Digest;
use prima::task::{BoxFuture, Tasks};
use prima::{
    Catalog, Class, EntryId, EntryRef, OpName, Reason, Refusal, ScopeSet, Seq, SharedThreadId,
    StandingId, StreamName, ThreadId, ThreadRef,
};
use serde::{Deserialize, Serialize};

use crate::cards::{Code, Defined, Defining, Definition};
use crate::custody::Custody;
use crate::gate::{Caller, Execution, Outcome, RawCall, RawSubject, Subscription};
use crate::people::Freshness;
use crate::ways::Opened;
use crate::witness::Witness;

pub struct Ports {
    /// Every operation and stream of the home, from the generated roster.
    pub catalog: Catalog,
    pub fences: Arc<dyn ExecutionFences>,
    pub entries: Arc<dyn EntryFacts>,
    pub tools: Arc<dyn ToolProxy>,
    pub definitions: Arc<dyn Definitions>,
    pub handlers: Arc<dyn Handlers>,
    pub directory: Arc<dyn DirectoryTransport>,
    /// How often that is asked, and how long the home goes without it.
    pub freshness: Freshness,
    pub custody: Custody,
    /// The chat platforms this home has a bridge to, and where each bridge
    /// sends the tokens of a chat.
    pub chats: Chats,
    /// The ways to the home that are open.
    pub ways: Opened,
    /// Who is told of what is taken away.
    pub witness: Arc<dyn Witness>,
    pub tasks: Arc<dyn Tasks>,
}

/// What the bridge of each platform needs of the tokens a chat is paired
/// with. Nobody pairs a chat of one that is not here.
pub type Chats = BTreeMap<Platform, Vec<Need>>;

/// Which attempt of a run and which step of a turn their owners hold open.
/// A caller that says it is one is believed only by this.
///
/// It is asked when a call is decided and again in every transaction the
/// call enters, so an effect commits only for the attempt or the step that
/// is open as it commits.
pub trait ExecutionFences: Send + Sync {
    /// Whether `rows`, those of the person the caller names, hold
    /// `execution` open at this very fence and at the time of their
    /// transaction (`ScopedRead::now`). One that ended, is past its time, was
    /// taken over, or is another person's is not.
    fn holds(&self, rows: &AthanorRead<'_, '_>, execution: Execution) -> Result<bool, Refusal>;

    /// The place among the home's records (`arca::Delivered::seq`) of what last
    /// asked for `execution`, while `rows` hold it open as `holds` says. One
    /// whose person's account was closed after that is refused, whoever read
    /// the account since. None for one they do not, for what is neither a step
    /// of a turn nor an attempt of a run, and of an owner that has neither.
    fn asked_by(
        &self,
        _rows: &AthanorRead<'_, '_>,
        _execution: Execution,
    ) -> Result<Option<Seq>, Refusal> {
        Ok(None)
    }

    /// Everything `execution` has drawn on so far, while `rows` hold it open
    /// as `holds` says: what it writes was written from these. None for one
    /// they do not, and of an owner that keeps no account of it: nothing is
    /// written then, since nobody could say where it came from.
    fn read_scopes(
        &self,
        _rows: &AthanorRead<'_, '_>,
        _execution: Execution,
    ) -> Result<Option<ScopeSet>, Refusal> {
        Ok(None)
    }

    /// Where `execution`, a step of a turn, may act, while `rows` hold it
    /// open as `holds` says: read from the row that has its fence. None for
    /// one they do not, for an attempt of a run, which is in no thread, and
    /// of an owner that has no turns. It says where and gives no right there.
    fn place(
        &self,
        _rows: &AthanorRead<'_, '_>,
        _execution: Execution,
    ) -> Result<Option<Place>, Refusal> {
        Ok(None)
    }

    /// What began `execution`, while `rows` hold it open as `holds` says.
    /// None for one they do not, and of an owner that does not say: no chat
    /// is told more of it than that it waits.
    fn begun_by(
        &self,
        _rows: &AthanorRead<'_, '_>,
        _execution: Execution,
    ) -> Result<Option<BegunBy>, Refusal> {
        Ok(None)
    }

    /// Who of its person's crew makes `execution`, a step of a turn, while `rows`
    /// hold it open as `holds` says. None for one they do not, for an attempt of a
    /// run, and where its owner does not say: it is their Aqua's then.
    fn of_the_crew(
        &self,
        _rows: &AthanorRead<'_, '_>,
        _execution: Execution,
    ) -> Result<Option<OfTheCrew>, Refusal> {
        Ok(None)
    }
}

/// One of a person's crew who answers a turn.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OfTheCrew {
    /// What its person called it as the turn began, in their own words.
    pub called: String,
    /// Whether it answers as their Aqua, and not as itself.
    pub as_aqua: bool,
}

/// What an attempt of a run or a turn was begun by, and with it whatever that
/// began in turn.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum BegunBy {
    /// Its person, in CYFR itself.
    Person,
    /// What acts for them when they are not there: a chat they wrote in, a
    /// schedule, a webhook or a feed.
    Standing(StandingId),
}

impl From<Option<StandingId>> for BegunBy {
    fn from(standing: Option<StandingId>) -> Self {
        standing.map_or(Self::Person, Self::Standing)
    }
}

/// Where a turn may act: its own thread, and the one shared thread it was
/// asked beside, if it was asked beside any. A seat says that its person may
/// be in a thread; this says that the turn was asked to act there.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Place {
    thread: ThreadId,
    beside: Option<SharedThreadId>,
}

impl Place {
    pub const fn new(thread: ThreadId, beside: Option<SharedThreadId>) -> Self {
        Self { thread, beside }
    }

    /// The turn's own thread.
    pub const fn thread(&self) -> ThreadId {
        self.thread
    }

    pub const fn beside(&self) -> Option<SharedThreadId> {
        self.beside
    }

    /// Whether `thread` is one of the two.
    pub fn is_of(&self, thread: ThreadRef) -> bool {
        match thread {
            ThreadRef::Own(thread) => thread == self.thread,
            ThreadRef::Shared(thread) => Some(thread) == self.beside,
        }
    }
}

/// What Compendium knows of an entry that the Gate asks.
pub trait EntryFacts: Send + Sync {
    /// The version of `entry` that its person uses, whichever version that
    /// names, or none where they use none.
    fn in_use(&self, rows: &AthanorRead<'_, '_>, entry: &EntryRef)
    -> Result<Option<Code>, Refusal>;

    /// Each tool that the versions of `entry` are which were chosen, and whose it
    /// is, as a person reads that. There is one, unless versions from other
    /// hands came by its name.
    fn makers(
        &self,
        rows: &AthanorRead<'_, '_>,
        entry: &EntryRef,
    ) -> Result<Vec<(Digest, String)>, Refusal>;
}

/// What Opus knows of a tool an outside server offers.
pub trait ToolProxy: Send + Sync {
    /// The tool as its server last declared it, or none.
    fn tool(
        &self,
        rows: &AthanorRead<'_, '_>,
        server: &str,
        tool: &str,
    ) -> Result<Option<ToolFacts>, Refusal>;
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ToolFacts {
    /// Of the declaration: another one is another tool.
    pub digest: Digest,
    /// The JSON Schema of its arguments, as its server wrote it.
    pub input_schema: String,
}

/// What a home knows of its person's credentials, for the owner of a thing that is
/// given some.
pub struct Credentials<'a> {
    /// Those that a thing was signed for with and is not given any more.
    pub lost: &'a dyn Fn(&Definition) -> Result<Vec<EntryId>, Refusal>,
    /// Fails unless a thing can be given those it names, and says what each is for
    /// that is for less than the thing asks with it.
    pub fits: &'a dyn Fn(&Definition) -> Result<Vec<String>, Refusal>,
    /// What a card calls one: by its name, and its id after that, or by its id
    /// alone where there is none.
    pub named: &'a dyn Fn(EntryId) -> String,
}

/// What the owner of what a person defines knows of it: of a change that they
/// are asked to sign for, and what they call it.
pub trait Definitions: Send + Sync {
    /// What a confirmation of `operation` with `args` shows before its other
    /// arguments: what the change adds, then what is said by leaving an
    /// argument out, and how each part it changes stands in `rows`. Beside it
    /// is every credential the change gives. Nothing for an operation that is
    /// another's. A change that cannot be made as things stand is refused, by
    /// the rules that it is made by, and nobody is asked to sign for it.
    fn shows(
        &self,
        rows: &AthanorRead<'_, '_>,
        operation: &OpName,
        args: &str,
        credentials: &Credentials<'_>,
    ) -> Result<Defining, Refusal>;

    /// What `_named` is, as it stands in `_rows` and as its person signed for it. None for
    /// one that is gone or that is given no credential.
    fn signed(
        &self,
        _rows: &AthanorRead<'_, '_>,
        _named: Defined<'_>,
    ) -> Result<Option<Definition>, Refusal> {
        Ok(None)
    }

    /// What the schedule, the webhook or the feed `standing` is called in
    /// `rows`. None for one that is gone, and for whatever else acts for its
    /// person.
    fn called(
        &self,
        _rows: &AthanorRead<'_, '_>,
        _standing: StandingId,
    ) -> Result<Option<String>, Refusal> {
        Ok(None)
    }
}

/// A call on its way to whoever owns its name.
pub struct Dispatch {
    pub caller: Caller,
    pub name: OpName,
    pub raw: RawCall,
}

/// A subscription on its way to whoever owns its name.
pub struct Subscribe {
    pub caller: Caller,
    pub name: StreamName,
    pub subject: RawSubject,
    pub after: Option<Seq>,
}

/// Every operation and stream of the home by name. `cyfrd`'s roster stands
/// behind it.
pub trait Handlers: Send + Sync {
    fn call(&self, call: Dispatch) -> BoxFuture<'_, Outcome>;

    fn subscribe(&self, subscribe: Subscribe) -> BoxFuture<'_, Result<Subscription, Refusal>>;
}

/// Reads account logs from the directory, and names from the registry beside
/// it. Sanctum believes nothing of a log that it does not verify, and decides
/// nothing by a name.
pub trait DirectoryTransport: Send + Sync {
    /// `account`'s log, from its entry `from`.
    fn log(&self, account: &str, from: u64) -> BoxFuture<'_, Result<Logged, Refusal>>;

    /// What the registry says of the one name `account` holds. Whatever is
    /// neither of the two it may say is no answer.
    fn name(&self, account: &str) -> BoxFuture<'_, Result<Naming, Refusal>>;
}

/// What a registry says of the name an account holds.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Naming {
    /// The bytes of its answer (`cyfr-handle/v1`), and the host that was
    /// asked, which is the registry the answer has to name.
    Answer { registry: String, answer: Vec<u8> },
    /// It says in its own words that the account holds none.
    Nameless,
}

/// What a directory answers of an account it knows.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Logged {
    /// The bytes of a page of its log.
    Page(Vec<u8>),
    /// The account is closed. Nobody signs this: it ends what the account
    /// had opened, and gives nobody anything.
    Closed,
}

/// A directory has no such account, or has it no more.
pub const ACCOUNT_UNKNOWN: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("account_unknown"),
    "That account doesn't exist. Try another passkey, or get your @name.",
);
