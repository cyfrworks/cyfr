// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `HostBridge`: the one port between the application and its host.
//!
//! A bridge is one realm's, and a realm is one home's, so neither end names
//! a home: whatever comes is for that home and nowhere else. Every message
//! is in an envelope that names the epoch, which counts the home's sessions
//! here, and one of an epoch that is over does nothing.
//!
//! A request brings a number, and those rise within an epoch. `unsub`,
//! `credit` and `cancel` name a number already brought; one that names
//! anything else is dropped. The application may call what the catalog lists
//! for it, which is an allowlist: a name that is a host's alone, and one
//! nobody listed, are refused alike.

use std::collections::BTreeMap;

use prima::Activation;
use prima::digest::Digest;
use prima::json::{self, Value};
use prima::op::{IdempotencyKey, Lane};
use prima::{EntryId, GateRejection, MessageId, ThreadRef};
use serde::Serialize;
use serde_json::json;

use crate::assets::{Asset, OPERATION};
use crate::catalog::Catalog;
use crate::links::Page;
use crate::refusals::Fault;
use crate::sync::frame::Answer;
use crate::sync::{Call, REFUSED, Reading, SESSION, State};
use crate::system::form::{Form, Of, Service};
use crate::wire::{Fields, Raw, Text, Unfit, text, written};

/// The most bytes of one message as JSON, and how deep it goes.
pub const MAX_MESSAGE_BYTES: usize = 256 * 1024;
pub const MAX_MESSAGE_DEPTH: usize = 64;
/// The one exception: an `op`'s arguments, and what is beside them.
pub const MAX_ARGS_BYTES: usize = 1024 * 1024;
pub const MAX_BESIDE_BYTES: usize = 4 * 1024;

/// The most bytes of what the person has not sent yet: more than the longest
/// message is, whatever it is written in.
pub const MAX_DRAFT_BYTES: usize = 192 * 1024;

pub const MAX_COPY_CHARS: usize = 65_536;
pub const MAX_PATH_CHARS: usize = 1_024;
pub const MAX_ACCEPT: usize = 16;
const MAX_ACCEPT_CHARS: usize = 255;
const MAX_NAME_CHARS: usize = prima::op::MAX_NAME_BYTES;

/// The most of one `pick`.
pub const MAX_PICKED: usize = 16;
pub const MAX_PICKED_BYTES: usize = 20_000_000;
pub const MAX_PICKED_TOGETHER: usize = 64_000_000;
/// The most bytes of one file that is saved.
pub const MAX_DOWNLOAD_BYTES: u64 = 64_000_000;

/// The most calls and the most streams the application has open at once, as
/// many as a socket holds, less the ones a host has of its own.
pub const MAX_OPEN_CALLS: usize = 56;
pub const MAX_OPEN_STREAMS: usize = 60;
/// The most `asset` and `host` requests: every asset of two full canvases.
pub const MAX_WAITING: usize = 128;
/// The most bytes the arguments of what is open come to.
pub const MAX_OPEN_BYTES: usize = 8 * 1024 * 1024;

/// What a person saves: a file of theirs in the home, or one attached to a
/// message. It names nothing on the device.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Saved {
    File {
        path: String,
    },
    Attachment {
        thread: ThreadRef,
        message: MessageId,
        index: u64,
    },
}

/// The application's pages, each by its name, and each section of its settings
/// as one.
const PAGES: [&str; 16] = [
    "thread",
    "entries",
    "automation",
    "files",
    "settings.appearance",
    "settings.credentials",
    "settings.shares",
    "settings.chats",
    "settings.devices",
    "settings.aqua",
    "settings.programs",
    "settings.servers",
    "settings.registries",
    "settings.usage",
    "settings.people",
    "settings.home",
];

/// A page of the application's. A host holds the one its person is on, and
/// never anything of what the page shows.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PageName(&'static str);

impl PageName {
    /// The one page on which a thread is open.
    const THREAD: Self = Self("thread");

