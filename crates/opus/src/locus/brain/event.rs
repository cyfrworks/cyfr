// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a driver tells the home.
//!
//! What stands beside what is in the types: a version is there exactly
//! where a program named one, a plan beside an account alone, and a usage's
//! models wherever its counts are not unavailable.

use std::fmt;

use prima::json::Members;

use super::Unread;
use super::question::{Question, ToolKind};
use super::relay::Asked;
use super::value::{Detail, Id, Plan, Version, message};
use crate::locus::members::{Made, Record, Taken, records, unsaid, words};

/// One line of a driver's.
#[derive(Clone, PartialEq)]
pub(crate) enum Event {
    Hello(Hello),
    Started(Started),
    /// The program said itself that the session a start resumed is not
    /// there. The program holds none now, and a new start tells it all.
    Gone,
    /// The program's input took the command of this id, which is no word
    /// that it was kept.
    Accepted(Id),
    /// The post of this id was not written: the program takes one only
    /// between its turns. It is written again, as it was, once the turn
    /// under way ends.
    Later(Id),
    Refused(Refused),
    /// Something the program itself said or did.
    Native {
        /// The generation its session was started with.
        generation: u64,
        /// The work the program was given last. Of none, it is no part of
        /// any turn.
        work: Option<Id>,
        what: Native,
    },
    Models(Listing),
    Status(Status),
    Forgot(Forgot),
    Updated {
        id: Id,
        did: Updated,
    },
    /// What the program has running while it waits, in words a person
    /// reads. It stands until another says otherwise.
    Background(Vec<Id>),
    /// The program that waits began something by itself, which its driver
    /// holds unread for the next work or post.
    Woke,
    /// Something of a request the program makes with a provider's key. It is
    /// none of the program's words, and of no work.
    Relay(Asked),
    /// The driver's last line: why it ends of itself. Nothing after it is
    /// acted on.
    Ending(Ending),
}

records! {
    /// A driver's first line, and its only one of the kind.
    Hello {
        version "v": u64,
        driver: Id,
        /// The driver process's own id, fresh for each.
        boot: Id,
    }

    /// How a start was taken.
    Started {
        /// The program's own id of the session, which a later start goes on
        /// with.
        session: Id,
        /// Whether it is new.
        fresh: bool,
        /// Those of the start's pending posts that the session's transcript
        /// holds.
        held: Vec<Id>,
        /// Where the program did not say that it needs a sign-in, nothing
        /// is said of its account.
        account: Option<SignedOut>,
        version: Option<Version>,
    }

    /// The program's own removal of a session was asked and confirmed.
    Forgot {
        id: Id,
        session: Id,
    }

    /// A piece of a message's text, as it is written.
    Piece {
        message: Id,
        delta: String,
    }

    /// A message whole.
    Said {
        message: Id,
        text: String,
    }

    /// The start or the end of one run of the program's own tool. A call of
    /// the home's tools is never one.
    OwnRun {
        /// The same on its start and on its end.
        call: Id,
        name: String,
        kind: ToolKind,
        phase: Phase,
        /// What it does, or what it changed.
        detail: Option<Detail>,
    }

    /// A call the program makes of one of the home's tools, which the Gate
    /// decides.
    ToolCall {
        ask: Id,
        name: String,
        arguments: Members,
    }

    /// The end of a native turn.
    Idle {
        /// The posts it answered. A turn the program began by itself
        /// answers none.
        answered: Vec<Id>,
        stop: Stop,
    }

    /// Why a turn failed.
    Failure {
        kind "type": FailureKind,
        /// The driver's one-line kind and the program's own words, masked
        /// before anybody is shown them (`held`).
        message: Detail,
    }

    ModelCounts {
        model: Id,
        counts: Counts,
    }

    Counts {
        input_tokens: u64,
        output_tokens: u64,
        cache_read_tokens: u64,
        cache_write_tokens: u64,
    }

    /// What a program can be started with.
    Listing {
        id: Id,
        models: Vec<Model>,
        /// The access choices, the first of which a start that names none
        /// takes.
        access: Vec<Access>,
        /// The model the program takes when a start names none, where it
        /// says.
        default: Option<Id>,
    }

    Model {
        id: Id,
        /// The name a person reads.
        name: String,
        efforts: Vec<String>,
    }

    Access {
        id: Id,
        /// The words a person reads.
        name: String,
    }
}

