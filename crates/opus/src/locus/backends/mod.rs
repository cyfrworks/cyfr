// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The backends service of a home's Locus, which runs the programs of its
//! people, and the wire a home speaks to it (`locus_backends.json`).
//!
//! One program of one athanor is an owner there, at one version: the
//! generation of the home's opening and the epoch of the program's own
//! definition. What is said about owners is a control message, which the
//! home signs and numbers. What is said to a process of one is a session
//! message, signed with a key of that one version's, so an older version's
//! word is nobody's.
//!
//! A process is one lifetime of one key, named before it is asked for: asked
//! for again it is the same process, and once it is over it is never started
//! again. Every lifetime, and every message but a greeting, names the start
//! of the service it is for (its boot), and another start refuses it.

pub mod answer;
pub mod client;
pub mod message;

use prima::HomeId;
use prima::digest::Digest;
use prima::mac::{self, Envelope, Field, FieldType, InvalidField, Key};
use prima::teller::SessionOwner;

use message::Owner;

/// The version every body and every answer carries.
pub const VERSION: u64 = 15;

/// What every key is derived over and every signature begins with.
pub const LABEL: &str = "cyfr-locus/v1/backends";

/// The header an answer names the service's own start in.
#[cfg(feature = "testkit")]
pub const BOOT_HEADER: &str = "x-cyfr-boot";

/// What a greeting names as the service's start: it is how one is learned.
pub const NO_BOOT: &str = "-";

pub const MAX_CONTROL_BYTES: usize = 1024 * 1024;
pub const MAX_SESSION_BYTES: usize = 16 * 1024 * 1024;
#[cfg(feature = "testkit")]
pub const MAX_HEALTH_BYTES: usize = 4096;
/// The most values of a message. An answer with as many lines as the service
/// keeps of one process has three for each.
const MAX_VALUES: usize = 1 << 18;
/// The most bytes of one line to or from a process, without its end.
pub const MAX_LINE_BYTES: usize = 1024 * 1024;
/// The most bytes of one input to a terminal, and of one chunk from it.
pub const MAX_CHUNK_BYTES: usize = 64 * 1024;
/// What the service keeps of what one process wrote.
pub const MAX_BUFFER_BYTES: usize = 8 * 1024 * 1024;
/// The most the service says of what a process wrote of its errors, as it says
/// how that ended.
pub const STDERR_END_BYTES: usize = 8_192;
/// The most rows, and the most columns, of a terminal.
pub const MAX_PTY_SIZE: u64 = 1_000;
/// The longest a reader waits for something to read.
pub const MAX_RECV_WAIT_MS: u64 = 30_000;
/// The longest the service holds a close, an open behind its key's last
/// process, and a start there is no room for.
pub const CLOSE_WAIT_MS: u64 = 17_000;
/// The longest the service is about removing a disk before it answers.
pub const REMOVE_DISK_WAIT_MS: u64 = 180_000;
pub const MAX_STATUS_OWNERS: usize = 64;
pub const MAX_STATUS_ANSWER_BYTES: usize = MAX_CONTROL_BYTES;
/// The most bytes of one part of a person's packs.
pub const MAX_PACK_PART_BYTES: usize = 512 * 1024;
/// The greatest number a part of a person's packs has.
pub const MAX_PACK_SEQ: u64 = 65_536;
/// The most programs of one owner.
pub const MAX_PROGRAMS: usize = 16;
/// The most arguments a process is started with beside its command's own.
pub const MAX_ARGV: usize = 64;
pub const MAX_KEY_BYTES: usize = 128;
/// The most bytes of a command, and of one argument.
pub const MAX_COMMAND_BYTES: usize = 4_096;
pub const MAX_LEASE_MS: u64 = 60_000;
pub const MAX_IDLE_MS: u64 = 86_400_000;
/// The most hosts one program is held to.
pub const MAX_HOSTS: usize = 32;
/// The most hosts an answer says a process was refused.
pub const MAX_REFUSED_HOSTS: usize = 16;
/// The most bytes a kept home is held to.
pub const MAX_HOME_BYTES: u64 = 1 << 50;

