// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a home says to the backends service, as the service reads it: its
//! version before its type, exactly its type's members, and then each. Every
//! message is read back by that reader as it is written, so what the service
//! would refuse to read is never sent.

use std::collections::{BTreeMap, BTreeSet};
use std::fmt;

use prima::b64;
use prima::digest::Digest;
use prima::json::{self, Members, Value};
use prima::locus::attested::DrawnId;
use prima::locus::recipient::Disclosed;
use prima::mac::is_value;
use prima::teller::Variable;

use super::{
    Code, Lifetime, MAX_ARGV, MAX_CHUNK_BYTES, MAX_COMMAND_BYTES, MAX_CONTROL_BYTES,
    MAX_HOME_BYTES, MAX_HOSTS, MAX_IDLE_MS, MAX_KEY_BYTES, MAX_LEASE_MS, MAX_LINE_BYTES,
    MAX_PACK_PART_BYTES, MAX_PACK_SEQ, MAX_PROGRAMS, MAX_PTY_SIZE, MAX_RECV_WAIT_MS,
    MAX_SESSION_BYTES, MAX_STATUS_OWNERS, Operation, RESERVED_ENV_NAMES, RESERVED_ENV_PREFIXES,
    VERSION,
};

/// Why a body does not read.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Why {
    NotJson,
    /// It is at another version, or at none.
    Version,
    UnknownType,
    UnknownField,
    MissingField,
    InvalidField,
    TooLarge,
    TooMany,
    OutOfRange,
    Duplicate,
    /// A command names a credential, and any process can read a command.
    VaultReference,
    ReservedEnvName,
}

impl Why {
    pub const fn name(self) -> &'static str {
        match self {
            Self::NotJson => "not_json",
            Self::Version => "version",
            Self::UnknownType => "unknown_type",
            Self::UnknownField => "unknown_field",
            Self::MissingField => "missing_field",
            Self::InvalidField => "invalid_field",
            Self::TooLarge => "too_large",
            Self::TooMany => "too_many",
            Self::OutOfRange => "out_of_range",
            Self::Duplicate => "duplicate",
            Self::VaultReference => "vault_reference",
            Self::ReservedEnvName => "reserved_env_name",
        }
    }
}

/// A body that does not read, by the member it is for and never by what
/// that member holds.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Unread {
    pub why: Why,
    pub of: &'static str,
}

/// What a bound is of, where passing it has a refusal of its own.
pub(super) const CONTROL: &str = "control";
pub(super) const SESSION: &str = "session";
pub(super) const STATUS_ANSWER: &str = "status_answer";
const OWNERS: &str = "owners";

impl Unread {
    pub(super) const fn new(why: Why, of: &'static str) -> Self {
        Self { why, of }
    }

    /// What the service answers whoever sent it.
    pub fn code(self) -> Code {
        match (self.why, self.of) {
            (Why::Version, _) => Code::Version,
            (Why::TooLarge, CONTROL | SESSION) => Code::TooLarge,
            (Why::TooLarge, STATUS_ANSWER) => Code::StatusTooLarge,
            (Why::TooMany, OWNERS) => Code::TooManyOwners,
            _ => Code::BadRequest,
        }
    }
}

type Read<T> = Result<T, Unread>;

/// An object's members, each read by its name.
#[derive(Clone, Copy)]
pub struct Fields<'v>(&'v Members);

impl<'v> Fields<'v> {
    /// The object `value` is, where `name` is what holds it.
    pub(super) fn of(value: &'v Value, name: &'static str) -> Read<Self> {
        let members = value.as_object();
        members
            .map(Self)
            .ok_or(Unread::new(Why::InvalidField, name))
    }

    /// A body's own members, at the one version there is.
    pub(super) fn of_body(value: &'v Value) -> Read<Self> {
        let members = value.as_object().ok_or(Unread::new(Why::NotJson, "body"))?;
        if members.get("version").and_then(Value::as_integer) == Some(VERSION) {
            Ok(Self(members))
        } else {
            Err(Unread::new(Why::Version, "version"))
        }
    }

    /// Fails unless it has every one of `names` and nothing beside them and
    /// what is `optional`.
    pub(super) fn exactly(self, names: &[&'static str], optional: &[&'static str]) -> Read<Self> {
        let known = |name: &str| names.contains(&name) || optional.contains(&name);
        if !self.0.names().all(known) {
            return Err(Unread::new(Why::UnknownField, "member"));
        }
        let missing = names.iter().find(|name| !self.0.contains_key(name));
        missing.map_or(Ok(self), |name| Err(Unread::new(Why::MissingField, name)))
    }

    pub(super) fn has(self, name: &str) -> bool {
        self.0.contains_key(name)
    }

