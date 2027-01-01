// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `cyfr-native-sign-in/v1`: how the app comes to be signed in to an
//! account, through the account pages in the system's own browser.
//!
//! Two things happen, and they are kept apart.
//!
//! **Reconciliation** settles which key this device holds. The host reads
//! the account's log, verifies every entry, and adopts the offered key or
//! destroys it by what the log lists. It signs nothing in.
//!
//! **Authorization** is the person's. The app is signed in only when a
//! `done` was accepted for the attempt that is open, the read it prompted
//! found the offered key or the known one, and the person then confirmed the
//! account they are shown. Cancelling, `none`, expiry and a restart each
//! leave the app signed out, whatever the log lists.
//!
//! A return link is transport and no evidence: it prompts the read, and
//! completes nothing.

use std::sync::Arc;

use prima::device::wire::is_name;
use prima::digest::Digest;
use prima::identity::grammar::Address;
use prima::identity::sign_in::fragment;
use prima::identity::{Entry, Identifier, Key, State};
use prima::json::{Members, Value};
use prima::words::titled;

use crate::curves::Curves;
use crate::keys::{Holder, HolderError, PublicKey, leaving_no_seed};
use crate::links::{AttemptId, Page, Return};
use crate::outside::{Draw, Millis, Wall};
use crate::wire::{Fields, Text, Unfit};

/// How long an attempt can be returned to.
pub const ATTEMPT_MS: Millis = 600_000;

/// How long after its attempt a key is kept for a directory that does not
/// answer.
pub const KEPT_MS: Millis = 24 * 3_600_000;

const FIRST_RETRY_MS: Millis = 250;
const LAST_RETRY_MS: Millis = 8_000;

/// The longest between two readings of a log nobody waits for.
const LAST_CHECK_MS: Millis = 5 * 60_000;

const VERSION: u64 = 1;

/// What a computer is called whose own name shows nobody anything.
const UNNAMED: &str = "This computer";

/// Where the account pages take a request.
const DEVICE_PATH: &str = "/account/device";

/// One opening of the account pages.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Attempt {
    pub id: AttemptId,
    pub expires_at: Wall,
}

/// What is kept with a pending key, so that a return is matched even once
/// the process it was made in has ended.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Pending {
    pub attempt: Attempt,
    /// The offered key's name.
    pub kid: Digest,
    /// The account the attempt is for, once there is one.
    pub account: Option<Identifier>,
}

impl Pending {
    pub fn to_json(&self) -> Value {
        let mut members = Members::from([
            (
                "attempt".to_owned(),
                self.attempt.id.encoded().as_str().into(),
            ),
            ("kid".to_owned(), self.kid.to_string().as_str().into()),
            ("expires_at".to_owned(), self.attempt.expires_at.into()),
        ]);
        if let Some(account) = &self.account {
            members.insert("account".to_owned(), account.to_string().as_str().into());
        }
        Value::Object(members)
    }

    pub fn read(value: &Value) -> Result<Self, Unfit> {
        let fields = Fields::of(value, "pending")?;
        fields.only("pending", &["attempt", "kid", "expires_at"], &["account"])?;
        Ok(Self {
            attempt: Attempt {
                id: fields.need("attempt", |it| AttemptId::parse(it.as_text()?))?,
                expires_at: fields.need("expires_at", Value::as_integer)?,
            },
            kid: fields.need("kid", |it| Digest::parse(it.as_text()?).ok())?,
            account: fields.may("account", |it| Identifier::parse(it.as_text()?))?,
        })
    }
}

/// The account of this app, and what the host last saw of its log.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Account {
    pub identifier: Identifier,
    /// The name it holds, as far as that was read.
    pub handle: Option<String>,
    pub seq: u64,
    pub head: Digest,
    /// Whether the person signed in and has not signed out since. Nothing is
    /// connected while they have not.
    pub signed_in: bool,
}

/// What an account is called, which is shown to its person and decides
/// nothing.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Called {
    Held(String),
    /// It holds no name.
    Nothing,
    /// The registry did not say.
    Unread,
}

