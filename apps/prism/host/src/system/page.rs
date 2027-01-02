// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The host's own pages, and what a person sends back from each.
//!
//! Both are closed: one shape for each page, and no free map. What the
//! document sends is held to the page that is presented, and a member that
//! is not what it may be is named, so that the page can say which.

use prima::GateRejection;
use prima::identity::grammar::Home;
use prima::identity::registry::Terms;
use prima::json::Value;
use serde::Serialize;

use super::card::{AnsweredOn, Verdict};
use super::form;
use crate::outside::Wall;
use crate::sync::State;
use crate::system::port::{AccountFace, Why};
use crate::wire::{Fields, Text, Unfit, case, is_nothing, text};

/// The most homes the switcher lists.
pub const MAX_LISTED: usize = 200;

pub const MAX_NAME_CHARS: usize = 80;
pub const MAX_ADDRESS_CHARS: usize = 2_048;

/// One labelled fact, as cards have them.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Fact {
    pub label: String,
    pub value: String,
    /// Written by a model, a reagent or an outsider.
    pub untrusted: bool,
}

fn state_name<S: serde::Serializer>(state: &Option<State>, to: S) -> Result<S::Ok, S::Error> {
    match state {
        Some(state) => to.serialize_str(state.name()),
        None => to.serialize_none(),
    }
}

/// What came of it that a person was to let this device in by their passkey.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Passkey {
    /// Their account's page is open for that, `instead` of what the system asks:
    /// it had no passkey to give.
    Opened {
        #[serde(skip_serializing_if = "std::ops::Not::not")]
        instead: bool,
    },
    /// They pressed for it, and the home has not said yet what they sign.
    Pressed {},
    /// They signed it, by either way, and the home has not answered yet. Before it
    /// hears of it their account's log is read, and where that cannot be had it is
    /// `held_up` and tried again.
    Signed {
        #[serde(skip_serializing_if = "std::ops::Not::not")]
        held_up: bool,
    },
    /// The system opened no browser.
    NoBrowser {},
    /// What they are to sign was out of time as the home said it: this device's
    /// clock and that one's are too far apart.
    Clock {},
    /// They did not in time.
    Over {},
    /// They used a passkey of another account than this app's, which the home was
    /// told nothing of.
    OtherAccount {},
    /// What they signed does not hold by their account's log, or the system's window
    /// went wrong, and the home was told nothing of it: `why` as a sign-in that failed
    /// says it.
    Failed { why: &'static str },
    /// The home did not take what they signed, and says why.
    Refused { says: String },
}

/// What there is to say of a home beside how it is connected. The page has the
/// words, but for the home's own.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Note {
    /// It waits for its person to let this device in, by a passkey of theirs
    /// (`HomesAct::Confirm`), and says why it waits. There it is listed with
    /// `code`, which is the one of this device's key, as it is where it is let in
    /// no more.
    Waits {
        says: String,
        code: String,
        /// Its person had removed this device there, as far as the home said so: it
        /// does with what it has them sign.
        #[serde(skip_serializing_if = "std::ops::Not::not")]
        removed: bool,
        #[serde(skip_serializing_if = "Option::is_none")]
        passkey: Option<Passkey>,
    },
    /// It cannot let this device in for now, and is asked again.
    Later {
        says: String,
    },
    /// Nobody answers there. It is tried again.
    Unreached {},
    /// Nobody answers by its link, and it has not let this device's key in: it may
    /// be there, and not know this device. It is tried again.
    Unplaced {},
    /// The service that its link goes through does not answer. It is tried
    /// again.
    Unrelayed {},
    /// Somebody answers there, and this time the device did not come in. It
    /// is tried again.
    NotThisTime {},
    /// Nobody the system trusts vouches for who answers there. It is tried
    /// again.
    Untrusted {},
    /// Whoever answers there does not show that it is this home. It is tried
    /// again.
    Another {},
    /// It says that it is at another address than the one it was added by. It
    /// is tried again.
    Elsewhere {
        says: String,
    },
    /// It did not let this device in.
    Refused {
        says: String,
        code: String,
    },
    /// It lets this device in no more.
    Ended {
        code: String,
    },
    /// What answers there is no home.
    NoHome {},
    /// Its people have their accounts at another directory.
    OtherDirectory {},
    /// It let this device in before anybody had said whose that is, which is no home's
    /// to say. Nothing of it was taken.
    Unusable {},
    /// It and this app are of different catalogs, and the app is the older.
    AppOlder {},
    HomeOlder {},
    /// Neither says that it is.
    Unlike {},
    /// Its application ended again and again on this device, or could not be
    /// shown at all.
    Stopped {},
}

impl Note {
    /// Whether it goes with the try it is of.
    pub(crate) fn is_for_now(&self) -> bool {
        self.is_no_answer()
            || matches!(
                self,
                Self::Later { .. } | Self::Untrusted {} | Self::Another {} | Self::Elsewhere { .. }
            )
    }

