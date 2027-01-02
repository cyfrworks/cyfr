// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The homes this device is enrolled at, and the one the application shows.
//!
//! **Every home stays live.** Each has its connection and its cards here,
//! whichever is shown, and a card of any of them is presented as it comes.
//!
//! **One generation serves one home.** The `main` WebView is made for a home
//! and destroyed before another is made. A `Realm` is what the host has of
//! that generation: the bridge, the bytes and the grants. It is dropped with
//! it, so nothing of one generation is there for the next. The draft and the
//! name of the page its person was on alone outlast it, and go back to that
//! same home.
//!
//! It is rules, as all of this crate is: the caller does each `Act` in order
//! and tells what came of it.

use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::sync::Arc;

use prima::digest::Digest;
use prima::identity::Identifier;
use prima::identity::grammar::Home;
use prima::identity::sign_in::Request;
use prima::json::{Value, object};
use prima::link::PlainLink;
use prima::net::is_this_computer;
use prima::op::{IdempotencyKey, Lane, Replay};
use prima::refusal::{CARD_REFUSED, STILL_AT_WORK};
use prima::{CardId, Class, GateRejection, PersonId, SessionId, ThreadRef, b64};
use semver::Version;
use zeroize::Zeroizing;

use self::account::Trial;
use self::adding::Adding;
use self::adding::Silence;
use self::confirming::Confirming;
use self::leaving::Leaves;
use self::ways::Drawn;
use crate::assets::{self, Broker, COVERS};
use crate::bridge::{
    Beside, Bridge, FormEnd, FromApp, HomeSays, HostAct, Payload, Refused, Reply, Saved,
    Whereabouts,
};
use crate::by_link::TunnelKey;
use crate::catalog::{Catalog, Operation};
use crate::channel::{Channel, Known, device_name};
use crate::commands::{Command, MAIN, SYSTEM};
use crate::kept::Kept;
use crate::keys::{Attended, CardFace, PresenceError};
use crate::links::{GrantState, Page as Address};
use crate::lock::{DeviceState, Keys};
use crate::making::Question;
use crate::oauth::{self, Grants, Redeem};
use crate::outside::{Draw, Millis, Now, Retry, Steady, Tries, Wall};
use crate::passkeys::{Ask, Make};
use crate::refusals::{Fault, refused};
use crate::routes::{Places, Route, Routes};
use crate::saving::Saving;
use crate::signin::{SignIn, Step};
use crate::sync::frame::Answer;
use crate::sync::{self, Call, Owner, Reading, State, Sync};
use crate::system::card::{Card, CardState, Verdict};
use crate::system::form::{self, AUTHORIZE, Came, Done, Form, REMOVE, is_unsaid};
use crate::system::menu::{Entry, Offer};
use crate::system::page::{Fact, HomesAct, Left, MAX_LISTED, Note, Notice, Page, Submit};
use crate::system::port::{Asks, HomeFace, ToSystem};
use crate::system::{self, Asked, Busy, Next, Place, Settle, Surface, Waits};
use crate::transport::{Errand, Line, Net, Post};
use crate::wire::{Private, Raw, Text};
use news::{CHANGES_OWNER, EVENTS, LAST_OWNER, News};
use update::Newer;

const CARDS: &str = "system.cards";
const SETTLE: &str = "system.settle";
/// The longest a call waits before it is made again that the home has said
/// nothing of: more than once while a signature is good, which is two minutes.
const LATER_MS: Millis = 30_000;
/// The shared threads the person sits in, and a seat taken away in one.
const SEATS: &str = "shared_thread.list";
const LEAVE: &str = "shared_thread.remove";

/// What is to be done, in the order given.
#[derive(Debug)]
pub enum Act {
    Net {
        home: Home,
        net: Net,
    },
    /// Has `cyfr-dial` say by which tunnel key this device comes by a link.
    /// `Homes::led` is told, by this number.
    Lead {
        number: u64,
        link: PlainLink,
        key: TunnelKey,
    },
    /// Makes the `main` WebView of this generation, for this home. Where it
    /// cannot be made, `Homes::main_failed` is told.
    CreateMain {
        generation: u64,
        home: Home,
    },
    /// Destroys it, with its data store and its web content process, and
    /// then says so by `Homes::main_gone`. Where one process has one WebView
    /// profile, the process ends in its place and starts again on `next`.
    DestroyMain {
        generation: u64,
        next: Option<Home>,
    },
    /// Puts the application's window out of its person's sight, and any that is
    /// made from now on. Its page goes on.
    HideMain,
    /// Has it be seen again, as it was.
    ShowMain,
    ToMain {
        generation: u64,
        payload: Payload,
    },
    /// Makes the system surface. Where it cannot be made,
    /// `Homes::system_failed` is told.
    CreateSystem {
        instance: u64,
    },
    /// Takes it away. `Homes::system_gone` is told once it is.
    DestroySystem {
        instance: u64,
    },
    ToSystem {
        instance: u64,
        told: ToSystem,
    },
    /// Has the menu come up at the name of the home, with these lines. What
    /// its person chooses, or that it is gone, is `Homes::chose`'s.
    Menu(Vec<Offer>),
    /// This WebView could not be made or ended by itself, again and again. It
    /// is tried no more before `Homes::wake`, or before its person asks for
    /// something.
    Unmade {
        webview: &'static str,
    },
    /// Everything that the next start is to find, in the place of all before.
    /// `Homes::was_kept` is told what came of it.
    Keep(Box<Kept>),
    /// Reads what is kept again, which could not be read. `Homes::found` is told it.
    Find,
    /// Opens the account pages, in the window the system has for a sign-in or
    /// else in its browser.
    Open(Text),
    /// Has the system make a passkey. `Homes::made` is told what came of it.
    Make(Make),
    /// Asks the account service, as an account is made here.
    /// `Homes::answered_by_accounts` is told what came, by that number.
    Asks {
        number: u64,
        question: Question,
    },
    /// Puts what is theirs alone on the clipboard, for the page of this number.
    /// `Homes::code_copied` is told whether it is there.
    CopySecret {
        page: u64,
        text: Private,
    },
    /// Has the system ask for a passkey, in the place of whatever a sign-in has
    /// open. `Homes::given` is told what came.
    Ask(Ask),
    /// Takes that away, where it is there still.
    Unask,
    /// Opens the home itself in the system's browser.
    Visit(Home),
    /// Opens `links::GUIDE` there, and nothing a page said.
    Guide,
    /// Opens the list of whose everything in the package is, as the system
    /// opens a text.
    Licences,
    /// Reads the account's log. `Homes::account_read` is told what came.
    Read(Identifier),
    /// Opens a provider's page, and says so by `Homes::replied`. Its return is
    /// `Homes::returned`'s.
    Provider {
        asker: Asker,
        page: Address,
    },
    /// Posts a provider's code to its home, under its session.
    /// `Homes::handed_in` is told whether the home took it.
    Redeem(Redeem),
    /// No window is left and none is to come: the person closed the last one,
    /// or it was given up, which `failed` says and its person is told. The
    /// program ends.
    Quit {
        failed: bool,
    },
    /// The program ends, for the one that is in its place by now to begin.
    GiveWay,
    Prompt(CardFace),
    EndPrompt(u64),
    /// Puts the text on the clipboard. `Homes::replied` is told what came of
    /// this, and of the two below.
    Copy {
        asker: Asker,
        text: Text,
    },
    /// Has its person say where the file is saved, which has this name unless
    /// they give it another. `Homes::chosen` is told once the system's window
    /// for that has closed, and then `Homes::placed` where they did, or
    /// `Homes::replied` where they did not.
    Save {
        asker: Asker,
        name: String,
    },
    /// Writes the file where they said, all of it or nothing.
    Write {
        asker: Asker,
        bytes: Vec<u8>,
    },
    /// Has the person pick files of theirs, in the system's own window.
    /// `Homes::chosen` is told once that has closed, whatever came of it.
    Pick {
        asker: Asker,
        accept: Vec<String>,
        many: bool,
    },
    /// The person said yes to this release: it is fetched. `Homes::installs`
    /// is asked before it is put in place, or `Homes::fetched` told of it
    /// where the system does that. Where it comes to nothing,
    /// `Homes::not_updated` is told why.
    Update(Version),
    /// They think better of it: nothing more is fetched.
    StopUpdate,
    /// Puts the command on the clipboard by which they install it.
    /// `Homes::command_copied` is told what came of it.
    CopyCommand {
        page: u64,
        command: String,
    },
    /// Opens the page in the system's browser, and says so by
    /// `Homes::replied`.
    Browse {
        asker: Asker,
        page: Address,
    },
    /// Something is there that the person has not seen, or nothing is: the
    /// window says so in its title, and never what.
    Unread(bool),
    /// Something came that they are to be told of where they are at another
    /// program, or what they were told of last is so no more.
    Calls(Option<Calls>),
    /// Tells them by a notice of the system's, in the place of the one before
    /// that had this `place`. A press on it is `Homes::told_pressed`'s.
    Tells {
        place: u64,
        title: String,
        says: String,
    },
    /// Takes the notice of `place` away: what it says is so no more.
    TellsNoMore {
        place: u64,
    },
    /// So much waits for them: the app's icon says the number, and nothing
    /// where it is none.
    Counts(usize),
}

/// What a person is called for. It says no more: it is told on a screen that
/// others may see.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Calls {
    /// A card asks of them.
    Card,
    /// A page of the host's own has something to say to them.
    Word,
    /// They signed in again, in the browser. No home has answered by that.
    SignedIn,
    /// A home let this computer in, and is before them as they come.
    LetIn,
    /// They are signed in no more.
    SignedOut,
}

/// Who asked the host for something: a request of one page of one generation's,
/// or one of a form's.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Asker {
    App {
        generation: u64,
        /// How often the page was loaded anew before this one: each counts its
        /// requests from the first.
        load: u64,
        id: u64,
    },
    Form(Asked),
}

impl Asker {
    /// Whether the application of the generation `of` asked.
    pub fn is_of(&self, of: u64) -> bool {
        matches!(self, Self::App { generation, .. } if *generation == of)
    }
}

/// Nobody is signed in to the account on this device.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SignedOut;

/// Why a home is not enrolled.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Unenrolled {
    Already,
    /// It is on another computer, and nothing on the way there is sealed.
    InTheClear,
    /// The switcher lists no more.
    TooMany,
}

impl Unenrolled {
    /// The same, as the person who adds the home is told it.
    pub fn rejection(self) -> GateRejection {
        let (class, reason, message) = match self {
            Self::Already => (
                Class::Conflict,
                "home_listed",
                "This CYFR is in your list already.",
            ),
            Self::InTheClear => (
                Class::InvalidArgument,
                "home_in_the_clear",
                "This address begins with http://, so anyone on the way there could read and \
                 change what you do. Use the address of this CYFR that begins with https://. \
                 Only a CYFR on this computer can be opened without it.",
            ),
            Self::TooMany => (
                Class::Conflict,
                "homes_full",
                "Your list is full. Remove a CYFR first.",
            ),
        };
        refused(class, reason, message)
    }
}

/// What a call of the host's own is for.
enum Errands {
    Settle {
        card: CardId,
        verdict: Verdict,
        title: String,
    },
    Form {
        asked: Asked,
        form: Form,
    },
    /// A piece of the file that is being saved.
    Piece(Asker),
    /// A call that was kept, and is made again.
    Again(Of),
    /// What is new there, and who did the last of it (`news.rs`).
    Unread,
    Named(PersonId),
}

/// Whose a call is that is kept, and what its person has of it.
struct Of {
    by: By,
    /// The page that says how it stands, once there was one.
    page: Option<u64>,
    /// When a page is to say that it is at work, where none says so yet and it
    /// is not answered by then.
    works: Option<Steady>,
    /// What the card was called that its person signed for it here.
    title: Option<String>,
    /// What the home said to it last, which was no answer.
    said: Option<GateRejection>,
    /// It was on its way, or the home was at it, and nobody heard what came of
    /// that.
    may_be_done: bool,
}

/// Whose a call is that is kept.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum By {
    /// The application's, by its number.
    App(u64),
    Form(Form),
    /// The application's, of a page or a session that is over: nobody waits
    /// for the answer, and what its person signed for is done all the same.
    Past,
}

impl By {
    /// Whose it is once the page or the session it was made in is over.
    fn after(self) -> Self {
        match self {
            Self::App(_) | Self::Past => Self::Past,
            Self::Form(form) => Self::Form(form),
        }
    }
}

impl Of {
    /// How it waits for the card it has.
    fn waits(&self) -> Waits {
        Waits {
            again: self.title.is_some(),
            filled: matches!(self.by, By::Form(form) if form.is_filled_in()),
        }
    }
}

impl From<By> for Of {
    fn from(by: By) -> Self {
        Self {
            by,
            page: None,
            works: None,
            title: None,
            said: None,
            may_be_done: false,
        }
    }
}

/// A call that is kept with its home until the home has said what became of
/// it. It names the card it has, where it has one.
struct Owed {
    of: Of,
    call: Call,
    turn: Turn,
}

/// What a call that is kept waits for.
enum Turn {
    /// Its card.
    Card,
    /// To be made again.
    Again,
    /// To be told of, once there is a session: it is made once and was on its
    /// way, and nobody knows what became of it.
    Lost,
}

struct Enrolled {
    /// The address it is here by, which is its name in this process. Where it is
    /// gone to, `routes` says.
    home: Home,
    routes: Routes,
    /// The key that is drawn for its link, and the channel by which one was drawn
    /// because another device has the one before.
    drawn: Option<Drawn>,
    redrawn: u64,
    /// The time of its ways that it is yet to hear that this device has, and the
    /// write by which the next start finds them.
    has: Option<(u64, u64)>,
    /// The way by which its person was given what lets them in, where they were.
    brought_by: Option<Route>,
    /// As the person named it.
    name: String,
    /// What there is to say of it beside how it is connected.
    note: Option<Note>,
    /// What its person is to sign to let this device in, until it came back or is
    /// over.
    confirms: Option<Confirming>,
    channel: Channel,
    sync: Sync,
    /// Which of all enrollments of the process it is.
    nth: u64,
    /// The last socket of each line, and the last ticket that was posted.
    sockets: [u64; 2],
    ticket: u64,
    session: Option<SessionId>,
    /// Counts the home's sessions here.
    epoch: u64,
    draft: Option<String>,
    /// Where in the application its person is, as it last said, or where the
    /// host leads them.
    place: Option<Whereabouts>,
    /// Whether they come to that by a notice, and its application was not told.
    is_led: bool,
    /// What is new there, and how far its person was told of that.
    news: News,
    errands: BTreeMap<u64, (Errands, Call)>,
    owed: Vec<Owed>,
    /// The cards that were over before the call that waits for them was heard
    /// of, with the answer each had, if any, and what it was called.
    over: BTreeMap<CardId, (Option<Verdict>, String)>,
    /// How long what is owed waits before it is made again, and until when.
    wait: Retry,
    due: Option<Steady>,
    /// It has not answered, where it is there to.
    silence: Option<Silence>,
}

