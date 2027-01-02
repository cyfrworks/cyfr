// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The system surface: where CYFR itself asks the person something. The
//! host owns every presentation of it, and the document that draws them
//! only reports.
//!
//! ```text
//!  queued ─► guarded ─► armed ─┬─ a verdict other than sign ─► settling ─► closed
//!              ▲   │      │    └─ sign ─► deciding ─► settling ─► closed
//!              └───┴──────┘                  └─ no presence ─► shown again, anew
//! ```
//!
//! **A token is spent once.** Each presentation has its own, and a response
//! is held to it, to the document it was given to, to the guard and to what
//! the card offers together, in one step. Nothing after that step looks at
//! any of them again.
//!
//! **A form asks while it stands.** What it calls at its home is held to the
//! same token, to the form's own row (`form`), and to the guard where it
//! changes something, and spends nothing.
//!
//! **The window is where the system says it is.** While another window is in
//! front nothing counts, however long that is, and from when this one has the
//! front again the guard starts over (`has_front`). The document is told that it may
//! be answered (`Arm`), and that it is held again (`Hold`), and looks at nothing of
//! its own for that: as a screen reader presses, a page loses the keyboard to a part of
//! its own window for a moment.
//!
//! **An answer counts under the last arming alone.** Each has a number, which the
//! document brings back with whatever it says. What the host says may reach it late,
//! and so may its answer reach the host: the page of the application can keep the
//! thread of the windows busy. One that was given before something came between is none
//! by its number, whenever it arrives.
//!
//! **One surface at a time.** One that is to go is there until the platform
//! says that it is gone, and the next is asked for only then. One that cannot
//! be made is tried again a few times, and then not until something changes.
//!
//! **Only a person closes something.** Where the surface ends by itself,
//! nothing was answered, put off or closed: what it presented is presented
//! anew on the next one. Its person closes it from within, or by closing the
//! window (`dismissed`).
//!
//! **A card can be set aside.** It waits as before, and its home hears
//! nothing of it: it is presented no more until its person takes up again
//! what they set aside, or a call made in this app comes to wait for it. A
//! card to sign that no call of this app waits for starts so.
//!
//! **A home that is out of reach asks nothing.** Its card is taken down as
//! the home goes, and asked again when it is back, so that no window stands
//! over the other homes with an answer that goes nowhere.
//!
//! **A card that ends under its person's eyes is said to have.** Where its
//! home ends the card that is presented, a page of one line says so in its
//! place, before anything else is asked.
//!
//! **What says how something ended is its person's to close.** No session's
//! end takes it from them. While the device is locked it is shown to nobody,
//! and it is there again once its home has them signed in: it may have put the
//! device out meanwhile. It goes with whoever is signed in, at its home or to
//! the app, and is said to nobody after them. What is shown once stands over
//! no lock: that it was made is said in its place.
//!
//! **That something is at work keeps nobody waiting.** It is said only while
//! there is nothing else to show, and goes for good as anything comes.
//!
//! ***Sign* becomes a pending decision**, which the host holds alone. It
//! names the card, its revision and its record. A signature consumes it, and
//! whatever ends the card, the session, the surface or the device's being
//! unlocked cancels it: from then on nothing can be signed for it. It has no
//! time of its own: the system asks for as long as the card may be answered,
//! which its home ends.
//!
//! **A card that comes back unsigned says why**, and goes on saying that
//! nobody answered the system until its person answers the card.
//!
//! **Whoever types for the system's prompt may type on once it is gone.** So
//! no window goes from before them for a while: where the card can stand no
//! more, a page that is only read has its place, and what is only read there
//! stays. That holds whoever is signed in, and ends with the while or a lock.
//! And whatever is presented meanwhile says so (`Showing::rests`), since the
//! document that hears their keys may be another by then.

pub mod card;
pub mod form;
pub mod menu;
pub mod page;
pub mod port;

use std::collections::{BTreeSet, VecDeque};
use std::sync::Arc;

use prima::identity::grammar::Home;
use prima::json::Value;
use prima::link::is_private_host;
use prima::secret::eq_ct;
use prima::{CardId, Class, GateRejection, b64};
use zeroize::Zeroizing;

use crate::commands::Command;
use crate::keys::{Attended, CardFace, ConfirmRecord, HolderError, PresenceError, Standing};
use crate::lock::Keys;
use crate::outside::{Draw, Millis, Steady, Tries};
use crate::refusals::{Fault, refused};
use crate::sync::frame::Answer;
use crate::wire::{Raw, Text};
use card::{Card, CardState, Verdict};
use form::{Form, MAX_FORM_CALLS};
use page::{Fact, MAX_TYPED_CHARS, NAME_CALL, Notice, Over, Page, Submit};
use port::{Asks, FromSystem, HomeFace, Showing, ToSystem, Why};

/// How long a presentation stands unchanged before a press on it counts.
pub const GUARD_MS: Millis = 400;

/// For how long after the system's prompt went unanswered its person counts
/// as typing for it. Their keys are heard by the document alone.
pub const TYPES_ON_MS: Millis = 10_000;

/// How many random bytes a presentation's token is.
pub const TOKEN_BYTES: usize = 32;

/// Which home a presentation is of, in which of its sessions.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Place {
    /// The one it is here by, and the address that its session is at.
    pub home: Home,
    pub at: Home,
    pub epoch: u64,
    pub face: HomeFace,
}

/// What is presented, where something else may not open over it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Busy {
    Card,
    Form,
    Question,
}

/// What is to be done, in the order given.
#[derive(Debug)]
pub enum Act {
    /// Makes the surface, whose document is this instance. Where it cannot
    /// be made, `Surface::failed` is told.
    Create(u64),
    /// Takes it away. `Surface::gone` is told once it is, and nothing is
    /// made in its place before.
    Destroy(u64),
    /// The surface could not be made, again and again. What waits for it
    /// waits on, and nothing is answered in its place.
    Unmade,
    Tell(ToSystem),
    /// Whether the host is asking something now.
    Open(bool),
    Settle(Settle),
    /// Asks for the person's presence. `Surface::decided` is told.
    Prompt(CardFace),
    /// Takes that prompt away.
    EndPrompt(u64),
    /// A page was sent. `Surface::finish` is told what came of it.
    Submitted {
        number: u64,
        submit: Submit,
    },
    /// Its person is at something else of the page than what they sent.
    Begins,
    /// A form calls its home. `Surface::came` is told what came of this, and
    /// of the three below.
    Call {
        asked: Asked,
        op: String,
        args: Raw,
    },
    /// The page that chooses a name for an account asks whether `name` is free.
    /// `Surface::came` is told.
    Looks {
        asked: Asked,
        name: String,
    },
    /// A form puts text on the clipboard.
    Copy {
        asked: Asked,
        text: Text,
    },
    /// To open the provider's page that this form's last answer named.
    Visit {
        asked: Asked,
    },
    /// The person signs out of their account on this device.
    SignOut {
        asked: Asked,
    },
    /// Its person has the device `device` of theirs removed at this home, of
    /// which a card told them: they sign for that.
    Remove {
        home: Home,
        device: String,
    },
    /// A question was answered.
    Answered {
        number: u64,
        yes: bool,
    },
    /// The page or the question `number` is to be presented by another
    /// document, which knows nothing of what the last one had asked for.
    Anew {
        number: u64,
    },
    /// A page or a question closed unanswered: by its person, by whoever asked
    /// for it, or as the surface was given up.
    Closed {
        number: u64,
    },
}

/// Something that a form asked for: in which presentation, of which page, and
/// under which number. Each presentation numbers its own from the first.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Asked {
    pub page: u64,
    pub showing: u64,
    pub id: u64,
}

/// A call of `system.settle`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Settle {
    pub home: Home,
    pub epoch: u64,
    pub card: CardId,
    pub revision: u64,
    pub verdict: Verdict,
    /// With *sign*: what the device's key signed.
    pub signed: Option<String>,
    /// What the card is called.
    pub title: String,
}

/// A call made in this app that waits for a card.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Waits {
    /// It was made anew for a card its person signed.
    pub again: bool,
    /// It is of what its person filled in to a form of CYFR's own, which is
    /// kept nowhere else.
    pub filled: bool,
}

enum Subject {
    Card(Card),
    Page {
        number: u64,
        page: Page,
    },
    Question {
        number: u64,
        asks: Asks,
        facts: Vec<Fact>,
    },
}

struct Item {
    place: Option<Place>,
    subject: Subject,
    /// Whether it goes before the list of the homes and a sign-in
    /// (`Surface::tell_page`).
    is_told: bool,
    /// What is said beside it once it is presented, where it waited as that came.
    says: Option<GateRejection>,
}

impl Item {
    fn new(place: Option<Place>, subject: Subject) -> Self {
        Self {
            place,
            subject,
            is_told: false,
            says: None,
        }
    }

    /// Whether it is the list of the homes, a sign-in, or what asks how they sign out,
    /// and says nothing that its person has to read while the system asks.
    fn is_own(&self) -> bool {
        let Subject::Page { page, .. } = &self.subject else {
            return false;
        };
        let is_own = matches!(
            page,
            Page::Homes { .. } | Page::SignIn(_) | Page::SignOut { .. }
        );
        is_own && !page.is_asked_over()
    }

    fn is_of(&self, home: &Home) -> bool {
        self.place.as_ref().is_some_and(|it| it.home == *home)
    }

    fn card(&self) -> Option<&Card> {
        match &self.subject {
            Subject::Card(card) => Some(card),
            Subject::Page { .. } | Subject::Question { .. } => None,
        }
    }

    /// Whether it is the card `card` of `home`.
    fn is_card(&self, home: &Home, card: CardId) -> bool {
        self.is_of(home) && self.card().is_some_and(|it| it.id == card)
    }

    /// The number a page or a question is known by.
    fn number(&self) -> Option<u64> {
        match self.subject {
            Subject::Card(_) => None,
            Subject::Page { number, .. } | Subject::Question { number, .. } => Some(number),
        }
    }

    /// Whether it says how something ended that its person had asked for.
    fn says_an_end(&self) -> bool {
        matches!(&self.subject, Subject::Page { page, .. } if page.says_an_end())
    }

    /// Of a page that stands in for a card, before whoever may be typing for
    /// its prompt: whether it says that the card is asked again.
    fn stands_in(&mut self) -> Option<&mut bool> {
        match &mut self.subject {
            Subject::Page {
                page: Page::Notice(Notice::Lost { again, .. }),
                ..
            } => Some(again),
            Subject::Page { .. } | Subject::Card(_) | Subject::Question { .. } => None,
        }
    }

    /// The device is locked, and nothing that is shown once stands over that.
    fn locks(&mut self) {
        if let Subject::Page {
            page: Page::Form(form),
            ..
        } = &mut self.subject
        {
            form.locks();
        }
    }