    /// What there is to say once it came to this, where `stood` was said before. A
    /// home that does not answer takes nothing back of what it said for good, as
    /// that it did not take what its person signed, and that it does not is said
    /// where it `is_due`.
    pub(crate) fn after(self, stood: Option<Self>, is_due: bool) -> Option<Self> {
        if !self.is_no_answer() {
            return Some(self);
        }
        let stands = stood.filter(|it| !it.is_for_now());
        stands.or_else(|| is_due.then_some(self))
    }

    /// Whether it says that the home did not answer: a home that is known is
    /// given a while before that is said of it.
    pub(crate) fn is_no_answer(&self) -> bool {
        matches!(
            self,
            Self::Unreached {} | Self::Unplaced {} | Self::Unrelayed {} | Self::NotThisTime {}
        )
    }
}

/// One home in the switcher, by the address the host has for it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct HomeRow {
    pub home: String,
    pub name: String,
    pub origin: String,
    /// Whether it has no address but the name that its private link gives it, to
    /// which no browser has a way.
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub by_link: bool,
    /// How it stands. None before it is gone to: the list of an account that
    /// this app was not of is seen before any of its homes is.
    #[serde(skip_serializing_if = "Option::is_none", serialize_with = "state_name")]
    pub state: Option<State>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub note: Option<Note>,
    /// How many of its cards wait.
    pub waiting: usize,
    /// Whether it has something new, which the application says of the home that
    /// is shown itself.
    #[serde(rename = "new", skip_serializing_if = "std::ops::Not::not")]
    pub is_new: bool,
    /// Whether it is the one the application shows.
    pub shown: bool,
}

impl HomeRow {
    /// Whether its person pressed to let the device in there, and it has not said
    /// yet what they sign.
    fn is_pressed(&self) -> bool {
        let Some(Note::Waits { passkey, .. }) = &self.note else {
            return false;
        };
        matches!(passkey, Some(Passkey::Pressed {}))
    }
}

/// The home that is gone to for the page that adds one: what it is called,
/// and what came of the last try. Nothing of that while it is tried and
/// there is nothing to say yet, and no home before it is known where a link
/// leads.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Going {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub home: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    /// Where it has the device wait, where that is another address of its than
    /// `home`: its person signs for that one, and is told of it on the account's
    /// page too.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub origin: Option<String>,
    /// As in a home's row.
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub by_link: bool,
    /// Whether an invitation goes with what was given.
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub invited: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub note: Option<Note>,
}

impl Going {
    /// Whether the home waits for its person, and nothing is under way for that.
    fn waits_for_them(&self) -> bool {
        use Passkey::{Opened, Pressed, Signed};
        let Some(Note::Waits { passkey, .. }) = &self.note else {
            return false;
        };
        !matches!(
            passkey,
            Some(Pressed { .. } | Opened { .. } | Signed { .. })
        )
    }
}

/// What came through a browser to let this device in at a home, by the passkey of
/// somebody whom this computer does not know. They say here whether it is theirs.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Computer {
    /// Whose passkey signed it, as their account's log has it at `accounts`.
    pub account: AccountFace,
    pub accounts: String,
    pub home: String,
    pub name: String,
    /// The address that was signed.
    pub origin: String,
    /// As in a home's row.
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub by_link: bool,
    /// The one of this device's key, by which the home will list it.
    pub code: String,
}

/// What the system asks a passkey for: to let this device in at a home. Its person
/// reads it over the system's window, which says nothing of that.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct LetsIn {
    pub home: String,
    pub name: String,
    /// The address that is signed.
    pub origin: String,
    /// As in a home's row.
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub by_link: bool,
    /// The one of this device's key, by which the home lists it.
    pub code: String,
    /// Whether its person had removed this device there.
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub removed: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "step", rename_all = "snake_case")]
pub enum SignInPage {
    /// `accounts` is the host of the account pages. It begins in the browser, or
    /// by a `passkey` that the system asks for, and then the browser is the other
    /// way. On a computer that knows nobody it leads `first` to the page that asks for a
    /// home (`Page::Homes`). `offered` says that a link to a home was
    /// pressed, which is kept until its person is signed in. `left` is what they have
    /// just done here, which the page says for a while.
    /// Nobody is named, but of an account that was made here the name is said that is
    /// `yours`, until its person is in: whoever signs in says by their passkey who they are.
    Start {
        accounts: String,
        #[serde(skip_serializing_if = "std::ops::Not::not")]
        passkey: bool,
        #[serde(skip_serializing_if = "std::ops::Not::not")]
        first: bool,
        #[serde(skip_serializing_if = "std::ops::Not::not")]
        offered: bool,
        #[serde(skip_serializing_if = "Option::is_none")]
        left: Option<Left>,
        #[serde(skip_serializing_if = "Option::is_none")]
        yours: Option<String>,
    },
    /// The system asks for the passkey of `accounts`.
    Passkey { accounts: String },
    /// The system had no passkey to give, and its person says where theirs is: on their
    /// phone, in their browser, lost, or that they are new.
    Elsewhere { accounts: String },
    /// The page is open at `accounts`.
    Waiting { accounts: String },
    /// Its person has signed, and their account's log is read at `accounts`. Where
    /// that cannot be had it is `held_up`, and tried again.
    SigningIn {
        accounts: String,
        #[serde(skip_serializing_if = "std::ops::Not::not")]
        held_up: bool,
    },
    /// Where the device's key does not open (`KEY_UNOPENED`), or what is kept can't be
    /// read (`UNREAD`), everything can be removed there, which takes what is kept of
    /// `others` too.
    Failed {
        why: String,
        #[serde(skip_serializing_if = "std::ops::Not::not")]
        passkey: bool,
        #[serde(skip_serializing_if = "std::ops::Not::not")]
        others: bool,
        #[serde(skip_serializing_if = "Option::is_none")]
        yours: Option<String>,
    },
}

