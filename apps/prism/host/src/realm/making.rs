// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! An account that is made here for somebody new (`making`), on the page of the
//! sign-in and in its place.
//!
//! What they gave before they said that they are new, a home's address or its link, is
//! gone to by itself once they have their account: one touch more lets this device in
//! there.
//!
//! **What was sent is theirs to finish** (`Kept::unfinished`). Whoever leaves the page, or
//! signs in to another account, leaves that where it is: a start leads to it, and so does
//! whoever says that they are new, or types its name. Before anything was sent nothing of
//! it stays, and nothing was written down. An answer that comes after they left says
//! nothing to anybody. Whoever closes its window ends the app.

use prima::digest::Digest;
use prima::identity::registry::{Refused, Undone};
use prima::identity::{Identifier, State};
use prima::json::object;
use prima::{Class, GateRejection};

use super::asking::{Came, Window};
use super::{Act, Homes};
use crate::bridge::FormEnd;
use crate::making::{self, Answered, Begun, Making, named as read_as};
use crate::outside::{Now, Steady};
use crate::passkeys::Ungiven;
use crate::refusals::refused;
use crate::signin::{Directory, Step};
use crate::system::Asked;
use crate::system::page::{MakingAct, MakingPage, Page};
use crate::wire::{Raw, Text};

/// The one account that is being made, and what goes with it here.
pub(super) struct Makes {
    making: Making,
    /// What they gave to go to a home, before they said that they are new.
    gave: Option<Text>,
    /// The write by which it is on the disk, until that is done.
    write: Option<u64>,
    /// The names that its page asks about as they type, by the number of each question.
    looks: Vec<(u64, String, Asked)>,
}

impl Makes {
    fn of(making: Making, gave: Option<Text>) -> Self {
        Self {
            making,
            gave,
            write: None,
            looks: Vec::new(),
        }
    }

    /// The name that its page asked about by the question of that `number`.
    fn looked(&self, number: u64) -> Option<&str> {
        let look = self.looks.iter().find(|it| it.0 == number)?;
        Some(&look.1)
    }
}

/// What a page that sent something hears where nothing came of it, by the name of why.
fn not_done(why: &'static str) -> GateRejection {
    let (class, message) = match why {
        "name_taken" => (Class::Conflict, "Somebody has that name. Choose another."),
        "name_none" => (
            Class::InvalidArgument,
            "A name has small letters and numbers, with single hyphens between them: 39 at most.",
        ),
        "terms_newer" => (Class::Conflict, "The terms have changed. Read them again."),
        "too_often" => (
            Class::RateLimited,
            "That was asked too often. Try again in a while.",
        ),
        _ => (
            Class::Unavailable,
            "The account service doesn’t answer. Try again.",
        ),
    };
    refused(class, why, message)
}

impl Homes {
    /// Somebody is new, and has an account made here, or finishes the one that was begun
    /// last. They `gave` the address or the link of a home before.
    pub(super) fn makes_account(&mut self, gave: Option<Text>, now: Now, acts: &mut Vec<Act>) {
        self.yours = None;
        let mut begun = self.kept.unfinished.iter().rev();
        if let Some(begun) = begun.find(|it| !it.is_named).cloned() {
            return self.finishes(begun, gave, now, acts);
        }
        let directory = self.sign_in.directory().clone();
        let (making, done) = Making::begins(directory, self.last_asked);
        self.making = Some(Makes::of(making, gave));
        self.makes(done, now, acts);
    }

    /// The process started with nobody signed in, and finds the account that was begun
    /// last.
    pub(super) fn goes_on_making(&mut self, now: Now, acts: &mut Vec<Act>) {
        if let Some(begun) = self.kept.unfinished.last().cloned() {
            self.finishes(begun, None, now, acts);
        }
    }

    /// `begun` is gone on with. Of one that has its name already its person hears that it
    /// is theirs, and signs in.
    fn finishes(&mut self, begun: Begun, gave: Option<Text>, now: Now, acts: &mut Vec<Act>) {
        self.drops_making();
        if begun.is_named {
            return self.says_it_is_theirs(begun.name.to_string(), now, acts);
        }
        let directory = self.sign_in.directory().clone();
        let (making, done) = Making::goes_on_with(directory, begun, self.last_asked);
        self.making = Some(Makes::of(making, gave));
        self.makes(done, now, acts);
    }

