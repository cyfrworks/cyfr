// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `cyfr-device/v1`: the messages a device and its home exchange over the
//! device's channel, one JSON object each.
//!
//! Each side sends types of its own, and reads no other's: a home reads
//! `FromDevice` and writes `FromHome`. A message holds exactly its type's
//! fields.
//!
//! A device without a certificate opens with `Hello`, is answered
//! `SignInRequest`, and proves its key by its answer (`hello`). One that the
//! home has let in is `Admitted` with a certificate and the home's key. Any
//! other `Waits`, whoever's it is, and asks what a passkey signs to let it in
//! (`LetIn`, `LetInRequest`, `LetInAnswer`): then it is `Admitted`, or `Refused`.
//! One that has a certificate opens with `Connect` and proves its key. Whatever
//! it opens with says how far it reads, and it signs that too: a home that
//! speaks nothing any more that it reads closes the channel (`Close::TooOld`),
//! whatever else that first message says (`FromDevice::opens`).
//!
//! Once it stands it is told the `Ways` to the home first of all, and again
//! whenever they change, and says that it `HasWays` once it took them. It says by
//! which `Tunnel` it would come by the home's link, where it came another way.

use crate::digest::Digest;
use crate::identity::grammar::{Home, Invalid, bytes, encoded};
use crate::identity::sign_in::{CHALLENGE_BYTES, DeviceAnswer, PasskeyAnswer, Purpose, Request};
use crate::json::{self, Members, Value, object};
use crate::link::{PeerKey, PlainLink};
use crate::net::{Leads, leads};
use crate::secret::{Secret, from_wire};
use crate::{Class, OpName, StreamName, b64};

use super::came::{TooOld, reads, spoken};
use super::cert::Certificate;
use super::fields::{Fields, Id, home, id, invalid, is_line, line, number, text, time};
use super::proof::{Challenge, Proof};
use super::whose::HomeKey;

/// The protocol every message names.
pub const PROTOCOL: &str = "cyfr-device/v1";

/// Every type a device sends.
pub const DEVICE_TYPES: [&str; 11] = [
    "capabilities",
    "connect",
    "has_ways",
    "hello",
    "intent",
    "let_in",
    "let_in_answer",
    "proof",
    "renew",
    "sign_in_answer",
    "tunnel",
];

/// Every type a home sends.
pub const HOME_TYPES: [&str; 14] = [
    "admitted",
    "answer",
    "certificate",
    "challenge",
    "event",
    "grant",
    "let_in_request",
    "listed",
    "refused",
    "revoke",
    "sign_in_request",
    "standing",
    "waits",
    "ways",
];

/// What marks an intent as more than one step. The channel carries none.
pub const CONTINUOUS_FIELDS: [&str; 5] = ["stream", "frames", "chunks", "samples", "continuous"];

/// The most bytes an intent's arguments are written in.
pub const MAX_ARGS_BYTES: usize = 65_536;

const MAX_NAMES: usize = 64;
const MAX_CAPABILITY_BYTES: usize = 32;
/// The most bytes of a device's name.
pub const MAX_DISPLAY_NAME_BYTES: usize = 64;
const MAX_PROJECTED_BYTES: usize = 128;
const MAX_SUBJECT_BYTES: usize = 128;
/// The most addresses a home tells.
const MAX_ADDRESSES: usize = 4;
const SETUP_TOKEN_DIGITS: usize = 64;
const INVITATION_BYTES: usize = 32;

/// Why the home closes the channel, which tells the device what to do next.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Close {
    /// A frame was no message.
    Malformed,
    /// The device has not proven its key.
    Unproven,
    /// The home lets the device in no more.
    StandingEnded,
    /// The certificate is to be renewed first.
    Renew,
    /// The home could not look just now.
    TryAgain,
    /// The home itself is closing.
    Closing,
    /// The home speaks nothing any more that the device reads (`came::TooOld`).
    TooOld,
}

impl Close {
    pub const ALL: [Self; 7] = [
        Self::Malformed,
        Self::Unproven,
        Self::StandingEnded,
        Self::Renew,
        Self::TryAgain,
        Self::Closing,
        Self::TooOld,
    ];

    /// The WebSocket close code.
    pub const fn code(self) -> u16 {
        match self {
            Self::Malformed => 4400,
            Self::Unproven => 4401,
            Self::StandingEnded => 4403,
            Self::Renew => 4408,
            Self::TryAgain => 1013,
            Self::Closing => 1001,
            Self::TooOld => 4426,
        }
    }

