// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a brain is told and what it says, for whoever has it: the brain
//! wire's own messages without the wire.
//!
//! All a brain says is its program's word. It is shown as what the program
//! said, and grants nothing. What a page may show of it, why it could not do
//! something and what its models and its plan are called, is in the words of
//! a stranger: each goes through `core::told` here, before anybody has it.

use std::fmt;

use prima::ThreadId;
use prima::json::Members;

use crate::core::told::{told, told_whole};
use crate::locus::brain::command::{Block, Config, Media, Tool, ToolName};
use crate::locus::brain::event::{
    self, Account, Counted, FailureKind, Measure, Native, Offer, Phase, Standing, Stop, Updated,
};
use crate::locus::brain::question::{
    About, Asks, Choice, Field, Format, Offered, Outcome, Pick, Question, Takes, ToolKind,
};
use crate::locus::brain::relay::Providers;
use crate::locus::brain::session::Left;
use crate::locus::brain::value::{Id, Version};
use crate::ops::program::Key;

/// The most a person is told of a version, of why a program did not do something,
/// and of a model's id and its name: as much as one of their crew is set to.
const MAX_VERSION_CHARS: usize = 128;
const MAX_SAID_CHARS: usize = 1_024;
const MAX_MODEL_CHARS: usize = 120;

/// Types that hold what people and programs said: each prints as its name
/// alone.
macro_rules! unsaid {
    ($($name:ident),+ $(,)?) => {$(
        impl fmt::Debug for $name {
            fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str(stringify!($name))
            }
        }
    )+};
}

