// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What an operation and a stream declare. The types themselves are
//! generated into their owning crates from `contracts/catalog/`; these are
//! the traits they implement and the declaration the Gate reads.

use std::any::TypeId;
use std::borrow::Cow;
use std::collections::BTreeMap;
use std::fmt;

use serde::de::{DeserializeOwned, MapAccess, Visitor};
use serde::{Deserialize, Deserializer, Serialize};
use serde_json::value::RawValue;

use crate::id::ThreadRef;
use crate::json::Document;

/// The most bytes a catalog name spans.
pub const MAX_NAME_BYTES: usize = 64;

/// `family.action`, both lowercase words of letters, digits and `_`.
fn is_name(text: &str) -> bool {
    let word = |part: &str| {
        part.as_bytes().first().is_some_and(u8::is_ascii_lowercase)
            && part
                .bytes()
                .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_')
    };
    text.len() <= MAX_NAME_BYTES
        && text
            .split_once('.')
            .is_some_and(|(family, action)| word(family) && word(action))
}

macro_rules! names {
    ($($(#[$doc:meta])* $name:ident;)+) => {$(
        $(#[$doc])*
        #[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
        pub struct $name(Cow<'static, str>);

        impl $name {
            /// A name the catalog declares, from generated code.
            pub const fn declared(name: &'static str) -> Self {
                Self(Cow::Borrowed(name))
            }

            /// The name a caller sent, or none when it is no catalog name.
            /// That the catalog declares it is another question.
            pub fn parse(text: &str) -> Option<Self> {
                is_name(text).then(|| Self(Cow::Owned(text.to_owned())))
            }

            pub fn as_str(&self) -> &str {
                &self.0
            }
        }

        impl fmt::Display for $name {
            fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str(&self.0)
            }
        }
    )+};
}

names! {
    /// An operation's name: `message.send`.
    OpName;
    /// A stream's name: `thread.events`.
    StreamName;
}

/// The most bytes an idempotency key spans.
pub const MAX_IDEMPOTENCY_KEY_BYTES: usize = 128;

/// The key a caller gives one call: the same call made twice under it is
/// done once. It is 1 to `MAX_IDEMPOTENCY_KEY_BYTES` of ASCII's visible
/// characters, whichever surface it came by, and is kept with the call.
#[derive(Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct IdempotencyKey(Box<str>);

impl IdempotencyKey {
    /// The key `text` is, or none when it can be no key.
    pub fn parse(text: &str) -> Option<Self> {
        let sized = (1..=MAX_IDEMPOTENCY_KEY_BYTES).contains(&text.len());
        (sized && text.bytes().all(|b| b.is_ascii_graphic())).then(|| Self(text.into()))
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

/// Its size and never its text, which is the caller's to choose.
impl fmt::Debug for IdempotencyKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "an idempotency key of {} bytes", self.0.len())
    }
}

impl<'de> Deserialize<'de> for IdempotencyKey {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let text = String::deserialize(deserializer)?;
        Self::parse(&text).ok_or_else(|| serde::de::Error::custom("not an idempotency key"))
    }
}

/// Where a call comes from.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Plane {
    /// A person's session or device, or a chat of theirs.
    External,
    /// An open attempt of a run.
    Run,
    /// An open step of an Aqua turn.
    Turn,
}

/// What an operation does to the world.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Effect {
    Read,
    Write,
    Execute,
    Destructive,
    External,
}

/// Who may call.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum CallerClass {
    Anonymous,
    /// A person who is present: a session or a device.
    Person,
    /// A chat, by the bridge that carries it or by its token.
    Channel,
    /// A person or a chat.
    Any,
}

/// What the person of a turn is asked before their Aqua does something for
/// them.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum TurnCard {
    /// Nothing.
    None,
    /// A card, which they allow once or, within what it says, for good.
    Scoped,
    /// A card each time: none of these is allowed for good.
    OnceOnly,
}

/// Whose rows a call reaches.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ScopeClass {
    /// The caller's own athanor.
    Athanor,
    /// A shared thread the caller sits in.
    Shared,
    /// The caller's own thread or one they sit in, as the call names.
    Thread,
    /// The home, for an administrator.
    Home,
    None,
}

/// What a caller may do when an answer is lost.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Replay {
    /// Ask again.
    Safe,
    /// Ask again under the same idempotency key.
    Keyed,
    Never,
}

/// Whether an operation only takes authority away, and so stays admitted
/// while storage is depleted.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Reduces {
    No,
    Yes,
    /// `system.settle` alone: the card and its verdict decide.
    ByCard,
    /// Its arguments decide: one call of it only takes authority away, and
    /// another gives some. A home whose storage is depleted takes the first
    /// and refuses the second, before either is written down.
    ByArguments,
}

