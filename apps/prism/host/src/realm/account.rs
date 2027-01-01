// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The one account of the app, and what its homes may do by it.
//!
//! A sign-in is the host's from its first page to the person's word that the
//! account is theirs, and the keys and the homes follow how it stands. So no
//! caller can have something signed, or a home dialed, for a person who is
//! signed out (rule 7).

use prima::identity::Identifier;
use prima::identity::grammar::Home;
use prima::{Class, GateRejection};

use super::{Act, Calls, Homes, Opened};
use crate::bridge::FormEnd;
use crate::kept::{Kept, Unread};
use crate::keys::HolderError;
use crate::links::{GrantState, Page as Address, Return};
use crate::oauth::{Authorizing, Handed, Returned};
use crate::outside::{Now, Steady, Tries};
use crate::refusals::refused;
use crate::signin::{self, Directory, Failure, Holdup, SignIn, Step, Touch};
use crate::system::page::{Notice, Page, Passkey, SignInAct, SignInPage};
use crate::system::port::AccountFace;
use crate::update::is_newer;
use crate::way::leads_to_a_home;
use crate::wire::Raw;

/// What a step of `sign_in` is on the page, in an app that has homes of `others`
/// than its account or not, and was `offered` a link that waits or not. A failure
/// is said by its name: the page has the words.
fn page_of(step: Step, sign_in: &SignIn, (others, offered): (bool, bool)) -> SignInPage {
    let (accounts, passkey) = (sign_in.accounts(), sign_in.has_passkeys());
    let account = sign_in.account();
    let taken = account.and_then(|it| it.taken).map(Into::into);
    let account = account.map(AccountFace::from);
    match step {
        Step::Start => SignInPage::Start {
            accounts,
            passkey,
            taken,
            account,
            others,
            offered,
        },
        Step::Passkey(touch) => SignInPage::Passkey {
            accounts,
            touch: match touch {
                Touch::First => "first",
                Touch::Only => "only",
                Touch::Second => "second",
            },
        },
        Step::Waiting { instead } => SignInPage::Waiting { accounts, instead },
        Step::SigningIn(holdup) => SignInPage::SigningIn {
            accounts,
            waits: holdup.map(|it| match it {
                Holdup::Unread => "unread".to_owned(),
                Holdup::Untaken => "untaken".to_owned(),
            }),
        },
        Step::Failed(why) => SignInPage::Failed {
            why: match why {
                Failure::NotAnswered => "not_answered",
                Failure::Expired => "expired",
                Failure::HeldUp => "held_up",
                Failure::NotListed => "not_listed",
                Failure::UnknownPasskey => "unknown_passkey",
                Failure::NotTrusted => "not_trusted",
                Failure::AccountNewer => "account_newer",
                Failure::Unreachable => "unreachable",
                Failure::NoKey => "no_key",
                Failure::OtherAccount => "other_account",
                Failure::KeyUnopened => "key_unopened",
                Failure::Unread => "unread",
                Failure::KeyLocked => "key_locked",
                Failure::LockUnwatched => "lock_unwatched",
                Failure::NoBrowser => "no_browser",
            }
            .to_owned(),
            passkey,
            account,
            others,
        },
    }
}

/// Why an account is not forgotten: a key of it is here still.
fn not_forgotten(why: HolderError) -> GateRejection {
    let message = if why == HolderError::Locked {
        "This computer’s keyring is locked, so nothing was forgotten. Unlock it and try again."
    } else {
        "This app’s key couldn’t be deleted here, so nothing was forgotten. In your browser, \
         remove this computer from your account’s devices, then try again."
    };
    refused(Class::Unavailable, "key_not_deleted", message)
}

/// The trial of the device's key after a start.
#[derive(Default)]
pub(super) struct Trial {
    /// It opened.
    is_over: bool,
    tries: Tries,
    pub(super) again: Option<Steady>,
}

impl Homes {
    pub fn is_signed_in(&self) -> bool {
        self.sign_in.is_signed_in()
    }

    /// Whose the app is while they are signed in, for what the shell keeps of
    /// one person and hands to no other.
    pub fn whose(&self) -> Option<Identifier> {
        let account = self.sign_in.account().filter(|it| it.signed_in);
        account.map(|it| it.identifier)
    }