impl Called {
    /// The name there is once this was read after `known`.
    fn after(&self, known: Option<&String>) -> Option<String> {
        match self {
            Self::Held(name) => Some(name.clone()),
            Self::Nothing => None,
            Self::Unread => known.cloned(),
        }
    }
}

/// What reading an account's log came to.
#[derive(Debug, Clone)]
pub enum Directory {
    Answered {
        log: Vec<Value>,
        handle: Called,
    },
    /// The account is closed. Nobody signs that, and it may be open again.
    Closed,
    Unreachable,
}

/// Which key of this device an account's log lists.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Reconciled {
    /// The offered one, which is the device's from now.
    Listed(Box<State>),
    /// The one it already held, and not the offered one.
    ListedAsKnown(Box<State>),
    Absent,
    /// The directory says that the account is closed.
    Closed,
    /// An entry does not follow, or the log is not the one that was seen
    /// before with more after it.
    NotTrusted,
    Unreachable,
}

/// What `directory` says of the offered key and the known one, for
/// `account`. `seen` is the log's head as the host last saw it.
pub fn reconcile(
    directory: &Directory,
    account: &Identifier,
    seen: Option<(u64, Digest)>,
    offered: &Digest,
    known: Option<&Digest>,
) -> Reconciled {
    let log = match directory {
        Directory::Answered { log, .. } => log,
        Directory::Closed => return Reconciled::Closed,
        Directory::Unreachable => return Reconciled::Unreachable,
    };
    let Ok(state) = State::walk(log, &Curves) else {
        return Reconciled::NotTrusted;
    };
    let goes_on = seen.is_none_or(|(seq, head)| {
        // An entry's place is its number: the walk holds each to it.
        let entry = usize::try_from(seq).ok().and_then(|at| log.get(at));
        entry.is_some_and(|it| Entry::read(it).is_ok_and(|it| it.hash() == head))
    });
    if state.identifier != *account || !goes_on {
        return Reconciled::NotTrusted;
    }
    let lists = |kid: &Digest| matches!(state.key(kid), Some(Key::Device { .. }));
    if lists(offered) {
        Reconciled::Listed(Box::new(state))
    } else if known.is_some_and(lists) {
        Reconciled::ListedAsKnown(Box::new(state))
    } else {
        Reconciled::Absent
    }
}

/// Why an attempt did not sign the app in.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Failure {
    /// No passkey was used.
    NotAnswered,
    Expired,
    /// The account lists neither key.
    NotListed,
    /// The account's record could not be trusted.
    NotTrusted,
    /// The directory does not answer. It is asked again.
    Unreachable,
    /// The device could not make a key, or keep one.
    NoKey,
    /// The person signed in to another account than the one that was asked
    /// for.
    OtherAccount,
    /// The key this app signed in with does not open here.
    KeyUnopened,
    /// What was kept here does not read, so nobody knows who was signed in.
    Unread,
    /// What keeps the device's key is locked. Its own window may be asking
    /// the person to open it.
    KeyLocked,
    /// The device does not say when it is locked, so its key would sign
    /// nothing.
    LockUnwatched,
    /// The system opened no browser for the account pages.
    NoBrowser,
}

impl From<HolderError> for Failure {
    fn from(error: HolderError) -> Self {
        match error {
            HolderError::Locked => Self::KeyLocked,
            HolderError::Absent
            | HolderError::SignedOut
            | HolderError::OtherRecord
            | HolderError::PresenceExpired
            | HolderError::Cancelled
            | HolderError::Unavailable => Self::NoKey,
        }
    }
}

/// What the person is shown of it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Step {
    Start,
    /// The name and code the account pages show too.
    Waiting {
        name: String,
        code: String,
    },
    ConfirmAccount(Account),
    Failed(Failure),
}

/// What is to be done, in the order given.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Act {
    /// Keeps the pending key's record, in the place of any before.
    Keep(Pending),
    /// Forgets it.
    Forget,
    /// Keeps the account, in the place of any before.
    Remember(Account),
    /// Opens the account pages in the system's browser.
    Open(Text),
    /// Reads the account's log. `SignIn::read` is told what came.
    Read(Identifier),
    Show(Step),
    /// The person confirmed the account: homes may be connected.
    SignedIn(Identifier),
}