    /// Whether it only says that something is at work.
    fn is_at_work(&self) -> bool {
        matches!(
            self.subject,
            Subject::Page {
                page: Page::Works { .. },
                ..
            }
        )
    }
}

/// A sign that was taken and is not signed yet. Its `standing` falls with
/// it, and with that every presence that was given for it.
struct Decision {
    number: u64,
    record: ConfirmRecord,
    #[expect(
        dead_code,
        reason = "it says that the decision stands by not being dropped"
    )]
    standing: Standing,
}

enum Stage {
    Guarded {
        until: Steady,
    },
    Armed,
    Deciding(Box<Decision>),
    Settling(Verdict),
    /// It is over, and stands only so that what comes of it takes its place
    /// in the same window: until that is to be shown, and no longer than
    /// `until`. A card is so that a call of this app waits for, once its home
    /// has the signature, and a page that ended for a card which is not here
    /// yet. Nothing else takes its place: whatever waits besides is another
    /// matter, and is shown once this is over. Nothing is pressed on it but
    /// that its person is done with it, and it is asked nowhere again.
    Carried {
        until: Steady,
        /// The card that takes its place, where it is one and was not here
        /// yet.
        follows: Option<(Home, CardId)>,
    },
    /// A page's submission is being carried out.
    Working,
}

/// The longest that something stands which is over, for what comes of it to
/// take its place in the same window. What a call is at is said once it has
/// been at it so long.
pub const CARRIED_MS: Millis = 1_000;

/// What takes the place of something that stood for it.
#[derive(Debug, Clone, Copy)]
pub enum Next {
    /// The page of this number.
    Page(u64),
    /// Another card of the same home.
    Card(CardId),
}

/// A press as the container that takes it reports it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Input {
    /// A button or a key went down on the control of a verdict. A held key
    /// repeats.
    Down {
        on: Verdict,
        repeats: bool,
    },
    Up {
        on: Verdict,
    },
}

/// The last press of a presentation, where its container reports presses.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Press {
    /// None was reported: the document holds its presses to the rule itself.
    Unseen,
    /// One began on this control while armed.
    Held(Verdict),
    /// It ended there too, with no transition between.
    Whole(Verdict),
    Spoiled,
}

/// What a form asked for in this presentation: the last number it used, and
/// those that are not answered yet.
#[derive(Default)]
struct Calls {
    last: u64,
    open: BTreeSet<u64>,
}

struct Shown {
    item: Item,
    /// Its number among all presentations.
    seq: u64,
    token: String,
    /// How often it was armed. An answer counts under the last of them alone: one
    /// that was given before something came between may arrive however late.
    arms: u64,
    stage: Stage,
    press: Press,
    calls: Calls,
    /// Its document says that its person typed something which goes with it,
    /// and that they were not told so.
    typed: bool,
    /// Until when they have not had the time to read that, where the host had
    /// them told.
    unread: Steady,
}

impl Shown {
    /// Whether its token can still be spent.
    fn is_live(&self) -> bool {
        matches!(self.stage, Stage::Guarded { .. } | Stage::Armed)
    }

    fn is_carried(&self) -> bool {
        matches!(self.stage, Stage::Carried { .. })
    }

    /// Whether what was said under its `nth` arming counts.
    fn is_armed(&self, nth: u64) -> bool {
        matches!(self.stage, Stage::Armed) && self.arms == nth
    }

    /// The home has the signature of this card. Where a call of this app
    /// waits for it (`is_own`), it stands until what came of that call is to
    /// be shown, and answers whether it does.
    fn carries(&mut self, is_own: bool, now: Steady) -> bool {
        let carries = is_own && matches!(self.stage, Stage::Settling(Verdict::Sign));
        if carries {
            self.stage = Stage::Carried {
                until: now + CARRIED_MS,
                follows: None,
            };
        }
        carries
    }

    /// The same of what stands, and nothing sent from it is being carried out.
    fn is_own(&self) -> bool {
        self.item.is_own() && !matches!(self.stage, Stage::Working)
    }

    /// The form that is presented, by its page's number.
    fn form(&self) -> Option<(u64, Form)> {
        match &self.item.subject {
            Subject::Page {
                number,
                page: Page::Form(shown),
            } => Some((*number, shown.form)),
            Subject::Page { .. } | Subject::Card(_) | Subject::Question { .. } => None,
        }
    }

    /// The one thing that the page which chooses a name for an account calls for while
    /// it stands: whether one is free. They type meanwhile, and nothing is done by it.
    fn looks(&mut self, said: &FromSystem) -> Option<Act> {
        let Subject::Page {
            number: page,
            page: of,
        } = &self.item.subject
        else {
            return None;
        };
        let (page, showing) = (*page, self.seq);
        let FromSystem::Call { id, op, args, .. } = said else {
            return None;
        };
        if !of.asks_for_a_name() {
            return None;
        }
        let args = args.value();
        let name = args.get("name").and_then(Value::as_text);
        let name = name.filter(|it| op == NAME_CALL && it.chars().count() <= MAX_TYPED_CHARS);
        let taken = match name {
            Some(_) => self.takes(*id, false),
            None => Err(Fault::KernelOnly.rejection()),
        };
        let asked = Asked {
            page,
            showing,
            id: *id,
        };
        Some(match (taken, name) {
            (Ok(()), Some(name)) => Act::Looks {
                asked,
                name: name.to_owned(),
            },
            (Err(refusal), _) => Act::Tell(self.ret(*id, Err(refusal))),
            (Ok(()), None) => return None,
        })
    }

    /// What a form asks for while it stands, each answered under its number.
    /// Of a page that is no form it is dropped, but for the one that looks for a name,
    /// and a call is held to the form's own row.
    fn asks(&mut self, said: FromSystem, is_armed: bool) -> Option<Act> {
        let Some((page, form)) = self.form() else {
            return self.looks(&said);
        };
        let showing = self.seq;
        let asked = |id| Asked { page, showing, id };
        let (id, taken, act) = match said {
            FromSystem::Call { id, op, args, .. } => {
                let taken = match form.operation(&op) {
                    Some(it) => self.takes(id, !it.reads && !is_armed),
                    None => Err(Fault::KernelOnly.rejection()),
                };
                let asked = asked(id);
                (id, taken, Act::Call { asked, op, args })
            }
            FromSystem::Copy { id, text, .. } => {
                let asked = asked(id);
                (id, self.takes(id, !is_armed), Act::Copy { asked, text })
            }
            FromSystem::Visit { id, .. } => {
                let asked = asked(id);
                (id, self.takes(id, !is_armed), Act::Visit { asked })
            }
            FromSystem::SignOut { id, .. } => {
                let taken = match form {
                    Form::Security => self.takes(id, !is_armed),
                    Form::Secret | Form::Pair | Form::Share => Err(Fault::KernelOnly.rejection()),
                };
                (id, taken, Act::SignOut { asked: asked(id) })
            }
            FromSystem::Verdict { .. }
            | FromSystem::Submit { .. }
            | FromSystem::Answer { .. }
            | FromSystem::Closed { .. }
            | FromSystem::Removes { .. }
            | FromSystem::Typed { .. }
            | FromSystem::Begins { .. } => return None,
        };
        Some(match taken {
            Ok(()) => act,
            Err(refusal) => Act::Tell(self.ret(id, Err(refusal))),
        })
    }

    fn ret(&self, id: u64, answer: Answer) -> ToSystem {
        ToSystem::Ret {
            token: self.token.clone(),
            id,
            came: answer.into(),
        }
    }

    /// Takes the number `id` of a form's call, and refuses it where the guard holds
    /// what it does.
    fn takes(&mut self, id: u64, is_held: bool) -> Result<(), GateRejection> {
        if id <= self.calls.last {
            return Err(Fault::NumberReused.rejection());
        }
        self.calls.last = id;
        if is_held {
            return Err(guarded());
        }
        if self.calls.open.len() >= MAX_FORM_CALLS {
            return Err(Fault::Busy.rejection());
        }
        self.calls.open.insert(id);
        Ok(())
    }
}

/// Cards, each by the home that asks it.
#[derive(Default)]
struct Cards(Vec<(Home, CardId)>);

impl Cards {
    fn has(&self, item: &Item) -> bool {
        self.0.iter().any(|(home, card)| item.is_card(home, *card))
    }

    /// Lists the card, and answers whether it was not listed before.
    fn put(&mut self, home: &Home, card: CardId) -> bool {
        let is_new = !self.0.iter().any(|it| it.0 == *home && it.1 == card);
        if is_new {
            self.0.push((home.clone(), card));
        }
        is_new
    }

    /// Lists the card no more, and answers whether it was listed.
    fn take(&mut self, home: &Home, card: CardId) -> bool {
        let before = self.0.len();
        self.0.retain(|it| it.0 != *home || it.1 != card);
        self.0.len() < before
    }

    fn end(&mut self, home: &Home) {
        self.0.retain(|it| it.0 != *home);
    }
}

/// The surface itself: a window or a view of the platform's.
enum Document {
    None,
    /// It was asked for. `listens` once its document has handed over its
    /// channel.
    Up {
        number: u64,
        listens: bool,
    },
    /// It is being taken away, and is there until the platform says that it
    /// is not. Its document is nobody by now.
    Going {
        number: u64,
    },
    /// It could not be made, and is tried again then.
    Later {
        until: Steady,
    },
    /// It is not tried again before something says that it may work now.
    Unmade,
}

pub struct Surface {
    draw: Arc<dyn Draw>,
    document: Document,
    /// Whether the window of the surface there is has the front, and with that the
    /// keyboard. One that was made just now has not.
    in_front: bool,
    /// Whether the surface there is was made before the window it is to be
    /// owned by. It goes as soon as what it presents can be shown anew.
    unowned: bool,
    tries: Tries,
    waiting: VecDeque<Item>,
    shown: Option<Shown>,
    /// The cards their person set aside. Each waits, and none is presented.
    aside: Cards,
    /// The cards that a call made in this app waits for. None of them is set
    /// aside: its person has just asked for it here.
    own: Cards,
    /// Those of them that are asked in the place of a card its person
    /// signed: what they signed for was not done.
    again: Cards,
    /// Those of them that go with what their person filled in to a form.
    filled: Cards,
    /// The cards its person signed and then did not show the system that they
    /// are there: they put its prompt off, or it went before they answered.
    unanswered: Cards,
    /// The cards that waited as their home's session ended and were not set
    /// aside. One begun elsewhere is not in the next: its person had taken it
    /// up.
    taken_up: Cards,
    /// Until when its person counts as typing for a prompt of the system's
    /// that is gone. They answer nothing here meanwhile.
    types_until: Option<Steady>,
    /// The homes that are out of reach now. No card of theirs is presented:
    /// an answer to it would only wait, and its person goes on with another
    /// home meanwhile.
    lost: Vec<Home>,
    /// The cards whose answer was on its way as their home went out of
    /// reach. None is asked again before that answer has come to something.
    answered: Cards,
    /// The homes whose session is over, and that have no other yet. What they
    /// had told waits for it: they may let this device in no more.
    over: Vec<Home>,
    /// The pages that were told to somebody who is signed in no more, and that
    /// stand while they may be typing for the system's prompt.
    left: Vec<u64>,
    /// Whether the device is locked, so that nobody can be before it.
    locked: bool,
    /// Whether its person closed the app's window, and nothing of the app is to
    /// be seen until they open it again.
    unseen: bool,
    /// The last number given to an instance, a presentation, a page, a
    /// question or a decision.
    last: u64,
}