    pub const fn name(self) -> &'static str {
        self.0
    }

    fn parse(name: &str) -> Option<Self> {
        PAGES.into_iter().find(|it| *it == name).map(Self)
    }
}

/// Where in the application its person is: on which of its pages, and in which
/// thread, where that is one's page and not today's. Nothing of what stands
/// there is said.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Whereabouts {
    pub page: PageName,
    pub thread: Option<ThreadRef>,
}

impl Whereabouts {
    /// The page of this thread.
    pub const fn in_thread(thread: ThreadRef) -> Self {
        Self {
            page: PageName("thread"),
            thread: Some(thread),
        }
    }
}

/// What the application asks of the host itself.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum HostAct {
    /// A form of CYFR's own, and what a secret is entered for.
    Form(Form, Option<Of>),
    /// The homes, to show another or to add one.
    Homes,
    /// To ask again the cards that were set aside.
    Cards,
    OpenLink(Page),
    Copy(Text),
    Download(Saved),
    Pick {
        accept: Vec<String>,
        many: bool,
    },
}

/// What the application says, once it is held to the bridge.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FromApp {
    Op {
        id: u64,
        call: Call,
    },
    Sub {
        id: u64,
        lane: Lane,
        reading: Reading,
    },
    Unsub {
        id: u64,
    },
    Credit {
        id: u64,
        n: u32,
    },
    Asset {
        id: u64,
        thread: ThreadRef,
        blob: Digest,
    },
    Cancel {
        id: u64,
    },
    Draft(Text),
    /// Where its person is.
    Page(Whereabouts),
    /// Whether something is there that its person has not seen.
    Unread(bool),
    Host {
        id: u64,
        act: HostAct,
    },
}

impl Message {
    /// Whether it asks for the list of homes, which is the host's own and of
    /// no session.
    fn is_hosts(&self) -> bool {
        let homes = HostAct::Homes;
        matches!(self, Self::Host { act, .. } if *act == homes)
    }
}

/// Why a message is not taken, and how the application learns it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Refused {
    /// The command itself answers it: there is no request it could be told
    /// under.
    Message(Fault),
    /// The request was brought, and this is its answer.
    Request(Payload),
}

/// One message to the application, and the bytes its `$bytes` name.
#[derive(Clone, PartialEq, Eq)]
pub struct Payload {
    pub json: String,
    pub bytes: Vec<u8>,
}

/// How long it is and never what it says.
impl std::fmt::Debug for Payload {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "{} bytes of JSON and {} more",
            self.json.len(),
            self.bytes.len()
        )
    }
}

impl Payload {
    /// One channel message: the length of the JSON in four bytes, the JSON,
    /// and then the bytes.
    pub fn encode(&self) -> Vec<u8> {
        let length = u32::try_from(self.json.len()).expect("a message is under 4 GiB");
        [&length.to_be_bytes(), self.json.as_bytes(), &self.bytes].concat()
    }
}

/// A file the person picked. Its path stays here.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Picked {
    pub name: String,
    pub bytes: Vec<u8>,
}

