// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What is owed to whoever leaves is what they were told, in whichever order they press,
//! whatever fails meanwhile, and wherever the program ends.
//!
//! The orders that were wrong once stand by their names. Then every order of a few
//! things is tried. A start is tried for each moment the program could have ended at,
//! with what the disk and the key's keeper had by then.

use std::collections::HashMap;

use super::adding::{LINK, account, link_of, second_of_two};
use super::leaving::{answer, first_page, how, kept};
use super::*;
use crate::kept::Owed;
use crate::keys::Holder;
use crate::realm::adding::AGAIN_MS;
use crate::realm::leaving::ANSWERS_MS;

/// What there was to be found or to be read, one after another.
pub(super) enum Life {
    /// A start would find this.
    Finds(Box<Kept>, FakeHolder),
    Shows(Json),
    Says(String),
    Closes,
}

/// Long enough to be read, and for the next press to be one of its own.
const READ_MS: Millis = 1_100;

/// What comes next, by its person or by itself.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Event {
    /// They press *Sign out* in the menu.
    SignsOut,
    /// They press the page's own key for it.
    Out,
    /// They press *Remove everything*.
    Removes,
    /// They close the page by its key, or its window.
    Cancels,
    ClosesWindow,
    /// They sign in, in their browser too where it comes to that.
    SignsIn,
    /// They begin to, and leave their browser open.
    Begins,
    /// The page there comes back, and starts the program anew.
    Returns,
    /// They press a link to a home elsewhere.
    Link,
    /// They write something more that is not sent.
    Writes,
    Quits,
    /// The program ends by itself, and is started again.
    Starts,
    AMinute,
    /// The keyring is locked, or opened.
    Locks,
    /// What keeps the key does not answer, or does again.
    Silent,
    /// The disk fails in this way, or works again.
    Fails(Fails),
    /// The host hears late of what is written, or hears of all of it.
    Late,
    /// What is kept can't be read, or can be again.
    Unread,
}

/// As what is kept is written, the file has its name by then and says that it has not.
const NAMED: Fails = Fails {
    after: 1,
    is_done: true,
    ..Fails::STUCK
};

/// Each way in which the disk fails: for want of room, whole, and from each step of the
/// next write on. Where it is blind nobody can say what became of that.
const FAILS: [Fails; 7] = [
    Fails::FULL,
    Fails::STUCK,
    NAMED,
    Fails {
        after: 2,
        ..Fails::STUCK
    },
    Fails {
        after: Fails::STEPS,
        ..Fails::STUCK
    },
    Fails {
        is_blind: true,
        ..NAMED
    },
    Fails {
        is_blind: true,
        is_done: false,
        ..NAMED
    },
];

const EVENTS: [Event; 24] = [
    Event::SignsOut,
    Event::Out,
    Event::Removes,
    Event::Cancels,
    Event::ClosesWindow,
    Event::SignsIn,
    Event::Begins,
    Event::Returns,
    Event::Link,
    Event::Writes,
    Event::Quits,
    Event::Starts,
    Event::AMinute,
    Event::Locks,
    Event::Silent,
    Event::Fails(FAILS[0]),
    Event::Fails(FAILS[1]),
    Event::Fails(FAILS[2]),
    Event::Fails(FAILS[3]),
    Event::Fails(FAILS[4]),
    Event::Fails(FAILS[5]),
    Event::Fails(FAILS[6]),
    Event::Late,
    Event::Unread,
];

impl Event {
    /// Whether it changes only how things are around them. An order that ends with one
    /// comes to what it does without: nothing was written since, and all is well again as
    /// they go on. What can be read again is none of them, as it signs them in by itself.
    fn is_around_them(self) -> bool {
        matches!(self, Self::Locks | Self::Silent | Self::Fails(_))
    }
}

/// How it stands as it begins.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Start {
    SignedIn,
    /// They are asked how they sign out.
    Asked,
    /// The device's key does not open: everything came here from another computer.
    KeyShut,
    /// They are signed in, and what is kept can't be read.
    Unread,
}

/// What they were told last of a removal.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Removal {
    Unasked,
    /// They pressed for it, and heard nothing yet.
    Asked,
    /// Nothing was removed.
    No,
    /// It is called off, and the disk has it still.
    Stands,
    /// The key is gone and the rest goes yet, or the key is what is left of it.
    GoesOn,
    Done,
}

/// What they want, and what they know of it.
#[derive(Debug, Clone, Copy)]
struct Mind {
    /// Whether anything of anybody's is here.
    has: bool,
    /// They asked to be out.
    is_out: bool,
    removal: Removal,
    /// They called off the sign-in that they began last.
    is_called_off: bool,
    /// They were told that what they did last could not be kept, and not even what was
    /// there could be set aside.
    is_lost: bool,
}

/// What each start came to that was tried, by all that it found.
#[derive(Default)]
struct Starts {
    found: HashMap<String, Found>,
    /// Whether what a browser brought back signed somebody in.
    let_in: HashMap<String, bool>,
}

/// What a start comes to.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Found {
    is_in: bool,
    has: bool,
}

struct World<'a> {
    start: Start,
    app: App,
    mind: Mind,
    /// What stands before them.
    page: Json,
    /// What their browser brings back of the sign-in that they began last.
    brings: Option<Brings>,
    /// How the disk fails now, and whether what it has can't be read.
    fails: Option<Fails>,
    is_shut: bool,
    /// Whether the application is there, as it is until the next start.
    has_threads: bool,
    /// Whether nothing failed so far.
    is_well: bool,
    /// Whether nothing could be set aside as they heard of anything last, and whether
    /// something was lost by then that nobody could tell them of.
    was_stuck: bool,
    was_unheard: bool,
    /// Whether they came in by the last of it: what they wanted before is so until then.
    comes_in: bool,
    /// What was first not as it is to be.
    wrong: Option<String>,
    /// What a start comes to by what it finds: many orders lead to the same.
    starts: &'a mut Starts,
}