    fn says_it_is_theirs(&mut self, name: String, now: Now, acts: &mut Vec<Act>) {
        self.drops_making();
        self.yours = Some(name);
        self.step = Step::Start;
        self.follow_step(now, acts);
    }

    /// It is gone on with no more in this process.
    fn drops_making(&mut self) -> Option<Makes> {
        let makes = self.making.take()?;
        self.last_asked = makes.making.last();
        Some(makes)
    }

    /// What was begun here by the name that somebody `typed`.
    fn begun_as(&self, typed: &str) -> Option<&Begun> {
        let name = read_as(typed)?;
        let mut begun = self.kept.unfinished.iter().rev();
        begun.find(|it| it.name == name)
    }

    /// What the page of it says, where one is being made.
    pub(super) fn making_page(&self) -> Option<Page> {
        let step = self.making.as_ref()?.making.says();
        let accounts = self.sign_in.accounts();
        Some(Page::Making(MakingPage { accounts, step }))
    }

    /// Whether the system's window is open for it, over `challenge`.
    pub(super) fn is_making_over(&self, challenge: &Digest) -> bool {
        let making = self.making.as_ref();
        making.is_some_and(|it| it.making.is_asking_for(challenge))
    }

    /// Does what the making says is to be done.
    fn makes(&mut self, done: Vec<making::Act>, now: Now, acts: &mut Vec<Act>) {
        for act in done {
            match act {
                making::Act::Show => self.present_step(now, acts),
                making::Act::Say(why) => {
                    if let Some(page) = self.sign_in_page {
                        self.says_on(page, not_done(why), now, acts);
                    }
                }
                making::Act::Asks { number, question } => {
                    acts.push(Act::Asks { number, question });
                }
                making::Act::Read(account) => acts.push(Act::Read(account)),
                making::Act::Make(make) => self.has_asked(Window::Make(make), acts),
                making::Act::Ask(ask) => self.has_asked(Window::Ask(ask), acts),
                making::Act::Keep(begun) => self.keeps_making(begun, now, acts),
                making::Act::LetGo(account) => {
                    let stays = |it: &Begun| it.account() != account;
                    self.keeps(|kept| kept.unfinished.retain(stays), acts);
                }
                making::Act::Copy(text) => {
                    if let Some(page) = self.sign_in_page {
                        acts.push(Act::CopySecret { page, text });
                    }
                }
                making::Act::IsMade { state, name } => self.is_made(&state, name, now, acts),
                making::Act::IsTheirs(name) => self.says_it_is_theirs(name, now, acts),
            }
        }
    }

    fn keeps_making(&mut self, begun: Box<Begun>, now: Now, acts: &mut Vec<Act>) {
        self.keeps(|kept| kept.begins(*begun), acts);
        let write = self.is_written_by();
        if let Some(makes) = &mut self.making {
            makes.write = Some(write);
        }
        self.makes_what_is_written(now, acts);
    }

    /// Whether it waits for the disk, of which its page says what there is to say.
    pub(super) fn is_making_written(&self) -> bool {
        self.making.as_ref().is_some_and(|it| it.write.is_some())
    }

    /// The disk said what came of a write, which the making may have waited for.
    pub(super) fn makes_what_is_written(&mut self, now: Now, acts: &mut Vec<Act>) {
        let write = self.making.as_ref().and_then(|it| it.write);
        let (Some(write), Some(makes)) = (write, self.making.as_mut()) else {
            return;
        };
        let is = self.unkept.is_none() && write <= self.writes.1;
        if is {
            makes.write = None;
        } else if self.unkept.is_none() {
            return;
        }
        let done = makes.making.is_written(is);
        self.makes(done, now, acts);
    }