    /// The member `name` as `read` has it.
    pub(super) fn field<T>(
        self,
        name: &'static str,
        read: impl FnOnce(&'v Value) -> Option<T>,
    ) -> Read<T> {
        let value = self.0.get(name).and_then(read);
        value.ok_or(Unread::new(Why::InvalidField, name))
    }

    /// The member `name` where there is one. One that is there and holds
    /// nothing, null among them, is not left out.
    pub(super) fn may<T>(
        self,
        name: &'static str,
        read: impl FnOnce(&'v Value) -> Option<T>,
    ) -> Read<Option<T>> {
        if self.has(name) {
            self.field(name, read).map(Some)
        } else {
            Ok(None)
        }
    }

    pub(super) fn list(self, name: &'static str) -> Read<&'v [Value]> {
        self.field(name, Value::as_list)
    }

    /// A length of time from 1 to `most`. One past it is told apart from
    /// what is none.
    fn period(self, name: &'static str, most: u64) -> Read<u64> {
        self.within(name, most).and_then(|period| {
            let is_one = period > 0;
            is_one
                .then_some(period)
                .ok_or(Unread::new(Why::InvalidField, name))
        })
    }

    fn within(self, name: &'static str, most: u64) -> Read<u64> {
        let Some(Value::Integer(given)) = self.0.get(name) else {
            return Err(Unread::new(Why::InvalidField, name));
        };
        if given.as_str().starts_with('-') {
            return Err(Unread::new(Why::InvalidField, name));
        }
        let given = given.as_u64().filter(|given| *given <= most);
        given.ok_or(Unread::new(Why::OutOfRange, name))
    }
}

/// The document `body` spells, of at most `most` bytes, `what` it is.
pub(super) fn document(body: &[u8], most: usize, what: &'static str) -> Read<Value> {
    if body.len() > most {
        return Err(Unread::new(Why::TooLarge, what));
    }
    json::read_carried(body, super::MAX_VALUES).map_err(|_| Unread::new(Why::NotJson, "body"))
}

pub(super) fn text(value: &Value) -> Option<String> {
    value.as_text().map(str::to_owned)
}

/// What somebody drew, as `DrawnId` has it.
pub(super) fn drawn(value: &Value) -> Option<DrawnId> {
    DrawnId::read(value.as_text()?)
}

/// A text a header or a seal could carry, as every name of an owner is.
pub(super) fn signed(value: &Value) -> Option<String> {
    text(value).filter(|text| is_value(text))
}

pub(super) fn positive(value: &Value) -> Option<u64> {
    value.as_integer().filter(|value| *value > 0)
}

/// 1 to `most` bytes of `text` that all pass `rest`, the first `first` too.
fn is_name(text: &str, most: usize, first: fn(u8) -> bool, rest: fn(u8) -> bool) -> bool {
    (1..=most).contains(&text.len())
        && text.bytes().all(rest)
        && text.bytes().next().is_some_and(first)
}

pub(super) fn program_name(value: &Value) -> Option<String> {
    let rest = |b: u8| lower_or_digit(b) || b == b'-';
    text(value).filter(|it| is_name(it, 32, lower_or_digit, rest))
}

const fn lower_or_digit(b: u8) -> bool {
    b.is_ascii_lowercase() || b.is_ascii_digit()
}

const fn alphanumeric(b: u8) -> bool {
    b.is_ascii_alphanumeric()
}

pub(super) fn home_id(value: &Value) -> Option<String> {
    let rest = |b: u8| alphanumeric(b) || matches!(b, b'_' | b'-');
    text(value).filter(|it| is_name(it, 64, alphanumeric, rest))
}

fn session_key(value: &Value) -> Option<String> {
    let rest = |b: u8| alphanumeric(b) || matches!(b, b'.' | b'_' | b':' | b'@' | b'-');
    text(value).filter(|it| is_name(it, MAX_KEY_BYTES, alphanumeric, rest))
}

/// The name the service gives a process it started.
pub(super) fn session_name(value: &Value) -> Option<String> {
    let drawn = |it: &str| prima::digest::decode_hex::<16>(it).is_some();
    text(value).filter(|it| it.strip_prefix("ss_").is_some_and(drawn))
}

pub(super) fn digest(value: &Value) -> Option<Digest> {
    Digest::parse(value.as_text()?).ok()
}

fn lifetime(value: &Value) -> Option<Lifetime> {
    Lifetime::read(value.as_text()?)
}

/// Whether `text` is one exact host as the keeper resolves them: labels of
/// letters in lower case, digits, `_` and `-`, and no address.
fn is_host(text: &str) -> bool {
    let inner = |b: u8| lower_or_digit(b) || matches!(b, b'_' | b'-');
    let label = |label: &str| {
        (1..=63).contains(&label.len())
            && label.bytes().all(inner)
            && !label.starts_with('-')
            && !label.ends_with('-')
    };
    let last = text.rsplit('.').next().unwrap_or_default();
    text.len() <= 253 && text.split('.').all(label) && !last.bytes().all(|b| b.is_ascii_digit())
}

/// Each of `items` as `read` has it, or the first that does not read.
pub(super) fn each<T>(items: &[Value], mut read: impl FnMut(&Value) -> Read<T>) -> Read<Vec<T>> {
    items.iter().map(&mut read).collect()
}

/// An enum whose members the wire writes by name.
macro_rules! named {
    ($(#[$about:meta])* $name:ident { $($(#[$of:meta])* $member:ident = $written:literal,)* }) => {
        $(#[$about])*
        #[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
        pub enum $name {
            $($(#[$of])* $member,)*
        }

        impl $name {
            pub const ALL: &'static [Self] = &[$(Self::$member,)*];

            pub const fn name(self) -> &'static str {
                match self {
                    $(Self::$member => $written,)*
                }
            }

            pub(super) fn read(value: &prima::json::Value) -> Option<Self> {
                let name = value.as_text()?;
                Self::ALL.iter().copied().find(|it| it.name() == name)
            }
        }
    };
}
pub(super) use named;

named! {
    /// How a process is spoken to.
    Mode {
        /// In lines, to its standard input and from its standard output.
        Run = "run",
        /// In bytes, at a terminal of its own.
        Terminal = "terminal",
    }
}

named! {
    /// What becomes of a kept home.
    HomeChange {
        /// It is empty again.
        Reset = "reset",
        /// It is gone.
        Retire = "retire",
    }
}

/// An owner, whichever version of it.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct Owner {
    pub athanor: String,
    /// The program's own id, as the service knows it.
    pub server: String,
}

/// An owner at one epoch, of the generation whoever names it signs as.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct OwnerEpoch {
    pub owner: Owner,
    pub epoch: u64,
}

impl Owner {
    pub(super) fn read(fields: Fields<'_>) -> Read<Self> {
        Ok(Self {
            athanor: fields.field("athanor", signed)?,
            server: fields.field("server", signed)?,
        })
    }

    pub(crate) fn members(&self) -> Members {
        Members::from([
            ("athanor".to_owned(), self.athanor.as_str().into()),
            ("server".to_owned(), self.server.as_str().into()),
        ])
    }

    fn of(value: &Value) -> Read<Self> {
        Self::read(Fields::of(value, "owner")?.exactly(&["athanor", "server"], &[])?)
    }
}

impl OwnerEpoch {
    pub(super) fn of(value: &Value) -> Read<Self> {
        let fields = Fields::of(value, "owner")?.exactly(&["athanor", "server", "e"], &[])?;
        Ok(Self {
            owner: Owner::read(fields)?,
            epoch: fields.field("e", positive)?,
        })
    }

    pub(crate) fn members(&self) -> Members {
        let mut members = self.owner.members();
        members.insert("e".to_owned(), self.epoch.into());
        members
    }
}

/// Where a program's processes are at home.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Folder {
    /// In one of their own, which goes with each.
    Scratch,
    /// In the person's, which stays.
    Kept {
        /// The most bytes it holds, or none but what there is.
        max_bytes: Option<u64>,
        /// Whether its processes are in one network with the person's other
        /// such programs and see one temporary folder with them.
        shared: bool,
    },
}

/// A program as its owner's processes run it.
#[derive(Clone, PartialEq, Eq)]
pub struct Program {
    pub name: String,
    /// For a shell. Whatever else runs beside it can read it.
    pub command: String,
    /// The variables its sealed environment gives it, and no others.
    pub env_names: Vec<String>,
    pub folder: Folder,
    /// The only hosts its processes reach, or every public one.
    pub hosts: Option<Vec<String>>,
    /// Whether its processes have the person's packs.
    pub packs: bool,
}

/// Its name, and never its command.
impl fmt::Debug for Program {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "the program {}", self.name)
    }
}

impl Program {
    /// Fails for one that no sync may carry, by what is wrong with it.
    pub fn check(&self) -> Result<(), Unread> {
        Self::of(&self.to_json()).map(drop)
    }