    pub const fn name(self) -> &'static str {
        match self {
            Self::Malformed => "malformed",
            Self::Unproven => "unproven",
            Self::StandingEnded => "standing_ended",
            Self::Renew => "renew",
            Self::TryAgain => "try_again",
            Self::Closing => "closing",
            Self::TooOld => TooOld.name(),
        }
    }

    /// Why the home closes, by its code. None for a code that is no home's.
    pub fn of(code: u16) -> Option<Self> {
        Self::ALL.into_iter().find(|close| close.code() == code)
    }
}

/// What stands before the seconds in the reason of a `Close::TryAgain`.
const RATE_LIMITED: &str = "rate_limited; retry_after_s=";

/// The reason a home closes with where a device tried too often: it may come
/// again in `seconds`.
pub fn rate_limited(seconds: u64) -> String {
    format!("{RATE_LIMITED}{seconds}")
}

/// In how many seconds a device may come again, where `reason` says so.
pub fn retry_after_s(reason: &str) -> Option<u64> {
    let seconds = reason.strip_prefix(RATE_LIMITED)?;
    let is_number = seconds.bytes().all(|b| b.is_ascii_digit());
    is_number.then(|| seconds.parse().ok())?
}

/// Why a document is no message of the side it came from.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Unread {
    Invalid(Invalid),
    /// It names a type there is none of.
    UnknownType(String),
    /// The other side sends this type.
    WrongSender(&'static str),
    /// It is an intent of more than one step.
    ContinuousPayload,
}

impl Unread {
    pub const fn name(&self) -> &'static str {
        match self {
            Self::Invalid(why) => why.name(),
            Self::UnknownType(_) => "unknown_type",
            Self::WrongSender(_) => "wrong_sender",
            Self::ContinuousPayload => "continuous_payload",
        }
    }
}

impl From<Invalid> for Unread {
    fn from(why: Invalid) -> Self {
        Self::Invalid(why)
    }
}

/// What holds a device's key.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Holder {
    /// The machine's security chip.
    Chip,
    /// An encrypted file, or the system's own key store.
    Software,
}

impl Holder {
    pub const fn name(self) -> &'static str {
        match self {
            Self::Chip => "chip",
            Self::Software => "software",
        }
    }

    fn read(value: &Value) -> Option<Self> {
        [Self::Chip, Self::Software]
            .into_iter()
            .find(|holder| value.as_text() == Some(holder.name()))
    }
}

/// What lets in a person who is new to the home, as the device was given it.
pub enum Admission {
    /// The home's setup token.
    Setup(Secret<String>),
    /// An invitation's code.
    Invitation(Secret<String>),
}

impl std::fmt::Debug for Admission {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Self::Setup(_) => "the setup token",
            Self::Invitation(_) => "an invitation",
        })
    }
}

/// Reads an admission's code out of its `Secret`, for whoever writes a hello.
/// A home writes none, so it is the caller that may do so.
pub type Reveal<'a> = &'a dyn Fn(&Secret<String>) -> String;

impl Admission {
    /// The setup token `token` spells.
    pub fn setup(token: &str) -> Option<Self> {
        let is_digit = |b: u8| b.is_ascii_digit() || (b'a'..=b'f').contains(&b);
        let is_token = token.len() == SETUP_TOKEN_DIGITS && token.bytes().all(is_digit);
        is_token.then(|| Self::Setup(Secret::new(token.to_owned())))
    }

    /// The invitation's code `code` spells.
    pub fn invitation(code: &str) -> Option<Self> {
        let mut spelled = b64::decode_url(code)?;
        let is_code = spelled.len() == INVITATION_BYTES;
        drop(from_wire(&mut spelled));
        is_code.then(|| Self::Invitation(Secret::new(code.to_owned())))
    }

    /// Exactly one of the two, in its one spelling.
    fn read(value: &Value) -> Option<Self> {
        let members = value.as_object().filter(|members| members.len() == 1)?;
        let (name, code) = members.iter().next()?;
        match name {
            "setup" => Self::setup(code.as_text()?),
            "invitation" => Self::invitation(code.as_text()?),
            _ => None,
        }
    }

    fn to_json(&self, reveal: Reveal<'_>) -> Value {
        let (name, code) = match self {
            Self::Setup(token) => ("setup", token),
            Self::Invitation(code) => ("invitation", code),
        };
        object([(name, Value::Text(reveal(code)))])
    }
}