/// A row of the confirmation table: why a change needs its person's
/// signature. No home turns a row off.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum Fresh {
    /// Pairing a chat, or making the token one calls with.
    ChannelPairing,
    /// Entering, replacing or authorizing a credential.
    CredentialEntry,
    /// Making a webhook, which acts with nobody there.
    CredentialIssuance,
    /// Sharing something, or changing who it is shared with.
    CredentialSharing,
    /// Erasing an archived athanor, or what it keeps on disk.
    DiskRemoval,
    /// Removing a device.
    PairingRevocation,
    /// Making a person an administrator of the home.
    PlatformAdminMarking,
    /// Adding or changing a program or an outside tool server.
    ProgramDefinition,
    /// Making a version public in a registry, for good.
    Publication,
    /// Letting a standing answer cover any caller.
    QuestionAlwaysAny,
    /// Choosing a registry that was not there before.
    RegistryChoice,
    /// Giving back what a declared restore suspended.
    RestoreReenable,
    /// Signing out another place of one's own.
    SessionRevocation,
}

impl Fresh {
    /// Every row, in the order of their words.
    pub const ALL: [Self; 13] = [
        Self::ChannelPairing,
        Self::CredentialEntry,
        Self::CredentialIssuance,
        Self::CredentialSharing,
        Self::DiskRemoval,
        Self::PairingRevocation,
        Self::PlatformAdminMarking,
        Self::ProgramDefinition,
        Self::Publication,
        Self::QuestionAlwaysAny,
        Self::RegistryChoice,
        Self::RestoreReenable,
        Self::SessionRevocation,
    ];

    /// The word a catalog file and a signed record name the row by.
    pub const fn word(self) -> &'static str {
        match self {
            Self::ChannelPairing => "channel_pairing",
            Self::CredentialEntry => "credential_entry",
            Self::CredentialIssuance => "credential_issuance",
            Self::CredentialSharing => "credential_sharing",
            Self::DiskRemoval => "disk_removal",
            Self::PairingRevocation => "pairing_revocation",
            Self::PlatformAdminMarking => "platform_admin_marking",
            Self::ProgramDefinition => "program_definition",
            Self::Publication => "publication",
            Self::QuestionAlwaysAny => "question_always_any",
            Self::RegistryChoice => "registry_choice",
            Self::RestoreReenable => "restore_reenable",
            Self::SessionRevocation => "session_revocation",
        }
    }

    /// The row of that word, or none.
    pub fn of(word: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|row| row.word() == word)
    }
}

/// The argument that names what a call acts on.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct Resource {
    pub arg: &'static str,
    pub kind: &'static str,
}

/// The order a stream's items are sent in, beside other streams'.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum Lane {
    System,
    Interactive,
    Bulk,
}

/// What a stream carries.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum StreamKind {
    /// Facts in order, none dropped.
    Journal,
    /// Pieces of a value whose whole is a row, dropped under pressure.
    Delta,
    /// Raw bytes, dropped under pressure.
    Bytes,
    /// How things stand, read from their rows: all of it first, and what
    /// moves after that (`Projected`). Nothing of it is kept to be sent
    /// again.
    Projection,
}

/// What whoever reads a projection is sent. Every item of a picture comes
/// before the snapshot that says it is whole.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", deny_unknown_fields)]
pub enum Projected<T> {
    /// One thing as it stands now, in the place of what was said of it
    /// before. `refresh` is of one that belongs to a picture.
    Item { refresh: bool, data: T },
    /// The picture is whole: how things stood at `at`, in milliseconds.
    Snapshot { at: u64, revision: u64 },
    /// Whatever was said is not how things stand: another picture follows.
    Resync {},
}

/// Which of a home's two doors for a call take an operation. It says nothing
/// of who may call it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Door {
    /// A socket's `call`, and HTTP's.
    Sync,
    /// HTTP's alone. Its answers never stand in a socket's first lane, where
    /// a card would wait behind them.
    Http,
}