    /// The process started, with what the one before `kept` and the link it
    /// was started with. Whoever is signed out is asked to sign in,
    /// and told so where that is because nothing that was kept reads.
    pub fn begin(&mut self, kept: Result<Kept, Unread>, link: Option<&str>, now: Now) -> Vec<Act> {
        if kept.is_err() {
            self.step = Step::Failed(Failure::Unread);
        }
        let is_read = kept.is_ok();
        self.kept = kept.unwrap_or_default();
        let (pending, begun) = (self.kept.pending.clone(), self.kept.begun.clone());
        self.sign_in.clears_keys();
        let mut acts = self.follow_lock(now);
        // The program is another release than it last ran as. A newer one is
        // said once, below. What could not be read is not written over for it.
        let before = self.kept.release.clone();
        if is_read && before.as_ref() != Some(&self.release) {
            let release = self.release.clone();
            self.keeps(|kept| kept.release = Some(release), &mut acts);
        }
        let done = self.sign_in.started(pending, begun, link, now.wall);
        self.signed(done, now, &mut acts);
        self.tries_key(now, &mut acts);
        self.check_account(now, &mut acts);
        if self.is_signed_in() {
            self.comes_in(now, &mut acts);
        }
        self.ask_to_sign_in(now, &mut acts);
        // A grant is of the session that asked for it, and that ended with
        // its process.
        match link.and_then(Return::parse) {
            Some(Return::Grant { .. }) => acts.extend(self.says(Notice::NotFinished, now)),
            // What a home asked for is gone with the process it asked.
            Some(Return::LetIn(_)) => self.says_unasked(now, &mut acts),
            Some(back) => self.unasked(&back, now, &mut acts),
            None => {
                if let Some(link) = link.filter(|it| leads_to_a_home(it)) {
                    self.was_pressed(link, now, &mut acts);
                }
            }
        }
        if before.is_some_and(|before| is_newer(&self.release, &before)) {
            let version = self.release.to_string();
            acts.extend(self.says(Notice::Updated { version }, now));
        }
        acts
    }

    /// Tries the device's key until it has opened once: a few times over some
    /// seconds, since a key store may be late, and again as the device is
    /// unlocked. One that does not open came here with everything its person
    /// had on another computer, and stays that one's: they are asked to sign
    /// in, which gives this one a key of its own. What a key store refuses
    /// after that is tried again (`channel`).
    pub(super) fn tries_key(&mut self, now: Now, acts: &mut Vec<Act>) {
        self.trial.again = None;
        if self.trial.is_over || !self.sign_in.is_by_key() {
            return;
        }
        match self.keys.opens() {
            Some(true) => {
                self.key_opened(now, acts);
                acts.extend(self.wake(now));
            }
            Some(false) => {
                self.trial.again = self.trial.tries.again(now.steady);
                if self.trial.again.is_none() {
                    let done = self.sign_in.shut();
                    if !done.is_empty() {
                        acts.extend(self.signed_out(done, now));
                    }
                }
            }
            // It is locked.
            None => {}
        }
    }

    /// The trial begins anew, where it is not over.
    pub(super) fn tries_key_anew(&mut self, now: Now, acts: &mut Vec<Act>) {
        self.trial.tries.reset();
        self.tries_key(now, acts);
    }

    fn key_opened(&mut self, now: Now, acts: &mut Vec<Act>) {
        self.trial.is_over = true;
        let done = self.sign_in.opened();
        self.signed(done, now, acts);
    }

    /// Presents the page of the sign-in, where there is none and nobody is
    /// signed in, or whoever is would wait for what never comes.
    pub(super) fn ask_to_sign_in(&mut self, now: Now, acts: &mut Vec<Act>) {
        let is_well = self.is_signed_in() && self.keys.fault().is_none();
        if is_well || self.sign_in_page.is_some() {
            return;
        }
        self.sign_in_page = Some(self.present(self.sign_in_step(), now, acts));
    }

