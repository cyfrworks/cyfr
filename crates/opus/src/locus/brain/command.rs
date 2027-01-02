// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the home tells a driver.
//!
//! `Command::line` holds what it wrote to the driver's own reading before
//! it answers it, so the home writes nothing a driver would not read.

use std::fmt;

use prima::digest::{Digest, encode_hex};
use prima::json::{self, Members};

use super::question::Outcome;
use super::relay::{Providers, Told};
use super::value::{Id, message};
use super::{MODELS_WAIT_MS, STATUS_WAIT_MS, UPDATE_WAIT_MS, Unread, VERSION_WAIT_MS};
use crate::locus::members::{Made, Record, Taken, Typed, records, texts, unsaid, words};

/// The most bytes a start's tools take of their line. The rest is for what
/// goes beside them, the instructions first. What one program takes beyond
/// this is its driver's to declare (`drivers.json`).
pub(crate) const MAX_TOOLS_BYTES: usize = 786_432;
pub(crate) const MAX_TOOL_NAME_BYTES: usize = 128;

/// What a post's uuid is derived from beside its id.
const UUID_PREFIX: &str = "cyfr-brain-post\0";

/// One line of the home's. The driver answers each once, and the next is
/// written only then.
#[derive(Clone, PartialEq)]
pub(crate) enum Command {
    /// Starts the program, on a new session or on one it had: answered
    /// `started` or `gone`.
    Start(Start),
    Work(Work),
    /// Answered `accepted` once the program took it, `later` where it takes
    /// one only between its turns, or `refused`.
    Post(Post),
    Answer(Answer),
    Reply(Reply),
    /// Asks which models and which access the program has.
    Models(Query),
    Forget(Forget),
    /// Runs the program's own updater, or its vendor's installer where the
    /// program is missing.
    Update(Id),
    /// Asks how the program stands, its version and its account.
    Status(Query),
    /// Something of a request the program made with a provider's key. It is
    /// answered by nothing, and waits for no answer of another command.
    Relay(Told),
}

records! {
    /// How a program is started. Every start names the work's tools, a new
    /// session's and a resumed one's alike, and the driver offers the
    /// program exactly those for as long as it lives.
    Start {
        /// The thread's generation of the session, which every event of the
        /// program's names.
        generation "gen": u64,
        config: Config,
        /// The program's own id of the session to go on with. None starts a
        /// new one.
        session: Option<Id>,
        /// The instructions it works under.
        system: Option<String>,
        /// The posts whose delivery is not known, for a session it goes on
        /// with: `started` names those its transcript holds.
        pending: Option<Vec<Id>>,
        tools: Option<Vec<Tool>>,
        keys: Option<Providers>,
    }

    /// What is asked of a program with no session of its own.
    Query {
        id: Id,
        /// The providers the program has a key for. It is never told one.
        keys: Option<Providers>,
    }

    /// The program's own settings. One left out is the program's default,
    /// and an access left out is the first its driver lists.
    Config {
        model: Option<String>,
        effort: Option<String>,
        /// One of the access choices its driver lists. It is the program's
        /// own setting, and no boundary of the home's.
        access: Option<String>,
    }

    /// One of the home's tools, as the program is offered it.
    Tool {
        name: ToolName,
        description: String,
        /// The JSON Schema of its arguments.
        parameters: Members,
    }

    /// Binds a work to the program that runs. Its driver writes the program
    /// nothing for it.
    Work {
        id: Id,
        work: Id,
    }

    /// A message for the program to answer, under the id the home stored it
    /// under.
    Post {
        id: Id,
        work: Id,
        content: Vec<Block>,
        /// What goes before it, for a program that did not hear it.
        context: Option<Vec<Block>>,
    }

    /// What a call the program made of the home's tools came to.
    Answer {
        id: Id,
        ask: Id,
        content: String,
        is_error: bool,
    }

    /// Asks the program to remove a session by its own documented way.
    Forget {
        id: Id,
        session: Id,
    }
}

/// What the person answered a question of the program's. It is written
/// once: whatever became of it, no second reply to the question follows.
#[derive(Clone, PartialEq)]
pub(crate) struct Reply {
    pub(crate) id: Id,
    pub(crate) question: Id,
    pub(crate) outcome: Outcome,
}

/// One piece of a post.
#[derive(Clone, PartialEq)]
pub(crate) enum Block {
    Text(String),
    /// A picture or a document.
    File {
        media: Media,
        /// Its bytes in base64.
        data: String,
    },
}

texts! {
    ToolName: |text| (1..=MAX_TOOL_NAME_BYTES).contains(&text.len());
}

words! {
    /// The kinds of file a post carries as itself.
    Media {
        Jpeg = "image/jpeg",
        Png = "image/png",
        Gif = "image/gif",
        Webp = "image/webp",
        Pdf = "application/pdf",
    }

    /// The kinds of block a post is made of.
    BlockKind {
        Text = "text",
        Image = "image",
        Document = "document",
    }
}

unsaid!(Reply, Block);

/// Its name alone: it carries what a person wrote.
impl fmt::Debug for Command {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "the command {}", self.name())
    }
}

/// The bytes `tools` take of a start's line, as the driver counts them: its
/// JSON escapes U+2028 and U+2029, which the home's leaves as they are.
pub(crate) fn tools_bytes(tools: &Vec<Tool>) -> usize {
    let text = json::write(&tools.write());
    let separators = text.matches(['\u{2028}', '\u{2029}']).count();
    text.len() + separators * ("\\u2028".len() - '\u{2028}'.len_utf8())
}