/// Why nobody is signed in who was, and did not sign out.
pub const KEY_UNOPENED: &str = "key_unopened";

/// Why nobody is signed in where what is kept can't be read.
pub const UNREAD: &str = "unread";

impl SignInPage {
    /// Whether everything that is kept here can be removed there: its person did not
    /// sign out, and was not asked then.
    fn removes(&self) -> bool {
        matches!(self, Self::Failed { why, .. } if why == KEY_UNOPENED || why == UNREAD)
    }
}

/// The terms of the account service, as its person reads them.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct TermsFace {
    /// What they accept by.
    pub version: String,
    pub title: String,
    /// In Markdown.
    pub text: String,
}

impl TermsFace {
    pub(crate) fn of(terms: &Terms) -> Self {
        Self {
            version: terms.version.clone(),
            title: terms.title.clone(),
            text: terms.text.clone(),
        }
    }
}

/// What holds an account up that is being made. Each is tried again by itself.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Trouble {
    /// Nothing came of the account service.
    Unreached {},
    /// It was asked too often, and is asked again then.
    TooOften {
        #[serde(skip_serializing_if = "Option::is_none")]
        until: Option<Wall>,
    },
    /// It takes nobody new for now.
    Closed {},
    /// It has no room.
    Full {},
    /// This computer's disk has none, and nothing is sent before it is written down.
    Disk {},
}

/// What the system's window is open for over the page of an account that is being
/// made.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Signs {
    /// To make the passkey.
    New,
    /// To accept the terms by it.
    Terms,
    /// To have the name by it.
    Name,
}

/// Why an account did not get the name that was chosen for it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Reserved {
    /// It is somebody else's by now.
    Taken,
    /// Nobody gets it.
    Reserved,
}

/// Why whoever came back to finish it has to go on once more.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Unfinished {
    /// Another passkey signed than the one that was made for it.
    UnknownPasskey,
    /// The system has that one no more.
    NoPasskey,
    /// Its window went wrong, so that one may be there all the same.
    WindowFailed,
    /// Nothing came of what they signed.
    Unreached,
    TooOften,
}

/// Why it came to nothing.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Unmade {
    /// The device can't keep a key of its own, without which nobody is signed in.
    NoKey,
    /// The system made no passkey for this app: it has no window for one, or that went
    /// wrong.
    NoWindow,
    /// What was made is no passkey that an account takes.
    Unfit,
    /// This computer's clock and the account service's are too far apart.
    Clock,
    /// The account service does not take it.
    Refused,
}

/// An account that is being made here (`making`), of the `name` it is to have. That is
/// without its @.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "step", rename_all = "snake_case")]
pub enum MakingStep {
    /// Its person chooses the name and accepts the terms, which are not there before
    /// they came. Whether one is free the page asks meanwhile (`NAME_CALL`).
    Name {
        #[serde(skip_serializing_if = "Option::is_none")]
        name: Option<String>,
        #[serde(skip_serializing_if = "Option::is_none")]
        terms: Option<Box<TermsFace>>,
        #[serde(skip_serializing_if = "Option::is_none")]
        trouble: Option<Trouble>,
    },
    /// The system has its window open over the page.
    Passkey { name: String, what: Signs },
    /// The code that is the way back to the account, or none while it is covered.
    Code {
        name: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        code: Option<Text>,
        #[serde(skip_serializing_if = "std::ops::Not::not")]
        copied: bool,
    },
    /// They are asked whether they saved it. It can't be shown after that.
    Saved { name: String },
    Working {
        name: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        trouble: Option<Trouble>,
    },
    /// The account is there, and they choose another name for it.
    Another { name: String, why: Reserved },
    /// There are newer terms than they accepted.
    Terms { name: String, terms: Box<TermsFace> },
    /// It was begun here and not finished, which takes so many touches of their passkey:
    /// one for the name, and one before it where the terms are still to be accepted.
    Finish {
        name: String,
        touches: u8,
        #[serde(skip_serializing_if = "Option::is_none")]
        why: Option<Unfinished>,
    },
    Failed {
        #[serde(skip_serializing_if = "Option::is_none")]
        name: Option<String>,
        why: Unmade,
    },
}