/// An operation as its catalog file declares it.
#[derive(Debug)]
pub struct OpDecl {
    pub name: OpName,
    pub owner: &'static str,
    pub effect: Effect,
    pub planes: &'static [Plane],
    /// What a turn's person is asked first. None for what no turn calls.
    pub turn_card: Option<TurnCard>,
    pub caller: CallerClass,
    pub scope: ScopeClass,
    pub kernel_only: bool,
    pub door: Door,
    pub fresh: Option<Fresh>,
    pub replay: Replay,
    pub reduces_authority: Reduces,
    /// It deletes what its person keeps and takes no authority away: a home
    /// whose disk is nearly full takes it all the same.
    pub gives_room: bool,
    pub recorded: bool,
    pub resource: Option<Resource>,
    /// What each argument a person is shown is called to them, by its name.
    /// One that is not here is shown to nobody.
    pub labels: &'static [(&'static str, &'static str)],
    /// The path of each of those, or of what one holds, that is one of a few
    /// values, with what a person is shown for each.
    pub worded: &'static [(&'static str, &'static [(&'static str, &'static str)])],
    /// The path of each of those, or of what one holds, that is shown as JSON
    /// writes it: a document, which is whatever its caller made of it, and a
    /// text that may be empty, where that means something.
    pub as_written: &'static [&'static str],
    /// What a person is shown only by whether an argument came: the name it is
    /// said under, the argument, and what it is called to them. Of one too
    /// long to read, where that it is there is what they agree to.
    pub whether: &'static [(&'static str, &'static str, &'static str)],
    /// What it does, in the words of its catalog file: what a turn's brain is
    /// told of it.
    pub summary: &'static str,
    /// What it takes, as a JSON Schema that names no other: what a turn's
    /// brain is told of its arguments. None for what no turn calls.
    pub args_schema: Option<&'static str>,
    /// What a person is told the operation is, on a card and beside one,
    /// and what it means for them.
    pub title: &'static str,
    pub sentence: Option<&'static str>,
}

/// A stream as its catalog file declares it.
#[derive(Debug)]
pub struct StreamDecl {
    pub name: StreamName,
    pub owner: &'static str,
    pub lane: Lane,
    pub kind: StreamKind,
    /// How many items back a cursor may resume from.
    pub replay_items: u32,
    pub planes: &'static [Plane],
    pub caller: CallerClass,
    pub scope: ScopeClass,
    pub kernel_only: bool,
}

/// A value outside the bounds its schema declares.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct OutOfBounds {
    /// The argument it is, or is somewhere in, as the schema names it.
    pub argument: &'static str,
    /// The member it is, which is the argument itself or one inside of it.
    pub field: &'static str,
    /// Whether it is only something in the argument: one of its items, or a
    /// member of what it holds.
    pub is_inside: bool,
    pub rule: Bound,
}

impl OutOfBounds {
    const fn of(field: &'static str, rule: Bound) -> Self {
        Self {
            argument: field,
            field,
            is_inside: false,
            rule,
        }
    }
}

/// Which bound a value is outside, and what the bound is.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Bound {
    /// It has this many at least.
    Least(Measure, i128),
    /// It has this many at most.
    Most(Measure, i128),
    /// A document that is no object.
    NotObject,
    /// A text with a character that no bytes are written in.
    NotBase64url,
    /// Neither visible message text nor an attachment.
    MessageEmpty,
}

/// What of a value is bounded.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Measure {
    Characters,
    Items,
    Bytes,
    /// The number itself.
    Number,
}

/// Arguments that check themselves against every bound of their schema,
/// once `serde` has read their shape. One that is a type of Prima's is held
/// to the schema's length as well as to that type's grammar.
pub trait Bounded {
    fn check(&self) -> Result<(), OutOfBounds>;
}

/// The bounds of a text that is one of Prima's types, by the text it is
/// written as.
pub fn check_written(
    field: &'static str,
    value: &impl fmt::Display,
    min: usize,
    max: usize,
) -> Result<(), OutOfBounds> {
    check_text(field, &value.to_string(), min, max)
}

/// The bounds of what is inside of `argument`.
pub fn check_within(argument: &'static str, held: &impl Bounded) -> Result<(), OutOfBounds> {
    held.check().map_err(|out| OutOfBounds {
        argument,
        is_inside: true,
        ..out
    })
}

/// The bounds that `check` holds each item of `argument` to.
pub fn check_each<T>(
    argument: &'static str,
    items: &[T],
    check: impl Fn(&T) -> Result<(), OutOfBounds>,
) -> Result<(), OutOfBounds> {
    items.iter().try_for_each(|item| {
        check(item).map_err(|out| OutOfBounds {
            argument,
            is_inside: true,
            ..out
        })
    })
}

/// Why the arguments of a call are none of its operation's. An argument is
/// said by its name in the schema, and never by a name that has none there,
/// which is its caller's own text.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Misread {
    /// They are no object, or have an argument there is none of.
    Malformed,
    /// This argument has to be there.
    Missing(String),
    /// This argument is not of the kind it has to be, or something in it.
    Unreadable(String),
    OutOfBounds(OutOfBounds),
}