fn has_any(kept: &Kept) -> bool {
    kept.account.is_some() || !kept.homes_of(&account()).collect::<Vec<_>>().is_empty()
}

impl Start {
    /// Whether they are signed in as it begins, by a key that is well.
    fn is_in(self) -> bool {
        self != Self::KeyShut
    }

    /// What the disk and the key's keeper have as it begins.
    fn has(self) -> (Kept, FakeHolder) {
        let app = match self {
            Self::SignedIn | Self::Asked | Self::Unread => kept(),
            Self::KeyShut => {
                let app = second_of_two();
                app.holder.shuts(true);
                app
            }
        };
        (app.kept.clone().unwrap(), app.holder.as_it_is())
    }
}

/// The program starts, and finds this.
fn started(kept: &Kept, holder: &FakeHolder) -> App {
    let mut app = starting(kept, holder);
    app.starts_again();
    app
}

fn starting(kept: &Kept, holder: &FakeHolder) -> App {
    let mut app = App::new();
    (app.kept, app.holder) = (Some(kept.clone()), Arc::new(holder.as_it_is()));
    // The homes know this computer by the key that it has.
    if let Some(key) = Holder::key(app.holder.as_ref()) {
        for door in app.doors.values_mut() {
            *door = FakeHome::new(door.home().clone(), key);
        }
    }
    app
}

/// What a start comes to that finds this, and the one after it.
fn comes_to(kept: &Kept, holder: &FakeHolder) -> Found {
    let mut app = started(kept, holder);
    let found = |app: &App| Found {
        is_in: app.homes.is_signed_in(),
        has: has_any(app.kept.as_ref().unwrap()),
    };
    let comes_to = found(&app);
    app.starts_again();
    assert_eq!(found(&app), comes_to, "it is done once");
    comes_to
}

/// What comes back from a browser, and the log of the account that it is of.
#[derive(Clone)]
struct Brings {
    link: String,
    log: FakeLog,
}

/// Whether what it brings signs somebody in at a start that finds this.
fn is_let_in(kept: &Kept, holder: &FakeHolder, brings: &Brings) -> bool {
    let mut app = starting(kept, holder);
    app.starts_by(Some(&brings.link));
    if app.homes.sign_in.is_under_way() {
        app.reads_log(&brings.log);
    }
    app.homes.is_signed_in()
}

/// Whether they learn anything of it from that page, or from that it goes.
fn is_of_this(page: &Json) -> bool {
    page["page"] == "sign_in" || page["page"] == "sign_out"
}

impl<'a> World<'a> {
    /// Where they write something they are at a thread in truth, which takes its time.
    fn new(
        start: Start,
        has: &(Kept, FakeHolder),
        they_write: bool,
        starts: &'a mut Starts,
    ) -> Self {
        let has_threads = matches!(start, Start::SignedIn | Start::Asked);
        let mut app = if they_write && has_threads {
            kept()
        } else {
            started(&has.0, &has.1)
        };
        if start == Start::Unread {
            app.shuts(true);
            app.starts_again();
            assert_eq!(app.shown["page"]["why"], "unread");
        }
        if start == Start::KeyShut {
            for _ in 0..6 {
                app.pass(1_000);
            }
            assert_eq!(app.shown["page"]["why"], "key_unopened");
        }
        if start == Start::Asked {
            app.signs_out();
        }
        app.comes();
        app.life.clear();
        let page = app.shown["page"].clone();
        Self {
            start,
            app,
            mind: Mind {
                has: true,
                is_out: start == Start::Asked,
                removal: Removal::Unasked,
                is_called_off: false,
                is_lost: false,
            },
            page,
            brings: None,
            fails: None,
            is_shut: start == Start::Unread,
            has_threads,
            is_well: true,
            was_stuck: false,
            was_unheard: false,
            comes_in: false,
            wrong: None,
            starts,
        }
    }

    /// Whether what stands there offers to have everything removed.
    fn offers_removal(&self) -> bool {
        let page = &self.page;
        page["page"] == "sign_out" || page["why"] == "key_unopened" || self.is_unread()
    }

    /// Whether what stands there says that what is kept can't be read.
    fn is_unread(&self) -> bool {
        self.page["why"] == "unread"
    }

    /// They had the time to read what is there, and heard all that came.
    fn waits(&mut self) {
        let before = self.mind;
        self.app.pass(READ_MS);
        self.app.comes();
        self.hears(before);
    }

    /// Whether `event` can be now.
    fn can_be(&self, event: Event) -> bool {
        let is_signed_in = self.app.homes.is_signed_in();
        let is_at_sign_in = self.page["page"] == "sign_in";
        match event {
            Event::SignsOut => is_signed_in,
            Event::Out => self.page["page"] == "sign_out",
            Event::Removes => self.offers_removal(),
            Event::Cancels => !self.page.is_null(),
            Event::ClosesWindow => self.app.homes.surface.instance().is_some(),
            Event::SignsIn => is_at_sign_in,
            Event::Begins => is_at_sign_in && !self.is_signing_in(),
            Event::Returns => self.brings.is_some(),
            Event::Writes => is_signed_in && self.has_threads,
            _ => true,
        }
    }