/// The variables a process is given by the keeper, which no program names.
pub const RESERVED_ENV_NAMES: [&str; 7] =
    ["PATH", "HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "PWD"];
/// What the names of CYFR's, Locus's and the keeper's own variables begin
/// with, which no program names either.
pub const RESERVED_ENV_PREFIXES: [&str; 3] = ["CYFR_", "LOCUS_", "KEEPER_"];
/// The variables whose value the service takes for a plain text and shows as
/// it is. The value of any other is masked in all that comes back.
pub const LITERAL_ENV_NAMES: [&str; 7] = [
    "NODE_ENV",
    "LOG_LEVEL",
    "TZ",
    "LANG",
    "LC_ALL",
    "NO_COLOR",
    "DEBUG",
];
/// What a terminal's process is told `TERM` is, where its program names none.
#[cfg(feature = "testkit")]
pub const TERMINAL_TYPE: &str = "xterm-256color";

/// Where a message is posted.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Route {
    /// No home asks: the service's own machine does.
    #[cfg(feature = "testkit")]
    Health,
    Control,
    Session,
    Close,
}

impl Route {
    #[cfg(feature = "testkit")]
    pub const ALL: [Self; 4] = [Self::Health, Self::Control, Self::Session, Self::Close];

    pub const fn path(self) -> &'static str {
        match self {
            #[cfg(feature = "testkit")]
            Self::Health => "/locus/v1/backends/health",
            Self::Control => "/locus/v1/backends/control",
            Self::Session => "/locus/v1/backends/session",
            Self::Close => "/locus/v1/backends/close",
        }
    }

    /// The most bytes of a body posted there, and of its answer.
    pub const fn most(self) -> usize {
        match self {
            #[cfg(feature = "testkit")]
            Self::Health => MAX_HEALTH_BYTES,
            Self::Control | Self::Close => MAX_CONTROL_BYTES,
            Self::Session => MAX_SESSION_BYTES,
        }
    }
}

/// What a home asks of the service.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum Operation {
    #[cfg(feature = "testkit")]
    Health,
    Hello,
    Reconcile,
    Sync,
    Renew,
    Release,
    Status,
    RetireHome,
    Disks,
    RemoveDisk,
    Open,
    Send,
    Recv,
    Input,
    Output,
    Resize,
    PacksHold,
    PacksPut,
    Close,
}

impl Operation {
    pub const CONTROL: [Self; 9] = [
        Self::Hello,
        Self::Reconcile,
        Self::Sync,
        Self::Renew,
        Self::Release,
        Self::Status,
        Self::RetireHome,
        Self::Disks,
        Self::RemoveDisk,
    ];
    pub const SESSION: [Self; 8] = [
        Self::Open,
        Self::Send,
        Self::Recv,
        Self::Input,
        Self::Output,
        Self::Resize,
        Self::PacksHold,
        Self::PacksPut,
    ];

    pub const fn name(self) -> &'static str {
        match self {
            #[cfg(feature = "testkit")]
            Self::Health => "health",
            Self::Hello => "hello",
            Self::Reconcile => "reconcile",
            Self::Sync => "sync",
            Self::Renew => "renew",
            Self::Release => "release",
            Self::Status => "status",
            Self::RetireHome => "retire_home",
            Self::Disks => "disks",
            Self::RemoveDisk => "remove_disk",
            Self::Open => "open",
            Self::Send => "send",
            Self::Recv => "recv",
            Self::Input => "input",
            Self::Output => "output",
            Self::Resize => "resize",
            Self::PacksHold => "packs_hold",
            Self::PacksPut => "packs_put",
            Self::Close => "close",
        }
    }

    /// How long its answer is waited for, beside the time a reader asks the
    /// service to wait. It is past every bound the service answers within,
    /// so what is heard of a slow one is its answer.
    pub const fn within_ms(self) -> u64 {
        match self {
            #[cfg(feature = "testkit")]
            Self::Health => 5_000,
            Self::Hello | Self::Reconcile | Self::Sync | Self::Renew | Self::Release => 10_000,
            Self::Recv | Self::Output => 10_000,
            // The service waits for room to answer it.
            Self::Status | Self::Close => CLOSE_WAIT_MS + 3_000,
            Self::Send | Self::Input | Self::Resize => 30_000,
            // Neither has a bound at the service, which first ends what runs
            // in a home it retires. Both may be asked again.
            Self::RetireHome | Self::Disks => 120_000,
            Self::RemoveDisk => REMOVE_DISK_WAIT_MS + 10_000,
            // The service waits for the key's last process, for room and for
            // the person's own space to be made.
            Self::Open | Self::PacksHold | Self::PacksPut => 310_000,
        }
    }
}