    fn of(value: &Value) -> Read<Self> {
        let optional = ["home_max_bytes", "hosts", "packs", "shared"];
        let fields = Fields::of(value, "programs")?
            .exactly(&["name", "command", "env_names", "home"], &optional)?;
        let name = fields.field("name", program_name)?;
        let command = fields.field("command", text)?;
        check_command(&command)?;
        let env_names = env_names(fields.list("env_names")?)?;
        let kept = fields.field("home", |home| match home.as_text()? {
            "scratch" => Some(false),
            "kept" => Some(true),
            _ => None,
        })?;
        let bytes =
            |value: &Value| positive(value).filter(|bytes| kept && *bytes <= MAX_HOME_BYTES);
        let max_bytes = fields.may("home_max_bytes", bytes)?;
        let hosts = fields.may("hosts", hosts)?;
        // What a program does not do it does not say.
        let said = |value: &Value| value.as_bool().filter(|said| *said);
        let packs = fields.may("packs", said)?.is_some();
        let shared = fields.may("shared", |value| said(value).filter(|_| kept))?;
        let shared = shared.is_some();
        Ok(Self {
            name,
            command,
            env_names,
            folder: if kept {
                Folder::Kept { max_bytes, shared }
            } else {
                Folder::Scratch
            },
            hosts,
            packs,
        })
    }

    fn to_json(&self) -> Value {
        let names = self.env_names.iter().map(|name| name.as_str().into());
        let mut written = Written::of([
            ("name", self.name.as_str().into()),
            ("command", self.command.as_str().into()),
            ("env_names", Value::List(names.collect())),
        ]);
        match self.folder {
            Folder::Scratch => written.put("home", "scratch".into()),
            Folder::Kept { max_bytes, shared } => {
                written.put("home", "kept".into());
                written.may("home_max_bytes", max_bytes.map(Value::from));
                written.may("shared", shared.then_some(Value::Bool(true)));
            }
        }
        let hosts = |hosts: &Vec<String>| {
            let hosts = hosts.iter().map(|host| host.as_str().into());
            Value::List(hosts.collect())
        };
        written.may("hosts", self.hosts.as_ref().map(hosts));
        written.may("packs", self.packs.then_some(Value::Bool(true)));
        written.end()
    }
}

/// Fails unless `command` is one a process may be started with: a text
/// beyond space, in its bounds, that names no credential.
fn check_command(command: &str) -> Read<()> {
    let why = if command.trim().is_empty() || command.contains('\0') {
        Why::InvalidField
    } else if command.len() > MAX_COMMAND_BYTES {
        Why::TooLarge
    } else if command.to_lowercase().contains("vault:") {
        Why::VaultReference
    } else {
        return Ok(());
    };
    Err(Unread::new(why, "command"))
}

fn env_names(items: &[Value]) -> Read<Vec<String>> {
    let first = |b: u8| b.is_ascii_uppercase() || b == b'_';
    let rest = |b: u8| b.is_ascii_uppercase() || b.is_ascii_digit() || b == b'_';
    let mut seen = BTreeSet::new();
    each(items, |item| {
        let refused = |why| Unread::new(why, "env_names");
        let name = text(item).filter(|it| is_name(it, 64, first, rest));
        let name = name.ok_or(refused(Why::InvalidField))?;
        if !seen.insert(name.clone()) {
            return Err(refused(Why::Duplicate));
        }
        let begins = |prefix: &&str| name.starts_with(*prefix);
        if RESERVED_ENV_NAMES.contains(&name.as_str()) || RESERVED_ENV_PREFIXES.iter().any(begins) {
            return Err(refused(Why::ReservedEnvName));
        }
        Ok(name)
    })
}

/// 1 to `MAX_HOSTS` exact hosts, none twice.
fn hosts(value: &Value) -> Option<Vec<String>> {
    let items = value.as_list()?;
    let hosts: Vec<String> = items.iter().map(exact_host).collect::<Option<_>>()?;
    let apart: BTreeSet<&String> = hosts.iter().collect();
    ((1..=MAX_HOSTS).contains(&hosts.len()) && apart.len() == hosts.len()).then_some(hosts)
}

pub(super) fn exact_host(value: &Value) -> Option<String> {
    text(value).filter(|host| is_host(host))
}

/// Members to write, each under its name.
pub(super) struct Written(Members);

impl Written {
    pub(super) fn of<const N: usize>(members: [(&str, Value); N]) -> Self {
        let named = members.map(|(name, value)| (name.to_owned(), value));
        Self(Members::from(named))
    }