    /// Does `event`, where it can be. Answers whether it could.
    fn does(&mut self, event: Event) -> bool {
        self.waits();
        if !self.can_be(event) {
            return false;
        }
        let before = self.mind;
        let is_theirs = self.page["page"] == "sign_out";
        let is_by_key = is_theirs || self.is_unread();
        // Whoever quits is asked there too where something is not sent.
        let is_leaving = is_theirs || self.page["page"] == "unsent";
        let mut ends = false;
        match event {
            Event::SignsOut => {
                // What they were told before was not of this.
                self.mind.is_lost &= self.mind.is_out;
                self.mind.is_out = true;
                self.app.signs_out();
            }
            Event::Out => {
                self.mind.is_out = true;
                self.app.submits(&answer("sign_out"));
            }
            Event::Removes => {
                self.mind.removal = Removal::Asked;
                if is_theirs {
                    self.app.submits(&answer("remove"));
                } else {
                    let act = json!({"page": "sign_in", "act": {"remove": {}}});
                    self.app.submits(&act);
                }
            }
            Event::Cancels if self.is_signing_in() => {
                (self.mind.is_called_off, self.mind.is_lost) = (true, false);
                let act = json!({"page": "sign_in", "act": {"cancel": {}}});
                self.app.submits(&act);
            }
            Event::Cancels => {
                // The page stands until they hear what came of their last press.
                let stays = self.app.homes.is_in_doubt();
                if is_leaving && !stays {
                    self.mind.is_out = false;
                }
                self.app.closes();
            }
            Event::ClosesWindow => {
                let closes = self.app.closes_the_window();
                if closes {
                    self.page = Json::Null;
                }
                if is_leaving && closes {
                    self.mind.is_out = false;
                }
            }
            Event::SignsIn => self.signs_in(),
            Event::Begins => self.begins(),
            Event::Returns => return self.starts_again_by(true),
            Event::Link => self.app.comes_back(LINK),
            Event::Writes => self.app.writes("something more"),
            Event::Quits => ends = self.app.quits().contains(&"quit".to_owned()),
            Event::Starts => return self.starts_again(),
            Event::AMinute => self.app.pass(ANSWERS_MS + READ_MS),
            Event::Locks => {
                self.is_well = false;
                let is_locked = self.app.holder.is_locked();
                self.app.holder.lock(!is_locked);
            }
            Event::Silent => {
                self.is_well = false;
                match self.app.holder.is_away() {
                    true => self.app.holder.comes_back(),
                    false => self.app.holder.goes_away(),
                }
            }
            Event::Fails(fails) => {
                self.is_well = false;
                self.fails = (self.fails != Some(fails)).then_some(fails);
                self.app.folder.fails(self.fails);
            }
            Event::Late => {
                self.app.holds_writes = !self.app.holds_writes;
                if !self.app.holds_writes {
                    self.app.hears_of_writes();
                }
            }
            Event::Unread => {
                self.is_shut = !self.is_shut;
                self.app.shuts(self.is_shut);
            }
        }
        // It ends by itself too where its last window is closed.
        ends |= self.app.comes().contains(&"quit".to_owned());
        self.hears(before);
        if event == Event::Removes {
            self.was_answered(is_by_key);
        }
        if ends {
            return self.starts_again();
        }
        true
    }

    /// Whoever pressed heard what came of it, and nobody who can have everything removed
    /// is sent round.
    fn was_answered(&mut self, is_by_key: bool) {
        let (app, heard) = (&self.app, self.mind.removal);
        if app.holds_writes {
            return;
        }
        // A key that does not open is of use to nobody.
        let is_in_the_way = is_by_key || self.fails.is_some();
        if heard == Removal::Asked {
            self.is_wrong("they pressed, and heard nothing");
        } else if !is_in_the_way && heard != Removal::Done {
            self.is_wrong("nothing is removed, and nothing is in its way");
        }
    }

    fn is_wrong(&mut self, why: &str) {
        let (mind, disk) = (self.mind, self.app.kept.as_ref().unwrap().owed);
        let says = || format!("{why}: {mind:?}, and the disk has {disk:?}");
        self.wrong.get_or_insert_with(says);
    }

    /// Whether a sign-in is under way, which the page's key calls off.
    fn is_signing_in(&self) -> bool {
        let steps = ["waiting", "signing_in"];
        let step = self.page["step"].as_str();
        self.page["page"] == "sign_in" && step.is_some_and(|it| steps.contains(&it))
    }

    /// They press *Sign in*. Answers whether their browser is to go on with it, for the
    /// account that `kept` is of.
    fn presses_sign_in(&mut self) -> bool {
        let app = &mut self.app;
        app.begins();
        let is_of_the_log = self.start.is_in() || app.homes.kept.account.is_none();
        let is_offered = !app.holder.is_away() && !app.holder.is_locked();
        app.shown["page"]["step"] == "waiting" && is_of_the_log && is_offered
    }

    /// They begin, and their passkey says in their browser who they are: on a computer
    /// whose key the account lists, where it has one.
    fn begins(&mut self) {
        if !self.presses_sign_in() {
            return;
        }
        let log = FakeLog::new(1);
        let link = link_of(&self.app.homes.sign_in.attempt().unwrap(), &log);
        self.brings = Some(Brings { link, log });
        self.mind.is_called_off = false;
    }

    /// They press *Sign in*, and do in their browser what it takes, where that is asked
    /// for.
    fn signs_in(&mut self) {
        if !self.presses_sign_in() {
            return;
        }
        let app = &mut self.app;
        let log = FakeLog::new(1);
        app.comes_back_signed(&log);
        app.reads_log(&log);
        if app.homes.is_signed_in() {
            (self.comes_in, self.has_threads) = (true, false);
            self.mind = Mind {
                has: has_any(&app.kept.as_ref().unwrap().comes_to()),
                is_out: false,
                removal: Removal::Unasked,
                is_called_off: false,
                ..self.mind
            };
        }
    }

    fn starts_again(&mut self) -> bool {
        self.starts_again_by(false)
    }

    /// The same by what their browser brings back, or by nothing.
    fn starts_again_by(&mut self, brought: bool) -> bool {
        let was_lost = self.mind.is_lost;
        self.mind.is_lost = false;
        let before = self.mind;
        // Nobody hears of what was written for the one before.
        self.app.unheard_writes.clear();
        (self.page, self.has_threads) = (Json::Null, false);
        let brings = self.brings.clone().filter(|_| brought);
        let link = brings.as_ref().map(|it| it.link.as_str());
        self.app.starts_by(link);
        if let Some(Brings { log, .. }) = &brings
            && self.app.homes.sign_in.is_under_way()
        {
            self.app.reads_log(log);
            self.comes_in = self.app.homes.is_signed_in();
            if self.comes_in && self.mind.is_called_off && !was_lost {
                self.is_wrong("what they called off signs them in");
            }
            if self.comes_in {
                self.mind.has = has_any(&self.app.kept.as_ref().unwrap().comes_to());
                (self.mind.removal, self.mind.is_called_off) = (Removal::Unasked, false);
            }
        }
        // Where that could not be kept they were told so by then.
        self.mind.is_out &= !self.app.homes.is_signed_in();
        self.mind.is_lost = was_lost && self.mind.is_out;
        self.app.comes();
        self.hears(before);
        // What can't be read is there as it was.
        let has = has_any(&self.app.kept.as_ref().unwrap().comes_to());
        self.mind = Mind {
            has,
            removal: Removal::Unasked,
            ..self.mind
        };
        true
    }

