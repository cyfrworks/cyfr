// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The one account of the app, and what its homes may do by it.
//!
//! A sign-in is the host's from its first page to the person's word that the
//! account is theirs, and the keys and the homes follow how it stands. So no
//! caller can have something signed, or a home dialed, for a person who is
//! signed out (rule 7).

use prima::identity::grammar::Home;

use super::{Act, Homes, Opened};
use crate::links::Return;
use crate::oauth::{Authorizing, Returned, Unopenable};
use crate::outside::Now;
use crate::signin::{self, Directory, Failure, Pending, Step};
use crate::sync::Sync;
use crate::system::page::{Page, SignInAct, SignInPage};

/// What a step is on the page. A failure is said by its name: the page has
/// the words.
fn page_of(step: Step) -> SignInPage {
    match step {
        Step::Start => SignInPage::Start,
        Step::Waiting { name, code } => SignInPage::Waiting { name, code },
        Step::ConfirmAccount { handle } => SignInPage::ConfirmAccount { account: handle },
        Step::Failed(why) => SignInPage::Failed {
            why: match why {
                Failure::NotAnswered => "not_answered",
                Failure::Expired => "expired",
                Failure::NotListed => "not_listed",
                Failure::NotTrusted => "not_trusted",
                Failure::Unreachable => "unreachable",
                Failure::NoKey => "no_key",
                Failure::KeyLocked => "key_locked",
                Failure::LockUnwatched => "lock_unwatched",
            }
            .to_owned(),
        },
    }
}

impl Homes {
    pub fn is_signed_in(&self) -> bool {
        self.sign_in.is_signed_in()
    }

    /// The process started, with the record `kept` of a pending key and the
    /// link it was started with. Whoever is signed out is asked to sign in.
    pub fn begin(&mut self, kept: Option<Pending>, link: Option<&str>, now: Now) -> Vec<Act> {
        let mut acts = Vec::new();
        let done = self.sign_in.started(kept, link, now.wall);
        self.signed(done, now, &mut acts);
        self.ask_to_sign_in(now, &mut acts);
        // A grant is of the session that asked for it, and that ended with
        // its process.
        if matches!(link.and_then(Return::parse), Some(Return::Grant { .. })) {
            acts.push(Act::NotFinished);
        }
        acts
    }

    /// The page of the sign-in as it stands. Where the device's lock cannot be
    /// watched nothing is ever signed, and the page says that and no more.
    fn sign_in_shown(&self) -> Page {
        Page::SignIn(match self.keys.fault() {
            Some(_) => page_of(Step::Failed(Failure::LockUnwatched)),
            None => self.step.clone(),
        })
    }

    /// Presents the page of the sign-in, where there is none and nobody is
    /// signed in, or whoever is would wait for what never comes.
    pub(super) fn ask_to_sign_in(&mut self, now: Now, acts: &mut Vec<Act>) {
        let is_well = self.is_signed_in() && self.keys.fault().is_none();
        if is_well || self.sign_in_page.is_some() {
            return;
        }
        let page = self.sign_in_shown();
        let (number, shown) = self.surface.queue_page(None, page, now.steady);
        self.opened.insert(number, Opened::Own);
        self.dismissed = false;
        self.sign_in_page = Some(number);
        self.surfaced(shown, now, acts);
    }

    /// What the sign-in says is to be done: its page is presented here, and
    /// the rest is the caller's. The keys follow it whatever it said.
    pub(super) fn signed(&mut self, done: Vec<signin::Act>, now: Now, acts: &mut Vec<Act>) {
        self.keys.follow(&self.sign_in);
        for act in done {
            match act {
                signin::Act::Show(step) => {
                    self.step = page_of(step);
                    self.present_step(now, acts);
                }
                signin::Act::SignedIn(_) => {
                    self.step = SignInPage::Start;
                    if let Some(page) = self.sign_in_page.take() {
                        self.close_page(page, now, acts);
                    }
                    acts.push(Act::SignIn(act));
                }
                signin::Act::Keep(_)
                | signin::Act::Forget
                | signin::Act::Remember(_)
                | signin::Act::Open(_)
                | signin::Act::Read(_) => acts.push(Act::SignIn(act)),
            }
        }
    }