/// The names a refusal has, each with the status it is answered at.
macro_rules! codes {
    ($($code:ident = $name:literal $status:literal,)*) => {
        /// Why the service refuses a message.
        #[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
        pub enum Code {
            $($code,)*
        }

        impl Code {
            pub const ALL: &'static [Self] = &[$(Self::$code,)*];

            pub const fn name(self) -> &'static str {
                match self {
                    $(Self::$code => $name,)*
                }
            }

            /// The status it is answered at. The same word at another is of
            /// something else than this service.
            pub const fn status(self) -> u16 {
                match self {
                    $(Self::$code => $status,)*
                }
            }
        }
    };
}

codes! {
    BadRequest = "bad_request" 400,
    Capacity = "capacity" 409,
    Conflict = "conflict" 409,
    EpochAhead = "epoch_ahead" 409,
    GuardUnavailable = "guard_unavailable" 503,
    HomeOverCap = "home_over_cap" 409,
    HostsUnresolved = "hosts_unresolved" 409,
    Internal = "internal" 500,
    Lapsed = "lapsed" 409,
    LifetimeOver = "lifetime_over" 409,
    NonceCacheFull = "nonce_cache_full" 503,
    PacksBusy = "packs_busy" 409,
    PacksRefused = "packs_refused" 409,
    Replay = "replay" 409,
    StaleBoot = "stale_boot" 409,
    StaleControl = "stale_control" 409,
    StaleEpoch = "stale_epoch" 409,
    StatusTooLarge = "status_too_large" 409,
    TooLarge = "too_large" 413,
    TooManyOwners = "too_many_owners" 400,
    Unauthorized = "unauthorized" 401,
    Unavailable = "unavailable" 503,
    Uncertain = "uncertain" 500,
    UnknownOwner = "unknown_owner" 409,
    UnknownProgram = "unknown_program" 409,
    UnknownSession = "unknown_session" 409,
    Version = "version" 409,
}

/// One owner at one version: a program of an athanor's, as one opening of
/// the home runs it by one definition of it.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct OwnerVersion {
    pub owner: Owner,
    pub generation: u64,
    pub epoch: u64,
}

impl From<&SessionOwner> for OwnerVersion {
    fn from(of: &SessionOwner) -> Self {
        Self {
            owner: Owner {
                athanor: of.athanor.to_string(),
                server: of.server.clone(),
            },
            generation: of.generation,
            epoch: of.epoch,
        }
    }
}

/// What a backends service holds of a home. Each key of the wire comes from
/// it, and it never travels.
pub struct BackendsKey(Key);

impl BackendsKey {
    pub fn new(key: Key) -> Self {
        Self(key)
    }