/// What a resumed session says of the posts its start named.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Resumed {
    /// Those its transcript holds. The program has them and may never have
    /// answered: each is gone on with, and never written again.
    pub(crate) held: Vec<Id>,
    /// Those it does not. Nothing shows that the program never had them, so
    /// each is uncertain, and never written again either.
    pub(crate) uncertain: Vec<Id>,
}

impl Started {
    /// What became of the posts its start named as `pending`.
    pub(crate) fn resumed(&self, pending: &[Id]) -> Resumed {
        let is_held = |id: &Id| self.held.contains(id);
        let (held, uncertain) = pending.iter().cloned().partition(is_held);
        Resumed { held, uncertain }
    }
}

/// A command that was not done.
#[derive(Clone, PartialEq)]
pub(crate) struct Refused {
    pub(crate) id: Id,
    /// The driver's sentence, with the program's own words in it: masked
    /// before anybody is shown it (`held`).
    pub(crate) reason: Detail,
    pub(crate) how: Refusal,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Refusal {
    /// It failed. An update may have left another version all the same, which
    /// `program` says then.
    Plain {
        /// Whether the program said that it needs a sign-in.
        account: Option<SignedOut>,
        /// How the program was found, where the command could not be put to
        /// it.
        program: Option<Standing>,
    },
    /// The program, at the version installed, has no documented way to do
    /// it.
    Unsupported,
    /// It may have been done, so nobody asks it again.
    Uncertain,
    /// The program's own removal passed over the session, as it will again.
    Skipped,
}

/// The program's own lines. While none comes, the program is silent.
#[derive(Clone, PartialEq)]
pub(crate) enum Native {
    Text(Piece),
    Said(Said),
    Own(OwnRun),
    Ask(ToolCall),
    Question(Question),
    /// The program waits no more on the question of this id.
    Unasked(Id),
    Usage(Usage),
    Idle(Idle),
    Error(Failure),
    /// Another session of the program's own wrote to it, or may have: all it
    /// says and calls from here on may follow from that.
    Written,
}

/// What a program used.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct Usage {
    pub(crate) of: Measure,
    pub(crate) counted: Counted,
}

/// What a usage's counts are of.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Measure {
    /// This result alone. Its id gives no order.
    Result(Id),
    /// All this native thread used so far, across its models and its
    /// starts: what is new is what it is more than the last. One below the
    /// last begins again from nothing.
    Total(Id),
}

#[derive(Debug, Clone, PartialEq)]
pub(crate) enum Counted {
    /// Every model's counts, each counted once.
    Complete(Vec<ModelCounts>),
    /// Those that are known. Some are not.
    Partial(Vec<ModelCounts>),
    /// The program said none. That is not zero.
    Unavailable,
}

/// How a program stands and what its account is, as the program answered
/// each. Nothing else says that one is signed in.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct Status {
    pub(crate) id: Id,
    pub(crate) program: Standing,
    /// Of an available program alone. One that is available and names none
    /// did not answer that question, which may be asked again.
    pub(crate) account: Option<Account>,
    /// What its driver does with the program as it stands.
    pub(crate) offers: Vec<Offer>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Standing {
    /// There is no such file.
    Missing,
    /// It cannot be run.
    Blocked,
    /// Its version is below what its driver drives, or it lacks what its
    /// driver needs beside it.
    Outdated(Version),
    Available(Version),
    /// It runs, and names no version its driver reads.
    Unknown,
}