    pub(super) fn put(&mut self, name: &str, value: Value) {
        self.0.insert(name.to_owned(), value);
    }

    /// Left out where there is none.
    pub(super) fn may(&mut self, name: &str, value: Option<Value>) {
        if let Some(value) = value {
            self.put(name, value);
        }
    }

    pub(super) fn end(self) -> Value {
        Value::Object(self.0)
    }
}

/// The variables of each of an owner's programs, by the program's name.
pub type Texts = BTreeMap<String, BTreeMap<String, String>>;

/// The environment of an owner's programs.
#[derive(Clone, PartialEq, Eq)]
pub enum Environment {
    /// As the teller sealed it for the one start of the service that opens it.
    Sealed(Disclosed),
    /// As it is, where nobody's secret is in it.
    Texts(Texts),
}

const SEALED: &str = "sealed";
const ENVIRONMENT: &str = "environment";

impl Environment {
    /// The one of `programs` where all of it is texts. None where a value the
    /// teller has is to be in it, which it alone seals.
    pub fn of_texts(programs: &BTreeMap<String, BTreeMap<String, Variable>>) -> Option<Self> {
        let text = |(name, variable): (&String, &Variable)| match variable {
            Variable::Text(text) => Some((name.clone(), text.clone())),
            Variable::Value(_) => None,
        };
        let each = programs.iter().map(|(program, variables)| {
            let variables = variables.iter().map(text).collect::<Option<_>>()?;
            Some((program.clone(), variables))
        });
        each.collect::<Option<_>>().map(Self::Texts)
    }

    /// The member of a sync it is, and the only one of the two that is there.
    fn member(&self) -> (&'static str, Value) {
        match self {
            Self::Sealed(Disclosed { enc, ciphertext }) => {
                let parts = [
                    ("enc", enc.as_str().into()),
                    ("ciphertext", ciphertext.as_str().into()),
                ];
                (SEALED, json::object(parts))
            }
            Self::Texts(texts) => {
                let object = |variables: &BTreeMap<String, String>| {
                    let variables = variables.iter();
                    let variables = variables.map(|(name, it)| (name.clone(), it.as_str().into()));
                    Value::Object(variables.collect())
                };
                let each = texts.iter().map(|(name, its)| (name.clone(), object(its)));
                (ENVIRONMENT, Value::Object(each.collect()))
            }
        }
    }

    fn of(sync: Fields<'_>) -> Read<Self> {
        match (sync.has(SEALED), sync.has(ENVIRONMENT)) {
            (true, true) => Err(Unread::new(Why::UnknownField, ENVIRONMENT)),
            (true, false) => {
                let sealed = Fields::of(sync.field(SEALED, Some)?, SEALED)?;
                let sealed = sealed.exactly(&["enc", "ciphertext"], &[])?;
                Ok(Self::Sealed(Disclosed {
                    enc: sealed.field("enc", encoded)?,
                    ciphertext: sealed.field("ciphertext", encoded)?,
                }))
            }
            (false, true) => sync.field(ENVIRONMENT, texts).map(Self::Texts),
            (false, false) => Err(Unread::new(Why::MissingField, SEALED)),
        }
    }
}

/// Some bytes, as unpadded base64url spells them.
fn encoded(value: &Value) -> Option<String> {
    let text = text(value).filter(|text| !text.is_empty())?;
    b64::decode_url_carried(&text).map(|_| text)
}

fn texts(value: &Value) -> Option<Texts> {
    let variables = |value: &Value| {
        let variables = value.as_object()?.iter();
        let variables = variables.map(|(name, it)| Some((name.to_owned(), text(it)?)));
        variables.collect::<Option<_>>()
    };
    let each = value.as_object()?.iter();
    let each = each.map(|(program, its)| Some((program.to_owned(), variables(its)?)));
    each.collect()
}

/// How much there is, and never what.
impl fmt::Debug for Environment {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Sealed(sealed) => write!(f, "{sealed:?}"),
            Self::Texts(texts) => {
                let variables: usize = texts.values().map(BTreeMap::len).sum();
                write!(f, "an environment of {variables} texts")
            }
        }
    }
}

/// What an owner runs, for as long as its lease does.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Sync {
    pub of: OwnerEpoch,
    /// The most memory its athanor's processes hold together, or none but
    /// what there is.
    pub athanor_memory_bytes: Option<u64>,
    pub lease_ms: u64,
    /// How long a process nobody speaks to is left running.
    pub idle_ms: u64,
    pub programs: Vec<Program>,
    pub environment: Environment,
}