    /// The page of the step that the sign-in is at. Where the device's lock
    /// cannot be watched nothing is ever signed, and the page says that and no
    /// more.
    fn sign_in_step(&self) -> Page {
        let step = match self.keys.fault() {
            Some(_) => Step::Failed(Failure::LockUnwatched),
            None => self.step.clone(),
        };
        let kept = (self.kept.has_others(), self.offered.is_some());
        Page::SignIn(page_of(step, &self.sign_in, kept))
    }

    /// What the sign-in says is to be done. The keys follow it whatever it
    /// said.
    pub(super) fn signed(&mut self, done: Vec<signin::Act>, now: Now, acts: &mut Vec<Act>) {
        self.keys.follow(&self.sign_in);
        for act in done {
            match act {
                signin::Act::Show(step) => {
                    self.step = step;
                    self.present_step(now, acts);
                }
                signin::Act::SignedIn(_) => {
                    self.step = Step::Start;
                    if let Some(page) = self.sign_in_page.take() {
                        self.close_page(page, FormEnd::Done, now, acts);
                    }
                    self.comes_in(now, acts);
                    self.calls_for_what_came(Calls::SignedIn, acts);
                }
                signin::Act::Keep(pending) => {
                    let begun = self.sign_in.begun().to_vec();
                    self.keeps(
                        |kept| (kept.pending, kept.begun) = (Some(pending), begun),
                        acts,
                    );
                }
                signin::Act::Forget => self.keeps(|kept| kept.pending = None, acts),
                signin::Act::Remember(account) => {
                    let begun = self.sign_in.begun().to_vec();
                    self.keeps(
                        |kept| {
                            kept.take_account(account);
                            kept.begun = begun;
                        },
                        acts,
                    );
                }
                signin::Act::Open(address) => acts.push(Act::Open(address)),
                signin::Act::Ask(ask) => self.has_asked(ask, acts),
                signin::Act::Unask => self.has_unasked(acts),
                signin::Act::Read(account) => acts.push(Act::Read(account)),
                signin::Act::Append(account, entry) => acts.push(Act::Append(account, entry)),
            }
        }
    }

    /// The page of the sign-in follows what there is to say on it, where it is
    /// open: it is shown anew as it comes to say something else.
    pub(super) fn follow_step(&mut self, now: Now, acts: &mut Vec<Act>) {
        let step = self.sign_in_step();
        if self.sign_in_page.is_some() && self.surface.page(|page| *page == step).is_none() {
            self.present_step(now, acts);
        }
    }

    fn present_step(&mut self, now: Now, acts: &mut Vec<Act>) {
        let Some(number) = self.sign_in_page else {
            return self.ask_to_sign_in(now, acts);
        };
        let shown = self
            .surface
            .replace_page(number, self.sign_in_step(), now.steady);
        self.surfaced(shown, now, acts);
    }

    /// What the person sent from the sign-in's page.
    pub(super) fn signs_in(&mut self, act: SignInAct, now: Now, acts: &mut Vec<Act>) {
        let begins = match act {
            SignInAct::Start | SignInAct::Another => true,
            SignInAct::Browse => !self.sign_in.is_under_way(),
            SignInAct::Forget | SignInAct::ForgetOthers | SignInAct::Cancel => false,
        };
        if begins && !self.trial.is_over {
            // What is begun names the key of this device where it opens, and
            // whoever was out for that alone need not begin.
            match self.keys.opens() {
                Some(true) => self.key_opened(now, acts),
                Some(false) => drop(self.sign_in.shut()),
                None => {}
            }
            if self.is_signed_in() {
                return;
            }
        }
        let done = match act {
            // An account would list a key that signs nothing.
            _ if begins && self.keys.fault().is_some() => Vec::new(),
            SignInAct::Start => self.sign_in.start(&*self.draw, now.wall),
            SignInAct::Browse => self.sign_in.browse(&*self.draw, now.wall),
            SignInAct::Another => self.sign_in.start_another(&*self.draw, now.wall),
            SignInAct::Forget => {
                if let Err(why) = self.sign_in.drops_key() {
                    if let Some(page) = self.sign_in_page {
                        let why = not_forgotten(why);
                        let shown = self.surface.finish(page, why, now.steady);
                        self.surfaced(shown, now, acts);
                    }
                    let done = self.sign_in.check_to_forget();
                    return self.signed(done, now, acts);
                }
                let done = self.sign_in.removed();
                return acts.extend(self.signed_out(done, now));
            }
            SignInAct::ForgetOthers => {
                self.sign_in.forgets_begun();
                self.keeps(Kept::leave_others, acts);
                Vec::new()
            }
            SignInAct::Cancel => {
                self.offered = None;
                self.sign_in.cancel(now.wall)
            }
        };
        let answers =
            |act: &signin::Act| matches!(act, signin::Act::Show(_) | signin::Act::SignedIn(_));
        let answered = done.iter().any(answers);
        self.signed(done, now, acts);
        if !answered {
            self.present_step(now, acts);
        }
    }