impl Surface {
    pub fn new(draw: Arc<dyn Draw>) -> Self {
        Self {
            draw,
            document: Document::None,
            in_front: false,
            unowned: false,
            tries: Tries::default(),
            waiting: VecDeque::new(),
            shown: None,
            aside: Cards::default(),
            own: Cards::default(),
            again: Cards::default(),
            filled: Cards::default(),
            unanswered: Cards::default(),
            taken_up: Cards::default(),
            types_until: None,
            lost: Vec::new(),
            answered: Cards::default(),
            over: Vec::new(),
            left: Vec::new(),
            locked: false,
            unseen: false,
            last: 0,
        }
    }

    fn number(&mut self) -> u64 {
        self.last += 1;
        self.last
    }

    /// The instance of the document that may call, while there is one.
    pub fn instance(&self) -> Option<u64> {
        match self.document {
            Document::Up { number, .. } => Some(number),
            Document::None | Document::Going { .. } | Document::Later { .. } | Document::Unmade => {
                None
            }
        }
    }

    /// Whether there is a surface, or one will be made in its time. None is
    /// where nothing waits, and where it was given up.
    pub(crate) fn is_there(&self) -> bool {
        match self.document {
            Document::Up { .. } | Document::Going { .. } | Document::Later { .. } => true,
            Document::None | Document::Unmade => false,
        }
    }

    /// Whether its document has the page `number` now.
    pub(crate) fn has_up(&self, number: u64) -> bool {
        self.shown.as_ref().and_then(|it| it.item.number()) == Some(number)
    }

    /// Whether it was given up.
    pub(crate) fn is_unmade(&self) -> bool {
        matches!(self.document, Document::Unmade)
    }

    /// Whether the host is asking something. What only stands for what comes
    /// after it asks nothing.
    pub fn is_open(&self) -> bool {
        self.shown.as_ref().is_some_and(|it| !it.is_carried())
    }

    /// Whether the page that is before its person is one that `is_it` knows.
    pub fn shows(&self, is_it: impl Fn(&Page) -> bool) -> bool {
        let shown = self.shown.as_ref().map(|it| &it.item.subject);
        matches!(shown, Some(Subject::Page { page, .. }) if is_it(page))
    }

    /// The number of a page that `is_it` knows, where one is presented or is
    /// about to be.
    pub fn page(&self, is_it: impl Fn(&Page) -> bool) -> Option<u64> {
        let shown = self.shown.iter().map(|it| &it.item);
        shown
            .chain(&self.waiting)
            .find_map(|item| match &item.subject {
                Subject::Page { number, page } if is_it(page) => Some(*number),
                Subject::Page { .. } | Subject::Card(_) | Subject::Question { .. } => None,
            })
    }

    /// Whether the page `number` is one that says how something ended.
    pub(crate) fn says_an_end(&self, number: u64) -> bool {
        let mut items = self.shown.iter().map(|it| &it.item).chain(&self.waiting);
        items.any(|item| item.number() == Some(number) && item.says_an_end())
    }

    /// How many cards of `home` wait for their person.
    pub fn waiting(&self, home: &Home) -> usize {
        let shown = self.shown.iter().filter(|it| !it.is_carried());
        let shown = shown.map(|it| &it.item);
        shown
            .chain(&self.waiting)
            .filter(|it| it.is_of(home) && it.card().is_some())
            .count()
    }

    /// How many cards wait that were set aside, of every home but `home`.
    pub fn aside_beside(&self, home: &Home) -> usize {
        self.aside.0.iter().filter(|(of, _)| of != home).count()
    }

    /// How many cards wait that their person set aside.
    pub fn aside(&self) -> usize {
        self.aside.0.len()
    }

    /// What asks of its person now: each that is presented, or is to be without
    /// their doing anything for it. That something is at work keeps nobody
    /// waiting.
    fn asking(&self) -> impl Iterator<Item = &Item> {
        let shown = self.shown.iter().filter(|it| !it.is_carried());
        let shown = shown.map(|it| &it.item);
        let asks = |item: &&Item| !item.is_at_work() && !self.is_held(item);
        shown.chain(&self.waiting).filter(asks)
    }

    /// How many cards do.
    pub(crate) fn cards(&self) -> usize {
        self.asking().filter(|it| it.card().is_some()).count()
    }

    /// How much does that is no card.
    pub(crate) fn pages(&self) -> usize {
        self.asking().filter(|it| it.card().is_none()).count()
    }

    /// Whose the cards are that ask, or where none does whatever else does. What
    /// is the host's own is no home's.
    pub(crate) fn askers(&self) -> Vec<Option<Home>> {
        let asks_a_card = self.cards() > 0;
        let asks = self
            .asking()
            .filter(|it| it.card().is_some() == asks_a_card);
        let home = |it: &Item| it.place.as_ref().map(|place| place.home.clone());
        asks.map(home).collect()
    }

    /// Whether it cannot be presented now: what says how something ended, while
    /// the device is locked and until its home has a session; and a card that was
    /// set aside, whose home is out of reach, or whose answer is on its way.
    fn is_held(&self, item: &Item) -> bool {
        if item.says_an_end() {
            return self.locked || self.over.iter().any(|home| item.is_of(home));
        }
        let is_lost = self.lost.iter().any(|home| item.is_of(home));
        let held = self.aside.has(item) || self.answered.has(item) || is_lost;
        item.card().is_some() && held
    }

    /// Where what is presented next is: the first of what waits and can be, but
    /// for a card that a call made in this app waits for. That goes before the
    /// cards of whatever else is at work, however many it asks.
    fn next(&self) -> Option<usize> {
        let first = |is_it: &dyn Fn(&Item) -> bool| {
            let mut waiting = self.waiting.iter();
            waiting.position(|item| !self.is_held(item) && is_it(item))
        };
        let next = first(&|_| true)?;
        let own = || first(&|item| self.own.has(item));
        let is_card = self.waiting[next].card().is_some();
        is_card.then(own).flatten().or(Some(next))
    }

    /// What is presented or about to be, which nothing opens over. Where the
    /// surface was given up that is nothing: nobody has it before them.
    pub fn busy(&self) -> Option<Busy> {
        let item = self.asking().next().filter(|_| !self.is_unmade())?;
        Some(match item.subject {
            Subject::Card(_) => Busy::Card,
            Subject::Page { .. } => Busy::Form,
            Subject::Question { .. } => Busy::Question,
        })
    }

    /// Opens a page the application asked for, or refuses it because
    /// something is presented already. It is known by the number answered.
    pub fn open_page(
        &mut self,
        place: Place,
        page: Page,
        now: Steady,
    ) -> Result<(u64, Vec<Act>), Busy> {
        if let Some(busy) = self.busy() {
            return Err(busy);
        }
        Ok(self.queue_page(Some(place), page, now))
    }

    /// Opens a page the host itself has, once what is presented has ended
    /// and before anything else that waits.
    pub fn queue_page(&mut self, place: Option<Place>, page: Page, now: Steady) -> (u64, Vec<Act>) {
        let number = self.number();
        let subject = Subject::Page { number, page };
        self.waiting.push_front(Item::new(place, subject));
        self.is_asked_for();
        (number, self.advance(now))
    }

    /// Opens a page that is only read, and at once where the list of the homes
    /// or a sign-in stands, which is there again after it: whoever leaves from
    /// there would never have read it. It waits for anything else, and also there
    /// for as long as the system asks over that page.
    pub fn tell_page(&mut self, page: Page, now: Steady) -> (u64, Vec<Act>) {
        let number = self.number();
        let subject = Subject::Page { number, page };
        self.waiting.push_front(Item {
            is_told: true,
            ..Item::new(None, subject)
        });
        let acts = if let Some(shown) = self.shown.take_if(|shown| shown.is_own()) {
            let item = self.after_what_is_told(shown.item);
            self.again(&shown.token, item, now)
        } else {
            self.is_asked_for();
            self.advance(now)
        };
        (number, acts)
    }

    /// What goes in the place of `item`: what is to be told before it, where
    /// something is, and then `item` waits. Else itself.
    fn after_what_is_told(&mut self, item: Item) -> Item {
        let told = self.waiting.iter().position(|it| it.is_told);
        let told = told.filter(|_| item.is_own());
        let Some(told) = told.and_then(|at| self.waiting.remove(at)) else {
            return item;
        };
        self.waiting.push_front(item);
        told
    }

    /// Opens a page at once, before whatever stands there and is there again
    /// after it. None where that cannot be: a form's document holds what is
    /// typed in it, and what is being carried out is not interrupted.
    pub fn page_first(&mut self, page: Page, now: Steady) -> Option<(u64, Vec<Act>)> {
        // What only stands is over by that: its person asks for something
        // else, which is shown as after anything that closed.
        if self.shown.as_ref().is_some_and(Shown::is_carried) {
            let number = self.number();
            let subject = Subject::Page { number, page };
            let place = None;
            self.waiting.push_front(Item::new(place, subject));
            return Some((number, self.carried_is_over(now)));
        }
        let gives_way = |shown: &Shown| shown.is_live() && shown.form().is_none();
        let stands = self.shown.as_ref().is_none_or(gives_way);
        stands.then(|| self.page_before(page, gives_way, now))
    }

    fn page_before(
        &mut self,
        page: Page,
        gives_way: impl Fn(&Shown) -> bool,
        now: Steady,
    ) -> (u64, Vec<Act>) {
        let Some(shown) = self.shown.take_if(|shown| gives_way(shown)) else {
            return self.queue_page(None, page, now);
        };
        self.waiting.push_front(shown.item);
        let number = self.number();
        let subject = Subject::Page { number, page };
        (
            number,
            self.again(&shown.token, Item::new(None, subject), now),
        )
    }

    /// Asks a question the application's request raises.
    pub fn ask(
        &mut self,
        place: Place,
        asks: Asks,
        facts: Vec<Fact>,
        now: Steady,
    ) -> Result<(u64, Vec<Act>), Busy> {
        if let Some(busy) = self.busy() {
            return Err(busy);
        }
        let number = self.number();
        let subject = Subject::Question {
            number,
            asks,
            facts,
        };
        let place = Some(place);
        self.waiting.push_front(Item::new(place, subject));
        self.is_asked_for();
        Ok((number, self.advance(now)))
    }