/// What is said about owners, and about what the service keeps for them.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Control {
    /// Asks which start of the service this is.
    Hello {
        generation: u64,
        opening: String,
    },
    /// Every owner but these is let go.
    Reconcile {
        keep: Vec<OwnerEpoch>,
    },
    Sync(Sync),
    Renew {
        lease_ms: u64,
        owners: Vec<OwnerEpoch>,
    },
    Release {
        owners: Vec<OwnerEpoch>,
    },
    Status {
        owners: Vec<Owner>,
        /// What the home drew for this question alone.
        nonce: DrawnId,
    },
    /// Changes one kept home, ending what runs in it.
    Home {
        change: HomeChange,
        athanor: String,
        home_id: String,
        athanor_memory_bytes: Option<u64>,
    },
    /// Asks for every kept home there is.
    Homes,
    /// Removes a person's disk, and every home on it.
    RemoveDisk {
        athanor: String,
    },
}

fn owners(owners: &[OwnerEpoch]) -> Value {
    let owners = owners.iter().map(|it| Value::Object(it.members()));
    Value::List(owners.collect())
}

impl Control {
    pub const fn operation(&self) -> Operation {
        match self {
            Self::Hello { .. } => Operation::Hello,
            Self::Reconcile { .. } => Operation::Reconcile,
            Self::Sync(_) => Operation::Sync,
            Self::Renew { .. } => Operation::Renew,
            Self::Release { .. } => Operation::Release,
            Self::Status { .. } => Operation::Status,
            Self::Home { .. } => Operation::Home,
            Self::Homes => Operation::Homes,
            Self::RemoveDisk { .. } => Operation::RemoveDisk,
        }
    }

    fn to_json(&self) -> Value {
        let mut written = begun(self.operation());
        match self {
            Self::Hello {
                generation,
                opening,
            } => {
                written.put("g", (*generation).into());
                written.put("cyfr_boot", opening.as_str().into());
            }
            Self::Reconcile { keep } => written.put("keep", owners(keep)),
            Self::Sync(sync) => {
                let programs = sync.programs.iter().map(Program::to_json);
                written.put("owner", Value::Object(sync.of.owner.members()));
                written.put("e", sync.of.epoch.into());
                let ceiling = sync.athanor_memory_bytes.map(Value::from);
                written.may("athanor_memory_bytes", ceiling);
                written.put("lease_ms", sync.lease_ms.into());
                written.put("idle_ms", sync.idle_ms.into());
                written.put("programs", Value::List(programs.collect()));
                let (name, environment) = sync.environment.member();
                written.put(name, environment);
            }
            Self::Renew { lease_ms, owners } => {
                written.put("lease_ms", (*lease_ms).into());
                written.put("owners", self::owners(owners));
            }
            Self::Release { owners } => written.put("owners", self::owners(owners)),
            Self::Status { owners, nonce } => {
                written.put("nonce", nonce.as_str().into());
                let owners = owners.iter().map(|it| Value::Object(it.members()));
                written.put("owners", Value::List(owners.collect()));
            }
            Self::Home {
                change,
                athanor,
                home_id,
                athanor_memory_bytes,
            } => {
                written.put("op", change.name().into());
                written.put("athanor", athanor.as_str().into());
                written.put("home_id", home_id.as_str().into());
                let ceiling = athanor_memory_bytes.map(Value::from);
                written.may("athanor_memory_bytes", ceiling);
            }
            Self::Homes => {}
            Self::RemoveDisk { athanor } => written.put("athanor", athanor.as_str().into()),
        }
        written.end()
    }

    /// Its body, or why the service would not read it.
    pub fn body(&self) -> Read<String> {
        written(self.to_json(), MAX_CONTROL_BYTES, CONTROL, Self::of)
    }

    pub fn read(body: &[u8]) -> Read<Self> {
        Self::of(&document(body, MAX_CONTROL_BYTES, CONTROL)?)
    }

    fn of(value: &Value) -> Read<Self> {
        let (fields, operation) = typed(value, &Operation::CONTROL)?;
        let exactly = |names: &[&'static str], optional: &[&'static str]| {
            fields.exactly(&[&["version", "type"], names].concat(), optional)
        };
        let ceiling = |fields: Fields<'_>| fields.may("athanor_memory_bytes", positive);
        Ok(match operation {
            Operation::Hello => {
                exactly(&["g", "cyfr_boot"], &[])?;
                Self::Hello {
                    generation: fields.field("g", positive)?,
                    opening: fields.field("cyfr_boot", signed)?,
                }
            }
            Operation::Reconcile => {
                exactly(&["keep"], &[])?;
                Self::Reconcile {
                    keep: each(fields.list("keep")?, OwnerEpoch::of)?,
                }
            }
            Operation::Sync => {
                let names = ["owner", "e", "lease_ms", "idle_ms", "programs"];
                exactly(&names, &["athanor_memory_bytes", ENVIRONMENT, SEALED])?;
                let owner = fields.field("owner", Some).and_then(Owner::of)?;
                let athanor_memory_bytes = ceiling(fields)?;
                let epoch = fields.field("e", positive)?;
                Self::Sync(Sync {
                    of: OwnerEpoch { owner, epoch },
                    athanor_memory_bytes,
                    lease_ms: fields.period("lease_ms", MAX_LEASE_MS)?,
                    idle_ms: fields.period("idle_ms", MAX_IDLE_MS)?,
                    programs: programs(fields.list("programs")?)?,
                    environment: Environment::of(fields)?,
                })
            }
            Operation::Renew => {
                exactly(&["lease_ms", "owners"], &[])?;
                Self::Renew {
                    lease_ms: fields.period("lease_ms", MAX_LEASE_MS)?,
                    owners: each(fields.list("owners")?, OwnerEpoch::of)?,
                }
            }
            Operation::Release => {
                exactly(&["owners"], &[])?;
                Self::Release {
                    owners: each(fields.list("owners")?, OwnerEpoch::of)?,
                }
            }
            Operation::Status => {
                exactly(&["owners", "nonce"], &[])?;
                let owners = fields.list("owners")?;
                if owners.len() > MAX_STATUS_OWNERS {
                    return Err(Unread::new(Why::TooMany, OWNERS));
                }
                Self::Status {
                    owners: each(owners, Owner::of)?,
                    nonce: fields.field("nonce", drawn)?,
                }
            }
            Operation::Home => {
                exactly(&["op", "athanor", "home_id"], &["athanor_memory_bytes"])?;
                Self::Home {
                    change: fields.field("op", HomeChange::read)?,
                    athanor: fields.field("athanor", signed)?,
                    home_id: fields.field("home_id", home_id)?,
                    athanor_memory_bytes: ceiling(fields)?,
                }
            }
            Operation::Homes => {
                exactly(&[], &[])?;
                Self::Homes
            }
            _ => {
                exactly(&["athanor"], &[])?;
                Self::RemoveDisk {
                    athanor: fields.field("athanor", signed)?,
                }
            }
        })
    }
}