/// That step, at the account pages of the host `accounts`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct MakingPage {
    pub accounts: String,
    #[serde(flatten)]
    pub step: MakingStep,
}

/// What the page that chooses a name calls while it stands, as a form calls its home:
/// whether one is free.
pub const NAME_CALL: &str = "name";

/// The most characters that are looked at as a name: more than any has.
pub(crate) const MAX_TYPED_CHARS: usize = 128;

/// How its person left the app's account, by their own word.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Left {
    SignedOut,
    /// And nothing is kept here.
    Removed,
}

/// A card that is over: what it was called, why, what it was answered and where,
/// and what is so still.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Over {
    pub title: String,
    pub why: Why,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub verdict: Option<Verdict>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub answered_on: Option<Box<AnsweredOn>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub undone: Option<String>,
}

/// What the host says of something that is over. It is only read.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "notice", rename_all = "snake_case")]
pub enum Notice {
    /// The card that was asked is over, by its home's word.
    Card(Box<Over>),
    /// An answer came to a card that was over by then: what the card was
    /// called, and what its home said became of it, in the home's own words.
    Late { title: String, says: String },
    /// The home of the card that is called this went out of reach while the
    /// system asked whether its person is there. `again` where the card is
    /// asked again once the home is back.
    Lost { title: String, again: bool },
    /// What was signed for came to nothing, or nobody knows what it came to,
    /// and whoever had asked for it is gone: what its card was called, and why.
    Undone {
        title: String,
        refusal: GateRejection,
    },
    /// What came back from a provider's page is of no connection that is
    /// open here, or its home refused it.
    NotFinished,
    /// What came back from a provider's page was handed to its home, and nobody
    /// knows whether the account is connected.
    NotConfirmed,
    /// What the next start is to find could not be written. It is tried again. Until then
    /// their `browser` may sign them in yet, where they called a sign-in off.
    NotKept {
        #[serde(skip_serializing_if = "std::ops::Not::not")]
        browser: bool,
    },
    /// What a passkey signed came back that this app did not ask for, and was
    /// dropped. The account service is at `accounts`.
    Unasked { accounts: String },
    /// The program is this release since this start, and was an older one
    /// before.
    Updated { version: String },
}

/// What the host says of a newer release of the app.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "step", rename_all = "snake_case")]
pub enum UpdatePage {
    /// Its person says whether the app becomes it.
    Asks {
        this: String,
        newer: String,
        /// The homes of an older release than the newer one, by their names as
        /// they are told apart.
        older: Vec<String>,
        /// Those that have not said of which they are.
        unknown: Vec<String>,
        /// Those something is written for that is not sent, which is gone as
        /// the app starts anew.
        unsent: Vec<String>,
        /// Why it came to nothing before.
        why: Option<String>,
        /// Where it stands what the newer one brings.
        notes: String,
    },
    /// Closing it leaves everything as it was.
    Fetching { newer: String },
    /// The program ends by itself, and starts as the newer one.
    Installing { newer: String },
    /// It is on this computer, and is what CYFR signed. The system installs
    /// it, by this command of its person's, which is on the clipboard where
    /// they had it `copied`.
    Fetched {
        newer: String,
        command: String,
        #[serde(skip_serializing_if = "std::ops::Not::not")]
        copied: bool,
    },
}

/// What ends what its person wrote in a thread that is not sent.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Leaving {
    Quit,
    /// A newer app that lies in this one's place, which they started.
    Newer,
}

/// Where the app is seen while its window is closed.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum Seen {
    /// In a Mac's Dock.
    Dock,
    /// By its picture beside the clock of Windows.
    Clock,
    /// By its picture in the panel of a Linux desktop.
    Panel,
    /// Nowhere: the desktop has no place for it.
    #[default]
    Nowhere,
}

impl Seen {
    const ALL: [Self; 4] = [Self::Dock, Self::Clock, Self::Panel, Self::Nowhere];

    pub(crate) const fn name(self) -> &'static str {
        match self {
            Self::Dock => "dock",
            Self::Clock => "clock",
            Self::Panel => "panel",
            Self::Nowhere => "nowhere",
        }
    }

    pub(crate) fn named(name: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|it| it.name() == name)
    }
}

impl Serialize for Seen {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(self.name())
    }
}

