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

use std::collections::{BTreeMap, BTreeSet};
use std::sync::Arc;

use prima::device::Id;
use prima::identity::grammar::Home;
use prima::json::{Value, object};
use prima::op::Lane;
use prima::{CardId, Class, EntryId, GateRejection, SessionId, ThreadRef};
use semver::Version;
use zeroize::Zeroizing;

use crate::assets::{self, Broker, COVERS};
use crate::bridge::{
    Bridge, Form, FormEnd, FromApp, HomeSays, HostAct, MAX_DOWNLOAD_BYTES, PageName, Payload,
    Refused, Reply, Saved,
};
use crate::catalog::Catalog;
use crate::channel::{Channel, Door};
use crate::commands::{Command, MAIN, SYSTEM};
use crate::keys::{Attended, CardFace, PresenceError};
use crate::links::{Page as Address, is_this_computer};
use crate::lock::{DeviceState, Keys};
use crate::oauth::{Grants, Redeem};
use crate::outside::{Draw, Now, Steady, Tries};
use crate::refusals::{Fault, refused};
use crate::signin::{self, SignIn, device_name};
use crate::sync::frame::Answer;
use crate::sync::{self, Call, Older, Owner, Reading, State, Sync};
use crate::system::card::{Card, CardState, Verdict};
use crate::system::page::{
    Fact, HomeRow, HomesAct, MAX_LISTED, Page, SecretForm, SecurityAct, SignInPage, Submit,
};
use crate::system::port::{Asks, HomeFace, ToSystem};
use crate::system::{self, Busy, Place, Settle, Surface, Unopened};
use crate::teller::{Entered, Intake, Put, fresh_key};
use crate::transport::{Errand, Line, Net, Post};
use crate::wire::{Raw, Text};

const CARDS: &str = "system.cards";
const SETTLE: &str = "system.settle";
const INTAKE: &str = "vault.intake";
const PUT: &str = "vault.put";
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
    /// This WebView could not be made, again and again. It is tried no more
    /// before `Homes::wake`.
    Unmade {
        webview: &'static str,
    },
    /// What of a sign-in is the caller's: what is to be kept, an address to
    /// open, a log to read (`Homes::account_read`), and that the person is
    /// signed in, whose homes are then the caller's to enroll.
    SignIn(signin::Act),
    /// Opens a provider's page. Its return is `Homes::returned`'s.
    Provider(Address),
    /// Posts a provider's code to its home, under its session.
    Redeem(Redeem),
    /// No window is left and none is to come: the person closed the last one,
    /// or none can be made, which `failed` says. The program ends.
    Quit {
        failed: bool,
    },
    /// The return of a grant that is not open here: its person is told, and
    /// may begin again.
    NotFinished,
    Prompt(CardFace),
    EndPrompt(u64),
    /// The home's own calls say what this page holds: `Homes::open_form` is
    /// told once they have.
    Compose {
        asker: Asker,
        home: Home,
        form: Form,
    },
    /// Puts the text on the clipboard. `Homes::replied` is told what came of
    /// this, and of the two below.
    Copy {
        asker: Asker,
        text: Text,
    },
    /// Reads the file from the home, and has its person asked by
    /// `Homes::ask_download` before it is saved.
    Save {
        asker: Asker,
        saved: Saved,
    },
    /// The person said yes to that question.
    Agreed {
        asker: Asker,
    },
    /// Has the person pick files of theirs.
    Pick {
        asker: Asker,
        accept: Vec<String>,
        many: bool,
    },
    /// Opens the page in the system's browser, and says so by
    /// `Homes::replied`.
    Browse {
        asker: Asker,
        page: Address,
    },
    /// Whoever asked for this asks no more.
    GiveUp {
        asker: Asker,
    },
    /// A page was sent that this does not carry out itself. `Homes::finish`
    /// is told what came of it.
    Submitted {
        number: u64,
        home: Option<Home>,
        submit: Submit,
    },
    /// Something is there that the person has not seen, or nothing is: the
    /// window says so in its title, and never what.
    Unread(bool),
    /// The home and this app are on different catalogs.
    Mismatch {
        home: Home,
        older: Older,
    },
    /// What came of coming to a home that has not let this device in. What it
    /// calls one it admitted is to be kept with the home.
    Door {
        home: Home,
        door: Door,
    },
    /// The home ended this device, which is to be kept as one it has not let
    /// in.
    Revoked {
        home: Home,
    },
}

/// Who asked the host for something: a request of one page of one generation's.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Asker {
    pub generation: u64,
    /// How often the page was loaded anew before this one: each counts its
    /// requests from the first.
    pub load: u64,
    pub id: u64,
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
                "This address begins with http://, so anybody on the way there could read and \
                 change what you do. Use the address of this CYFR that begins with https://. \
                 Only a CYFR on this computer can be opened without it.",
            ),
            Self::TooMany => (
                Class::Conflict,
                "homes_full",
                "Your list holds no more CYFRs. Remove one first.",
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
    },
    /// The page of this number asks for the intake key, or stores what was
    /// typed there.
    Intake(u64),
    Put(u64),
    SettleDevice(u64),
    /// A call its person signed for, once its page has closed.
    Signed,
}