/// None of these says that a provider still takes the credential.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Account {
    SignedIn {
        plan: Option<Plan>,
    },
    /// A key is set up in the program,
    Key {
        /// each named by what it is for, where the program says.
        connections: Option<Vec<Id>>,
    },
    SignedOut,
    /// The program asks for none.
    NotNeeded,
    /// It has no documented way to say.
    Unknown,
}

/// What an update did.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Updated {
    Installed {
        after: Version,
    },
    Changed {
        before: Version,
        after: Version,
    },
    Unchanged {
        version: Version,
    },
    /// It ended well, and the program then named no version.
    Unknown {
        before: Option<Version>,
    },
}

words! {
    /// Why a native turn ended.
    Stop {
        EndTurn = "end_turn",
        Limit = "limit",
        /// The program says it was cancelled, on its own side or by its
        /// driver.
        Cancelled = "cancelled",
        Error = "error",
    }

    Phase {
        Start = "start",
        End = "end",
    }

    /// Why a turn failed, by the program's own typed error.
    FailureKind {
        InvalidRequest = "invalid_request",
        Authentication = "authentication",
        /// How fast it may ask.
        RateLimited = "rate_limited",
        /// A plan's, a credit's or a spending limit, used up.
        UsageLimited = "usage_limited",
        Overloaded = "overloaded",
        /// A request the program gave up on.
        TimedOut = "timed_out",
        ProviderError = "provider_error",
        UnknownModel = "unknown_model",
    }

    /// What a driver does with its program by a documented way.
    Offer {
        /// Of one that is missing,
        Install = "install",
        /// and of one that names its version.
        Update = "update",
    }

    /// Why a driver ends of itself: its own finding, and never its
    /// program's words.
    Ending {
        /// A start, or the home's tools, were not answered in time.
        Unanswered = "unanswered",
        /// The program did not give the session it was to go on with, and
        /// did not say that it is gone: nothing ran, and it stays.
        Uncertain = "uncertain",
        /// The program asked its person what the wire cannot carry: nothing
        /// was answered, and the work was stopped.
        Asked = "asked",
        /// The program did not list its MCP servers.
        ServersUnlisted = "servers_unlisted",
        /// The program refused its server or its session.
        Refused = "refused",
        /// The program is older than the first its driver drives.
        Outdated = "outdated",
        /// It names no version its driver reads, speaks another protocol or
        /// has no way to go on with a session.
        Unsupported = "unsupported",
        /// The program's process ended, or took no more input.
        Ended = "ended",
        /// The program, or what it runs in, could not be made.
        Unrunnable = "unrunnable",
        /// The program answered past its bound, or named no session its
        /// driver can use.
        Unreadable = "unreadable",
        /// The program does not take the model, the effort or the access.
        Unfit = "unfit",
        /// The start's tools are past what the program takes whole.
        TooManyTools = "too_many_tools",
        /// The program has a sign-in of its own, which it uses before the key
        /// it was started with.
        SignedIn = "signed_in",
        /// The driver and the home did not read each other.
        Broken = "broken",
    }

    Accounting {
        Complete = "complete",
        Partial = "partial",
        Unavailable = "unavailable",
    }

    /// How a program stands.
    ProgramWord {
        Missing = "missing",
        Blocked = "blocked",
        Outdated = "outdated",
        Available = "available",
        Unknown = "unknown",
    }

    AccountWord {
        SignedIn = "signed_in",
        Key = "key",
        SignedOut = "signed_out",
        NotNeeded = "not_needed",
        Unknown = "unknown",
    }

    /// The one thing a start and a refusal may say of an account.
    SignedOut {
        SignedOut = "signed_out",
    }

    /// What an update did.
    Change {
        Installed = "installed",
        Changed = "changed",
        Unchanged = "unchanged",
        Unknown = "unknown",
    }

    /// What a refusal that is no plain one says.
    Why {
        Unsupported = "unsupported",
        Uncertain = "uncertain",
        Skipped = "skipped",
    }
}

unsaid!(Refused);

/// Its name alone: it carries what a program said.
impl fmt::Debug for Native {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.name())
    }
}

