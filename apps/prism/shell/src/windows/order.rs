// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Whatever happens, in whichever order and however late it is done: nothing of its
//! person's is lost unseen, nothing waits unheard, nothing takes the front from
//! another program, and the host hears of each time that its own window had it not.
//!
//! The line, who has the keyboard and what is to be seen are the shell's own. The
//! desktop and the host are stand-ins: of each kind of `Desktop`; and of a host with a
//! card, something not sent, both or neither, by its own rules (`realm/sight.rs`,
//! `realm/leaving.rs`).

use std::time::{Duration, Instant};

use prism_host::commands::{MAIN, SYSTEM};

use super::sees::{App, Asks, Came, Happens, Sees, Stands, sees};
use super::turns::{Line, led};
use super::whose::{Keyboard, Place};

/// What the system does with windows, and says of them.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Desktop {
    /// The front is for the last press alone, and a window that is put away is known as
    /// that at once: a Mac.
    TellsAtOnce,
    /// The same, and no window says that it has the keyboard. The system is asked for
    /// that, and says at once itself that another program is in front: Windows.
    IsAsked,
    /// The same, and it says that later than who has the keyboard: X11.
    TellsLate,
    /// Every new window has the front, and it never says that one is put away: GNOME
    /// and KDE on Wayland.
    NewInFront,
}

/// What its person does, or comes by itself.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Event {
    /// They press *Quit CYFR* at the picture or in the Dock.
    Quits,
    /// They press *Sign out* in a Mac's menu bar, which goes by itself after a while.
    SignsOut,
    /// They press another line there, which leads to CYFR's own window.
    Chooses,
    /// They press on the picture, in the Dock or on a notice.
    Opens,
    /// They close the application's window.
    Closes,
    /// They put it away.
    PutsAway,
    /// They go to another program.
    Leaves,
    /// Another program is in front for a moment, and the thread of the windows had no
    /// time meanwhile.
    Blinks,
    /// A card comes.
    Card,
    /// The same, and they go to another program while the engine makes its window.
    CardAsTheyGo,
    /// The page of the application ends, and another window is made for it.
    PageEnds,
}

const EVENTS: [Event; 11] = [
    Event::Quits,
    Event::SignsOut,
    Event::Chooses,
    Event::Opens,
    Event::Closes,
    Event::PutsAway,
    Event::Leaves,
    Event::Blinks,
    Event::Card,
    Event::CardAsTheyGo,
    Event::PageEnds,
];

/// Where they are as it begins.
#[derive(Debug, Clone, Copy)]
enum Start {
    AtTheApp,
    Elsewhere,
    AppPutAway,
    AppClosed,
}

/// As long as it takes to read what is before them, and they may yet be on their way.
const SHORT: Duration = Duration::from_millis(1_500);
/// Whoever is not here by then did not come.
const LONG: Duration = Duration::from_secs(5);
/// As long as a sign-out waits for them once they saw it, by the host's rule.
const GOES: Duration = Duration::from_secs(60);

