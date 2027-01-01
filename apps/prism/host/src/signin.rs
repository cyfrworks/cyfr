// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `cyfr-native-sign-in/v2`: how the app comes to be signed in to an
//! account, through the account pages in the system's own browser, or with no
//! browser where the system gives this app the passkeys of those pages
//! (`passkeys`).
//!
//! **The pages sign and the app writes.** They hand back what the person's
//! passkey signed for the attempt that is open (`Signed`), and put nothing on
//! an account themselves. The app checks it, writes the entry that lists its
//! new key, reads the log again and verifies every entry. So a link that a
//! stranger sent brings the stranger nothing: what comes of it goes to the
//! computer of whoever followed it, whose app asked for no such thing.
//!
//! **By the system's own window** the same two things are signed, each asked
//! for here: first that the passkey is used for this attempt, which says whose
//! account it is, and then, unless that lists a key of this device already, the
//! entry. Both are held to the log as what the pages hand back is. The same
//! attempt goes on in the browser as its person asks for that, and by itself
//! where the system has no passkey to give.
//!
//! **The person is signed in by their passkey,** for this attempt and for the
//! key that was made for it. Cancelling, `none`, expiry and a restart each
//! leave the app signed out, whatever the log lists.
//!
//! A return link is transport and no evidence: another program may imitate it,
//! and what it brings is held to the log.

use std::sync::Arc;

use prima::digest::Digest;
use prima::identity::grammar::{Address, Invalid};
use prima::identity::sign_in::{PasskeyAnswer, fragment, parse_fragment};
use prima::identity::{
    Broken, Change, Entry, Identifier, Key, Signature, Signer, State, Unfollowed,
};
use prima::jcs;
use prima::json::{Members, Value, object};

use crate::curves::Curves;
use crate::keys::{Holder, HolderError, PublicKey, leaving_no_seed};
use crate::links::{AttemptId, Page, Return};
use crate::outside::{Draw, Millis, Wall};
use crate::passkeys::{Ask, Given, Ungiven};
use crate::wire::{Fields, Text, Unfit};

mod taken;
pub use taken::{How, Taken};

/// How long an attempt can be returned to.
pub const ATTEMPT_MS: Millis = 600_000;

/// How far apart this device's clock and that of whoever asks may be.
pub const CLOCK_MS: Millis = 300_000;

/// Whether a request that ends at `expires_at` may be signed at `now`: it is not
/// over, and is good for no longer than the account's pages take.
pub fn is_in_time(expires_at: Wall, now: Wall) -> bool {
    now < expires_at && expires_at - now <= ATTEMPT_MS + CLOCK_MS
}

/// How long after its attempt a key is kept for a directory that does not
/// answer.
pub const KEPT_MS: Millis = 24 * 3_600_000;

const FIRST_RETRY_MS: Millis = 250;
const LAST_RETRY_MS: Millis = 8_000;

/// The longest between two readings of a log nobody waits for.
const LAST_CHECK_MS: Millis = 5 * 60_000;

const VERSION: u64 = 2;
const PROTOCOL: &str = "cyfr-native-sign-in/v2";

/// The most attempts whose returns are known for this app's own.
const MAX_BEGUN: usize = 16;

/// Where the account pages take a request.
const DEVICE_PATH: &str = "/account/device";
/// Where they list the devices and the passkeys of whoever signs in there.
const DEVICES_PATH: &str = "/account/devices";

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
    /// Whether the entry that lists the key was sent to that account's
    /// directory. Until then no log can have it.
    pub is_sent: bool,
}

impl Attempt {
    /// Whether what came of it is asked after still, and a late return of it
    /// known.
    fn is_of_late(&self, now: Wall) -> bool {
        now < self.expires_at.saturating_add(KEPT_MS)
    }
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
        if self.is_sent {
            members.insert("sent".to_owned(), Value::Bool(true));
        }
        Value::Object(members)
    }

    pub fn read(value: &Value) -> Result<Self, Unfit> {
        let fields = Fields::of(value, "pending")?;
        let all = ["attempt", "kid", "expires_at"];
        fields.only("pending", &all, &["account", "sent"])?;
        Ok(Self {
            attempt: Attempt {
                id: fields.need("attempt", |it| AttemptId::parse(it.as_text()?))?,
                expires_at: fields.need("expires_at", Value::as_integer)?,
            },
            kid: fields.need("kid", |it| Digest::parse(it.as_text()?).ok())?,
            account: fields.may("account", |it| Identifier::parse(it.as_text()?))?,
            is_sent: fields.may("sent", Value::as_bool)?.unwrap_or(false),
        })
    }
}

/// What the account pages had a passkey sign for one attempt.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Signed {
    /// The entry that puts the offered key on the account, whole. It has its
    /// place in the log, and is good for nothing once another took that.
    Entry(Box<Entry>),
    /// That the passkey was used for this attempt, on a computer whose key the
    /// account lists already.
    Proof(Box<PasskeyAnswer>),
}

