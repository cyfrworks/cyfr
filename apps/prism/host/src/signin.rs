// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `cyfr-native-sign-in/v3`: how the app comes to know who is there, by their
//! passkey: through the account pages in the system's own browser, or with no
//! browser where the system gives this app the passkeys of those pages
//! (`passkeys`).
//!
//! **One signature says it, over a number of the app's own.** That names nothing
//! else, so it is worth nothing to anybody but this app and this attempt: no home
//! takes it, and no account is changed by it. The app holds it to the account's
//! log, every entry of which it verifies.
//!
//! **A home may be the first to ask.** Of somebody whom this computer does not
//! know, what their passkey signs to let it in at a home (`realm::confirming`)
//! says who they are too (`came_as`).
//!
//! **The device has one key, and it is of one account.** Whoever signs in to that
//! again has it still, and every home that let it in knows them by it. Another
//! account, or a key that does not open any more, begins with a new one.
//!
//! **The person is signed in by their passkey,** for this attempt. Cancelling,
//! `none`, expiry and a restart each leave the app signed out.
//!
//! A return link is transport and no evidence: another program may imitate it,
//! and what it brings is held to the log.

use std::sync::Arc;

use prima::digest::Digest;
use prima::identity::grammar::{Address, Invalid};
use prima::identity::sign_in::{PasskeyAnswer, fragment};
use prima::identity::{Broken, Entry, Identifier, State, Unfollowed};
use prima::jcs;
use prima::json::{Members, Value, object};

use crate::curves::Curves;
use crate::keys::{Holder, HolderError, PublicKey, leaving_no_seed};
use crate::links::{AttemptId, Page, Return};
use crate::outside::{Draw, Millis, Wall};
use crate::passkeys::{Ask, Given, Ungiven};
use crate::system::page::{KEY_UNOPENED, UNREAD};
use crate::wire::{Fields, Text, Unfit};

/// How long an attempt can be returned to.
pub const ATTEMPT_MS: Millis = 600_000;

/// How far apart this device's clock and that of whoever asks may be.
pub const CLOCK_MS: Millis = 300_000;

/// Whether what ends at `expires_at` is over at `now`, both by the wall: an attempt, and
/// what a home has signed. A steady clock stands still while the computer sleeps.
pub(crate) fn is_over(expires_at: Wall, now: Wall) -> bool {
    now >= expires_at
}

/// Whether a request that ends at `expires_at` may be signed at `now`: it is not
/// over, and is good for no longer than the account's pages take.
pub fn is_in_time(expires_at: Wall, now: Wall) -> bool {
    !is_over(expires_at, now) && expires_at - now <= ATTEMPT_MS + CLOCK_MS
}

/// For how long after its end an attempt is known for the app's own.
pub const KEPT_MS: Millis = 24 * 3_600_000;

/// How long until an account's log is read again that could not be read, and the
/// longest between two tries.
pub(crate) const FIRST_RETRY_MS: Millis = 250;
const LAST_RETRY_MS: Millis = 8_000;

/// How long until the try after the one that waited for `wait`.
pub(crate) fn next_retry(wait: Millis) -> Millis {
    (wait * 2).min(LAST_RETRY_MS)
}

const VERSION: u64 = 3;
const PROTOCOL: &str = "cyfr-native-sign-in/v3";

/// The most attempts whose returns are known for this app's own.
const MAX_BEGUN: usize = 16;

/// Where the account pages take a request.
const APP_PATH: &str = "/account/app";

/// The one on which a recovery code makes a new passkey, which answers the app then.
const LOST_PATH: &str = "/account/recover";

/// One opening of the account pages.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Attempt {
    pub id: AttemptId,
    pub expires_at: Wall,
}

impl Attempt {
    fn of(draw: &dyn Draw, now: Wall) -> Self {
        Self {
            id: AttemptId::draw(draw),
            expires_at: now.saturating_add(ATTEMPT_MS),
        }
    }

    /// Whether a late return of it is known.
    fn is_of_late(&self, now: Wall) -> bool {
        !is_over(self.expires_at.saturating_add(KEPT_MS), now)
    }

    /// What is kept of one, so that its return is matched even once the process
    /// it was made in has ended.
    pub fn to_json(&self) -> Value {
        object([
            ("attempt", self.id.encoded().as_str().into()),
            ("expires_at", self.expires_at.into()),
        ])
    }