enum Phase {
    Idle,
    /// The account pages are open.
    Waiting(Pending),
    /// The log is being read, or will be again at `again`. `confirms` says
    /// whether the person is asked to confirm the account after it.
    Reading {
        pending: Pending,
        confirms: bool,
        again: Option<Wall>,
        wait: Millis,
    },
    /// The person is shown the account.
    Confirming {
        attempt: Attempt,
    },
    /// The person is signed in, and the log is read, or will be again at
    /// `again`, for whether it still lists the device.
    Checking {
        again: Option<Wall>,
        wait: Millis,
    },
}

pub struct SignIn {
    holder: Arc<dyn Holder>,
    /// The directory its accounts are of, whose pages are at the address's
    /// home.
    directory: Address,
    account: Option<Account>,
    phase: Phase,
    /// Whether the device's key does not open.
    is_shut: bool,
}

/// The first 16 digits of a key's name, by which people compare it.
pub fn code_of(kid: &Digest) -> String {
    kid.hex()[..16].to_owned()
}

/// The code of the key `kid`, as it is shown.
pub(crate) fn shown_code(kid: &Digest) -> String {
    grouped(&code_of(kid))
}

/// A code as it is shown: in groups of four.
fn grouped(code: &str) -> String {
    let groups: Vec<&str> = (0..code.len())
        .step_by(4)
        .map(|at| &code[at..at + 4])
        .collect();
    groups.join(" ")
}

/// What a computer that its system says is called `written` calls itself: on
/// one line, with nothing in it that nobody sees, and no longer than a
/// device's name is.
pub fn device_name(written: &str) -> String {
    let mut name = titled(written).unwrap_or_else(|| UNNAMED.to_owned());
    while !is_name(&name) {
        name.pop();
        name.truncate(name.trim_end().len());
    }
    name
}

impl SignIn {
    /// `directory` is the one the app's account is of.
    pub fn new(holder: Arc<dyn Holder>, directory: Address, account: Option<Account>) -> Self {
        Self {
            holder,
            directory,
            account,
            phase: Phase::Idle,
            is_shut: false,
        }
    }

    /// The attempt the account pages are open for.
    #[cfg(test)]
    pub(crate) fn attempt(&self) -> Option<AttemptId> {
        match &self.phase {
            Phase::Waiting(pending) => Some(pending.attempt.id),
            Phase::Idle
            | Phase::Reading { .. }
            | Phase::Confirming { .. }
            | Phase::Checking { .. } => None,
        }
    }

    /// The host of the account service, as a person knows it.
    pub(crate) fn accounts(&self) -> String {
        let page = Page::parse(self.directory.home().as_str());
        page.map(|it| it.site().to_owned()).unwrap_or_default()
    }

    pub fn directory(&self) -> &Address {
        &self.directory
    }

    pub fn account(&self) -> Option<&Account> {
        self.account.as_ref()
    }

    /// Whether homes may be connected.
    pub fn is_signed_in(&self) -> bool {
        self.is_by_key() && !self.is_shut
    }

    /// Whether something is still to come of an attempt that the person is
    /// part of: a return from the browser, or their account to confirm.
    pub fn is_under_way(&self) -> bool {
        match &self.phase {
            Phase::Waiting(_) | Phase::Confirming { .. } => true,
            Phase::Reading { confirms, .. } => *confirms,
            Phase::Idle | Phase::Checking { .. } => false,
        }
    }

    /// The device's own key, unless it does not open.
    pub fn known(&self) -> Option<PublicKey> {
        self.holder.key().filter(|_| !self.is_shut)
    }

    /// Whether the person signed in, and has not signed out since. They are
    /// in only while the device's key opens.
    pub fn is_by_key(&self) -> bool {
        self.account.as_ref().is_some_and(|it| it.signed_in)
    }