impl Signed {
    /// What `text`, which a link carries, brings, and whose it says it is.
    pub fn read(text: &str) -> Option<(Identifier, Self)> {
        let carried = parse_fragment(text).ok()?;
        let fields = Fields::of(&carried, "signed").ok()?;
        if fields.only("signed", &["proof"], &[]).is_ok() {
            let proof = PasskeyAnswer::read(carried.get("proof")?).ok()?;
            return Some((proof.identifier, Self::Proof(Box::new(proof))));
        }
        fields.only("signed", &["account", "entry"], &[]).ok()?;
        let account = Identifier::parse(carried.get("account")?.as_text()?)?;
        let entry = Entry::read(carried.get("entry")?).ok()?;
        Some((account, Self::Entry(Box::new(entry))))
    }

    /// Whether it is for the attempt and the key of `pending`, and no other. An
    /// entry says which key it adds. Which one a proof is over only its
    /// signature says (`is_by`); it adds none.
    fn is_for(&self, pending: &Pending) -> bool {
        match self {
            Self::Entry(entry) => {
                let adds = match &entry.change {
                    Change::AddKey { key, .. } => {
                        matches!(key, Key::Device { .. }).then(|| key.kid())
                    }
                    _ => None,
                };
                adds == Some(pending.kid) && matches!(entry.signer, Signer::Key(_))
            }
            Self::Proof(proof) => pending.attempt.id.is(&proof.challenge),
        }
    }

    /// Whether a passkey that `state` lists made it, for `pending`. An entry
    /// has to follow the log besides.
    fn is_by(&self, state: &State, pending: &Pending) -> bool {
        match self {
            Self::Entry(entry) => state.follow(&[entry.to_json()], &Curves).is_ok(),
            Self::Proof(proof) => {
                let point = state.passkey(&proof.credential_id).map(|(_, point)| point);
                let (asked, home) = (asked_of(pending), state.directory.home());
                point.is_some_and(|it| proof.assertion.verify(it, &asked, &home, &Curves).is_ok())
            }
        }
    }
}

/// What a passkey signs for a `Signed::Proof` of `pending`: the attempt and
/// the key that was made for it, so that it is good for no other.
fn asked_of(pending: &Pending) -> Digest {
    let asked = object([
        ("protocol", PROTOCOL.into()),
        ("attempt", pending.attempt.id.encoded().as_str().into()),
        ("kid", pending.kid.to_string().as_str().into()),
    ]);
    let written = jcs::canonical(&asked).expect("text is canonical");
    Digest::of(written.as_bytes())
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
    /// How the account came to list this device's key no more, until its person
    /// has signed in again.
    pub taken: Option<Taken>,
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
    /// Neither.
    Absent(Box<State>),
    /// The directory says that the account is closed.
    Closed,
    /// An entry does not follow, or the log is not the one that was seen
    /// before with more after it.
    NotTrusted,
    /// The log has a kind of entry that this release knows none of.
    Newer,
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
    let state = match State::walk(log, &Curves) {
        Ok(state) => state,
        Err(Broken {
            why: Unfollowed::Invalid(Invalid::UnknownKind(_)),
            ..
        }) => return Reconciled::Newer,
        Err(_) => return Reconciled::NotTrusted,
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
        Reconciled::Absent(Box::new(state))
    }
}

/// Why an attempt did not sign the app in.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Failure {
    /// No passkey was used.
    NotAnswered,
    Expired,
    /// What was signed does not hold, or the account changed meanwhile.
    NotListed,
    /// The account lists the passkey that was used here no more, or it names
    /// none of CYFR's.
    UnknownPasskey,
    /// The person did their part, and the account's directory did not do its
    /// own before the attempt was over.
    HeldUp,
    /// The account's record could not be trusted.
    NotTrusted,
    /// The account's record is of a later release than this app.
    AccountNewer,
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

/// What holds up a sign-in whose person has done their part.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Holdup {
    /// The account's log cannot be read.
    Unread,
    /// The entry was sent, and the log does not list the device yet.
    Untaken,
}

/// Which signature the system's window is for.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Touch {
    /// It says whose account it is. A second one lets this device into that.
    First,
    /// It says that its person is there. Their account lists this device, as far
    /// as this app knows.
    Only,
    /// It lets this device into the account.
    Second,
}

/// What the person is shown of it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Step {
    Start,
    /// The system asks for the person's passkey.
    Passkey(Touch),
    /// The account pages are open. `instead` of the system's own window, which
    /// had no passkey to give.
    Waiting {
        instead: bool,
    },
    /// The person is back, and has nothing left to do: what they signed is on
    /// its way, and tried again where something holds it up.
    SigningIn(Option<Holdup>),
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
    /// Has the system ask for a passkey, in the place of whatever it asked for
    /// before. `SignIn::given` is told what came.
    Ask(Ask),
    /// Takes that away, where it is there still.
    Unask,
    /// Reads the account's log. `SignIn::read` is told what came.
    Read(Identifier),
    /// Sends the entry to the account's directory, whatever that answers, and
    /// then reads the log. `SignIn::read` is told what came of that.
    Append(Identifier, Box<Entry>),
    Show(Step),
    /// The person is signed in to this account: homes may be connected.
    SignedIn(Identifier),
}