impl Enrolled {
    /// Whose calls are kept, or are on their way again, for `card`.
    fn waiting_for(&mut self, card: CardId) -> impl Iterator<Item = &mut Of> {
        let again = self
            .errands
            .values_mut()
            .filter_map(|(errand, call)| match errand {
                Errands::Again(of) => Some((of, &*call)),
                Errands::Settle { .. }
                | Errands::Form { .. }
                | Errands::Piece(_)
                | Errands::Unread
                | Errands::Named(_) => None,
            });
        let owed = self.owed.iter_mut().map(|it| (&mut it.of, &it.call));
        let is_its = move |call: &Call| call.confirmation == Some(card);
        again
            .chain(owed)
            .filter_map(move |(of, call)| is_its(call).then_some(of))
    }

    /// The session is over: what is owed is made again in the next one, however
    /// often that is said.
    fn session_over(&mut self) {
        self.session = None;
        self.over.clear();
        self.due = None;
        self.news.session_over();
        for Owed { of, turn, .. } in &mut self.owed {
            (of.by, of.page) = (of.by.after(), None);
            if !matches!(turn, Turn::Lost) {
                *turn = Turn::Again;
            }
        }
    }

    /// The line fell: what was on its way over it may have been done.
    fn line_fell(&mut self) {
        for (number, (errand, _)) in &mut self.errands {
            if let Errands::Again(of) = errand {
                of.may_be_done |= self.sync.may_be_done(Owner::Host(*number));
            }
        }
    }

    /// The application's page is over: what it asked for is nobody's now.
    fn page_over(&mut self) {
        let errands = self.errands.values_mut();
        let again = errands.filter_map(|(errand, _)| match errand {
            Errands::Again(of) => Some(of),
            Errands::Settle { .. }
            | Errands::Form { .. }
            | Errands::Piece(_)
            | Errands::Unread
            | Errands::Named(_) => None,
        });
        for of in again.chain(self.owed.iter_mut().map(|it| &mut it.of)) {
            of.by = of.by.after();
        }
    }
}

/// The host's side of one generation.
struct Realm {
    generation: u64,
    home: Home,
    /// How often its page was loaded anew.
    load: u64,
    /// Whether its window says that something is unread.
    unread: bool,
    bridge: Bridge,
    broker: Broker,
    /// Whether its document has handed over its channel.
    listens: bool,
    /// The calls that wait for their answer, by the application's numbers.
    calls: BTreeMap<u64, Call>,
    /// The threads its open streams cover.
    covers: BTreeMap<u64, ThreadRef>,
    /// The threads it follows: that of the page its person is on.
    reads: BTreeMap<u64, ThreadRef>,
    /// The person's shared threads, as far as the application has read them
    /// from the first, and the last of them.
    listed: Option<(BTreeSet<ThreadRef>, String)>,
    /// What it was told last of its home, and of the host's asking.
    told: [String; 2],
    /// The one file that is being saved, until whoever asked is answered:
    /// what the home said of it, until it is handed on whole.
    saving: Option<(Asker, Option<Saving>)>,
    /// Whether one of the system's windows for files is open over it.
    chooses: bool,
}

enum Main {
    None,
    /// It could not be made, and is tried again then, or not before
    /// something says that it may work where no time is said.
    Waiting {
        home: Home,
        until: Option<Steady>,
    },
    Shown(Box<Realm>),
    /// It is being destroyed, and nothing is made until it is gone.
    Going {
        generation: u64,
        next: Option<Home>,
    },
}

/// What a page or a question was opened for.
enum Opened {
    /// The list of the homes.
    Homes,
    /// Another page of the host's own.
    Own,
    Form(Open),
    Question {
        asker: Asker,
        link: Option<Address>,
    },
    /// The one of a newer release (`update.rs`).
    Update,
    /// The one that says that the app goes on without its window (`sight.rs`).
    Stays,
}

impl Opened {
    /// The request of the application's that it was opened for.
    fn asker(&self) -> Option<Asker> {
        match self {
            Self::Homes | Self::Own | Self::Update | Self::Stays => None,
            Self::Form(open) => open.asker,
            Self::Question { asker, .. } => Some(*asker),
        }
    }
}

/// A form, or the page that says what one asked for is at work.
struct Open {
    home: Home,
    /// The request of the application's that opened it.
    asker: Option<Asker>,
    form: Form,
    /// The stream it follows, while it is there to be told of it.
    follows: Option<&'static str>,
    /// Whether something was changed in it.
    changed: bool,
    /// The provider's page, which the last answer named and which leads back here.
    provider: Option<Address>,
}

impl Open {
    fn of(home: &Home, asker: Option<Asker>, form: Form) -> Self {
        Self {
            home: home.clone(),
            asker,
            form,
            follows: None,
            changed: false,
            provider: None,
        }
    }

    /// What whoever opened it is told once its person is done with it.
    const fn ends(&self) -> FormEnd {
        if self.changed {
            FormEnd::Done
        } else {
            FormEnd::Closed
        }
    }

    /// Whether it sends its person to the provider's page of this grant.
    fn is_for(&self, grant: &GrantState) -> bool {
        let provider = self.provider.as_ref();
        let state = provider.and_then(oauth::state_of);
        state.as_ref() == Some(grant)
    }
}

/// A link to a home that was pressed elsewhere, and since when by the wall.
struct Offered {
    link: Private,
    at: Wall,
}

pub struct Homes {
    catalog: Catalog,
    release: Version,
    draw: Arc<dyn Draw>,
    /// The most bytes of assets a realm keeps.
    room: usize,
    homes: Vec<Enrolled>,
    surface: Surface,
    keys: Keys,
    /// How the device stood when that was last acted on.
    stands: DeviceState,
    /// What the system is asked for a passkey once that can be read
    /// (`has_asked`).
    unasked: Option<asking::Window>,
    /// What it asks now.
    asks: Option<Digest>,
    sign_in: SignIn,
    /// What the next start finds.
    kept: Kept,
    /// How often that was handed over to be written, and of how many of those it
    /// was told what came of it: of each in its turn.
    writes: (u64, u64),
    /// When it is tried again, where it could not be written.
    unkept: Option<Steady>,
    /// Whether its person was told that, since the last that could be.
    is_unkept_told: bool,
    /// The home that is gone to for the page that asks to add one.
    adding: Option<Adding>,
    /// A link to a home that was pressed elsewhere, until its person sends it or
    /// something else: nobody is gone to by it before.
    offered: Option<Offered>,
    /// What homes had signed to let this device in, and is waited for no more: a
    /// page that is still open may hand it over once more.
    confirmed: VecDeque<Request>,
    /// Whether its person asked for the page that adds one, and not the list.
    adds: bool,
    /// Whoever asked for the menu at the name of the home, while that is open.
    offering: Option<Asker>,
    /// The page a sign-in is on, and what it says.
    sign_in_page: Option<u64>,
    step: Step,
    /// How its person just left, for the page that is there then.
    left: Option<Left>,
    /// The account that is made here for somebody new, on that page (`making`).
    making: Option<making::Makes>,
    /// The number of the last question that was asked for one.
    last_asked: u64,
    /// The name of an account that was made here, whose person is to sign in: the page
    /// says that it is theirs.
    yours: Option<String>,
    /// Whether whoever is signed in got their name just now, until the list that says so
    /// is closed.
    is_named: bool,
    /// Whether the page that asks for a home stands for somebody who is not signed in,
    /// and says by it who they are (`adding`).
    is_first: bool,
    /// What the disk says is owed to them.
    owes: owed::Owes,
    trial: Trial,
    /// Whether the last page of the host's own that there was closed, and
    /// nothing was sent from it.
    dismissed: bool,
    /// How many cards asked of the person, and how many pages, when that was
    /// last looked at.
    waited: (usize, usize),
    /// What they were called for last, while that is so.
    called: Option<Calls>,
    /// What came of something they did elsewhere, until they come: it is so still
    /// once something else is over that asked meanwhile.
    came: Option<Calls>,
    /// Whose asking called them lately, each until when (`news.rs`). What is the
    /// host's own is no home's.
    callers: Vec<(Option<Home>, Steady)>,
    /// Whether something asks that they are to be called for once that is over.
    calls_later: bool,
    /// Whether its person is here, or pressed their way here.
    is_attended: bool,
    /// Whether the app goes on without a window (`sight.rs`).
    sight: sight::Sight,
    /// What the app's icon says.
    counted: usize,
    /// What this device calls itself, to its homes.
    device: String,
    grants: Grants,
    main: Main,
    tries: Tries,
    generation: u64,
    /// The last number of a realm before this one's for what it read of its
    /// assets.
    pieces: u64,
    opened: BTreeMap<u64, Opened>,
    /// That its person leaves, which was held back.
    leaving: Option<leaving::Held>,
    /// The newer release there is, and how far its person and the app are
    /// with it.
    newer: Option<Newer>,
    /// The last number given to anything of the host's own: a call, a socket,
    /// a ticket, a home as it was enrolled. The cards of each home are read as
    /// none.
    last: u64,
}

/// Whose the reading of the cards is. What a form follows is read by the
/// number of its page, and none has this one.
const CARDS_OWNER: Owner = Owner::Host(0);
/// How many items of what a form follows are on their way at the most.
const FOLLOWED: u32 = 16;

fn cards() -> Reading {
    Reading {
        stream: CARDS.to_owned(),
        args: Raw::of(&object([])),
        cursor: None,
        credit: 0,
    }
}

/// The thread a call or a stream names.
fn thread_of(args: &Raw) -> Option<ThreadRef> {
    let args = args.value();
    ThreadRef::parse(args.get("thread")?.as_text()?).ok()
}

/// Whether the home says what it did this once, and nobody signed for it: the
/// link of an invitation.
fn is_said_once(operation: &Operation) -> bool {
    !operation.signed && operation.replay == Replay::Never
}

const fn busy(busy: Busy) -> Fault {
    match busy {
        Busy::Card => Fault::CardOpen,
        Busy::Form => Fault::FormOpen,
        Busy::Question => Fault::QuestionOpen,
    }
}

impl Homes {
    pub fn new(
        catalog: Catalog,
        release: Version,
        draw: Arc<dyn Draw>,
        mut keys: Keys,
        sign_in: SignIn,
        device: &str,
        room: usize,
    ) -> Self {
        keys.follow(&sign_in);
        Self {
            catalog,
            release,
            surface: Surface::new(draw.clone()),
            draw,
            room,
            homes: Vec::new(),
            stands: keys.state(),
            unasked: None,
            asks: None,
            keys,
            sign_in,
            making: None,
            last_asked: 0,
            yours: None,
            is_named: false,
            sign_in_page: None,
            kept: Kept::default(),
            writes: (0, 0),
            unkept: None,
            is_unkept_told: false,
            adding: None,
            offered: None,
            confirmed: VecDeque::new(),
            adds: false,
            offering: None,
            step: Step::Start,
            left: None,
            is_first: false,
            owes: owed::Owes::default(),
            trial: Trial::default(),
            dismissed: false,
            leaving: None,
            waited: (0, 0),
            called: None,
            came: None,
            callers: Vec::new(),
            calls_later: false,
            is_attended: false,
            sight: sight::Sight::default(),
            counted: 0,
            device: device_name(device),
            grants: Grants::default(),
            main: Main::None,
            tries: Tries::default(),
            generation: 0,
            pieces: 0,
            opened: BTreeMap::new(),
            newer: None,
            last: 0,
        }
    }

    pub fn keys(&mut self) -> &mut Keys {
        &mut self.keys
    }

    /// The generation of the `main` WebView there is, and the instance of
    /// the system document: whoever calls a command is held to them.
    pub fn current(&self, command: Command) -> Option<u64> {
        if command.webview() == MAIN {
            self.realm().map(|realm| realm.generation)
        } else {
            self.surface.instance()
        }
    }

    /// The home the application shows.
    pub fn shown(&self) -> Option<&Home> {
        self.realm().map(|realm| &realm.home)
    }

    /// The home the application shows, or comes to show once it can.
    fn goes_to_show(&self) -> Option<&Home> {
        match &self.main {
            Main::Shown(realm) => Some(&realm.home),
            Main::Waiting { home, .. } => Some(home),
            Main::Going { next, .. } => next.as_ref(),
            Main::None => None,
        }
    }

    fn realm(&self) -> Option<&Realm> {
        match &self.main {
            Main::Shown(realm) => Some(realm),
            Main::None | Main::Waiting { .. } | Main::Going { .. } => None,
        }
    }

    fn realm_mut(&mut self) -> Option<&mut Realm> {
        match &mut self.main {
            Main::Shown(realm) => Some(realm),
            Main::None | Main::Waiting { .. } | Main::Going { .. } => None,
        }
    }

    /// The realm, where it is this home's.
    fn realm_of(&mut self, home: &Home) -> Option<&mut Realm> {
        self.realm_mut().filter(|realm| realm.home == *home)
    }

    fn at(&self, home: &Home) -> Option<usize> {
        self.homes.iter().position(|it| it.home == *home)
    }

    /// Where something the home at `at` asks is of, for the one account of
    /// this app. Nothing is asked for nobody.
    fn place(&self, at: usize) -> Option<Place> {
        let account = self.sign_in.account()?.into();
        let Enrolled {
            home,
            routes,
            name,
            epoch,
            ..
        } = &self.homes[at];
        Some(Place {
            home: home.clone(),
            at: routes.by().home(),
            epoch: *epoch,
            face: HomeFace {
                name: name.clone(),
                origin: routes.shown().as_str().to_owned(),
                account,
            },
        })
    }

    /// How a home stands, as its person is told it.
    fn state_of(&self, at: usize) -> State {
        let state = self.homes[at].sync.state();
        if state == State::Live {
            return state;
        }
        match self.keys.state() {
            DeviceState::Unlocked => state,
            DeviceState::KeyLocked => State::KeyLocked,
            DeviceState::Locked | DeviceState::Suspended | DeviceState::Unknown => State::Locked,
        }
    }

    // ----- The homes.

    /// Adds a home by its address, with the other ways there, and with what is
    /// `known` of it from before. Nothing is dialed before
    /// `connect`.
    pub fn enroll(
        &mut self,
        home: Home,
        places: Places,
        name: &str,
        known: Option<Known>,
    ) -> Result<(), Unenrolled> {
        if self.at(&home).is_some() {
            return Err(Unenrolled::Already);
        }
        let is_sealed = home.as_str().starts_with("https://") || places.link.is_some();
        if !is_sealed && !is_this_computer(home.host()) {
            return Err(Unenrolled::InTheClear);
        }
        if self.homes.len() >= MAX_LISTED {
            return Err(Unenrolled::TooMany);
        }
        let mut sync = Sync::new(self.catalog, self.release.clone(), self.draw.clone());
        self.last += 1;
        // It waits with everything else until the two agree, and is the
        // first to be opened then.
        sync.sub(CARDS_OWNER, Lane::System, cards());
        self.homes.push(Enrolled {
            routes: Routes::to(home.clone(), places),
            home,
            drawn: None,
            redrawn: 0,
            has: None,
            brought_by: None,
            name: name.to_owned(),
            note: None,
            confirms: None,
            channel: Channel::new(known, self.draw.clone()),
            sync,
            nth: self.last,
            sockets: [0; 2],
            ticket: 0,
            session: None,
            epoch: 0,
            draft: None,
            place: None,
            is_led: false,
            news: News::default(),
            errands: BTreeMap::new(),
            owed: Vec::new(),
            over: BTreeMap::new(),
            wait: Retry::default(),
            due: None,
            silence: None,
        });
        Ok(())
    }