/// The arguments `text` spells, as JSON, held to every bound of their
/// schema.
pub fn read<A: DeserializeOwned + Bounded>(text: &str) -> Result<A, Misread> {
    let args: A = serde_json::from_str(text).map_err(|why| misread(text, &why))?;
    args.check().map_err(Misread::OutOfBounds)?;
    Ok(args)
}

/// The members of an object as they stand in a text, in order.
struct Members<'t>(Vec<(String, &'t RawValue)>);

impl<'de> Deserialize<'de> for Members<'de> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct Reads;
        impl<'de> Visitor<'de> for Reads {
            type Value = Members<'de>;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("an object")
            }

            fn visit_map<M: MapAccess<'de>>(self, mut map: M) -> Result<Self::Value, M::Error> {
                let mut members = Vec::new();
                while let Some(member) = map.next_entry()? {
                    members.push(member);
                }
                Ok(Members(members))
            }
        }
        deserializer.deserialize_map(Reads)
    }
}

/// Which argument of `text` was not read, by where in it `why` was found.
fn misread(text: &str, why: &serde_json::Error) -> Misread {
    let Ok(Members(members)) = serde_json::from_str(text) else {
        return Misread::Malformed;
    };
    let lines = text.split_inclusive('\n').map(str::len);
    let before: usize = lines.take(why.line().saturating_sub(1)).sum();
    let found = before + why.column();
    // Each value is a piece of the text. What is of another kind is found
    // where it begins, before any of it is read.
    let begins = |value: &RawValue| value.get().as_ptr().addr() - text.as_ptr().addr();
    let is_in = |value: &RawValue| {
        let begins = begins(value);
        begins <= found && found <= begins + value.get().len()
    };
    if let Some((name, _)) = members.iter().find(|(_, value)| is_in(value)) {
        return Misread::Unreadable(name.clone());
    }
    // It is of the object itself.
    let said = why.to_string();
    let missing = said.strip_prefix("missing field `");
    if let Some((name, _)) = missing.and_then(|rest| rest.split_once('`')) {
        return Misread::Missing(name.to_owned());
    }
    if said.starts_with("unknown field") || said.starts_with("duplicate field") {
        return Misread::Malformed;
    }
    // What was read whole and found wrong after is said as the object ends.
    let last = members.iter().rfind(|(_, value)| begins(value) < found);
    last.map_or(Misread::Malformed, |(name, _)| {
        Misread::Unreadable(name.clone())
    })
}

/// Characters, as JSON Schema counts a string's length.
pub fn check_text(
    field: &'static str,
    text: &str,
    min: usize,
    max: usize,
) -> Result<(), OutOfBounds> {
    check(
        field,
        Measure::Characters,
        count(text.chars().count()),
        (count(min), count(max)),
    )
}

/// The bounds of a text that is bytes, written in base64url: none of its characters
/// is another than those are written in.
pub fn check_base64url(
    field: &'static str,
    text: &str,
    min: usize,
    max: usize,
) -> Result<(), OutOfBounds> {
    check_text(field, text, min, max)?;
    let is_one = |byte: u8| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_');
    if text.bytes().all(is_one) {
        Ok(())
    } else {
        Err(OutOfBounds::of(field, Bound::NotBase64url))
    }
}

/// Whether a message has a code point outside its declared blank ranges.
pub fn has_words(text: &str, blank_ranges: &[[u32; 2]]) -> bool {
    text.chars().any(|ch| {
        let point = u32::from(ch);
        !blank_ranges
            .iter()
            .any(|&[first, last]| (first..=last).contains(&point))
    })
}

pub fn check_message_content(
    words_field: &'static str,
    words: bool,
    attachments: bool,
) -> Result<(), OutOfBounds> {
    if words || attachments {
        Ok(())
    } else {
        Err(OutOfBounds::of(words_field, Bound::MessageEmpty))
    }
}

/// Items, of a list.
pub fn check_len(
    field: &'static str,
    len: usize,
    min: usize,
    max: usize,
) -> Result<(), OutOfBounds> {
    let bounds = (count(min), count(max));
    check(field, Measure::Items, count(len), bounds)
}

fn count(of: usize) -> i128 {
    i128::try_from(of).unwrap_or(i128::MAX)
}

fn check(
    field: &'static str,
    of: Measure,
    value: i128,
    (least, most): (i128, i128),
) -> Result<(), OutOfBounds> {
    if value < least {
        return Err(OutOfBounds::of(field, Bound::Least(of, least)));
    }
    if value > most {
        return Err(OutOfBounds::of(field, Bound::Most(of, most)));
    }
    Ok(())
}