    /// A page says something else now: it is presented anew. One that says
    /// what it said stands as it is, unless whoever sent something from it
    /// waits to hear.
    pub fn replace_page(&mut self, number: u64, page: Page, now: Steady) -> Vec<Act> {
        let stands = self.shown.as_ref().is_some_and(|shown| {
            let says = |subject: &Subject| matches!(subject, Subject::Page { number: its, page: it } if *its == number && *it == page);
            says(&shown.item.subject) && !matches!(shown.stage, Stage::Working)
        });
        if stands {
            return Vec::new();
        }
        self.page_anew(number, page, now)
    }

    /// The same, also where it says what it said: no answer that is under way to it
    /// counts.
    pub fn page_anew(&mut self, number: u64, page: Page, now: Steady) -> Vec<Act> {
        let is_it = |item: &Item| item.number() == Some(number);
        if let Some(item) = self.waiting.iter_mut().find(|item| is_it(item)) {
            item.subject = Subject::Page { number, page };
            return Vec::new();
        }
        let Some(shown) = self.shown.take_if(|shown| is_it(&shown.item)) else {
            return Vec::new();
        };
        let item = Item {
            subject: Subject::Page { number, page },
            ..shown.item
        };
        let item = self.after_what_is_told(item);
        self.again(&shown.token, item, now)
    }

    /// The page `number` says `page` on its own document by now, and has to
    /// wherever it is presented anew.
    pub fn becomes(&mut self, number: u64, page: Page) {
        let is_it = |shown: &&mut Shown| shown.item.number() == Some(number);
        if let Some(shown) = self.shown.as_mut().filter(is_it) {
            shown.item.subject = Subject::Page { number, page };
        }
    }

    /// What was submitted was not done: the page is presented anew, and says
    /// why not. One that has said so stands as it is, with what its person
    /// typed since, and says this now. One that waits says it once it is there.
    pub fn finish(&mut self, number: u64, why: GateRejection, now: Steady) -> Vec<Act> {
        let is_it = |shown: &Shown| shown.item.number() == Some(number);
        let works = |shown: &mut Shown| is_it(shown) && matches!(shown.stage, Stage::Working);
        if let Some(shown) = self.shown.take_if(works) {
            return self.again_saying(&shown.token, shown.item, why, now);
        }
        if let Some(item) = self
            .waiting
            .iter_mut()
            .find(|it| it.number() == Some(number))
        {
            item.says = Some(why);
            return Vec::new();
        }
        let stands = self.shown.as_ref().is_some_and(is_it);
        let said = stands.then(|| self.say(None, why)).flatten();
        said.into_iter().collect()
    }

    /// The page `number` has done what it was for, and closes.
    pub fn close(&mut self, number: u64, now: Steady) -> Vec<Act> {
        self.waiting.retain(|item| item.number() != Some(number));
        let is_it = |shown: &mut Shown| shown.item.number() == Some(number);
        match self.shown.take_if(is_it) {
            Some(shown) => self.closed(&shown.token, Why::Answered, now),
            None => self.advance(now),
        }
    }

    /// The page `number` has ended for the card `card` of `home`, which is
    /// asked in its place. Where that card is not here yet the page stands
    /// until it is, so that the window stays, and for a moment at the longest.
    pub fn yields(&mut self, number: u64, home: &Home, card: CardId, now: Steady) -> Vec<Act> {
        self.waiting.retain(|item| item.number() != Some(number));
        let is_it = |shown: &&mut Shown| shown.item.number() == Some(number);
        let Some(shown) = self.shown.as_mut().filter(is_it) else {
            return self.advance(now);
        };
        shown.stage = Stage::Carried {
            until: now + CARRIED_MS,
            follows: Some((home.clone(), card)),
        };
        self.follows(now)
    }

    /// What the card `card` of `home` is for came to something that waits to
    /// be shown: the page `next`, or another card that is asked for the same.
    /// Where that card was signed and stands for it, or a page stands that
    /// ended for that card, this takes its place in the window.
    pub fn comes_of(&mut self, home: &Home, card: CardId, next: Next, now: Steady) -> Vec<Act> {
        let stands = |shown: &mut Shown| match &mut shown.stage {
            Stage::Carried { follows, .. } => {
                let is_for = follows
                    .as_ref()
                    .is_some_and(|(of, it)| of == home && *it == card);
                let is_it = is_for || shown.item.is_card(home, card);
                if let (true, Next::Card(other)) = (is_it, next) {
                    *follows = Some((home.clone(), other));
                }
                is_it
            }
            _ => false,
        };
        if !self.shown.as_mut().is_some_and(stands) {
            return Vec::new();
        }
        let Next::Page(number) = next else {
            return self.follows(now);
        };
        let is_it = |item: &Item| item.number() == Some(number) && !self.is_held(item);
        match self.waiting.iter().position(is_it) {
            Some(at) => self.succeeds(at, now),
            None => Vec::new(),
        }
    }

    /// Has the card take its place that what stands there was to be followed
    /// by, once it waits and can be presented.
    fn follows(&mut self, now: Steady) -> Vec<Act> {
        let Some(Stage::Carried {
            follows: Some((home, card)),
            ..
        }) = self.shown.as_ref().map(|it| &it.stage)
        else {
            return Vec::new();
        };
        let is_it = |item: &Item| item.is_card(home, *card) && !self.is_held(item);
        match self.waiting.iter().position(is_it) {
            Some(at) => self.succeeds(at, now),
            None => Vec::new(),
        }
    }

    /// What waits at `at` takes the place of what stood for it, in the same
    /// window: that stands on its document until this is told.
    fn succeeds(&mut self, at: usize, now: Steady) -> Vec<Act> {
        let Some(shown) = self.shown.take_if(|shown| shown.is_carried()) else {
            return Vec::new();
        };
        match self.waiting.remove(at) {
            Some(item) => self.again(&shown.token, item, now),
            None => self.closed(&shown.token, Why::Answered, now),
        }
    }

    /// What something that a form asked for came to. Where the presentation
    /// that asked is gone nobody is told, also where its page is presented
    /// anew since.
    pub fn came(&mut self, asked: Asked, answer: Answer) -> Option<ToSystem> {
        let shown = self.shown.as_mut()?;
        let waits = shown.seq == asked.showing && shown.calls.open.remove(&asked.id);
        waits.then(|| shown.ret(asked.id, answer))
    }

    /// What the form `number` follows said something, or is `lost` for now.
    pub fn changes(&self, number: u64, lost: bool) -> Option<ToSystem> {
        let shown = self.shown.as_ref()?;
        (shown.item.number() == Some(number)).then(|| ToSystem::Changes {
            token: shown.token.clone(),
            lost,
        })
    }

    /// An item of the cards' stream: a card that waits, or what became of
    /// one.
    pub fn card(&mut self, place: Place, card: Card, now: Steady) -> Vec<Act> {
        let (home, id, revision) = (place.home.clone(), card.id, card.revision);
        let is_it = |item: &Item| item.is_of(&home) && item.card().is_some_and(|it| it.id == id);
        if !card.waits() {
            self.aside.take(&home, id);
            let was_own = self.own.take(&home, id);
            self.again.take(&home, id);
            self.filled.take(&home, id);
            self.unanswered.take(&home, id);
            self.taken_up.take(&home, id);
            self.answered.take(&home, id);
            self.waiting.retain(|item| !is_it(item));
            let signed = card.state == CardState::Settled && card.verdict == Some(Verdict::Sign);
            let Some(shown) = self.shown.as_mut().filter(|shown| is_it(&shown.item)) else {
                return Vec::new();
            };
            // Its home may say first by the card itself that it has the
            // signature: it stands as it does where the call says so.
            if shown.is_carried() || (signed && shown.carries(was_own, now)) {
                return self.advance(now);
            }
            let why = ended(&card, &shown.stage);
            self.tells_over(place, card, why);
            return self.end(why, now);
        }
        let is_older = |item: &Item| item.card().is_some_and(|it| it.revision < revision);
        let item = Item::new(Some(place), Subject::Card(card));
        if let Some(shown) = self.shown.as_ref().filter(|shown| is_it(&shown.item)) {
            if !is_older(&shown.item) {
                return Vec::new();
            }
            // Nothing replaces one that is deciding or settling: what it
            // became waits its turn.
            if shown.is_live() {
                self.waiting.push_front(item);
                return self.end(Why::Replaced, now);
            }
        }
        // What is to be signed and was begun elsewhere, in a browser or on
        // another device, does not come up by itself: it starts set aside,
        // counted, and may be signed here once its person takes it up.
        let is_known =
            self.shown.iter().map(|it| &it.item).any(&is_it) || self.waiting.iter().any(&is_it);
        let is_wanted = self.taken_up.take(&home, id) || self.own.has(&item);
        if !is_known && item.card().is_some_and(Card::is_signed) && !is_wanted {
            self.aside.put(&home, id);
        }
        match self.waiting.iter_mut().find(|item| is_it(item)) {
            Some(held) if is_older(held) => {
                // What was answered is another question now.
                self.answered.take(&home, id);
                *held = item;
            }
            Some(_) => {}
            None => self.waiting.push_back(item),
        }
        let follows = self.follows(now);
        match follows.is_empty() {
            true => self.advance(now),
            false => follows,
        }
    }

    /// What settling the card `card` of `home` came to, which was presented.
    pub fn settled(
        &mut self,
        home: &Home,
        card: CardId,
        came: Result<(), GateRejection>,
        now: Steady,
    ) -> Vec<Act> {
        let is_it = |shown: &mut Shown| {
            shown.item.is_card(home, card) && matches!(shown.stage, Stage::Settling(_))
        };
        let Some(mut shown) = self.shown.take_if(is_it) else {
            // It was taken down as its home went out of reach. Where the
            // home did not take the answer, the card is asked again.
            let again = came.is_err_and(|why| !is_over(&why));
            return match again && self.answered.take(home, card) {
                true => self.advance(now),
                false => Vec::new(),
            };
        };
        let is_own = self.own.has(&shown.item);
        match came {
            Ok(()) if shown.carries(is_own, now) => {
                self.shown = Some(shown);
                // Something may wait to take its place already.
                self.advance(now)
            }
            Ok(()) => self.closed(&shown.token, Why::Answered, now),
            // The card is another by now, and comes again as it is: nothing
            // is said of the one that was. Where what it became waits
            // already, that is asked; until it comes, this one is.
            Err(why) if why.refusal().reason.as_str() == CHANGED => {
                let is_it = |item: &Item| {
                    let place = shown.item.place.as_ref();
                    place.is_some_and(|place| item.is_card(&place.home, card))
                };
                if self.waiting.iter().any(is_it) {
                    self.closed(&shown.token, Why::Replaced, now)
                } else {
                    self.again(&shown.token, shown.item, now)
                }
            }
            // It is over, and the home says how: answered, run out or taken
            // back. Its own words are said, and no guess at them.
            Err(why) if is_over(&why) => {
                if let Some(card) = shown.item.card() {
                    let (title, says) = (card.title.clone(), why.refusal().message.to_string());
                    self.notice(shown.item.place.clone(), Notice::Late { title, says });
                }
                self.closed(&shown.token, Why::SettledElsewhere, now)
            }
            Err(why) => self.again_saying(&shown.token, shown.item, why, now),
        }
    }