    /// Does something with a home's connection, and everything that follows.
    fn with(
        &mut self,
        home: &Home,
        now: Now,
        then: impl FnOnce(&mut Sync) -> Vec<sync::Out>,
    ) -> Vec<Act> {
        let Some(at) = self.at(home) else {
            return Vec::new();
        };
        let out = then(&mut self.homes[at].sync);
        let mut acts = Vec::new();
        self.synced(home, out, now, &mut acts);
        self.follow_rows(now, &mut acts);
        self.tell(&mut acts);
        acts
    }

    /// The network, or the app, is back: what failed is tried again.
    pub fn wake(&mut self, now: Now) -> Vec<Act> {
        let mut acts = self.system_disturbed(now);
        acts.extend(self.on_surface(now, |surface| surface.wake(now.steady)));
        if let Main::Waiting { home, .. } = &self.main
            && self.tries.wakes(now.steady)
        {
            let home = home.clone();
            self.create(home, now, &mut acts);
        }
        for home in self.origins() {
            acts.extend(self.at_the_door(&home, now, |channel, device| {
                channel.wake(device, now.steady)
            }));
            acts.extend(self.with(&home, now, |sync| sync.wake(now.steady)));
        }
        acts
    }

    fn origins(&self) -> Vec<Home> {
        self.homes.iter().map(|it| it.home.clone()).collect()
    }

    /// What a post at the home's HTTP door came to, or none when no answer
    /// came.
    pub fn posted(
        &mut self,
        home: &Home,
        errand: Errand,
        came: Option<Answer>,
        now: Now,
    ) -> Vec<Act> {
        match errand {
            Errand::Call { enrolled, number } => {
                let is_its = self
                    .at(home)
                    .is_some_and(|at| self.homes[at].nth == enrolled);
                if is_its {
                    self.with(home, now, |sync| sync.posted(number, came))
                } else {
                    Vec::new()
                }
            }
            Errand::Piece { generation, piece } => {
                let mut acts = Vec::new();
                let realm = self.realm_of(home);
                if let Some(realm) = realm.filter(|it| it.generation == generation) {
                    let came = realm.broker.piece(piece, came, now.steady);
                    realm.brokered(came, &mut acts);
                }
                acts
            }
        }
    }

    // ----- What a connection brings.

    fn synced(&mut self, home: &Home, out: Vec<sync::Out>, now: Now, acts: &mut Vec<Act>) {
        // A session says that it is over before it says what it leaves
        // unanswered. So the application is told of each call as that is said,
        // and of all else it has open once all of it was.
        let is_over = |it: &sync::Out| matches!(it, sync::Out::SessionChanged | sync::Out::Revoked);
        let ends = out.iter().any(is_over);
        for out in out {
            self.synced_one(home, out, now, acts);
        }
        if ends && let Some(realm) = self.realm_of(home) {
            let over = realm.bridge.over();
            realm.says(over, acts);
        }
    }

    fn synced_one(&mut self, home: &Home, out: sync::Out, now: Now, acts: &mut Vec<Act>) {
        let Some(at) = self.at(home) else {
            return;
        };
        let enrolled = &mut self.homes[at];
        let mut net = |net| {
            let home = home.clone();
            acts.push(Act::Net { home, net });
        };
        match out {
            sync::Out::Dial => net(enrolled.dials(Line::Sync, &mut self.last)),
            sync::Out::Send(text) => net(enrolled.sends(Line::Sync, text)),
            sync::Out::Close => net(enrolled.closes(Line::Sync)),
            sync::Out::Post { number, call } => net(Net::Post(Post {
                errand: Errand::Call {
                    enrolled: enrolled.nth,
                    number,
                },
                op: call.op,
                args: call.args,
                idem: Some(call.idem),
                confirmation: call.confirmation,
            })),
            sync::Out::GiveUp { number } => net(Net::Abort(Errand::Call {
                enrolled: enrolled.nth,
                number,
            })),
            sync::Out::State(state) => {
                let live = state == State::Live;
                if !live {
                    self.homes[at].line_fell();
                }
                if let Some(realm) = self.realm_of(home).filter(|_| !live) {
                    let over = realm.broker.disconnected();
                    realm.brokered(over, acts);
                }
                self.reaches(home, live, now, acts);
            }
            sync::Out::Answer { to, answer } => self.answered(home, to, answer, now, acts),
            sync::Out::Unanswered {
                to,
                call,
                may_be_done,
                once,
            } => self.outlasts(at, to, call, (may_be_done, once), acts),
            sync::Out::Item { to, seq, data } => self.item(home, to, (seq, &data), now, acts),
            sync::Out::End { to, reason } => self.ended(home, to, &reason, now, acts),
            // It is told with the home, once everything has ended.
            sync::Out::Activation(_) => {}
            sync::Out::SessionChanged => self.session_over(home, true, now, acts),
            sync::Out::Agreed => self.agreed(home, now, acts),
            sync::Out::Mismatch(older) => {
                if let Some(realm) = self.realm_of(home) {
                    realm.bridge.shut(Fault::CatalogMismatch);
                }
                self.mismatched(home, older, now, acts);
            }
            // The device asks for another over its channel.
            sync::Out::Revoked => {
                self.session_over(home, true, now, acts);
                self.homes[at].channel.session_over(now.steady);
            }
        }
    }

    /// The two agree. A session that is not the one before is the home's
    /// next epoch, and only now is anything of the application's taken.
    fn agreed(&mut self, home: &Home, now: Now, acts: &mut Vec<Act>) {
        let Some(at) = self.at(home) else {
            return;
        };
        let enrolled = &mut self.homes[at];
        enrolled.note = None;
        let begins = enrolled.session != enrolled.sync.session();
        if begins {
            enrolled.session = enrolled.sync.session();
            enrolled.epoch += 1;
        }
        let epoch = enrolled.epoch;
        if let Some(realm) = self.realm_of(home) {
            if begins {
                let over = realm.bridge.raise(epoch);
                realm.says(over, acts);
                realm.saving = None;
            }
            realm.bridge.enable();
            let asked = realm.broker.connected(now.steady);
            realm.brokered(asked, acts);
        }
        if begins {
            self.homes[at].wait.reset();
            self.goes_on(home, now, acts);
            self.follows_news(home, now, acts);
        }
    }

    /// The home's session is over, `again` where another follows it: what it
    /// asked closes, and nothing more is taken under its epoch. What waited in
    /// it is answered once the session has said what it leaves unanswered
    /// (`synced`).
    fn session_over(&mut self, home: &Home, again: bool, now: Now, acts: &mut Vec<Act>) {
        if let Some(at) = self.at(home) {
            self.homes[at].session_over();
        }
        self.grants.over(home);
        let is_begun = |open: &mut Open| open.provider.is_some();
        let is_unfinished = again && self.forms_of(home).any(is_begun);
        let closed = self.surface.over(home, again, now.steady);
        self.surfaced(closed, now, acts);
        self.asked_no_more(home, acts);
        // The provider's page that one led to comes back to no grant.
        if is_unfinished {
            self.notes(home, Notice::NotFinished, now, acts);
        }
        if let Some(realm) = self.realm_of(home) {
            realm.bridge.shut(Fault::EpochOver);
            realm.calls.clear();
            realm.covers.clear();
            realm.reads.clear();
            realm.saving = None;
            // Its application says so again in the next session.
            realm.marks(false, acts);
        }
    }

    fn forms_of(&mut self, home: &Home) -> impl Iterator<Item = &mut Open> {
        self.opened
            .values_mut()
            .filter_map(move |opened| match opened {
                Opened::Form(open) if open.home == *home => Some(open),
                Opened::Form(_)
                | Opened::Homes
                | Opened::Own
                | Opened::Question { .. }
                | Opened::Update
                | Opened::Stays => None,
            })
    }

    /// The forms of `home` that stand yet, with its session over, say how
    /// something ended. Whoever had asked for one hears that it is over, and none
    /// follows anything.
    fn asked_no_more(&mut self, home: &Home, acts: &mut Vec<Act>) {
        let mut asked = Vec::new();
        for open in self.forms_of(home) {
            open.follows = None;
            asked.extend(open.asker.take().map(|asker| (asker, open.ends())));
        }
        for (asker, end) in asked {
            self.reply(asker, &Reply::Form(end), acts);
        }
    }

    fn item(
        &mut self,
        home: &Home,
        to: Owner,
        (seq, data): (u64, &Raw),
        now: Now,
        acts: &mut Vec<Act>,
    ) {
        match to {
            Owner::App(id) => {
                if let Some(realm) = self.realm_of(home) {
                    if let Some(thread) = realm.covers.get(&id) {
                        realm.broker.covered(id, *thread);
                    }
                    let item = realm.bridge.item(id, seq, data);
                    realm.says(item, acts);
                }
            }
            CHANGES_OWNER => self.news(home, data, now, acts),
            LAST_OWNER => self.took_last(home, Some((seq, data)), now, acts),
            Owner::Host(page) if to != CARDS_OWNER => {
                self.tells(self.surface.changes(page, false), acts);
                let out = self.at(home).map(|at| self.homes[at].sync.credit(to, 1));
                self.synced(home, out.unwrap_or_default(), now, acts);
            }
            // One that is no card is none that can be shown.
            Owner::Host(_) => {
                let (Some(at), Ok(card)) = (self.at(home), Card::read(&data.value())) else {
                    return;
                };
                let Some(place) = self.place(at) else {
                    return;
                };
                let (id, state, verdict) = (card.id, card.state, card.verdict);
                let title = card.title.clone();
                let shown = self.surface.card(place, card, now.steady);
                self.surfaced(shown, now, acts);
                if verdict == Some(Verdict::AllowAlways) {
                    self.allowed_for_good(home, acts);
                }
                match state {
                    CardState::Open | CardState::Left => {}
                    CardState::Settled | CardState::Expired | CardState::Withdrawn => {
                        self.card_over(home, id, (verdict, title), now, acts);
                    }
                }
            }
        }
    }

    /// Has what stands for their person at `home` read again what they always
    /// allow: that changed by a card's answer, on whichever of their screens,
    /// and no stream of the home's tells of it.
    fn allowed_for_good(&self, home: &Home, acts: &mut Vec<Act>) {
        let pages = self.opened.iter().filter(|(_, it)| match it {
            Opened::Form(open) => open.follows.is_some() && open.home == *home,
            Opened::Homes
            | Opened::Own
            | Opened::Question { .. }
            | Opened::Update
            | Opened::Stays => false,
        });
        for (page, _) in pages {
            self.tells(self.surface.changes(*page, false), acts);
        }
    }

    fn ended(&mut self, home: &Home, to: Owner, reason: &str, now: Now, acts: &mut Vec<Act>) {
        match to {
            Owner::App(id) => {
                if let Some(realm) = self.realm_of(home) {
                    realm.covers.remove(&id);
                    realm.reads.remove(&id);
                    let over = realm.broker.uncovered(id);
                    realm.brokered(over, acts);
                    let end = realm.bridge.end(id, reason);
                    realm.says(end, acts);
                }
            }
            CHANGES_OWNER => self.news_ended(home, reason, now, acts),
            LAST_OWNER => self.took_last(home, None, now, acts),
            // What a form follows began again, or it hears no more of it.
            Owner::Host(page) if to != CARDS_OWNER => {
                let anew = matches!(reason, sync::GAP | sync::ACTIVATION_CHANGED);
                let followed = match self.opened.get(&page) {
                    Some(Opened::Form(open)) => open.follows,
                    Some(
                        Opened::Homes
                        | Opened::Own
                        | Opened::Question { .. }
                        | Opened::Update
                        | Opened::Stays,
                    )
                    | None => None,
                };
                if let Some(stream) = followed.filter(|_| anew) {
                    self.follow(home, page, stream, now, acts);
                }
                self.tells(self.surface.changes(page, !anew), acts);
            }
            // The cards are read for as long as the home is here, and again
            // from the start: what is presented already stays.
            Owner::Host(_) => {
                if let Some(at) = self.at(home) {
                    let out = self.homes[at].sync.sub(CARDS_OWNER, Lane::System, cards());
                    self.synced(home, out, now, acts);
                }
            }
        }
    }

    fn answered(&mut self, home: &Home, to: Owner, answer: Answer, now: Now, acts: &mut Vec<Act>) {
        match to {
            Owner::Host(number) => {
                let Some(at) = self.at(home) else {
                    return;
                };
                if let Some((errand, call)) = self.homes[at].errands.remove(&number) {
                    self.ran(home, errand, call, answer, now, acts);
                }
            }
            Owner::App(id) => {
                let Some(call) = self.realm_of(home).and_then(|it| it.calls.remove(&id)) else {
                    return;
                };
                match answer {
                    Err(refusal) if refusal.card().is_some() => {
                        self.hold(home, By::App(id).into(), call, refusal, now, acts);
                    }
                    answer => self.told_app(home, id, &call, &answer, acts),
                }
            }
        }
    }

    /// Tells the application what its call `id` came to.
    fn told_app(
        &mut self,
        home: &Home,
        id: u64,
        call: &Call,
        answer: &Answer,
        acts: &mut Vec<Act>,
    ) {
        let Some(realm) = self.realm_of(home) else {
            return;
        };
        let over = match answer {
            Ok(answer) => realm.seats(call, answer),
            Err(refusal) => {
                let is_none = matches!(refusal.class(), Class::Forbidden | Class::NotFound);
                let thread = thread_of(&call.args).filter(|_| is_none);
                thread.map_or_else(Vec::new, |thread| realm.broker.ended(thread))
            }
        };
        realm.brokered(over, acts);
        let ret = realm.bridge.answer(id, answer);
        realm.says(ret, acts);
    }

    // ----- Calls that are kept.
    //
    // One that waits for its card, or was on its way as its session or its page
    // ended, is kept with its home until the home has said what became of it,
    // or until its person signs out, takes the home away or is put out. As each
    // session begins it is made again at once, under its own key and naming the
    // card it had. A card and a key are of a person and of the very call, and of
    // no session: so the home does it once, whoever signed for it and wherever,
    // or answers with the card that waits for it now. An answer that is trouble
    // of the home's own, or that it is still at it, says nothing of the call
    // (`GateRejection::says_nothing`), and it is asked again after a while.