/// What a file is by the ending of its name: those of the endings that Chrome
/// knows by itself on every system that a person is likely to pick a file of. It is a hint, as a browser's is: whoever shows a
/// file goes by what is in it.
const TYPES: &[(&str, &str)] = &[
    ("apng", "image/apng"),
    ("avif", "image/avif"),
    ("bmp", "image/bmp"),
    ("css", "text/css"),
    ("csv", "text/csv"),
    ("doc", "application/msword"),
    (
        "docx",
        "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
    ),
    ("eml", "message/rfc822"),
    ("epub", "application/epub+zip"),
    ("flac", "audio/flac"),
    ("gif", "image/gif"),
    ("gz", "application/gzip"),
    ("htm", "text/html"),
    ("html", "text/html"),
    ("ico", "image/x-icon"),
    ("ics", "text/calendar"),
    ("jfif", "image/jpeg"),
    ("jpe", "image/jpeg"),
    ("jpeg", "image/jpeg"),
    ("jpg", "image/jpeg"),
    ("js", "text/javascript"),
    ("json", "application/json"),
    ("m4a", "audio/x-m4a"),
    ("m4v", "video/mp4"),
    ("md", "text/markdown"),
    ("mjs", "text/javascript"),
    ("mkv", "video/matroska"),
    ("mp3", "audio/mpeg"),
    ("mp4", "video/mp4"),
    ("mpeg", "video/mpeg"),
    ("mpg", "video/mpeg"),
    ("oga", "audio/ogg"),
    ("ogg", "audio/ogg"),
    ("ogv", "video/ogg"),
    ("opus", "audio/ogg"),
    ("pdf", "application/pdf"),
    ("pjp", "image/jpeg"),
    ("pjpeg", "image/jpeg"),
    ("png", "image/png"),
    ("ppt", "application/vnd.ms-powerpoint"),
    (
        "pptx",
        "application/vnd.openxmlformats-officedocument.presentationml.presentation",
    ),
    ("rtf", "application/rtf"),
    ("sh", "text/x-sh"),
    ("svg", "image/svg+xml"),
    ("tar", "application/x-tar"),
    ("text", "text/plain"),
    ("tgz", "application/gzip"),
    ("tif", "image/tiff"),
    ("tiff", "image/tiff"),
    ("txt", "text/plain"),
    ("wasm", "application/wasm"),
    ("wav", "audio/wav"),
    ("weba", "audio/webm"),
    ("webm", "video/webm"),
    ("webp", "image/webp"),
    ("xhtml", "application/xhtml+xml"),
    ("xls", "application/vnd.ms-excel"),
    (
        "xlsx",
        "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
    ),
    ("xml", "text/xml"),
    ("zip", "application/zip"),
];

/// The type of a file called `name`, or nothing where its ending tells none, as
/// a browser says it.
fn type_of(name: &str) -> &'static str {
    let ending = name.rsplit_once('.').map_or("", |(_, ending)| ending);
    let known = TYPES.iter().find(|(it, _)| ending.eq_ignore_ascii_case(it));
    known.map_or("", |(_, media)| media)
}

/// How a page the application asked for ended.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FormEnd {
    Done,
    /// The change waits for its person's signature.
    Signing,
    Closed,
}

/// What a request to the host came to.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Reply {
    Form(FormEnd),
    /// The cards that were set aside are asked again.
    Shown,
    Opened,
    Copied,
    Saved,
    Cancelled,
    Picked(Vec<Picked>),
    Asset(Asset),
}

/// The home as the application is told it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HomeSays<'a> {
    pub origin: &'a str,
    pub name: &'a str,
    /// None until the home first named one.
    pub activation: Option<Activation>,
    pub state: State,
}

/// What the application is told beside its home.
#[derive(Debug, Clone, Copy, Default)]
pub struct Beside<'a> {
    pub draft: Option<&'a str>,
    pub place: Option<&'a Whereabouts>,
    /// Whether its person comes to that place by a notice of what somebody wrote
    /// there.
    pub led: bool,
    pub signed: bool,
}

/// What is said to the application under one epoch.
#[derive(Serialize)]
#[serde(tag = "t", rename_all = "snake_case")]
enum ToApp<'a> {
    Ret {
        id: u64,
        #[serde(skip_serializing_if = "Option::is_none")]
        ok: Option<&'a Raw>,
        #[serde(skip_serializing_if = "Option::is_none")]
        refusal: Option<&'a GateRejection>,
    },
    Ev {
        id: u64,
        seq: String,
        data: &'a Raw,
    },
    End {
        id: u64,
        reason: &'a str,
    },
}

/// What an open number is of.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Request {
    Call,
    Stream,
    /// An `asset` or a `host`, which can be cancelled.
    Waits,
}

/// One realm's port.
pub struct Bridge {
    catalog: Catalog,
    epoch: u64,
    /// Why nothing is taken now, where nothing is.
    shut: Option<Fault>,
    last: Option<u64>,
    /// What is open, and the bytes of its arguments, which are held until
    /// it is answered.
    open: BTreeMap<u64, (Request, usize)>,
}