/// Whether a device may call itself `text`. Its person is shown the name when
/// they sign to let the device back in or to remove it.
pub fn is_name(text: &str) -> bool {
    is_line(text, MAX_DISPLAY_NAME_BYTES)
}

/// A device's first word to a home it has no certificate of. It says nothing of
/// whose the device is, which nobody has shown yet.
#[derive(Debug)]
pub struct Hello {
    /// Its public key, which it proves by its answer to what it is asked.
    pub key: [u8; 32],
    pub holder: Holder,
    pub display_name: String,
    pub admission: Option<Admission>,
    /// How far it reads (`came::READS`), here and as it connects and renews.
    pub reads: u64,
}

impl Hello {
    /// The name of its key.
    pub fn kid(&self) -> Digest {
        Digest::of(&self.key)
    }
}

/// One operation a device calls.
#[derive(Debug, Clone, PartialEq)]
pub struct Intent {
    /// What its answer names it by.
    pub id: Id,
    pub operation: OpName,
    pub args: Members,
    /// The confirmation it is called again under.
    pub confirmation: Option<Id>,
}

/// A message a device sends.
#[derive(Debug)]
pub enum FromDevice {
    Hello(Box<Hello>),
    SignInAnswer(Box<DeviceAnswer>),
    /// Asks for what its person signs to let it in, while it waits for them
    /// (`FromHome::Waits`). Each is answered a request of its own, and the one
    /// before is good no more, whichever connection that was made on. So a
    /// device asks once its person does, and never by itself as it comes again:
    /// that would end the request they are signing.
    LetIn {
        /// What the device drew for it, which the request names again.
        attempt: [u8; CHALLENGE_BYTES],
    },
    /// What they signed, with a passkey: their account's pages handed it to the
    /// app on this computer. It is answered `Admitted`, or refused as an answer
    /// to a hello is.
    LetInAnswer(Box<PasskeyAnswer>),
    Connect {
        client_id: Id,
        certificate: Box<Certificate>,
        reads: u64,
    },
    /// Asks for a new certificate. The old one only finds the device and is
    /// proof of nothing.
    Renew {
        client_id: Id,
        certificate: Option<Box<Certificate>>,
        reads: u64,
    },
    Proof(Box<Proof>),
    /// What the device can do, by name.
    Capabilities(Vec<String>),
    Intent(Box<Intent>),
    /// The one tunnel key this device goes to the home's link by, in the place
    /// of the one it said before and of no other device's. Without this a device
    /// that said hello another way could not come by the link: nobody knocks
    /// there whose key the home does not know. It is answered `Listed`.
    Tunnel(PeerKey),
    /// The device has the home's `Ways` of this time, and goes by them. It says so
    /// of none that it passes over.
    HasWays(u64),
}

/// How a device stands with the home.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Standing {
    pub client_id: Id,
    pub athanor: Id,
    /// When the certificate it stands under expires.
    pub expires_at: u64,
}

/// A stream the home lets a device follow.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StreamGrant {
    pub grant_id: Id,
    pub stream: StreamName,
    pub subject: Option<String>,
    /// The fields of each fact the device is shown.
    pub projection: Vec<String>,
    pub expires_at: u64,
}

/// How far ahead of a device's clock the time of its home's `Ways` may be.
const AHEAD_MS: u64 = 24 * 60 * 60 * 1_000;

const fn is_taken(at: u64, now: u64) -> bool {
    at <= now.saturating_add(AHEAD_MS)
}

/// How a home is reached from anywhere, as it tells the devices it lets in.
///
/// It says where to look, and nothing of who is there: a way is the home's once
/// whoever is there has shown it (`whose`), by the one key the device knows the
/// home by. A device goes to another way once it has lost the one it uses, and no
/// sooner for being told of one.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Ways {
    /// When any of this last changed (`next_at`).
    pub at: u64,
    /// Where a browser opens it too, the one to take first at the front.
    pub addresses: Vec<Home>,
    /// Its link, where that is on.
    pub link: Option<PlainLink>,
}

impl Ways {
    /// The time a home gives a change it makes at `now`, `last` being the one it
    /// gave before: later than that, though its clock was put back. One from so
    /// far ahead that no device took it counts for nothing. That a home was
    /// restored is a change.
    pub fn next_at(last: Option<u64>, now: u64) -> u64 {
        let taken = last.filter(|last| is_taken(*last, now));
        taken.map_or(now, |last| now.max(last.saturating_add(1)))
    }