    /// The session ended before `call` was answered: it is kept, unless it only
    /// reads or is the application's and signed for by nobody. Of those the
    /// application is told: that the session is over where the call never
    /// left, whatever kind it is, since nothing of it was done.
    fn outlasts(
        &mut self,
        at: usize,
        to: Owner,
        call: Call,
        (may_be_done, once): (bool, bool),
        acts: &mut Vec<Act>,
    ) {
        let operation = self.catalog.operation(&call.op);
        let is_signed = operation.is_some_and(|it| it.signed);
        if let Owner::App(id) = to
            && !is_signed
        {
            let home = self.homes[at].home.clone();
            // One that was on its way is told with all else that is open, as
            // the session ends: nobody knows what became of it.
            if !may_be_done && let Some(realm) = self.realm_of(&home) {
                realm.calls.remove(&id);
                let told = realm.bridge.refuse(id, Fault::EpochOver);
                realm.says(told, acts);
            }
            return;
        }
        let enrolled = &mut self.homes[at];
        let mut of: Of = match to {
            // What is signed for may have raised a card: the application is
            // told that nobody knows what became of it, and goes by that.
            Owner::App(_) => By::Past.into(),
            Owner::Host(number) => match enrolled.errands.remove(&number) {
                Some((Errands::Again(of), _)) => Of {
                    by: of.by.after(),
                    page: None,
                    ..of
                },
                Some((Errands::Form { form, .. }, _)) if operation.is_some_and(|it| !it.reads) => {
                    By::Form(form).into()
                }
                // What a signature is for is kept already, and is made whether or
                // not the home has that.
                Some(_) | None => return,
            },
        };
        of.may_be_done |= may_be_done;
        let turn = if may_be_done && once {
            Turn::Lost
        } else {
            Turn::Again
        };
        enrolled.owed.push(Owed { of, call, turn });
    }

    /// The document of `page` is gone, whoever ended it. A call that its form
    /// has under way and that changes something is kept as well: the first is
    /// the one whose page this is from now on. Answers whether there is one.
    /// What only reads is nobody's.
    fn outlasts_page(&mut self, page: u64) -> bool {
        // One that says how something ended stands as it is.
        let is_free = !self.surface.says_an_end(page);
        let mut its = is_free.then_some(page);
        let errands = self.homes.iter_mut().flat_map(|it| it.errands.values_mut());
        for (errand, call) in errands {
            if let Errands::Form { asked, form } = *errand
                && asked.page == page
                && form.operation(&call.op).is_some_and(|it| !it.reads)
            {
                *errand = Errands::Again(Of {
                    page: its.take(),
                    ..By::Form(form).into()
                });
            }
        }
        is_free && its.is_none()
    }

    /// Makes again what is owed at `home` and waits for no card, as a session
    /// begins there and whenever it is due.
    fn goes_on(&mut self, home: &Home, now: Now, acts: &mut Vec<Act>) {
        let Some(at) = self.at(home) else {
            return;
        };
        self.homes[at].due = None;
        let its_turn = |it: &mut Owed| !matches!(it.turn, Turn::Card);
        let owed: Vec<Owed> = self.homes[at].owed.extract_if(.., its_turn).collect();
        for Owed { of, call, turn } in owed {
            if matches!(turn, Turn::Lost) {
                let answer = Err(Fault::Uncertain.rejection());
                self.came_to(home, of, call, answer, now, acts);
            } else {
                self.make_again(home, of, call, now, acts);
            }
        }
    }

    /// Has something said that is over at `home`, under its line.
    fn notes(&mut self, home: &Home, notice: Notice, now: Now, acts: &mut Vec<Act>) -> u64 {
        let place = self.at(home).and_then(|at| self.place(at));
        let page = Page::Notice(notice);
        let (number, shown) = self.surface.queue_page(place, page, now.steady);
        self.surfaced(shown, now, acts);
        number
    }

    /// What the card `card` of `home` is for came to `next`, which waits to be
    /// shown: it takes the place of what stands for it, where something does.
    fn comes_of(
        &mut self,
        home: &Home,
        card: Option<CardId>,
        next: Next,
        now: Now,
        acts: &mut Vec<Act>,
    ) {
        if let Some(card) = card {
            let shown = self.surface.comes_of(home, card, next, now.steady);
            self.surfaced(shown, now, acts);
        }
    }

    /// Makes a call again as it was. That it is at work is said where its
    /// person signed for it and nobody else is there to say so, once it has
    /// been at it for a moment: most are answered before.
    fn make_again(&mut self, home: &Home, mut of: Of, call: Call, now: Now, acts: &mut Vec<Act>) {
        let state = self.at(home).map(|at| self.homes[at].sync.state());
        let is_signed = matches!(of.by, By::Form(_)) && of.title.is_some();
        let says = is_signed && of.page.is_none() && state == Some(State::Live);
        of.works = says.then_some(now.steady + system::CARRIED_MS);
        self.run(home, Errands::Again(of), call, now, acts);
    }

    /// Says of each call that has been at work for its moment that it is.
    fn says_at_work(&mut self, now: Now, acts: &mut Vec<Act>) {
        let mut due = Vec::new();
        for enrolled in &mut self.homes {
            for (number, (errand, call)) in &mut enrolled.errands {
                if let Errands::Again(of) = errand
                    && let By::Form(form) = of.by
                    && of.works.take_if(|at| now.steady >= *at).is_some()
                {
                    due.push((enrolled.home.clone(), *number, form, call.confirmation));
                }
            }
        }
        for (home, number, form, card) in due {
            let works = Page::Works { later: false };
            let page = self.follow_up(&home, form, works, card, now, acts);
            let errands = self.at(&home).map(|at| &mut self.homes[at].errands);
            if let Some((Errands::Again(of), _)) = errands.and_then(|it| it.get_mut(&number)) {
                of.page = Some(page);
            }
        }
    }

    /// What a call that was made again came to.
    fn came_to(
        &mut self,
        home: &Home,
        mut of: Of,
        call: Call,
        answer: Answer,
        now: Now,
        acts: &mut Vec<Act>,
    ) {
        let Some(at) = self.at(home) else {
            return;
        };
        match answer {
            Err(refusal) if refusal.says_nothing() => {
                return self.asks_later(home, of, call, refusal, now, acts);
            }
            Err(refusal) if refusal.card().is_some() => {
                let (page, was, card) = (of.page, call.confirmation, refusal.card());
                self.hold(home, of, call, refusal, now, acts);
                // It takes the place of the card that was signed for the
                // same, and of the page that said how that stood.
                if let Some(card) = card {
                    self.comes_of(home, was, Next::Card(card), now, acts);
                    if let Some(page) = page {
                        self.gives_place(home, card, page, now, acts);
                    }
                }
                return;
            }
            Ok(_) | Err(_) => {}
        }
        self.homes[at].wait.reset();
        // Its person refused it, here or on another device, and knows. Whoever
        // signed for it here is told as of any other end.
        if let Err(why) = &answer
            && why.refusal().reason == CARD_REFUSED
            && of.title.is_none()
        {
            (of.said, of.may_be_done) = (Some(why.clone()), false);
            return self.is_not_done(home, &of, acts);
        }
        let Of {
            by, page, title, ..
        } = of;
        if answer.is_ok() && !matches!(by, By::App(_)) {
            self.tell_signed(home, acts);
        }
        if let By::Form(form) = by {
            return self.became(home, (form, page), title, (call, answer), now, acts);
        }
        if let Some(page) = page {
            self.close_page(page, FormEnd::Done, now, acts);
        }
        // Where else one that is lost has to be shut out is said whoever asked.
        if answer.is_ok() && call.op == REMOVE {
            if let By::App(id) = by {
                self.told_app(home, id, &call, &answer, acts);
            }
            let to = (Form::Security, None);
            return self.became(home, to, title, (call, answer), now, acts);
        }
        match (by, answer, title) {
            (By::App(id), answer, _) => self.told_app(home, id, &call, &answer, acts),
            // Nobody signed for one that has no title.
            (_, Err(refusal), Some(title)) => {
                let page = self.notes(home, Notice::Undone { title, refusal }, now, acts);
                self.comes_of(home, call.confirmation, Next::Page(page), now, acts);
            }
            (_, Ok(_) | Err(_), _) => {}
        }
    }

    /// The home said nothing of what became of a call but `why` it does not say
    /// it now. It is asked again after a while, which grows. Whoever signed for
    /// it is told so on one line, and may let go of it.
    fn asks_later(
        &mut self,
        home: &Home,
        mut of: Of,
        call: Call,
        why: GateRejection,
        now: Now,
        acts: &mut Vec<Act>,
    ) {
        let Some(at) = self.at(home) else {
            return;
        };
        // Its card may wait there still, and is this app's own, unless it is over
        // meanwhile and nobody signed for it.
        if let Some(card) = call.confirmation {
            let is_signed = of.title.is_some();
            if self.homes[at].over.remove(&card).is_some() && !is_signed {
                return self.is_not_done(home, &of, acts);
            }
            let shown = self.surface.own(home, card, of.waits(), now.steady);
            self.surfaced(shown, now, acts);
        }
        let later = why.refusal().reason != STILL_AT_WORK;
        of.may_be_done |= !later;
        of.said = Some(why);
        let works = Page::Works { later };
        of.page = match (of.page, of.by) {
            (Some(page), _) => {
                let shown = self.surface.replace_page(page, works, now.steady);
                self.surfaced(shown, now, acts);
                Some(page)
            }
            (None, _) if of.title.is_none() => None,
            (None, By::Form(form)) => {
                Some(self.follow_up(home, form, works, call.confirmation, now, acts))
            }
            // The application's own page says that it is at work.
            (None, By::App(_)) if !later => None,
            (None, By::App(_) | By::Past) => {
                let (page, shown) = self.surface.queue_page(self.place(at), works, now.steady);
                self.surfaced(shown, now, acts);
                self.comes_of(home, call.confirmation, Next::Page(page), now, acts);
                Some(page)
            }
        };
        let enrolled = &mut self.homes[at];
        let turn = Turn::Again;
        enrolled.owed.push(Owed { of, call, turn });
        if enrolled.due.is_none() {
            let wait = enrolled.wait.grows(&*self.draw, LATER_MS);
            enrolled.due = Some(now.steady + wait);
        }
    }

    /// Whoever signed for the call that `page` is of waits for it no more: it
    /// is not asked again, and one the line has and did not send is not sent. Of
    /// one that may have been done by then they are told that.
    fn lets_go(&mut self, page: u64, now: Now, acts: &mut Vec<Act>) {
        self.close_page(page, FormEnd::Closed, now, acts);
        let is_its = |of: &Of| of.page == Some(page);
        for home in self.origins() {
            let Some(at) = self.at(&home) else {
                continue;
            };
            let enrolled = &mut self.homes[at];
            let owed = enrolled.owed.extract_if(.., |it| is_its(&it.of));
            let mut gone: Vec<Of> = owed.map(|it| it.of).collect();
            let on_the_line = |errand: &Errands| matches!(errand, Errands::Again(of) if is_its(of));
            let numbers = enrolled
                .errands
                .extract_if(.., |_, (it, _)| on_the_line(it));
            for (number, (errand, _)) in numbers {
                if let Errands::Again(mut of) = errand {
                    of.may_be_done |= enrolled.sync.take_back(Owner::Host(number));
                    gone.push(of);
                }
            }
            for of in gone {
                self.is_not_done(&home, &of, acts);
                if let (true, By::Form(_) | By::Past, Some(title)) =
                    (of.may_be_done, of.by, of.title)
                {
                    let refusal = Fault::Uncertain.rejection();
                    self.notes(&home, Notice::Undone { title, refusal }, now, acts);
                }
            }
        }
    }

    /// A call is let go of: the application is told what the home said to its
    /// own last, or that it may have been done, and a form has closed and says
    /// nothing.
    fn is_not_done(&mut self, home: &Home, of: &Of, acts: &mut Vec<Act>) {
        let said = of.said.clone().filter(|_| !of.may_be_done);
        let why = said.unwrap_or_else(|| Fault::Uncertain.rejection());
        if let (By::App(id), Some(realm)) = (of.by, self.realm_of(home)) {
            let ret = realm.bridge.answer(id, &Err(why));
            realm.says(ret, acts);
        }
    }

    // ----- Calls that wait for a card.

    /// Keeps a call until the card is over that `why` names. A second call for
    /// the same card takes the place of the first.
    fn hold(
        &mut self,
        home: &Home,
        of: Of,
        call: Call,
        why: GateRejection,
        now: Now,
        acts: &mut Vec<Act>,
    ) {
        let (Some(at), Some(card)) = (self.at(home), why.card()) else {
            return;
        };
        let shown = self.surface.own(home, card, of.waits(), now.steady);
        let enrolled = &mut self.homes[at];
        enrolled
            .owed
            .retain(|it| it.call.confirmation != Some(card));
        enrolled.owed.push(Owed {
            // The home did nothing for it yet.
            of: Of {
                page: None,
                said: Some(why),
                may_be_done: false,
                ..of
            },
            call: Call {
                confirmation: Some(card),
                ..call
            },
            turn: Turn::Card,
        });
        let over = enrolled.over.remove(&card);
        self.surfaced(shown, now, acts);
        if let Some(end) = over {
            self.card_over(home, card, end, now, acts);
        }
    }

    /// A card is over, with that answer or none. The call that is kept for it is
    /// made again as it was where somebody signed for it: the home does it, says
    /// that it was refused, or asks with another card. Otherwise it is let go of,
    /// and so is one whose person was asked again and let that time pass.
    fn card_over(
        &mut self,
        home: &Home,
        card: CardId,
        (verdict, title): (Option<Verdict>, String),
        now: Now,
        acts: &mut Vec<Act>,
    ) {
        let Some(at) = self.at(home) else {
            return;
        };
        if verdict == Some(Verdict::Sign) {
            for of in self.homes[at].waiting_for(card) {
                of.title = Some(title.clone());
            }
        }
        let mut owed = self.homes[at].owed.iter();
        let Some(nth) = owed.position(|it| it.call.confirmation == Some(card)) else {
            // The call it is for may be on its way, naming it or yet to hear of
            // it.
            let asks = |realm: &mut Realm| !realm.calls.is_empty();
            let asks = self.realm_of(home).is_some_and(asks);
            let enrolled = &mut self.homes[at];
            if asks || !enrolled.errands.is_empty() {
                enrolled.over.insert(card, (verdict, title));
            }
            return;
        };
        let Owed { of, call, turn } = self.homes[at].owed.remove(nth);
        let is_asked = verdict.is_none() && matches!(turn, Turn::Card);
        if of.title.is_some() && !is_asked {
            self.make_again(home, of, call, now, acts);
        } else {
            self.is_not_done(home, &of, acts);
        }
    }

    // ----- Calls of the host's own.

    fn run(&mut self, home: &Home, errand: Errands, call: Call, now: Now, acts: &mut Vec<Act>) {
        let Some(at) = self.at(home) else {
            return;
        };
        self.last += 1;
        let number = self.last;
        let enrolled = &mut self.homes[at];
        enrolled.errands.insert(number, (errand, call.clone()));
        let out = enrolled.sync.call(Owner::Host(number), call);
        self.synced(home, out, now, acts);
    }