/// An open document is an object, of so many bytes at most.
pub fn check_document(
    field: &'static str,
    document: &Document,
    max: usize,
) -> Result<(), OutOfBounds> {
    if document.value().as_object().is_none() {
        return Err(OutOfBounds::of(field, Bound::NotObject));
    }
    let bounds = (0, count(max));
    check(field, Measure::Bytes, count(document.bytes()), bounds)
}

pub fn check_integer(
    field: &'static str,
    value: i128,
    min: i128,
    max: i128,
) -> Result<(), OutOfBounds> {
    check(field, Measure::Number, value, (min, max))
}

/// Reads an optional argument that is present: `null` is no way to omit
/// one.
pub fn present<'de, D, T>(deserializer: D) -> Result<Option<T>, D::Error>
where
    D: Deserializer<'de>,
    T: Deserialize<'de>,
{
    T::deserialize(deserializer).map(Some)
}

/// One operation of the catalog. Generated code implements it, and a type
/// is an operation of a home only when the home's `Catalog` holds it.
pub trait Operation: Send + Sync + 'static {
    const NAME: OpName;
    const DECL: &'static OpDecl;
    type Args: DeserializeOwned + Bounded + Send;
    type Answer: Serialize + Send;

    /// The thread the arguments name, whose rows a call of a thread's scope
    /// reaches. None where they name none.
    fn thread(args: &Self::Args) -> Option<ThreadRef>;

    /// What a call came to as one of its transactions changed something, where
    /// the catalog has the same of every answer that says so. A transaction
    /// that only asked its person first did not.
    const IF_CHANGED: Option<CameTo> = None;

    /// What `answer` says came of the call, as the catalog has it of each
    /// answer. None for an operation whose calls leave no record.
    fn comes_to(answer: &Self::Answer) -> Option<CameTo> {
        let _ = answer;
        None
    }
}

/// What came of a call that was answered.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum CameTo {
    /// It did what was asked.
    Done,
    /// It began what goes on, or what somebody has still to finish: a person,
    /// or whoever they were sent to.
    Begun,
    /// Nothing was done, and its person is asked first.
    Asked,
    /// Nothing was changed: there was nothing to do, or what it was to change
    /// is another by now.
    Nothing,
    /// Whoever did it says that it failed. Whether anything came of it nobody
    /// says.
    Failed,
}

impl CameTo {
    pub const ALL: [Self; 5] = [
        Self::Done,
        Self::Begun,
        Self::Asked,
        Self::Nothing,
        Self::Failed,
    ];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Done => "done",
            Self::Begun => "begun",
            Self::Asked => "asked",
            Self::Nothing => "nothing",
            Self::Failed => "failed",
        }
    }

    pub fn parse(text: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|it| it.as_str() == text)
    }
}

/// An operation whose caller asks again under its key when an answer is
/// lost, and is answered what it was before. Its owner says what that was
/// from its own rows, and does nothing twice.
pub trait Keyed: Operation {}

/// One stream of the catalog, as `Operation` is one operation.
pub trait Stream: Send + Sync + 'static {
    const NAME: StreamName;
    const DECL: &'static StreamDecl;
    type Subject: DeserializeOwned + Bounded + Send;
    type Item: Serialize + Send;

    /// The thread the subject names, whose rows the stream reads. None where
    /// it names none.
    fn thread(subject: &Self::Subject) -> Option<ThreadRef>;
}

/// Every operation and stream a home answers, each with the one type that
/// is it. `cyfrd` fills it from the generated roster, and the Gate admits
/// nothing else: a type that calls itself an operation, even under the name
/// and the declaration of one that is, is not found.
#[derive(Default)]
pub struct Catalog {
    operations: BTreeMap<OpName, Held>,
    streams: BTreeMap<StreamName, (TypeId, &'static StreamDecl)>,
}

/// One operation as a catalog holds it.
struct Held {
    of: TypeId,
    decl: &'static OpDecl,
    /// Whether a text is arguments of it.
    reads: fn(&str) -> Result<(), Misread>,
}

impl Catalog {
    /// Adds `O`, whose name nothing here has. For generated code.
    pub fn with<O: Operation>(mut self) -> Self {
        let held = Held {
            of: TypeId::of::<O>(),
            decl: O::DECL,
            reads: |args| read::<O::Args>(args).map(drop),
        };
        let taken = self.operations.insert(O::NAME, held);
        assert!(taken.is_none(), "{} is declared twice", O::NAME);
        self
    }

    /// Adds `S`, whose name nothing here has. For generated code.
    pub fn with_stream<S: Stream>(mut self) -> Self {
        let taken = self.streams.insert(S::NAME, (TypeId::of::<S>(), S::DECL));
        assert!(taken.is_none(), "{} is declared twice", S::NAME);
        self
    }