    /// They hear what was said since, and the program could have ended at each moment of
    /// it: they wanted what they did `before` until something came of the press.
    fn hears(&mut self, before: Mind) {
        let life = std::mem::take(&mut self.app.life);
        let is_stuck = self.fails.is_some_and(|it| !it.is_full);
        let was_stuck = std::mem::replace(&mut self.was_stuck, is_stuck);
        let is_stuck = is_stuck || was_stuck;
        let is_told = |it: &Life| matches!(it, Life::Shows(page) if page["notice"] == "not_kept");
        // It may stand before them from before, and say the same of this.
        let is_told = self.page["notice"] == "not_kept" || life.iter().any(is_told);
        // Nobody can be told yet of what the disk does not take and nobody heard of, or
        // the host hears of just now.
        let is_unheard =
            !self.app.unheard_writes.is_empty() && self.app.folder.finds() != self.app.homes.kept;
        let was_unheard = std::mem::replace(&mut self.was_unheard, is_unheard);
        self.mind.is_lost |= (is_stuck || was_unheard) && is_told;
        let is_lost = self.mind.is_lost || is_unheard || was_unheard;
        let now = (self.app.kept.clone().unwrap(), self.app.holder.as_it_is());
        let mut disk = None;
        let comes_in = std::mem::take(&mut self.comes_in);
        let mut came = false;
        for it in life {
            match it {
                Life::Finds(kept, holder) => {
                    let mind = Mind {
                        is_lost,
                        ..self.mind
                    };
                    let found = self.finds(&kept, &holder);
                    let is_so = self.agrees(mind, found);
                    let is_so = is_so.and_then(|()| self.calls_off(mind, &kept, &holder));
                    let may_be_before = (!came || comes_in) && self.agrees(before, found).is_ok();
                    if let Err(why) = is_so
                        && !may_be_before
                    {
                        self.is_wrong(&format!("{why} where it ends meanwhile"));
                    }
                    disk = Some(*kept);
                }
                Life::Says(reason) => {
                    came = true;
                    let is_owed = disk.as_ref().map(|it| it.owed == Some(Owed::Removal));
                    self.mind.removal = match &*reason {
                        "key_not_deleted" | "removal_not_written" => {
                            if is_owed == Some(true) {
                                self.is_wrong("the disk has it");
                            }
                            Removal::No
                        }
                        "removal_stands" | "removal_may_stand" => Removal::Stands,
                        "removal_goes_on" | "key_stays" => Removal::GoesOn,
                        _ => self.mind.removal,
                    };
                }
                Life::Shows(page) => {
                    came |= is_of_this(&page);
                    let disk = disk.as_ref().unwrap_or(&now.0);
                    if page["left"] == "removed" {
                        self.mind.removal = Removal::Done;
                        if has_any(disk) || disk.owed.is_some() {
                            self.is_wrong("it is not done");
                        }
                    }
                    let is_in = disk.comes_to().account.is_some_and(|it| it.signed_in);
                    if page["left"] == "signed_out" && is_in {
                        self.is_wrong("they are not out");
                    }
                    if page["left"] == "signed_out" && disk.owed == Some(Owed::Removal) {
                        self.is_wrong("more than that they are out");
                    }
                    let is_asked_again = page["page"] == "sign_out";
                    if is_asked_again && self.mind.removal == Removal::Asked {
                        self.mind.removal = Removal::No;
                    }
                    self.page = page;
                }
                Life::Closes => {
                    came |= is_of_this(&self.page);
                    self.page = Json::Null;
                }
            }
        }
        let found = self.finds(&now.0, &now.1);
        let mind = Mind {
            is_lost,
            ..self.mind
        };
        let is_so = self.agrees(mind, found);
        let is_so = is_so.and_then(|()| self.calls_off(mind, &now.0, &now.1));
        if let Err(why) = is_so {
            self.is_wrong(why);
        }
    }

    fn finds(&mut self, kept: &Kept, holder: &FakeHolder) -> Found {
        let it = format!("{} {}", kept.write(), holder.as_a_word());
        *(self.starts.found.entry(it)).or_insert_with(|| comes_to(kept, holder))
    }