    fn present_step(&mut self, now: Now, acts: &mut Vec<Act>) {
        let Some(number) = self.sign_in_page else {
            return self.ask_to_sign_in(now, acts);
        };
        let page = self.sign_in_shown();
        let shown = self.surface.replace_page(number, page, now.steady);
        self.surfaced(shown, now, acts);
    }

    /// What the person sent from the sign-in's page.
    pub(super) fn sign_in_step(&mut self, act: SignInAct, now: Now, acts: &mut Vec<Act>) {
        let done = match act {
            // An account would list a key that signs nothing.
            SignInAct::Start if self.keys.fault().is_some() => Vec::new(),
            SignInAct::Start => self.sign_in.start(&self.device, &*self.draw, now.wall),
            SignInAct::Cancel => self.sign_in.cancel(now.wall),
            SignInAct::Confirm => self.sign_in.confirm(now.wall),
        };
        let answers =
            |act: &signin::Act| matches!(act, signin::Act::Show(_) | signin::Act::SignedIn(_));
        let answered = done.iter().any(answers);
        self.signed(done, now, acts);
        if !answered {
            self.present_step(now, acts);
        }
    }

    /// A link brought the person back from the system's browser.
    pub fn returned(&mut self, link: &str, now: Now) -> Vec<Act> {
        let mut acts = Vec::new();
        match Return::parse(link) {
            Some(back @ Return::Grant { .. }) => {
                let of = self.grants.returned(back, now.wall);
                let is_its = |home: &Home, epoch: u64| {
                    let held = self.at(home).map(|at| &self.homes[at]);
                    held.is_some_and(|it| it.epoch == epoch && it.session.is_some())
                };
                acts.push(match of {
                    Some(Returned::Redeem(it)) if is_its(&it.home, it.epoch) => Act::Redeem(it),
                    Some(Returned::Redeem(_) | Returned::NotFinished) | None => Act::NotFinished,
                });
            }
            Some(back) => {
                let done = self.sign_in.returned(&back, now.wall);
                self.signed(done, now, &mut acts);
            }
            None => {}
        }
        acts
    }

    /// The window that the system had open for a page of the host's own was
    /// closed by its person: a sign-in that waits for it is cancelled.
    pub fn not_returned(&mut self, now: Now) -> Vec<Act> {
        let mut acts = Vec::new();
        if self.sign_in.is_under_way() {
            let done = self.sign_in.cancel(now.wall);
            self.signed(done, now, &mut acts);
        }
        acts
    }

    /// The account's log came, or it did not.
    pub fn account_read(&mut self, directory: &Directory, now: Now) -> Vec<Act> {
        let mut acts = Vec::new();
        let done = self.sign_in.read(directory, now.wall);
        self.signed(done, now, &mut acts);
        acts
    }

    /// `home` answered `vault.authorize`: the provider's page is opened, and
    /// its return is waited for in this session alone.
    pub fn authorizing(
        &mut self,
        home: &Home,
        answer: &Authorizing,
        now: Now,
    ) -> Result<Vec<Act>, Unopenable> {
        let held = self.at(home).map(|at| &self.homes[at]);
        let epoch = held
            .filter(|it| it.session.is_some())
            .map(|it| it.epoch)
            .ok_or(Unopenable::Expired)?;
        let page = self.grants.begin(home, epoch, answer, now.wall)?;
        Ok(vec![Act::Provider(page)])
    }

    /// The person signs out of their account: every session ends, every
    /// draft is dropped, no home is shown, and nothing is signed until they
    /// have signed in again.
    pub fn sign_out(&mut self, now: Now) -> Vec<Act> {
        let done = self.sign_in.sign_out();
        self.signed_out(done, now)
    }

    /// The account's log lists this device no more.
    pub fn removed(&mut self, now: Now) -> Vec<Act> {
        let done = self.sign_in.removed();
        self.signed_out(done, now)
    }

    fn signed_out(&mut self, done: Vec<signin::Act>, now: Now) -> Vec<Act> {
        let mut acts = Vec::new();
        self.keys.follow(&self.sign_in);
        for home in self.origins() {
            self.session_over(&home, now, &mut acts);
            acts.extend(self.with(&home, now, Sync::stop));
        }
        self.homes.clear();
        self.leave(None, now, &mut acts);
        self.signed(done, now, &mut acts);
        self.ask_to_sign_in(now, &mut acts);
        acts
    }
}