    /// The device's key does not open, so nothing here can prove who its
    /// person is. That is not written down: the next start tries the key
    /// again.
    pub fn shut(&mut self) -> Vec<Act> {
        let was_in = self.is_signed_in();
        self.is_shut = true;
        if let Phase::Checking { .. } = self.phase {
            self.phase = Phase::Idle;
        }
        let told = was_in.then_some(Act::Show(Step::Failed(Failure::KeyUnopened)));
        told.into_iter().collect()
    }

    /// The device's key opens. Whoever was out for that alone is in again.
    pub fn opened(&mut self) -> Vec<Act> {
        let was_shut = std::mem::take(&mut self.is_shut);
        let account = self.account.as_ref().filter(|it| was_shut && it.signed_in);
        let is_in = account.map(|it| Act::SignedIn(it.identifier));
        is_in.into_iter().collect()
    }

    fn known_kid(&self) -> Option<Digest> {
        self.known().map(|key| key.kid())
    }

    /// The process started, with the record `kept` of a pending key and the
    /// link it was started with. A link that returns to that very attempt is
    /// a return like any other, and is looked at before anything is decided
    /// of the key.
    pub fn started(&mut self, kept: Option<Pending>, link: Option<&str>, now: Wall) -> Vec<Act> {
        let Some(pending) = kept else {
            return Vec::new();
        };
        self.phase = Phase::Waiting(pending);
        if let Some(back) = link.and_then(Return::parse) {
            let acts = self.returned(&back, now);
            if !acts.is_empty() {
                return acts;
            }
        }
        self.ends(Step::Start, now)
    }

    /// The person begins, on a device that calls itself `name`.
    pub fn start(&mut self, name: &str, draw: &dyn Draw, now: Wall) -> Vec<Act> {
        let is_in = self.is_signed_in();
        match &mut self.phase {
            Phase::Idle | Phase::Checking { .. } if is_in => return Vec::new(),
            Phase::Idle | Phase::Checking { .. } => {}
            // The key of the attempt before waits for a directory that does
            // not answer. It is asked now, since nobody can be signed in
            // without it.
            Phase::Reading { again, .. } if again.is_some() => {
                *again = Some(now);
                return vec![Act::Show(Step::Failed(Failure::Unreachable))];
            }
            Phase::Reading { .. } | Phase::Waiting(_) | Phase::Confirming { .. } => {
                return Vec::new();
            }
        }
        let account = self.account.as_ref().map(|it| it.identifier);
        self.begins(account, name, draw, now)
    }

    /// The person begins, and it is not for the account this app has: their
    /// browser says for which. Until the key is on another one the app stays
    /// that account's.
    pub fn start_another(&mut self, name: &str, draw: &dyn Draw, now: Wall) -> Vec<Act> {
        let mut acts = Vec::new();
        match &self.phase {
            Phase::Idle | Phase::Checking { .. } if !self.is_signed_in() => {}
            // The key of an attempt before is asked after no more.
            Phase::Reading { .. } => acts = self.destroys(),
            Phase::Idle | Phase::Waiting(_) | Phase::Confirming { .. } | Phase::Checking { .. } => {
                return acts;
            }
        }
        self.phase = Phase::Idle;
        acts.extend(self.begins(None, name, draw, now));
        acts
    }