    /// Whether what they called off signs nobody in, if their browser brings it back.
    fn calls_off(
        &mut self,
        mind: Mind,
        kept: &Kept,
        holder: &FakeHolder,
    ) -> Result<(), &'static str> {
        let Some(brings) = self.brings.as_ref().filter(|_| mind.is_called_off) else {
            return Ok(());
        };
        let it = format!("{} {} {}", brings.link, kept.write(), holder.as_a_word());
        let known = self.starts.let_in.entry(it);
        if *known.or_insert_with(|| is_let_in(kept, holder, brings)) && !mind.is_lost {
            return Err("what they called off signs them in");
        }
        Ok(())
    }

    /// Whether the next start is what they know.
    fn agrees(&self, mind: Mind, found: Found) -> Result<(), &'static str> {
        let may_be_gone = matches!(
            mind.removal,
            Removal::Asked | Removal::Stands | Removal::GoesOn | Removal::Done
        );
        let is_gone = matches!(mind.removal, Removal::GoesOn | Removal::Done);
        let is_as_ever = self.is_well && self.start.is_in() && mind.has;
        match () {
            () if found.is_in && mind.is_out && !mind.is_lost => Err("they are in"),
            () if mind.has && !found.has && !may_be_gone => Err("all of theirs is gone"),
            () if found.has && is_gone => Err("something is there"),
            () if is_as_ever && !may_be_gone && found.is_in == mind.is_out => Err("they are out"),
            () => Ok(()),
        }
    }

    /// Once nothing fails any more, whoever goes on gets to have everything removed.
    fn gets_out(&mut self) {
        self.app.holder.lock(false);
        self.app.holder.comes_back();
        self.fails = None;
        self.app.folder.fails(None);
        self.is_shut = false;
        self.app.shuts(false);
        self.app.holds_writes = false;
        self.app.hears_of_writes();
        for _ in 0..2 {
            let before = self.mind;
            self.app.pass(31_000);
            self.app.comes();
            self.hears(before);
        }
        for _ in 0..8 {
            if !has_any(self.app.kept.as_ref().unwrap()) {
                return;
            }
            let event = match &self.page["page"] {
                _ if self.offers_removal() => Event::Removes,
                page if page == "notice" => Event::Cancels,
                _ if self.app.homes.is_signed_in() => Event::SignsOut,
                page if page == "sign_in" => Event::SignsIn,
                _ => Event::Starts,
            };
            self.does(event);
            if event == Event::SignsIn && self.page["step"] != "start" {
                return;
            }
        }
        let page = self.page.to_string();
        self.is_wrong(&format!("they get nowhere from {page}"));
    }
}

const NO_KEY: &str = "say \"key_not_deleted\"";

fn presses(app: &mut App, act: &str) {
    app.submits(&json!({"page": "sign_in", "act": {act: {}}}));
}

/// The app where the device's key does not open, and is tried no more.
fn with_a_shut_key() -> App {
    let (kept, holder) = Start::KeyShut.has();
    let mut app = started(&kept, &holder);
    for _ in 0..6 {
        app.pass(1_000);
    }
    assert_eq!(app.shown["page"]["why"], "key_unopened");
    app.did();
    app
}

/// The disk fails for want of room, or whole.
fn fails_by(is_stuck: bool) -> Fails {
    if is_stuck { Fails::STUCK } else { Fails::FULL }
}

/// It does once one more record is written.
fn once_more(fails: Fails) -> Fails {
    let after = Fails::STEPS;
    Fails { after, ..fails }
}

/// That nothing could be removed is no word that they stay.
#[test]
fn whoever_signs_out_where_nothing_could_be_removed_is_out_at_the_next_start() {
    let fails: [fn(&mut App); 2] = [
        |app| app.holder.goes_away(),
        |app| app.folder.fails(Some(Fails::FULL)),
    ];
    for (nth, fails) in fails.into_iter().enumerate() {
        let mut app = kept();
        app.signs_out();
        fails(&mut app);
        app.submits(&answer("remove"));
        assert!(app.did().iter().any(|it| it.starts_with("say")), "{nth}");
        assert_eq!(app.leaves_by(), how(&[]));
        assert_eq!(app.quits(), ["quit"]);
        app.folder.fails(None);
        app.starts_again();
        assert!(!app.homes.is_signed_in(), "{nth}");
        assert_eq!(app.shown["page"], first_page("signed_out"));
        assert_eq!(app.keeps(), [("alice".to_owned(), true)], "{nth}");
    }
}

/// A removal is under way or called off before anything else of theirs counts, a link to a
/// home that is pressed meanwhile or not: nobody comes in whom it takes along later.
#[test]
fn nobody_comes_in_while_a_removal_is_written() {
    let mut app = with_a_shut_key();
    app.holds_writes = true;
    presses(&mut app, "remove");
    app.comes_back(LINK);
    presses(&mut app, "start");
    assert!(!app.homes.sign_in.is_under_way());
    app.holds_writes = false;
    app.hears_of_writes();
    assert_eq!(app.shown["page"]["left"], "removed");
    app.signs_in(&FakeLog::new(1), "alice");
    app.starts_again();
    assert!(app.homes.is_signed_in());
}

/// A key that does not open is in nobody's way, whether or not what keeps it answers.
#[test]
fn everything_is_removed_where_the_key_does_not_open_and_nothing_answers_for_it() {
    for is_locked in [false, true] {
        let mut app = with_a_shut_key();
        match is_locked {
            true => app.holder.lock(true),
            false => app.holder.goes_away(),
        }
        presses(&mut app, "remove");
        assert_eq!(app.shown["page"]["left"], "removed");
        assert!(!has_any(app.kept.as_ref().unwrap()));
        // It goes once that can be.
        app.holder.lock(false);
        app.holder.comes_back();
        app.starts_again();
        assert_eq!((app.holder.holds(), app.holder.left()), (Holds::Nothing, 0));
    }
}

/// That they sign out needs no room, and where not even that can be kept they are told.
#[test]
fn whoever_signs_out_is_out_at_the_next_start_or_told_that_they_are_not() {
    for is_stuck in [false, true] {
        let mut app = kept();
        app.folder.fails(Some(fails_by(is_stuck)));
        app.signs_out();
        let is_told = app.shown["page"]["notice"] == "not_kept";
        assert_eq!(is_told, is_stuck);
        assert_eq!(app.quits(), ["quit"]);
        app.starts_again();
        assert_eq!(app.homes.is_signed_in(), is_stuck);
        assert_eq!(app.keeps(), [("alice".to_owned(), true)]);
    }
}

/// Whoever read that something could not be kept is told so again where it is that they
/// are to be out.
#[test]
fn whoever_signs_out_is_told_again_that_it_can_not_be_kept() {
    let mut app = kept();
    app.loses_a_change();
    app.folder.fails(Some(Fails::STUCK));
    for _ in 0..2 {
        assert_eq!(app.shown["page"]["notice"], "not_kept");
        app.closes();
        app.signs_out();
    }
}