/// A page, from the host.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "page", rename_all = "snake_case")]
pub enum Page {
    /// The homes of `account`, which is signed in, and the one that is gone
    /// to from this page, where there is one: the page is that home's then,
    /// until it lets the device in or its person lets go of it.
    Homes {
        homes: Vec<HomeRow>,
        #[serde(skip_serializing_if = "Option::is_none")]
        account: Option<AccountFace>,
        /// Nobody is signed in, and it asks for the home of whoever is here: they say
        /// by it who they are. Who has none yet signs in without one.
        #[serde(skip_serializing_if = "std::ops::Not::not")]
        first: bool,
        /// Its person asked to add one: it is no list, until they let go of
        /// that.
        #[serde(skip_serializing_if = "std::ops::Not::not")]
        adds: bool,
        #[serde(skip_serializing_if = "Option::is_none")]
        adding: Option<Box<Going>>,
        /// A link to a home that was pressed elsewhere. The page that adds one has
        /// it in its field, and sends nothing by itself.
        #[serde(skip_serializing_if = "Option::is_none")]
        offered: Option<Text>,
        /// The system asks for a passkey itself, and the browser is the other way.
        #[serde(skip_serializing_if = "std::ops::Not::not")]
        passkey: bool,
        /// What it asks for now. The page is of that alone.
        #[serde(skip_serializing_if = "Option::is_none")]
        confirms: Option<Box<LetsIn>>,
        /// What came through a browser for somebody whom this computer does not know,
        /// until they have said whether it is theirs. The page is of that alone.
        #[serde(skip_serializing_if = "Option::is_none")]
        computer: Option<Box<Computer>>,
        /// The system had no passkey to give for the home that is gone to, and nobody is
        /// signed in: they say where theirs is. The page is of that alone.
        #[serde(skip_serializing_if = "std::ops::Not::not")]
        elsewhere: bool,
        /// Whose it is has their @name since just now.
        #[serde(skip_serializing_if = "std::ops::Not::not")]
        named: bool,
    },
    SignIn(SignInPage),
    /// An account is being made here, for somebody new.
    Making(MakingPage),
    Form(Box<form::Shown>),
    /// What its person signed for is being done or, where it is for `later`,
    /// cannot be just now and is asked again. Its person may close it, and
    /// nothing else waits for it.
    Works {
        #[serde(skip_serializing_if = "std::ops::Not::not")]
        later: bool,
    },
    Notice(Notice),
    Update(UpdatePage),
    /// Something is written in threads of `homes`, by their names, and not
    /// sent. It is gone once its person is `leaving`, who says so here.
    Unsent {
        leaving: Leaving,
        homes: Vec<String>,
    },
    /// Its person signs out, and says here whether everything of theirs is to be
    /// removed from this computer too, and what is kept of `others` with it. What
    /// is written in threads of `unsent` and not sent is gone either way. At
    /// `deadline`, where there is one, they are signed out without a word, and
    /// nothing is removed.
    SignOut {
        unsent: Vec<String>,
        #[serde(skip_serializing_if = "std::ops::Not::not")]
        others: bool,
        #[serde(skip_serializing_if = "Option::is_none")]
        deadline: Option<Wall>,
    },
    /// The app goes on once its window is closed, and is `seen` there. Its
    /// person may quit here.
    Stays {
        seen: Seen,
    },
}