/// Its name alone, likewise.
impl fmt::Debug for Event {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "the event {}", self.name())
    }
}

impl Native {
    const fn name(&self) -> &'static str {
        match self {
            Self::Text(_) => "text",
            Self::Said(_) => "said",
            Self::Own(_) => "own",
            Self::Ask(_) => "ask",
            Self::Question(_) => "question",
            Self::Unasked(_) => "unasked",
            Self::Usage(_) => "usage",
            Self::Idle(_) => "idle",
            Self::Error(_) => "error",
            Self::Written => "written",
        }
    }

    fn read(name: &str, members: Taken) -> Result<Self, Unread> {
        let read = match name {
            "text" => members.record().map(Self::Text),
            "said" => members.record().map(Self::Said),
            "own" => members.record().map(Self::Own),
            "ask" => members.record().map(Self::Ask),
            "question" => members.record().map(Self::Question),
            "unasked" => members.one("question").map(Self::Unasked),
            "usage" => members.record().map(Self::Usage),
            "idle" => members.record().map(Self::Idle),
            "error" => members.record().map(Self::Error),
            "written" => members.all(Self::Written),
            _ => return Err(Unread::Unknown),
        };
        read.ok_or(Unread::Unreadable)
    }

    #[cfg(any(test, feature = "testkit"))]
    fn give(&self, made: Made) -> Made {
        match self {
            Self::Text(piece) => piece.give(made),
            Self::Said(said) => said.give(made),
            Self::Own(run) => run.give(made),
            Self::Ask(call) => call.give(made),
            Self::Question(question) => question.give(made),
            Self::Unasked(question) => made.with("question", question),
            Self::Usage(usage) => usage.give(made),
            Self::Idle(idle) => idle.give(made),
            Self::Error(failure) => failure.give(made),
            Self::Written => made,
        }
    }
}

impl Event {
    /// The message's name.
    pub(crate) const fn name(&self) -> &'static str {
        match self {
            Self::Hello(_) => "hello",
            Self::Started(_) => "started",
            Self::Gone => "gone",
            Self::Accepted(_) => "accepted",
            Self::Later(_) => "later",
            Self::Refused(_) => "refused",
            Self::Native { what, .. } => what.name(),
            Self::Models(_) => "models",
            Self::Status(_) => "status",
            Self::Forgot(_) => "forgot",
            Self::Updated { .. } => "updated",
            Self::Background(_) => "background",
            Self::Woke => "woke",
            Self::Relay(asked) => asked.name(),
            Self::Ending(_) => "ending",
        }
    }

    /// What a line of a driver's says.
    pub(crate) fn read(line: &[u8]) -> Result<Self, Unread> {
        let (name, mut members) = message(line)?;
        let read = match name.as_str() {
            "hello" => members.record().map(Self::Hello),
            "started" => members.record().map(Self::Started),
            "gone" => members.all(Self::Gone),
            "accepted" => members.one("id").map(Self::Accepted),
            "later" => members.one("id").map(Self::Later),
            "refused" => members.record().map(Self::Refused),
            "models" => members.record().map(Self::Models),
            "status" => members.record().map(Self::Status),
            "forgot" => members.record().map(Self::Forgot),
            "updated" => members.take("id").and_then(|id| {
                let did = members.record()?;
                Some(Self::Updated { id, did })
            }),
            "background" => members.one("on").map(Self::Background),
            "woke" => members.all(Self::Woke),
            "ending" => members.one("why").map(Self::Ending),
            "request" | "body" | "more" | "dropped" => {
                let asked = Asked::read(&name, members).ok_or(Unread::Unknown)?;
                asked.map(Self::Relay)
            }
            native => {
                let (generation, work) = (members.take("gen"), members.take("work"));
                let what = Native::read(native, members)?;
                generation.zip(work).map(|(generation, work)| Self::Native {
                    generation,
                    work,
                    what,
                })
            }
        };
        read.ok_or(Unread::Unreadable)
    }

    /// The line a driver writes it as.
    #[cfg(any(test, feature = "testkit"))]
    pub(crate) fn line(&self) -> String {
        let made = Made::message(self.name());
        let made = match self {
            Self::Hello(hello) => hello.give(made),
            Self::Started(started) => started.give(made),
            Self::Gone | Self::Woke => made,
            Self::Accepted(id) | Self::Later(id) => made.with("id", id),
            Self::Refused(refused) => refused.give(made),
            Self::Native {
                generation,
                work,
                what,
            } => what.give(made.with("gen", generation).with("work", work)),
            Self::Models(listing) => listing.give(made),
            Self::Status(status) => status.give(made),
            Self::Forgot(forgot) => forgot.give(made),
            Self::Updated { id, did } => did.give(made.with("id", id)),
            Self::Background(on) => made.with("on", on),
            Self::Relay(Asked::Request(request)) => request.give(made),
            Self::Relay(Asked::Body(piece)) => piece.give(made),
            Self::Relay(Asked::More(more)) => more.give(made),
            Self::Relay(Asked::Dropped(id)) => made.with("id", id),
            Self::Ending(why) => made.with("why", why),
        };
        made.line()
    }
}