/// That they are signed out is said by the disk's word. It mostly has that they asked for
/// it by then, and where it does not they hear of it once it has.
#[test]
fn whoever_signs_out_is_told_so_once_the_disk_has_it() {
    let mut app = kept();
    app.folder.fails(Some(Fails::STUCK));
    app.signs_out();
    assert_eq!(app.shown["page"]["notice"], "not_kept");
    app.closes();
    app.submits(&answer("sign_out"));
    assert!(!app.homes.is_signed_in());
    assert_eq!(app.shown["page"].get("left"), None);
    app.folder.fails(None);
    app.pass(30_000);
    assert_eq!(app.shown["page"], first_page("signed_out"));
}

/// What was written before says nothing of it, as long as another write is on its way.
#[test]
fn whoever_stayed_and_signs_out_again_is_told_by_the_last_of_what_is_written() {
    let mut app = kept();
    app.signs_out();
    app.pass(READ_MS);
    app.holds_writes = true;
    app.folder.fails(Some(once_more(Fails::STUCK)));
    // By its window: the next press for it goes.
    assert!(app.closes_the_window());
    app.pass(READ_MS);
    app.signs_out();
    assert!(!app.homes.is_signed_in());
    assert_eq!(app.shown["page"].get("left"), None);
    app.holds_writes = false;
    app.folder.fails(None);
    app.hears_of_writes();
    app.closes();
    app.pass(30_000);
    assert_eq!(app.shown["page"], first_page("signed_out"));
}

/// That they are out says nothing of what the next start takes: as long as the disk may
/// have it that everything goes, whoever signs out all the same hears that again, and that
/// they are signed out once it is called off. Whoever stays hears that it is not kept.
#[test]
fn whoever_signs_out_while_a_removal_stands_is_told_so_there_too() {
    for (signs_out, is_blind) in [(true, false), (true, true), (false, false)] {
        let mut app = kept();
        app.signs_out();
        app.pass(READ_MS);
        app.holder.lock(true);
        app.folder.fails(Some(Fails {
            is_blind,
            ..once_more(Fails::STUCK)
        }));
        app.submits(&answer("remove"));
        // Where nothing can be read either, nobody can say.
        let stands = ["removal_stands", "removal_may_stand"][usize::from(is_blind)];
        let stands = format!("say \"{stands}\"");
        assert_eq!(app.did(), [stands.as_str()]);
        app.pass(READ_MS);
        if signs_out {
            app.submits(&answer("sign_out"));
            assert!(!app.homes.is_signed_in());
            assert_eq!(app.shown["page"].get("left"), None);
            assert_eq!(app.shown["page"]["step"], "start");
            let did = app.did();
            let says = |it: &&String| it.starts_with("say");
            assert_eq!(did.iter().find(says), Some(&stands));
            // Nobody comes in whom it would take along.
            presses(&mut app, "start");
            assert_eq!(app.did(), [stands.as_str()]);
        } else {
            app.closes();
            assert_eq!(app.shown["page"]["notice"], "not_kept");
            app.closes();
        }
        app.folder.fails(None);
        app.pass(30_000);
        assert_eq!(app.kept.as_ref().unwrap().owed, None);
        if signs_out {
            assert_eq!(app.shown["page"], first_page("signed_out"));
        }
        app.holder.lock(false);
        app.starts_again();
        assert_eq!(app.homes.is_signed_in(), !signs_out);
        assert_eq!(app.keeps(), [("alice".to_owned(), true)]);
    }
}

/// That nothing was removed is said once the next start removes nothing. Where that can't
/// be had, they are told what it does.
#[test]
fn a_removal_that_the_disk_has_is_said_to_stand_until_it_does_not() {
    for is_stuck in [false, true] {
        let mut app = kept();
        app.signs_out();
        app.holder.lock(true);
        app.folder.fails(Some(once_more(fails_by(is_stuck))));
        app.submits(&answer("remove"));
        let says = if is_stuck {
            "say \"removal_stands\""
        } else {
            NO_KEY
        };
        assert_eq!(app.did(), [says]);
        let owed = if is_stuck {
            Owed::Removal
        } else {
            Owed::SignOut
        };
        assert_eq!(app.kept.as_ref().unwrap().owed, Some(owed));
        // It is tried again, and said of itself once it could be.
        if is_stuck {
            app.pass(30_000);
            assert!(app.did().is_empty(), "they know");
            app.folder.fails(None);
            app.pass(30_000);
            assert_eq!(app.did(), [NO_KEY]);
            app.closes();
            app.starts_again();
            assert!(app.homes.is_signed_in());
            continue;
        }
        app.closes();
        assert_eq!(
            app.shown["page"]["notice"], "not_kept",
            "that they stay is not"
        );
        app.starts_again();
        assert!(!app.homes.is_signed_in());
        assert_eq!(app.keeps(), [("alice".to_owned(), true)]);
    }
}

/// What was called off signs nobody in, also where a browser brings it back to a start
/// and the disk had no room for that it was. Where not even that can be had they are told.
#[test]
fn a_sign_in_that_was_called_off_signs_nobody_in_at_a_start() {
    for fails in [None, Some(Fails::FULL), Some(Fails::STUCK)] {
        let mut app = kept();
        app.signs_out();
        app.submits(&answer("sign_out"));
        presses(&mut app, "start");
        assert_eq!(app.shown["page"]["step"], "waiting");
        let log = FakeLog::new(1);
        let link = link_of(&app.homes.sign_in.attempt().unwrap(), &log);
        app.folder.fails(fails);
        presses(&mut app, "cancel");
        let is_told = app.shown["page"]["notice"] == "not_kept";
        assert_eq!(is_told, fails == Some(Fails::STUCK));
        app.starts_by(Some(&link));
        if app.homes.sign_in.is_under_way() {
            app.reads_log(&log);
        }
        assert_eq!(app.homes.is_signed_in(), is_told, "{fails:?}");
        // One that was not called off does.
        assert!(is_told || app.keeps().len() == 1);
    }
}