    /// Its person takes up again every card they set aside, the first of
    /// them first.
    pub fn resume(&mut self, now: Steady) -> Vec<Act> {
        self.aside = Cards::default();
        self.is_asked_for();
        self.advance(now)
    }

    /// A call made in this app came to wait for the card `card` of `home`.
    /// The card is set aside no more, and where it is presented it is so
    /// anew, as one that cannot be.
    pub fn own(&mut self, home: &Home, card: CardId, waits: Waits, now: Steady) -> Vec<Act> {
        let is_new = self.own.put(home, card);
        if waits.again {
            self.again.put(home, card);
        }
        if waits.filled {
            self.filled.put(home, card);
        }
        let was_aside = self.aside.take(home, card);
        let is_it = |shown: &mut Shown| shown.is_live() && shown.item.is_card(home, card);
        match self.shown.take_if(|shown| is_new && is_it(shown)) {
            Some(shown) => self.again(&shown.token, shown.item, now),
            None if was_aside => self.advance(now),
            None => Vec::new(),
        }
    }

    /// The document of `instance` hands over its channel. It is known by the
    /// instance alone, and once: a second time, from it or from any other,
    /// the surface is torn down.
    pub fn listen(&mut self, instance: u64, now: Steady) -> Vec<Act> {
        match &mut self.document {
            Document::Up { number, listens } if *number == instance && !*listens => {
                *listens = true;
                self.advance(now)
            }
            Document::Up { number, .. } => {
                let number = *number;
                self.document = Document::Going { number };
                let mut acts = self.unanswerable(now);
                acts.push(Act::Destroy(number));
                acts
            }
            // One that is being taken away is nobody, whatever it says.
            Document::None | Document::Going { .. } | Document::Later { .. } | Document::Unmade => {
                Vec::new()
            }
        }
    }

    /// Its person closes the window of `instance` itself, whatever its document
    /// says or still can say, and `gone` is told next. A page or a question
    /// has closed by that. A card is set aside where it can be, and else is
    /// asked again in a window of its own. The guard has no part in it: it
    /// keeps a press from what came beneath it on the page, and that very
    /// press on the window's frame may take the focus from the page.
    pub fn dismissed(&mut self, instance: u64, now: Steady) -> Vec<Act> {
        match self.document {
            Document::Up { number, listens } if number == instance => {
                if listens {
                    self.document = Document::Going { number };
                }
            }
            Document::None
            | Document::Up { .. }
            | Document::Going { .. }
            | Document::Later { .. }
            | Document::Unmade => return Vec::new(),
        }
        let Some(shown) = self.shown.take() else {
            // It showed nothing yet. A page that was to come closes all the
            // same, and a card waits, which nobody has seen.
            let is_page = |at: &usize| self.waiting[*at].number().is_some();
            let page = self.next().filter(is_page);
            let closed = page.and_then(|at| self.waiting.remove(at)?.number());
            let closed = closed.map(|number| Act::Closed { number });
            return closed.into_iter().collect();
        };
        // It is a press of theirs: nothing else is typed for any more.
        self.types_until = None;
        let mut acts = vec![Act::Open(false)];
        let settles = matches!(shown.stage, Stage::Settling(_));
        if shown.is_carried() {
            // It is over, and is asked nowhere again.
        } else if let Some(number) = shown.item.number() {
            acts.push(Act::Closed { number });
        } else if settles || self.own.has(&shown.item) {
            acts.extend(self.put_back(shown, now));
        } else {
            acts.extend(self.takes_away(&shown, now));
            self.set_aside(shown.item);
        }
        acts
    }

    /// Its person is about to close the window of `instance` itself. Where
    /// something they typed goes with it and they were not told so, the window
    /// stays and says that. Asked once more it goes (`dismissed`), whatever its
    /// document says or still can say.
    pub fn leaves(&mut self, instance: u64, now: Steady) -> Option<Vec<Act>> {
        let is_its =
            matches!(self.document, Document::Up { number, listens: true } if number == instance);
        // What is over has nothing that would go unsaid.
        let shown = self
            .shown
            .as_mut()
            .filter(|it| is_its && !it.is_carried())?;
        if now < shown.unread {
            return Some(Vec::new());
        }
        if !std::mem::take(&mut shown.typed) {
            return None;
        }
        shown.unread = now + GUARD_MS;
        let token = shown.token.clone();
        Some(vec![Act::Tell(ToSystem::Leaves { token })])
    }

    /// The surface of `instance` is gone, because it was to be or by itself:
    /// its page's process ended, or the system took it. Only now is another
    /// made, and what the one that ended by itself presented is presented
    /// there anew.
    pub fn gone(&mut self, instance: u64, now: Steady) -> Vec<Act> {
        match self.document {
            Document::Going { number } if number == instance => {
                self.document = Document::None;
                self.in_front = false;
                self.advance(now)
            }
            Document::Up { number, listens } if number == instance => {
                self.in_front = false;
                if !listens {
                    // It never came to be of use, as one that cannot be made.
                    return self.failed(instance, now);
                }
                let mut acts = self.unanswerable(now);
                let again = self.tries.fell(now);
                acts.extend(self.waits(again));
                acts
            }
            Document::None
            | Document::Up { .. }
            | Document::Going { .. }
            | Document::Later { .. }
            | Document::Unmade => Vec::new(),
        }
    }

    /// The surface of `instance` could not be made. It is tried again later
    /// and each time after longer, and a few times at the most.
    pub fn failed(&mut self, instance: u64, now: Steady) -> Vec<Act> {
        if self.instance() != Some(instance) {
            return Vec::new();
        }
        let again = self.tries.again(now);
        self.waits(again)
    }

    /// There is no surface now. What is to be shown on one waits until
    /// `again`, or where there is none until something says that it may work.
    fn waits(&mut self, again: Option<Steady>) -> Vec<Act> {
        if let Some(until) = again {
            self.document = match self.next() {
                Some(_) => Document::Later { until },
                None => Document::None,
            };
            return Vec::new();
        }
        self.document = Document::Unmade;
        // Whoever asked for a page or a question is not kept waiting for a
        // surface there is none of. A card waits: it is its home's.
        let mut acts = vec![Act::Unmade];
        self.waiting.retain(|item| {
            let number = item.number();
            acts.extend(number.map(|number| Act::Closed { number }));
            number.is_none()
        });
        acts
    }

    /// The window the surface is owned by and modal to is another now, or out of
    /// its person's sight. A platform takes an owner only as a window is made, so
    /// the surface is made anew, at once or as they open the app: what it presents
    /// is shown again there, guarded. Nothing interrupts a decision, a settlement
    /// or a submission: the surface goes once that has ended.
    pub fn owned_anew(&mut self, now: Steady) -> Vec<Act> {
        let Document::Up { number, .. } = self.document else {
            return Vec::new();
        };
        if self.shown.as_ref().is_some_and(|shown| !shown.is_live()) {
            self.unowned = true;
            return Vec::new();
        }
        let mut acts = self.unanswerable(now);
        self.unowned = false;
        if self.next().is_none() {
            acts.extend(self.advance(now));
            return acts;
        }
        self.document = Document::Going { number };
        acts.push(Act::Destroy(number));
        acts
    }

    /// Something says that what failed may work now.
    pub fn wake(&mut self, now: Steady) -> Vec<Act> {
        match self.document {
            Document::Later { .. } | Document::Unmade if self.tries.wakes(now) => {
                self.document = Document::None;
                self.advance(now)
            }
            Document::None
            | Document::Up { .. }
            | Document::Going { .. }
            | Document::Later { .. }
            | Document::Unmade => Vec::new(),
        }
    }

    /// Its person asked for something to be shown: a surface that was given up
    /// is tried once more for that.
    fn is_asked_for(&mut self) {
        if self.is_unmade() {
            self.document = Document::None;
        }
    }

    /// Its document is nobody any more: nothing it was given a token for can
    /// be answered, and nothing was by that. What it presented waits again.
    fn unanswerable(&mut self, now: Steady) -> Vec<Act> {
        let Some(shown) = self.shown.take() else {
            return Vec::new();
        };
        let mut acts = self.put_back(shown, now);
        acts.push(Act::Open(false));
        acts
    }

    /// What was presented waits again, first of all, and nothing is signed for
    /// it. A card whose answer is on its way is asked again only where its
    /// home does not take that.
    fn put_back(&mut self, shown: Shown, now: Steady) -> Vec<Act> {
        // One that stood only for what comes after it is over, and waits for
        // nothing.
        if shown.is_carried() {
            return Vec::new();
        }
        let settles = matches!(shown.stage, Stage::Settling(_));
        if let (true, Some(place), Some(card)) = (settles, &shown.item.place, shown.item.card()) {
            self.answered.put(&place.home, card.id);
        }
        let mut acts: Vec<Act> = self.takes_away(&shown, now).into_iter().collect();
        acts.extend(shown.item.number().map(|number| Act::Anew { number }));
        self.waiting.push_front(shown.item);
        acts
    }

    /// Its person sets the card `item` aside. It waits behind what was set
    /// aside before it.
    fn set_aside(&mut self, item: Item) {
        if let (Some(place), Some(card)) = (&item.place, item.card()) {
            self.aside.put(&place.home, card.id);
        }
        let behind = self.waiting.iter().rposition(|item| self.aside.has(item));
        self.waiting.insert(behind.map_or(0, |at| at + 1), item);
    }

    /// That something is at work is said only while nothing else is there to
    /// be shown, and ends for good as anything comes.
    fn gives_way(&mut self) -> Vec<Act> {
        if self.asking().next().is_none() {
            return Vec::new();
        }
        let mut acts = Vec::new();
        let mut ends = |item: &Item| {
            let number = item.number().filter(|_| item.is_at_work());
            acts.extend(number.map(|number| Act::Closed { number }));
            number.is_some()
        };
        self.waiting.retain(|item| !ends(item));
        if let Some(shown) = self.shown.take_if(|shown| ends(&shown.item)) {
            acts.push(Act::Tell(ToSystem::Close {
                token: shown.token,
                why: Why::Replaced,
            }));
        }
        acts
    }