/// What an attempt goes on with that the system's passkeys sign for.
#[derive(Debug, Clone, PartialEq, Eq)]
struct Here {
    /// The key that was made for it.
    offered: PublicKey,
    /// Where the same attempt goes on in the browser.
    pages: Text,
}

/// What the system's passkey is asked to sign.
#[derive(Debug, Clone, PartialEq, Eq)]
enum Signs {
    /// That it is used for this attempt.
    Use,
    /// The entry that lists the offered key, by the passkey of that name.
    Entry(Box<Entry>, Vec<u8>),
}

impl Signs {
    fn challenge(&self, pending: &Pending) -> Digest {
        match self {
            Self::Use => asked_of(pending),
            Self::Entry(entry, _) => Digest::of(entry.signing_bytes().as_bytes()),
        }
    }
}

/// Where the person signs for an attempt.
#[derive(Debug, Clone, PartialEq, Eq)]
enum By {
    /// On the account pages, which are open where that was done since the app
    /// started.
    Pages(Option<Text>),
    /// In the system's own window.
    Passkey(Here, Signs),
}

enum Phase {
    Idle,
    /// The person signs.
    Waiting(Pending, By),
    /// The log is being read, or will be again at `again`, and the entry sent.
    /// `signed` is what signs the person in after it, where they still wait,
    /// and `told` what they were told holds it up. `here` is there where the
    /// system's passkeys sign.
    Reading {
        pending: Pending,
        signed: Option<Signed>,
        here: Option<Here>,
        told: Option<Holdup>,
        again: Option<Wall>,
        wait: Millis,
    },
    /// The person is signed in, and the log is read, or will be again at
    /// `again`, for whether it still lists the device. `forgets` is that they
    /// have the account forgotten here once it does not.
    Checking {
        forgets: bool,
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
    /// What this app began of late, the last one last: each attempt and the key
    /// that was made for it, and not for which account.
    begun: Vec<Pending>,
    /// Whether the device's key does not open.
    is_shut: bool,
    /// Whether the system gives this app the passkeys of the account pages.
    has_passkeys: bool,
}

impl SignIn {
    /// `directory` is the one the app's account is of.
    pub fn new(holder: Arc<dyn Holder>, directory: Address, account: Option<Account>) -> Self {
        Self {
            holder,
            directory,
            account,
            phase: Phase::Idle,
            begun: Vec::new(),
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
            Phase::Waiting(pending, _) => Some(pending.attempt.id),
            Phase::Idle | Phase::Reading { .. } | Phase::Checking { .. } => None,
        }
    }

    /// The host of the account service, as a person knows it.
    pub(crate) fn accounts(&self) -> String {
        let page = Page::parse(self.directory.home().as_str());
        page.map(|it| it.site().to_owned()).unwrap_or_default()
    }