impl Page {
    /// Whether it says how something ended that its person had asked for, and
    /// so is theirs to close (`system`).
    pub(crate) fn says_an_end(&self) -> bool {
        match self {
            // What could not be written is this computer's, whoever is signed in.
            // A card whose home is out of reach is not over: it is asked again,
            // and says itself that nobody answered.
            Self::Notice(notice) => !matches!(notice, Notice::NotKept { .. } | Notice::Lost { .. }),
            Self::Form(form) => form.says_an_end(),
            Self::Homes { .. }
            | Self::SignIn(_)
            | Self::Making(_)
            | Self::Works { .. }
            | Self::Update(_)
            | Self::Unsent { .. }
            | Self::SignOut { .. }
            | Self::Stays { .. } => false,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum HomesAct {
    Show {
        home: Home,
    },
    /// An address, or an invitation's link.
    Add {
        address: Text,
    },
    Rename {
        home: Home,
        name: String,
    },
    Remove {
        home: Home,
    },
    /// Has its person let this device in by their passkey, where the home has it
    /// wait for them: in the browser where they say so, and there what the system
    /// asks goes on.
    Confirm {
        home: Home,
        in_browser: bool,
    },
    /// Opens it in the system's browser.
    Browse {
        home: Home,
    },
    /// Has what keeps this computer's key asked to open, where that alone is
    /// locked.
    Unlock,
    /// Lets go of what the system asks now, and else of the home that is gone to
    /// from this page, or of the link that it was offered.
    Stop,
    /// Opens the page that says how a CYFR of one's own is started
    /// (`links::GUIDE`), in the system's browser. The page offers it where it
    /// adds one: with nothing listed, or with one that is gone to.
    Guide,
    /// Signs its person out of their account, as the menu does. A list that
    /// says who is signed in offers it.
    SignOut,
    /// Who is asked for a home first has none yet, and says who they are without one.
    SignIn,
    /// What came through their browser is theirs: this computer is added.
    AddComputer,
    /// Their passkey is on their phone or tablet.
    Phone,
    /// They are new, and have an account made here.
    New,
    /// They lost it, and use their recovery code in the browser.
    Lost,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SignInAct {
    /// By whichever passkey its person uses.
    Start,
    /// In the browser, and not by a passkey that the system asks for. What the
    /// system asks for goes on there.
    Browse,
    /// Nothing is kept here of any account, this computer's key included.
    Remove,
    /// As from the page of the homes.
    Phone,
    New,
    Lost,
    Cancel,
}

/// What is sent from the page of an account that is being made.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum MakingAct {
    /// With this name, and the terms of this version.
    Make {
        name: String,
        terms: String,
    },
    Copy,
    /// They say that they saved the code, and are asked whether they did.
    Saved,
    Yes,
    /// The code is before them again.
    Show,
    Rename {
        name: String,
    },
    /// The newer terms, of this version.
    Accept {
        terms: String,
    },
    GoOn,
    /// It is for somebody else than whose this is, under another name.
    Another,
    Again,
    /// In the browser, where the system has no window for it.
    Browse,
    Cancel,
}

/// What a person sends from a page of the host's own.
pub enum Submit {
    Homes(HomesAct),
    SignIn(SignInAct),
    Making(MakingAct),
    /// To begin the update or, once it is fetched for the system to install,
    /// to have the command on the clipboard.
    Update,
    /// What cannot be done just now is not asked again.
    LetGo,
    /// They leave, and what they did not send goes.
    Leave {
        leaving: Leaving,
    },
    /// They sign out. `removes` is that nothing of theirs stays here.
    SignOut {
        removes: bool,
    },
    /// The app is not to go on without its window: they quit.
    Quit,
}

/// Which page it is of, and nothing that was typed.
impl std::fmt::Debug for Submit {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Self::Homes(_) => "a change of the homes",
            Self::SignIn(_) => "a step of a sign-in",
            Self::Making(_) => "a step of an account that is made",
            Self::Update => "an update",
            Self::LetGo => "that something is let go of",
            Self::Leave { .. } => "that they leave",
            Self::SignOut { .. } => "that they sign out",
            Self::Quit => "that they quit",
        })
    }
}

fn home(value: &Value) -> Option<Home> {
    Home::parse(value.as_text()?)
}

impl Page {
    /// Whether the system asks for a passkey over it, in a window that says
    /// nothing of what for: this page does.
    pub fn is_asked_over(&self) -> bool {
        match self {
            Self::Homes { confirms, .. } => confirms.is_some(),
            Self::SignIn(step) => matches!(step, SignInPage::Passkey { .. }),
            Self::Making(page) => matches!(page.step, MakingStep::Passkey { .. }),
            _ => false,
        }
    }
}

impl Page {
    /// Whether it asks while it stands whether a name is free.
    pub(crate) fn asks_for_a_name(&self) -> bool {
        let Self::Making(page) = self else {
            return false;
        };
        matches!(
            page.step,
            MakingStep::Name { .. } | MakingStep::Another { .. }
        )
    }
}