/// The uuid the post `id` reaches the program under, where the program
/// takes one its client chooses. A turn or a result that names it names the
/// post.
pub(crate) fn post_uuid(id: &Id) -> String {
    let digest = Digest::of(format!("{UUID_PREFIX}{}", id.as_str()).as_bytes());
    let mut bytes = [0; 16];
    bytes.copy_from_slice(&digest.as_bytes()[..16]);
    bytes[6] = bytes[6] & 0x0f | 0x40;
    bytes[8] = bytes[8] & 0x3f | 0x80;
    let hex = encode_hex(&bytes);
    let [a, b, c, d, e] = [0..8, 8..12, 12..16, 16..20, 20..32].map(|part| &hex[part]);
    format!("{a}-{b}-{c}-{d}-{e}")
}

impl Media {
    const fn kind(self) -> BlockKind {
        match self {
            Self::Jpeg | Self::Png | Self::Gif | Self::Webp => BlockKind::Image,
            Self::Pdf => BlockKind::Document,
        }
    }
}

impl Command {
    /// The message's name.
    pub(crate) const fn name(&self) -> &'static str {
        match self {
            Self::Start(_) => "start",
            Self::Work(_) => "work",
            Self::Post(_) => "post",
            Self::Answer(_) => "answer",
            Self::Reply(_) => "reply",
            Self::Models(_) => "models",
            Self::Forget(_) => "forget",
            Self::Update(_) => "update",
            Self::Status(_) => "status",
            Self::Relay(told) => told.name(),
        }
    }

    /// The line it is written as, or why no driver would read it.
    pub(crate) fn line(&self) -> Result<String, Unread> {
        let made = Made::message(self.name());
        let made = match self {
            Self::Start(start) => start.give(made),
            Self::Work(work) => work.give(made),
            Self::Post(post) => post.give(made),
            Self::Answer(answer) => answer.give(made),
            Self::Reply(reply) => reply.give(made),
            Self::Forget(forget) => forget.give(made),
            Self::Models(query) | Self::Status(query) => query.give(made),
            Self::Update(id) => made.with("id", id),
            Self::Relay(Told::More(more)) => more.give(made),
            Self::Relay(Told::Response(response)) => response.give(made),
            Self::Relay(Told::Body(piece)) => piece.give(made),
            Self::Relay(Told::Over(end)) => end.give(made),
        };
        let line = made.line();
        Self::read(line.as_bytes()).map(|_| line)
    }

    /// What a line of the home's says, as a driver reads it.
    pub(crate) fn read(line: &[u8]) -> Result<Self, Unread> {
        let (name, members) = message(line)?;
        let fits = |start: &Start| start.tools.as_ref().is_none_or(fit);
        let read = match name.as_str() {
            "start" => members.record().filter(fits).map(Self::Start),
            "work" => members.record().map(Self::Work),
            "post" => members.record().map(Self::Post),
            "answer" => members.record().map(Self::Answer),
            "reply" => members.record().map(Self::Reply),
            "forget" => members.record().map(Self::Forget),
            "models" => members.record().map(Self::Models),
            "update" => members.one("id").map(Self::Update),
            "status" => members.record().map(Self::Status),
            name => {
                let told = Told::read(name, members).ok_or(Unread::Unknown)?;
                told.map(Self::Relay)
            }
        };
        read.ok_or(Unread::Unreadable)
    }

    /// How long its driver may take to answer it, for one whose driver
    /// bounds itself: past that, no answer comes. An update is a read of the
    /// version, the updater, and a read of the version again.
    pub(crate) const fn answered_within_ms(&self) -> Option<u64> {
        match self {
            Self::Status(_) => Some(STATUS_WAIT_MS),
            Self::Models(_) => Some(MODELS_WAIT_MS),
            Self::Update(_) => Some(VERSION_WAIT_MS + UPDATE_WAIT_MS + VERSION_WAIT_MS),
            Self::Start(_)
            | Self::Work(_)
            | Self::Post(_)
            | Self::Answer(_)
            | Self::Reply(_)
            | Self::Forget(_)
            | Self::Relay(_) => None,
        }
    }
}

/// Whether a start's line holds `tools`.
fn fit(tools: &Vec<Tool>) -> bool {
    tools_bytes(tools) <= MAX_TOOLS_BYTES
}

impl Record for Reply {
    fn take(members: &mut Taken) -> Option<Self> {
        Some(Self {
            id: members.take("id")?,
            question: members.take("question")?,
            outcome: Outcome::take(members)?,
        })
    }

    fn give(&self, made: Made) -> Made {
        let made = made.with("id", &self.id).with("question", &self.question);
        self.outcome.give(made)
    }
}

impl Record for Block {
    fn take(members: &mut Taken) -> Option<Self> {
        Some(match members.take("type")? {
            BlockKind::Text => Self::Text(members.take("text")?),
            kind @ (BlockKind::Image | BlockKind::Document) => {
                let media: Media = members.take("media_type")?;
                let data = members.take("data")?;
                (media.kind() == kind).then_some(Self::File { media, data })?
            }
        })
    }

    fn give(&self, made: Made) -> Made {
        match self {
            Self::Text(text) => made.with("type", &BlockKind::Text).with("text", text),
            Self::File { media, data } => made
                .with("type", &media.kind())
                .with("media_type", media)
                .with("data", data),
        }
    }
}