/// A call that waits for its card, kept as it was made.
struct Held {
    owner: Owner,
    call: Call,
    refusal: GateRejection,
}

struct Enrolled {
    home: Home,
    /// As the person named it.
    name: String,
    /// What their account is called.
    account: String,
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
    /// The page of the application its person is on, as it last said.
    page: Option<PageName>,
    errands: BTreeMap<u64, (Errands, Call)>,
    held: BTreeMap<CardId, Held>,
}

impl Enrolled {
    fn place(&self) -> Place {
        Place {
            home: self.home.clone(),
            epoch: self.epoch,
            face: HomeFace {
                name: self.name.clone(),
                origin: self.home.as_str().to_owned(),
                account: self.account.clone(),
            },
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
    /// The person's shared threads, as far as the application has read them
    /// from the first, and the last of them.
    listed: Option<(BTreeSet<ThreadRef>, String)>,
    /// What it was told last of its home, and of the host's asking.
    told: [String; 2],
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
    /// A page of the host's own.
    Own,
    Form(Asker),
    Question {
        asker: Asker,
        link: Option<Address>,
    },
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
    /// Whether the device was unlocked when that was last acted on.
    unlocked: bool,
    sign_in: SignIn,
    /// The page a sign-in is on, and what it says.
    sign_in_page: Option<u64>,
    step: SignInPage,
    /// Whether the person closed the last page of the host's own that there
    /// was, and did not send anything from it.
    dismissed: bool,
    /// What this device calls itself, to the account pages and to its homes.
    device: String,
    grants: Grants,
    main: Main,
    tries: Tries,
    generation: u64,
    /// The last number of a realm before this one's for what it read of its
    /// assets.
    pieces: u64,
    opened: BTreeMap<u64, Opened>,
    /// What was typed and is not sealed yet, by its page's number.
    entering: BTreeMap<u64, Entered>,
    /// The last number given to anything of the host's own: a call, a socket,
    /// a ticket, a home as it was enrolled. The cards of each home are read as
    /// none.
    last: u64,
}

const CARDS_OWNER: Owner = Owner::Host(0);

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
            unlocked: keys.is_unlocked(),
            keys,
            sign_in,
            sign_in_page: None,
            step: SignInPage::Start,
            dismissed: false,
            device: device_name(device),
            grants: Grants::default(),
            main: Main::None,
            tries: Tries::default(),
            generation: 0,
            pieces: 0,
            opened: BTreeMap::new(),
            entering: BTreeMap::new(),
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

    /// How a home stands, as its person is told it.
    fn state_of(&self, at: usize) -> State {
        let state = self.homes[at].sync.state();
        if state == State::Live || self.keys.is_unlocked() {
            state
        } else {
            State::Locked
        }
    }

    // ----- The homes.

    /// Adds a home, which calls this device `client` where it let it in
    /// before. Nothing is dialed before `connect`.
    pub fn enroll(
        &mut self,
        home: Home,
        name: &str,
        account: &str,
        client: Option<Id>,
    ) -> Result<(), Unenrolled> {
        if self.at(&home).is_some() {
            return Err(Unenrolled::Already);
        }
        if !home.as_str().starts_with("https://") && !is_this_computer(home.host()) {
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
            home,
            name: name.to_owned(),
            account: account.to_owned(),
            channel: Channel::new(client, self.draw.clone()),
            sync,
            nth: self.last,
            sockets: [0; 2],
            ticket: 0,
            session: None,
            epoch: 0,
            draft: None,
            page: None,
            errands: BTreeMap::new(),
            held: BTreeMap::new(),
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
        self.tell(&mut acts);
        acts
    }

    /// The network, or the app, is back: what failed is tried again.
    pub fn wake(&mut self, now: Now) -> Vec<Act> {
        self.surface.disturbed(now.steady);
        let mut acts = self.on_surface(now, |surface| surface.wake(now.steady));
        if let Main::Waiting { home, .. } = &self.main {
            let home = home.clone();
            self.tries.reset();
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

    pub fn rename(&mut self, home: &Home, name: &str) -> Vec<Act> {
        if let Some(at) = self.at(home) {
            name.clone_into(&mut self.homes[at].name);
        }
        let mut acts = Vec::new();
        self.tell(&mut acts);
        acts
    }

    /// Removes a home, and everything the host has of it. The realm that
    /// shows it ends, and another home is shown where there is one.
    pub fn remove(&mut self, home: &Home, now: Now) -> Vec<Act> {
        let mut acts = Vec::new();
        self.leave_home(home, now, &mut acts);
        let shown = self.shown() == Some(home);
        self.homes.retain(|it| it.home != *home);
        if shown {
            let next = self.homes.first().map(|it| it.home.clone());
            self.leave(next, now, &mut acts);
        }
        self.tell(&mut acts);
        if self.homes.is_empty() {
            // There is no application to add one from.
            acts.extend(self.open_switcher(now));
        }
        acts
    }

    // ----- What a connection brings.

    fn synced(&mut self, home: &Home, out: Vec<sync::Out>, now: Now, acts: &mut Vec<Act>) {
        for out in out {
            self.synced_one(home, out, now, acts);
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
            sync::Out::State(state) => {
                if let Some(realm) = self.realm_of(home)
                    && state != State::Live
                {
                    let over = realm.broker.disconnected();
                    realm.brokered(over, acts);
                }
            }
            sync::Out::Answer { to, answer } => self.answered(home, to, answer, now, acts),
            sync::Out::Item { to, seq, data } => self.item(home, to, (seq, &data), now, acts),
            sync::Out::End { to, reason } => self.ended(home, to, &reason, now, acts),
            // It is told with the home, once everything has ended.
            sync::Out::Activation(_) => {}
            sync::Out::SessionChanged => self.session_over(home, now, acts),
            sync::Out::Agreed => self.agreed(home, now, acts),
            sync::Out::Mismatch(older) => {
                if let Some(realm) = self.realm_of(home) {
                    realm.bridge.shut(Fault::CatalogMismatch);
                }
                let home = home.clone();
                acts.push(Act::Mismatch { home, older });
            }
            // The device asks for another over its channel.
            sync::Out::Revoked => {
                self.session_over(home, now, acts);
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
            }
            realm.bridge.enable();
            let asked = realm.broker.connected(now.steady);
            realm.brokered(asked, acts);
        }
    }

    /// The home's session is over: what it asked closes, what waited in it
    /// is answered, and nothing more is taken under its epoch.
    fn session_over(&mut self, home: &Home, now: Now, acts: &mut Vec<Act>) {
        if let Some(at) = self.at(home) {
            let enrolled = &mut self.homes[at];
            enrolled.session = None;
            enrolled.errands.clear();
            enrolled.held.clear();
        }
        self.grants.over(home);
        let closed = self.surface.over(home, now.steady);
        self.surfaced(closed, now, acts);
        if let Some(realm) = self.realm_of(home) {
            realm.bridge.shut(Fault::EpochOver);
            realm.calls.clear();
            realm.covers.clear();
            let over = realm.bridge.over();
            realm.says(over, acts);
            // Its application says so again in the next session.
            realm.marks(false, acts);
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
            // One that is no card is none that can be shown.
            Owner::Host(_) => {
                let (Some(at), Ok(card)) = (self.at(home), Card::read(&data.value())) else {
                    return;
                };
                let (id, state, verdict) = (card.id, card.state, card.verdict);
                let place = self.homes[at].place();
                let shown = self.surface.card(place, card, now.steady);
                self.surfaced(shown, now, acts);
                match state {
                    CardState::Open | CardState::Left => {}
                    CardState::Settled => {
                        self.card_over(home, id, verdict == Some(Verdict::Sign), now, acts);
                    }
                    CardState::Expired | CardState::Withdrawn => {
                        self.card_over(home, id, false, now, acts);
                    }
                }
            }
        }
    }

    fn ended(&mut self, home: &Home, to: Owner, reason: &str, now: Now, acts: &mut Vec<Act>) {
        match to {
            Owner::App(id) => {
                if let Some(realm) = self.realm_of(home) {
                    realm.covers.remove(&id);
                    let over = realm.broker.uncovered(id);
                    realm.brokered(over, acts);
                    let end = realm.bridge.end(id, reason);
                    realm.says(end, acts);
                }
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
                if let (Ok(answer), Some(realm)) = (&answer, self.realm_of(home)) {
                    let over = realm.seats(&call, answer);
                    realm.brokered(over, acts);
                }
                if let Err(refusal) = &answer {
                    if let Some(card) = refusal.card() {
                        self.hold(home, card, to, call, refusal.clone());
                        return;
                    }
                    let is_none = matches!(refusal.class(), Class::Forbidden | Class::NotFound);
                    if let (true, Some(thread)) = (is_none, thread_of(&call.args))
                        && let Some(realm) = self.realm_of(home)
                    {
                        let over = realm.broker.ended(thread);
                        realm.brokered(over, acts);
                    }
                }
                if let Some(realm) = self.realm_of(home) {
                    let ret = realm.bridge.answer(id, &answer);
                    realm.says(ret, acts);
                }
            }
        }
    }

    // ----- Calls that wait for a card.

    /// Keeps a call until its card is over. It is of the home and the epoch
    /// it was made in, and is dropped with either.
    fn hold(
        &mut self,
        home: &Home,
        card: CardId,
        owner: Owner,
        call: Call,
        refusal: GateRejection,
    ) {
        if let Some(at) = self.at(home) {
            let held = Held {
                owner,
                call,
                refusal,
            };
            self.homes[at].held.insert(card, held);
        }
    }

    /// Keeps a call of the host's own until its card is over.
    fn waits(&mut self, home: &Home, card: CardId, call: Call, refusal: GateRejection) {
        self.last += 1;
        self.hold(home, card, Owner::Host(self.last), call, refusal);
    }

    /// A card is over. The call that waited for it is made again as it was,
    /// naming the card, where it was signed. Otherwise whoever made it is
    /// told what the home said of it.
    fn card_over(
        &mut self,
        home: &Home,
        card: CardId,
        signed: bool,
        now: Now,
        acts: &mut Vec<Act>,
    ) {
        let Some(at) = self.at(home) else {
            return;
        };
        let Some(held) = self.homes[at].held.remove(&card) else {
            return;
        };
        if signed {
            let call = Call {
                confirmation: Some(card),
                ..held.call
            };
            match held.owner {
                Owner::App(id) => {
                    if let Some(realm) = self.realm_of(home) {
                        realm.calls.insert(id, call.clone());
                    }
                }
                Owner::Host(number) => {
                    let errand = (Errands::Signed, call.clone());
                    self.homes[at].errands.insert(number, errand);
                }
            }
            let out = self.homes[at].sync.call(held.owner, call);
            self.synced(home, out, now, acts);
        } else if let (Owner::App(id), Some(realm)) = (held.owner, self.realm_of(home)) {
            let ret = realm.bridge.answer(id, &Err(held.refusal));
            realm.says(ret, acts);
        }
    }

    // ----- Calls of the host's own.

    fn run(
        &mut self,
        home: &Home,
        errand: Errands,
        (op, put): (&str, Put),
        now: Now,
        acts: &mut Vec<Act>,
    ) {
        let Some(at) = self.at(home) else {
            return;
        };
        self.last += 1;
        let number = self.last;
        let call = Call {
            op: op.to_owned(),
            args: put.args,
            idem: put.idem,
            confirmation: None,
        };
        let enrolled = &mut self.homes[at];
        enrolled.errands.insert(number, (errand, call.clone()));
        let out = enrolled.sync.call(Owner::Host(number), call);
        self.synced(home, out, now, acts);
    }

    fn fresh(&self, args: &Value) -> Put {
        Put {
            args: Raw::of(args),
            idem: fresh_key(&*self.draw),
        }
    }

    fn settle(&mut self, settle: &Settle, now: Now, acts: &mut Vec<Act>) {
        let is_its = |it: &Enrolled| it.home == settle.home && it.epoch == settle.epoch;
        if !self.homes.iter().any(is_its) {
            return;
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
        };
        let put = self.fresh(&args);
        self.run(&settle.home, errand, (SETTLE, put), now, acts);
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
            Errands::Settle { card, verdict } => {
                let done = answer.is_ok();
                let shown = self.surface.settled(card, answer.map(|_| ()), now.steady);
                self.surfaced(shown, now, acts);
                if done {
                    self.card_over(home, card, verdict == Verdict::Sign, now, acts);
                }
            }
            Errands::Intake(page) => self.took_intake(home, page, answer, now, acts),
            Errands::Put(page) => {
                if !self.opened.contains_key(&page) {
                    return;
                }
                let refusal = match answer {
                    Ok(_) => return self.stored(page, FormEnd::Done, now, acts),
                    Err(refusal) => refusal,
                };
                if let Some(card) = refusal.card() {
                    self.waits(home, card, call, refusal);
                    self.stored(page, FormEnd::Signing, now, acts);
                } else {
                    self.not_stored(page, refusal, now, acts);
                }
            }
            Errands::SettleDevice(page) => match answer {
                Ok(_) => self.stored(page, FormEnd::Done, now, acts),
                Err(why) => self.not_stored(page, why, now, acts),
            },
            // What it was signed for stands otherwise by now: it waits for the
            // card that says how.
            Errands::Signed => {
                if let Err(refusal) = answer
                    && let Some(card) = refusal.card()
                {
                    self.waits(home, card, call, refusal);
                }
            }
        }
    }

    // ----- A credential, from its page to the vault.

    fn enter(&mut self, home: &Home, page: u64, form: SecretForm, now: Now, acts: &mut Vec<Act>) {
        let entered = Entered {
            entry: EntryId::mint(now.wall, self.draw.bytes()),
            revision: 1,
            name: form.name,
            provider: form.provider,
            destination: form.destination,
            placement: form.placement,
            disclosable: form.disclosable,
            typed: form.typed,
        };
        self.entering.insert(page, entered);
        let put = self.fresh(&object([]));
        self.run(home, Errands::Intake(page), (INTAKE, put), now, acts);
    }

    fn took_intake(
        &mut self,
        home: &Home,
        page: u64,
        answer: Answer,
        now: Now,
        acts: &mut Vec<Act>,
    ) {
        let Some(entered) = self.entering.remove(&page) else {
            return;
        };
        let corrupt = || crate::sync::frame::unreadable();
        let sealed = answer.and_then(|answer| {
            let intake = Intake::read(&answer.value()).map_err(|_| corrupt())?;
            entered.seal(&intake, &*self.draw).map_err(|_| corrupt())
        });
        match sealed {
            Ok(put) => self.run(home, Errands::Put(page), (PUT, put), now, acts),
            Err(refusal) => self.not_stored(page, refusal, now, acts),
        }
    }

    /// The page closes.
    fn stored(&mut self, page: u64, end: FormEnd, now: Now, acts: &mut Vec<Act>) {
        if let Some(Opened::Form(asker)) = self.opened.remove(&page) {
            self.reply(asker, &Reply::Form(end), acts);
        }
        let closed = self.surface.finish(page, Ok(()), now.steady);
        self.surfaced(closed, now, acts);
    }

    fn not_stored(&mut self, page: u64, why: GateRejection, now: Now, acts: &mut Vec<Act>) {
        let shown = self.surface.finish(page, Err(why), now.steady);
        self.surfaced(shown, now, acts);
    }

    // ----- The system surface.

    fn surfaced(&mut self, done: Vec<system::Act>, now: Now, acts: &mut Vec<Act>) {
        for act in done {
            match act {
                system::Act::Create(instance) => acts.push(Act::CreateSystem { instance }),
                system::Act::Destroy(instance) => acts.push(Act::DestroySystem { instance }),
                system::Act::Unmade => acts.push(Act::Unmade { webview: SYSTEM }),
                system::Act::Tell(told) => {
                    // One that is told of its end as it goes hears nothing.
                    let instance = self.surface.instance();
                    acts.extend(instance.map(|instance| Act::ToSystem { instance, told }));
                }
                // It is told with how many cards wait, once all is done.
                system::Act::Open(_) => {}
                system::Act::Settle(settle) => self.settle(&settle, now, acts),
                system::Act::Prompt(face) => acts.push(Act::Prompt(face)),
                system::Act::EndPrompt(number) => acts.push(Act::EndPrompt(number)),
                system::Act::Submitted {
                    number,
                    home,
                    submit,
                } => self.submitted(number, home, submit, now, acts),
                system::Act::Answered { number, yes } => {
                    if let Some(Opened::Question { asker, link }) = self.opened.remove(&number) {
                        match (yes, link) {
                            (true, Some(page)) => acts.push(Act::Browse { asker, page }),
                            (true, None) => acts.push(Act::Agreed { asker }),
                            (false, _) => self.reply(asker, &Reply::Cancelled, acts),
                        }
                    }
                }
                system::Act::Closed { number } => {
                    self.entering.remove(&number);
                    match self.opened.remove(&number) {
                        Some(Opened::Form(asker)) => {
                            self.reply(asker, &Reply::Form(FormEnd::Closed), acts);
                        }
                        Some(Opened::Question { asker, .. }) => {
                            self.reply(asker, &Reply::Cancelled, acts);
                        }
                        Some(Opened::Own) => {
                            self.dismissed = true;
                            self.sign_in_page = self.sign_in_page.filter(|it| *it != number);
                        }
                        None => {}
                    }
                }
            }
        }
    }

    fn submitted(
        &mut self,
        number: u64,
        home: Option<Home>,
        submit: Submit,
        now: Now,
        acts: &mut Vec<Act>,
    ) {
        match (submit, home) {
            (Submit::Secret(form), Some(home)) => self.enter(&home, number, *form, now, acts),
            (Submit::Homes(HomesAct::Show { home }), _) => {
                self.close_page(number, now, acts);
                self.switch(&home, now, acts);
            }
            (Submit::Homes(HomesAct::Rename { home, name }), _) => {
                self.close_page(number, now, acts);
                acts.extend(self.rename(&home, &name));
            }
            (Submit::Homes(HomesAct::Remove { home }), _) => {
                self.close_page(number, now, acts);
                acts.extend(self.remove(&home, now));
            }
            (Submit::Security(SecurityAct::SettleDevice { id, verdict }), Some(home)) => {
                let put = self.fresh(&object([
                    ("device", id.as_str().into()),
                    ("verdict", verdict.catalog_verdict().into()),
                ]));
                self.run(
                    &home,
                    Errands::SettleDevice(number),
                    ("pairing.settle", put),
                    now,
                    acts,
                );
            }
            (Submit::Security(SecurityAct::SettleDevice { .. }), None) => {
                self.not_stored(number, Fault::EpochOver.rejection(), now, acts);
            }
            (Submit::Security(SecurityAct::SignOut), _) => {
                self.close_page(number, now, acts);
                acts.extend(self.sign_out(now));
            }
            (Submit::SignIn(act), _) if self.sign_in_page == Some(number) => {
                self.sign_in_step(act, now, acts);
            }
            (submit, home) => acts.push(Act::Submitted {
                number,
                home,
                submit,
            }),
        }
    }

    fn close_page(&mut self, number: u64, now: Now, acts: &mut Vec<Act>) {
        self.stored(number, FormEnd::Done, now, acts);
    }

    /// What a submission this did not carry out itself came to.
    pub fn finish(
        &mut self,
        number: u64,
        came: Result<FormEnd, GateRejection>,
        now: Now,
    ) -> Vec<Act> {
        let mut acts = Vec::new();
        match came {
            Ok(end) => self.stored(number, end, now, &mut acts),
            Err(why) => self.not_stored(number, why, now, &mut acts),
        }
        self.tell(&mut acts);
        acts
    }

    /// Presents a page of the host's own: to sign in, or to open the key.
    pub fn present(&mut self, page: Page, now: Now) -> (u64, Vec<Act>) {
        let (number, shown) = self.surface.queue_page(None, page, now.steady);
        self.opened.insert(number, Opened::Own);
        self.dismissed = false;
        let mut acts = Vec::new();
        self.surfaced(shown, now, &mut acts);
        self.tell(&mut acts);
        (number, acts)
    }

    /// Such a page says something else now.
    pub fn present_again(&mut self, number: u64, page: Page, now: Now) -> Vec<Act> {
        self.on_surface(now, |surface| {
            surface.replace_page(number, page, now.steady)
        })
    }

    fn on_surface(
        &mut self,
        now: Now,
        then: impl FnOnce(&mut Surface) -> Vec<system::Act>,
    ) -> Vec<Act> {
        let done = then(&mut self.surface);
        let mut acts = Vec::new();
        self.surfaced(done, now, &mut acts);
        self.tell(&mut acts);
        acts
    }

    /// The system document of `instance` hands over its channel.
    pub fn system_listen(&mut self, instance: u64, now: Now) -> Vec<Act> {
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
        self.on_surface(now, |surface| {
            surface.respond(instance, command, text, now.steady)
        })
    }

    /// The surface of `instance` could not be made.
    pub fn system_failed(&mut self, instance: u64, now: Now) -> Vec<Act> {
        let mut acts = self.on_surface(now, |surface| surface.failed(instance, now.steady));
        self.stay_seen(now, &mut acts);
        acts
    }

    /// The surface of `instance` is gone: it was to be, or the system closed
    /// it, or its process died.
    pub fn system_gone(&mut self, instance: u64, now: Now) -> Vec<Act> {
        let mut acts = self.on_surface(now, |surface| surface.gone(instance, now.steady));
        self.stay_seen(now, &mut acts);
        acts
    }

    /// The program is never there with nothing to be seen of it. Where the
    /// last window went and none is to come, it ends if its person closed
    /// that one, or if none can be made. Otherwise something was finished,
    /// or a sign-in goes on in the browser, and what comes next is shown.
    fn stay_seen(&mut self, now: Now, acts: &mut Vec<Act>) {
        let main_is_there = match &self.main {
            Main::Shown(_) | Main::Going { .. } => true,
            Main::Waiting { until, .. } => until.is_some(),
            Main::None => false,
        };
        if main_is_there || self.surface.is_there() {
            return;
        }
        let failed = self.surface.is_unmade();
        if failed || self.dismissed && !self.sign_in.is_under_way() {
            acts.push(Act::Quit { failed });
        } else if self.is_signed_in() {
            acts.extend(self.open_switcher(now));
        } else {
            self.ask_to_sign_in(now, acts);
        }
    }

    /// The window gained or lost the focus, moved, was sized or covered.
    pub fn system_disturbed(&mut self, now: Now) {
        self.surface.disturbed(now.steady);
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
        self.unlocked = state == DeviceState::Unlocked && self.keys.is_unlocked();
        if self.unlocked {
            return self.wake(now);
        }
        let mut acts = Vec::new();
        self.rest(now, &mut acts);
        acts.extend(self.on_surface(now, |surface| surface.locked(now.steady)));
        acts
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
        self.leave(Some(home.clone()), now, acts);
    }

    /// Ends the realm there is, and has its WebView destroyed. The next is
    /// made only when that is done.
    fn leave(&mut self, next: Option<Home>, now: Now, acts: &mut Vec<Act>) {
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
            let is_apps = |held: &Held| matches!(held.owner, Owner::App(_));
            enrolled.held.retain(|_, held| !is_apps(held));
            let out = enrolled.sync.drop_app();
            self.synced(&home, out, now, acts);
        }
        let is_its = |opened: &Opened| match opened {
            Opened::Own => false,
            Opened::Form(asker) | Opened::Question { asker, .. } => asker.generation == generation,
        };
        let pages: Vec<u64> = self
            .opened
            .iter()
            .filter(|(_, opened)| is_its(opened))
            .map(|(number, _)| *number)
            .collect();
        for number in pages {
            self.opened.remove(&number);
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
            listed: None,
            told: [String::new(), String::new()],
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
    /// store too. One that ended by itself is made again for its home, and
    /// one that never spoke is as one that could not be made.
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
                if spoke {
                    self.create(home, now, &mut acts);
                } else {
                    self.unmade(home, now, &mut acts);
                }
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
                self.unmade(home, now, &mut acts);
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

    fn unmade(&mut self, home: Home, now: Now, acts: &mut Vec<Act>) {
        let until = self.tries.again(now.steady);
        if until.is_none() {
            acts.push(Act::Unmade { webview: MAIN });
        }
        self.main = Main::Waiting { home, until };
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
                let load = realm.load + 1;
                self.end_realm(*realm, now, &mut acts);
                self.main = Main::Shown(Box::new(self.page_of(at, load, now)));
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
        self.tries.reset();
        let enrolled = &self.homes[at];
        let says = says(enrolled, state);
        realm.told[0] = realm.bridge.home(&says, None, None).json;
        let first = realm
            .bridge
            .home(&says, enrolled.draft.as_deref(), enrolled.page);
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
        let asker = |id| Asker {
            generation: realm.generation,
            load: realm.load,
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
                self.homes[at].sync.sub(Owner::App(id), lane, reading)
            }
            FromApp::Unsub { id } => {
                realm.covers.remove(&id);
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
                self.homes[at].draft = Some(draft.0);
                Vec::new()
            }
            FromApp::Page(page) => {
                self.homes[at].page = Some(page);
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
        let is_its = |opened: &Opened| match opened {
            Opened::Own => false,
            Opened::Form(it) | Opened::Question { asker: it, .. } => *it == asker,
        };
        let number = self
            .opened
            .iter()
            .find_map(|(number, opened)| is_its(opened).then_some(*number));
        match number {
            Some(number) => {
                let closed = self.surface.withdraw(number, now.steady);
                self.surfaced(closed, now, acts);
            }
            None => acts.push(Act::GiveUp { asker }),
        }
    }

    fn host(&mut self, home: &Home, asker: Asker, act: HostAct, now: Now, acts: &mut Vec<Act>) {
        // Nothing the application asks for opens over what is presented.
        if let Some(open) = self.surface.busy() {
            self.refuse(asker, busy(open), acts);
            return;
        }
        match act {
            HostAct::Form(Form::Homes) => {
                let page = self.switcher();
                self.open(home, asker, page, now, acts);
            }
            // What waits for its person is asked already, or `busy` said so.
            HostAct::Cards => self.reply(asker, &Reply::Shown, acts),
            HostAct::Form(form) => acts.push(Act::Compose {
                asker,
                home: home.clone(),
                form,
            }),
            HostAct::OpenLink(page) => {
                let facts = vec![Fact {
                    label: "Address".to_owned(),
                    value: page.host().to_owned(),
                    untrusted: true,
                }];
                self.question(home, asker, (Asks::OpenLink, facts), Some(page), now, acts);
            }
            HostAct::Copy(text) => acts.push(Act::Copy { asker, text }),
            HostAct::Download(saved) => acts.push(Act::Save { asker, saved }),
            HostAct::Pick { accept, many } => acts.push(Act::Pick {
                asker,
                accept,
                many,
            }),
        }
    }

    /// The homes as the switcher lists them.
    fn switcher(&self) -> Page {
        let row = |(at, it): (usize, &Enrolled)| HomeRow {
            home: it.home.as_str().to_owned(),
            name: it.name.clone(),
            origin: it.home.as_str().to_owned(),
            state: self.state_of(at),
            waiting: self.surface.waiting(&it.home),
            shown: self.shown() == Some(&it.home),
        };
        Page::Homes {
            homes: self.homes.iter().enumerate().map(row).collect(),
        }
    }

    /// Opens the switcher from the app's own menu.
    pub fn open_switcher(&mut self, now: Now) -> Vec<Act> {
        if self.surface.busy().is_some() {
            return Vec::new();
        }
        let page = self.switcher();
        self.present(page, now).1
    }

    fn open(&mut self, home: &Home, asker: Asker, page: Page, now: Now, acts: &mut Vec<Act>) {
        let Some(at) = self.at(home) else {
            return;
        };
        let place = self.homes[at].place();
        match self.surface.open_page(place, page, now.steady) {
            Ok((number, shown)) => {
                self.opened.insert(number, Opened::Form(asker));
                self.surfaced(shown, now, acts);
            }
            Err(Unopened::Busy(open)) => self.refuse(asker, busy(open), acts),
            Err(Unopened::TooLong) => self.refuse(asker, Fault::TooLarge, acts),
        }
    }

    /// The page `asker` asked for, now that the home's calls said what it
    /// holds. One nobody waits for any more is not opened.
    pub fn open_form(&mut self, asker: Asker, page: Page, now: Now) -> Vec<Act> {
        let mut acts = Vec::new();
        if let Some(home) = self.home_of(asker) {
            self.open(&home, asker, page, now, &mut acts);
        }
        self.tell(&mut acts);
        acts
    }

    /// Asks the person before a file of `size` bytes is saved, by its name
    /// and its size. One larger than is saved is refused unasked.
    pub fn ask_download(
        &mut self,
        asker: Asker,
        size: u64,
        facts: Vec<Fact>,
        now: Now,
    ) -> Vec<Act> {
        let mut acts = Vec::new();
        if let Some(home) = self.home_of(asker) {
            if size > MAX_DOWNLOAD_BYTES {
                self.refuse(asker, Fault::TooLarge, &mut acts);
            } else {
                let asks = (Asks::Download, facts);
                self.question(&home, asker, asks, None, now, &mut acts);
            }
        }
        self.tell(&mut acts);
        acts
    }

    /// The home of a request that still waits.
    fn home_of(&self, asker: Asker) -> Option<Home> {
        let realm = self.realm()?;
        let waits = realm.is_asked_by(asker) && realm.bridge.waits(asker.id);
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
        let Some(at) = self.at(home) else {
            return;
        };
        let place = self.homes[at].place();
        match self.surface.ask(place, asks, facts, now.steady) {
            Ok((number, shown)) => {
                let opened = Opened::Question { asker, link };
                self.opened.insert(number, opened);
                self.surfaced(shown, now, acts);
            }
            Err(open) => self.refuse(asker, busy(open), acts),
        }
    }

    /// What the host did for a request came to.
    pub fn replied(&mut self, asker: Asker, came: Result<Reply, Fault>) -> Vec<Act> {
        let mut acts = Vec::new();
        match came {
            Ok(reply) => self.reply(asker, &reply, &mut acts),
            Err(fault) => self.refuse(asker, fault, &mut acts),
        }
        acts
    }

    fn reply(&mut self, asker: Asker, reply: &Reply, acts: &mut Vec<Act>) {
        if let Some(realm) = self.asker_realm(asker) {
            let ret = realm.bridge.reply(asker.id, reply);
            realm.says(ret, acts);
        }
    }

    fn refuse(&mut self, asker: Asker, fault: Fault, acts: &mut Vec<Act>) {
        if let Some(realm) = self.asker_realm(asker) {
            let ret = realm.bridge.refuse(asker.id, fault);
            realm.says(ret, acts);
        }
    }

    fn asker_realm(&mut self, asker: Asker) -> Option<&mut Realm> {
        self.realm_mut().filter(|realm| realm.is_asked_by(asker))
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
        let home = realm.bridge.home(&says(enrolled, state), None, None);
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
        let homes = homes.flat_map(|it| [it.channel.due(), it.sync.due()]);
        let broker = self.realm().and_then(|realm| realm.broker.due(now.steady));
        let main = match self.main {
            Main::Waiting { until, .. } => until,
            Main::None | Main::Shown(_) | Main::Going { .. } => None,
        };
        // An attempt ends at a time by the wall.
        let sign_in = self.sign_in.due().map(|at| now.steady_at(at));
        homes
            .flatten()
            .chain(self.surface.due())
            .chain(broker)
            .chain(main)
            .chain(sign_in)
            .min()
    }

    pub fn tick(&mut self, now: Now) -> Vec<Act> {
        let mut acts = Vec::new();
        // The device came to be locked or unlocked and its platform did not
        // say so, whichever of them it is.
        let state = self.keys.state();
        if self.unlocked != (state == DeviceState::Unlocked) {
            acts.extend(self.device(state, now));
        }
        for home in self.origins() {
            acts.extend(self.at_the_door(&home, now, |channel, device| {
                channel.tick(device, now.steady)
            }));
            acts.extend(self.with(&home, now, |sync| sync.tick(now.steady)));
        }
        acts.extend(self.on_surface(now, |surface| surface.tick(now.steady)));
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
        acts
    }
}

fn says(enrolled: &Enrolled, state: State) -> HomeSays<'_> {
    HomeSays {
        origin: enrolled.home.as_str(),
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
        (self.generation, self.load) == (asker.generation, asker.load)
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
mod door;
#[cfg(test)]
mod tests;