    /// Presents what waits, making the surface first where there is none,
    /// and takes the surface away once nothing does.
    fn advance(&mut self, now: Steady) -> Vec<Act> {
        // What stands for what comes after it has its place until that comes
        // or its moment is over. Whatever else waits is shown after it.
        if self.shown.as_ref().is_some_and(Shown::is_carried) {
            return Vec::new();
        }
        let mut acts = self.gives_way();
        if self.shown.is_none() {
            acts.extend(self.presents(now));
        }
        acts
    }

    fn presents(&mut self, now: Steady) -> Vec<Act> {
        match self.document {
            Document::Up { number, .. } if self.next().is_none() || self.unowned => {
                self.unowned = false;
                self.document = Document::Going { number };
                vec![Act::Destroy(number)]
            }
            Document::None if self.next().is_some() && !self.unseen => {
                let number = self.number();
                self.document = Document::Up {
                    number,
                    listens: false,
                };
                vec![Act::Create(number)]
            }
            Document::Up { listens: true, .. } => {
                let next = self.next().and_then(|at| self.waiting.remove(at));
                match next {
                    Some(item) => {
                        let mut acts = vec![Act::Open(true)];
                        acts.extend(self.present(item, now));
                        acts
                    }
                    None => Vec::new(),
                }
            }
            Document::None
            | Document::Up { .. }
            | Document::Going { .. }
            | Document::Later { .. }
            | Document::Unmade => Vec::new(),
        }
    }

    /// A new presentation of `item`, under a token of its own.
    fn present(&mut self, mut item: Item, now: Steady) -> Vec<Act> {
        let token = b64::encode_url(&self.draw.bytes::<TOKEN_BYTES>());
        let seq = self.number();
        let showing = Showing {
            token: token.clone(),
            seq,
            home: item.place.as_ref().map(|it| it.face.clone()),
            rests: self.types_on(now),
        };
        let told = match &item.subject {
            Subject::Card(card) => ToSystem::Card {
                showing,
                card: card.clone(),
                own: self.own.has(&item),
                again: self.again.has(&item),
                filled: self.filled.has(&item),
            },
            Subject::Page { page, .. } => ToSystem::Page {
                showing,
                page: page.clone(),
            },
            Subject::Question { asks, facts, .. } => ToSystem::Ask {
                showing,
                ask: *asks,
                facts: facts.clone(),
            },
        };
        let is_unanswered = self.unanswered.has(&item);
        let says = item.says.take();
        self.shown = Some(Shown {
            item,
            seq,
            token,
            arms: 0,
            stage: Stage::Guarded {
                until: now + GUARD_MS,
            },
            press: Press::Unseen,
            calls: Calls::default(),
            typed: false,
            unread: 0,
        });
        let mut acts = vec![Act::Tell(told)];
        if is_unanswered {
            acts.extend(self.say(None, unanswered()));
        }
        acts.extend(says.and_then(|why| self.say(None, why)));
        acts
    }

    /// The home is reached now, or is not. While it is not, its card that is
    /// presented is taken down, whatever its person was doing with it, and
    /// waits with the others of that home: nothing is signed for it, and an
    /// answer that was on its way stays so. Reached again, they are asked.
    /// Where the system was asking whether its person is there, that is said:
    /// its prompt goes from before them, and what they type for it goes on.
    pub fn reaches(&mut self, home: &Home, is: bool, now: Steady) -> Vec<Act> {
        self.lost.retain(|it| it != home);
        if is {
            self.over.retain(|it| it != home);
            return self.advance(now);
        }
        self.lost.push(home.clone());
        if let Some(mut acts) = self.carried_of(home) {
            acts.extend(self.advance(now));
            return acts;
        }
        let is_its = |shown: &mut Shown| shown.item.is_of(home) && shown.item.card().is_some();
        match self.shown.take_if(is_its) {
            Some(shown) => self.taken_down(shown, now),
            None => Vec::new(),
        }
    }

    /// What was presented closes, and waits again.
    fn taken_down(&mut self, shown: Shown, now: Steady) -> Vec<Act> {
        let token = shown.token.clone();
        let place = shown.item.place.clone();
        let title = shown.item.card().map(|card| card.title.clone());
        let mut acts = self.put_back(shown, now);
        if let Some(title) = title.filter(|_| self.types_on(now)) {
            let again = true;
            self.notice(place, Notice::Lost { title, again });
        }
        acts.extend(self.closed(&token, Why::Withdrawn, now));
        acts
    }

    /// Whether its person counts as typing for a prompt that is gone.
    fn types_on(&self, now: Steady) -> bool {
        self.types_until.is_some_and(|until| now < until)
    }

    /// Takes the prompt away that `shown` has out, from before whoever may be
    /// typing for it. Its card says that nobody answered, wherever it is asked
    /// again.
    fn takes_away(&mut self, shown: &Shown, now: Steady) -> Option<Act> {
        let prompt = prompt_of(&shown.stage)?;
        if let (Some(place), Some(card)) = (&shown.item.place, shown.item.card()) {
            self.unanswered.put(&place.home, card.id);
        }
        // A device that is locked has a screen of its own to type to.
        self.types_until = (!self.locked).then_some(now + TYPES_ON_MS);
        Some(prompt)
    }

    /// The same thing presented anew, with a new token and its guard.
    fn again(&mut self, token: &str, item: Item, now: Steady) -> Vec<Act> {
        let close = ToSystem::Close {
            token: token.to_owned(),
            why: Why::Replaced,
        };
        if self.unowned {
            self.waiting.push_front(item);
            let mut acts = vec![Act::Tell(close), Act::Open(false)];
            acts.extend(self.advance(now));
            return acts;
        }
        let mut acts = vec![Act::Tell(close)];
        acts.extend(self.present(item, now));
        acts
    }

    fn again_saying(
        &mut self,
        token: &str,
        item: Item,
        refusal: GateRejection,
        now: Steady,
    ) -> Vec<Act> {
        let says = Some(refusal);
        self.again(token, Item { says, ..item }, now)
    }

    /// Whether its person typed something there that is not sent.
    pub(crate) fn is_typed(&self) -> bool {
        let shown = self.shown.as_ref();
        shown.is_some_and(|it| it.typed && !it.is_carried())
    }

    /// Has what is presented say something beside its answers.
    pub fn says(&self, what: GateRejection) -> Option<Act> {
        self.say(None, what)
    }

    fn say(&self, field: Option<&'static str>, refusal: GateRejection) -> Option<Act> {
        let token = self.shown.as_ref()?.token.clone();
        Some(Act::Tell(ToSystem::Say {
            token,
            field,
            refusal,
        }))
    }

    /// Takes down what is of `home` and stood for what comes after it, where
    /// something does: nothing comes of that home now.
    fn carried_of(&mut self, home: &Home) -> Option<Vec<Act>> {
        let is_it = |shown: &mut Shown| shown.is_carried() && shown.item.is_of(home);
        let shown = self.shown.take_if(is_it)?;
        let (token, why) = (shown.token, Why::Answered);
        Some(vec![
            Act::Tell(ToSystem::Close { token, why }),
            Act::Open(false),
        ])
    }

    /// What stood for what comes after it closes, and nothing took its place.
    /// Whatever else waits is shown as after anything that closed.
    fn carried_is_over(&mut self, now: Steady) -> Vec<Act> {
        match self.shown.take_if(|shown| shown.is_carried()) {
            Some(shown) => self.closed(&shown.token, Why::Answered, now),
            None => Vec::new(),
        }
    }

    /// What the card `card` of `home` was signed for is answered, and
    /// whatever says so waits to be shown: the card stands for it no longer.
    pub fn stands_no_more(&mut self, home: &Home, card: CardId, now: Steady) -> Vec<Act> {
        let is_it = |shown: &Shown| shown.is_carried() && shown.item.is_card(home, card);
        match self.shown.as_ref().is_some_and(is_it) {
            true => self.carried_is_over(now),
            false => Vec::new(),
        }
    }

    /// What was presented under `token` has closed.
    fn closed(&mut self, token: &str, why: Why, now: Steady) -> Vec<Act> {
        let token = token.to_owned();
        let mut acts = vec![Act::Tell(ToSystem::Close { token, why }), Act::Open(false)];
        acts.extend(self.advance(now));
        acts
    }

    /// Ends what is presented, whatever its person was doing.
    fn end(&mut self, why: Why, now: Steady) -> Vec<Act> {
        let Some(shown) = self.shown.take() else {
            return Vec::new();
        };
        let mut acts: Vec<Act> = self.takes_away(&shown, now).into_iter().collect();
        if let (Some(place), Some(card)) = (&shown.item.place, shown.item.card()) {
            self.unanswered.take(&place.home, card.id);
        }
        acts.extend(shown.item.number().map(|number| Act::Closed { number }));
        acts.extend(self.closed(&shown.token, why, now));
        acts
    }

    /// Has it said next that `card`, as its home ended it, is over, and `why`: its
    /// person was looking at it as it went. What they answered here they know.
    fn tells_over(&mut self, place: Place, card: Card, why: Why) {
        if why == Why::Answered {
            return;
        }
        let over = Over {
            title: card.title,
            why,
            verdict: card.verdict,
            answered_on: card.answered_on,
            undone: card.undone,
        };
        self.notice(Some(place), Notice::Card(Box::new(over)));
    }

    /// Has the page of one line `notice` presented next.
    fn notice(&mut self, place: Option<Place>, notice: Notice) {
        let number = self.number();
        let page = Page::Notice(notice);
        let subject = Subject::Page { number, page };
        self.waiting.push_front(Item::new(place, subject));
    }

    /// When `tick` has something to do, if nothing happens before.
    pub fn due(&self) -> Option<Steady> {
        let is_left = !self.left.is_empty();
        let goes = is_left.then(|| self.types_until.unwrap_or_default());
        let stage = self.shown.as_ref().map(|it| &it.stage);
        let begins = match (&self.document, stage) {
            (Document::Later { until }, _) | (_, Some(Stage::Carried { until, .. })) => {
                Some(*until)
            }
            (_, Some(Stage::Guarded { until })) => self.in_front.then_some(*until),
            _ => None,
        };
        goes.into_iter().chain(begins).min()
    }

    pub fn tick(&mut self, now: Steady) -> Vec<Act> {
        let gone = self.lets_go(now);
        if !gone.is_empty() {
            return gone;
        }
        if matches!(self.document, Document::Later { until } if now >= until) {
            self.document = Document::None;
            return self.advance(now);
        }
        let Some(shown) = &mut self.shown else {
            return Vec::new();
        };
        match &shown.stage {
            Stage::Guarded { until } if self.in_front && now >= *until => {
                shown.stage = Stage::Armed;
                shown.arms += 1;
                let (token, nth) = (shown.token.clone(), shown.arms);
                vec![Act::Tell(ToSystem::Arm { token, nth })]
            }
            // Nothing came to take its place in its time.
            Stage::Carried { until, .. } if now >= *until => self.carried_is_over(now),
            Stage::Guarded { .. }
            | Stage::Deciding(_)
            | Stage::Armed
            | Stage::Settling(_)
            | Stage::Carried { .. }
            | Stage::Working => Vec::new(),
        }
    }