/// A write that is done counts, whatever one of its steps said and whether or not what was
/// there before could be cleared away.
#[test]
fn a_removal_that_is_written_stands_whatever_its_write_said() {
    let cleans_nothing = Fails {
        after: 2,
        ..Fails::STUCK
    };
    for fails in [NAMED, cleans_nothing] {
        let mut app = kept();
        app.signs_out();
        app.holder.goes_away();
        app.folder.fails(Some(fails));
        app.submits(&answer("remove"));
        assert_eq!(app.did(), ["say \"removal_stands\""], "{fails:?}");
        assert_eq!(app.kept.as_ref().unwrap().owed, Some(Owed::Removal));
    }
}

/// The app starts anew for no update while the next start would remove everything: what was
/// only said to come would be done by that.
#[test]
fn no_update_is_put_in_place_while_a_removal_stands() {
    let mut app = kept();
    app.hears_of("2.2.0");
    app.begins_update();
    app.signs_out();
    app.holder.lock(true);
    app.folder.fails(Some(once_more(Fails::STUCK)));
    app.submits(&answer("remove"));
    assert_eq!(app.kept.as_ref().unwrap().owed, Some(Owed::Removal));
    let now = app.now();
    let (is_installed, acts) = app.homes.installs(now);
    app.done(acts);
    assert!(!is_installed && app.homes.gives_way(false, now).is_empty());
    // It is asked about again, and goes on once the disk has it that nothing is removed.
    app.folder.fails(None);
    app.pass(30_000);
    app.closes();
    app.begins_update();
    let (is_installed, acts) = app.homes.installs(app.now());
    app.done(acts);
    assert!(is_installed);
}

/// Whoever asked to be out as their key turned out not to open is out, also where it
/// opens again one day.
#[test]
fn whoever_signs_out_as_their_key_does_not_open_is_out_where_it_does_again() {
    let (kept, holder) = Start::KeyShut.has();
    let mut app = started(&kept, &holder);
    app.signs_out();
    for _ in 0..6 {
        app.pass(1_000);
    }
    assert_eq!(app.shown["page"]["why"], "key_unopened");
    app.holder.shuts(false);
    app.starts_again();
    app.pass(1_000);
    assert!(!app.homes.is_signed_in());
}

/// Whoever quits as a removal is being written has it, or is out at the least.
#[test]
fn whoever_quits_while_a_removal_is_written_has_it() {
    for is_full in [false, true] {
        let mut app = kept();
        app.signs_out();
        app.holds_writes = true;
        app.folder.fails(is_full.then_some(Fails::FULL));
        app.submits(&answer("remove"));
        assert_eq!(app.quits(), ["quit"]);
        app.folder.fails(None);
        app.holds_writes = false;
        app.unheard_writes.clear();
        app.starts_again();
        assert!(!app.homes.is_signed_in(), "{is_full}");
        assert_eq!(app.keeps().len(), usize::from(is_full));
    }
}

/// What is kept and can't be read stays as it is, and the key with it: nothing is begun,
/// and nobody is another's. It is read again by itself, and as they press for it.
#[test]
fn nothing_is_taken_away_where_what_is_kept_cannot_be_read() {
    for presses_for_it in [false, true] {
        let mut app = kept();
        let (was, key) = (app.kept.clone(), app.holder.key());
        app.shuts(true);
        app.starts_again();
        let said = json!({"page": "sign_in", "step": "failed", "why": "unread", "others": true});
        assert_eq!(app.shown["page"], said);
        app.did();
        presses(&mut app, "start");
        assert_eq!(app.did(), ["say \"still_unread\""]);
        // Nobody comes by a home there, and nothing that changes is written over it.
        assert!(!app.homes.may_come_first());
        let mut acts = Vec::new();
        app.homes
            .keeps(|kept| kept.hushed = !kept.hushed, &mut acts);
        app.done(acts);
        // Soon at first, and then after longer each time.
        let again = app.now().steady + 2_000;
        app.pass(1_000);
        assert_eq!(app.homes.due(app.now()), Some(again));
        app.pass(5 * AGAIN_MS);
        assert_eq!(app.did(), [""; 0]);
        assert_eq!(app.shown["page"], said);
        assert_eq!((&app.kept, app.holder.key()), (&was, key));
        app.shuts(false);
        match presses_for_it {
            true => presses(&mut app, "start"),
            false => app.pass(AGAIN_MS),
        }
        assert!(app.homes.is_signed_in() && app.homes.sign_in_page.is_none());
        assert_eq!(app.keeps(), [("alice".to_owned(), true)]);
        assert_eq!(app.holder.key(), key);
    }
}

/// What is found while that everything goes is being written over it changes nothing:
/// the page stands, as for every removal.
#[test]
fn what_is_found_as_everything_goes_is_not_gone_by() {
    let mut app = kept();
    app.shuts(true);
    app.starts_again();
    app.holds_writes = true;
    presses(&mut app, "remove");
    let page = app.shown["showing"].clone();
    app.pass(AGAIN_MS);
    assert!(!app.homes.is_signed_in());
    assert_eq!(app.shown["showing"], page);
    app.holds_writes = false;
    app.hears_of_writes();
    assert_eq!(app.shown["page"], first_page("removed"));
}

/// The link that the process was started with waits with it: what they signed in their
/// browser signs them in as soon as what is kept reads.
#[test]
fn a_link_waits_for_what_is_kept_to_be_read() {
    let (mut app, alice) = (kept(), FakeLog::new(1));
    app.signs_out();
    app.submits(&answer("sign_out"));
    app.begins();
    let link = link_of(&app.homes.sign_in.attempt().unwrap(), &alice);
    app.shuts(true);
    app.starts_by(Some(&link));
    assert_eq!(app.shown["page"]["why"], "unread");
    app.shuts(false);
    app.pass(AGAIN_MS);
    assert_eq!(app.shown["page"]["step"], "signing_in");
    app.reads_log(&alice);
    assert!(app.homes.is_signed_in());
}

