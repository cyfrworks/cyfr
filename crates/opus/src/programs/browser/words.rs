// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person's browser is asked and what it says, for whoever has it:
//! the driver's own messages without its frames.

use std::fmt;

use prima::json::Members;
use prima::{Class, Reason, Refusal, ThreadId};

use crate::core::credential::masked;
use crate::locus::brain::MAX_DETAIL_BYTES;
use crate::locus::brain::reason::held;
use crate::locus::browser::PAGE_HOST;
use crate::locus::browser::flight::{Ask, Cut, Failed, Heard};
use crate::locus::browser::message::{Act, Size, Tab, Tabs, Whose};
use crate::locus::browser::person::Person;
use crate::locus::browser::put::{NotPut, Put, PutFile};

const NO_PAGE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("browser_page_invalid"),
    "These files are no page a browser can show.",
);
const PAGE_TOO_LARGE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("browser_page_too_large"),
    "The page is larger than the browser takes.",
);

macro_rules! unsaid {
    ($($name:ident),+ $(,)?) => {$(
        impl fmt::Debug for $name {
            fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str(stringify!($name))
            }
        }
    )+};
}

/// What of its person's own browser a browser is started with, so that pages
/// read theirs and not the machine's: a language tag and a zone's name, as
/// that browser said them. A zone nobody has heard of reads as UTC there.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct BrowserPerson {
    pub language: Option<String>,
    pub time_zone: Option<String>,
}

/// What Aqua does in a window.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BrowserAct {
    Open,
    /// Opens the address of the tab in front in Aqua's.
    Front,
    Read,
    Click,
    Type,
    Key,
    Screenshot,
    Close,
}

/// What one window is asked for.
#[derive(Clone, PartialEq)]
pub enum BrowserAsk {
    /// An action of Aqua's, with its tool's arguments.
    Act(BrowserAct, Members),
    /// Shows this page.
    Page(BrowserPage),
    /// Makes the window again of the tabs it was told with, Aqua's showing
    /// the page it is handed.
    Restore(BrowserTabs, Option<BrowserPage>),
    /// Shows its person the screen, at this width and height, in the place of
    /// whoever saw it before.
    Screen { width: u64, height: u64 },
    /// Closes the window, once its tabs were told.
    PutAway,
}

/// A page the home hands to the browser: its files, which are answered from
/// there and from nowhere else.
#[derive(Clone, PartialEq, Eq)]
pub struct BrowserPage {
    /// The path of its address.
    pub root: String,
    /// The file it is answered with there.
    pub entry: String,
    pub files: Vec<BrowserFile>,
}

#[derive(Clone, PartialEq, Eq)]
pub struct BrowserFile {
    /// Relative to the page's root.
    pub path: String,
    pub content_type: String,
    pub bytes: Vec<u8>,
}

/// The tabs of one window, in the order they stand. An address can carry a
/// secret.
#[derive(Clone, PartialEq, Eq)]
pub struct BrowserTabs {
    pub window: String,
    pub tabs: Vec<(String, BrowserTabBy)>,
    /// The place of the one in front.
    pub front: u64,
}

/// Whose a tab is.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BrowserTabBy {
    Aqua,
    Page,
    Person,
}

/// What a browser says. A window is named by the thread it is of.
#[derive(Clone, PartialEq)]
pub enum BrowserSaid {
    /// What came of a request.
    Answered {
        request: u64,
        answer: Result<Members, BrowserFailed>,
    },
    /// The windows that stand, all of them.
    Windows(Vec<String>),
    /// What a window is to be made again of, should it go. One that is closed
    /// on purpose is told as holding none, before it goes.
    Tabs(BrowserTabs),
    /// A page that was handed over makes a call of the home, which waits
    /// until it is answered.
    Calls {
        call: u64,
        window: String,
        /// The request that handed the page over.
        page: u64,
        body: Vec<u8>,
    },
    /// The page of this call is gone. Nobody waits for its answer.
    CallEnded(u64),
    /// The next bytes of the screen, `messages` of them so far.
    DrawnId {
        screen: u64,
        messages: u64,
        bytes: Vec<u8>,
    },
    /// The screen took so many of the messages it was sent.
    ScreenTook {
        screen: u64,
        messages: u64,
    },
    ScreenEnded(u64),
    /// It is over, and nothing follows.
    Over(BrowserOver),
}

/// Why a request came to no answer of the browser's.
#[derive(Clone, PartialEq, Eq)]
pub enum BrowserFailed {
    /// The browser refused it, in a sentence for a person.
    Refused { code: String, says: String },
    /// A box the page shows stands in the way: `words` are the page's.
    Box {
        says: String,
        kind: String,
        words: String,
    },
    /// Its answer is lost or does not read. It may have been done.
    Uncertain,
    /// Its answer is larger than is kept. It was done.
    TooLarge,
}

/// How a browser ended.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BrowserOver {
    /// Why, in a sentence for its person.
    pub reason: String,
    pub left: BrowserLeft,
}

/// What a browser that is over leaves with no answer.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct BrowserLeft {
    /// The requests. Each may have been done, and none is made again by
    /// itself.
    pub requests: Vec<u64>,
    /// The calls of pages, which are gone with it.
    pub calls: Vec<u64>,
    pub screen: Option<u64>,
}

unsaid!(
    BrowserAsk,
    BrowserPage,
    BrowserFile,
    BrowserTabs,
    BrowserSaid,
    BrowserFailed,
);