    /// Whether a device that knows the home by `key` takes these for its, `had`
    /// being the ones it has: later ones, or the very same again. Older ones are
    /// of a home that was put back, ones from far ahead would silence every later
    /// word, and a link that names another key leads to another home.
    pub fn is_news(&self, key: &HomeKey, had: Option<&Self>, now: u64) -> bool {
        let is_its = self.link.as_ref().is_none_or(|link| link.home_key() == key);
        let is_later = had.is_none_or(|had| self.at > had.at || self == had);
        is_its && is_later && self.is_taken(now)
    }

    /// Whether a device takes them at `now`, as far as their time goes. A home
    /// whose own are none by its clock, which was ahead as it told them, tells
    /// them anew.
    pub const fn is_taken(&self, now: u64) -> bool {
        is_taken(self.at, now)
    }

    /// The addresses a device goes to, `first` being where its person added the
    /// home: one in a private network only where that was one.
    pub fn open_to(&self, first: &Home) -> impl Iterator<Item = &Home> {
        let is_private = leads(first.host()) == Leads::Private;
        let goes = move |it: &&Home| is_private || leads(it.host()) != Leads::Private;
        self.addresses.iter().filter(goes)
    }

    fn read(fields: Fields<'_>) -> Result<Self, Invalid> {
        let abroad = |value: &Value| {
            let address = home(value)?;
            let is_way = address.as_str().starts_with("https://");
            (is_way && leads(address.host()) != Leads::Nowhere).then_some(address)
        };
        Ok(Self {
            at: fields.need("at", time)?,
            addresses: fields.need("addresses", |value| {
                let given = value.as_list().filter(|all| all.len() <= MAX_ADDRESSES)?;
                let all: Vec<Home> = given.iter().map(abroad).collect::<Option<_>>()?;
                let mut each = all.iter().enumerate();
                let once = each.all(|(at, it)| !all[..at].contains(it));
                once.then_some(all)
            })?,
            link: fields.may("link", |value| PlainLink::parse(value.as_text()?).ok())?,
        })
    }

    fn members(&self) -> Members {
        let addresses = self.addresses.iter().map(|it| it.as_str().into());
        let own = [
            ("at", number(self.at)),
            ("addresses", Value::List(addresses.collect())),
        ];
        let mut members = message("ways", own);
        if let Some(link) = &self.link {
            members.insert("link".to_owned(), link.as_str().into());
        }
        members
    }
}

/// A message a home sends.
#[derive(Debug, Clone, PartialEq)]
pub enum FromHome {
    SignInRequest(Box<Request>),
    /// What the device's person signs to let it in. The device has them asked
    /// once it has held it to what it knows: the address it went to, its own key
    /// and the attempt it named.
    LetInRequest(Box<Request>),
    Admitted {
        client_id: Id,
        certificate: Box<Certificate>,
        standing: Standing,
        /// The key that the home is known by, at every address and for life
        /// (`whose`). Where the device knew one already, it is that.
        home_key: HomeKey,
    },
    /// Whether the tunnel key the device said last is listed as its own. One that
    /// is another device's is not, and stays that one's: the device draws itself
    /// another and says that.
    Listed(bool),
    /// The device proved its key and is not let in: a passkey of whoever's it is
    /// lets it in, there (`FromDevice::LetIn`). The message is what it shows them
    /// meanwhile: why it is not in, and what lets it in.
    Waits(String),
    /// Why a hello or its answer let nobody in. The channel closes on it.
    Refused {
        class: Class,
        message: String,
    },
    Challenge(Box<Challenge>),
    Standing(Standing),
    /// A renewed certificate.
    Certificate(Box<Certificate>),
    /// What an intent came to.
    Answer {
        id: Id,
        outcome: Result<Value, Members>,
    },
    Stream(Box<StreamGrant>),
    /// One fact of a granted stream.
    Event {
        grant_id: Id,
        payload: Members,
    },
    /// The device is let in no more, or one grant of its is over.
    Revoke {
        client_id: Id,
        grant_id: Option<Id>,
    },
    Ways(Ways),
}