/// The words of an enum of ours, as the wire has them.
macro_rules! kinds {
    ($($(#[$doc:meta])* $name:ident of $wire:ident { $($(#[$case_doc:meta])* $case:ident,)+ })+) => {$(
        $(#[$doc])*
        #[derive(Debug, Clone, Copy, PartialEq, Eq)]
        pub enum $name {
            $($(#[$case_doc])* $case,)+
        }

        impl From<$wire> for $name {
            fn from(of: $wire) -> Self {
                match of {
                    $($wire::$case => Self::$case,)+
                }
            }
        }
    )+};
}

kinds! {
    /// What a run of a program's own tool does, as far as it says.
    BrainToolKind of ToolKind {
        Read,
        Edit,
        Run,
        Search,
        /// A read from the web.
        Fetch,
        Other,
    }

    /// Why a program's turn ended.
    BrainStop of Stop {
        EndTurn,
        Limit,
        Cancelled,
        Error,
    }

    /// Why a program's turn failed, by its own typed error.
    BrainFailure of FailureKind {
        InvalidRequest,
        Authentication,
        RateLimited,
        UsageLimited,
        Overloaded,
        TimedOut,
        ProviderError,
        UnknownModel,
    }

    /// What an option of a question is, as the program says it.
    BrainOption of Offered {
        AllowOnce,
        AllowAlways,
        RejectOnce,
        RejectAlways,
        Other,
    }

    /// What a text a form asks for is to be spelled as.
    BrainFormat of Format {
        Email,
        Uri,
        Date,
        DateTime,
    }
}

/// What a brain is started with.
#[derive(Clone, PartialEq)]
pub struct BrainStart {
    /// The program, as its person calls it.
    pub program: String,
    /// The thread it thinks for: one brain of a program does at a time.
    pub thread: ThreadId,
    /// The program's own settings. One left out is the program's default.
    pub model: Option<String>,
    pub effort: Option<String>,
    /// One of the access choices the program lists. It is the program's own
    /// setting, and no boundary of the home's.
    pub access: Option<String>,
    /// The session of the program's own to go on with. None begins one.
    pub goes_on: Option<BrainSession>,
    /// What it works under.
    pub instructions: Option<String>,
    /// The tools it may call, and no others.
    pub tools: Vec<BrainTool>,
}

/// A session of the program's own, kept in its folder.
#[derive(Clone, PartialEq, Eq)]
pub struct BrainSession {
    /// What the program calls it.
    pub name: String,
    /// The posts of it nobody knows the program to have answered.
    pub pending: Vec<String>,
}

/// One tool a brain is offered.
#[derive(Clone, PartialEq)]
pub struct BrainTool {
    pub name: String,
    pub description: String,
    /// The JSON Schema of its arguments.
    pub parameters: Members,
}

/// What somebody says to a brain.
#[derive(Clone, PartialEq)]
pub struct BrainPost {
    /// What it is kept as, by which everything later names it.
    pub id: String,
    pub content: Vec<BrainBlock>,
    /// What goes before it, for a program that did not hear that.
    pub context: Vec<BrainBlock>,
}

#[derive(Clone, PartialEq, Eq)]
pub enum BrainBlock {
    Text(String),
    /// A picture or a document, of a kind the program reads itself:
    /// `image/jpeg`, `image/png`, `image/gif`, `image/webp` or
    /// `application/pdf`.
    File {
        media_type: String,
        bytes: Vec<u8>,
    },
}

/// How a brain began for a turn.
#[derive(Clone, PartialEq, Eq)]
pub struct BrainBegan {
    /// What the program calls its session, which a later start goes on with.
    pub session: String,
    /// Whether that is new, so that the program knows nothing yet.
    pub fresh: bool,
    /// Whether it goes on with one whose last process nobody is known to have
    /// heard out. What another session of the program's wrote to that, nobody
    /// says any more.
    pub unheard: bool,
    /// The posts the start named as pending that the program has. It may
    /// never have answered them.
    pub held: Vec<String>,
    /// Those nobody knows it to have. None is ever said to it again by
    /// itself.
    pub uncertain: Vec<String>,
    /// Whether the program said that it needs a sign-in.
    pub signed_out: bool,
    pub version: Option<String>,
}

/// What became of a post.
#[derive(Clone, PartialEq, Eq)]
pub enum BrainPosted {
    /// The program took it.
    Taken,
    /// It takes one only once its turn is over, and is given it then.
    Later,
    Refused(BrainRefused),
}

/// Why a program did not do something.
#[derive(Clone, PartialEq, Eq)]
pub struct BrainRefused {
    pub how: BrainNo,
    /// The program's own words, masked.
    pub says: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum BrainNo {
    /// It failed. An update may have left another version all the same, which
    /// `program` says then.
    NotDone {
        /// Whether the program said that it needs a sign-in, and how it was
        /// found where it could not be asked.
        signed_out: bool,
        program: Option<BrainProgram>,
    },
    /// The program, as it is installed, has no documented way to do it.
    Unsupported,
    /// It may have been done. Nobody asks again by itself.
    Uncertain,
    /// The program's own removal passed over the session, as it will again.
    Skipped,
}

/// What a brain says, in the order it says it.
#[derive(Clone, PartialEq)]
pub enum BrainSaid {
    /// The next piece of a message as it is written.
    Writes {
        message: String,
        text: String,
    },
    /// A message whole.
    Said {
        message: String,
        text: String,
    },
    /// A run of one of the program's own tools began or ended.
    Runs(BrainRun),
    /// It calls one of the tools it was offered. Whoever has the turn makes
    /// the call through the Gate, and answers with what came of it.
    Calls(BrainCall),
    /// It asks its person something of its own.
    Asks(BrainQuestion),
    /// It waits for that no more.
    Unasked(String),
    Used(BrainUse),
    /// A turn of the program's is over.
    Rests {
        /// The posts it answered.
        answered: Vec<String>,
        stop: BrainStop,
    },
    Failed {
        kind: BrainFailure,
        says: String,
    },
    /// A post that waited for the program's turn to end was not taken then.
    NotTaken {
        post: String,
        why: BrainRefused,
    },
    /// What goes on in it by itself, in words a person reads.
    Background(Vec<String>),
    /// It began something by itself, which it says once it is given work. That
    /// may be for what another session of the program's wrote to it.
    Woke,
    /// Another session of the program's wrote to it, or may have. All it says
    /// and calls from here on may follow from that.
    Written,
    /// It is over, and nothing follows.
    Over(BrainOver),
}

#[derive(Clone, PartialEq, Eq)]
pub struct BrainRun {
    pub run: String,
    pub name: String,
    pub kind: BrainToolKind,
    pub ended: bool,
    pub detail: Option<String>,
}

#[derive(Clone, PartialEq)]
pub struct BrainCall {
    pub call: String,
    pub tool: String,
    pub arguments: Members,
}

/// What a program used. A total is all its session used so far, and a result
/// what that one alone did.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BrainUse {
    pub of: String,
    pub is_total: bool,
    /// Whether every model's counts are among them. With none at all the
    /// program said nothing, which is not that it used nothing.
    pub is_whole: bool,
    pub models: Vec<BrainCounts>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BrainCounts {
    pub model: String,
    pub input_tokens: u64,
    pub output_tokens: u64,
    pub cache_read_tokens: u64,
    pub cache_write_tokens: u64,
}

/// How a brain ended, and what nobody knows for it.
#[derive(Clone, PartialEq, Eq)]
pub struct BrainOver {
    /// Why, in a sentence for its person.
    pub reason: String,
    /// The driver could not carry a question the program asked.
    pub asked: bool,
    pub left: BrainLeft,
}

/// What nobody knows, and what nobody did, once a brain is over.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct BrainLeft {
    /// The posts the program has, or may have, and did not answer. The start
    /// that goes on with its session names them as pending.
    pub uncertain: Vec<String>,
    /// The post it surely was not given. It waits again.
    pub unwritten: Option<String>,
    /// The call whose answer may not have arrived, and the question whose
    /// reply may not have.
    pub answer: Option<String>,
    pub reply: Option<String>,
    /// The calls and the questions nobody answered.
    pub calls: Vec<String>,
    pub questions: Vec<String>,
}

/// What a program asks while it works. The Gate still decides every CYFR call.
#[derive(Clone, PartialEq)]
pub struct BrainQuestion {
    pub question: String,
    /// Whether it can be declined beside what it offers.
    pub declines: bool,
    pub asks: BrainAsks,
}

#[derive(Clone, PartialEq)]
pub enum BrainAsks {
    /// Leave to run a tool of the program's own: its name, what it does and
    /// what with, where the program says.
    Leave {
        text: String,
        options: Vec<BrainChoice>,
        about: Option<(String, BrainToolKind, Option<String>)>,
    },
    Choice {
        text: String,
        options: Vec<BrainChoice>,
    },
    Form {
        text: Option<String>,
        fields: Vec<BrainField>,
    },
}

#[derive(Clone, PartialEq, Eq)]
pub struct BrainChoice {
    pub id: String,
    pub label: String,
    pub is: BrainOption,
}

#[derive(Clone, PartialEq)]
pub struct BrainField {
    pub name: String,
    pub title: String,
    pub description: Option<String>,
    pub required: bool,
    pub takes: BrainTakes,
}

/// What a field's value is, within what the program documents.
#[derive(Clone, PartialEq)]
pub enum BrainTakes {
    Text {
        /// Whether it is the person's secret, which nobody keeps or logs.
        secret: bool,
        least: Option<u64>,
        most: Option<u64>,
        format: Option<BrainFormat>,
    },
    /// A number. One past what the program takes is refused as it is
    /// answered.
    Number {
        whole: bool,
    },
    Boolean,
    /// One of its options, each a value and its label, or words of the
    /// person's own where it takes `other` ones,
    One {
        options: Vec<(String, String)>,
        other: bool,
    },
    /// or several of them.
    Several {
        options: Vec<(String, String)>,
        other: bool,
        least: Option<u64>,
        most: Option<u64>,
    },
}

/// An answer to a program's question.
#[derive(Clone, PartialEq)]
pub enum BrainReply {
    /// The option of this id.
    Chosen(String),
    /// A form's values by its fields' names. One can be the person's secret.
    Submitted(Members),
    Declined,
}

/// What happened to a reply to a program's question.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BrainReplied {
    Taken,
    /// The program no longer waited on the question.
    Withdrawn,
    /// The program still waited on the question and refused this reply.
    Refused,
}

/// What a program can be started with, of what can be told as it is.
#[derive(Clone, PartialEq, Eq)]
pub struct BrainModels {
    pub models: Vec<BrainModel>,
    /// The access choices by their ids and names. The first is taken by a
    /// start that names none.
    pub access: Vec<(String, String)>,
    /// The model a start that names none takes, where the program says.
    pub default: Option<String>,
}

#[derive(Clone, PartialEq, Eq)]
pub struct BrainModel {
    pub id: String,
    pub name: String,
    pub efforts: Vec<String>,
}

/// How a program stands, as it answered.
#[derive(Clone, PartialEq, Eq)]
pub struct BrainStatus {
    pub program: BrainProgram,
    /// None where the program did not say, and may if it is asked again.
    pub account: Option<BrainAccount>,
    /// Whether it can be installed or updated from here.
    pub installs: bool,
    pub updates: bool,
}

/// How a program was found. A version is the program's word, where it is
/// one.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum BrainProgram {
    Missing,
    /// It cannot be run.
    Blocked,
    Outdated(Option<String>),
    Available(Option<String>),
    Unknown,
}

#[derive(Clone, PartialEq, Eq)]
pub enum BrainAccount {
    SignedIn {
        plan: Option<String>,
    },
    /// A key is set up in it, each named by what it is for.
    Key {
        connections: Vec<String>,
    },
    SignedOut,
    NotNeeded,
    Unknown,
}

/// What an update of a program did.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum BrainUpdated {
    Installed {
        now: Option<String>,
    },
    Changed {
        before: Option<String>,
        now: Option<String>,
    },
    Unchanged {
        version: Option<String>,
    },
    /// It ended well, and the program then named no version.
    Unknown,
}

/// What a program answers something it was asked once.
#[derive(Clone, PartialEq, Eq)]
pub enum BrainAnswer<T> {
    Answered(T),
    Refused(BrainRefused),
}

unsaid!(
    BrainStart,
    BrainSession,
    BrainTool,
    BrainPost,
    BrainBlock,
    BrainBegan,
    BrainPosted,
    BrainRefused,
    BrainSaid,
    BrainRun,
    BrainCall,
    BrainOver,
    BrainQuestion,
    BrainAsks,
    BrainChoice,
    BrainField,
    BrainTakes,
    BrainReply,
    BrainModels,
    BrainModel,
    BrainStatus,
    BrainAccount,
);

impl<T: fmt::Debug> fmt::Debug for BrainAnswer<T> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Answered(answer) => write!(f, "{answer:?}"),
            Self::Refused(why) => write!(f, "refused: {:?}", why.how),
        }
    }
}