/// 1 to `MAX_PROGRAMS` programs, no name of them twice.
fn programs(items: &[Value]) -> Read<Vec<Program>> {
    if items.is_empty() {
        return Err(Unread::new(Why::InvalidField, "programs"));
    }
    if items.len() > MAX_PROGRAMS {
        return Err(Unread::new(Why::TooMany, "programs"));
    }
    let mut seen = BTreeSet::new();
    each(items, |item| {
        let program = Program::of(item)?;
        if seen.insert(program.name.clone()) {
            Ok(program)
        } else {
            Err(Unread::new(Why::Duplicate, "name"))
        }
    })
}

/// The first members of a message of `operation`'s type.
fn begun(operation: Operation) -> Written {
    Written::of([
        ("version", VERSION.into()),
        ("type", operation.name().into()),
    ])
}

/// A message's members and its type, among `operations`.
fn typed<'v>(value: &'v Value, operations: &[Operation]) -> Read<(Fields<'v>, Operation)> {
    let fields = Fields::of_body(value)?;
    if !fields.has("type") {
        return Err(Unread::new(Why::MissingField, "type"));
    }
    let of = |value: &Value| {
        let name = value.as_text()?;
        operations.iter().copied().find(|it| it.name() == name)
    };
    let operation = fields.field("type", of);
    let operation = operation.map_err(|_| Unread::new(Why::UnknownType, "type"))?;
    Ok((fields, operation))
}

/// `value` as a body of at most `most` bytes, once `read` reads it.
fn written<T>(
    value: Value,
    most: usize,
    what: &'static str,
    read: impl FnOnce(&Value) -> Read<T>,
) -> Read<String> {
    read(&value)?;
    let body = json::write(&value);
    let fits = body.len() <= most;
    fits.then_some(body).ok_or(Unread::new(Why::TooLarge, what))
}

/// One process of one program, by the name it has before it is started: a
/// key runs one at a time, and a lifetime is one of them.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct Process {
    pub program: String,
    /// The kept home it runs in. None for a program that keeps none.
    pub home_id: Option<String>,
    pub key: String,
    pub mode: Mode,
    pub lifetime: Lifetime,
}

const PROCESS: [&str; 4] = ["program", "key", "mode", "lifetime"];

impl Process {
    fn read(fields: Fields<'_>) -> Read<Self> {
        Ok(Self {
            program: fields.field("program", program_name)?,
            home_id: fields.may("home_id", home_id)?,
            key: fields.field("key", session_key)?,
            mode: fields.field("mode", Mode::read)?,
            lifetime: fields.field("lifetime", lifetime)?,
        })
    }

    fn write(&self, into: &mut Written) {
        into.put("program", self.program.as_str().into());
        into.may("home_id", self.home_id.as_deref().map(Value::from));
        into.put("key", self.key.as_str().into());
        into.put("mode", self.mode.name().into());
        into.put("lifetime", self.lifetime.as_str().into());
    }
}

/// How large a terminal is, each from 1 to `MAX_PTY_SIZE`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Size {
    pub rows: u64,
    pub cols: u64,
}

impl Size {
    fn read(fields: Fields<'_>) -> Read<Self> {
        let side = |value: &Value| positive(value).filter(|side| *side <= MAX_PTY_SIZE);
        Ok(Self {
            rows: fields.field("rows", side)?,
            cols: fields.field("cols", side)?,
        })
    }

    fn write(self, into: &mut Written) {
        into.put("rows", self.rows.into());
        into.put("cols", self.cols.into());
    }
}

/// Asks for a process: started, or found running.
#[derive(Clone, PartialEq, Eq)]
pub struct Open {
    pub process: Process,
    /// Given to the program's command after its own.
    pub argv: Vec<String>,
    /// The size of its terminal. None for a process that has none.
    pub size: Option<Size>,
    /// The packs it has, as the service said that it holds them for it.
    pub packs: Option<Digest>,
    /// Whether it sees its kept folder and nothing else of its person's: no
    /// work folder, no packs, nothing that others share, and no variable of its
    /// owner's environment.
    pub apart: bool,
    /// What the home drew for this question alone.
    pub nonce: DrawnId,
}

/// What it asks for, and never the words it is started with.
impl fmt::Debug for Open {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{:?} with {} arguments", self.process, self.argv.len())
    }
}