/// Beside a `why`, an account and a program are left over.
impl Record for Refused {
    fn take(members: &mut Taken) -> Option<Self> {
        let how = match members.take("why")? {
            Some(Why::Unsupported) => Refusal::Unsupported,
            Some(Why::Uncertain) => Refusal::Uncertain,
            Some(Why::Skipped) => Refusal::Skipped,
            None => {
                let account = members.take("account")?;
                let program = match members.take("program")? {
                    Some(program) => Some(Standing::of(program, members)?),
                    None => None,
                };
                Refusal::Plain { account, program }
            }
        };
        Some(Self {
            id: members.take("id")?,
            reason: members.take("reason")?,
            how,
        })
    }

    fn give(&self, made: Made) -> Made {
        let made = made.with("id", &self.id).with("reason", &self.reason);
        match &self.how {
            Refusal::Plain { account, program } => {
                let made = made.with("account", account);
                match program {
                    Some(program) => program.give(made),
                    None => made,
                }
            }
            Refusal::Unsupported => made.with("why", &Why::Unsupported),
            Refusal::Uncertain => made.with("why", &Why::Uncertain),
            Refusal::Skipped => made.with("why", &Why::Skipped),
        }
    }
}

impl Standing {
    /// How a program stands that is `program`, its version beside it where
    /// it named one.
    fn of(program: ProgramWord, members: &mut Taken) -> Option<Self> {
        Some(match program {
            ProgramWord::Missing => Self::Missing,
            ProgramWord::Blocked => Self::Blocked,
            ProgramWord::Outdated => Self::Outdated(members.take("version")?),
            ProgramWord::Available => Self::Available(members.take("version")?),
            ProgramWord::Unknown => Self::Unknown,
        })
    }

    fn give(&self, made: Made) -> Made {
        let made = |word: ProgramWord| made.with("program", &word);
        match self {
            Self::Missing => made(ProgramWord::Missing),
            Self::Blocked => made(ProgramWord::Blocked),
            Self::Outdated(version) => made(ProgramWord::Outdated).with("version", version),
            Self::Available(version) => made(ProgramWord::Available).with("version", version),
            Self::Unknown => made(ProgramWord::Unknown),
        }
    }
}

impl Record for Status {
    fn take(members: &mut Taken) -> Option<Self> {
        let offers: Vec<Offer> = members.take("offers")?;
        let is_new = |(at, offer): (usize, &Offer)| !offers[..at].contains(offer);
        let once = offers.iter().enumerate().all(is_new);
        let program = Standing::of(members.take("program")?, members)?;
        let account = match program {
            Standing::Available(_) => Account::of(members)?,
            Standing::Missing | Standing::Blocked | Standing::Outdated(_) | Standing::Unknown => {
                None
            }
        };
        let id = members.take("id")?;
        once.then_some(Self {
            id,
            program,
            account,
            offers,
        })
    }