// --- To the wire ---

/// A text the wire has as an id.
pub(super) fn id(text: &str) -> Option<Id> {
    Id::new(text)
}

/// The providers a command names, where the program has a key for any.
pub(super) fn providers(asks: &[Key]) -> Option<Providers> {
    let providers = asks.iter().map(|it| it.provider.wire()).collect();
    Providers::new(providers).filter(|_| !asks.is_empty())
}

pub(super) fn ids(texts: &[String]) -> Option<Vec<Id>> {
    texts.iter().map(|text| id(text)).collect()
}

impl BrainStart {
    pub(super) fn config(&self) -> Config {
        Config {
            model: self.model.clone(),
            effort: self.effort.clone(),
            access: self.access.clone(),
        }
    }

    pub(super) fn offers(&self) -> Option<Vec<Tool>> {
        tools(&self.tools)
    }

    /// Whether the program that was started so, on the session this goes on
    /// with, may go on for `next`: it is to be told nothing but its work, and
    /// asked nothing of what it was told before.
    pub(super) fn serves(&self, next: &Self) -> bool {
        self.goes_on.is_some() && self == next
    }
}

pub(super) fn tools(tools: &[BrainTool]) -> Option<Vec<Tool>> {
    let tools = tools.iter().map(|tool| {
        Some(Tool {
            name: ToolName::new(tool.name.as_str())?,
            description: tool.description.clone(),
            parameters: tool.parameters.clone(),
        })
    });
    tools.collect()
}