/// One that comes later takes its place, and nobody is told that they did not ask for
/// what this app may have asked for.
#[test]
fn the_last_link_is_what_waits_for_what_is_kept_to_be_read() {
    let mut app = kept();
    app.shuts(true);
    app.starts_by(Some(&format!(
        "{SCHEME}:/account/none?attempt={}",
        "A".repeat(43)
    )));
    app.comes_back(LINK);
    assert_eq!(app.shown["page"]["why"], "unread");
    app.shuts(false);
    app.pass(AGAIN_MS);
    assert!(app.homes.is_signed_in());
    assert_eq!(app.shown["page"]["page"], "homes");
    assert_eq!(app.shown["page"]["offered"], LINK);
}

/// What can't be read goes where its person says so, and by nothing else.
#[test]
fn everything_is_removed_where_what_is_kept_cannot_be_read() {
    for fails in ["nothing", "the disk", "the keyring"] {
        let mut app = kept();
        let was = app.kept.clone();
        app.shuts(true);
        app.starts_again();
        app.folder
            .fails((fails == "the disk").then_some(Fails::STUCK));
        app.holder.lock(fails == "the keyring");
        app.did();
        presses(&mut app, "remove");
        let said = app.did().into_iter().find(|it| it.starts_with("say"));
        match fails {
            "nothing" => assert_eq!(said, None),
            "the disk" => {
                assert_eq!(said.unwrap(), "say \"removal_not_written\"");
                assert_eq!((&app.kept, app.holder.holds()), (&was, Holds::Own));
                assert_eq!(app.shown["page"]["why"], "unread");
                app.folder.fails(None);
                presses(&mut app, "remove");
            }
            _ => {
                assert_eq!(said.unwrap(), "say \"key_stays\"");
                assert_eq!((app.keeps(), app.holder.holds()), (Vec::new(), Holds::Own));
                app.holder.lock(false);
                presses(&mut app, "remove");
            }
        }
        assert_eq!(app.shown["page"], first_page("removed"), "{fails}");
        assert_eq!(
            (app.keeps(), app.holder.holds()),
            (Vec::new(), Holds::Nothing)
        );
    }
}

/// That something could not be kept is told while it is so. Once it is kept after all,
/// nobody is told of it any more who was not by then.
#[test]
fn a_notice_that_nobody_read_goes_once_all_is_kept() {
    let mut app = kept();
    app.signs_out();
    app.holds_writes = true;
    app.loses_a_change();
    app.folder.fails(None);
    // The page that they pressed on stands by then, so it waits behind that.
    app.submits(&answer("remove"));
    app.holds_writes = false;
    app.hears_of_writes();
    assert_eq!(app.shown["page"], first_page("removed"));
}

/// Its page stands until they heard what came of it, whatever they press there.
#[test]
fn the_page_of_a_removal_stands_until_the_disk_says_what_came_of_it() {
    let mut app = kept();
    app.signs_out();
    app.pass(READ_MS);
    app.holds_writes = true;
    app.submits(&answer("remove"));
    let page = app.shown["showing"].clone();
    app.closes();
    assert!(!app.closes_the_window());
    assert!(app.signs_out().is_empty() && app.homes.is_signed_in());
    app.pass(2 * ANSWERS_MS);
    assert_eq!(
        (&app.shown["showing"], app.holder.holds()),
        (&page, Holds::Own)
    );
    app.holder.goes_away();
    app.holds_writes = false;
    app.did();
    app.hears_of_writes();
    assert!(app.did().contains(&NO_KEY.to_owned()));
    app.closes();
    assert!(!app.homes.surface.is_open());
}

/// Every order of so many things, from `start`. What is wrong in many of them is told
/// once, by the first.
fn in_every_order(start: Start) {
    const MANY: usize = 3;
    let (mut starts, mut wrong) = (Starts::default(), BTreeMap::new());
    let (has, mut tried) = (start.has(), 0);
    // Each that is gone on from, with what can be after it.
    let mut orders = VecDeque::from([(Vec::new(), EVENTS.to_vec())]);
    while let Some((before, next)) = orders.pop_front() {
        for event in &next {
            let events = [&before[..], &[*event]].concat();
            let goes_on = events.len() < MANY;
            if event.is_around_them() {
                // Time goes by too, and brings what could not be before.
                orders.extend(goes_on.then(|| (events, EVENTS.to_vec())));
                continue;
            }
            let they_write = events.contains(&Event::Writes);
            let order = Order { start, events };
            let mut world = World::new(start, &has, they_write, &mut starts);
            if !order.events.iter().all(|event| world.does(*event)) {
                continue;
            }
            tried += 1;
            let mut can_be = EVENTS.to_vec();
            if goes_on {
                world.waits();
                can_be.retain(|event| world.can_be(*event));
            }
            world.gets_out();
            if let Some(why) = world.wrong {
                let (_, many) = wrong.entry(why).or_insert_with(|| (order.to_string(), 0));
                *many += 1;
            } else if goes_on {
                orders.push_back((order.events.clone(), can_be));
            }
        }
    }
    eprintln!(
        "{start:?}: {tried} orders, and {} starts",
        starts.found.len()
    );
    assert!(wrong.is_empty(), "{wrong:#?}");
}

#[test]
fn what_is_owed_to_whoever_is_asked_how_is_what_they_were_told_in_every_order() {
    in_every_order(Start::Asked);
}

#[test]
fn what_is_owed_to_whoever_is_signed_in_is_what_they_were_told_in_every_order() {
    in_every_order(Start::SignedIn);
}

#[test]
fn what_is_owed_where_the_key_does_not_open_is_what_they_were_told_in_every_order() {
    in_every_order(Start::KeyShut);
}

#[test]
fn what_is_owed_where_what_is_kept_cannot_be_read_is_what_they_were_told_in_every_order() {
    in_every_order(Start::Unread);
}

/// An order that says which it was where the host itself ends in it.
struct Order {
    start: Start,
    events: Vec<Event>,
}

impl std::fmt::Display for Order {
    fn fmt(&self, to: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(to, "{:?}, {:?}", self.start, self.events)
    }
}

impl Drop for Order {
    fn drop(&mut self) {
        if std::thread::panicking() {
            eprintln!("{self}");
        }
    }
}