impl BrowserPage {
    /// The host of the address every such page has. No name server knows it,
    /// and nothing but the page's own files answers there.
    pub const HOST: &'static str = PAGE_HOST;
}

/// The name of a thread's window.
pub(super) fn window(thread: ThreadId) -> String {
    thread.to_string()
}

impl BrowserPerson {
    /// The driver's arguments for them, or none where one of the two is none
    /// a browser takes.
    pub(super) fn argv(&self) -> Option<Vec<String>> {
        let said = [("locale", &self.language), ("time_zone", &self.time_zone)];
        let said = said.into_iter().filter_map(|(name, value)| {
            let value = value.as_deref()?;
            Some((name.to_owned(), value.into()))
        });
        Some(Person::read(&said.collect(), |_| true)?.args())
    }
}

impl From<BrowserAct> for Act {
    fn from(act: BrowserAct) -> Self {
        match act {
            BrowserAct::Open => Self::Open,
            BrowserAct::Front => Self::Front,
            BrowserAct::Read => Self::Read,
            BrowserAct::Click => Self::Click,
            BrowserAct::Type => Self::Type,
            BrowserAct::Key => Self::Key,
            BrowserAct::Screenshot => Self::Screenshot,
            BrowserAct::Close => Self::Close,
        }
    }
}

impl BrowserPage {
    fn put(self) -> Result<Put, Refusal> {
        let files = self.files.into_iter().map(|file| PutFile {
            path: file.path,
            content_type: file.content_type,
            bytes: file.bytes,
        });
        let put = Put::of(self.root, self.entry, files.collect());
        put.map_err(|why| match why {
            NotPut::TooLarge => PAGE_TOO_LARGE,
            NotPut::Malformed => NO_PAGE,
        })
    }
}

impl BrowserAsk {
    /// It as the driver is asked it.
    pub(super) fn wire(self) -> Result<Ask, Refusal> {
        Ok(match self {
            Self::Act(act, args) => Ask::Act(act.into(), args),
            Self::Page(page) => Ask::Page(page.put()?),
            Self::Restore(tabs, page) => {
                Ask::Restore(tabs.into(), page.map(BrowserPage::put).transpose()?)
            }
            Self::Screen { width, height } => Ask::Screen(Size { width, height }),
            Self::PutAway => Ask::PutAway,
        })
    }
}

impl From<BrowserTabs> for Tabs {
    fn from(tabs: BrowserTabs) -> Self {
        let each = tabs.tabs.into_iter().map(|(url, by)| Tab {
            url,
            by: match by {
                BrowserTabBy::Aqua => Whose::Aqua,
                BrowserTabBy::Page => Whose::Page,
                BrowserTabBy::Person => Whose::Person,
            },
        });
        Self {
            win: tabs.window,
            tabs: each.collect(),
            front: tabs.front,
        }
    }
}

impl From<Tabs> for BrowserTabs {
    fn from(tabs: Tabs) -> Self {
        let each = tabs.tabs.into_iter().map(|tab| {
            let by = match tab.by {
                Whose::Aqua => BrowserTabBy::Aqua,
                Whose::Page => BrowserTabBy::Page,
                Whose::Person => BrowserTabBy::Person,
            };
            (tab.url, by)
        });
        Self {
            window: tabs.win,
            tabs: each.collect(),
            front: tabs.front,
        }
    }
}

/// The driver's own words for why something failed, as they may be shown.
/// The words of a page are the page's, and what it shows.
pub(super) fn says(words: &str) -> String {
    held(&masked(words), MAX_DETAIL_BYTES)
}

impl From<Failed> for BrowserFailed {
    fn from(failed: Failed) -> Self {
        match failed {
            Failed::Refused { code, message } => Self::Refused {
                code,
                says: says(&message),
            },
            Failed::Box {
                message,
                kind,
                words,
            } => Self::Box {
                says: says(&message),
                kind,
                words,
            },
            Failed::Lost => Self::Uncertain,
            Failed::TooLarge => Self::TooLarge,
        }
    }
}

impl From<Cut> for BrowserLeft {
    fn from(cut: Cut) -> Self {
        Self {
            requests: cut.requests,
            calls: cut.calls,
            screen: cut.screen,
        }
    }
}

impl BrowserSaid {
    /// What `heard` says to whoever has the browser. What is for the holder
    /// of its process alone says nothing.
    pub(super) fn of(heard: Heard) -> Option<Self> {
        Some(match heard {
            Heard::Answered { id, answer } => Self::Answered {
                request: id,
                answer: answer.map_err(BrowserFailed::from),
            },
            Heard::Windows(names) => Self::Windows(names),
            Heard::Tabs(tabs) => Self::Tabs(tabs.into()),
            Heard::Called {
                call,
                win,
                put,
                body,
            } => Self::Calls {
                call,
                window: win,
                page: put,
                body,
            },
            Heard::CallEnded(call) => Self::CallEnded(call),
            Heard::DrawnId {
                id,
                messages,
                bytes,
            } => Self::DrawnId {
                screen: id,
                messages,
                bytes,
            },
            Heard::ScreenTook { id, messages } => Self::ScreenTook {
                screen: id,
                messages,
            },
            Heard::ScreenEnded(id) => Self::ScreenEnded(id),
            Heard::Ready
            | Heard::NotStarted(_)
            | Heard::OtherVersion
            | Heard::CalledAmiss { .. }
            | Heard::Bye => return None,
        })
    }
}