pub(super) fn blocks(blocks: &[BrainBlock]) -> Option<Vec<Block>> {
    let blocks = blocks.iter().map(|block| {
        Some(match block {
            BrainBlock::Text(text) => Block::Text(text.clone()),
            BrainBlock::File { media_type, bytes } => Block::File {
                media: Media::of(media_type)?,
                data: prima::b64::encode(bytes),
            },
        })
    });
    blocks.collect()
}

impl BrainReply {
    pub(super) fn outcome(&self) -> Option<Outcome> {
        Some(match self {
            Self::Chosen(option) => Outcome::Chosen(id(option)?),
            Self::Submitted(values) => Outcome::Submitted(values.clone()),
            Self::Declined => Outcome::Declined,
        })
    }
}

// --- From the wire ---

fn text(id: &Id) -> String {
    id.as_str().to_owned()
}

fn texts(ids: &[Id]) -> Vec<String> {
    ids.iter().map(text).collect()
}

/// A stranger's words for why something failed, as they may be shown.
fn says(words: &str) -> String {
    told(words, MAX_SAID_CHARS)
}

/// What is called `named` by a program, and used by that: none where a person could
/// not be told it as it is.
fn used(named: &Id) -> Option<String> {
    told_whole(named.as_str(), MAX_MODEL_CHARS).map(str::to_owned)
}

/// How a program calls what is used as `id`, which stands for a name that says
/// nothing.
fn called(id: &str, name: &str) -> String {
    let name = told(name, MAX_MODEL_CHARS);
    if name.is_empty() { id.to_owned() } else { name }
}