    pub fn read(value: &Value) -> Result<Self, Unfit> {
        let fields = Fields::of(value, "attempt")?;
        fields.only("attempt", &["attempt", "expires_at"], &[])?;
        Ok(Self {
            id: fields.need("attempt", |it| AttemptId::parse(it.as_text()?))?,
            expires_at: fields.need("expires_at", Value::as_integer)?,
        })
    }

    /// What a passkey signs for it, which is the attempt alone.
    fn asks(&self) -> Digest {
        let asked = object([
            ("protocol", PROTOCOL.into()),
            ("attempt", self.id.encoded().as_str().into()),
        ]);
        let written = jcs::canonical(&asked).expect("text is canonical");
        Digest::of(written.as_bytes())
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
    /// The ID of the key that they signed in with here. No other is theirs, whatever
    /// key is here.
    pub key: Digest,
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
    /// It has no such account.
    Unknown,
    Unreachable,
}

/// Why nothing of an account's log is gone by.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Unverified {
    /// The directory says that the account is closed, which nobody signs: it may
    /// be open again.
    Closed,
    /// An entry does not follow, or the log is not the one that was seen
    /// before with more after it.
    NotTrusted,
    /// The log has a kind of entry that this release knows none of.
    Newer,
    /// The directory has no such account.
    Unknown,
    Unreachable,
}

/// An account by its log in its directory, which the host followed.
#[derive(Debug)]
pub struct Verified<'a> {
    pub state: State,
    pub log: &'a [Value],
    pub called: &'a Called,
}

/// `account` as its log in `directory` leaves it. `seen` is the log's head as the
/// host last saw it, which the log still has.
pub fn verified<'a>(
    directory: &'a Directory,
    account: &Identifier,
    seen: Option<(u64, Digest)>,
) -> Result<Verified<'a>, Unverified> {
    let (log, called) = match directory {
        Directory::Answered { log, handle } => (log, handle),
        Directory::Closed => return Err(Unverified::Closed),
        Directory::Unknown => return Err(Unverified::Unknown),
        Directory::Unreachable => return Err(Unverified::Unreachable),
    };
    let state = State::walk(log, &Curves).map_err(|Broken { why, .. }| match why {
        Unfollowed::Invalid(Invalid::UnknownKind(_)) => Unverified::Newer,
        _ => Unverified::NotTrusted,
    })?;
    let goes_on = seen.is_none_or(|(seq, head)| {
        // An entry's place is its number: the walk holds each to it.
        let entry = usize::try_from(seq).ok().and_then(|at| log.get(at));
        entry.is_some_and(|it| Entry::read(it).is_ok_and(|it| it.hash() == head))
    });
    if state.identifier == *account && goes_on {
        Ok(Verified { state, log, called })
    } else {
        Err(Unverified::NotTrusted)
    }
}

/// Whether a passkey that `state` lists made `answer`, over `asked`.
pub(crate) fn is_signed_by(state: &State, answer: &PasskeyAnswer, asked: &Digest) -> bool {
    let passkey = state.passkey(&answer.credential_id);
    let at = state.directory.home();
    answer.identifier == state.identifier
        && passkey.is_some_and(|key| {
            let made = answer.assertion.verify(&key.point, asked, &at, &Curves);
            made.is_ok()
        })
}

/// Whoever made `answer` over `asked`, by the log of the account that it names. Else why
/// it is nobody's word, or nothing where that log is to be read again.
pub(crate) fn vouched<'a>(
    directory: &'a Directory,
    answer: &PasskeyAnswer,
    asked: &Digest,
    seen: Option<(u64, Digest)>,
) -> Result<Verified<'a>, Option<Failure>> {
    let account = verified(directory, &answer.identifier, seen).map_err(|why| match why {
        Unverified::Closed | Unverified::Unreachable => None,
        Unverified::NotTrusted => Some(Failure::NotTrusted),
        Unverified::Newer => Some(Failure::AccountNewer),
        Unverified::Unknown => Some(Failure::NoSuchAccount),
    })?;
    if is_signed_by(&account.state, answer, asked) {
        Ok(account)
    } else {
        Err(Some(Failure::UnknownPasskey))
    }
}