    /// Offers a new key to `account`, or to whichever the person picks.
    fn begins(
        &mut self,
        account: Option<Identifier>,
        name: &str,
        draw: &dyn Draw,
        now: Wall,
    ) -> Vec<Act> {
        let attempt = Attempt {
            id: AttemptId::draw(draw),
            expires_at: now.saturating_add(ATTEMPT_MS),
        };
        let key = match leaving_no_seed(|| self.holder.create_pending(&attempt)) {
            Ok(key) => key,
            Err(error) => return vec![Act::Show(Step::Failed(error.into()))],
        };
        let pending = Pending {
            attempt,
            kid: key.kid(),
            account,
        };
        let code = code_of(&pending.kid);
        let mut request = Members::from([
            ("v".to_owned(), VERSION.into()),
            ("attempt".to_owned(), attempt.id.encoded().as_str().into()),
            (
                "key".to_owned(),
                prima::b64::encode_url(&key.0).as_str().into(),
            ),
            ("kid".to_owned(), pending.kid.to_string().as_str().into()),
            ("code".to_owned(), code.as_str().into()),
            ("name".to_owned(), name.into()),
            ("holder_kind".to_owned(), self.holder.kind().name().into()),
            ("expires_at".to_owned(), attempt.expires_at.into()),
        ]);
        if let Some(account) = &pending.account {
            request.insert("account".to_owned(), account.to_string().as_str().into());
        }
        if let Some(known) = self.known_kid() {
            request.insert("known".to_owned(), known.to_string().as_str().into());
        }
        let request = fragment(&Value::Object(request));
        let pages = self.directory.home();
        let url = format!("{}{DEVICE_PATH}#{request}", pages.as_str());
        self.phase = Phase::Waiting(pending.clone());
        let mut acts = Vec::new();
        // Whoever was in by a key that does not open signs in anew.
        if let Some(account) = self.account.as_mut().filter(|it| it.signed_in) {
            account.signed_in = false;
            acts.push(Act::Remember(account.clone()));
        }
        acts.extend([
            Act::Keep(pending),
            Act::Show(Step::Waiting {
                name: name.to_owned(),
                code: grouped(&code),
            }),
            Act::Open(Text(url)),
        ]);
        acts
    }

    /// A link came back. One that is not of the open attempt, in its time and
    /// for a key this device offered or holds, changes nothing. One for
    /// another account than was asked for ends the attempt.
    pub fn returned(&mut self, back: &Return, now: Wall) -> Vec<Act> {
        let Phase::Waiting(pending) = &self.phase else {
            return Vec::new();
        };
        let is_open = |attempt: &AttemptId| {
            *attempt == pending.attempt.id && now < pending.attempt.expires_at
        };
        match back {
            Return::Done {
                attempt,
                account,
                kid,
            } => {
                let is_ours = *kid == pending.kid || Some(*kid) == self.known_kid();
                if !is_open(attempt) || !is_ours {
                    return Vec::new();
                }
                if pending.account.is_some_and(|it| it != *account) {
                    return self.ends(Step::Failed(Failure::OtherAccount), now);
                }
                let pending = Pending {
                    account: Some(*account),
                    ..pending.clone()
                };
                let mut acts = vec![Act::Keep(pending.clone())];
                acts.extend(self.reads(pending, true));
                acts
            }
            Return::None { attempt } if is_open(attempt) => {
                self.ends(Step::Failed(Failure::NotAnswered), now)
            }
            Return::None { .. } | Return::Grant { .. } => Vec::new(),
        }
    }

    fn reads(&mut self, pending: Pending, confirms: bool) -> Vec<Act> {
        let Some(account) = pending.account else {
            return Vec::new();
        };
        self.phase = Phase::Reading {
            pending,
            confirms,
            again: None,
            wait: FIRST_RETRY_MS,
        };
        vec![Act::Read(account)]
    }

    /// The attempt is over and signs nobody in. A key an account may have
    /// listed meanwhile is asked after once more. A first enrollment that
    /// named no account has none to ask, and guesses none: its key goes.
    fn ends(&mut self, shown: Step, now: Wall) -> Vec<Act> {
        let shown = Act::Show(shown);
        match std::mem::replace(&mut self.phase, Phase::Idle) {
            Phase::Waiting(pending) | Phase::Reading { pending, .. }
                if pending.account.is_none()
                    || now >= pending.attempt.expires_at.saturating_add(KEPT_MS) =>
            {
                let mut acts = self.destroys();
                acts.push(shown);
                acts
            }
            Phase::Waiting(pending) => {
                let mut acts = vec![shown];
                acts.extend(self.reads(pending, false));
                acts
            }
            Phase::Reading {
                pending,
                again,
                wait,
                ..
            } => {
                self.phase = Phase::Reading {
                    pending,
                    confirms: false,
                    again,
                    wait,
                };
                vec![shown]
            }
            Phase::Idle | Phase::Confirming { .. } | Phase::Checking { .. } => vec![shown],
        }
    }