    /// A call made for the first time.
    fn fresh(&self, op: &str, args: Raw) -> Call {
        let drawn = b64::encode_url(&self.draw.bytes::<16>());
        Call {
            op: op.to_owned(),
            args,
            idem: IdempotencyKey::parse(&drawn).expect("base64url is of a key's characters"),
            confirmation: None,
        }
    }

    fn settle(&mut self, settle: &Settle, now: Now, acts: &mut Vec<Act>) {
        let is_its = |it: &&mut Enrolled| it.home == settle.home && it.epoch == settle.epoch;
        let Some(enrolled) = self.homes.iter_mut().find(is_its) else {
            return;
        };
        // Whoever signs is told how it ends, whether or not the home ever has
        // that; and whoever refuses knows.
        let is_signed = settle.verdict == Verdict::Sign;
        for of in enrolled.waiting_for(settle.card) {
            of.title = is_signed.then(|| settle.title.clone());
        }
        let verdict = serde_json::to_value(settle.verdict).unwrap_or_default();
        let card = settle.card.to_string();
        let mut args = object([
            ("card", card.as_str().into()),
            ("revision", settle.revision.into()),
            ("verdict", verdict.as_str().unwrap_or_default().into()),
        ]);
        if let (Value::Object(members), Some(signed)) = (&mut args, &settle.signed) {
            members.insert("signed".to_owned(), signed.as_str().into());
        }
        let errand = Errands::Settle {
            card: settle.card,
            verdict: settle.verdict,
            title: settle.title.clone(),
        };
        let call = self.fresh(SETTLE, Raw::of(&args));
        self.run(&settle.home, errand, call, now, acts);
    }

    /// What a call of the host's own came to.
    fn ran(
        &mut self,
        home: &Home,
        errand: Errands,
        call: Call,
        answer: Answer,
        now: Now,
        acts: &mut Vec<Act>,
    ) {
        match errand {
            Errands::Settle {
                card,
                verdict,
                title,
            } => {
                let done = answer.is_ok();
                let came = answer.map(|_| ());
                let shown = self.surface.settled(home, card, came, now.steady);
                self.surfaced(shown, now, acts);
                if done {
                    self.card_over(home, card, (Some(verdict), title), now, acts);
                }
            }
            Errands::Form { asked, form } => {
                let answer = match answer {
                    // The form has ended: its card is asked next.
                    Err(refusal) if refusal.card().is_some() => {
                        let card = refusal.card();
                        self.hold(home, By::Form(form).into(), call, refusal, now, acts);
                        return match card {
                            Some(card) => self.gives_place(home, card, asked.page, now, acts),
                            None => self.close_page(asked.page, FormEnd::Signing, now, acts),
                        };
                    }
                    answer => answer,
                };
                let writes = form.operation(&call.op).filter(|it| !it.reads);
                if let (Ok(ok), Some(operation)) = (&answer, writes) {
                    if let Some(Opened::Form(open)) = self.opened.get_mut(&asked.page) {
                        open.changed = true;
                    }
                    self.tell_signed(home, acts);
                    if is_said_once(operation) {
                        let done = Done {
                            op: call.op,
                            args: call.args,
                            title: None,
                            came: Came::Ok { ok: ok.clone() },
                        };
                        let came = self.form_page(form, None, Some(done));
                        self.surface.becomes(asked.page, came);
                    }
                }
                self.told(asked, answer, acts);
            }
            Errands::Piece(asker) => self.took_piece(home, asker, answer, now, acts),
            Errands::Unread => self.took_unread(home, answer, now, acts),
            Errands::Named(person) => self.took_name(home, person, &answer, now, acts),
            Errands::Again(of) => {
                // One that asks for another card has that take the place of
                // the one that stands for it.
                let asks = matches!(&answer, Err(refusal) if refusal.card().is_some());
                let card = call.confirmation.filter(|_| !asks);
                self.came_to(home, of, call, answer, now, acts);
                // Whatever says what it came to waits to be shown by now, and
                // takes the place of the card that stood for it.
                if let Some(card) = card {
                    let shown = self.surface.stands_no_more(home, card, now.steady);
                    self.surfaced(shown, now, acts);
                }
            }
        }
    }

    // ----- CYFR's own forms.

    fn form_page(&self, form: Form, of: Option<form::Of>, done: Option<Done>) -> Page {
        Page::Form(Box::new(form::Shown {
            form,
            accounts: self.sign_in.accounts(),
            of,
            done,
        }))
    }

    /// Has a page presented that says how a form's call stands which was
    /// signed for by the card `card`, and answers its number. It takes the
    /// place of that card where it stands for this.
    fn follow_up(
        &mut self,
        home: &Home,
        form: Form,
        page: Page,
        card: Option<CardId>,
        now: Now,
        acts: &mut Vec<Act>,
    ) -> u64 {
        let place = self.at(home).and_then(|at| self.place(at));
        let (number, shown) = self.surface.queue_page(place, page, now.steady);
        let open = Opened::Form(Open::of(home, None, form));
        self.opened.insert(number, open);
        self.surfaced(shown, now, acts);
        self.comes_of(home, card, Next::Page(number), now, acts);
        number
    }

    /// Says what a form's call came to that its person signed for, in the
    /// place of the page that says it is at work, where that stands still.
    fn became(
        &mut self,
        home: &Home,
        (form, page): (Form, Option<u64>),
        title: Option<String>,
        (call, answer): (Call, Answer),
        now: Now,
        acts: &mut Vec<Act>,
    ) {
        let (provider, answer) = match answer {
            Ok(ok) if call.op == AUTHORIZE => match self.authorizing(home, &ok, now) {
                Some(address) => (Some(address), Ok(ok)),
                None => (None, Err(sync::frame::unreadable())),
            },
            other => (None, other),
        };
        let changed = answer.is_ok();
        // No form is opened for what has no words.
        let stands = page.filter(|page| self.opened.contains_key(page));
        let operation = self.catalog.operation(&call.op);
        if stands.is_none() && changed && operation.is_some_and(is_unsaid) {
            return;
        }
        let card = call.confirmation;
        let done = Done {
            op: call.op,
            args: call.args,
            title,
            came: Came::from(answer),
        };
        let came = self.form_page(form, None, Some(done));
        let number = match stands {
            Some(page) => {
                let shown = self.surface.replace_page(page, came, now.steady);
                self.surfaced(shown, now, acts);
                page
            }
            None => self.follow_up(home, form, came, card, now, acts),
        };
        if let Some(Opened::Form(open)) = self.opened.get_mut(&number) {
            open.provider = provider;
            open.changed |= changed;
        }
    }

    /// Reads what the form of `page` follows, from its start.
    fn follow(&mut self, home: &Home, page: u64, stream: &str, now: Now, acts: &mut Vec<Act>) {
        let Some(at) = self.at(home) else {
            return;
        };
        let lane = self.catalog.stream(stream).map_or(Lane::Bulk, |it| it.lane);
        let reading = Reading {
            stream: stream.to_owned(),
            args: Raw::of(&object([])),
            cursor: None,
            credit: FOLLOWED,
        };
        let out = self.homes[at].sync.sub(Owner::Host(page), lane, reading);
        self.synced(home, out, now, acts);
    }

    /// Whether the home is reached now: a form that follows something of it is
    /// told. That something is at work there is not said while it is not, and
    /// how that ended is once it is known.
    fn reaches(&mut self, home: &Home, is: bool, now: Now, acts: &mut Vec<Act>) {
        let shown = self.surface.reaches(home, is, now.steady);
        self.surfaced(shown, now, acts);
        for (number, opened) in &self.opened {
            if let Opened::Form(open) = opened
                && open.home == *home
                && open.follows.is_some()
            {
                self.tells(self.surface.changes(*number, !is), acts);
            }
        }
        let Some(at) = self.at(home).filter(|_| !is) else {
            return;
        };
        let at_work = |(errand, _): &mut (Errands, Call)| match errand {
            Errands::Again(of) => {
                of.works = None;
                of.page.take()
            }
            Errands::Settle { .. }
            | Errands::Form { .. }
            | Errands::Piece(_)
            | Errands::Unread
            | Errands::Named(_) => None,
        };
        let errands = self.homes[at].errands.values_mut();
        let pages: Vec<u64> = errands.filter_map(at_work).collect();
        for page in pages {
            self.close_page(page, FormEnd::Closed, now, acts);
        }
    }

    /// Has the application read again what it had read of its home: something
    /// was changed there by its person, and not by it.
    fn tell_signed(&mut self, home: &Home, acts: &mut Vec<Act>) {
        let Some(at) = self.at(home) else {
            return;
        };
        let state = self.state_of(at);
        let says = says(&self.homes[at], state);
        let Main::Shown(realm) = &self.main else {
            return;
        };
        if realm.home == *home {
            let signed = Beside {
                signed: true,
                ..Beside::default()
            };
            realm.says([realm.bridge.home(&says, signed)], acts);
        }
    }

    /// Takes a page or a question off the list of what is open, with whatever
    /// it followed.
    fn unopen(&mut self, number: u64, now: Now, acts: &mut Vec<Act>) -> Option<Opened> {
        self.stays_by(number, acts);
        self.outlasts_page(number);
        let opened = self.opened.remove(&number)?;
        self.is_named &= !matches!(opened, Opened::Homes);
        if let Opened::Form(open) = &opened
            && let Some(at) = self.at(&open.home)
        {
            let out = self.homes[at].sync.unsub(Owner::Host(number));
            self.synced(&open.home, out, now, acts);
        }
        Some(opened)
    }

    /// The page closes, and whoever asked for it is told how it ended.
    fn close_page(&mut self, page: u64, end: FormEnd, now: Now, acts: &mut Vec<Act>) {
        self.ends_page(page, end, now, acts);
        let closed = self.surface.close(page, now.steady);
        self.surfaced(closed, now, acts);
    }

    /// The page has ended for the card `card` of `home`, which is asked in
    /// its place: whoever asked for the page is told so, and it stands until
    /// that card is here.
    fn gives_place(&mut self, home: &Home, card: CardId, page: u64, now: Now, acts: &mut Vec<Act>) {
        self.ends_page(page, FormEnd::Signing, now, acts);
        let closed = self.surface.yields(page, home, card, now.steady);
        self.surfaced(closed, now, acts);
    }

    /// The page is open no more, and whoever asked for it is told how it
    /// ended.
    fn ends_page(&mut self, page: u64, end: FormEnd, now: Now, acts: &mut Vec<Act>) {
        let opened = self.unopen(page, now, acts);
        if let Some(asker) = opened.and_then(|it| it.asker()) {
            self.reply(asker, &Reply::Form(end), acts);
        }
    }

    // ----- The system surface.

    /// Tells the system document. One that is told of its end as it goes
    /// hears nothing.
    fn tells(&self, told: Option<ToSystem>, acts: &mut Vec<Act>) {
        let instance = self.surface.instance();
        acts.extend(
            told.zip(instance)
                .map(|(told, instance)| Act::ToSystem { instance, told }),
        );
    }

    /// Each card that comes to ask calls its person once, also behind another,
    /// and so does a page while no card asks. Before the window it is shown in
    /// is made: where that waits for them, it is by this that they hear of it.
    fn calls(&mut self, now: Now, acts: &mut Vec<Act>) {
        let (cards, pages) = (self.surface.cards(), self.surface.pages());
        let (had_cards, had_pages) = std::mem::replace(&mut self.waited, (cards, pages));
        let was = self.called;
        self.called = match was {
            _ if cards > 0 => Some(Calls::Card),
            _ if pages == 0 => self.came,
            Some(Calls::SignedOut) => was,
            _ => Some(Calls::Word),
        };
        let is_another = match self.called {
            Some(Calls::Card) => cards > had_cards,
            Some(Calls::Word) => pages > had_pages,
            Some(Calls::SignedOut | Calls::SignedIn | Calls::LetIn) | None => false,
        };
        if is_another || self.called != was || self.calls_later {
            self.calls_for(was, now, acts);
        }
        self.counts(acts);
    }

    fn surfaced(&mut self, done: Vec<system::Act>, now: Now, acts: &mut Vec<Act>) {
        self.calls(now, acts);
        for act in done {
            match act {
                system::Act::Create(instance) => acts.push(Act::CreateSystem { instance }),
                system::Act::Destroy(instance) => acts.push(Act::DestroySystem { instance }),
                system::Act::Unmade => acts.push(Act::Unmade { webview: SYSTEM }),
                system::Act::Tell(told) => self.tells(Some(told), acts),
                // It is told with how many cards wait, once all is done.
                system::Act::Open(_) => {}
                system::Act::Settle(settle) => self.settle(&settle, now, acts),
                system::Act::Prompt(face) => acts.push(Act::Prompt(face)),
                system::Act::EndPrompt(number) => acts.push(Act::EndPrompt(number)),
                system::Act::Submitted { number, submit } => {
                    self.submitted(number, submit, now, acts);
                }
                system::Act::Begins => self.lets_go_of_press(now, acts),
                system::Act::Call { asked, op, args } => {
                    self.called(asked, (&op, args), now, acts);
                }
                system::Act::Looks { asked, name } => self.looks_for_a_name(asked, &name, acts),
                system::Act::Copy { asked, text } => {
                    let asker = Asker::Form(asked);
                    acts.push(Act::Copy { asker, text });
                }
                system::Act::Visit { asked } => {
                    let page = match self.opened.get(&asked.page) {
                        Some(Opened::Form(open)) => open.provider.clone(),
                        Some(
                            Opened::Homes
                            | Opened::Own
                            | Opened::Question { .. }
                            | Opened::Update
                            | Opened::Stays,
                        )
                        | None => None,
                    };
                    let asker = Asker::Form(asked);
                    match page {
                        Some(page) => acts.push(Act::Provider { asker, page }),
                        None => self.refuse(asker, Fault::Malformed, acts),
                    }
                }
                system::Act::SignOut { asked } => {
                    self.close_page(asked.page, FormEnd::Done, now, acts);
                    // What was said beside that page is asked in its place.
                    self.leaving = None;
                    acts.extend(self.asks_to_sign_out(now));
                }
                system::Act::Remove { home, device } => {
                    let args = Raw::of(&object([("device", device.as_str().into())]));
                    let call = self.fresh(REMOVE, args);
                    // As one that the Security page made and is gone: its card
                    // comes next, and how it ends is said.
                    let of = By::Form(Form::Security).into();
                    self.run(&home, Errands::Again(of), call, now, acts);
                }
                system::Act::Answered { number, yes } => {
                    if let Some(Opened::Question { asker, link }) = self.opened.remove(&number) {
                        let saves = self.saving(asker).and_then(|it| it.name());
                        match (yes, link, saves.map(str::to_owned)) {
                            (true, Some(page), _) => acts.push(Act::Browse { asker, page }),
                            (true, None, Some(name)) => {
                                self.chooses(asker, true);
                                acts.push(Act::Save { asker, name });
                            }
                            (_, _, _) => self.reply(asker, &Reply::Cancelled, acts),
                        }
                    }
                }
                system::Act::Anew { number } => {
                    if self.outlasts_page(number) {
                        let works = Page::Works { later: false };
                        let shown = self.surface.replace_page(number, works, now.steady);
                        self.surfaced(shown, now, acts);
                    }
                }
                system::Act::Closed { number } => {
                    // Whoever is in their browser for that home is waited for, and
                    // the page comes back with them.
                    let goes_on = self.is_first_under_way();
                    if !goes_on {
                        self.adds_no_more(number, now, acts);
                    }
                    let Some(opened) = self.unopen(number, now, acts) else {
                        continue;
                    };
                    let reply = match &opened {
                        Opened::Homes | Opened::Own => {
                            self.dismissed = true;
                            // What was offered goes with the page it is sent
                            // from, or that stood before it, and with no other.
                            let signs_in = self.sign_in_page == Some(number);
                            if signs_in {
                                self.sign_in_page = None;
                            }
                            if signs_in || matches!(opened, Opened::Homes) {
                                self.offered = None;
                            }
                            if matches!(opened, Opened::Homes) && !goes_on {
                                self.comes_first_no_more(now, acts);
                            }
                            continue;
                        }
                        Opened::Update => {
                            self.update_closed(acts);
                            continue;
                        }
                        Opened::Stays => {
                            self.was_told_that_it_stays(now, acts);
                            continue;
                        }
                        Opened::Form(open) => Reply::Form(open.ends()),
                        Opened::Question { .. } => Reply::Cancelled,
                    };
                    if let Some(asker) = opened.asker() {
                        self.reply(asker, &reply, acts);
                    }
                }
            }
        }
        self.presses_while_they_look(now, acts);
        self.asks_while_it_is_said(now, acts);
    }