/// Why an attempt did not sign the app in.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Failure {
    /// No passkey was used.
    NotAnswered,
    Expired,
    /// What was signed is by no passkey that the account lists, or it names none
    /// of CYFR's.
    UnknownPasskey,
    /// The person did their part, and the account's directory did not do its
    /// own before the attempt was over.
    HeldUp,
    /// The account's record could not be trusted.
    NotTrusted,
    /// The account's record is of a later release than this app.
    AccountNewer,
    /// The passkey is of no account that there is, as of one that its person made and
    /// did not finish.
    NoSuchAccount,
    /// The device could not make a key, or keep one.
    NoKey,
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
    /// Its window for a passkey went wrong, so nobody knows whether theirs is here.
    WindowFailed,
}

impl Failure {
    /// By what name a page says it, which has the words.
    pub(crate) fn name(self) -> &'static str {
        match self {
            Self::NotAnswered => "not_answered",
            Self::Expired => "expired",
            Self::HeldUp => "held_up",
            Self::UnknownPasskey => "unknown_passkey",
            Self::NotTrusted => "not_trusted",
            Self::AccountNewer => "account_newer",
            Self::NoSuchAccount => "no_such_account",
            Self::NoKey => "no_key",
            Self::KeyUnopened => KEY_UNOPENED,
            Self::Unread => UNREAD,
            Self::KeyLocked => "key_locked",
            Self::LockUnwatched => "lock_unwatched",
            Self::NoBrowser => "no_browser",
            Self::WindowFailed => "window_failed",
        }
    }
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
    /// The system asks for the person's passkey.
    Passkey,
    /// It had none to give, and they say where theirs is.
    Elsewhere,
    /// The account pages are open.
    Waiting,
    /// The person is back, and has nothing left to do: their account's log is
    /// read, and read again where it `is_held_up`.
    SigningIn {
        is_held_up: bool,
    },
    Failed(Failure),
}

/// What is to be done, in the order given.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Act {
    /// Keeps the attempt that is open, in the place of any before.
    Keep(Attempt),
    /// Forgets it.
    Forget,
    /// Keeps the account, in the place of any before.
    Remember(Account),
    /// Opens the account pages in the system's browser.
    Open(Text),
    /// Has the system ask for a passkey, in the place of whatever it asked for
    /// before. `SignIn::given` is told what came.
    Ask(Ask),
    /// Takes that away, where it is there still.
    Unask,
    /// Reads the account's log. `SignIn::read` is told what came.
    Read(Identifier),
    Show(Step),
    /// The person is signed in to this account: homes may be connected.
    SignedIn(Identifier),
}

/// Where the person signs for an attempt, whose page is at the address.
#[derive(Debug, Clone, PartialEq, Eq)]
enum By {
    /// On the account pages, which are open where that was done since the app
    /// started.
    Pages(Option<Text>),
    /// In the system's own window, where that asks for one that is `elsewhere` than on
    /// this device or not. The page is the other way.
    Passkey { page: Text, elsewhere: bool },
}

/// The way that a person begins by.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Way {
    /// The system asks for a passkey that is here, or `elsewhere`.
    Passkey {
        elsewhere: bool,
    },
    Browser,
    /// The browser too, by their recovery code.
    Lost,
}

enum Phase {
    Idle,
    /// The person signs.
    Waiting(Attempt, By),
    /// The log of the account that `answer` names is being read, or will be again
    /// at `again`. Whether they `are_told` that it is held up.
    Reading {
        attempt: Attempt,
        answer: Box<PasskeyAnswer>,
        are_told: bool,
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
    /// What this app began of late, the last one last.
    begun: Vec<Attempt>,
    /// The ID of the key that the device has for whoever comes by a home first. It is of
    /// no account yet.
    arriving: Option<Digest>,
    /// Whether the device's key does not open.
    is_shut: bool,
    /// Whether the system gives this app the passkeys of the account pages.
    has_passkeys: bool,
}

impl SignIn {
    /// `directory` is the one the app's account is of. It is of none yet.
    pub fn new(holder: Arc<dyn Holder>, directory: Address) -> Self {
        Self {
            holder,
            directory,
            account: None,
            phase: Phase::Idle,
            begun: Vec::new(),
            arriving: None,
            is_shut: false,
            has_passkeys: false,
        }
    }

    /// The same where the system gives this app the passkeys of the account
    /// pages (`passkeys`), if it `has` them.
    #[must_use]
    pub fn with_passkeys(self, has: bool) -> Self {
        Self {
            has_passkeys: has,
            ..self
        }
    }