    /// The page of the account's devices.
    pub(crate) fn devices(&self) -> Option<Page> {
        Page::parse(&format!("{}{DEVICES_PATH}", self.directory.home().as_str()))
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
        match &self.phase {
            Phase::Waiting(..) => true,
            Phase::Reading { signed, .. } => signed.is_some(),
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

    /// The process started, with the record `kept` of a pending key, the
    /// attempts that were `begun` before, and the link it was started with. A
    /// link that returns to the kept attempt is a return like any other, and is
    /// looked at before anything is decided of the key.
    pub fn started(
        &mut self,
        kept: Option<Pending>,
        begun: Vec<Pending>,
        link: Option<&str>,
        now: Wall,
    ) -> Vec<Act> {
        self.begun = begun;
        let Some(pending) = kept else {
            return Vec::new();
        };
        self.phase = Phase::Waiting(pending, By::Pages(None));
        if let Some(back) = link.and_then(Return::parse) {
            let acts = self.returned(&back, now);
            if !acts.is_empty() {
                return acts;
            }
        }
        self.ends(Step::Start, now)
    }

    /// The person begins.
    pub fn start(&mut self, draw: &dyn Draw, now: Wall) -> Vec<Act> {
        self.starts(self.has_passkeys, draw, now)
    }

    /// The person begins in their browser, or goes on there with the attempt
    /// that the system's window is open for.
    pub fn browse(&mut self, draw: &dyn Draw, now: Wall) -> Vec<Act> {
        match &self.phase {
            Phase::Waiting(_, By::Passkey(..)) => self.opens_pages(false),
            _ => self.starts(false, draw, now),
        }
    }

    fn starts(&mut self, here: bool, draw: &dyn Draw, now: Wall) -> Vec<Act> {
        let is_in = self.is_signed_in();
        match &mut self.phase {
            Phase::Idle | Phase::Checking { .. } if is_in => return Vec::new(),
            Phase::Idle | Phase::Checking { .. } => {}
            // The key of the attempt before waits for a directory that does
            // not answer. It is asked now, since nobody can be signed in
            // without it.
            Phase::Reading {
                again,
                signed: None,
                ..
            } if again.is_some() => {
                *again = Some(now);
                return vec![Act::Show(Step::Failed(Failure::Unreachable))];
            }
            Phase::Reading { .. } | Phase::Waiting(..) => return Vec::new(),
        }
        let account = self.account.as_ref().map(|it| it.identifier);
        self.begins(account, here, draw, now)
    }

    /// The person begins, and it is not for the account this app has: what they
    /// sign says for which. Until the key is on another one the app stays
    /// that account's.
    pub fn start_another(&mut self, draw: &dyn Draw, now: Wall) -> Vec<Act> {
        let mut acts = Vec::new();
        match &self.phase {
            Phase::Idle | Phase::Checking { .. } if !self.is_signed_in() => {}
            // The key of an attempt before is asked after no more.
            Phase::Reading { .. } => acts = self.destroys(),
            Phase::Idle | Phase::Waiting(..) | Phase::Checking { .. } => return acts,
        }
        self.phase = Phase::Idle;
        acts.extend(self.begins(None, self.has_passkeys, draw, now));
        acts
    }

    /// Offers a new key to `account`, or to whichever the person picks: in the
    /// system's own window for a passkey where that is asked `here`, and else on
    /// the account pages.
    fn begins(
        &mut self,
        account: Option<Identifier>,
        here: bool,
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
            is_sent: false,
        };
        let mut request = Members::from([
            ("v".to_owned(), VERSION.into()),
            ("attempt".to_owned(), attempt.id.encoded().as_str().into()),
            (
                "key".to_owned(),
                prima::b64::encode_url(&key.0).as_str().into(),
            ),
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
        let pages = Text(format!("{}{DEVICE_PATH}#{request}", pages.as_str()));
        // A page hands nothing over once its attempt has ended, and whoever
        // left it open may press there later all the same.
        self.begun.retain(|it| it.attempt.is_of_late(now));
        if self.begun.len() >= MAX_BEGUN {
            self.begun.remove(0);
        }
        self.begun.push(Pending {
            account: None,
            ..pending.clone()
        });
        let mut acts = Vec::new();
        // Whoever was in by a key that does not open signs in anew.
        if let Some(account) = self.account.as_mut().filter(|it| it.signed_in) {
            account.signed_in = false;
            acts.push(Act::Remember(account.clone()));
        }
        acts.push(Act::Keep(pending.clone()));
        let here = here.then(|| Here {
            offered: key,
            pages: pages.clone(),
        });
        acts.extend(match here {
            Some(here) => {
                let is_known = pending.account.is_some() && self.known().is_some();
                let touch = if is_known { Touch::Only } else { Touch::First };
                self.asks(pending, here, Signs::Use, touch)
            }
            None => {
                self.phase = Phase::Waiting(pending, By::Pages(Some(pages.clone())));
                let shown = Act::Show(Step::Waiting { instead: false });
                vec![shown, Act::Open(pages)]
            }
        });
        acts
    }

    /// The system asks for the passkey that is to sign this.
    fn asks(&mut self, pending: Pending, here: Here, signs: Signs, touch: Touch) -> Vec<Act> {
        let ask = Ask {
            site: self.directory.home().host().to_owned(),
            challenge: signs.challenge(&pending),
            by: match &signs {
                Signs::Use => None,
                Signs::Entry(_, by) => Some(by.clone()),
            },
        };
        self.phase = Phase::Waiting(pending, By::Passkey(here, signs));
        vec![Act::Show(Step::Passkey(touch)), Act::Ask(ask)]
    }

    /// The attempt that the system's window is open for goes on in the browser:
    /// by itself, `instead`, or because its person asks for that.
    fn opens_pages(&mut self, instead: bool) -> Vec<Act> {
        let Phase::Waiting(_, by) = &mut self.phase else {
            return Vec::new();
        };
        let By::Passkey(Here { pages, .. }, _) = by else {
            return Vec::new();
        };
        let pages = pages.clone();
        *by = By::Pages(Some(pages.clone()));
        vec![
            Act::Unask,
            Act::Show(Step::Waiting { instead }),
            Act::Open(pages),
        ]
    }

    /// Whether the system is to ask for a passkey over `challenge`.
    pub fn is_asking_for(&self, challenge: &Digest) -> bool {
        matches!(&self.phase, Phase::Waiting(pending, By::Passkey(_, signs))
            if signs.challenge(pending) == *challenge)
    }

    /// What came of the system's asking for a passkey over `challenge`. What is
    /// asked for no more changes nothing.
    pub fn given(
        &mut self,
        challenge: &Digest,
        came: Result<Given, Ungiven>,
        now: Wall,
    ) -> Vec<Act> {
        let Phase::Waiting(pending, By::Passkey(here, signs)) = &self.phase else {
            return Vec::new();
        };
        if !self.is_asking_for(challenge) || now >= pending.attempt.expires_at {
            return Vec::new();
        }
        let given = match came {
            Ok(given) => given,
            Err(Ungiven::Closed) => return self.ends(Step::Start, now),
            Err(Ungiven::Nothing) => return self.opens_pages(true),
        };
        let signed = match signs {
            Signs::Use => given
                .answers(*pending.attempt.id.bytes())
                .map(|proof| (Some(proof.identifier), Signed::Proof(Box::new(proof)))),
            Signs::Entry(entry, _) => {
                let mut entry = entry.clone();
                entry.signature = Some(Signature::Passkey(given.assertion));
                Some((pending.account, Signed::Entry(entry)))
            }
        };
        let Some((account, signed)) = signed else {
            return self.ends(Step::Failed(Failure::UnknownPasskey), now);
        };
        if pending.account.is_some() && pending.account != account {
            return self.ends(Step::Failed(Failure::OtherAccount), now);
        }
        let pending = Pending {
            account,
            ..pending.clone()
        };
        let here = Some(here.clone());
        let mut acts = vec![Act::Show(Step::SigningIn(None))];
        acts.extend(self.reads(pending, Some(signed), here));
        acts
    }

    /// The entry that puts the key of this attempt on the account of `state`, by
    /// the passkey of it that is called `by`. It is not signed yet.
    fn entry_of(state: &State, here: &Here, by: &[u8], now: Wall) -> Option<Box<Entry>> {
        let (passkey, _) = state.passkey(by)?;
        Some(Box::new(Entry {
            prev: Some(state.head),
            seq: state.seq + 1,
            at: now,
            signer: Signer::Key(passkey.kid()),
            change: Change::AddKey {
                key: Key::Device {
                    public: here.offered.0,
                },
                aaguid: None,
            },
            signature: None,
        }))
    }

    /// What this app began of late, to be kept for the next start.
    pub fn begun(&self) -> &[Pending] {
        &self.begun
    }

    /// What this app began is forgotten: the log of an account says whose a key
    /// is that it names.
    pub fn forgets_begun(&mut self) {
        self.begun.clear();
    }

    /// Whether `back` brings what this app did not ask for. The number of an
    /// attempt is no secret to whoever else uses the computer, and says nothing:
    /// what was signed has to be for the key that was made for that attempt,
    /// whatever became of it.
    pub fn is_unasked(&self, back: &Return, now: Wall) -> bool {
        let Return::Done {
            attempt, signed, ..
        } = back
        else {
            return false;
        };
        let is_its = |it: &Pending| it.attempt.id == *attempt && it.attempt.is_of_late(now);
        !self.begun.iter().any(|it| is_its(it) && signed.is_for(it))
    }

    /// Whether `back` is the return of the open attempt, in its time and with
    /// what was signed, if anything was, for the key that was made for it.
    pub fn awaits(&self, back: &Return, now: Wall) -> bool {
        let Phase::Waiting(pending, _) = &self.phase else {
            return false;
        };
        let (attempt, is_for_it) = match back {
            Return::Done {
                attempt, signed, ..
            } => (attempt, signed.is_for(pending)),
            Return::None { attempt } => (attempt, true),
            Return::LetIn(_) | Return::Grant { .. } => return false,
        };
        let open = &pending.attempt;
        is_for_it && *attempt == open.id && now < open.expires_at
    }

    /// A link came back. One that the open attempt does not wait for changes
    /// nothing. One for another account than was asked for ends the attempt.
    pub fn returned(&mut self, back: &Return, now: Wall) -> Vec<Act> {
        if !self.awaits(back, now) {
            return Vec::new();
        }
        let Phase::Waiting(pending, _) = &self.phase else {
            return Vec::new();
        };
        let Return::Done {
            account, signed, ..
        } = back
        else {
            return self.ends(Step::Failed(Failure::NotAnswered), now);
        };
        if pending.account.is_some_and(|it| it != *account) {
            return self.ends(Step::Failed(Failure::OtherAccount), now);
        }
        let pending = Pending {
            account: Some(*account),
            ..pending.clone()
        };
        let mut acts = self.asks_no_more();
        acts.push(Act::Show(Step::SigningIn(None)));
        acts.extend(self.reads(pending, Some(signed.clone()), None));
        acts
    }

    fn reads(&mut self, pending: Pending, signed: Option<Signed>, here: Option<Here>) -> Vec<Act> {
        let Some(account) = pending.account else {
            return Vec::new();
        };
        self.phase = Phase::Reading {
            pending,
            signed,
            here,
            told: None,
            again: None,
            wait: FIRST_RETRY_MS,
        };
        vec![Act::Read(account)]
    }

    /// The attempt is over and signs nobody in. A key that was sent to an
    /// account may be listed there by now, and is asked after. Any other is on
    /// no account, and goes. What the system asked for it is asked no more.
    fn ends(&mut self, shown: Step, now: Wall) -> Vec<Act> {
        let mut acts = self.asks_no_more();
        acts.extend(self.settles(shown, now));
        acts
    }

    /// What the system asks is over, where it asks.
    fn asks_no_more(&self) -> Vec<Act> {
        let asks = matches!(self.phase, Phase::Waiting(_, By::Passkey(..)));
        asks.then_some(Act::Unask).into_iter().collect()
    }

    fn settles(&mut self, shown: Step, now: Wall) -> Vec<Act> {
        let shown = Act::Show(shown);
        let is_asked_after = |pending: &Pending| pending.is_sent && pending.attempt.is_of_late(now);
        match std::mem::replace(&mut self.phase, Phase::Idle) {
            Phase::Waiting(pending, _) if is_asked_after(&pending) => {
                let mut acts = vec![shown];
                acts.extend(self.reads(pending, None, None));
                acts
            }
            Phase::Reading {
                pending,
                again,
                wait,
                ..
            } if is_asked_after(&pending) => {
                self.phase = Phase::Reading {
                    pending,
                    signed: None,
                    here: None,
                    told: None,
                    again,
                    wait,
                };
                vec![shown]
            }
            Phase::Waiting(..) | Phase::Reading { .. } => {
                let mut acts = self.destroys();
                acts.push(shown);
                acts
            }
            Phase::Idle | Phase::Checking { .. } => vec![shown],
        }
    }

    /// The pending key and its record go. One the holder cannot destroy is
    /// of no use to anybody: no log is read for it any more.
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
    pub fn unopened(&mut self, address: &str, now: Wall) -> Vec<Act> {
        if !self.is_at(address) {
            return Vec::new();
        }
        self.ends(Step::Failed(Failure::NoBrowser), now)
    }

    /// The page at `address` was put away, and nothing came of it: an attempt
    /// that waits for that is over.
    pub fn unreturned(&mut self, address: &str, now: Wall) -> Vec<Act> {
        if !self.is_at(address) {
            return Vec::new();
        }
        self.ends(Step::Start, now)
    }

    /// The person cancels.
    pub fn cancel(&mut self, now: Wall) -> Vec<Act> {
        match self.phase {
            Phase::Idle | Phase::Checking { .. } => Vec::new(),
            Phase::Waiting(..) | Phase::Reading { .. } => self.ends(Step::Start, now),
        }
    }

    /// Has the log read for whether it still lists this device: as the app
    /// starts, and where a home lets the device in no more. Nobody who is
    /// signed out is asked after.
    pub fn check(&mut self) -> Vec<Act> {
        if self.is_signed_in() {
            self.checks(false)
        } else {
            Vec::new()
        }
    }

    /// The same for whoever pressed for it, signed in or not: they have the
    /// account forgotten here, and its key was not deleted. It is forgotten once
    /// the log does not list that any more.
    pub fn check_to_forget(&mut self) -> Vec<Act> {
        self.checks(true)
    }

    /// Whether the log is on its way, for whether it still lists this device.
    pub fn is_checking(&self) -> bool {
        matches!(self.phase, Phase::Checking { again: None, .. })
    }

    /// Whoever has asked to have the account forgotten has asked until the log is
    /// read, whatever else it is read for.
    fn checks(&mut self, mut forgets: bool) -> Vec<Act> {
        if let Phase::Checking {
            forgets: asked,
            again,
            ..
        } = &mut self.phase
        {
            *asked |= forgets;
            forgets = *asked;
            if again.is_none() {
                return Vec::new();
            }
        }
        match (&self.phase, &self.account) {
            (Phase::Idle | Phase::Checking { .. }, Some(account)) => {
                self.phase = Phase::Checking {
                    forgets,
                    again: None,
                    wait: FIRST_RETRY_MS,
                };
                vec![Act::Read(account.identifier)]
            }
            (_, _) => Vec::new(),
        }
    }

    /// What the log says of the device. One that lists its key no more signs its
    /// person out and ends that key, whether or not it opens: the account stays
    /// the app's, with how that came about, for its person to sign in to again.
    /// One that does not follow says nothing that is believed.
    fn checked(
        &mut self,
        directory: &Directory,
        (forgets, wait): (bool, Millis),
        now: Wall,
    ) -> Vec<Act> {
        self.phase = Phase::Idle;
        let known = self.holder.key().map(|key| key.kid());
        let (Some(known), Some(account)) = (known, &mut self.account) else {
            // A key that is not there is listed for nothing.
            return if forgets { self.removed() } else { Vec::new() };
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
            Reconciled::Absent(_) if forgets => self.removed(),
            Reconciled::Absent(state) => {
                (account.seq, account.head) = (state.seq, state.head);
                account.signed_in = false;
                if let Directory::Answered { log, handle } = directory {
                    account.taken = Taken::by(log, &known);
                    account.handle = handle.after(account.handle.as_ref());
                }
                let account = account.clone();
                // What was begun here was of the sign-in that is over.
                self.forgets_begun();
                self.disowns();
                vec![Act::Forget, Act::Remember(account), Act::Show(Step::Start)]
            }
            // An unsigned word ends access, and is no reason to destroy a key.
            Reconciled::Closed => self.sign_out(),
            Reconciled::NotTrusted | Reconciled::Newer => Vec::new(),
            Reconciled::Unreachable => {
                self.phase = Phase::Checking {
                    forgets,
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
        if let Phase::Checking {
            forgets,
            again: None,
            wait,
        } = self.phase
        {
            return self.checked(directory, (forgets, wait), now);
        }
        let Phase::Reading {
            pending,
            signed,
            here,
            told,
            again: None,
            wait,
        } = &self.phase
        else {
            return Vec::new();
        };
        let (mut pending, here, told, wait) = (pending.clone(), here.clone(), *told, *wait);
        let is_late = now >= pending.attempt.expires_at;
        // Too late it signs nobody in, and its person hears that.
        let late = signed.as_ref().filter(|_| is_late).map(|_| Failure::HeldUp);
        let signed = signed.clone().filter(|_| !is_late);
        let held = self.account.as_ref().filter(|it| it.identifier == *account);
        let seen = held.map(|it| (it.seq, it.head));
        let found = reconcile(
            directory,
            account,
            seen,
            &pending.kid,
            self.known_kid().as_ref(),
        );
        // It is tried again, and whoever waits for it is told what of, once.
        let waits = |pending, signed: Option<Signed>, here, why| {
            let is_news = signed.is_some() && told != Some(why);
            let phase = Phase::Reading {
                pending,
                signed,
                here,
                told: Some(why),
                again: Some(now.saturating_add(wait)),
                wait: (wait * 2).min(LAST_RETRY_MS),
            };
            let shown = is_news.then_some(Step::SigningIn(Some(why)));
            (phase, shown.map(Act::Show))
        };
        // The pages hold what they hand back to the log themselves. Here it is the
        // first that is read of it.
        let unproven = match here {
            Some(_) => Failure::UnknownPasskey,
            None => Failure::NotListed,
        };
        let state = match found {
            // Nobody signs that the account is closed: its log may list the
            // offered key by now, and is read again for that.
            Reconciled::Unreachable | Reconciled::Closed => {
                let (phase, shown) = waits(pending, signed, here, Holdup::Unread);
                self.phase = phase;
                return match late {
                    Some(why) => self.ends(Step::Failed(why), now),
                    None => shown.into_iter().collect(),
                };
            }
            Reconciled::Absent(state) => {
                // The one thing an app puts on an account: the entry that its
                // person signed, for the key of this attempt, where it follows.
                if let Some(Signed::Entry(entry)) = &signed
                    && signed.as_ref().is_some_and(|it| it.is_by(&state, &pending))
                {
                    let entry = entry.clone();
                    if pending.is_sent {
                        let (phase, shown) = waits(pending, signed, here, Holdup::Untaken);
                        self.phase = phase;
                        return shown.into_iter().collect();
                    }
                    pending.is_sent = true;
                    let keeps = Act::Keep(pending.clone());
                    self.phase = Phase::Reading {
                        pending,
                        signed,
                        here,
                        told,
                        again: None,
                        wait,
                    };
                    return vec![keeps, Act::Append(*account, entry)];
                }
                // The first of the two says whose account it is, and the second
                // puts the key on it.
                if let (Some(proof @ Signed::Proof(by)), Some(here)) = (&signed, here) {
                    let entry = proof
                        .is_by(&state, &pending)
                        .then(|| Self::entry_of(&state, &here, &by.credential_id, now))
                        .flatten();
                    return match entry {
                        Some(entry) => {
                            let signs = Signs::Entry(entry, by.credential_id.clone());
                            self.asks(pending, here, signs, Touch::Second)
                        }
                        None => self.is_nobodys(Some(Failure::UnknownPasskey)),
                    };
                }
                return self.is_nobodys(signed.map(|_| Failure::NotListed).or(late));
            }
            Reconciled::NotTrusted => return self.is_nobodys(Some(Failure::NotTrusted)),
            Reconciled::Newer => return self.is_nobodys(Some(Failure::AccountNewer)),
            Reconciled::Listed(state) => {
                // That it is listed says that a passkey signed for it. That one
                // was used for this attempt, its proof has to say by itself.
                if let Some(proof @ Signed::Proof(_)) = &signed
                    && !proof.is_by(&state, &pending)
                {
                    return self.is_nobodys(Some(unproven));
                }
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
                    return self.is_nobodys(Some(error.into()));
                }
                state
            }
            Reconciled::ListedAsKnown(state) => {
                // It has the key it had. Whoever signs in by that has to have
                // used a passkey of the account for this very attempt.
                if signed
                    .as_ref()
                    .is_some_and(|it| !it.is_by(&state, &pending))
                {
                    return self.is_nobodys(Some(unproven));
                }
                self.destroys();
                state
            }
        };
        let Directory::Answered { handle, .. } = directory else {
            return Vec::new();
        };
        // Which account the key is of is known from here. What the passkey
        // signed for this attempt signs its person in, and nothing else does.
        let account = Account {
            identifier: *account,
            handle: handle.after(held.and_then(|it| it.handle.as_ref())),
            seq: state.seq,
            head: state.head,
            signed_in: signed.is_some() || self.is_signed_in(),
            taken: None,
        };
        self.account = Some(account.clone());
        self.phase = Phase::Idle;
        let is_in = signed.map(|_| Act::SignedIn(account.identifier));
        let mut acts = vec![Act::Forget, Act::Remember(account)];
        acts.extend(is_in);
        acts.extend(late.map(|why| Act::Show(Step::Failed(why))));
        acts
    }

    /// The offered key is on no account and goes, and its person is told `why`
    /// where they wait for it.
    fn is_nobodys(&mut self, why: Option<Failure>) -> Vec<Act> {
        self.phase = Phase::Idle;
        let mut acts = self.destroys();
        acts.extend(why.map(|why| Act::Show(Step::Failed(why))));
        acts
    }

    /// When `tick` has something to do, if nothing happens before.
    pub fn due(&self) -> Option<Wall> {
        match &self.phase {
            Phase::Idle => None,
            Phase::Waiting(pending, _) => Some(pending.attempt.expires_at),
            Phase::Checking { again, .. } => *again,
            Phase::Reading {
                pending,
                signed,
                again,
                ..
            } => {
                let ends = signed.as_ref().map(|_| pending.attempt.expires_at);
                [ends, *again].into_iter().flatten().min()
            }
        }
    }

    pub fn tick(&mut self, now: Wall) -> Vec<Act> {
        if self.due().is_none_or(|due| now < due) {
            return Vec::new();
        }
        match &mut self.phase {
            Phase::Idle => Vec::new(),
            Phase::Waiting(..) => self.ends(Step::Failed(Failure::Expired), now),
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
                signed,
                again,
                ..
            } => {
                if signed.is_some() && now >= pending.attempt.expires_at {
                    return self.ends(Step::Failed(Failure::HeldUp), now);
                }
                if !pending.attempt.is_of_late(now) {
                    self.phase = Phase::Idle;
                    return self.destroys();
                }
                *again = None;
                // Whether the entry came there is not known: it is sent again,
                // and a directory that has it says so.
                let act = |account| match signed {
                    Some(Signed::Entry(entry)) if pending.is_sent => {
                        Act::Append(account, entry.clone())
                    }
                    _ => Act::Read(account),
                };
                pending.account.map(act).into_iter().collect()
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

    /// Destroys the device's key, for a person who has the account forgotten
    /// here. Where it stays the account does too, to be forgotten again, and
    /// where it is locked away this press has its person asked to open that.
    pub fn drops_key(&self) -> Result<(), HolderError> {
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

    /// Its person has the account forgotten here: the device is nobody's.
    pub fn removed(&mut self) -> Vec<Act> {
        self.phase = Phase::Idle;
        self.account = None;
        // What somebody began here is of them too.
        self.forgets_begun();
        self.disowns();
        vec![Act::Forget, Act::Show(Step::Start)]
    }

    /// The device's keys are of use to nobody any more, and either may be there
    /// alone.
    fn disowns(&self) {
        let _ = self.holder.destroy_pending();
        self.holder.disown_device();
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
        if let Some(taken) = self.taken {
            members.insert("taken".to_owned(), taken.to_json());
        }
        Value::Object(members)
    }

    pub fn read(value: &Value) -> Result<Self, Unfit> {
        let fields = Fields::of(value, "account")?;
        let all = ["identifier", "seq", "head", "signed_in"];
        fields.only("account", &all, &["handle", "taken"])?;
        Ok(Self {
            identifier: fields.need("identifier", |it| Identifier::parse(it.as_text()?))?,
            handle: fields.may("handle", |it| Some(it.as_text()?.to_owned()))?,
            seq: fields.need("seq", Value::as_integer)?,
            head: fields.need("head", |it| Digest::parse(it.as_text()?).ok())?,
            signed_in: fields.need("signed_in", Value::as_bool)?,
            taken: fields.may("taken", |it| Taken::read(it).ok())?,
        })
    }
}

#[cfg(test)]
mod tests;