    /// The pending key and its record go. One the holder cannot destroy is
    /// of no use to anybody: no log is read for it any more.
    fn destroys(&self) -> Vec<Act> {
        let _ = self.holder.destroy_pending();
        vec![Act::Forget]
    }

    /// The system says that it opened no browser: an attempt that waits for
    /// one is over, and its person is told why.
    pub fn unopened(&mut self, now: Wall) -> Vec<Act> {
        match self.phase {
            Phase::Waiting(_) => self.ends(Step::Failed(Failure::NoBrowser), now),
            Phase::Idle
            | Phase::Checking { .. }
            | Phase::Reading { .. }
            | Phase::Confirming { .. } => Vec::new(),
        }
    }

    /// The person cancels.
    pub fn cancel(&mut self, now: Wall) -> Vec<Act> {
        match self.phase {
            Phase::Idle | Phase::Checking { .. } => Vec::new(),
            Phase::Waiting(_) | Phase::Reading { .. } | Phase::Confirming { .. } => {
                self.ends(Step::Start, now)
            }
        }
    }

    /// Has the log read for whether it still lists this device: as the app
    /// starts, and where a home lets the device in no more. Nobody who is
    /// signed out is asked after.
    pub fn check(&mut self) -> Vec<Act> {
        if self.is_signed_in() {
            self.check_anyway()
        } else {
            Vec::new()
        }
    }

    /// The same for whoever pressed for it, signed in or not: they have the
    /// account forgotten here, and its key was not deleted.
    pub fn check_anyway(&mut self) -> Vec<Act> {
        match (&self.phase, &self.account) {
            (Phase::Idle | Phase::Checking { again: Some(_), .. }, Some(account)) => {
                self.phase = Phase::Checking {
                    again: None,
                    wait: FIRST_RETRY_MS,
                };
                vec![Act::Read(account.identifier)]
            }
            (_, _) => Vec::new(),
        }
    }

    /// What the log says of the device. One that lists its key no more ends
    /// what the app has of the account, whether or not that key opens. One
    /// that does not follow says nothing that is believed.
    fn checked(&mut self, directory: &Directory, wait: Millis, now: Wall) -> Vec<Act> {
        self.phase = Phase::Idle;
        let known = self.holder.key().map(|key| key.kid());
        let (Some(known), Some(account)) = (known, &mut self.account) else {
            return Vec::new();
        };
        let seen = Some((account.seq, account.head));
        match reconcile(directory, &account.identifier, seen, &known, None) {
            Reconciled::Listed(state) | Reconciled::ListedAsKnown(state) => {
                let before = account.clone();
                (account.seq, account.head) = (state.seq, state.head);
                if let Directory::Answered { handle, .. } = directory {
                    account.handle = handle.after(before.handle.as_ref());
                }
                let is_new = *account != before;
                is_new
                    .then(|| Act::Remember(account.clone()))
                    .into_iter()
                    .collect()
            }
            Reconciled::Absent => self.removed(),
            // An unsigned word ends access, and is no reason to destroy a key.
            Reconciled::Closed => self.sign_out(),
            Reconciled::NotTrusted => Vec::new(),
            Reconciled::Unreachable => {
                self.phase = Phase::Checking {
                    again: Some(now.saturating_add(wait)),
                    wait: (wait * 2).min(LAST_CHECK_MS),
                };
                Vec::new()
            }
        }
    }

    /// Whose log is read now.
    fn asks_of(&self) -> Option<Identifier> {
        match &self.phase {
            Phase::Reading {
                pending,
                again: None,
                ..
            } => pending.account,
            Phase::Checking { again: None, .. } => self.account.as_ref().map(|it| it.identifier),
            _ => None,
        }
    }