impl Bridge {
    pub fn new(catalog: Catalog) -> Self {
        Self {
            catalog,
            epoch: 0,
            shut: Some(Fault::EpochOver),
            last: None,
            open: BTreeMap::new(),
        }
    }

    pub fn epoch(&self) -> u64 {
        self.epoch
    }

    /// The two agree: what the application says is taken.
    pub fn enable(&mut self) {
        self.shut = None;
    }

    /// Nothing is taken, and `why`: the session is over, or the two do not
    /// agree.
    pub fn shut(&mut self, why: Fault) {
        self.shut = Some(why);
    }

    /// The home has a session, its `epoch`th here. What the one before it
    /// was asked is answered under that one, and nothing more is said under
    /// it.
    pub fn raise(&mut self, epoch: u64) -> Vec<Payload> {
        let over = self.over();
        self.epoch = epoch;
        self.last = None;
        over
    }

    /// Ends every request there is.
    pub fn over(&mut self) -> Vec<Payload> {
        let open: Vec<(u64, Request)> = self.open.iter().map(|(id, (it, _))| (*id, *it)).collect();
        let ended = open.into_iter().filter_map(|(id, request)| match request {
            Request::Stream => self.end(id, SESSION),
            Request::Call | Request::Waits => self.refuse(id, Fault::Uncertain),
        });
        ended.collect()
    }

    fn envelope(&self, msg: impl Serialize) -> Payload {
        #[derive(Serialize)]
        struct Envelope<T> {
            epoch: u64,
            msg: T,
        }
        let epoch = self.epoch;
        Payload {
            json: written(&Envelope { epoch, msg }),
            bytes: Vec::new(),
        }
    }

    /// What the realm's home is now, whenever anything of it changes. The
    /// first word alone carries what the host held for the application: a
    /// draft, and the page its person was on.
    /// `signed` is said of any word: something was changed at the home by its
    /// person, and not by the application. So is a place with a thread, which
    /// that person is led to by the host.
    pub fn home(&self, home: &HomeSays<'_>, beside: Beside<'_>) -> Payload {
        let mut said = json!({"t": "home", "home": {
            "origin": home.origin,
            "name": home.name,
            "epoch": self.epoch,
            "activation": home.activation.map(|it| it.to_string()).unwrap_or_default(),
            "state": home.state.name(),
        }});
        if let Some(draft) = beside.draft {
            said["draft"] = draft.into();
        }
        if let Some(Whereabouts { page, thread }) = beside.place {
            said["page"] = page.name().into();
            if let Some(thread) = thread {
                said["thread"] = thread.to_string().into();
            }
        }
        if beside.led {
            said["led"] = true.into();
        }
        if beside.signed {
            said["signed"] = true.into();
        }
        Payload {
            json: said.to_string(),
            bytes: Vec::new(),
        }
    }

    /// That the host is asking something, and how many of this home's cards
    /// wait: never what it asks.
    pub fn sys_state(open: bool, waiting: usize) -> Payload {
        Payload {
            json: json!({"t": "sys_state", "open": open, "waiting": waiting}).to_string(),
            bytes: Vec::new(),
        }
    }

    /// A call's answer, or none for a number nothing waits under.
    pub fn answer(&mut self, id: u64, answer: &Answer) -> Option<Payload> {
        self.open.remove(&id)?;
        let (ok, refusal) = match answer {
            Ok(ok) => (Some(ok), None),
            Err(refusal) => (None, Some(refusal)),
        };
        Some(self.envelope(ToApp::Ret { id, ok, refusal }))
    }

    pub fn refuse(&mut self, id: u64, fault: Fault) -> Option<Payload> {
        self.answer(id, &Err(fault.rejection()))
    }