impl Submit {
    /// What `value` sends from `page`, the one that is presented. The
    /// member at fault is named where it is not that page's submission.
    pub fn read(page: &Page, value: &Value) -> Result<Self, Unfit> {
        let fields = Fields::of(value, "submit")?;
        let of = |name: &'static str| {
            fields.need("page", |it| (it.as_text() == Some(name)).then_some(()))
        };
        match page {
            Page::Homes {
                homes,
                account,
                first,
                adds,
                adding,
                offered,
                passkey,
                confirms,
                computer,
                elsewhere,
                named: _,
            } => {
                of("homes")?;
                fields.only("submit", &["page", "act"], &[])?;
                let act = fields.need("act", case)?;
                let offers = Offers {
                    is_signed_in: account.is_some(),
                    first: *first,
                    adds: *adds || adding.is_some() || offered.is_some(),
                    passkey: *passkey,
                    waits: confirms.is_some()
                        || computer.is_some()
                        || homes.iter().any(HomeRow::is_pressed),
                    computer: computer.is_some(),
                    elsewhere: *elsewhere,
                    makes: *elsewhere
                        || *first
                            && *passkey
                            && confirms.is_none()
                            && computer.is_none()
                            && adding.as_deref().is_some_and(Going::waits_for_them),
                    going: adding.as_deref(),
                };
                Ok(Self::Homes(homes_act(act, homes, &offers)?))
            }
            Page::SignIn(step) => {
                of("sign_in")?;
                fields.only("submit", &["page", "act"], &[])?;
                Ok(Self::SignIn(
                    fields.need("act", |it| sign_in_act(it, step))?,
                ))
            }
            Page::Making(MakingPage { step, .. }) => {
                of("making")?;
                fields.only("submit", &["page", "act"], &[])?;
                let act = fields.need("act", case)?;
                Ok(Self::Making(making_act(act, step)?))
            }
            Page::Works { later: true } => {
                of("works")?;
                fields.only("submit", &["page", "act"], &[])?;
                let lets_go = |(act, held): (&str, &Value)| act == "let_go" && is_nothing(held);
                fields.need("act", |it| case(it).filter(|it| lets_go(*it)))?;
                Ok(Self::LetGo)
            }
            // A form calls its home, and sends nothing here.
            // Nor does what is only read.
            Page::Form(_) | Page::Works { later: false } | Page::Notice(_) => Err(Unfit("page")),
            Page::Update(UpdatePage::Asks { .. } | UpdatePage::Fetched { .. }) => {
                of("update")?;
                fields.only("submit", &["page"], &[])?;
                Ok(Self::Update)
            }
            Page::Unsent { leaving, .. } => {
                of("unsent")?;
                fields.only("submit", &["page"], &[])?;
                Ok(Self::Leave { leaving: *leaving })
            }
            Page::SignOut { .. } => {
                of("sign_out")?;
                fields.only("submit", &["page", "act"], &[])?;
                let removes = |it: &Value| match case(it)? {
                    ("sign_out", held) if is_nothing(held) => Some(false),
                    ("remove", held) if is_nothing(held) => Some(true),
                    _ => None,
                };
                let removes = fields.need("act", removes)?;
                Ok(Self::SignOut { removes })
            }
            Page::Stays { .. } => {
                of("stays")?;
                fields.only("submit", &["page"], &[])?;
                Ok(Self::Quit)
            }
            // While it goes on the page takes nothing: it is only closed.
            Page::Update(_) => Err(Unfit("page")),
        }
    }
}

/// What the page of the homes has keys for, beside what each row has.
struct Offers<'a> {
    is_signed_in: bool,
    /// It asks for the home of somebody who is not signed in.
    first: bool,
    adds: bool,
    /// The system asks for a passkey itself, and the browser is the other way.
    passkey: bool,
    /// It asks now, or a home is to say what for: either can be let go of, as what
    /// came through a browser can.
    waits: bool,
    /// Something did, and its person says whether it is theirs.
    computer: bool,
    /// They say where their passkey is.
    elsewhere: bool,
    /// Whoever is not known here may have an account made: they say where their passkey
    /// is, or a home waits for one, whatever came of any so far.
    makes: bool,
    /// The home that it goes to, which no row has before it is kept.
    going: Option<&'a Going>,
}