    /// The window moved, was sized, covered or uncovered, or the app came back. A
    /// press that is under way counts for nothing, and the guard starts over, of
    /// which the document is told where it was over.
    pub fn disturbed(&mut self, now: Steady) -> Option<ToSystem> {
        let shown = self.shown.as_mut().filter(|shown| shown.is_live())?;
        let guarded = Stage::Guarded {
            until: now + GUARD_MS,
        };
        let was = std::mem::replace(&mut shown.stage, guarded);
        if shown.press != Press::Unseen {
            shown.press = Press::Spoiled;
        }
        let token = shown.token.clone();
        matches!(was, Stage::Armed).then_some(ToSystem::Hold { token })
    }

    /// By the system's word the window has the front now, or another has it. What
    /// lies within the window is the window. It is told each time that it comes
    /// there, however soon.
    pub fn has_front(&mut self, is: bool, now: Steady) -> Option<ToSystem> {
        self.in_front = is;
        self.disturbed(now)
    }

    pub(crate) fn is_in_front(&self) -> bool {
        self.in_front
    }

    /// A press as a container that sees them reports it. From then on a
    /// verdict counts only by a press that began and ended on its control
    /// while the presentation was armed.
    pub fn input(&mut self, input: Input) {
        let Some(shown) = &mut self.shown else {
            return;
        };
        let armed = matches!(shown.stage, Stage::Armed);
        shown.press = match (input, shown.press) {
            (Input::Down { on, repeats: false }, _) if armed => Press::Held(on),
            // It repeats what began before it.
            (Input::Down { on, repeats: true }, Press::Held(held)) if held == on => {
                Press::Held(held)
            }
            (Input::Up { on }, Press::Held(held)) if armed && held == on => Press::Whole(on),
            (Input::Down { .. } | Input::Up { .. }, _) => Press::Spoiled,
        };
    }

    /// A response of the document of `instance`, by the command it came by.
    /// One that is not that command's, from another document, under a token
    /// that is not live or before the presentation is armed is dropped.
    pub fn respond(
        &mut self,
        instance: u64,
        command: Command,
        text: Zeroizing<String>,
        now: Steady,
    ) -> Vec<Act> {
        match self.document {
            Document::Up {
                number,
                listens: true,
            } if number == instance => {}
            Document::None
            | Document::Up { .. }
            | Document::Going { .. }
            | Document::Later { .. }
            | Document::Unmade => return Vec::new(),
        }
        let Ok((nth, said)) = FromSystem::read(text) else {
            return Vec::new();
        };
        if said.command() != command {
            return Vec::new();
        }
        let token = said.token().as_bytes();
        let is_its = |shown: &Shown| {
            (shown.is_live() || shown.is_carried()) && eq_ct(token, shown.token.as_bytes())
        };
        let Some(shown) = self.shown.as_mut().filter(|shown| is_its(shown)) else {
            return Vec::new();
        };
        if shown.is_carried() {
            // It is over but for standing there. Its person may be done with
            // it, and says nothing else by it.
            return match matches!(said, FromSystem::Closed { .. }) {
                true => self.carried_is_over(now),
                false => Vec::new(),
            };
        }
        let armed = shown.is_armed(nth);
        if said.is_a_press() {
            // Their document takes none that is typed for the system.
            self.types_until = None;
        }
        match said {
            FromSystem::Typed { is, .. } => {
                shown.typed = is;
                Vec::new()
            }
            FromSystem::Begins { .. } => vec![Act::Begins],
            FromSystem::Verdict { verdict, .. } if armed => self.verdict(verdict),
            FromSystem::Submit { submit, .. } if armed => {
                let Subject::Page { number, page } = &shown.item.subject else {
                    return Vec::new();
                };
                match Submit::read(page, &submit) {
                    Ok(submit) => {
                        let number = *number;
                        shown.stage = Stage::Working;
                        vec![Act::Submitted { number, submit }]
                    }
                    Err(unfit) => self
                        .say(Some(unfit.0), Fault::Malformed.rejection())
                        .into_iter()
                        .collect(),
                }
            }
            FromSystem::Answer { yes, .. } if armed => {
                let Subject::Question { number, .. } = shown.item.subject else {
                    return Vec::new();
                };
                let token = shown.token.clone();
                self.shown = None;
                let mut acts = vec![Act::Answered { number, yes }];
                acts.extend(self.closed(&token, Why::Answered, now));
                acts
            }
            // Of a card it says that its person set it aside, which is taken
            // as an answer is: once armed, and of no card of this app's own.
            FromSystem::Closed { .. } if shown.item.card().is_some() => {
                if !armed || self.own.has(&shown.item) {
                    return Vec::new();
                }
                let Some(shown) = self.shown.take() else {
                    return Vec::new();
                };
                self.set_aside(shown.item);
                self.closed(&shown.token, Why::Answered, now)
            }
            // The card that tells of a device waits beside the one by which its
            // person signs that it goes: where they do not, it told them still.
            FromSystem::Removes { .. } if armed => {
                let device = shown.item.card().and_then(Card::device);
                let (Some(device), Some(place)) = (device, &shown.item.place) else {
                    return Vec::new();
                };
                let home = place.home.clone();
                let Some(shown) = self.shown.take() else {
                    return Vec::new();
                };
                self.set_aside(shown.item);
                let mut acts = vec![Act::Remove { home, device }];
                acts.extend(self.closed(&shown.token, Why::Answered, now));
                acts
            }
            FromSystem::Closed { .. } => {
                let Some(shown) = self.shown.take() else {
                    return Vec::new();
                };
                match shown.item.number() {
                    None => self.again(&shown.token, shown.item, now),
                    Some(number) => {
                        let mut acts = vec![Act::Closed { number }];
                        acts.extend(self.closed(&shown.token, Why::Answered, now));
                        acts
                    }
                }
            }
            FromSystem::Verdict { .. }
            | FromSystem::Submit { .. }
            | FromSystem::Answer { .. }
            | FromSystem::Removes { .. } => Vec::new(),
            FromSystem::Call { .. }
            | FromSystem::Copy { .. }
            | FromSystem::Visit { .. }
            | FromSystem::SignOut { .. } => shown.asks(said, armed).into_iter().collect(),
        }
    }

    /// A verdict under the live token of an armed presentation. Where the
    /// card offers it and the press was whole, the token is spent here.
    fn verdict(&mut self, verdict: Verdict) -> Vec<Act> {
        let decision = self.last + 1;
        let Some(shown) = &mut self.shown else {
            return Vec::new();
        };
        let (Subject::Card(card), Some(place)) = (&shown.item.subject, &shown.item.place) else {
            return Vec::new();
        };
        let pressed = matches!(shown.press, Press::Unseen) || shown.press == Press::Whole(verdict);
        if !card.verdicts.contains(&verdict) || !pressed {
            return Vec::new();
        }
        self.unanswered.take(&place.home, card.id);
        if verdict != Verdict::Sign {
            let settle = Settle {
                home: place.home.clone(),
                epoch: place.epoch,
                card: card.id,
                revision: card.revision,
                verdict,
                signed: None,
                title: card.title.clone(),
            };
            shown.stage = Stage::Settling(verdict);
            return vec![Act::Settle(settle)];
        }
        // Only a kind that is signed offers it.
        let signing = card.signing.as_ref();
        let Some(record) = signing.and_then(|it| ConfirmRecord::read(it, &place.at)) else {
            return self.say(None, unsignable()).into_iter().collect();
        };
        let standing = Standing::new();
        let named = (card.id, card.revision);
        let face = CardFace::new(decision, &card.title, named, record.digest(), &standing);
        shown.stage = Stage::Deciding(Box::new(Decision {
            number: decision,
            record,
            standing,
        }));
        self.last = decision;
        let token = shown.token.clone();
        vec![Act::Tell(ToSystem::Wait { token }), Act::Prompt(face)]
    }

    /// What the prompt for the decision `number` came to. A presence signs
    /// the card's record and is settled with it; the decision is gone
    /// before the key is asked, so it is consumed once whatever comes. A card
    /// nothing signed is shown again, and says why.
    pub fn decided(
        &mut self,
        number: u64,
        presence: Result<Attended, PresenceError>,
        keys: &Keys,
        now: Steady,
    ) -> Vec<Act> {
        let Some(shown) = &mut self.shown else {
            return Vec::new();
        };
        let (Subject::Card(card), Some(place)) = (&shown.item.subject, &shown.item.place) else {
            return Vec::new();
        };
        let stage = std::mem::replace(&mut shown.stage, Stage::Settling(Verdict::Sign));
        let decision = match stage {
            Stage::Deciding(decision) if decision.number == number => decision,
            other => {
                shown.stage = other;
                return Vec::new();
            }
        };
        // Whoever answered it is done with typing for it.
        self.types_until = presence.is_err().then_some(now + TYPES_ON_MS);
        let is_its = |it: &Attended| it.is_for(card.id, card.revision);
        let presence = presence.and_then(|it| Some(it).filter(is_its).ok_or(PresenceError::Failed));
        let (signed, why) = match presence {
            Ok(attended) => match keys.confirm(attended, &decision.record, now) {
                Ok(signed) => (Some(signed), None),
                Err(error) => (None, unopened(error)),
            },
            Err(PresenceError::Cancelled) => {
                self.unanswered.put(&place.home, card.id);
                (None, None)
            }
            Err(error) => (None, Some(unattended(error, &place.face.origin))),
        };
        drop(decision);
        if signed.is_some() {
            let settle = Settle {
                home: place.home.clone(),
                epoch: place.epoch,
                card: card.id,
                revision: card.revision,
                verdict: Verdict::Sign,
                signed,
                title: card.title.clone(),
            };
            let token = shown.token.clone();
            return vec![Act::Tell(ToSystem::Signed { token }), Act::Settle(settle)];
        }
        let mut acts = self.shown_again(now);
        acts.extend(why.and_then(|why| self.say(None, why)));
        acts
    }

    fn shown_again(&mut self, now: Steady) -> Vec<Act> {
        match self.shown.take() {
            Some(shown) => self.again(&shown.token, shown.item, now),
            None => Vec::new(),
        }
    }