    fn give(&self, made: Made) -> Made {
        let made = made.with("id", &self.id).with("offers", &self.offers);
        let made = self.program.give(made);
        match &self.account {
            Some(account) => account.give(made),
            None => made,
        }
    }
}

impl Account {
    /// The account beside an available program, or none where it did not
    /// say.
    fn of(members: &mut Taken) -> Option<Option<Self>> {
        let Some(word) = members.take::<Option<AccountWord>>("account")? else {
            return Some(None);
        };
        Some(Some(match word {
            AccountWord::SignedIn => Self::SignedIn {
                plan: members.take("plan")?,
            },
            AccountWord::Key => Self::Key {
                connections: members.take("connections")?,
            },
            AccountWord::SignedOut => Self::SignedOut,
            AccountWord::NotNeeded => Self::NotNeeded,
            AccountWord::Unknown => Self::Unknown,
        }))
    }

    fn give(&self, made: Made) -> Made {
        let made = |word: AccountWord| made.with("account", &word);
        match self {
            Self::SignedIn { plan } => made(AccountWord::SignedIn).with("plan", plan),
            Self::Key { connections } => made(AccountWord::Key).with("connections", connections),
            Self::SignedOut => made(AccountWord::SignedOut),
            Self::NotNeeded => made(AccountWord::NotNeeded),
            Self::Unknown => made(AccountWord::Unknown),
        }
    }
}

impl Record for Updated {
    fn take(members: &mut Taken) -> Option<Self> {
        let change = members.take("change")?;
        let before: Option<Version> = members.take("before")?;
        let after: Option<Version> = members.take("after")?;
        match (change, before, after) {
            (Change::Installed, None, Some(after)) => Some(Self::Installed { after }),
            (Change::Changed, Some(before), Some(after)) if before != after => {
                Some(Self::Changed { before, after })
            }
            (Change::Unchanged, Some(before), Some(version)) if before == version => {
                Some(Self::Unchanged { version })
            }
            (Change::Unknown, before, None) => Some(Self::Unknown { before }),
            (Change::Installed | Change::Changed | Change::Unchanged | Change::Unknown, _, _) => {
                None
            }
        }
    }

    fn give(&self, made: Made) -> Made {
        let made = |change: Change| made.with("change", &change);
        match self {
            Self::Installed { after } => made(Change::Installed).with("after", after),
            Self::Changed { before, after } => made(Change::Changed)
                .with("before", before)
                .with("after", after),
            Self::Unchanged { version } => made(Change::Unchanged)
                .with("before", version)
                .with("after", version),
            Self::Unknown { before } => made(Change::Unknown).with("before", before),
        }
    }
}

/// Beside counts that are unavailable, a list of models is left over.
impl Record for Usage {
    fn take(members: &mut Taken) -> Option<Self> {
        let of = match (members.take("result")?, members.take("total")?) {
            (Some(result), None) => Measure::Result(result),
            (None, Some(total)) => Measure::Total(total),
            (None, None) | (Some(_), Some(_)) => return None,
        };
        let counted = match members.take("accounting")? {
            Accounting::Complete => Counted::Complete(members.take("models")?),
            Accounting::Partial => Counted::Partial(members.take("models")?),
            Accounting::Unavailable => Counted::Unavailable,
        };
        Some(Self { of, counted })
    }

    fn give(&self, made: Made) -> Made {
        let made = match &self.of {
            Measure::Result(result) => made.with("result", result),
            Measure::Total(total) => made.with("total", total),
        };
        let made = |accounting: Accounting| made.with("accounting", &accounting);
        match &self.counted {
            Counted::Complete(models) => made(Accounting::Complete).with("models", models),
            Counted::Partial(models) => made(Accounting::Partial).with("models", models),
            Counted::Unavailable => made(Accounting::Unavailable),
        }
    }
}