    /// What an `asset` or a `host` came to. The bytes go beside the answer,
    /// and it says where each is.
    pub fn reply(&mut self, id: u64, reply: &Reply) -> Option<Payload> {
        self.open.remove(&id)?;
        let mut bytes = Vec::new();
        let mut put = |more: &[u8]| {
            let at = bytes.len();
            bytes.extend_from_slice(more);
            json!({"$bytes": [at, more.len()]})
        };
        let ok = match reply {
            Reply::Form(end) => json!({"state": match end {
                FormEnd::Done => "done",
                FormEnd::Signing => "signing",
                FormEnd::Closed => "closed",
            }}),
            Reply::Shown => json!({"shown": {}}),
            Reply::Opened => json!({"opened": {}}),
            Reply::Copied => json!({"copied": {}}),
            Reply::Saved => json!({"saved": {}}),
            Reply::Cancelled => json!({"cancelled": {}}),
            Reply::Picked(files) => {
                let mut picked = Vec::new();
                for file in files {
                    picked.push(json!({"name": file.name, "media": type_of(&file.name),
                        "size": file.bytes.len(), "bytes": put(&file.bytes)}));
                }
                json!({"picked": picked})
            }
            Reply::Asset(asset) => json!({"media": asset.media.name(),
                "size": asset.bytes.len(), "bytes": put(&asset.bytes)}),
        };
        let ret = self.envelope(json!({"t": "ret", "id": id, "ok": ok}));
        Some(Payload { bytes, ..ret })
    }

    /// An item of a stream that is open.
    pub fn item(&self, id: u64, seq: u64, data: &Raw) -> Option<Payload> {
        self.is(id, Request::Stream).then(|| {
            let seq = seq.to_string();
            self.envelope(ToApp::Ev { id, seq, data })
        })
    }

    pub fn end(&mut self, id: u64, reason: &str) -> Option<Payload> {
        self.is(id, Request::Stream).then(|| {
            self.open.remove(&id);
            self.envelope(ToApp::End { id, reason })
        })
    }

    /// Whether an `asset` or a `host` waits under `id`.
    pub fn waits(&self, id: u64) -> bool {
        self.is(id, Request::Waits)
    }

    fn is(&self, id: u64, request: Request) -> bool {
        self.open.get(&id).is_some_and(|(it, _)| *it == request)
    }

    /// Takes one message, or none of one that names nothing that is open.
    pub fn receive(&mut self, message: &str) -> Result<Option<FromApp>, Refused> {
        let said = envelope_of(message).map(|(epoch, msg)| (epoch, Message::read(&msg)));
        let is_hosts = matches!(&said, Ok((_, Ok(message))) if message.is_hosts());
        if let Some(why) = self.shut.filter(|_| !is_hosts) {
            return Err(Refused::Message(why));
        }
        let (epoch, read) = said.map_err(Refused::Message)?;
        if epoch != self.epoch {
            return Err(Refused::Message(Fault::EpochOver));
        }
        let read = read.map_err(|_| Refused::Message(Fault::Malformed))?;
        let (id, request, bytes) = match &read {
            Message::Unsub { id } if self.is(*id, Request::Stream) => {
                self.open.remove(id);
                return Ok(Some(FromApp::Unsub { id: *id }));
            }
            Message::Credit { id, n } if self.is(*id, Request::Stream) => {
                return Ok(Some(FromApp::Credit { id: *id, n: *n }));
            }
            Message::Cancel { id } if self.is(*id, Request::Waits) => {
                self.open.remove(id);
                return Ok(Some(FromApp::Cancel { id: *id }));
            }
            Message::Unsub { .. } | Message::Credit { .. } | Message::Cancel { .. } => {
                return Ok(None);
            }
            Message::Draft { draft } if draft.len() > MAX_DRAFT_BYTES => {
                return Err(Refused::Message(Fault::TooLarge));
            }
            Message::Draft { draft } => return Ok(Some(FromApp::Draft(Text(draft.clone())))),
            Message::Page { place } => return Ok(Some(FromApp::Page(place.clone()))),
            Message::Unread { unread } => return Ok(Some(FromApp::Unread(*unread))),
            Message::Op { id, call } => (*id, Request::Call, call.args.as_str().len()),
            Message::Sub { id, reading } => (*id, Request::Stream, reading.args.as_str().len()),
            Message::Asset { id, .. } | Message::Host { id, .. } => (*id, Request::Waits, 0),
        };
        // One that is taken while no session is there counts in none: what the
        // application keeps for its first has lower numbers, and comes after.
        let is_counted = self.shut.is_none();
        let is_reused = if is_counted {
            self.last.is_some_and(|last| id <= last)
        } else {
            self.open.contains_key(&id)
        };
        if is_reused {
            return Err(Refused::Message(Fault::NumberReused));
        }
        if is_counted {
            self.last = Some(id);
        }
        let has_room = self.has_room(request, bytes);
        self.open.insert(id, (request, bytes));
        if !has_room {
            let refusal = match request {
                Request::Stream => self.end(id, Fault::Busy.reason()),
                Request::Call | Request::Waits => self.refuse(id, Fault::Busy),
            };
            return Err(refusal.map_or(Refused::Message(Fault::Busy), Refused::Request));
        }
        self.request(read).map(Some)
    }