fn version(version: &Version) -> Option<String> {
    let number = version.number();
    number.and_then(|it| told_whole(it, MAX_VERSION_CHARS).map(str::to_owned))
}

impl From<&Standing> for BrainProgram {
    fn from(standing: &Standing) -> Self {
        match standing {
            Standing::Missing => Self::Missing,
            Standing::Blocked => Self::Blocked,
            Standing::Outdated(of) => Self::Outdated(version(of)),
            Standing::Available(of) => Self::Available(version(of)),
            Standing::Unknown => Self::Unknown,
        }
    }
}

impl From<&event::Refused> for BrainRefused {
    fn from(refused: &event::Refused) -> Self {
        let how = match &refused.how {
            event::Refusal::Plain { account, program } => BrainNo::NotDone {
                signed_out: account.is_some(),
                program: program.as_ref().map(BrainProgram::from),
            },
            event::Refusal::Unsupported => BrainNo::Unsupported,
            event::Refusal::Uncertain => BrainNo::Uncertain,
            event::Refusal::Skipped => BrainNo::Skipped,
        };
        Self {
            how,
            says: says(refused.reason.as_str()),
        }
    }
}

impl BrainBegan {
    /// It as the next turn finds it, which goes on where the last one was.
    pub(super) fn again(self) -> Self {
        Self {
            fresh: false,
            unheard: false,
            held: Vec::new(),
            uncertain: Vec::new(),
            ..self
        }
    }

    /// How a start that named `pending` was taken, where the process before it
    /// was `unheard`.
    pub(super) fn of(started: &event::Started, pending: &[Id], unheard: bool) -> Self {
        let resumed = started.resumed(pending);
        Self {
            session: text(&started.session),
            fresh: started.fresh,
            unheard: unheard && !started.fresh,
            held: texts(&resumed.held),
            uncertain: texts(&resumed.uncertain),
            signed_out: started.account.is_some(),
            version: started.version.as_ref().and_then(version),
        }
    }
}

impl From<Left> for BrainLeft {
    fn from(left: Left) -> Self {
        Self {
            uncertain: texts(&left.pending),
            unwritten: left.unwritten.as_ref().map(text),
            answer: left.answer.as_ref().map(text),
            reply: left.reply.as_ref().map(text),
            calls: texts(&left.asks),
            questions: texts(&left.questions),
        }
    }
}

impl From<Native> for BrainSaid {
    fn from(native: Native) -> Self {
        match native {
            Native::Text(piece) => Self::Writes {
                message: text(&piece.message),
                text: piece.delta,
            },
            Native::Said(said) => Self::Said {
                message: text(&said.message),
                text: said.text,
            },
            Native::Own(run) => Self::Runs(BrainRun {
                run: text(&run.call),
                name: run.name,
                kind: run.kind.into(),
                ended: run.phase == Phase::End,
                detail: run.detail.map(|it| it.as_str().to_owned()),
            }),
            Native::Ask(call) => Self::Calls(BrainCall {
                call: text(&call.ask),
                tool: call.name,
                arguments: call.arguments,
            }),
            Native::Question(question) => Self::Asks(question.into()),
            Native::Unasked(question) => Self::Unasked(text(&question)),
            Native::Usage(usage) => Self::Used(usage.into()),
            Native::Idle(idle) => Self::Rests {
                answered: texts(&idle.answered),
                stop: idle.stop.into(),
            },
            Native::Error(failure) => Self::Failed {
                kind: failure.kind.into(),
                says: says(failure.message.as_str()),
            },
            Native::Written => Self::Written,
        }
    }
}

impl From<event::Usage> for BrainUse {
    fn from(usage: event::Usage) -> Self {
        let (of, is_total) = match &usage.of {
            Measure::Result(of) => (text(of), false),
            Measure::Total(of) => (text(of), true),
        };
        let (is_whole, models) = match usage.counted {
            Counted::Complete(models) => (true, models),
            Counted::Partial(models) => (false, models),
            Counted::Unavailable => (false, Vec::new()),
        };
        let models = models.into_iter().map(|it| BrainCounts {
            model: text(&it.model),
            input_tokens: it.counts.input_tokens,
            output_tokens: it.counts.output_tokens,
            cache_read_tokens: it.counts.cache_read_tokens,
            cache_write_tokens: it.counts.cache_write_tokens,
        });
        Self {
            of,
            is_total,
            is_whole,
            models: models.collect(),
        }
    }
}