    /// A form calls its home, in the session it was opened in. From a page that
    /// says how something ended it is in the same person's next one there: it
    /// goes with them (`Surface::left`).
    fn called(&mut self, asked: Asked, (op, args): (&str, Raw), now: Now, acts: &mut Vec<Act>) {
        let Some(Opened::Form(open)) = self.opened.get(&asked.page) else {
            return;
        };
        let (home, form) = (open.home.clone(), open.form);
        if form::is_carried(op, &args.value()) {
            self.surface.goes_on(asked.page);
            let call = self.fresh(op, args);
            self.run(&home, Errands::Form { asked, form }, call, now, acts);
        } else {
            self.told(asked, Err(Fault::Malformed.rejection()), acts);
        }
    }

    fn submitted(&mut self, number: u64, submit: Submit, now: Now, acts: &mut Vec<Act>) {
        // Whatever else they do at that page, they go on to.
        if matches!(&submit, Submit::Homes(act) if !matches!(act, HomesAct::Confirm { .. })) {
            self.lets_go_of_press(now, acts);
        }
        match submit {
            Submit::Homes(HomesAct::Show { home }) => {
                self.close_page(number, FormEnd::Done, now, acts);
                self.switch(&home, now, acts);
            }
            Submit::Homes(HomesAct::Rename { home, name }) => {
                acts.extend(self.rename(&home, &name, now));
            }
            Submit::Homes(HomesAct::Remove { home }) => acts.extend(self.remove(&home, now)),
            Submit::Homes(HomesAct::Add { address }) => self.add(number, &address, now, acts),
            Submit::Homes(HomesAct::Browse { home }) => {
                let browsed = self.at(&home).map(|at| self.homes[at].routes.shown());
                acts.extend(browsed.cloned().map(Act::Visit));
                self.show_rows(now, acts);
            }
            Submit::Homes(HomesAct::Confirm { home, in_browser }) => {
                self.presses_confirm(&home, in_browser, now, acts);
            }
            // The system's own window for it comes, or it is open by now:
            // either is told by the device's state, and the list follows it.
            // What was pressed is done, and the list stands.
            Submit::Homes(HomesAct::Unlock) => {
                self.keys.asks_to_open();
                self.show_rows(now, acts);
            }
            Submit::Homes(HomesAct::Stop) => {
                if !self.stops_asking(now, acts) {
                    self.stops_adding(number, now, acts);
                }
            }
            Submit::Homes(HomesAct::Guide) => {
                acts.push(Act::Guide);
                self.show_rows(now, acts);
            }
            Submit::Homes(HomesAct::SignIn) => {
                self.comes_first_no_more(now, acts);
                let begun = self.sign_in.start(&*self.draw, now.wall);
                self.signed(begun, now, acts);
                self.close_page(number, FormEnd::Done, now, acts);
            }
            Submit::Homes(HomesAct::AddComputer) => self.adds_computer(now, acts),
            Submit::Homes(HomesAct::Phone) => self.signs_elsewhere(now, acts),
            Submit::Homes(HomesAct::Lost) => self.recovers(now, acts),
            Submit::Homes(HomesAct::New) => {
                let gave = self.given_first();
                self.comes_first_no_more(now, acts);
                self.makes_account(gave, now, acts);
                self.close_page(number, FormEnd::Done, now, acts);
            }
            Submit::Homes(HomesAct::SignOut) => {
                // The list is there again where they stay.
                self.show_rows(now, acts);
                acts.extend(self.asks_to_sign_out(now));
            }
            Submit::SignIn(act) => self.signs_in(number, act, now, acts),
            Submit::Making(act) => self.made_by(number, act, now, acts),
            Submit::Update => self.update_begins(number, now, acts),
            Submit::LetGo => self.lets_go(number, now, acts),
            Submit::Leave { leaving } => self.leaves(Leaves::Ends(leaving), now, acts),
            Submit::SignOut { removes: false } => self.leaves(Leaves::SignOut, now, acts),
            Submit::SignOut { removes: true } => self.removes(number, acts),
            // Whoever quits there has not taken it that the app goes on.
            Submit::Quit => {
                self.close_page(number, FormEnd::Done, now, acts);
                acts.extend(self.quits(now));
            }
        }
    }

    /// Presents a page of the host's own that nobody asked for, and answers
    /// its number.
    fn present(&mut self, page: Page, now: Now, acts: &mut Vec<Act>) -> u64 {
        let opened = if matches!(page, Page::Homes { .. }) {
            Opened::Homes
        } else {
            Opened::Own
        };
        let (number, shown) = self.surface.queue_page(None, page, now.steady);
        self.presented((number, opened), shown, now, acts);
        number
    }

    fn presented(
        &mut self,
        (page, opened): (u64, Opened),
        shown: Vec<system::Act>,
        now: Now,
        acts: &mut Vec<Act>,
    ) {
        self.opened.insert(page, opened);
        self.dismissed = false;
        self.surfaced(shown, now, acts);
    }

    /// Says something of the host's own that is over, once what is presented
    /// has ended. It is only read.
    pub fn says(&mut self, notice: Notice, now: Now) -> Vec<Act> {
        let mut acts = Vec::new();
        self.present(Page::Notice(notice), now, &mut acts);
        self.tell(&mut acts);
        acts
    }

    /// The same, before the list of the homes or a sign-in that stands there.
    fn says_first(&mut self, notice: Notice, now: Now) -> Vec<Act> {
        let mut acts = Vec::new();
        let page = Page::Notice(notice);
        let (number, shown) = self.surface.tell_page(page, now.steady);
        self.presented((number, Opened::Own), shown, now, &mut acts);
        self.tell(&mut acts);
        acts
    }

    fn on_surface(
        &mut self,
        now: Now,
        then: impl FnOnce(&mut Surface) -> Vec<system::Act>,
    ) -> Vec<Act> {
        let done = then(&mut self.surface);
        let mut acts = Vec::new();
        self.surfaced(done, now, &mut acts);
        self.is_told(now, &mut acts);
        self.tell(&mut acts);
        acts
    }

    /// The system document of `instance` hands over its channel.
    pub fn system_listen(&mut self, instance: u64, now: Now) -> Vec<Act> {
        self.is_about_to_tell(now);
        self.on_surface(now, |surface| surface.listen(instance, now.steady))
    }

    /// A response of that document's, by the command it came by.
    pub fn system_respond(
        &mut self,
        instance: u64,
        command: Command,
        text: Zeroizing<String>,
        now: Now,
    ) -> Vec<Act> {
        if command == Command::SystemClosed && self.is_in_doubt() {
            return Vec::new();
        }
        let done = self.surface.respond(instance, command, text, now.steady);
        let mut acts = Vec::new();
        self.goes_on_beside(&done, &mut acts);
        acts.extend(self.on_surface(now, |_| done));
        acts
    }

    /// The surface of `instance` could not be made.
    pub fn system_failed(&mut self, instance: u64, now: Now) -> Vec<Act> {
        let mut acts = self.on_surface(now, |surface| surface.failed(instance, now.steady));
        self.stay_seen(now, &mut acts);
        acts
    }

    /// The person closes the window of the surface of `instance` itself.
    /// `system_gone` is told next.
    pub fn system_dismissed(&mut self, instance: u64, now: Now) -> Vec<Act> {
        let done = self.surface.dismissed(instance, now.steady);
        let mut acts = Vec::new();
        self.closes_by_window(&done, now, &mut acts);
        acts.extend(self.on_surface(now, |_| done));
        acts
    }

    /// The person is about to close it, and it stays: what they typed in it
    /// goes with it, which its document says first, or they press yet what had
    /// it come. None where it goes.
    pub fn system_leaves(&mut self, instance: u64, now: Now) -> Option<Vec<Act>> {
        if !self.may_close(now) {
            return Some(Vec::new());
        }
        let told = self.surface.leaves(instance, now.steady)?;
        Some(self.on_surface(now, |_| told))
    }

    /// The surface of `instance` is gone: it was to be, or its person closed
    /// it, or it ended by itself, which closes nothing.
    pub fn system_gone(&mut self, instance: u64, now: Now) -> Vec<Act> {
        let mut acts = self.on_surface(now, |surface| surface.gone(instance, now.steady));
        self.stay_seen(now, &mut acts);
        acts
    }

    /// The program is never there with nothing to be seen of it, but where its
    /// person knows that it goes on so. Where the last window went and none is to
    /// come, it ends if its person closed that one, or if none can be made.
    /// Otherwise something was finished, or a sign-in goes on in the browser, and
    /// what comes next is shown.
    fn stay_seen(&mut self, now: Now, acts: &mut Vec<Act>) {
        if self.is_unseen() {
            return;
        }
        let main_is_there = match &self.main {
            Main::Shown(_) | Main::Going { .. } => true,
            Main::Waiting { until, .. } => until.is_some(),
            Main::None => false,
        };
        if main_is_there || self.surface.is_there() {
            return;
        }
        let failed = self.surface.is_unmade();
        let is_in_browser = self.sign_in.is_under_way() || self.is_first_under_way();
        if failed || self.dismissed && !is_in_browser {
            acts.push(Act::Quit { failed });
        } else if self.is_signed_in() {
            acts.extend(self.open_switcher(now));
        } else {
            self.ask_to_sign_in(now, acts);
        }
    }

    /// The window moved, was sized or covered. Which window is in front is told by
    /// `is_come`, `is_left` and `attended`.
    pub fn system_disturbed(&mut self, now: Now) -> Vec<Act> {
        let told = self.surface.disturbed(now.steady);
        self.surface_hears(told)
    }

    /// The surface's document is `told` something, where there is anything to.
    pub(super) fn surface_hears(&self, told: Option<ToSystem>) -> Vec<Act> {
        let mut acts = Vec::new();
        self.tells(told, &mut acts);
        acts
    }

    /// A press on the surface, from a container that sees them.
    pub fn system_input(&mut self, input: system::Input) {
        self.surface.input(input);
    }

    /// What the prompt for a decision came to.
    pub fn decided(
        &mut self,
        number: u64,
        presence: Result<Attended, PresenceError>,
        now: Now,
    ) -> Vec<Act> {
        let done = self
            .surface
            .decided(number, presence, &self.keys, now.steady);
        self.on_surface(now, |_| done)
    }

    /// The device was locked, unlocked, suspended or resumed.
    pub fn device(&mut self, state: DeviceState, now: Now) -> Vec<Act> {
        // It is unlocked only where it still says so.
        self.stands = match state {
            DeviceState::Unlocked => self.keys.state(),
            state => state,
        };
        let mut acts = self.follow_lock(now);
        if self.stands == DeviceState::Unlocked {
            self.sign_in.clears_keys();
            self.tries_key_anew(now, &mut acts);
            acts.extend(self.wake(now));
        } else {
            if self.locks_making() {
                self.follow_step(now, &mut acts);
            }
            // A prompt goes for that, and not for a home that is left for it.
            acts.extend(self.on_surface(now, |surface| surface.undecided(now.steady)));
            // Nobody presses at a device that is locked or asleep, for which the
            // clock stands still.
            self.lets_go_of_press(now, &mut acts);
            self.rest(now, &mut acts);
            self.waits_for_none();
        }
        self.follow_rows(now, &mut acts);
        acts
    }

    /// Tells the surface whether its person can be before the device.
    fn follow_lock(&mut self, now: Now) -> Vec<Act> {
        let is_locked = !self.stands.is_open();
        self.on_surface(now, |surface| surface.locked(is_locked, now.steady))
    }

    // ----- The application.

    /// Shows a home, once the realm of the one before is gone.
    pub fn show(&mut self, home: &Home, now: Now) -> Vec<Act> {
        let mut acts = Vec::new();
        self.switch(home, now, &mut acts);
        self.tell(&mut acts);
        acts
    }

    fn switch(&mut self, home: &Home, now: Now, acts: &mut Vec<Act>) {
        if self.at(home).is_none() || self.shown() == Some(home) {
            return;
        }
        if self.kept.unopened {
            self.keeps(|kept| kept.unopened = false, acts);
            for home in self.origins() {
                acts.extend(self.connect(&home, None, now).unwrap_or_default());
            }
        }
        if self.kept.shown.as_ref() != Some(home) {
            self.keeps(|kept| kept.shown = Some(home.clone()), acts);
        }
        self.leave(Some(home.clone()), now, acts);
    }

    /// Ends the realm there is, and has its WebView destroyed. The next is
    /// made only when that is done. Whoever goes elsewhere did not come to answer
    /// at a home that a notice led them to, however long its page took.
    fn leave(&mut self, next: Option<Home>, now: Now, acts: &mut Vec<Act>) {
        for it in &mut self.homes {
            it.is_led &= next.as_ref() == Some(&it.home);
        }
        match std::mem::replace(&mut self.main, Main::None) {
            Main::None => {
                if let Some(home) = next {
                    self.create(home, now, acts);
                }
            }
            // It is another home's turn, and as many tries.
            Main::Waiting { .. } => {
                self.tries.reset();
                if let Some(home) = next {
                    self.create(home, now, acts);
                }
            }
            Main::Going { generation, .. } => self.main = Main::Going { generation, next },
            Main::Shown(realm) => {
                let generation = realm.generation;
                self.end_realm(*realm, now, acts);
                acts.push(Act::DestroyMain {
                    generation,
                    next: next.clone(),
                });
                self.main = Main::Going { generation, next };
            }
        }
    }