    /// The log of `account` came, or it did not. One that nobody waits for
    /// any more says nothing.
    pub fn read(&mut self, account: &Identifier, directory: &Directory, now: Wall) -> Vec<Act> {
        if self.asks_of() != Some(*account) {
            return Vec::new();
        }
        if let Phase::Checking { again: None, wait } = self.phase {
            return self.checked(directory, wait, now);
        }
        let Phase::Reading {
            pending,
            confirms,
            again: None,
            wait,
        } = &self.phase
        else {
            return Vec::new();
        };
        let (pending, wait) = (pending.clone(), *wait);
        let confirms = *confirms && now < pending.attempt.expires_at;
        let held = self.account.as_ref().filter(|it| it.identifier == *account);
        let seen = held.map(|it| (it.seq, it.head));
        let found = reconcile(
            directory,
            account,
            seen,
            &pending.kid,
            self.known_kid().as_ref(),
        );
        let state = match found {
            // Nobody signs that the account is closed: its log may list the
            // offered key by now, and is read again for that.
            Reconciled::Unreachable | Reconciled::Closed => {
                self.phase = Phase::Reading {
                    pending,
                    confirms,
                    again: Some(now.saturating_add(wait)),
                    wait: (wait * 2).min(LAST_RETRY_MS),
                };
                let says = confirms && wait == FIRST_RETRY_MS;
                let shown = Act::Show(Step::Failed(Failure::Unreachable));
                return says.then_some(shown).into_iter().collect();
            }
            Reconciled::Absent | Reconciled::NotTrusted => {
                self.phase = Phase::Idle;
                let mut acts = self.destroys();
                if found == Reconciled::NotTrusted {
                    acts.push(Act::Show(Step::Failed(Failure::NotTrusted)));
                } else if confirms {
                    acts.push(Act::Show(Step::Failed(Failure::NotListed)));
                }
                return acts;
            }
            Reconciled::Listed(state) => {
                // A process that ended between adopting the key and forgetting
                // its record finds it the device's already.
                let has_it = |it: &Self| it.known_kid() == Some(pending.kid);
                let adopted = if has_it(self) {
                    Ok(())
                } else {
                    let adopted = self.holder.adopt();
                    if adopted.is_ok() {
                        // It was made here, and opened as it was.
                        self.is_shut = false;
                    }
                    adopted.and_then(|()| has_it(self).then_some(()).ok_or(HolderError::Absent))
                };
                if let Err(error) = adopted {
                    self.phase = Phase::Idle;
                    let mut acts = self.destroys();
                    acts.push(Act::Show(Step::Failed(error.into())));
                    return acts;
                }
                state
            }
            Reconciled::ListedAsKnown(state) => {
                self.destroys();
                state
            }
        };
        let Directory::Answered { handle, .. } = directory else {
            return Vec::new();
        };
        // Which account the key is of is known from here, and that signs
        // nobody in.
        let account = Account {
            identifier: *account,
            handle: handle.after(held.and_then(|it| it.handle.as_ref())),
            seq: state.seq,
            head: state.head,
            signed_in: self.is_signed_in(),
        };
        self.account = Some(account.clone());
        let mut acts = vec![Act::Forget, Act::Remember(account.clone())];
        self.phase = Phase::Idle;
        if confirms {
            self.phase = Phase::Confirming {
                attempt: pending.attempt,
            };
            acts.push(Act::Show(Step::ConfirmAccount(account)));
        }
        acts
    }

    /// The person says that the account they are shown is theirs. Nothing
    /// else signs the app in.
    pub fn confirm(&mut self, now: Wall) -> Vec<Act> {
        let Phase::Confirming { attempt } = self.phase else {
            return Vec::new();
        };
        if now >= attempt.expires_at {
            return self.tick(now);
        }
        self.phase = Phase::Idle;
        let Some(account) = &mut self.account else {
            return Vec::new();
        };
        account.signed_in = true;
        vec![
            Act::Remember(account.clone()),
            Act::SignedIn(account.identifier),
        ]
    }