    /// Whether a sign-in begins with the system's own window for a passkey.
    pub fn has_passkeys(&self) -> bool {
        self.has_passkeys
    }

    /// The attempt the account pages are open for.
    #[cfg(test)]
    pub(crate) fn attempt(&self) -> Option<AttemptId> {
        match &self.phase {
            Phase::Waiting(attempt, _) => Some(attempt.id),
            Phase::Idle | Phase::Reading { .. } => None,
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
    /// part of: what they sign, or that to be written.
    pub fn is_under_way(&self) -> bool {
        !matches!(self.phase, Phase::Idle)
    }

    /// The device is whose the record of what was kept says: of `account`, or of nobody.
    /// The key that is here is theirs only if it is the one that they signed in with.
    /// Another is nobody's, and goes: it is somebody's whom that could not be written
    /// down for, or the record is of another time than the key.
    pub fn belongs_to(&mut self, account: Option<Account>) {
        self.account = account;
        if self.holder.key().is_some() && !self.has_its_key() {
            self.holder.disown_device();
        }
    }

    /// The ID of the key that is theirs who are here.
    fn its(&self) -> Option<Digest> {
        let account = self.account.as_ref().map(|it| it.key);
        self.arriving.or(account)
    }

    /// Whether the key that is here is theirs who are, and nobody else's.
    pub(crate) fn has_its_key(&self) -> bool {
        let own = self.holder.key().map(|key| key.kid());
        own.is_some() && own == self.its()
    }

    /// The device's own key, unless it does not open or is not theirs who are here.
    pub fn known(&self) -> Option<PublicKey> {
        let key = self.holder.key()?;
        (!self.is_shut && self.its() == Some(key.kid())).then_some(key)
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

    /// The process started, with the attempt that was `kept` open, those that were
    /// `begun` before, and the link it was started with. A link that returns to the
    /// open one is a return like any other.
    pub fn started(
        &mut self,
        kept: Option<Attempt>,
        begun: Vec<Attempt>,
        link: Option<&str>,
        now: Wall,
    ) -> Vec<Act> {
        self.begun = begun;
        let Some(attempt) = kept else {
            return Vec::new();
        };
        self.phase = Phase::Waiting(attempt, By::Pages(None));
        if let Some(back) = link.and_then(Return::parse) {
            let acts = self.returned(&back, now);
            if !acts.is_empty() {
                return acts;
            }
        }
        self.ends(Step::Start)
    }

    /// A new key, which is nobody's until it is adopted.
    fn makes_a_key(&self) -> Result<PublicKey, HolderError> {
        leaving_no_seed(|| self.holder.create_pending())
    }

    // ----- Whoever comes by a home first.

    /// Somebody whom this computer does not know gives a home before they say who
    /// they are. The device says hello there by a key of nobody's, made for that.
    pub(crate) fn comes_by_a_home(&mut self) -> Result<(), HolderError> {
        if self.account.is_some() || self.is_arriving() {
            return Ok(());
        }
        let made = self.makes_a_key()?;
        self.holder.adopt()?;
        (self.arriving, self.is_shut) = (Some(made.kid()), false);
        Ok(())
    }

    /// Whether the device has such a key, and nobody has said yet whose it is.
    pub(crate) fn is_arriving(&self) -> bool {
        self.arriving.is_some()
    }

    /// Nobody said it, and that key is nobody's any more.
    pub(crate) fn comes_no_more(&mut self) {
        if self.arriving.take().is_some() {
            self.holder.disown_device();
        }
    }

    /// Their passkey's word to the home, held to the log of their account, which is
    /// `state` and as its directory `called` it: the device is theirs, and they are
    /// signed in.
    pub(crate) fn came_as(&mut self, state: &State, called: &Called) -> Vec<Act> {
        let key = self.arriving.take();
        let is_in = key.map(|key| self.is_in(state, called, key));
        is_in.into_iter().collect()
    }

    // ----- Whoever had an account made here (`making`).

    /// Whether the device can have a key for them: one that could not would sign nobody
    /// in.
    pub(crate) fn can_have_a_key(&self) -> Result<(), HolderError> {
        self.makes_a_key().map(drop)
    }

    /// Nobody is to have one after all: the one that was made for it goes.
    pub(crate) fn needs_no_key(&self) {
        let _ = self.holder.destroy_pending();
    }

    /// They have their account, which is `state`, and its `name`: the device has a key of
    /// theirs, and they are signed in. This process made it for them, or they have shown
    /// by its passkey who they are. Mostly that key is there, as it was made before their
    /// account was.
    pub(crate) fn has_made(
        &mut self,
        state: &State,
        name: String,
    ) -> Result<Vec<Act>, HolderError> {
        match self.holder.adopt() {
            Err(HolderError::Absent) => {
                self.makes_a_key()?;
                self.holder.adopt()?;
            }
            adopted => adopted?,
        }
        let key = self.holder.key().ok_or(HolderError::Absent)?;
        self.is_shut = false;
        let is_in = self.is_in(state, &Called::Held(name), key.kid());
        Ok(vec![is_in, Act::SignedIn(state.identifier)])
    }

    // ----- A sign-in.

    /// The person begins.
    pub fn start(&mut self, draw: &dyn Draw, now: Wall) -> Vec<Act> {
        let way = if self.has_passkeys {
            Way::Passkey { elsewhere: false }
        } else {
            Way::Browser
        };
        self.starts(way, draw, now)
    }

    /// The same with a passkey that is on a phone or a tablet of theirs.
    pub fn start_elsewhere(&mut self, draw: &dyn Draw, now: Wall) -> Vec<Act> {
        self.starts(Way::Passkey { elsewhere: true }, draw, now)
    }

    /// The same for whoever lost theirs, and has their recovery code.
    pub fn recover(&mut self, draw: &dyn Draw, now: Wall) -> Vec<Act> {
        self.starts(Way::Lost, draw, now)
    }

    /// The person begins in their browser, or goes on there with the attempt
    /// that the system's window is open for.
    pub fn browse(&mut self, draw: &dyn Draw, now: Wall) -> Vec<Act> {
        match &self.phase {
            Phase::Waiting(_, By::Passkey { .. }) => self.opens_pages(),
            _ => self.starts(Way::Browser, draw, now),
        }
    }

    fn starts(&mut self, way: Way, draw: &dyn Draw, now: Wall) -> Vec<Act> {
        if self.is_signed_in() || self.is_under_way() {
            return Vec::new();
        }
        self.begins(way, draw, now)
    }

    /// Asks for a passkey, in the system's own window for one or on the account pages. A key is made before anybody is
    /// asked, for where the device has none of theirs: one that could not be made
    /// would be no answer to who has signed.
    fn begins(&mut self, way: Way, draw: &dyn Draw, now: Wall) -> Vec<Act> {
        self.comes_no_more();
        let attempt = Attempt::of(draw, now);
        if let Err(error) = self.makes_a_key() {
            return vec![Act::Show(Step::Failed(error.into()))];
        }
        let request = Members::from([
            ("v".to_owned(), VERSION.into()),
            ("attempt".to_owned(), attempt.id.encoded().as_str().into()),
            ("expires_at".to_owned(), attempt.expires_at.into()),
        ]);
        let request = fragment(&Value::Object(request));
        let pages = self.directory.home();
        let page = Text(match way {
            Way::Lost => format!("{}{LOST_PATH}#app={request}", pages.as_str()),
            Way::Passkey { .. } | Way::Browser => format!("{}{APP_PATH}#{request}", pages.as_str()),
        });
        // A page hands nothing over once its attempt has ended, and whoever
        // left it open may press there later all the same.
        self.begun.retain(|it| it.is_of_late(now));
        if self.begun.len() >= MAX_BEGUN {
            self.begun.remove(0);
        }
        self.begun.push(attempt);
        let mut acts = Vec::new();
        // Whoever was in by a key that does not open signs in anew.
        if let Some(account) = self.account.as_mut().filter(|it| it.signed_in) {
            account.signed_in = false;
            acts.push(Act::Remember(account.clone()));
        }
        acts.push(Act::Keep(attempt));
        if let Way::Passkey { elsewhere } = way {
            let ask = Ask {
                site: self.directory.home().host().to_owned(),
                challenge: attempt.asks(),
                by: None,
                elsewhere,
            };
            self.phase = Phase::Waiting(attempt, By::Passkey { page, elsewhere });
            acts.extend([Act::Show(Step::Passkey), Act::Ask(ask)]);
        } else {
            self.phase = Phase::Waiting(attempt, By::Pages(Some(page.clone())));
            acts.extend([Act::Show(Step::Waiting), Act::Open(page)]);
        }
        acts
    }

    /// The attempt that the system's window is open for goes on in the browser.
    fn opens_pages(&mut self) -> Vec<Act> {
        let Phase::Waiting(_, by) = &mut self.phase else {
            return Vec::new();
        };
        let By::Passkey { page, .. } = by else {
            return Vec::new();
        };
        let page = page.clone();
        *by = By::Pages(Some(page.clone()));
        vec![Act::Unask, Act::Show(Step::Waiting), Act::Open(page)]
    }

    /// Whether the system is to ask for a passkey over `challenge`.
    pub fn is_asking_for(&self, challenge: &Digest) -> bool {
        matches!(&self.phase, Phase::Waiting(attempt, By::Passkey { .. })
            if attempt.asks() == *challenge)
    }

    /// What came of the system's asking for a passkey over `challenge`. What is
    /// asked for no more changes nothing.
    pub fn given(
        &mut self,
        challenge: &Digest,
        came: Result<Given, Ungiven>,
        now: Wall,
    ) -> Vec<Act> {
        let Phase::Waiting(attempt, By::Passkey { elsewhere, .. }) = self.phase else {
            return Vec::new();
        };
        if !self.is_asking_for(challenge) || is_over(attempt.expires_at, now) {
            return Vec::new();
        }
        let given = match came {
            Ok(given) => given,
            // Back to where they pressed for it.
            Err(Ungiven::Closed) if !elsewhere => return self.ends(Step::Start),
            Err(Ungiven::Closed | Ungiven::Nothing) => return self.ends(Step::Elsewhere),
            Err(Ungiven::Failed) => return self.ends(Step::Failed(Failure::WindowFailed)),
        };
        match given.answers(*attempt.id.bytes()) {
            Some(answer) => self.reads(attempt, answer),
            None => self.ends(Step::Failed(Failure::UnknownPasskey)),
        }
    }

    /// What this app began of late, to be kept for the next start.
    pub fn begun(&self) -> &[Attempt] {
        &self.begun
    }

    /// Whether `back` brings what this app did not ask for.
    pub fn is_unasked(&self, back: &Return, now: Wall) -> bool {
        let Return::Done(answer) = back else {
            return false;
        };
        let is_its = |it: &Attempt| it.id.is(&answer.challenge) && it.is_of_late(now);
        !self.begun.iter().any(is_its)
    }

    /// Whether `back` is the return of the open attempt, in its time.
    pub fn awaits(&self, back: &Return, now: Wall) -> bool {
        let Phase::Waiting(open, _) = &self.phase else {
            return false;
        };
        let is_its = match back {
            Return::Done(answer) => open.id.is(&answer.challenge),
            Return::None { attempt } => *attempt == open.id,
            Return::LetIn(_) | Return::Grant { .. } => false,
        };
        is_its && !is_over(open.expires_at, now)
    }

    /// A link came back. One that the open attempt does not wait for changes
    /// nothing.
    pub fn returned(&mut self, back: &Return, now: Wall) -> Vec<Act> {
        if !self.awaits(back, now) {
            return Vec::new();
        }
        let Phase::Waiting(attempt, _) = self.phase else {
            return Vec::new();
        };
        let Return::Done(answer) = back else {
            return self.ends(Step::Failed(Failure::NotAnswered));
        };
        let mut acts = self.asks_no_more();
        acts.extend(self.reads(attempt, (**answer).clone()));
        acts
    }

    /// What was signed for the attempt is held to the log of the account that it
    /// names, which is read for that.
    fn reads(&mut self, attempt: Attempt, answer: PasskeyAnswer) -> Vec<Act> {
        let account = answer.identifier;
        self.phase = Phase::Reading {
            attempt,
            answer: Box::new(answer),
            are_told: false,
            again: None,
            wait: FIRST_RETRY_MS,
        };
        let is_held_up = false;
        vec![
            Act::Show(Step::SigningIn { is_held_up }),
            Act::Read(account),
        ]
    }

    /// The attempt is over and signs nobody in, so nothing of it is adopted: the
    /// account and the key that were here stay, and the one that was made for it
    /// goes. What the system asked for it is asked no more.
    fn ends(&mut self, shown: Step) -> Vec<Act> {
        let mut acts = self.asks_no_more();
        self.phase = Phase::Idle;
        acts.extend(self.destroys());
        acts.push(Act::Show(shown));
        acts
    }

    /// What the system asks is over, where it asks.
    fn asks_no_more(&self) -> Vec<Act> {
        let asks = matches!(self.phase, Phase::Waiting(_, By::Passkey { .. }));
        asks.then_some(Act::Unask).into_iter().collect()
    }

    /// The key that was made for the attempt goes, with the attempt's record.
    fn destroys(&self) -> Vec<Act> {
        let _ = self.holder.destroy_pending();
        vec![Act::Forget]
    }

    /// Whether its person is at the page that was opened at `address`.
    fn is_at(&self, address: &str) -> bool {
        matches!(&self.phase, Phase::Waiting(_, By::Pages(Some(at))) if at.0 == address)
    }

    /// The system says that it opened no browser at `address`: an attempt that
    /// waits for that is over, and its person is told why.
    pub fn unopened(&mut self, address: &str) -> Vec<Act> {
        if !self.is_at(address) {
            return Vec::new();
        }
        self.ends(Step::Failed(Failure::NoBrowser))
    }

    /// The page at `address` was put away, and nothing came of it: an attempt
    /// that waits for that is over.
    pub fn unreturned(&mut self, address: &str) -> Vec<Act> {
        if !self.is_at(address) {
            return Vec::new();
        }
        self.ends(Step::Start)
    }

    /// The person cancels.
    pub fn cancel(&mut self) -> Vec<Act> {
        if self.is_under_way() {
            self.ends(Step::Start)
        } else {
            Vec::new()
        }
    }

    /// The log of `account` came, or it did not. One that nobody waits for
    /// any more says nothing.
    pub fn read(&mut self, account: &Identifier, directory: &Directory, now: Wall) -> Vec<Act> {
        let Phase::Reading {
            attempt,
            answer,
            again: None,
            ..
        } = &self.phase
        else {
            return Vec::new();
        };
        if answer.identifier != *account {
            return Vec::new();
        }
        // Too late it signs nobody in, and its person hears that.
        if is_over(attempt.expires_at, now) {
            return self.ends(Step::Failed(Failure::HeldUp));
        }
        let seen = self.seen_of(account);
        let Verified { state, called, .. } = match vouched(directory, answer, &attempt.asks(), seen)
        {
            Ok(account) => account,
            Err(None) => return self.waits(now),
            Err(Some(why)) => return self.ends(Step::Failed(why)),
        };
        // It has the key it had, where that is theirs and opens.
        let had = self.known().filter(|_| seen.is_some());
        let key = if let Some(key) = had {
            let _ = self.holder.destroy_pending();
            Ok(key)
        } else {
            // It was made here, and opened as it was.
            let made = self.holder.adopt().map(|()| self.is_shut = false);
            made.and_then(|()| self.holder.key().ok_or(HolderError::Absent))
        };
        let key = match key {
            Ok(key) => key.kid(),
            Err(error) => return self.ends(Step::Failed(error.into())),
        };
        let is_in = Act::SignedIn(*account);
        vec![Act::Forget, self.is_in(&state, called, key), is_in]
    }

    /// The head of `account`'s log as it was seen last, where this app is of it.
    pub(crate) fn seen_of(&self, account: &Identifier) -> Option<(u64, Digest)> {
        let held = self.account.as_ref().filter(|it| it.identifier == *account);
        held.map(|it| (it.seq, it.head))
    }

    /// The log of the app's own account was read and followed: it is held to that
    /// from then on, and goes by the name that its directory `called` it.
    pub(crate) fn saw(&mut self, state: &State, called: &Called) -> Vec<Act> {
        let account = self.account.as_mut();
        let Some(account) = account.filter(|it| it.identifier == state.identifier) else {
            return Vec::new();
        };
        let before = account.clone();
        account.handle = called.after(account.handle.as_ref());
        (account.seq, account.head) = (state.seq, state.head);
        let is_news = *account != before;
        let seen = is_news.then(|| Act::Remember(account.clone()));
        seen.into_iter().collect()
    }

    /// Whoever `state` is of is signed in, with the device's key of the ID `key`. What
    /// their passkey signed says so, and nothing else does.
    fn is_in(&mut self, state: &State, called: &Called, key: Digest) -> Act {
        let held = self.account.take();
        let held = held.filter(|it| it.identifier == state.identifier);
        let account = Account {
            identifier: state.identifier,
            handle: called.after(held.and_then(|it| it.handle).as_ref()),
            seq: state.seq,
            head: state.head,
            key,
            signed_in: true,
        };
        self.account = Some(account.clone());
        self.phase = Phase::Idle;
        Act::Remember(account)
    }

    /// The log is read again after a while, and its person is told once that it
    /// holds them up.
    fn waits(&mut self, now: Wall) -> Vec<Act> {
        let Phase::Reading {
            are_told,
            again,
            wait,
            ..
        } = &mut self.phase
        else {
            return Vec::new();
        };
        *again = Some(now.saturating_add(*wait));
        *wait = next_retry(*wait);
        let is_held_up = true;
        let is_news = !std::mem::replace(are_told, true);
        let shown = is_news.then_some(Act::Show(Step::SigningIn { is_held_up }));
        shown.into_iter().collect()
    }

    /// When `tick` has something to do, if nothing happens before.
    pub fn due(&self) -> Option<Wall> {
        match &self.phase {
            Phase::Idle => None,
            Phase::Waiting(attempt, _) => Some(attempt.expires_at),
            Phase::Reading { attempt, again, .. } => {
                let ends = attempt.expires_at;
                Some(again.map_or(ends, |again| ends.min(again)))
            }
        }
    }

    pub fn tick(&mut self, now: Wall) -> Vec<Act> {
        if self.due().is_none_or(|due| now < due) {
            return Vec::new();
        }
        match &mut self.phase {
            Phase::Idle => Vec::new(),
            Phase::Waiting(..) => self.ends(Step::Failed(Failure::Expired)),
            Phase::Reading { attempt, .. } if is_over(attempt.expires_at, now) => {
                self.ends(Step::Failed(Failure::HeldUp))
            }
            Phase::Reading { answer, again, .. } => {
                *again = None;
                vec![Act::Read(answer.identifier)]
            }
        }
    }

    /// The person signs out. The key stays, for when they sign in again: every home
    /// that let it in knows them by it.
    pub fn sign_out(&mut self) -> Vec<Act> {
        let Some(account) = &mut self.account else {
            return Vec::new();
        };
        account.signed_in = false;
        vec![Act::Remember(account.clone())]
    }

    /// Destroys the device's key, for a person who has everything of theirs
    /// removed here. Where it stays the account does too, to be removed again, and
    /// where it is locked away this press has its person asked to open that. One that does
    /// not open is of use to nobody, and keeps nothing here.
    pub fn drops_key(&self) -> Result<(), HolderError> {
        if self.is_shut {
            return Ok(());
        }
        match self.holder.destroy_device() {
            Ok(()) | Err(HolderError::Absent) => Ok(()),
            Err(why) => {
                if why == HolderError::Locked {
                    self.holder.asks_to_open();
                }
                Err(why)
            }
        }
    }

    /// What keeps the keys may be open now: what is left there of ones that are
    /// nobody's goes.
    pub fn clears_keys(&self) {
        self.holder.clears();
    }

    /// Everything is removed here: the device is nobody's.
    pub fn removed(&mut self) -> Vec<Act> {
        (self.phase, self.account, self.arriving) = (Phase::Idle, None, None);
        // What somebody began here is of them too.
        self.begun.clear();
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
            ("key".to_owned(), self.key.to_string().as_str().into()),
            ("signed_in".to_owned(), Value::Bool(self.signed_in)),
        ]);
        if let Some(handle) = &self.handle {
            members.insert("handle".to_owned(), handle.as_str().into());
        }
        Value::Object(members)
    }

    pub fn read(value: &Value) -> Result<Self, Unfit> {
        let fields = Fields::of(value, "account")?;
        let all = ["identifier", "seq", "head", "key", "signed_in"];
        fields.only("account", &all, &["handle"])?;
        Ok(Self {
            identifier: fields.need("identifier", |it| Identifier::parse(it.as_text()?))?,
            handle: fields.may("handle", |it| Some(it.as_text()?.to_owned()))?,
            seq: fields.need("seq", Value::as_integer)?,
            head: fields.need("head", |it| Digest::parse(it.as_text()?).ok())?,
            key: fields.need("key", |it| Digest::parse(it.as_text()?).ok())?,
            signed_in: fields.need("signed_in", Value::as_bool)?,
        })
    }
}

#[cfg(test)]
mod tests;