    /// The account is theirs, with its name: they are signed in, and go to the home that
    /// they gave.
    fn is_made(&mut self, state: &State, name: String, now: Now, acts: &mut Vec<Act>) {
        let gave = self.drops_making().and_then(|it| it.gave);
        let done = match self.sign_in.has_made(state, name.clone()) {
            Ok(done) => done,
            Err(why) => {
                // Their account is there, and they sign in to it as anybody does.
                self.yours = Some(name);
                self.step = Step::Failed(why.into());
                return self.present_step(now, acts);
            }
        };
        self.is_named = true;
        // The list is there in the place of their page, and what they gave is added there.
        let page = self.sign_in_page.take();
        self.signed(done, now, acts);
        if let Some(page) = page {
            self.close_page(page, FormEnd::Done, now, acts);
        }
        if let (Some(Text(gave)), Some(page)) = (gave, self.switcher_page()) {
            self.add(page, &gave, now, acts);
        }
    }

    /// What was sent from its page, which is this one.
    pub(super) fn made_by(&mut self, page: u64, act: MakingAct, now: Now, acts: &mut Vec<Act>) {
        if matches!(act, MakingAct::Cancel | MakingAct::Browse) {
            self.makes_no_more(acts);
            self.step = Step::Start;
            if act == MakingAct::Browse {
                let done = self.sign_in.browse(&*self.draw, now.wall);
                return self.signed(done, now, acts);
            }
            return self.present_step(now, acts);
        }
        // Whoever begins anew with the name of what they began before goes on with that.
        if let MakingAct::Make { name, .. } = &act
            && self
                .making
                .as_ref()
                .is_some_and(|it| it.making.is_at_the_name())
            && let Some(begun) = self.begun_as(name).cloned()
        {
            let gave = self.making.as_mut().and_then(|it| it.gave.take());
            return self.finishes(begun, gave, now, acts);
        }
        // A key of the device's own comes with the account. Where it could have none they
        // would have one, and not be signed in.
        let can_be_in = match &act {
            MakingAct::Make { .. } => self.sign_in.can_have_a_key().is_ok(),
            _ => true,
        };
        let draw = self.draw.clone();
        let draw = &*draw;
        let Some(Makes { making, .. }) = &mut self.making else {
            return;
        };
        let (done, is_asked) = match act {
            MakingAct::Make { .. } if !can_be_in => (making.cannot_be_in(), false),
            MakingAct::Make { name, terms } => (making.makes(&name, &terms), true),
            MakingAct::Rename { name } => (making.renames(&name), true),
            MakingAct::Copy => (making.copies(), true),
            MakingAct::Saved => (making.saved(), false),
            MakingAct::Yes => (making.goes(), false),
            MakingAct::Show => (making.shows(), false),
            MakingAct::Accept { terms } => (making.agrees(&terms, draw, now), false),
            MakingAct::GoOn => (making.continues(draw, now), false),
            MakingAct::Another => (making.begins_anew(), false),
            MakingAct::Again => (making.tries_again(draw, now), false),
            MakingAct::Cancel | MakingAct::Browse => (Vec::new(), false),
        };
        // Of a name, and of what is copied, it hears once that is known.
        let hears_later = is_asked && !done.is_empty();
        self.makes(done, now, acts);
        if !hears_later && self.sign_in_page == Some(page) {
            self.present_step(now, acts);
        }
    }

    /// Its person left its page, or somebody is signed in. What was sent of it is there to be
    /// finished.
    pub(super) fn makes_no_more(&mut self, acts: &mut Vec<Act>) {
        self.yours = None;
        if self.drops_making().is_none() {
            return;
        }
        self.sign_in.needs_no_key();
        if self.unasked.is_some() || self.asks.is_some() {
            self.has_unasked(acts);
        }
    }

    /// Somebody else may be there, as behind a lock. Answers whether its page says
    /// something else for that.
    pub(super) fn locks_making(&mut self) -> bool {
        let locks = |it: &mut Makes| !it.making.locks().is_empty();
        self.making.as_mut().is_some_and(locks)
    }