    /// Whether one more `request` with `bytes` of arguments may be open.
    fn has_room(&self, request: Request, bytes: usize) -> bool {
        let most = match request {
            Request::Call => MAX_OPEN_CALLS,
            Request::Stream => MAX_OPEN_STREAMS,
            Request::Waits => MAX_WAITING,
        };
        let open = self.open.values().filter(|(it, _)| *it == request).count();
        let held: usize = self.open.values().map(|(_, bytes)| bytes).sum();
        open < most && held + bytes <= MAX_OPEN_BYTES
    }

    /// A request under its own number, held to the catalog.
    fn request(&mut self, message: Message) -> Result<FromApp, Refused> {
        match message {
            Message::Op { id, call } => {
                let declared = self.catalog.operation(&call.op);
                let fault = match declared {
                    // The broker alone reads an asset, whatever a catalog
                    // says of it.
                    _ if call.op == OPERATION => Fault::UseAsset,
                    Some(it) if it.http && !it.kernel_only => Fault::UseAsset,
                    Some(it) if !it.kernel_only => return Ok(FromApp::Op { id, call }),
                    Some(_) | None => Fault::KernelOnly,
                };
                let refusal = self.refuse(id, fault);
                Err(refusal.map_or(Refused::Message(fault), Refused::Request))
            }
            Message::Sub { id, reading } => match self.catalog.stream(&reading.stream) {
                Some(it) if !it.kernel_only => Ok(FromApp::Sub {
                    id,
                    lane: it.lane,
                    reading,
                }),
                Some(_) | None => {
                    let ended = self.end(id, REFUSED);
                    Err(ended.map_or(Refused::Message(Fault::KernelOnly), Refused::Request))
                }
            },
            Message::Asset { id, thread, blob } => Ok(FromApp::Asset { id, thread, blob }),
            Message::Host { id, act } => Ok(FromApp::Host { id, act }),
            Message::Unsub { .. }
            | Message::Credit { .. }
            | Message::Cancel { .. }
            | Message::Draft { .. }
            | Message::Page { .. }
            | Message::Unread { .. } => Err(Refused::Message(Fault::Malformed)),
        }
    }
}

/// The epoch a message names and what it holds, once it is no larger and no
/// deeper than one may be.
fn envelope_of(message: &str) -> Result<(u64, Value), Fault> {
    if message.len() > MAX_ARGS_BYTES + MAX_BESIDE_BYTES {
        return Err(Fault::TooLarge);
    }
    let value = match json::read(message.as_bytes()) {
        Ok(value) if value.depth() <= MAX_MESSAGE_DEPTH => value,
        Ok(_) | Err(json::Unreadable::TooDeep) => return Err(Fault::Unsendable),
        Err(_) => return Err(Fault::Malformed),
    };
    let read = || {
        let fields = Fields::of(&value, "message")?.only("message", &["epoch", "msg"], &[])?;
        let epoch = fields.need("epoch", Value::as_integer)?;
        Ok::<_, Unfit>((epoch, fields.need("msg", Some)?.clone()))
    };
    let (epoch, msg) = read().map_err(|_| Fault::Malformed)?;
    if message.len() > MAX_MESSAGE_BYTES {
        let is_op = msg.get("t").and_then(Value::as_text) == Some("op");
        let args = msg.get("args").map_or(0, |args| json::write(args).len());
        if !is_op || args > MAX_ARGS_BYTES || message.len().saturating_sub(args) > MAX_BESIDE_BYTES
        {
            return Err(Fault::TooLarge);
        }
    }
    Ok((epoch, msg))
}