    /// Adds a name that no type is of, for a surface's test: it is found and
    /// nothing is admitted under it.
    #[cfg(feature = "testkit")]
    pub fn listing(mut self, decl: &'static OpDecl) -> Self {
        let held = Held {
            of: TypeId::of::<()>(),
            decl,
            reads: |_| Err(Misread::Malformed),
        };
        self.operations.insert(decl.name.clone(), held);
        self
    }

    /// The same for a stream.
    #[cfg(feature = "testkit")]
    pub fn listing_stream(mut self, decl: &'static StreamDecl) -> Self {
        let held = (TypeId::of::<()>(), decl);
        self.streams.insert(decl.name.clone(), held);
        self
    }

    /// Whether `O` is the operation of its name.
    pub fn holds<O: Operation>(&self) -> bool {
        let held = self.operations.get(&O::NAME);
        held.is_some_and(|held| held.of == TypeId::of::<O>())
    }

    /// Whether `S` is the stream of its name.
    pub fn holds_stream<S: Stream>(&self) -> bool {
        let held = self.streams.get(&S::NAME);
        held.is_some_and(|(of, _)| *of == TypeId::of::<S>())
    }

    pub fn operation(&self, name: &OpName) -> Option<&'static OpDecl> {
        self.operations.get(name).map(|held| held.decl)
    }

    /// Whether `args` are arguments of the operation of this name, for
    /// whoever keeps a call to make it later. None for a name nothing here
    /// has.
    pub fn reads(&self, name: &OpName, args: &str) -> Option<Result<(), Misread>> {
        self.operations.get(name).map(|held| (held.reads)(args))
    }