/// What is done in a turn.
#[derive(Debug, Clone, Copy)]
enum Does {
    Pressed,
    Hides,
    ShowsAgain,
    /// For what came by the `press`th press, or by itself, which is 0.
    Makes(&'static str, usize),
    Goes(&'static str),
    Calls,
    Brings {
        press: usize,
    },
    /// The window of this label that was the nth says so.
    Told((&'static str, usize), bool),
    /// The system said that another program is in front.
    Gone,
    /// The windows had their word of who has the keyboard.
    Decides,
    Passes,
}

/// Why the host has a window of its own.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Page {
    /// What asks them as they leave by that.
    Leaves(Leaves),
    Chosen,
    Card,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Leaves {
    Quit,
    SignOut,
}

#[derive(Debug, Default, Clone, Copy)]
struct Window {
    nth: usize,
    is_seen: bool,
    is_away: bool,
}

/// What the system has, the host knows, and the shell wrote down.
struct World {
    desktop: Desktop,
    // ── the desktop
    main: Option<Window>,
    asking: Option<Window>,
    made: usize,
    /// Whether the page of the application ended, and its next window is not made yet.
    has_ended: bool,
    /// Who has the keyboard in truth. None where that is another program.
    front: Option<&'static str>,
    /// Whether they go while the next window for what is asked is made.
    goes_within: bool,
    /// How often they pressed anywhere, and when they went to another program last.
    presses: usize,
    went: usize,
    /// Whether they pressed for CYFR, and no window of its lost the keyboard since.
    /// Else no desktop tells that they went.
    is_awaited: bool,
    // ── the host
    is_unsent: bool,
    is_out: bool,
    page: Option<Page>,
    /// Whether it stood there long enough to be read, by the host's clock.
    is_read: bool,
    /// Whether they are at the host's own window, and were since it says what is not
    /// sent. A sign-out goes by itself a while after that.
    is_at_surface: bool,
    /// Whether that window went from the front since, and the host has not heard of it:
    /// an answer there counts as if it had been before them all the while.
    went_unheard: bool,
    was_seen: bool,
    goes_at: Option<Instant>,
    cards: usize,
    // ── the shell
    /// Each with whether they were here, or on their way, as it came about.
    line: Line<(bool, Does)>,
    keyboard: Keyboard,
    were_at_one: bool,
    /// The last press by which the windows were brought.
    brought: usize,
    is_closed: bool,
    waits: bool,
    now: Instant,
    /// Whether they were as what is done now came about.
    were_here: bool,
    // ── what came of it
    /// What asks them as they leave was before them.
    saw_how: bool,
    is_over: bool,
    /// A card that nobody saw yet, and whether they were called for it.
    unheard: bool,
    unseen: bool,
    wrongs: Vec<&'static str>,
}

impl World {
    fn new(desktop: Desktop, is_unsent: bool, start: Start, has_card: bool) -> Self {
        let mut world = Self {
            desktop,
            main: Some(Window {
                nth: 0,
                is_seen: true,
                is_away: false,
            }),
            asking: None,
            made: 0,
            has_ended: false,
            front: Some(MAIN),
            goes_within: false,
            presses: 1,
            went: 0,
            is_awaited: false,
            is_unsent,
            is_out: false,
            page: None,
            is_read: false,
            is_at_surface: false,
            went_unheard: false,
            was_seen: false,
            goes_at: None,
            cards: 0,
            line: Line::new(),
            keyboard: Keyboard::In(MAIN),
            were_at_one: true,
            brought: 0,
            is_closed: false,
            waits: false,
            now: Instant::now(),
            were_here: true,
            saw_how: false,
            is_over: false,
            unheard: false,
            unseen: false,
            wrongs: Vec::new(),
        };
        match start {
            Start::AtTheApp => {}
            Start::Elsewhere => world.happens(Event::Leaves),
            Start::AppPutAway => world.happens(Event::PutsAway),
            Start::AppClosed => world.happens(Event::Closes),
        }
        world.passes(LONG);
        if has_card {
            world.happens(Event::Card);
            world.passes(LONG);
        }
        world
    }

    fn comes(&mut self, does: Does) {
        let is_here = self.front.is_some() || self.is_awaited;
        let is_word = matches!(does, Does::Told(..) | Does::Gone | Does::Decides);
        self.line.comes(is_word, (is_here, does));
    }

    // ── the desktop ─────────────────────────────────────────────

    /// A window is before its person, and what it shows is seen.
    fn is_before_them(&self, label: &'static str) -> bool {
        let is = |it: Window| it.is_seen && !it.is_away;
        self.front == Some(label) && self.of(label).is_some_and(is)
    }

    fn of(&self, label: &'static str) -> Option<Window> {
        if label == MAIN {
            self.main
        } else {
            self.asking
        }
    }

    /// A window says so, for as long as it is there.
    fn tells(&mut self, label: &'static str, has: bool) {
        if self.desktop == Desktop::IsAsked {
            return self.comes(Does::Decides);
        }
        if let Some(Window { nth, .. }) = self.of(label) {
            self.comes(Does::Told((label, nth), has));
        }
    }

    /// The system gives the keyboard to `label`, or to another program, and each
    /// window of CYFR's hears of it.
    fn gives(&mut self, to: Option<&'static str>) {
        if self.front == to {
            return;
        }
        if let Some(from) = std::mem::replace(&mut self.front, to) {
            self.is_awaited = false;
            self.went_unheard |= from == SYSTEM && self.is_at_surface;
            // The host is told before the thread of the windows has time: by the window
            // that loses it, and by a system that is asked as another program has it.
            let is_asked = self.desktop == Desktop::IsAsked;
            let is_known = match is_asked {
                true => to.is_none(),
                false => from == SYSTEM,
            };
            if is_known {
                self.leaves_the_surface();
            }
            if is_asked && to.is_none() {
                self.comes(Does::Gone);
            }
            self.tells(from, false);
        }
        if let Some(to) = to {
            self.tells(to, true);
        }
        self.sees();
    }

    fn sees(&mut self) {
        if self.is_before_them(SYSTEM) {
            self.unseen &= self.page != Some(Page::Card);
            self.saw_how |= self.is_page_of_leaving();
        }
    }

    /// The shell asks for the front for `label`, by the press that was the `press`th,
    /// or by having it already. A desktop may give it to every window that is `new`,
    /// also where they went a moment after what it is for.
    fn asks_for_the_front(&mut self, label: &'static str, press: usize, is_new: bool) {
        if let Keyboard::In(was_at) = self.keyboard
            && self.front.is_none()
            && self.says_who()
        {
            let nth = self.of(was_at).map_or(0, |it| it.nth);
            self.does(Does::Told((was_at, nth), false));
            self.keyboard = Keyboard::Coming(self.now);
            return self.settles_who();
        }
        let is_theirs = self.front.is_some() || press > self.went;
        // A system gives it to a program that has not heard yet that they went. A Mac,
        // which is not asked, may do so.
        let is_unheard = matches!(self.keyboard, Keyboard::In(_)) && self.front.is_none();
        if is_unheard && self.says_who() {
            self.wrongs.push("it takes the front from where they went");
        }
        if is_theirs || (is_new && self.has_front()) {
            if !is_theirs && !self.were_here {
                self.wrongs.push("it stands over another program");
            }
            self.gives(Some(label));
        }
    }

    /// A window goes, and the system gives the keyboard to the other, where it is
    /// there, or to another program.
    fn is_gone(&mut self, label: &'static str) {
        let other = match label {
            MAIN => self.asking.take_if(|_| false).or(self.asking),
            _ => self.main,
        };
        if label == MAIN {
            self.main = None;
        } else {
            (self.asking, self.waits) = (None, false);
            self.leaves_the_surface();
        }
        if self.front == Some(label) {
            self.front = None;
            let to = if label == MAIN { SYSTEM } else { MAIN };
            if other.is_some_and(|it| it.is_seen && !it.is_away) {
                self.gives(Some(to));
            } else {
                self.went = self.presses;
            }
        }
    }

    // ── the host ────────────────────────────────────────────────

    /// The host has something in its own window, which is made where it is not there.
    fn asks(&mut self, page: Page, acts: &mut Vec<Does>) {
        let is_there = self.page.replace(page).is_some();
        self.is_read = false;
        self.unheard = true;
        acts.push(Does::Calls);
        if !is_there {
            let press = if page == Page::Card { 0 } else { self.presses };
            acts.push(Does::Makes(SYSTEM, press));
        }
        // A document that is there has it at once.
        self.sees();
    }

    fn reopens(&mut self, acts: &mut Vec<Does>) {
        if std::mem::take(&mut self.is_out) {
            acts.push(Does::ShowsAgain);
            if self.cards > 0 && self.page.is_none() {
                self.asks(Page::Card, acts);
            }
        }
    }

    fn is_page_of_leaving(&self) -> bool {
        matches!(self.page, Some(Page::Leaves(_)))
    }

    /// Whether they are asked first as they leave by that: where something is not sent,
    /// and however they sign out.
    fn is_asked(&self, by: Leaves) -> bool {
        self.is_unsent || by == Leaves::SignOut
    }

    /// What asks them holds that back once. It goes the next time, once that was before
    /// them and they had the time to read it.
    fn leaves(&mut self, by: Leaves, acts: &mut Vec<Does>) -> bool {
        if self.is_asked(by) && self.page != Some(Page::Leaves(by)) {
            self.reopens(acts);
            self.asks(Page::Leaves(by), acts);
            (self.was_seen, self.goes_at) = (false, None);
            self.is_told();
            return true;
        }
        if self.is_asked(by) && !(self.was_seen && self.is_read) {
            return true;
        }
        self.is_gone_for_good(by);
        false
    }

    fn is_gone_for_good(&mut self, by: Leaves) {
        if self.is_asked(by) && !self.saw_how {
            self.wrongs.push("they are gone, and were not asked");
        }
        self.is_over = true;
    }

    /// The host hears that its own window has the keyboard, with what it says there.
    fn is_told(&mut self) {
        let is_up = self.asking.is_some() && self.is_page_of_leaving();
        if self.is_at_surface && is_up && !self.was_seen {
            (self.was_seen, self.is_read) = (true, false);
            let goes = self.page == Some(Page::Leaves(Leaves::SignOut));
            self.goes_at = goes.then(|| self.now + GOES);
        }
    }

    /// The host hears that its person is here no more.
    fn went(&mut self) {
        self.is_awaited = false;
        self.leaves_the_surface();
    }

    /// The host hears that its own window has not the keyboard.
    fn leaves_the_surface(&mut self) {
        (self.is_at_surface, self.went_unheard) = (false, false);
    }

    fn presses(&mut self, then: impl FnOnce(&mut Self, &mut Vec<Does>) -> bool) {
        self.presses += 1;
        self.is_awaited = true;
        let press = self.presses;
        let mut acts = Vec::new();
        let leads = then(self, &mut acts);
        for next in led(Does::Pressed, acts, leads, Does::Brings { press }) {
            self.comes(next);
        }
    }

    // ── what happens ────────────────────────────────────────────

    fn happens(&mut self, event: Event) {
        if self.is_over {
            return;
        }
        let is_there = self.main.is_some_and(|it| it.is_seen && !it.is_away);
        match event {
            Event::Quits => self.presses(|world, acts| world.leaves(Leaves::Quit, acts)),
            Event::SignsOut => self.presses(|world, acts| world.leaves(Leaves::SignOut, acts)),
            Event::Chooses => self.presses(|world, acts| {
                world.reopens(acts);
                if world.page.is_none() {
                    world.asks(Page::Chosen, acts);
                }
                true
            }),
            Event::Opens => self.presses(|world, acts| {
                world.reopens(acts);
                true
            }),
            // What is asked comes first, and holds it back.
            Event::Closes if is_there => self.presses(|world, acts| {
                if world.page.is_some() {
                    return true;
                }
                world.is_out = true;
                acts.push(Does::Hides);
                false
            }),
            Event::PutsAway if is_there => {
                self.presses += 1;
                self.went = self.presses;
                if let Some(main) = &mut self.main {
                    main.is_away = true;
                }
                self.gives(None);
            }
            Event::Leaves => {
                self.presses += 1;
                self.went = self.presses;
                self.gives(None);
            }
            Event::Blinks => {
                let front = self.front;
                self.gives(None);
                self.gives(front);
            }
            Event::Card => {
                self.cards += 1;
                (self.unseen, self.unheard) = (true, true);
                let mut acts = vec![Does::Calls];
                if self.page.is_none() && !self.is_out {
                    self.asks(Page::Card, &mut acts);
                }
                acts.into_iter().for_each(|it| self.comes(it));
            }
            Event::CardAsTheyGo => {
                // On Wayland a window has the front as it begins, before they go. A Mac
                // may have it take the front from where they went.
                let is_made = self.page.is_none() && !self.is_out && self.says_who();
                self.happens(Event::Card);
                match is_made {
                    true => self.goes_within = true,
                    false => self.happens(Event::Leaves),
                }
            }
            // The next has no page to end before its window is made.
            Event::PageEnds if !std::mem::replace(&mut self.has_ended, true) => {
                self.comes(Does::Goes(MAIN));
                self.comes(Does::Makes(MAIN, 0));
            }
            Event::Closes | Event::PutsAway | Event::PageEnds => {}
        }
    }

    // ── the shell ───────────────────────────────────────────────

    fn has_front(&self) -> bool {
        self.desktop == Desktop::NewInFront
    }

    /// Whether the system says whose window is in front as one is to have it.
    fn says_who(&self) -> bool {
        matches!(self.desktop, Desktop::IsAsked | Desktop::TellsLate)
    }

    /// Whether the window of `label` is put away, as far as the shell is told.
    fn is_away(&self, label: &'static str) -> bool {
        let is = self.of(label).is_some_and(|it| it.is_away);
        match self.desktop {
            Desktop::TellsAtOnce | Desktop::IsAsked => is,
            Desktop::TellsLate => is && self.keyboard != Keyboard::In(label),
            Desktop::NewInFront => false,
        }
    }

    fn place(&self, label: &'static str) -> Place {
        let over = label == SYSTEM && self.is_away(MAIN);
        let (window, is_out) = match label {
            MAIN => (self.main, self.is_closed),
            _ => (self.asking, self.waits || over),
        };
        match window {
            None => Place::Gone,
            Some(_) if self.is_away(label) || is_out => Place::Away,
            Some(_) => Place::There,
        }
    }

    fn settles_who(&mut self) {
        if self.desktop == Desktop::IsAsked {
            for (label, has) in self.keyboard.missed(self.front) {
                let nth = self.of(label).map_or(0, |it| it.nth);
                self.does(Does::Told((label, nth), has));
            }
        }
        self.finds(self.keyboard.found(|label| self.place(label), self.now));
    }

    fn finds(&mut self, is: Keyboard) {
        let was = std::mem::replace(&mut self.keyboard, is);
        if self.keyboard == Keyboard::Elsewhere && was != Keyboard::Elsewhere {
            self.went();
        }
        // The host calls whoever did not come.
        if self.keyboard == Keyboard::Elsewhere && matches!(was, Keyboard::Coming(_)) {
            self.comes(Does::Calls);
        }
    }

    fn asks_the_table(&self, app: App, asks: Asks, came: Came, has_front: bool) -> Sees {
        sees(Happens {
            app,
            asks,
            came,
            is_here: self.keyboard.is_here(),
            has_front,
        })
    }

    fn stands(&self) -> App {
        match self.main {
            _ if self.is_closed => App::Closed,
            None => App::Gone,
            Some(_) if self.is_away(MAIN) => App::PutAway,
            Some(_) => App::Open,
        }
    }

    fn asked(&self) -> Asks {
        match self.asking {
            None => Asks::Nothing,
            Some(_) if self.waits => Asks::New,
            Some(_) => Asks::Seen,
        }
    }

    /// The window of `label` is to stand so, which was not seen before, or `is_new`.
    fn stand(&mut self, label: &'static str, stands: Stands, is_new: bool) {
        let nth = match is_new {
            true => self.made + 1,
            false => self.of(label).map_or(0, |it| it.nth),
        };
        self.made = self.made.max(nth);
        let window = Window {
            nth,
            is_seen: stands != Stands::Unseen,
            is_away: stands == Stands::PutAway,
        };
        if label == MAIN {
            self.main = Some(window);
        } else {
            if window.is_seen && matches!(self.stands(), App::PutAway | App::Closed) {
                self.wrongs
                    .push("what asks stands there without its application");
            }
            self.asking = Some(window);
        }
        if stands == Stands::Shown {
            self.asks_for_the_front(label, self.presses_known(), true);
        }
    }

    /// The last press that the shell knows of, by which it is let to the front.
    fn presses_known(&self) -> usize {
        match self.keyboard {
            Keyboard::Coming(_) => self.presses,
            _ => 0,
        }
    }

    fn shows(&mut self) {
        if std::mem::take(&mut self.waits)
            && let Some(asking) = &mut self.asking
        {
            asking.is_seen = true;
        }
    }

    fn does(&mut self, does: Does) {
        match does {
            Does::Passes => {}
            Does::Decides => self.finds(self.keyboard.decided(|label| self.place(label))),
            Does::Gone => {
                if let Keyboard::In(label) = self.keyboard {
                    let nth = self.of(label).map_or(0, |it| it.nth);
                    self.does(Does::Told((label, nth), false));
                }
            }
            Does::Pressed => {
                self.were_at_one = self.keyboard.is_at_one();
                self.keyboard = self.keyboard.pressed(self.now);
            }
            Does::Told((label, nth), has) => {
                if self.of(label).is_none_or(|it| it.nth != nth) {
                    return;
                }
                let came = self.keyboard;
                self.keyboard = came.told(label, has);
                if !has && came == Keyboard::In(label) {
                    if label == SYSTEM {
                        self.leaves_the_surface();
                    }
                    self.comes(Does::Decides);
                }
                // Whoever is at CYFR reads there how many wait.
                self.unheard &= !has;
                if has {
                    self.leaves_the_surface();
                    self.is_at_surface = label == SYSTEM;
                    self.is_told();
                }
                if has && label == MAIN && self.asking.is_some() {
                    self.shows();
                    self.asks_for_the_front(SYSTEM, 0, false);
                }
            }
            Does::Hides => {
                self.is_closed = true;
                self.keyboard = Keyboard::Elsewhere;
                self.went();
                if let Some(main) = &mut self.main {
                    main.is_seen = false;
                }
                if self.front == Some(MAIN) {
                    self.went = self.presses;
                    self.gives(None);
                }
            }
            Does::ShowsAgain => {
                if std::mem::take(&mut self.is_closed) {
                    let sees = self.asks_the_table(App::Closed, self.asked(), Came::Back, true);
                    self.stand(MAIN, sees.app, false);
                }
            }
            Does::Makes(label, press) => {
                if press > 0 && self.brought >= press {
                    self.wrongs
                        .push("what a press leads to is brought before it is there");
                }
                let (app, asks, came) = match label {
                    MAIN => (App::Gone, self.asked(), Came::Back),
                    _ => (self.stands(), Asks::New, Came::Asked),
                };
                let sees = self.asks_the_table(app, asks, came, self.has_front());
                let stands = if label == MAIN { sees.app } else { sees.asks };
                self.has_ended &= label != MAIN;
                self.waits = match label {
                    MAIN => self.waits,
                    _ => stands == Stands::Unseen,
                };
                if label == SYSTEM && std::mem::take(&mut self.goes_within) {
                    self.happens(Event::Leaves);
                }
                self.stand(label, stands, true);
                if sees.calls.is_some() {
                    self.unheard = false;
                }
            }
            Does::Goes(label) => self.is_gone(label),
            Does::Calls => {
                let sees =
                    self.asks_the_table(self.stands(), self.asked(), Came::Asked, self.has_front());
                if sees.calls.is_some() || matches!(self.keyboard, Keyboard::In(_)) {
                    self.unheard = false;
                }
            }
            Does::Brings { press } => {
                self.brought = press;
                let sees = self.asks_the_table(
                    self.stands(),
                    self.asked(),
                    Came::Pressed,
                    self.has_front(),
                );
                let Some(front) = sees.front else {
                    return;
                };
                if let Some(main) = &mut self.main {
                    main.is_away = false;
                }
                self.shows();
                let label = match front {
                    super::sees::Front::App => MAIN,
                    super::sees::Front::Asks => SYSTEM,
                };
                let is_new = !self.were_at_one;
                self.asks_for_the_front(label, press, is_new);
            }
        }
    }

    /// All that waits is done.
    fn goes_on(&mut self) {
        loop {
            self.settles_who();
            let is_open = self.keyboard.is_open(|label| self.place(label));
            let Some((were_here, next)) = self.line.begins(is_open) else {
                break;
            };
            self.were_here = were_here;
            self.does(next);
            self.settles_who();
            self.sees();
            self.line.ends();
        }
    }

    /// A while goes by: what is before them was read, whoever did not come by then is
    /// called, and what goes by itself does.
    fn passes(&mut self, a_while: Duration) {
        self.goes_on();
        assert!(
            self.line.is_done(),
            "something waits for a word that never comes"
        );
        self.is_read = self.page.is_some();
        self.now += a_while;
        self.comes(Does::Passes);
        self.goes_on();
        if !self.is_over && self.goes_at.is_some_and(|at| at <= self.now) {
            self.is_gone_for_good(Leaves::SignOut);
        }
    }

    /// What holds whenever all is done.
    fn holds(&self) -> Result<(), &'static str> {
        if let Some(wrong) = self.wrongs.first() {
            return Err(wrong);
        }
        if self.is_over {
            return Ok(());
        }
        let is_at = match self.keyboard {
            Keyboard::In(label) => Some(label),
            Keyboard::Elsewhere => None,
            _ => return Err("nobody knows who has the keyboard"),
        };
        if is_at != self.front {
            return Err("another has the keyboard");
        }
        let is_unseen = self.unseen || (self.is_page_of_leaving() && !self.was_seen);
        if is_unseen && self.unheard {
            return Err("something waits, and nobody was called for it");
        }
        if self.front == Some(MAIN) && self.asking.is_some() {
            return Err("the application is before what asks");
        }
        if self.went_unheard {
            return Err("what asks was away, and the host never heard of it");
        }
        // The host takes an answer where it has its own window for in front, and there
        // alone.
        match (self.is_at_surface, self.front == Some(SYSTEM)) {
            (true, false) => Err("an answer counts while another window is in front"),
            (false, true) => Err("nobody can answer what is in front"),
            _ => Ok(()),
        }
    }
}

/// Every order of `many` of them.
fn orders(many: usize) -> Vec<Vec<Event>> {
    (0..many).fold(vec![Vec::new()], |orders, _| {
        let longer = |order: &Vec<Event>| {
            let order = order.clone();
            EVENTS.map(move |event| [order.clone(), vec![event]].concat())
        };
        orders.iter().flat_map(longer).collect()
    })
}

#[test]
fn nothing_is_lost_or_unheard_in_any_order() {
    let mut tried = 0;
    let mut wrongs = Vec::new();
    for order in [2, 3].into_iter().flat_map(orders) {
        // What goes by after each of them: nothing, so that the thread of the windows
        // had no time for it yet, or a while.
        for pauses in 0..3_usize.pow(u32::try_from(order.len()).unwrap()) {
            let pauses: Vec<Option<Duration>> = (0..order.len())
                .map(|nth| [None, Some(SHORT), Some(LONG)][pauses / [1, 3, 9][nth] % 3])
                .collect();
            for start in [
                Start::AtTheApp,
                Start::Elsewhere,
                Start::AppPutAway,
                Start::AppClosed,
            ] {
                for nth in 0..4 {
                    let (is_unsent, has_card) = (nth % 2 == 1, nth >= 2);
                    for desktop in [
                        Desktop::TellsAtOnce,
                        Desktop::IsAsked,
                        Desktop::TellsLate,
                        Desktop::NewInFront,
                    ] {
                        let mut world = World::new(desktop, is_unsent, start, has_card);
                        for (event, pause) in order.iter().zip(&pauses) {
                            world.happens(*event);
                            if let Some(pause) = pause {
                                world.passes(*pause);
                            }
                        }
                        world.passes(LONG);
                        let held = world.holds();
                        world.passes(GOES);
                        if let Err(why) = held.and_then(|()| world.holds()) {
                            wrongs.push(format!(
                                "{why}: {order:?}, pauses {pauses:?}, {start:?}, not sent: \
                                 {is_unsent}, a card: {has_card}, {desktop:?}"
                            ));
                        }
                        tried += 1;
                    }
                }
            }
        }
    }
    assert!(
        wrongs.is_empty(),
        "{} of {tried}:\n{}",
        wrongs.len(),
        wrongs.join("\n")
    );
    assert_eq!(tried, (121 * 9 + 1_331 * 27) * 4 * 4 * 4);
}