/// `ToHost`, as it was said.
enum Message {
    Op {
        id: u64,
        call: Call,
    },
    Sub {
        id: u64,
        reading: Reading,
    },
    Unsub {
        id: u64,
    },
    Credit {
        id: u64,
        n: u32,
    },
    Asset {
        id: u64,
        thread: ThreadRef,
        blob: Digest,
    },
    Cancel {
        id: u64,
    },
    Draft {
        draft: String,
    },
    Page {
        place: Whereabouts,
    },
    Unread {
        unread: bool,
    },
    Host {
        id: u64,
        act: HostAct,
    },
}

fn count(value: &Value) -> Option<u32> {
    u32::try_from(value.as_integer()?).ok()
}

/// A place in a stream, by its digits.
fn place(value: &Value) -> Option<u64> {
    let text = value.as_text()?;
    let place: u64 = text.parse().ok()?;
    (place.to_string() == text).then_some(place)
}

fn name(value: &Value) -> Option<String> {
    text(value, MAX_NAME_CHARS).map(str::to_owned)
}

/// A text to be copied. A clipboard ends one at a zero.
pub(crate) fn copied(value: &Value) -> Option<Text> {
    let text = text(value, MAX_COPY_CHARS).filter(|it| !it.contains('\0'))?;
    Some(Text(text.to_owned()))
}

fn args(value: &Value) -> Option<Raw> {
    value.as_object().map(|_| Raw::of(value))
}

fn thread(value: &Value) -> Option<ThreadRef> {
    ThreadRef::parse(value.as_text()?).ok()
}

impl Message {
    fn read(value: &Value) -> Result<Self, Unfit> {
        const WHOLE: &str = "msg";
        let fields = Fields::of(value, WHOLE)?;
        let only = |required: &[&'static str], optional: &[&'static str]| {
            fields.only(WHOLE, required, optional).map(|_| ())
        };
        let id = || fields.need("id", Value::as_integer);
        Ok(match fields.need("t", Value::as_text)? {
            "op" => {
                only(&["t", "id", "op", "args", "idem"], &[])?;
                Self::Op {
                    id: id()?,
                    call: Call {
                        op: fields.need("op", name)?,
                        args: fields.need("args", args)?,
                        idem: fields.need("idem", |it| IdempotencyKey::parse(it.as_text()?))?,
                        confirmation: None,
                    },
                }
            }
            "sub" => {
                only(&["t", "id", "stream", "args", "credit"], &["cursor"])?;
                Self::Sub {
                    id: id()?,
                    reading: Reading {
                        stream: fields.need("stream", name)?,
                        args: fields.need("args", args)?,
                        cursor: fields.may("cursor", place)?,
                        credit: fields.need("credit", count)?,
                    },
                }
            }
            "unsub" => {
                only(&["t", "id"], &[])?;
                Self::Unsub { id: id()? }
            }
            "credit" => {
                only(&["t", "id", "n"], &[])?;
                Self::Credit {
                    id: id()?,
                    n: fields.need("n", count)?,
                }
            }
            "asset" => {
                only(&["t", "id", "thread", "blob"], &[])?;
                Self::Asset {
                    id: id()?,
                    thread: fields.need("thread", thread)?,
                    blob: fields.need("blob", |it| Digest::parse(it.as_text()?).ok())?,
                }
            }
            "cancel" => {
                only(&["t", "id"], &[])?;
                Self::Cancel { id: id()? }
            }
            "draft" => {
                only(&["t", "draft"], &[])?;
                Self::Draft {
                    draft: fields.need("draft", Value::as_text)?.to_owned(),
                }
            }
            "page" => {
                only(&["t", "page"], &["thread"])?;
                let page = fields.need("page", |it| PageName::parse(it.as_text()?))?;
                let thread = fields.may("thread", thread)?;
                if thread.is_some() && page != PageName::THREAD {
                    return Err(Unfit("thread"));
                }
                Self::Page {
                    place: Whereabouts { page, thread },
                }
            }
            "unread" => {
                only(&["t", "unread"], &[])?;
                Self::Unread {
                    unread: fields.need("unread", Value::as_bool)?,
                }
            }
            "host" => {
                only(&["t", "id", "act"], &["arg"])?;
                let act = fields.need("act", Value::as_text)?;
                Self::Host {
                    id: id()?,
                    act: HostAct::read(act, fields.get("arg"))?,
                }
            }
            _ => return Err(Unfit("t")),
        })
    }
}