    /// The code is on the clipboard, or it is not, and the page says which.
    pub fn code_copied(
        &mut self,
        page: u64,
        came: Result<(), GateRejection>,
        now: Now,
    ) -> Vec<Act> {
        let mut acts = Vec::new();
        match came {
            Ok(()) => {
                let copied = self.making.as_mut().map(|it| it.making.copied());
                self.makes(copied.unwrap_or_default(), now, &mut acts);
            }
            Err(why) => drop(self.says_on(page, why, now, &mut acts)),
        }
        self.tell(&mut acts);
        acts
    }

    /// Its page asks, as they type, whether `typed` is free.
    pub(super) fn looks_for_a_name(&mut self, asked: Asked, typed: &str, acts: &mut Vec<Act>) {
        let Some(makes) = &mut self.making else {
            return;
        };
        match makes.making.looks(typed) {
            Some((name, number, asks)) => {
                makes.looks.push((number, name.to_string(), asked));
                if let making::Act::Asks { number, question } = asks {
                    acts.push(Act::Asks { number, question });
                }
            }
            None => self.told(asked, Ok(named(typed.trim(), "none")), acts),
        }
    }

    /// What came of the question of that `number` (`Act::Asks`).
    pub fn answered_by_accounts(&mut self, number: u64, came: Answered, now: Now) -> Vec<Act> {
        let mut acts = Vec::new();
        let draw = self.draw.clone();
        let is_yours = |it: &str| self.begun_as(it).is_some_and(|it| it.is_named);
        let looked = self.making.as_ref().and_then(|it| it.looked(number));
        let is_yours = looked.is_some_and(is_yours);
        let Some(makes) = &mut self.making else {
            return acts;
        };
        let look = makes.looks.iter().position(|it| it.0 == number);
        if let Some(at) = look {
            let (_, name, asked) = makes.looks.remove(at);
            let Answered::Holder(came) = came else {
                return acts;
            };
            let said = match came {
                Ok(Some(_)) if is_yours => Ok(named(&name, "yours")),
                Ok(None) => Ok(named(&name, "free")),
                Ok(Some(_)) => Ok(named(&name, "taken")),
                Err(Undone::Refused(Refused::NoName)) => Ok(named(&name, "none")),
                Err(Undone::TooOften(_)) => Err(not_done("too_often")),
                Err(Undone::Refused(_) | Undone::Nothing) => Err(not_done("unreached")),
            };
            self.told(asked, said, &mut acts);
        } else {
            let done = makes.making.answered(number, came, &*draw, now);
            self.makes(done, now, &mut acts);
        }
        self.tell(&mut acts);
        acts
    }

    /// An account's log came, which the making may have asked for.
    pub(super) fn making_read(
        &mut self,
        account: &Identifier,
        directory: &Directory,
        now: Now,
        acts: &mut Vec<Act>,
    ) {
        let draw = self.draw.clone();
        if let Some(makes) = &mut self.making {
            let done = makes.making.read(account, directory, &*draw, now);
            self.makes(done, now, acts);
        }
    }

    /// What came of the system's window that was open for it.
    pub(super) fn making_hears(
        &mut self,
        challenge: &Digest,
        came: Result<Came, Ungiven>,
        now: Now,
        acts: &mut Vec<Act>,
    ) {
        if let Some(Makes { making, .. }) = &mut self.making {
            let done = match came {
                Ok(Came::Made(made)) => making.made(challenge, Ok(made), now),
                Ok(Came::Given(given)) => making.given(challenge, Ok(given), now),
                Err(why) => making.not_given(challenge, why, now),
            };
            self.makes(done, now, acts);
        }
    }

    pub(super) fn making_is_due(&self) -> Option<Steady> {
        self.making.as_ref()?.making.due()
    }

    pub(super) fn tick_making(&mut self, now: Now, acts: &mut Vec<Act>) {
        let draw = self.draw.clone();
        if let Some(makes) = &mut self.making {
            let done = makes.making.tick(&*draw, now);
            self.makes(done, now, acts);
        }
    }
}

/// How it is with a name, as the page that asked is told.
fn named(name: &str, is: &str) -> Raw {
    Raw::of(&object([("name", name.into()), ("is", is.into())]))
}