/// What is said to a process, or for one.
#[derive(Clone, PartialEq, Eq)]
pub enum Say {
    Open(Open),
    /// Lines for a process that is spoken to in lines.
    Send {
        session: String,
        lines: Vec<String>,
        /// Whether its program waits for its next work after them. One that
        /// waits gives its place to other work first.
        rests: bool,
    },
    /// Asks for its lines past `after`, and for a while if there are none.
    Recv {
        session: String,
        after: u64,
        max_wait_ms: u64,
    },
    /// Bytes for a process at a terminal.
    Input {
        session: String,
        bytes: Vec<u8>,
    },
    /// Asks for a terminal's chunks, as `Recv` does for lines.
    Output {
        session: String,
        after: u64,
        max_wait_ms: u64,
    },
    Resize {
        session: String,
        size: Size,
    },
    /// Asks the service to hold a person's packs for a process not yet
    /// started.
    PacksHold {
        process: Process,
        digest: Digest,
    },
    /// One part of the packs it said it does not have.
    PacksPut {
        process: Process,
        digest: Digest,
        /// From 0 and one more each time.
        seq: u64,
        last: bool,
        part: Vec<u8>,
    },
}

/// Which it is, and never what is said.
impl fmt::Debug for Say {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.operation().name())
    }
}

impl Say {
    pub const fn operation(&self) -> Operation {
        match self {
            Self::Open(_) => Operation::Open,
            Self::Send { .. } => Operation::Send,
            Self::Recv { .. } => Operation::Recv,
            Self::Input { .. } => Operation::Input,
            Self::Output { .. } => Operation::Output,
            Self::Resize { .. } => Operation::Resize,
            Self::PacksHold { .. } => Operation::PacksHold,
            Self::PacksPut { .. } => Operation::PacksPut,
        }
    }

    fn write(&self, into: &mut Written) {
        match self {
            Self::Open(open) => {
                open.process.write(into);
                let argv = open.argv.iter().map(|it| it.as_str().into());
                into.put("argv", Value::List(argv.collect()));
                into.put("nonce", open.nonce.as_str().into());
                if let Some(size) = open.size {
                    size.write(into);
                }
                let packs = open.packs.map(|it| Value::Text(it.to_string()));
                into.may("packs", packs);
                into.may("apart", open.apart.then_some(Value::Bool(true)));
            }
            Self::Send {
                session,
                lines,
                rests,
            } => {
                let lines = lines.iter().map(|line| line.as_str().into());
                into.put("session", session.as_str().into());
                into.put("lines", Value::List(lines.collect()));
                into.may("rests", rests.then_some(Value::Bool(true)));
            }
            Self::Recv {
                session,
                after,
                max_wait_ms,
            }
            | Self::Output {
                session,
                after,
                max_wait_ms,
            } => {
                into.put("session", session.as_str().into());
                into.put("after", (*after).into());
                into.put("max_wait_ms", (*max_wait_ms).into());
            }
            Self::Input { session, bytes } => {
                into.put("session", session.as_str().into());
                into.put("bytes", Value::Text(b64::encode(bytes)));
            }
            Self::Resize { session, size } => {
                into.put("session", session.as_str().into());
                size.write(into);
            }
            Self::PacksHold { process, digest } => {
                process.write(into);
                into.put("digest", Value::Text(digest.to_string()));
            }
            Self::PacksPut {
                process,
                digest,
                seq,
                last,
                part,
            } => {
                process.write(into);
                into.put("digest", Value::Text(digest.to_string()));
                into.put("seq", (*seq).into());
                into.put("last", Value::Bool(*last));
                into.put("part", Value::Text(b64::encode(part)));
            }
        }
    }
}

/// A session message: whose process it is for, and what is said.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Session {
    pub of: OwnerEpoch,
    pub say: Say,
}

/// The names every session message has.
const OF: [&str; 4] = ["version", "type", "owner", "e"];

impl Session {
    fn to_json(&self) -> Value {
        let mut written = begun(self.say.operation());
        written.put("owner", Value::Object(self.of.owner.members()));
        written.put("e", self.of.epoch.into());
        self.say.write(&mut written);
        written.end()
    }

    /// Its body, or why the service would not read it.
    pub fn body(&self) -> Read<String> {
        written(self.to_json(), MAX_SESSION_BYTES, SESSION, Self::of)
    }

    pub fn read(body: &[u8]) -> Read<Self> {
        Self::of(&document(body, MAX_SESSION_BYTES, SESSION)?)
    }

    fn of(value: &Value) -> Read<Self> {
        let (fields, operation) = typed(value, &Operation::SESSION)?;
        let (names, optional): (&[&'static str], &[&'static str]) = match operation {
            Operation::Open => (
                &["argv", "nonce"],
                &["home_id", "rows", "cols", "packs", "apart"],
            ),
            Operation::Send => (&["session", "lines"], &["rests"]),
            Operation::Recv | Operation::Output => (&["session", "after", "max_wait_ms"], &[]),
            Operation::Input => (&["session", "bytes"], &[]),
            Operation::Resize => (&["session", "rows", "cols"], &[]),
            Operation::PacksHold => (&["digest"], &["home_id"]),
            _ => (&["digest", "seq", "last", "part"], &["home_id"]),
        };
        let process: &[&'static str] = match operation {
            Operation::Open | Operation::PacksHold | Operation::PacksPut => &PROCESS,
            _ => &[],
        };
        fields.exactly(&[&OF, process, names].concat(), optional)?;
        let owner = fields.field("owner", Some).and_then(Owner::of)?;
        let epoch = fields.field("e", positive)?;
        Ok(Self {
            of: OwnerEpoch { owner, epoch },
            say: said(operation, fields)?,
        })
    }
}