    /// Everything the host has of a generation goes with it.
    fn end_realm(&mut self, realm: Realm, now: Now, acts: &mut Vec<Act>) {
        let Realm {
            generation,
            home,
            broker,
            calls,
            ..
        } = realm;
        self.pieces = broker.last();
        for piece in broker.close() {
            if let assets::Act::Abort { piece } = piece {
                acts.push(Act::Net {
                    home: home.clone(),
                    net: Net::Abort(Errand::Piece { generation, piece }),
                });
            }
        }
        if let Some(at) = self.at(&home) {
            let enrolled = &mut self.homes[at];
            enrolled.page_over();
            let out = enrolled.sync.drop_app();
            self.synced(&home, out, now, acts);
            // What is signed for may have raised a card, which nobody else
            // would act on.
            for call in calls.into_values() {
                if self.catalog.operation(&call.op).is_some_and(|it| it.signed) {
                    self.make_again(&home, By::Past.into(), call, now, acts);
                }
            }
        }
        let is_its = |opened: &Opened| opened.asker().is_some_and(|it| it.is_of(generation));
        let pages: Vec<u64> = self
            .opened
            .iter()
            .filter(|(_, opened)| is_its(opened))
            .map(|(number, _)| *number)
            .collect();
        for number in pages {
            // What says how something ended is its person's to close.
            if self.surface.says_an_end(number)
                && let Some(Opened::Form(open)) = self.opened.get_mut(&number)
            {
                open.asker = None;
                continue;
            }
            self.unopen(number, now, acts);
            let closed = self.surface.withdraw(number, now.steady);
            self.surfaced(closed, now, acts);
        }
    }

    fn create(&mut self, home: Home, now: Now, acts: &mut Vec<Act>) {
        let Some(at) = self.at(&home) else {
            return;
        };
        self.generation += 1;
        self.main = Main::Shown(Box::new(self.page_of(at, 0, now)));
        acts.push(Act::CreateMain {
            generation: self.generation,
            home,
        });
        // What the host is asking stands over this window from now.
        let anew = self.surface.owned_anew(now.steady);
        self.surfaced(anew, now, acts);
    }

    /// The host's side of a page of this generation that was asked nothing
    /// yet, the `load`th after the first.
    fn page_of(&self, at: usize, load: u64, now: Now) -> Realm {
        let enrolled = &self.homes[at];
        let mut realm = Realm {
            generation: self.generation,
            home: enrolled.home.clone(),
            load,
            unread: false,
            bridge: Bridge::new(self.catalog),
            broker: Broker::new(self.room, self.pieces),
            listens: false,
            calls: BTreeMap::new(),
            covers: BTreeMap::new(),
            reads: BTreeMap::new(),
            listed: None,
            told: [String::new(), String::new()],
            saving: None,
            chooses: false,
        };
        realm.bridge.raise(enrolled.epoch);
        if enrolled.sync.state() == State::Mismatch {
            realm.bridge.shut(Fault::CatalogMismatch);
        } else if enrolled.session.is_some() {
            // It agreed in this session: where it is lost just now, what is
            // asked waits for it.
            realm.bridge.enable();
        }
        if enrolled.sync.is_agreed() {
            realm.broker.connected(now.steady);
        }
        realm
    }

    /// The `main` WebView of `generation` is gone, its process and its data
    /// store too. One that ended by itself is made again for its home a little
    /// later, a few times at the most where each ends soon after it began.
    pub fn main_gone(&mut self, generation: u64, now: Now) -> Vec<Act> {
        let mut acts = Vec::new();
        match std::mem::replace(&mut self.main, Main::None) {
            Main::Going {
                generation: going,
                next,
            } if going == generation => {
                if let Some(home) = next {
                    self.create(home, now, &mut acts);
                }
            }
            Main::Shown(realm) if realm.generation == generation => {
                let (home, spoke) = (realm.home.clone(), realm.listens);
                self.end_realm(*realm, now, &mut acts);
                let again = if spoke {
                    self.tries.fell(now.steady)
                } else {
                    self.tries.again(now.steady)
                };
                self.waits(home, again, &mut acts);
            }
            other => self.main = other,
        }
        self.tell(&mut acts);
        self.stay_seen(now, &mut acts);
        acts
    }

    /// The `main` WebView of `generation` could not be made. It is tried
    /// again later, each time after longer, and a few times at the most.
    pub fn main_failed(&mut self, generation: u64, now: Now) -> Vec<Act> {
        let mut acts = Vec::new();
        match std::mem::replace(&mut self.main, Main::None) {
            Main::Shown(realm) if realm.generation == generation => {
                let home = realm.home.clone();
                self.end_realm(*realm, now, &mut acts);
                let again = self.tries.again(now.steady);
                self.waits(home, again, &mut acts);
            }
            // It was to go anyway, and is not there.
            going @ Main::Going { .. } => {
                self.main = going;
                acts.extend(self.main_gone(generation, now));
            }
            other => self.main = other,
        }
        self.stay_seen(now, &mut acts);
        acts
    }

    /// The application of `home` waits to be made again until then, or is given
    /// up. Its person is shown their homes in that case, whatever they closed
    /// before.
    fn waits(&mut self, home: Home, until: Option<Steady>, acts: &mut Vec<Act>) {
        if until.is_none() {
            self.dismissed = false;
            acts.push(Act::Unmade { webview: MAIN });
        }
        self.main = Main::Waiting { home, until };
    }

    /// Whether the application of `home` was given up.
    fn is_given_up(&self, home: &Home) -> bool {
        matches!(&self.main, Main::Waiting { home: its, until: None } if its == home)
    }

    /// The application of `generation` hands over its channel. It is told
    /// its home first, and what its person had not sent. One that does so
    /// again is a page that was loaded anew: what the page before it had
    /// asked for goes with that.
    pub fn bridge_listen(&mut self, generation: u64, now: Now) -> Result<Vec<Act>, Fault> {
        let mut acts = Vec::new();
        let Some(at) = self.shown().and_then(|home| self.at(home)) else {
            return Err(Fault::EpochOver);
        };
        match std::mem::replace(&mut self.main, Main::None) {
            Main::Shown(mut realm) if realm.generation == generation && realm.listens => {
                realm.marks(false, &mut acts);
                let (load, chooses) = (realm.load + 1, realm.chooses);
                self.end_realm(*realm, now, &mut acts);
                let page = self.page_of(at, load, now);
                self.main = Main::Shown(Box::new(Realm { chooses, ..page }));
            }
            main => self.main = main,
        }
        let state = self.state_of(at);
        let Main::Shown(realm) = &mut self.main else {
            return Err(Fault::EpochOver);
        };
        if realm.generation != generation {
            return Err(Fault::EpochOver);
        }
        realm.listens = true;
        let led = std::mem::take(&mut self.homes[at].is_led);
        let enrolled = &self.homes[at];
        let says = says(enrolled, state);
        realm.told[0] = realm.bridge.home(&says, Beside::default()).json;
        let first = Beside {
            draft: enrolled.draft.as_deref(),
            place: enrolled.place.as_ref(),
            led,
            signed: false,
        };
        let first = realm.bridge.home(&says, first);
        realm.says([first], &mut acts);
        self.tell(&mut acts);
        Ok(acts)
    }

    /// A message of the application of `generation`. A fault is the
    /// command's own answer: there is no request to tell it under.
    pub fn bridge_post(
        &mut self,
        generation: u64,
        message: &str,
        now: Now,
    ) -> Result<Vec<Act>, Fault> {
        let mut acts = Vec::new();
        let Some(realm) = self
            .realm_mut()
            .filter(|realm| realm.generation == generation && realm.listens)
        else {
            return Err(Fault::EpochOver);
        };
        let home = realm.home.clone();
        match realm.bridge.receive(message) {
            Ok(Some(said)) => self.said(&home, said, now, &mut acts),
            Ok(None) => {}
            Err(Refused::Request(payload)) => realm.says([payload], &mut acts),
            Err(Refused::Message(fault)) => return Err(fault),
        }
        self.tell(&mut acts);
        Ok(acts)
    }

    fn said(&mut self, home: &Home, said: FromApp, now: Now, acts: &mut Vec<Act>) {
        let (Some(at), Some(realm)) = (self.at(home), self.realm_mut()) else {
            return;
        };
        let (generation, load) = (realm.generation, realm.load);
        let asker = |id| Asker::App {
            generation,
            load,
            id,
        };
        let out = match said {
            FromApp::Op { id, call } => {
                realm.calls.insert(id, call.clone());
                self.homes[at].sync.call(Owner::App(id), call)
            }
            FromApp::Sub { id, lane, reading } => {
                if COVERS.contains(&reading.stream.as_str())
                    && let Some(thread) = thread_of(&reading.args)
                {
                    realm.covers.insert(id, thread);
                }
                if reading.stream == EVENTS
                    && let Some(thread) = thread_of(&reading.args)
                {
                    realm.reads.insert(id, thread);
                }
                self.homes[at].sync.sub(Owner::App(id), lane, reading)
            }
            FromApp::Unsub { id } => {
                realm.covers.remove(&id);
                realm.reads.remove(&id);
                let over = realm.broker.uncovered(id);
                realm.brokered(over, acts);
                self.homes[at].sync.unsub(Owner::App(id))
            }
            FromApp::Credit { id, n } => self.homes[at].sync.credit(Owner::App(id), n),
            FromApp::Asset { id, thread, blob } => {
                let asked = realm.broker.ask(id, thread, blob, now.steady);
                realm.brokered(asked, acts);
                Vec::new()
            }
            FromApp::Cancel { id } => {
                let asker = asker(id);
                let over = realm.broker.cancel(id, now.steady);
                realm.brokered(over, acts);
                self.cancel(asker, now, acts);
                Vec::new()
            }
            FromApp::Draft(draft) => {
                let is_more =
                    !draft.0.is_empty() && self.homes[at].draft.as_ref() != Some(&draft.0);
                self.homes[at].draft = Some(draft.0);
                if is_more {
                    self.writes_on(now, acts);
                }
                Vec::new()
            }
            FromApp::Page(place) => {
                self.homes[at].place = Some(place);
                self.homes[at].is_led = false;
                Vec::new()
            }
            FromApp::Unread(unread) => {
                realm.marks(unread, acts);
                Vec::new()
            }
            FromApp::Host { id, act } => {
                let asker = asker(id);
                self.host(home, asker, act, now, acts);
                Vec::new()
            }
        };
        self.synced(home, out, now, acts);
    }

    fn cancel(&mut self, asker: Asker, now: Now, acts: &mut Vec<Act>) {
        let is_its = |opened: &Opened| opened.asker() == Some(asker);
        let number = self
            .opened
            .iter()
            .find_map(|(number, opened)| is_its(opened).then_some(*number));
        match number {
            Some(number) => {
                let closed = self.surface.withdraw(number, now.steady);
                self.surfaced(closed, now, acts);
            }
            // Whatever is done for it still ends as one nobody asked for.
            None => drop(self.asker_realm(asker)),
        }
    }

    fn host(&mut self, home: &Home, asker: Asker, act: HostAct, now: Now, acts: &mut Vec<Act>) {
        // Nor does anything where its person closed the window and is not back.
        if self.is_unseen() {
            self.refuse(asker, Fault::NotGranted, acts);
            return;
        }
        // Nothing the application asks for opens over what is presented.
        if let Some(open) = self.surface.busy() {
            self.refuse(asker, busy(open), acts);
            return;
        }
        if self.realm().is_some_and(|realm| realm.chooses) {
            self.refuse(asker, Fault::QuestionOpen, acts);
            return;
        }
        match act {
            HostAct::Homes => self.offers(asker, acts),
            // What waits for its person is asked already, or `busy` said so.
            HostAct::Cards => {
                let shown = self.surface.resume(now.steady);
                self.surfaced(shown, now, acts);
                self.reply(asker, &Reply::Shown, acts);
            }
            HostAct::Form(form, of) => {
                let page = self.form_page(form, of, None);
                let open = Open {
                    follows: form.follows(),
                    ..Open::of(home, Some(asker), form)
                };
                self.open(home, page, Opened::Form(open), now, acts);
            }
            HostAct::OpenLink(page) => {
                let facts = vec![Fact {
                    label: "Address".to_owned(),
                    value: page.site().to_owned(),
                    untrusted: true,
                }];
                self.question(home, asker, (Asks::OpenLink, facts), Some(page), now, acts);
            }
            HostAct::Copy(text) => acts.push(Act::Copy { asker, text }),
            HostAct::Download(saved) => self.save(home, asker, saved, now, acts),
            HostAct::Pick { accept, many } => {
                self.chooses(asker, true);
                acts.push(Act::Pick {
                    asker,
                    accept,
                    many,
                });
            }
        }
    }

    /// An entry of the program's menu was pressed. Nothing of it opens over
    /// what is presented, and a page of a home is of the one that is shown. What
    /// it leads to is seen: a Mac has the menu where there is no window too.
    pub fn pressed(&mut self, entry: Entry, now: Now) -> Vec<Act> {
        let mut acts = match entry.opens() {
            true => self.reopens(now),
            false => Vec::new(),
        };
        acts.extend(self.leads_to(entry, now));
        acts
    }

    fn leads_to(&mut self, entry: Entry, now: Now) -> Vec<Act> {
        match entry {
            Entry::Homes => self.open_switcher(now),
            Entry::Cards => self.on_surface(now, |surface| surface.resume(now.steady)),
            Entry::Update => self.asks_update(now),
            Entry::SignOut => self.asks_to_sign_out(now),
            Entry::Tells => self.turns_telling(),
            Entry::Stays => self.turns_staying(),
            Entry::Licences => vec![Act::Licences],
            Entry::Security => {
                let mut acts = Vec::new();
                if let Some(home) = self.shown().cloned() {
                    let form = Form::Security;
                    let page = self.form_page(form, None, None);
                    let open = Open {
                        follows: form.follows(),
                        ..Open::of(&home, None, form)
                    };
                    self.open(&home, page, Opened::Form(open), now, &mut acts);
                    self.tell(&mut acts);
                }
                acts
            }
        }
    }

    /// Opens the switcher from the app's own menu.
    pub fn open_switcher(&mut self, now: Now) -> Vec<Act> {
        self.opens_homes(false, now)
    }

    /// Opens the page of the homes: the list, or what `adds` one.
    fn opens_homes(&mut self, adds: bool, now: Now) -> Vec<Act> {
        let mut acts = Vec::new();
        if self.surface.busy().is_none() {
            self.adds = adds;
            self.present(self.switcher(), now, &mut acts);
            self.tell(&mut acts);
        }
        acts
    }

    /// Has the list of the homes come, where its person cannot go on without it:
    /// at once, or once what is presented has ended. One that is open or waits
    /// already says what is so by now.
    fn lists_homes(&mut self, now: Now, acts: &mut Vec<Act>) {
        if self.switcher_page().is_some() {
            return self.show_rows(now, acts);
        }
        self.adds = false;
        self.present(self.switcher(), now, acts);
        self.tell(acts);
    }