/// The members of a message of one of `own` types, and which it is.
fn opened<'a>(
    value: &'a Value,
    own: &[&'static str],
    others: &[&'static str],
) -> Result<(&'static str, Fields<'a>), Unread> {
    let fields = Fields::of(value, "message")?;
    fields.protocol(PROTOCOL)?;
    let named = fields.get("type").ok_or(Invalid::MissingField("type"))?;
    let named = named.as_text().unwrap_or_default();
    let of = |types: &[&'static str]| types.iter().copied().find(|kind| *kind == named);
    match (of(own), of(others)) {
        (Some(kind), _) => Ok((kind, fields)),
        (None, Some(kind)) => Err(Unread::WrongSender(kind)),
        (None, None) => Err(Unread::UnknownType(named.to_owned())),
    }
}

/// Holds a message to the fields of its type.
fn holds(
    fields: Fields<'_>,
    required: &[&'static str],
    optional: &[&'static str],
) -> Result<(), Invalid> {
    fields.only(&[&["protocol", "type"], required].concat(), optional)
}

fn message<const N: usize>(kind: &str, own: [(&str, Value); N]) -> Members {
    let common = [("protocol", PROTOCOL.into()), ("type", kind.into())];
    common
        .into_iter()
        .chain(own)
        .map(|(name, value)| (name.to_owned(), value))
        .collect()
}

fn certificate(value: &Value) -> Option<Box<Certificate>> {
    Certificate::read(value).ok().map(Box::new)
}

fn members(value: &Value) -> Option<Members> {
    value.as_object().cloned()
}

/// Up to `MAX_NAMES` texts, each once.
fn names(value: &Value, read: impl Fn(&Value) -> Option<String>) -> Option<Vec<String>> {
    let given = value.as_list().filter(|list| list.len() <= MAX_NAMES)?;
    let names: Vec<String> = given.iter().map(read).collect::<Option<_>>()?;
    let once = names
        .iter()
        .enumerate()
        .all(|(at, name)| !names[..at].contains(name));
    once.then_some(names)
}

fn listed(names: &[String]) -> Value {
    Value::List(names.iter().map(|name| name.as_str().into()).collect())
}

fn capability(value: &Value) -> Option<String> {
    let name = value.as_text()?;
    let held = name.starts_with(|c: char| c.is_ascii_lowercase())
        && name.len() <= MAX_CAPABILITY_BYTES
        && name
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_');
    held.then(|| name.to_owned())
}

/// The one thing a stream is followed of, which is never a pattern.
fn subject(value: &Value) -> Option<String> {
    let subject = value.as_text()?;
    let held = subject.starts_with(|c: char| c.is_ascii_alphanumeric())
        && subject.len() <= MAX_SUBJECT_BYTES
        && subject
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"_.:@-".contains(&b));
    held.then(|| subject.to_owned())
}

fn class(value: &Value) -> Option<Class> {
    serde_json::from_value(value.as_text()?.into()).ok()
}

impl FromDevice {
    /// The first message of a channel, or what the home closes it with. How far its
    /// sender reads is looked at before all else that it says: an older release says
    /// other things by the same names. Told that it says them wrong it comes again and
    /// again; told that it is too old it tells its person.
    pub fn opens(value: &Value) -> Result<Self, Close> {
        let (kind, fields) =
            opened(value, &DEVICE_TYPES, &HOME_TYPES).map_err(|_| Close::Malformed)?;
        let says = matches!(kind, "hello" | "connect" | "renew");
        let theirs = fields.get("reads").and_then(reads).filter(|_| says);
        if theirs.is_some_and(|theirs| spoken(theirs).is_err()) {
            return Err(Close::TooOld);
        }
        Self::read(value).map_err(|_| Close::Malformed)
    }

    /// The message a device sent.
    pub fn read(value: &Value) -> Result<Self, Unread> {
        let (kind, fields) = opened(value, &DEVICE_TYPES, &HOME_TYPES)?;
        Ok(match kind {
            "capabilities" => {
                holds(fields, &["capabilities"], &[])?;
                Self::Capabilities(fields.need("capabilities", |value| names(value, capability))?)
            }
            "connect" => {
                holds(fields, &["client_id", "certificate", "reads"], &[])?;
                Self::Connect {
                    client_id: fields.need("client_id", id)?,
                    certificate: fields.need("certificate", certificate)?,
                    reads: fields.need("reads", reads)?,
                }
            }
            "has_ways" => {
                holds(fields, &["at"], &[])?;
                Self::HasWays(fields.need("at", time)?)
            }
            "hello" => {
                let own = ["key", "holder_kind", "display_name", "reads"];
                holds(fields, &own, &["admission"])?;
                Self::Hello(Box::new(Hello {
                    key: fields.need("key", bytes)?,
                    holder: fields.need("holder_kind", Holder::read)?,
                    display_name: fields.need("display_name", |value| {
                        let name = value.as_text().filter(|name| is_name(name))?;
                        Some(name.to_owned())
                    })?,
                    admission: fields.may("admission", Admission::read)?,
                    reads: fields.need("reads", reads)?,
                }))
            }
            "intent" => {
                let is_continuous = |name: &&str| fields.get(name).is_some();
                if CONTINUOUS_FIELDS.iter().any(is_continuous) {
                    return Err(Unread::ContinuousPayload);
                }
                holds(fields, &["id", "operation", "args"], &["confirmation_id"])?;
                let id_of = fields.need("id", id)?;
                let operation =
                    fields.need("operation", |value| OpName::parse(value.as_text()?))?;
                let args = fields.need("args", Value::as_object)?;
                if fields.get("args").map_or(0, |args| json::write(args).len()) > MAX_ARGS_BYTES {
                    return Err(Invalid::TooLarge.into());
                }
                Self::Intent(Box::new(Intent {
                    id: id_of,
                    operation,
                    args: args.clone(),
                    confirmation: fields.may("confirmation_id", id)?,
                }))
            }
            "let_in" => {
                holds(fields, &["attempt"], &[])?;
                Self::LetIn {
                    attempt: fields.need("attempt", bytes)?,
                }
            }
            "let_in_answer" => {
                holds(fields, &["answer"], &[])?;
                Self::LetInAnswer(fields.need("answer", |value| {
                    PasskeyAnswer::read(value).ok().map(Box::new)
                })?)
            }
            "proof" => {
                holds(fields, &["proof"], &[])?;
                Self::Proof(fields.need("proof", |value| Proof::read(value).ok().map(Box::new))?)
            }
            "renew" => {
                holds(fields, &["client_id", "reads"], &["certificate"])?;
                Self::Renew {
                    client_id: fields.need("client_id", id)?,
                    certificate: fields.may("certificate", certificate)?,
                    reads: fields.need("reads", reads)?,
                }
            }
            "tunnel" => {
                holds(fields, &["key"], &[])?;
                Self::Tunnel(fields.need("key", |value| PeerKey::parse(value.as_text()?))?)
            }
            _ => {
                holds(fields, &["answer"], &[])?;
                Self::SignInAnswer(fields.need("answer", |value| {
                    DeviceAnswer::read(value).ok().map(Box::new)
                })?)
            }
        })
    }

    /// The type, as the wire names it.
    pub const fn kind(&self) -> &'static str {
        match self {
            Self::Hello(_) => "hello",
            Self::SignInAnswer(_) => "sign_in_answer",
            Self::LetIn { .. } => "let_in",
            Self::LetInAnswer(_) => "let_in_answer",
            Self::Connect { .. } => "connect",
            Self::Renew { .. } => "renew",
            Self::Proof(_) => "proof",
            Self::Capabilities(_) => "capabilities",
            Self::Intent(_) => "intent",
            Self::Tunnel(_) => "tunnel",
            Self::HasWays(_) => "has_ways",
        }
    }

    pub fn to_json(&self, reveal: Reveal<'_>) -> Value {
        let kind = self.kind();
        Value::Object(match self {
            Self::Hello(hello) => {
                let mut members = message(
                    kind,
                    [
                        ("key", encoded(&hello.key)),
                        ("holder_kind", hello.holder.name().into()),
                        ("display_name", hello.display_name.as_str().into()),
                        ("reads", number(hello.reads)),
                    ],
                );
                if let Some(admission) = &hello.admission {
                    members.insert("admission".to_owned(), admission.to_json(reveal));
                }
                members
            }
            Self::SignInAnswer(answer) => message(kind, [("answer", answer.to_json())]),
            Self::LetIn { attempt } => message(kind, [("attempt", encoded(attempt))]),
            Self::LetInAnswer(answer) => message(kind, [("answer", answer.to_json())]),
            Self::Tunnel(key) => message(kind, [("key", text(key))]),
            Self::HasWays(at) => message(kind, [("at", number(*at))]),
            Self::Connect {
                client_id,
                certificate,
                reads,
            } => message(
                kind,
                [
                    ("client_id", text(client_id)),
                    ("certificate", certificate.to_json()),
                    ("reads", number(*reads)),
                ],
            ),
            Self::Renew {
                client_id,
                certificate,
                reads,
            } => {
                let own = [("client_id", text(client_id)), ("reads", number(*reads))];
                let mut members = message(kind, own);
                if let Some(certificate) = certificate {
                    members.insert("certificate".to_owned(), certificate.to_json());
                }
                members
            }
            Self::Proof(proof) => message(kind, [("proof", proof.to_json())]),
            Self::Capabilities(names) => message(kind, [("capabilities", listed(names))]),
            Self::Intent(intent) => {
                let mut members = message(
                    kind,
                    [
                        ("id", text(&intent.id)),
                        ("operation", text(&intent.operation)),
                        ("args", Value::Object(intent.args.clone())),
                    ],
                );
                if let Some(confirmation) = &intent.confirmation {
                    members.insert("confirmation_id".to_owned(), text(confirmation));
                }
                members
            }
        })
    }
}

impl Standing {
    const FIELDS: [&str; 3] = ["client_id", "athanor", "expires_at"];

    /// The standing among `fields`, which hold nothing they may not.
    fn of(fields: Fields<'_>) -> Result<Self, Invalid> {
        Ok(Self {
            client_id: fields.need("client_id", id)?,
            athanor: fields.need("athanor", id)?,
            expires_at: fields.need("expires_at", time)?,
        })
    }

    fn read(value: &Value) -> Option<Self> {
        let fields = Fields::of(value, "standing").ok()?;
        fields.only(&Self::FIELDS, &[]).ok()?;
        Self::of(fields).ok()
    }

    fn members(&self) -> [(&'static str, Value); 3] {
        [
            ("client_id", text(&self.client_id)),
            ("athanor", text(&self.athanor)),
            ("expires_at", number(self.expires_at)),
        ]
    }
}

/// A refusal's class and its sentence, and nothing else of it.
fn refusal(value: &Value) -> Option<(Class, String)> {
    let fields = Fields::of(value, "error").ok()?;
    fields.only(&["class", "message"], &[]).ok()?;
    let message = fields.get("message")?.as_text()?;
    (!message.is_empty()).then_some((class(fields.get("class")?)?, message.to_owned()))
}

impl FromHome {
    /// The message a home sent.
    pub fn read(value: &Value) -> Result<Self, Unread> {
        let (kind, fields) = opened(value, &HOME_TYPES, &DEVICE_TYPES)?;
        Ok(match kind {
            "admitted" => {
                let own = ["client_id", "certificate", "standing", "home_key"];
                holds(fields, &own, &[])?;
                Self::Admitted {
                    client_id: fields.need("client_id", id)?,
                    certificate: fields.need("certificate", certificate)?,
                    standing: fields.need("standing", Standing::read)?,
                    home_key: fields.need("home_key", |value| HomeKey::parse(value.as_text()?))?,
                }
            }
            "answer" => {
                holds(fields, &["id"], &["result", "error"])?;
                let id = fields.need("id", id)?;
                let error = fields.may("error", members)?;
                let outcome = match (fields.get("result"), error) {
                    (Some(result), None) => Ok(result.clone()),
                    (None, Some(error)) => Err(error),
                    _ => return Err(invalid("result").into()),
                };
                Self::Answer { id, outcome }
            }
            "certificate" => {
                holds(fields, &["certificate"], &[])?;
                Self::Certificate(fields.need("certificate", certificate)?)
            }
            "challenge" => {
                holds(fields, &["challenge"], &[])?;
                Self::Challenge(fields.need("challenge", |value| {
                    Challenge::read(value).ok().map(Box::new)
                })?)
            }
            "event" => {
                holds(fields, &["grant_id", "payload"], &[])?;
                Self::Event {
                    grant_id: fields.need("grant_id", id)?,
                    payload: fields.need("payload", members)?,
                }
            }
            "grant" => {
                let own = ["grant_id", "stream", "projection", "expires_at"];
                holds(fields, &own, &["subject"])?;
                let stream = |value: &Value| StreamName::parse(value.as_text()?);
                let projected = |value: &Value| line(value, MAX_PROJECTED_BYTES);
                Self::Stream(Box::new(StreamGrant {
                    grant_id: fields.need("grant_id", id)?,
                    stream: fields.need("stream", stream)?,
                    projection: fields.need("projection", |value| names(value, projected))?,
                    expires_at: fields.need("expires_at", time)?,
                    subject: fields.may("subject", subject)?,
                }))
            }
            "let_in_request" => {
                holds(fields, &["request"], &[])?;
                let of_one = |value: &Value| {
                    let request = Request::read(value).ok();
                    request.filter(|it| matches!(it.purpose, Purpose::LetIn { .. }))
                };
                Self::LetInRequest(Box::new(fields.need("request", of_one)?))
            }
            "listed" => {
                holds(fields, &["is"], &[])?;
                Self::Listed(fields.need("is", Value::as_bool)?)
            }
            "refused" => {
                holds(fields, &["error"], &[])?;
                let (class, message) = fields.need("error", refusal)?;
                Self::Refused { class, message }
            }
            "revoke" => {
                holds(fields, &["client_id"], &["grant_id"])?;
                Self::Revoke {
                    client_id: fields.need("client_id", id)?,
                    grant_id: fields.may("grant_id", id)?,
                }
            }
            "sign_in_request" => {
                holds(fields, &["request"], &[])?;
                let of_one = |value: &Value| {
                    let request = Request::read(value).ok();
                    request.filter(|it| it.purpose == Purpose::SignIn)
                };
                Self::SignInRequest(Box::new(fields.need("request", of_one)?))
            }
            "waits" => {
                holds(fields, &["message"], &[])?;
                let said = fields.need("message", Value::as_text)?;
                if said.is_empty() {
                    return Err(invalid("message").into());
                }
                Self::Waits(said.to_owned())
            }
            "ways" => {
                holds(fields, &["at", "addresses"], &["link"])?;
                Self::Ways(Ways::read(fields)?)
            }
            _ => {
                holds(fields, &Standing::FIELDS, &[])?;
                Self::Standing(Standing::of(fields)?)
            }
        })
    }

    /// The type, as the wire names it.
    pub const fn kind(&self) -> &'static str {
        match self {
            Self::SignInRequest(_) => "sign_in_request",
            Self::LetInRequest(_) => "let_in_request",
            Self::Admitted { .. } => "admitted",
            Self::Waits(_) => "waits",
            Self::Refused { .. } => "refused",
            Self::Challenge(_) => "challenge",
            Self::Standing(_) => "standing",
            Self::Certificate(_) => "certificate",
            Self::Answer { .. } => "answer",
            Self::Stream(_) => "grant",
            Self::Event { .. } => "event",
            Self::Revoke { .. } => "revoke",
            Self::Ways(_) => "ways",
            Self::Listed(_) => "listed",
        }
    }

    pub fn to_json(&self) -> Value {
        let kind = self.kind();
        Value::Object(match self {
            Self::SignInRequest(request) | Self::LetInRequest(request) => {
                message(kind, [("request", request.to_json())])
            }
            Self::Admitted {
                client_id,
                certificate,
                standing,
                home_key,
            } => message(
                kind,
                [
                    ("client_id", text(client_id)),
                    ("certificate", certificate.to_json()),
                    ("standing", object(standing.members())),
                    ("home_key", text(home_key)),
                ],
            ),
            Self::Listed(is) => message(kind, [("is", Value::Bool(*is))]),
            Self::Waits(said) => message(kind, [("message", said.as_str().into())]),
            Self::Refused {
                class,
                message: why,
            } => {
                let class = serde_json::to_value(class).unwrap_or_default();
                let class = class.as_str().unwrap_or_default();
                let error = object([("class", class.into()), ("message", why.as_str().into())]);
                message(kind, [("error", error)])
            }
            Self::Challenge(challenge) => message(kind, [("challenge", challenge.to_json())]),
            Self::Standing(standing) => message(kind, standing.members()),
            Self::Certificate(certificate) => {
                message(kind, [("certificate", certificate.to_json())])
            }
            Self::Answer { id, outcome } => {
                let (name, value) = match outcome {
                    Ok(result) => ("result", result.clone()),
                    Err(error) => ("error", Value::Object(error.clone())),
                };
                message(kind, [("id", text(id)), (name, value)])
            }
            Self::Stream(grant) => {
                let mut members = message(
                    kind,
                    [
                        ("grant_id", text(&grant.grant_id)),
                        ("stream", text(&grant.stream)),
                        ("projection", listed(&grant.projection)),
                        ("expires_at", number(grant.expires_at)),
                    ],
                );
                if let Some(subject) = &grant.subject {
                    members.insert("subject".to_owned(), subject.as_str().into());
                }
                members
            }
            Self::Ways(ways) => ways.members(),
            Self::Event { grant_id, payload } => message(
                kind,
                [
                    ("grant_id", text(grant_id)),
                    ("payload", Value::Object(payload.clone())),
                ],
            ),
            Self::Revoke {
                client_id,
                grant_id,
            } => {
                let mut members = message(kind, [("client_id", text(client_id))]);
                if let Some(grant_id) = grant_id {
                    members.insert("grant_id".to_owned(), text(grant_id));
                }
                members
            }
        })
    }
}