    /// Whether this app waits for `link`: it sent its person to the page that
    /// the link comes from, and that is open still. Anybody may write another.
    pub fn awaits(&self, link: &str, now: Now) -> bool {
        Return::parse(link).is_some_and(|back| {
            self.grants.awaits(&back, now.wall)
                || self.sign_in.awaits(&back, now.wall)
                || self.awaits_confirmed(&back, now.steady)
        })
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
                // One that is not open here is said to be so, and its person
                // may begin again.
                match of {
                    Some(Returned::Redeem(it)) if is_its(&it.home, it.epoch) => {
                        // The page that sent its person there is done with.
                        let is_from = |opened: &Opened| matches!(opened, Opened::Form(open) if open.is_for(&it.state));
                        let mut pages = self.opened.iter();
                        let page = pages.find(|(_, opened)| is_from(opened));
                        if let Some(page) = page.map(|(number, _)| *number) {
                            self.close_page(page, FormEnd::Done, now, &mut acts);
                        }
                        acts.push(Act::Redeem(it));
                    }
                    Some(Returned::Again) => {}
                    Some(Returned::Redeem(_) | Returned::NotFinished) | None => {
                        // Its session's end may have said so.
                        let says_it = |page: &Page| *page == Page::Notice(Notice::NotFinished);
                        if self.surface.page(says_it).is_none() {
                            acts.extend(self.says(Notice::NotFinished, now));
                        }
                    }
                }
            }
            Some(Return::LetIn(answer)) => self.confirmed(*answer, now, &mut acts),
            // The page that a home's request was open on handed nothing over.
            Some(Return::None { attempt }) if self.not_confirmed(&attempt, now, &mut acts) => {}
            Some(back) => {
                self.unasked(&back, now, &mut acts);
                let done = self.sign_in.returned(&back, now.wall);
                self.signed(done, now, &mut acts);
            }
            None if leads_to_a_home(link) => self.was_pressed(link, now, &mut acts),
            None => {}
        }
        self.tell(&mut acts);
        acts
    }

    /// Tells the person of a sign-in that came back and that this app did not
    /// ask for: somebody else's link may have had them sign it.
    fn unasked(&mut self, back: &Return, now: Now, acts: &mut Vec<Act>) {
        if self.sign_in.is_unasked(back, now.wall) {
            self.says_unasked(now, acts);
        }
    }

    pub(super) fn says_unasked(&mut self, now: Now, acts: &mut Vec<Act>) {
        let accounts = self.sign_in.accounts();
        acts.extend(self.says_first(Notice::Unasked { accounts }, now));
    }

    /// `home` took the code of the grant with `state`, or it did not. The
    /// application reads again what it shows of its person's accounts, or they
    /// are told, and the link may bring the code again. Where nobody knows, both:
    /// the account may be there, and the code is spent then.
    pub fn handed_in(
        &mut self,
        home: &Home,
        state: &GrantState,
        came: Handed,
        now: Now,
    ) -> Vec<Act> {
        let mut acts = Vec::new();
        match came {
            Handed::Taken => self.tell_signed(home, &mut acts),
            Handed::Refused => {
                self.grants.untaken(state);
                acts.extend(self.says(Notice::NotFinished, now));
            }
            Handed::Unknown => {
                self.tell_signed(home, &mut acts);
                acts.extend(self.says(Notice::NotConfirmed, now));
            }
        }
        acts
    }

    /// The system opened no browser at `address`, which is of the account pages:
    /// the sign-in that waits for that one ends, and says so, or the home does
    /// that has this device wait. Any other page is open still.
    pub fn not_opened(&mut self, address: &str, now: Now) -> Vec<Act> {
        let done = self.sign_in.unopened(address, now.wall);
        let mut acts = Vec::new();
        self.signed(done, now, &mut acts);
        self.page_is_gone(address, Some(Passkey::NoBrowser {}), now, &mut acts);
        acts
    }

    /// The window that the system had open at `address`, for the account pages,
    /// is gone: its person closed it, or another took its place. The sign-in that
    /// waited for that is cancelled, and a device that waits to be let in waits
    /// on.
    pub fn not_returned(&mut self, address: &str, now: Now) -> Vec<Act> {
        let done = self.sign_in.unreturned(address, now.wall);
        let mut acts = Vec::new();
        self.signed(done, now, &mut acts);
        self.page_is_gone(address, None, now, &mut acts);
        acts
    }

    /// An account's log came, or it did not. One that lists this device no
    /// more signs its person out, and its homes stay for them. What was held back of
    /// a home until it was read is said then.
    pub fn account_read(
        &mut self,
        account: &Identifier,
        directory: &Directory,
        now: Now,
    ) -> Vec<Act> {
        let (was_in, had_one) = (self.is_signed_in(), self.sign_in.account().is_some());
        let done = self.sign_in.read(account, directory, now.wall);
        let is_forgotten = had_one && self.sign_in.account().is_none();
        if is_forgotten || (was_in && !self.is_signed_in()) {
            return self.signed_out(done, now);
        }
        let mut acts = Vec::new();
        self.signed(done, now, &mut acts);
        self.says_held_back(now, &mut acts);
        acts
    }

    /// Has the account's log read, for whether it still lists this device.
    pub(super) fn check_account(&mut self, now: Now, acts: &mut Vec<Act>) {
        let done = self.sign_in.check();
        self.signed(done, now, acts);
    }

    /// `home` answered `vault.authorize`: its grant's return is waited for in
    /// this session alone, and the provider's page is opened once the person
    /// says so. None where that is no page a person is sent to.
    pub(super) fn authorizing(&mut self, home: &Home, answer: &Raw, now: Now) -> Option<Address> {
        let held = self.at(home).map(|at| &self.homes[at])?;
        let epoch = held.session.is_some().then_some(held.epoch)?;
        let answer = Authorizing::read(&answer.value()).ok()?;
        self.grants.begin(home, epoch, &answer, now.wall).ok()
    }

    /// The person signs out of their account: every session ends, every
    /// draft is dropped, no home is shown, and nothing is signed until they
    /// have signed in again.
    pub fn sign_out(&mut self, now: Now) -> Vec<Act> {
        let done = self.sign_in.sign_out();
        self.signed_out(done, now)
    }

    fn signed_out(&mut self, done: Vec<signin::Act>, now: Now) -> Vec<Act> {
        let mut acts = Vec::new();
        let asked = self.leaving.take().and_then(|it| it.page());
        self.keys.follow(&self.sign_in);
        for home in self.origins() {
            self.leave_home(&home, now, &mut acts);
        }
        self.homes.clear();
        let gone = self.surface.left(now.steady);
        self.surfaced(gone, now, &mut acts);
        // Nothing of theirs is the next one's, a link that they were sent neither.
        (self.adding, self.offered) = (None, None);
        self.confirmed.clear();
        let before_any_window = acts.len();
        self.leave(None, now, &mut acts);
        self.signed(done, now, &mut acts);
        if self.sign_in.account().is_none() {
            self.keeps(Kept::leave_account, &mut acts);
        }
        self.ask_to_sign_in(now, &mut acts);
        // Nobody is signed in whose homes a list would be of, or who would lose
        // what they wrote.
        for page in self.switcher_page().into_iter().chain(asked) {
            self.close_page(page, FormEnd::Closed, now, &mut acts);
        }
        // A page that stands before theirs names no home of theirs any more.
        acts.extend(self.newer_again(now));
        // They are called once for all of it, and for that.
        let mut goes = acts.split_off(before_any_window);
        goes.retain(|act| !matches!(act, Act::Calls(_)));
        (self.called, self.came) = (Some(Calls::SignedOut), None);
        acts.push(Act::Calls(self.called));
        acts.append(&mut goes);
        acts
    }
}