    /// Opens a page of `home` that the application asked for, unless something
    /// is presented already.
    fn open(&mut self, home: &Home, page: Page, opened: Opened, now: Now, acts: &mut Vec<Act>) {
        let Some(place) = self.at(home).and_then(|at| self.place(at)) else {
            return;
        };
        match self.surface.open_page(place, page, now.steady) {
            Ok((number, shown)) => {
                let follows = match &opened {
                    Opened::Form(open) => open.follows,
                    Opened::Homes
                    | Opened::Own
                    | Opened::Question { .. }
                    | Opened::Update
                    | Opened::Stays => None,
                };
                self.opened.insert(number, opened);
                self.surfaced(shown, now, acts);
                if let Some(stream) = follows {
                    self.follow(home, number, stream, now, acts);
                }
            }
            Err(open) => {
                if let Some(asker) = opened.asker() {
                    self.refuse(asker, busy(open), acts);
                }
            }
        }
    }

    // ----- A file, from its home to its person's own disk.

    /// Reads the first piece, which says what the file is called and how
    /// large it is. One is saved at a time.
    fn save(&mut self, home: &Home, asker: Asker, of: Saved, now: Now, acts: &mut Vec<Act>) {
        let Some(realm) = self.realm_mut() else {
            return;
        };
        if realm.saving.is_some() {
            self.refuse(asker, Fault::Busy, acts);
            return;
        }
        realm.saving = Some((asker, Some(Saving::new(of))));
        self.reads(home, asker, now, acts);
    }

    fn saving(&mut self, asker: Asker) -> Option<&mut Saving> {
        let (of, saving) = self.realm_mut()?.saving.as_mut()?;
        saving.as_mut().filter(|_| *of == asker)
    }

    /// Reads the next piece, or hands the file on where it is whole.
    fn reads(&mut self, home: &Home, asker: Asker, now: Now, acts: &mut Vec<Act>) {
        let Some(saving) = self.saving(asker) else {
            return;
        };
        if let Some((op, args)) = saving.next() {
            let call = self.fresh(op, Raw::of(&args));
            self.run(home, Errands::Piece(asker), call, now, acts);
        } else if let Some(realm) = self.realm_mut()
            && let Some(saving) = realm.saving.as_mut().and_then(|(_, it)| it.take())
        {
            let bytes = saving.whole();
            acts.push(Act::Write { asker, bytes });
        }
    }

    /// The person is asked with what the first piece said. The rest is read
    /// once they said where it goes.
    fn took_piece(
        &mut self,
        home: &Home,
        asker: Asker,
        answer: Answer,
        now: Now,
        acts: &mut Vec<Act>,
    ) {
        let Some(saving) = self.saving(asker) else {
            return;
        };
        let is_first = saving.name().is_none();
        let taken = answer.and_then(|piece| saving.take(&piece));
        let facts = saving.facts();
        if let Err(refusal) = taken {
            self.turned_down(asker, refusal, acts);
        } else if is_first && self.realm().is_some_and(|realm| realm.chooses) {
            // One was opened while the piece was on its way.
            self.refuse(asker, Fault::QuestionOpen, acts);
        } else if is_first {
            let asks = (Asks::Download, facts);
            self.question(home, asker, asks, None, now, acts);
        } else {
            self.reads(home, asker, now, acts);
        }
    }

    /// The person said where the file goes.
    pub fn placed(&mut self, asker: Asker, now: Now) -> Vec<Act> {
        let mut acts = Vec::new();
        if let Some(home) = self.home_of(asker) {
            self.reads(&home, asker, now, &mut acts);
        }
        acts
    }

    /// The home of a request that still waits.
    fn home_of(&self, asker: Asker) -> Option<Home> {
        let (realm, Asker::App { id, .. }) = (self.realm()?, asker) else {
            return None;
        };
        let waits = realm.is_asked_by(asker) && realm.bridge.waits(id);
        waits.then(|| realm.home.clone())
    }

    fn question(
        &mut self,
        home: &Home,
        asker: Asker,
        (asks, facts): (Asks, Vec<Fact>),
        link: Option<Address>,
        now: Now,
        acts: &mut Vec<Act>,
    ) {
        let Some(place) = self.at(home).and_then(|at| self.place(at)) else {
            return;
        };
        match self.surface.ask(place, asks, facts, now.steady) {
            Ok((number, shown)) => {
                let opened = Opened::Question { asker, link };
                self.opened.insert(number, opened);
                self.surfaced(shown, now, acts);
            }
            Err(open) => self.refuse(asker, busy(open), acts),
        }
    }

    /// The system's window for files that `asker` had open has closed.
    pub fn chosen(&mut self, asker: Asker) -> Vec<Act> {
        self.chooses(asker, false);
        Vec::new()
    }

    fn chooses(&mut self, asker: Asker, is_open: bool) {
        let realm = self.realm_mut();
        // It is over the window, whichever page has been loaded there since.
        if let Some(realm) = realm.filter(|realm| asker.is_of(realm.generation)) {
            realm.chooses = is_open;
        }
    }

    /// What the host did for a request came to.
    pub fn replied(&mut self, asker: Asker, came: Result<Reply, GateRejection>) -> Vec<Act> {
        let mut acts = Vec::new();
        match came {
            Ok(reply) => self.reply(asker, &reply, &mut acts),
            Err(refusal) => self.turned_down(asker, refusal, &mut acts),
        }
        acts
    }

    fn turned_down(&mut self, asker: Asker, refusal: GateRejection, acts: &mut Vec<Act>) {
        match asker {
            Asker::App { id, .. } => {
                if let Some(realm) = self.asker_realm(asker) {
                    let ret = realm.bridge.answer(id, &Err(refusal));
                    realm.says(ret, acts);
                }
            }
            Asker::Form(asked) => self.told(asked, Err(refusal), acts),
        }
    }

    fn reply(&mut self, asker: Asker, reply: &Reply, acts: &mut Vec<Act>) {
        match asker {
            Asker::App { id, .. } => {
                if let Some(realm) = self.asker_realm(asker) {
                    let ret = realm.bridge.reply(id, reply);
                    realm.says(ret, acts);
                }
            }
            Asker::Form(asked) => self.told(asked, Ok(Raw::of(&object([]))), acts),
        }
    }

    fn refuse(&mut self, asker: Asker, fault: Fault, acts: &mut Vec<Act>) {
        self.turned_down(asker, fault.rejection(), acts);
    }

    /// The realm of `asker`, whose request ends here, and with it what was
    /// saved for it.
    fn asker_realm(&mut self, asker: Asker) -> Option<&mut Realm> {
        let realm = self.realm_mut();
        let its = realm.filter(|realm| realm.is_asked_by(asker))?;
        its.saving.take_if(|(of, _)| *of == asker);
        Some(its)
    }

    /// Tells a form what it asked came to.
    fn told(&mut self, asked: Asked, answer: Answer, acts: &mut Vec<Act>) {
        let told = self.surface.came(asked, answer);
        self.tells(told, acts);
    }

    /// Tells the application its home, and that the host is asking, where
    /// either is not what it was told last.
    fn tell(&mut self, acts: &mut Vec<Act>) {
        let Some(at) = self.shown().and_then(|home| self.at(home)) else {
            return;
        };
        let state = self.state_of(at);
        let enrolled = &self.homes[at];
        let waiting = self.surface.waiting(&enrolled.home);
        let asking = Bridge::sys_state(self.surface.is_open(), waiting);
        let Main::Shown(realm) = &mut self.main else {
            return;
        };
        if !realm.listens {
            return;
        }
        let home = realm.bridge.home(&says(enrolled, state), Beside::default());
        for (told, payload) in [home, asking].into_iter().enumerate() {
            if realm.told[told] != payload.json {
                realm.told[told].clone_from(&payload.json);
                realm.says([payload], acts);
            }
        }
    }

    // ----- Time.

    /// When after `now` `tick` has something to do, if nothing happens
    /// before.
    pub fn due(&self, now: Now) -> Option<Steady> {
        let homes = self.homes.iter();
        let news = self.homes.iter().flat_map(|it| it.news.due());
        let homes = homes.flat_map(|it| [it.channel.due(), it.sync.due(), it.due]);
        let broker = self.realm().and_then(|realm| realm.broker.due(now.steady));
        let main = match self.main {
            Main::Waiting { until, .. } => until,
            Main::None | Main::Shown(_) | Main::Going { .. } => None,
        };
        // An attempt ends at a time by the wall.
        let sign_in = self.sign_in.due().map(|at| now.steady_at(at));
        let errands = self.homes.iter().flat_map(|it| it.errands.values());
        let works = errands.filter_map(|(errand, _)| match errand {
            Errands::Again(of) => of.works,
            Errands::Settle { .. }
            | Errands::Form { .. }
            | Errands::Piece(_)
            | Errands::Unread
            | Errands::Named(_) => None,
        });
        let leaves = self.leaves_at().map(|at| now.steady_at(at));
        let offered = self.offer_ends_at().map(|at| now.steady_at(at));
        homes
            .flatten()
            .chain(news)
            .chain(self.calls_due())
            .chain(works)
            .chain(self.surface.due())
            .chain(broker)
            .chain(main)
            .chain(sign_in)
            .chain(leaves)
            .chain(offered)
            .chain(self.trial.again)
            .chain(self.newer_is_due().then_some(now.steady))
            .chain(self.unkept)
            .chain(self.owes.reads_at())
            .chain(self.silence_is_due())
            .chain(self.confirming_is_due(now))
            .chain(self.making_is_due())
            .min()
    }

    pub fn tick(&mut self, now: Now) -> Vec<Act> {
        let mut acts = Vec::new();
        // The device came to be locked or unlocked and its platform did not
        // say so, whichever of them it is.
        let state = self.keys.state();
        if self.stands != state {
            acts.extend(self.device(state, now));
        }
        if self.trial.again.is_some_and(|at| now.steady >= at) {
            self.tries_key(now, &mut acts);
        }
        self.keeps_again(now, &mut acts);
        if self.owes.reads_at().is_some_and(|at| now.steady >= at) {
            self.reads_what_is_kept(None, now, &mut acts);
        }
        self.confirming_is_over(now, &mut acts);
        self.reads_again(now, &mut acts);
        self.tick_making(now, &mut acts);
        self.leaves_unanswered(now, &mut acts);
        self.offer_is_over(now, &mut acts);
        for home in self.origins() {
            acts.extend(self.at_the_door(&home, now, |channel, device| {
                channel.tick(device, now.steady)
            }));
            acts.extend(self.with(&home, now, |sync| sync.tick(now.steady)));
            let due = self.at(&home).and_then(|at| self.homes[at].due);
            if due.is_some_and(|due| now.steady >= due) {
                self.goes_on(&home, now, &mut acts);
            }
            self.tick_news(&home, now, &mut acts);
        }
        // It is queued before the card closes that stood for it, so that the
        // window stays.
        self.says_at_work(now, &mut acts);
        acts.extend(self.on_surface(now, |surface| surface.tick(now.steady)));
        acts.extend(self.newer_again(now));
        if let Some(realm) = self.realm_mut() {
            let asked = realm.broker.tick(now.steady);
            realm.brokered(asked, &mut acts);
        }
        if let Main::Waiting {
            home,
            until: Some(until),
        } = &self.main
            && now.steady >= *until
        {
            let home = home.clone();
            self.create(home, now, &mut acts);
        }
        let done = self.sign_in.tick(now.wall);
        self.signed(done, now, &mut acts);
        self.follow_rows(now, &mut acts);
        acts
    }
}

fn says(enrolled: &Enrolled, state: State) -> HomeSays<'_> {
    HomeSays {
        origin: enrolled.routes.shown().as_str(),
        name: &enrolled.name,
        activation: enrolled.sync.activation(),
        state,
    }
}

impl Realm {
    /// Has its window say whether something is `unread`, where it says
    /// otherwise.
    fn marks(&mut self, unread: bool, acts: &mut Vec<Act>) {
        if std::mem::replace(&mut self.unread, unread) != unread {
            acts.push(Act::Unread(unread));
        }
    }

    /// Whether `asker` is of the page that is there now.
    fn is_asked_by(&self, asker: Asker) -> bool {
        matches!(asker, Asker::App { generation, load, .. }
            if (generation, load) == (self.generation, self.load))
    }

    /// What an answer says of the threads the person sits in. One that is
    /// not in their list any more, once all of it was read, and one a seat
    /// was taken away in, are given out nothing of.
    fn seats(&mut self, call: &Call, answer: &Raw) -> Vec<assets::Act> {
        if call.op == LEAVE {
            let left = thread_of(&call.args);
            return left.map_or(Vec::new(), |thread| self.broker.ended(thread));
        }
        if call.op != SEATS {
            return Vec::new();
        }
        let args = call.args.value();
        let after = args.get("after").and_then(Value::as_text);
        // A page is of the reading whose last page it goes on from.
        let mut seated = match (after, self.listed.take()) {
            (None, _) => BTreeSet::new(),
            (Some(after), Some((seated, last))) if last == after => seated,
            (Some(_), _) => return Vec::new(),
        };
        let answer = answer.value();
        let page = || {
            let page = answer.get("threads")?;
            let id = |it: &Value| ThreadRef::parse(it.get("thread")?.as_text()?).ok();
            let threads: Option<Vec<ThreadRef>> =
                page.get("threads")?.as_list()?.iter().map(id).collect();
            Some((threads?, page.get("more")?.as_bool()?))
        };
        let Some((threads, more)) = page() else {
            return Vec::new();
        };
        let last = threads.last().map(ThreadRef::to_string);
        seated.extend(threads);
        match (more, last) {
            (true, Some(last)) => {
                self.listed = Some((seated, last));
                Vec::new()
            }
            (true, None) => Vec::new(),
            (false, _) => self.broker.seated(&seated),
        }
    }

    /// Tells the application, once it listens.
    fn says(&self, payloads: impl IntoIterator<Item = Payload>, acts: &mut Vec<Act>) {
        if self.listens {
            let generation = self.generation;
            acts.extend(payloads.into_iter().map(|payload| Act::ToMain {
                generation,
                payload,
            }));
        }
    }

    fn brokered(&mut self, done: Vec<assets::Act>, acts: &mut Vec<Act>) {
        let generation = self.generation;
        for act in done {
            match act {
                assets::Act::Ask { piece, args } => acts.push(Act::Net {
                    home: self.home.clone(),
                    net: Net::Post(Post {
                        errand: Errand::Piece { generation, piece },
                        op: assets::OPERATION.to_owned(),
                        args,
                        idem: None,
                        confirmation: None,
                    }),
                }),
                assets::Act::Abort { piece } => acts.push(Act::Net {
                    home: self.home.clone(),
                    net: Net::Abort(Errand::Piece { generation, piece }),
                }),
                assets::Act::Give { to, asset } => {
                    let ret = self.bridge.reply(to, &Reply::Asset(asset));
                    self.says(ret, acts);
                }
                assets::Act::Refuse { to, fault } => {
                    let ret = self.bridge.refuse(to, fault);
                    self.says(ret, acts);
                }
            }
        }
    }
}

mod account;
mod adding;
mod asking;
mod choosing;
mod confirming;
mod door;
mod leaving;
mod making;
mod news;
mod owed;
pub mod sight;
#[cfg(test)]
mod tests;
mod update;
mod ways;