    fn named(&self, name: &str, fields: &[Field<'_>]) -> Result<Key, InvalidField> {
        mac::derive(&self.0, &format!("{LABEL}/{name}"), fields)
    }

    /// Signs what is said about owners.
    pub(crate) fn control(&self) -> Result<Key, InvalidField> {
        self.named("control", &[])
    }

    /// Signs requests for the service's report of the memory it counted.
    pub(crate) fn pool(&self) -> Result<Key, InvalidField> {
        self.named("pool", &[])
    }

    /// Signs what is said to the processes of one owner at one version.
    pub(crate) fn owner(&self, of: &OwnerVersion) -> Result<Key, InvalidField> {
        let fields = [
            Field::Text(&of.owner.athanor),
            Field::Text(&of.owner.server),
            Field::Integer(of.generation),
            Field::Integer(of.epoch),
        ];
        self.named("owner", &fields)
    }
}

pub(crate) const CONTROL: Envelope = Envelope {
    label: LABEL,
    kind: "control",
    fields: &[
        ("home", FieldType::Text),
        ("gen", FieldType::Integer),
        ("seq", FieldType::Integer),
        ("cyfr_boot", FieldType::Text),
        ("boot", FieldType::Text),
        ("ts", FieldType::Integer),
    ],
};

pub(crate) const INVOKE: Envelope = Envelope {
    label: LABEL,
    kind: "invoke",
    fields: &[
        ("home", FieldType::Text),
        ("athanor", FieldType::Text),
        ("server", FieldType::Text),
        ("gen", FieldType::Integer),
        ("epoch", FieldType::Integer),
        ("boot", FieldType::Text),
        ("ts", FieldType::Integer),
        ("nonce", FieldType::Text),
    ],
};

/// What a control message is signed as.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ControlHeader {
    /// Whose word it is. The service keeps each home's apart from every
    /// other's.
    pub home: HomeId,
    pub generation: u64,
    /// Its place among the control messages of its generation. The service
    /// applies each only if it is past every one applied before.
    pub seq: u64,
    /// The home's own opening.
    pub opening: String,
    /// The start of the service it is for, or `NO_BOOT`.
    pub boot: String,
    pub ts: u64,
}

impl ControlHeader {
    pub(crate) fn fields(&self) -> [Field<'_>; 6] {
        [
            Field::Text(self.home.as_str()),
            Field::Integer(self.generation),
            Field::Integer(self.seq),
            Field::Text(&self.opening),
            Field::Text(&self.boot),
            Field::Integer(self.ts),
        ]
    }

    pub fn sign(&self, key: &Key, body: &[u8]) -> Result<String, InvalidField> {
        CONTROL.sign(key, &self.fields(), body)
    }
}

/// What a session message or a close is signed as.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct InvokeHeader {
    /// The home the owner is of.
    pub home: HomeId,
    pub of: OwnerVersion,
    pub boot: String,
    pub ts: u64,
    /// Told apart from every other of its version's, so that each is taken
    /// once.
    pub nonce: String,
}

impl InvokeHeader {
    pub(crate) fn fields(&self) -> [Field<'_>; 8] {
        [
            Field::Text(self.home.as_str()),
            Field::Text(&self.of.owner.athanor),
            Field::Text(&self.of.owner.server),
            Field::Integer(self.of.generation),
            Field::Integer(self.of.epoch),
            Field::Text(&self.boot),
            Field::Integer(self.ts),
            Field::Text(&self.nonce),
        ]
    }

    pub fn sign(&self, key: &Key, body: &[u8]) -> Result<String, InvalidField> {
        INVOKE.sign(key, &self.fields(), body)
    }
}

/// One use of a key, from its open to the last of what it held: the name a
/// process has before it is started, minted for one start of the service.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct Lifetime(String);

impl Lifetime {
    /// A lifetime at the service's start `boot`, told from every other by
    /// what its asker drew for it.
    pub fn new(boot: &str, drawn: [u8; 16]) -> Self {
        let drawn = prima::digest::encode_hex(&drawn);
        Self(format!("lt_{}_{drawn}", Self::tag(boot)))
    }

    /// What names a start of the service in each of its lifetimes.
    fn tag(boot: &str) -> String {
        let mut tag = Digest::of(boot.as_bytes()).hex();
        tag.truncate(32);
        tag
    }

    pub fn read(text: &str) -> Option<Self> {
        let (tag, drawn) = text.strip_prefix("lt_")?.split_once('_')?;
        let is_part = |part: &str| prima::digest::decode_hex::<16>(part).is_some();
        (is_part(tag) && is_part(drawn)).then(|| Self(text.to_owned()))
    }

    /// Whether it was minted for the service's start `boot`. No other start
    /// holds anything of it.
    #[cfg(feature = "testkit")]
    pub fn is_of(&self, boot: &str) -> bool {
        let of = self.0.strip_prefix("lt_").and_then(|it| it.split_once('_'));
        of.is_some_and(|(tag, _)| tag == Self::tag(boot))
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

#[cfg(test)]
mod tests;