    pub fn stream(&self, name: &StreamName) -> Option<&'static StreamDecl> {
        self.streams.get(name).map(|(_, decl)| *decl)
    }

    /// Every operation, by the order of its name.
    pub fn operations(&self) -> impl Iterator<Item = &'static OpDecl> {
        self.operations.values().map(|held| held.decl)
    }

    /// Every stream, by the order of its name.
    pub fn streams(&self) -> impl Iterator<Item = &'static StreamDecl> {
        self.streams.values().map(|(_, decl)| *decl)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_idempotency_key_is_short_and_of_visible_ascii() {
        let longest = "k".repeat(MAX_IDEMPOTENCY_KEY_BYTES);
        for text in [
            // The vectors', a page's, a chat message's and a turn's step's.
            "k0",
            "b0c3f4a6-6c0e-4a55-9f0b-0f6f5b1b9a11",
            "chat:std_01a09fee-045b-770b-b745-a62792bb8798:123456",
            "turn_01a09fee-045b-770b-b745-a62792bb8798:18446744073709551615",
            &longest,
        ] {
            let key = IdempotencyKey::parse(text).unwrap();
            assert_eq!(key.as_str(), text);
            assert!(!format!("{key:?}").contains(text), "{key:?}");
            let read: IdempotencyKey = serde_json::from_value(text.into()).unwrap();
            assert_eq!(read, key);
        }
        for text in [
            "",
            "a b",
            " k1",
            "k1\n",
            "k\0",
            "\u{7f}",
            "clé",
            &format!("{longest}k"),
        ] {
            assert_eq!(IdempotencyKey::parse(text), None, "{text:?}");
            let read = serde_json::from_value::<IdempotencyKey>(text.into());
            assert!(read.is_err(), "{text:?}");
        }
        assert!(serde_json::from_str::<IdempotencyKey>("null").is_err());
    }

    #[test]
    fn a_name_is_two_lowercase_words() {
        for name in ["message.send", "shared_thread.add", "a.b2"] {
            assert_eq!(OpName::parse(name).unwrap().as_str(), name);
        }
        let long = format!("a.{}", "b".repeat(MAX_NAME_BYTES));
        for name in [
            "",
            "message",
            "message.",
            ".send",
            "Message.send",
            "a.b.c",
            "a-b.c",
            "1a.b",
            &long,
        ] {
            assert_eq!(OpName::parse(name), None, "{name}");
        }
        assert_eq!(
            OpName::parse("run.start"),
            Some(OpName::declared("run.start"))
        );
    }

    struct Real;
    struct Posing;

    #[derive(serde::Deserialize)]
    #[serde(deny_unknown_fields)]
    struct Anything {
        #[serde(default)]
        note: String,
        #[serde(default)]
        within: Option<Within>,
    }

    #[derive(Debug, Deserialize)]
    #[serde(deny_unknown_fields)]
    struct Within {
        /// Said to be wrong only once it was read whole.
        #[serde(default)]
        #[expect(dead_code, reason = "it is only read")]
        run: Option<crate::id::RunId>,
        #[serde(default)]
        note: String,
    }

    impl Bounded for Within {
        fn check(&self) -> Result<(), OutOfBounds> {
            check_text("note", &self.note, 0, 2)
        }
    }

    impl Bounded for Anything {
        fn check(&self) -> Result<(), OutOfBounds> {
            if let Some(within) = &self.within {
                check_within("within", within)?;
            }
            check_text("note", &self.note, 0, 2)
        }
    }

    macro_rules! operation {
        ($name:ident, $decl:expr) => {
            impl Operation for $name {
                const NAME: OpName = OpName::declared("test.act");
                const DECL: &'static OpDecl = $decl;
                type Args = Anything;
                type Answer = ();

                fn thread(_args: &Anything) -> Option<ThreadRef> {
                    None
                }
            }
        };
    }

    operation!(
        Real,
        &OpDecl {
            name: Self::NAME,
            owner: "test",
            effect: Effect::Read,
            planes: &[Plane::External],
            turn_card: None,
            caller: CallerClass::Person,
            scope: ScopeClass::Athanor,
            kernel_only: false,
            door: Door::Sync,
            fresh: None,
            replay: Replay::Safe,
            reduces_authority: Reduces::No,
            gives_room: false,
            recorded: false,
            resource: None,
            labels: &[],
            worded: &[],
            as_written: &[],
            whether: &[],
            summary: "",
            args_schema: None,
            title: "Act",
            sentence: None,
        }
    );
    // The same name and the very same declaration.
    operation!(Posing, Real::DECL);

    #[test]
    fn a_catalog_holds_a_type_and_not_what_it_says_of_itself() {
        let catalog = Catalog::default().with::<Real>();
        assert!(catalog.holds::<Real>());
        assert!(!catalog.holds::<Posing>());
        assert!(!Catalog::default().holds::<Real>());
        assert_eq!(catalog.operation(&Real::NAME).unwrap().owner, "test");
        assert!(catalog.operation(&OpName::declared("test.other")).is_none());
        assert_eq!(catalog.operations().count(), 1);
        assert_eq!(catalog.streams().count(), 0);
    }

    #[test]
    fn a_catalog_says_whether_arguments_are_of_the_operation_of_a_name() {
        let catalog = Catalog::default().with::<Real>();
        let reads = |args| catalog.reads(&Real::NAME, args);
        assert_eq!(reads(r#"{"note":"ab"}"#), Some(Ok(())));
        for args in ["", "1", r#"{"other":1}"#, r#"{"note":"a","other":1}"#] {
            assert_eq!(reads(args), Some(Err(Misread::Malformed)), "{args}");
        }
        let too_long = |argument, is_inside| {
            let (field, rule) = ("note", Bound::Most(Measure::Characters, 2));
            let out = OutOfBounds {
                argument,
                field,
                is_inside,
                rule,
            };
            Some(Err(Misread::OutOfBounds(out)))
        };
        assert_eq!(reads(r#"{"note":"abc"}"#), too_long("note", false));
        let within = r#"{"within":{"note":"abc"}}"#;
        assert_eq!(reads(within), too_long("within", true));
        assert_eq!(catalog.reads(&OpName::declared("test.other"), "{}"), None);
    }

    /// An argument that does not read is said by its name, wherever in it the
    /// fault is and whatever stands before and after it.
    #[test]
    fn what_does_not_read_is_said_by_the_argument_it_is_in() {
        #[derive(Debug, Deserialize)]
        #[serde(deny_unknown_fields)]
        struct Args {
            #[expect(dead_code, reason = "it is only read")]
            run: crate::id::RunId,
            #[serde(default)]
            #[expect(dead_code, reason = "it is only read")]
            within: Option<Within>,
            #[serde(default)]
            #[expect(dead_code, reason = "it is only read")]
            last: Option<u8>,
        }
        impl Bounded for Args {
            fn check(&self) -> Result<(), OutOfBounds> {
                Ok(())
            }
        }
        let run = crate::id::RunId::mint(1, [1; 10]);
        let whole = format!(r#""run": "{run}""#);
        let reads = |args: String| read::<Args>(&args).map(drop).unwrap_err();
        let unreadable = |name: &str| Misread::Unreadable(name.to_owned());
        for (args, name) in [
            (r#"{"run": "@rook"}"#.to_owned(), "run"),
            (r#"{"run": "@rook", "last": 1}"#.to_owned(), "run"),
            (r#"{"last": 1, "run": 7}"#.to_owned(), "run"),
            (format!("{{\n {whole},\n \"last\": \"\u{e9}\"\n}}"), "last"),
            (format!(r#"{{{whole}, "last": 256}}"#), "last"),
            (format!(r#"{{{whole}, "within": 7}}"#), "within"),
            (format!(r#"{{{whole}, "last": [1]}}"#), "last"),
            (r#"{"last": 1, "run": {}}"#.to_owned(), "run"),
            (
                format!(r#"{{{whole}, "within": {{"run": "x"}} }}"#),
                "within",
            ),
            (
                format!(r#"{{"within": {{"other": 1}}, {whole}}}"#),
                "within",
            ),
        ] {
            assert_eq!(reads(args.clone()), unreadable(name), "{args}");
        }
        let missing = Misread::Missing("run".to_owned());
        for args in ["{}", r#"{"last": 1}"#, r#"{"within": {} }"#] {
            assert_eq!(reads(args.to_owned()), missing, "{args}");
        }
        // Its caller's own words are none of what is said.
        for args in [
            "[]".to_owned(),
            format!(r#"{{{whole}, "canary": 1}}"#),
            format!(r#"{{{whole}, {whole}}}"#),
        ] {
            assert_eq!(reads(args.clone()), Misread::Malformed, "{args}");
        }
    }

    #[test]
    #[should_panic(expected = "test.act is declared twice")]
    fn a_name_has_one_type() {
        let _ = Catalog::default().with::<Real>().with::<Posing>();
    }

    #[test]
    fn a_row_of_the_confirmation_table_has_one_word() {
        let words: Vec<_> = Fresh::ALL.into_iter().map(Fresh::word).collect();
        let mut sorted = words.clone();
        sorted.sort_unstable();
        sorted.dedup();
        assert_eq!(words, sorted);
        for row in Fresh::ALL {
            assert_eq!(Fresh::of(row.word()), Some(row));
        }
        assert_eq!(Fresh::of("credential"), None);
    }

    #[test]
    fn what_is_bounded_is_said_with_its_bound() {
        use Measure::{Bytes, Characters, Items, Number};
        let id = crate::id::RunId::mint(1, [1; 10]);
        assert_eq!(check_text("a", "\u{e9}\u{e9}", 2, 2), Ok(()));
        assert_eq!(check_written("a", &id, 41, 41), Ok(()));
        for (checked, rule) in [
            (
                check_text("a", "\u{e9}\u{e9}\u{e9}", 0, 2),
                Bound::Most(Characters, 2),
            ),
            // Two bytes, one character.
            (check_text("a", "\u{e9}", 2, 9), Bound::Least(Characters, 2)),
            (check_text("a", "", 1, 9), Bound::Least(Characters, 1)),
            (check_written("a", &id, 0, 40), Bound::Most(Characters, 40)),
            (check_len("a", 3, 1, 2), Bound::Most(Items, 2)),
            (check_integer("a", -1, 0, 9), Bound::Least(Number, 0)),
            (check_integer("a", 10, 0, 9), Bound::Most(Number, 9)),
        ] {
            assert_eq!(checked, Err(OutOfBounds::of("a", rule)));
        }
        // One item of a list, though it be called as the list is, and beside
        // one that is as it may be.
        let each = |items: &[&str]| check_each("a", items, |item| check_text("a", item, 1, 2));
        assert_eq!(each(&[]), Ok(()));
        for (items, rule) in [
            (["ab", ""], Bound::Least(Characters, 1)),
            (["abc", "a"], Bound::Most(Characters, 2)),
        ] {
            let out = OutOfBounds {
                is_inside: true,
                ..OutOfBounds::of("a", rule)
            };
            assert_eq!(each(&items), Err(out));
        }
        let encoded = |text| check_base64url("a", text, 1, 4);
        assert_eq!(encoded("aZ-_"), Ok(()));
        assert_eq!(encoded("").unwrap_err().rule, Bound::Least(Characters, 1));
        assert_eq!(
            encoded("a1b2c").unwrap_err().rule,
            Bound::Most(Characters, 4)
        );
        for text in ["a+", "a/", "a=", "a b", "é", "\0"] {
            assert_eq!(
                encoded(text).unwrap_err().rule,
                Bound::NotBase64url,
                "{text}"
            );
        }
        let check = |text| check_document("a", &Document::parse(text).unwrap(), 8);
        assert_eq!(check(r#"{"a":10}"#), Ok(()));
        assert_eq!(
            check(r#"{"a":100}"#).unwrap_err().rule,
            Bound::Most(Bytes, 8)
        );
        for text in ["null", "[]", "1", "\"{}\""] {
            assert_eq!(check(text).unwrap_err().rule, Bound::NotObject, "{text}");
        }
    }
}