    /// The device `is` locked or suspended, or not any more. While it is, what
    /// says how something ended waits for its person to be back. What they type
    /// from then on is typed for a screen of the device's own, so nothing stands
    /// here for that any more.
    pub fn locked(&mut self, is: bool, now: Steady) -> Vec<Act> {
        self.locked = is;
        let mut acts = Vec::new();
        if is {
            self.types_until = None;
            let shown = self.shown.as_mut().map(|it| &mut it.item);
            shown
                .into_iter()
                .chain(&mut self.waiting)
                .for_each(Item::locks);
            acts.extend(self.lets_go(now));
            // Nothing stands before a device that is locked.
            acts.extend(self.carried_is_over(now));
        }
        let waits = |shown: &mut Shown| is && shown.item.says_an_end();
        acts.extend(match self.shown.take_if(waits) {
            Some(shown) => self.taken_down(shown, now),
            None => self.advance(now),
        });
        acts
    }

    /// The app `is` out of its person's sight, or not any more. While it is, no
    /// window is made here: whatever asks of them waits, and they are called for
    /// it all the same.
    pub fn out_of_sight(&mut self, is: bool, now: Steady) -> Vec<Act> {
        self.unseen = is;
        self.advance(now)
    }

    /// Nobody can sign any more, since the device or its key is locked or the
    /// program ends. A decision is over by that and nothing is signed: its card
    /// is shown again.
    pub fn undecided(&mut self, now: Steady) -> Vec<Act> {
        let decides = |shown: &mut Shown| matches!(shown.stage, Stage::Deciding(_));
        let Some(shown) = self.shown.take_if(decides) else {
            return Vec::new();
        };
        let mut acts: Vec<Act> = self.takes_away(&shown, now).into_iter().collect();
        acts.extend(self.again(&shown.token, shown.item, now));
        acts
    }

    /// Whoever asked for the page or the question `number` asks no more.
    pub fn withdraw(&mut self, number: u64, now: Steady) -> Vec<Act> {
        let is_it = |item: &Item| item.number() == Some(number);
        if self.shown.as_ref().is_some_and(|it| is_it(&it.item)) {
            return self.end(Why::Withdrawn, now);
        }
        let before = self.waiting.len();
        self.waiting.retain(|item| !is_it(item));
        let mut acts = Vec::new();
        if self.waiting.len() < before {
            acts.push(Act::Closed { number });
            acts.extend(self.advance(now));
        }
        acts
    }

    /// The form `number` asks its home for something: its person went on from
    /// what it said first.
    pub fn goes_on(&mut self, number: u64) {
        let shown = self.shown.as_mut().map(|it| &mut it.item.subject);
        if let Some(Subject::Page { number: its, page }) = shown
            && *its == number
            && let Page::Form(form) = page
        {
            form.done = None;
        }
    }

    /// The home's session is over: everything asked in it closes, but what says
    /// how something ended. Where another follows it, `again`, what is known of
    /// a card outlasts it, since the card may be asked again. Where none does,
    /// or the home is no longer here, nobody is left to be told, and all goes.
    ///
    /// While its person counts as typing for the system's prompt a page that is
    /// only read has the place of a card, and what stands there stays so long.
    pub fn over(&mut self, home: &Home, again: bool, now: Steady) -> Vec<Act> {
        // A card that stood for what comes after it is answered, and is
        // nothing of the next session's.
        let carried = self.carried_of(home).unwrap_or_default();
        let shown = self.shown.iter().map(|it| &it.item);
        let taken_up = |item: &&Item| item.is_of(home) && !self.aside.has(item);
        let cards = shown.chain(&self.waiting).filter(taken_up);
        let cards: Vec<CardId> = cards.filter_map(|it| Some(it.card()?.id)).collect();
        for card in cards {
            self.taken_up.put(home, card);
        }
        self.aside.end(home);
        self.own.end(home);
        self.again.end(home);
        self.filled.end(home);
        self.answered.end(home);
        self.lost.retain(|it| it != home);
        self.over.retain(|it| it != home);
        let closes = |it: &mut Shown| it.item.is_of(home) && !it.item.says_an_end();
        let shown = self.shown.take_if(closes);
        let mut acts = carried;
        if let Some(shown) = &shown {
            acts.extend(self.takes_away(shown, now));
        }
        if again {
            self.over.push(home.clone());
        } else {
            self.unanswered.end(home);
            self.taken_up.end(home);
        }
        let types_on = self.types_on(now);
        let stays = |item: &mut Item| match item.stands_in() {
            Some(is_again) => {
                *is_again &= again;
                types_on
            }
            None => again && item.says_an_end(),
        };
        self.waiting.retain_mut(|item| {
            if !item.is_of(home) || stays(item) {
                return true;
            }
            acts.extend(item.number().map(|number| Act::Closed { number }));
            false
        });
        let next = match shown {
            Some(Shown {
                mut item, token, ..
            }) => {
                let title = item.card().map(|card| card.title.clone());
                if stays(&mut item) {
                    self.waiting.push_front(item);
                } else if let Some(title) = title.filter(|_| types_on) {
                    self.notice(item.place, Notice::Lost { title, again });
                } else {
                    acts.extend(item.number().map(|number| Act::Closed { number }));
                }
                self.closed(&token, Why::Revoked, now)
            }
            None => self.advance(now),
        };
        acts.extend(next);
        if !again {
            acts.extend(self.leaves_with(|item| item.is_of(home), now));
        }
        acts
    }

    /// Its person signs out of the app: how something ended that was of no home
    /// is said to nobody who comes after them.
    pub fn left(&mut self, now: Steady) -> Vec<Act> {
        self.leaves_with(|item| item.place.is_none() && item.says_an_end(), now)
    }

    /// Whoever was told what `is_its` is signed in no more.
    fn leaves_with(&mut self, is_its: impl Fn(&Item) -> bool, now: Steady) -> Vec<Act> {
        let shown = self.shown.iter().map(|it| &it.item);
        let its = shown.chain(&self.waiting).filter(|item| is_its(item));
        self.left.extend(its.filter_map(Item::number));
        self.lets_go(now)
    }

    /// Closes what was told to somebody who is signed in no more, once they do
    /// not count as typing for the system's prompt.
    fn lets_go(&mut self, now: Steady) -> Vec<Act> {
        if self.left.is_empty() || self.types_on(now) {
            return Vec::new();
        }
        let left = std::mem::take(&mut self.left);
        let is_left = |item: &Item| item.number().is_some_and(|it| left.contains(&it));
        self.ends(is_left, now)
    }

    /// Everything that `is_its` closes, unanswered.
    fn ends(&mut self, is_its: impl Fn(&Item) -> bool, now: Steady) -> Vec<Act> {
        let mut acts = Vec::new();
        self.waiting.retain(|item| {
            let is_its = is_its(item);
            if is_its {
                acts.extend(item.number().map(|number| Act::Closed { number }));
            }
            !is_its
        });
        if self.shown.as_ref().is_some_and(|it| is_its(&it.item)) {
            acts.extend(self.end(Why::Revoked, now));
        } else {
            acts.extend(self.advance(now));
        }
        acts
    }
}

/// The prompt a decision has out, to be taken away as it is cancelled.
fn prompt_of(stage: &Stage) -> Option<Act> {
    match stage {
        Stage::Deciding(decision) => Some(Act::EndPrompt(decision.number)),
        Stage::Guarded { .. }
        | Stage::Armed
        | Stage::Settling(_)
        | Stage::Carried { .. }
        | Stage::Working => None,
    }
}

/// Why a card that waits no more closes.
fn ended(card: &Card, stage: &Stage) -> Why {
    match card.state {
        CardState::Expired => Why::Expired,
        // One that waits still and offers no answer here any more is not asked.
        CardState::Withdrawn | CardState::Open | CardState::Left => Why::Withdrawn,
        CardState::Settled => match stage {
            Stage::Settling(verdict) if card.verdict == Some(*verdict) => Why::Answered,
            Stage::Carried { .. } => Why::Answered,
            Stage::Settling(_)
            | Stage::Guarded { .. }
            | Stage::Armed
            | Stage::Deciding(_)
            | Stage::Working => Why::SettledElsewhere,
        },
    }
}

/// The home's reason for refusing an answer to a card that changed since it
/// was shown.
const CHANGED: &str = "card_changed";

/// Whether a settlement was refused because the card is over already.
fn is_over(why: &GateRejection) -> bool {
    matches!(
        why.class(),
        Class::Conflict | Class::Stale | Class::NotFound
    )
}

/// The answer to what a form would change before its presentation is armed.
fn guarded() -> GateRejection {
    refused(
        Class::Conflict,
        "guarded",
        "This page had just appeared or changed, so nothing was done. Press again.",
    )
}

/// That its person did not answer the system, whoever took its prompt away.
fn unanswered() -> GateRejection {
    refused(
        Class::Unavailable,
        "not_answered",
        "Your computer got no answer from you, so nothing was signed. \
         Press Sign to be asked again.",
    )
}

/// Why nobody was shown to be there, for a card of the home at `origin`.
fn unattended(error: PresenceError, origin: &str) -> GateRejection {
    let is_browsed = Home::parse(origin).is_some_and(|it| !is_private_host(it.host()));
    let (reason, message) = match error {
        PresenceError::Cancelled => return unanswered(),
        PresenceError::Failed => (
            "not_recognized",
            "Your computer couldn’t tell that it’s you. Nothing was signed. \
             Press Sign to be asked again.",
        ),
        PresenceError::LockedOut => (
            "locked_out",
            "Too many tries. Your computer won’t take any more for now. Nothing was signed.",
        ),
        // No browser has the way of a private link.
        PresenceError::Unavailable if !is_browsed => (
            "no_presence",
            "This computer has no way to ask if it’s you, so nothing can be signed here. \
             Sign on another device of yours that is let in to this CYFR.",
        ),
        PresenceError::Unavailable => (
            "no_presence",
            "This computer has no way to ask if it’s you. Nothing was signed. \
             Open this CYFR in your browser and start it there.",
        ),
    };
    refused(Class::Unavailable, reason, message)
}

/// Why the key did not sign for a person who was there. What ended the
/// decision itself is said by that.
fn unopened(error: HolderError) -> Option<GateRejection> {
    match error {
        HolderError::Locked
        | HolderError::SignedOut
        | HolderError::OtherRecord
        | HolderError::Cancelled => None,
        HolderError::PresenceExpired => Some(refused(
            Class::Unavailable,
            "presence_expired",
            "Too much time passed since you answered your computer. Nothing was signed. \
             Press Sign to be asked again.",
        )),
        HolderError::Absent | HolderError::Unavailable => Some(refused(
            Class::Unavailable,
            "key_not_opened",
            "This computer couldn’t open its key. Nothing was signed.",
        )),
    }
}

fn unsignable() -> GateRejection {
    refused(
        Class::Corrupt,
        "unreadable_record",
        "What this asks you to sign couldn’t be read. Nothing was signed.",
    )
}

#[cfg(test)]
mod tests;