fn homes_act(
    (act, held): (&str, &Value),
    homes: &[HomeRow],
    offers: &Offers<'_>,
) -> Result<HomesAct, Unfit> {
    let fields = Fields::of(held, "act")?;
    let listed = |it: &Value| {
        let named = home(it)?;
        let is_listed = homes.iter().any(|it| it.home == named.as_str());
        is_listed.then_some(named)
    };
    let own = |names: &[&'static str]| fields.only("act", names, &[]).map(|_| ());
    Ok(match act {
        "show" => {
            own(&["home"])?;
            HomesAct::Show {
                home: fields.need("home", listed)?,
            }
        }
        "add" => {
            own(&["address"])?;
            let address = fields.need("address", |it| text(it, MAX_ADDRESS_CHARS))?;
            HomesAct::Add {
                address: Text(address.to_owned()),
            }
        }
        "rename" => {
            own(&["home", "name"])?;
            HomesAct::Rename {
                home: fields.need("home", listed)?,
                name: fields
                    .need("name", |it| text(it, MAX_NAME_CHARS))?
                    .to_owned(),
            }
        }
        "remove" => {
            own(&["home"])?;
            HomesAct::Remove {
                home: fields.need("home", listed)?,
            }
        }
        "browse" => {
            own(&["home"])?;
            // At the name that a private link leads to, a browser would find
            // whoever listens on this computer.
            let has_address = |named: &Home| {
                let mut homes = homes.iter();
                homes.any(|it| it.home == named.as_str() && !it.by_link)
            };
            let browsed = |it: &Value| listed(it).filter(has_address);
            HomesAct::Browse {
                home: fields.need("home", browsed)?,
            }
        }
        "confirm" => {
            fields.only("act", &["home"], &["in_browser"])?;
            let way = fields.may("in_browser", |it| it.as_bool().filter(|it| *it))?;
            if way.is_some() && !offers.passkey {
                return Err(Unfit("act"));
            }
            let rows = homes.iter().map(|it| (Some(&it.home), &it.note));
            let going = offers.going.iter().map(|it| (it.home.as_ref(), &it.note));
            let waits = |named: &Home| {
                let mut all = rows.chain(going);
                all.any(|(home, note)| {
                    home.is_some_and(|it| it == named.as_str())
                        && matches!(note, Some(Note::Waits { .. }))
                })
            };
            HomesAct::Confirm {
                home: fields.need("home", |it| home(it).filter(waits))?,
                in_browser: way.is_some(),
            }
        }
        "unlock" => {
            own(&[])?;
            HomesAct::Unlock
        }
        "stop" if offers.adds || offers.waits => {
            own(&[])?;
            HomesAct::Stop
        }
        "guide" if offers.adds || homes.is_empty() => {
            own(&[])?;
            HomesAct::Guide
        }
        "sign_out" if offers.is_signed_in => {
            own(&[])?;
            HomesAct::SignOut
        }
        "sign_in" if offers.first => {
            own(&[])?;
            HomesAct::SignIn
        }
        "add_computer" if offers.computer => {
            own(&[])?;
            HomesAct::AddComputer
        }
        "phone" if offers.elsewhere => {
            own(&[])?;
            HomesAct::Phone
        }
        "new" if offers.makes => {
            own(&[])?;
            HomesAct::New
        }
        "lost" if offers.elsewhere => {
            own(&[])?;
            HomesAct::Lost
        }
        _ => return Err(Unfit("act")),
    })
}

/// An act the step that is shown offers.
fn sign_in_act(value: &Value, step: &SignInPage) -> Option<SignInAct> {
    let (act, held) = case(value)?;
    let begins = matches!(step, SignInPage::Start { .. } | SignInPage::Failed { .. });
    let has_other_way = matches!(
        step,
        SignInPage::Start { passkey: true, .. }
            | SignInPage::Failed { passkey: true, .. }
            | SignInPage::Passkey { .. }
            | SignInPage::Elsewhere { .. }
    );
    let is_elsewhere = matches!(step, SignInPage::Elsewhere { .. });
    // Where the system has a window for a passkey it has one for a new one.
    let makes = has_other_way && !matches!(step, SignInPage::Passkey { .. });
    Some(match act {
        "start" if begins && is_nothing(held) => SignInAct::Start,
        "browse" if has_other_way && is_nothing(held) => SignInAct::Browse,
        "remove" if step.removes() && is_nothing(held) => SignInAct::Remove,
        "phone" if is_elsewhere && is_nothing(held) => SignInAct::Phone,
        "lost" if is_elsewhere && is_nothing(held) => SignInAct::Lost,
        "new" if makes && is_nothing(held) => SignInAct::New,
        "cancel" if !begins && is_nothing(held) => SignInAct::Cancel,
        _ => return None,
    })
}

/// The same of an account that is being made.
fn making_act((act, held): (&str, &Value), step: &MakingStep) -> Result<MakingAct, Unfit> {
    let fields = Fields::of(held, "act")?;
    let own = |names: &[&'static str]| fields.only("act", names, &[]).map(|_| ());
    let name = || {
        let typed = fields.need("name", |it| text(it, MAX_TYPED_CHARS))?;
        Ok(typed.to_owned())
    };
    let version = |terms: &TermsFace| {
        let is_it = |it: &Value| (it.as_text() == Some(&*terms.version)).then_some(());
        fields.need("terms", is_it)?;
        Ok(terms.version.clone())
    };
    let taken = match (act, step) {
        (
            "make",
            MakingStep::Name {
                terms: Some(terms), ..
            },
        ) => {
            own(&["name", "terms"])?;
            return Ok(MakingAct::Make {
                name: name()?,
                terms: version(terms)?,
            });
        }
        ("rename", MakingStep::Another { .. }) => {
            own(&["name"])?;
            return Ok(MakingAct::Rename { name: name()? });
        }
        ("accept", MakingStep::Terms { terms, .. }) => {
            own(&["terms"])?;
            let terms = version(terms)?;
            return Ok(MakingAct::Accept { terms });
        }
        ("copy", MakingStep::Code { code: Some(_), .. }) => MakingAct::Copy,
        ("saved", MakingStep::Code { .. }) => MakingAct::Saved,
        ("show", MakingStep::Code { code: None, .. }) => MakingAct::Show,
        ("show", MakingStep::Saved { .. }) => MakingAct::Show,
        ("yes", MakingStep::Saved { .. }) => MakingAct::Yes,
        // No touch finishes it by a passkey that is not there.
        ("go_on", MakingStep::Finish { why, .. }) if *why != Some(Unfinished::NoPasskey) => {
            MakingAct::GoOn
        }
        ("another", MakingStep::Finish { .. }) => MakingAct::Another,
        ("again", MakingStep::Failed { .. }) => MakingAct::Again,
        (
            "browse",
            MakingStep::Failed {
                why: Unmade::NoWindow,
                ..
            },
        ) => MakingAct::Browse,
        ("cancel", _) => MakingAct::Cancel,
        _ => return Err(Unfit("act")),
    };
    own(&[])?;
    Ok(taken)
}

#[cfg(test)]
mod tests;