fn said(operation: Operation, fields: Fields<'_>) -> Read<Say> {
    let session = || fields.field("session", session_name);
    let read = |session| {
        Ok((
            session,
            fields.field("after", Value::as_integer)?,
            fields.within("max_wait_ms", MAX_RECV_WAIT_MS)?,
        ))
    };
    Ok(match operation {
        Operation::Open => {
            let process = Process::read(fields)?;
            let argv = argv(fields.list("argv")?)?;
            let size = open_size(process.mode, fields)?;
            let packs = fields.may("packs", digest)?;
            // What it is not it does not say.
            let is_alone = process.home_id.is_some() && packs.is_none();
            let apart = |value: &Value| value.as_bool().filter(|apart| *apart && is_alone);
            Say::Open(Open {
                process,
                argv,
                size,
                packs,
                apart: fields.may("apart", apart)?.is_some(),
                nonce: fields.field("nonce", drawn)?,
            })
        }
        Operation::Send => Say::Send {
            session: session()?,
            lines: lines(fields.list("lines")?)?,
            rests: fields.may("rests", Value::as_bool)?.unwrap_or(false),
        },
        Operation::Recv => {
            let (session, after, max_wait_ms) = read(session()?)?;
            Say::Recv {
                session,
                after,
                max_wait_ms,
            }
        }
        Operation::Output => {
            let (session, after, max_wait_ms) = read(session()?)?;
            Say::Output {
                session,
                after,
                max_wait_ms,
            }
        }
        Operation::Input => {
            let session = session()?;
            let bytes = fields.field("bytes", |bytes| {
                let bytes = b64::decode_carried(bytes.as_text()?)?;
                (!bytes.is_empty()).then_some(bytes)
            })?;
            if bytes.len() > MAX_CHUNK_BYTES {
                return Err(Unread::new(Why::TooLarge, "bytes"));
            }
            Say::Input { session, bytes }
        }
        Operation::Resize => Say::Resize {
            session: session()?,
            size: Size::read(fields)?,
        },
        Operation::PacksHold => Say::PacksHold {
            process: Process::read(fields)?,
            digest: fields.field("digest", digest)?,
        },
        _ => {
            let process = Process::read(fields)?;
            let digest = fields.field("digest", digest)?;
            let seq = fields.within("seq", MAX_PACK_SEQ)?;
            let last = fields.field("last", Value::as_bool)?;
            let part = fields.field("part", |part| b64::decode_carried(part.as_text()?))?;
            if part.len() > MAX_PACK_PART_BYTES {
                return Err(Unread::new(Why::TooLarge, "part"));
            }
            Say::PacksPut {
                process,
                digest,
                seq,
                last,
                part,
            }
        }
    })
}

/// A terminal has a size, and nothing else has one.
fn open_size(mode: Mode, fields: Fields<'_>) -> Read<Option<Size>> {
    let named = ["rows", "cols"].map(|name| (name, fields.has(name)));
    let odd = named.into_iter().find(|(_, has)| match mode {
        Mode::Run => *has,
        Mode::Terminal => !*has,
    });
    match (mode, odd) {
        (Mode::Run, Some((name, _))) => Err(Unread::new(Why::UnknownField, name)),
        (Mode::Terminal, Some((name, _))) => Err(Unread::new(Why::MissingField, name)),
        (Mode::Run, None) => Ok(None),
        (Mode::Terminal, None) => Size::read(fields).map(Some),
    }
}

fn argv(items: &[Value]) -> Read<Vec<String>> {
    if items.len() > MAX_ARGV {
        return Err(Unread::new(Why::TooMany, "argv"));
    }
    each(items, |item| {
        let word = text(item).filter(|it| it.len() <= MAX_COMMAND_BYTES && !it.contains('\0'));
        word.ok_or(Unread::new(Why::InvalidField, "argv"))
    })
}

fn lines(items: &[Value]) -> Read<Vec<String>> {
    each(items, |item| {
        let line = text(item).filter(|it| !it.contains(['\n', '\0']));
        let line = line.ok_or(Unread::new(Why::InvalidField, "lines"))?;
        if line.len() > MAX_LINE_BYTES {
            return Err(Unread::new(Why::TooLarge, "lines"));
        }
        Ok(line)
    })
}

/// Ends one lifetime, whether its process was ever started or not, and
/// whatever became of the version that asked for it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Close {
    pub of: OwnerEpoch,
    pub process: Process,
}

impl Close {
    fn to_json(&self) -> Value {
        let mut written = Written::of([
            ("version", VERSION.into()),
            ("owner", Value::Object(self.of.owner.members())),
            ("e", self.of.epoch.into()),
        ]);
        self.process.write(&mut written);
        written.end()
    }

    /// Its body, or why the service would not read it.
    pub fn body(&self) -> Read<String> {
        written(self.to_json(), MAX_CONTROL_BYTES, CONTROL, Self::of)
    }

    pub fn read(body: &[u8]) -> Read<Self> {
        Self::of(&document(body, MAX_CONTROL_BYTES, CONTROL)?)
    }

    fn of(value: &Value) -> Read<Self> {
        let fields = Fields::of_body(value)?;
        let names = [&["version", "owner", "e"][..], &PROCESS].concat();
        fields.exactly(&names, &["home_id"])?;
        let owner = fields.field("owner", Some).and_then(Owner::of)?;
        let epoch = fields.field("e", positive)?;
        Ok(Self {
            of: OwnerEpoch { owner, epoch },
            process: Process::read(fields)?,
        })
    }
}

/// What asks the service whether it is there, and what it answers so: its
/// version and nothing else.
pub fn health_body() -> String {
    json::write(&Written::of([("version", VERSION.into())]).end())
}

pub fn read_health(body: &[u8]) -> Read<()> {
    let value = document(body, super::MAX_HEALTH_BYTES, "health")?;
    Fields::of_body(&value)?
        .exactly(&["version"], &[])
        .map(drop)
}