impl From<Question> for BrainQuestion {
    fn from(question: Question) -> Self {
        let asks = match question.asks {
            Asks::Permission {
                text,
                options,
                about,
            } => BrainAsks::Leave {
                text: text.as_str().to_owned(),
                options: options.into_iter().map(BrainChoice::from).collect(),
                about: about.map(|About { name, kind, detail }| {
                    let detail = detail.map(|it| it.as_str().to_owned());
                    (name, kind.into(), detail)
                }),
            },
            Asks::Choice { text, options } => BrainAsks::Choice {
                text: text.as_str().to_owned(),
                options: options.into_iter().map(BrainChoice::from).collect(),
            },
            Asks::Form(form) => BrainAsks::Form {
                text: form.text.map(|it| it.as_str().to_owned()),
                fields: form.fields.into_iter().map(BrainField::from).collect(),
            },
        };
        Self {
            question: text(&question.id),
            declines: question.decline,
            asks,
        }
    }
}

impl From<Choice> for BrainChoice {
    fn from(choice: Choice) -> Self {
        Self {
            id: text(&choice.id),
            label: choice.label.as_str().to_owned(),
            is: choice.is.into(),
        }
    }
}

impl From<Field> for BrainField {
    fn from(field: Field) -> Self {
        Self {
            name: text(&field.name),
            title: field.title.as_str().to_owned(),
            description: field.description.map(|it| it.as_str().to_owned()),
            required: field.required,
            takes: field.takes.into(),
        }
    }
}

fn picks(picks: Vec<Pick>) -> Vec<(String, String)> {
    let one = |pick: Pick| {
        (
            pick.value.as_str().to_owned(),
            pick.label.as_str().to_owned(),
        )
    };
    picks.into_iter().map(one).collect()
}

impl From<Takes> for BrainTakes {
    fn from(takes: Takes) -> Self {
        match takes {
            Takes::String {
                secret,
                length,
                format,
            } => Self::Text {
                secret,
                least: length.least,
                most: length.most,
                format: format.map(BrainFormat::from),
            },
            Takes::Number(_) => Self::Number { whole: false },
            Takes::Integer(_) => Self::Number { whole: true },
            Takes::Boolean => Self::Boolean,
            Takes::One { options, other } => Self::One {
                options: picks(options),
                other,
            },
            Takes::Several {
                options,
                other,
                count,
            } => Self::Several {
                options: picks(options),
                other,
                least: count.least,
                most: count.most,
            },
        }
    }
}

impl From<event::Listing> for BrainModels {
    fn from(listing: event::Listing) -> Self {
        let models = listing.models.into_iter().filter_map(|it| {
            let id = used(&it.id)?;
            Some(BrainModel {
                name: called(&id, &it.name),
                id,
                efforts: it
                    .efforts
                    .into_iter()
                    .filter(|it| told_whole(it, MAX_MODEL_CHARS).is_some())
                    .collect(),
            })
        });
        let access = listing.access.into_iter().filter_map(|it| {
            let id = used(&it.id)?;
            let name = called(&id, &it.name);
            Some((id, name))
        });
        Self {
            models: models.collect(),
            access: access.collect(),
            default: listing.default.as_ref().and_then(used),
        }
    }
}

impl From<event::Status> for BrainStatus {
    fn from(status: event::Status) -> Self {
        Self {
            program: (&status.program).into(),
            account: status.account.map(|account| match account {
                // One that is no plan's name as it stands is none.
                Account::SignedIn { plan } => BrainAccount::SignedIn {
                    plan: plan
                        .and_then(|it| told_whole(it.as_str(), MAX_MODEL_CHARS).map(str::to_owned)),
                },
                Account::Key { connections } => BrainAccount::Key {
                    connections: connections.iter().flatten().filter_map(used).collect(),
                },
                Account::SignedOut => BrainAccount::SignedOut,
                Account::NotNeeded => BrainAccount::NotNeeded,
                Account::Unknown => BrainAccount::Unknown,
            }),
            installs: status.offers.contains(&Offer::Install),
            updates: status.offers.contains(&Offer::Update),
        }
    }
}

impl From<Updated> for BrainUpdated {
    fn from(updated: Updated) -> Self {
        match updated {
            Updated::Installed { after } => Self::Installed {
                now: version(&after),
            },
            Updated::Changed { before, after } => Self::Changed {
                before: version(&before),
                now: version(&after),
            },
            Updated::Unchanged { version: of } => Self::Unchanged {
                version: version(&of),
            },
            Updated::Unknown { .. } => Self::Unknown,
        }
    }
}