impl HostAct {
    fn read(act: &str, arg: Option<&Value>) -> Result<Self, Unfit> {
        let unfit = Unfit("arg");
        let form = match act {
            "secret_form" => {
                // A credential by its ID, or a service by the one name of it that is known here: nothing else says what the page is for.
                let of = |it: &str| {
                    let entry = EntryId::parse(it).ok().map(Of::Entry);
                    entry.or_else(|| Service::named(it).map(Of::Service))
                };
                let of = arg.map(|it| it.as_text().and_then(of).ok_or(unfit));
                return Ok(Self::Form(Form::Secret, of.transpose()?));
            }
            "pair_form" => Some(Form::Pair),
            "share_form" => Some(Form::Share),
            "security" => Some(Form::Security),
            _ => None,
        };
        let bare = match act {
            "homes" => Some(Self::Homes),
            "cards" => Some(Self::Cards),
            _ => form.map(|form| Self::Form(form, None)),
        };
        if let Some(bare) = bare {
            return arg.is_none().then_some(bare).ok_or(unfit);
        }
        let arg = arg.ok_or(unfit)?;
        let read = match act {
            "open_link" => arg.as_text().and_then(Page::parse).map(Self::OpenLink),
            "copy" => copied(arg).map(Self::Copy),
            "download" => saved(arg).map(Self::Download),
            "pick" => {
                let fields = Fields::of(arg, "arg")?.only("arg", &["accept", "many"], &[])?;
                let accept = fields.need("accept", |it| {
                    let items = it.as_list().filter(|items| items.len() <= MAX_ACCEPT)?;
                    let entry = |it: &Value| text(it, MAX_ACCEPT_CHARS).map(str::to_owned);
                    items.iter().map(entry).collect()
                })?;
                let many = fields.need("many", Value::as_bool)?;
                Some(Self::Pick { accept, many })
            }
            _ => return Err(Unfit("act")),
        };
        read.ok_or(unfit)
    }
}

fn saved(arg: &Value) -> Option<Saved> {
    let fields = Fields::of(arg, "arg").ok()?;
    match fields.get("kind")?.as_text()? {
        "file" => {
            fields.only("arg", &["kind", "path"], &[]).ok()?;
            Some(Saved::File {
                path: text(fields.get("path")?, MAX_PATH_CHARS)?.to_owned(),
            })
        }
        "attachment" => {
            let all = ["kind", "thread", "message", "index"];
            fields.only("arg", &all, &[]).ok()?;
            Some(Saved::Attachment {
                thread: thread(fields.get("thread")?)?,
                message: MessageId::parse(fields.get("message")?.as_text()?).ok()?,
                index: fields.get("index")?.as_integer()?,
            })
        }
        _ => None,
    }
}

/// Whether what a person picked is within what one `pick` hands over.
pub fn is_within_a_pick(sizes: &[usize]) -> bool {
    sizes.len() <= MAX_PICKED
        && sizes.iter().all(|size| *size <= MAX_PICKED_BYTES)
        && sizes.iter().sum::<usize>() <= MAX_PICKED_TOGETHER
}

#[cfg(test)]
mod tests;