    /// When `tick` has something to do, if nothing happens before.
    pub fn due(&self) -> Option<Wall> {
        match &self.phase {
            Phase::Idle => None,
            Phase::Waiting(pending) => Some(pending.attempt.expires_at),
            Phase::Confirming { attempt } => Some(attempt.expires_at),
            Phase::Checking { again, .. } => *again,
            Phase::Reading {
                pending,
                confirms,
                again,
                ..
            } => {
                let ends = confirms.then_some(pending.attempt.expires_at);
                [ends, *again].into_iter().flatten().min()
            }
        }
    }

    pub fn tick(&mut self, now: Wall) -> Vec<Act> {
        if self.due().is_none_or(|due| now < due) {
            return Vec::new();
        }
        let expired = Step::Failed(Failure::Expired);
        match &mut self.phase {
            Phase::Idle => Vec::new(),
            Phase::Waiting(_) | Phase::Confirming { .. } => self.ends(expired, now),
            Phase::Checking { again, .. } => {
                *again = None;
                let account = self.account.as_ref();
                account
                    .map(|it| Act::Read(it.identifier))
                    .into_iter()
                    .collect()
            }
            Phase::Reading {
                pending,
                confirms,
                again,
                ..
            } => {
                if *confirms && now >= pending.attempt.expires_at {
                    return self.ends(expired, now);
                }
                if now >= pending.attempt.expires_at.saturating_add(KEPT_MS) {
                    self.phase = Phase::Idle;
                    return self.destroys();
                }
                *again = None;
                pending.account.map(Act::Read).into_iter().collect()
            }
        }
    }

    /// The person signs out. The key stays, for the next sign-in to offer
    /// as the one this device knows; its being listed connects nothing.
    pub fn sign_out(&mut self) -> Vec<Act> {
        let Some(account) = &mut self.account else {
            return Vec::new();
        };
        account.signed_in = false;
        if let Phase::Checking { .. } = self.phase {
            self.phase = Phase::Idle;
        }
        vec![Act::Remember(account.clone())]
    }

    /// Destroys every key there is, for a person who has the account forgotten
    /// here. Where one stays the account does too, to be forgotten again, and
    /// where it is locked away this press has its person asked to open that.
    pub fn drops_keys(&self) -> Result<(), HolderError> {
        for gone in [self.holder.destroy_device(), self.holder.destroy_pending()] {
            if let Err(why) = gone
                && why != HolderError::Absent
            {
                if why == HolderError::Locked {
                    self.holder.asks_to_open();
                }
                return Err(why);
            }
        }
        Ok(())
    }

    /// The account's log lists the device's key no more, or its person has
    /// the account forgotten here: the device is nobody's.
    pub fn removed(&mut self) -> Vec<Act> {
        self.phase = Phase::Idle;
        self.account = None;
        // Neither is of use any more, and either may be there alone.
        let _ = self.holder.destroy_pending();
        self.holder.disown_device();
        vec![Act::Forget, Act::Show(Step::Start)]
    }
}

/// The record an account is kept in on the device.
impl Account {
    pub fn to_json(&self) -> Value {
        let mut members = Members::from([
            (
                "identifier".to_owned(),
                self.identifier.to_string().as_str().into(),
            ),
            ("seq".to_owned(), self.seq.into()),
            ("head".to_owned(), self.head.to_string().as_str().into()),
            ("signed_in".to_owned(), Value::Bool(self.signed_in)),
        ]);
        if let Some(handle) = &self.handle {
            members.insert("handle".to_owned(), handle.as_str().into());
        }
        Value::Object(members)
    }

    pub fn read(value: &Value) -> Result<Self, Unfit> {
        let fields = Fields::of(value, "account")?;
        let all = ["identifier", "seq", "head", "signed_in"];
        fields.only("account", &all, &["handle"])?;
        Ok(Self {
            identifier: fields.need("identifier", |it| Identifier::parse(it.as_text()?))?,
            handle: fields.may("handle", |it| Some(it.as_text()?.to_owned()))?,
            seq: fields.need("seq", Value::as_integer)?,
            head: fields.need("head", |it| Digest::parse(it.as_text()?).ok())?,
            signed_in: fields.need("signed_in", Value::as_bool)?,
        })
    }
}

#[cfg(test)]
mod tests;
