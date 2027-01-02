// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `host_bridge.json`: what the application may say to its host, and what it
//! is told.

use std::collections::BTreeMap;
use std::sync::Arc;

use prima::identity::grammar::Home;
use prima::op::Lane;
use prima::testkit::{Vectors, cases, integer, own_vectors, text};
use prima::{Activation, GateRejection, SessionId, b64};
use prism_host::Raw;
use prism_host::assets::{Asset, DESK_CACHE_BYTES, MAX_ASSET_BYTES, Media};
use prism_host::bridge::{
    Beside, Bridge, FormEnd, FromApp, HomeSays, HostAct, MAX_ACCEPT, MAX_ARGS_BYTES,
    MAX_BESIDE_BYTES, MAX_COPY_CHARS, MAX_DOWNLOAD_BYTES, MAX_DRAFT_BYTES, MAX_MESSAGE_BYTES,
    MAX_MESSAGE_DEPTH, MAX_PATH_CHARS, MAX_PICKED, MAX_PICKED_BYTES, MAX_PICKED_TOGETHER, Payload,
    Picked, Refused, Reply, Saved, Whereabouts, is_within_a_pick,
};
use prism_host::catalog::Catalog;
use prism_host::commands::Command;
use prism_host::keys::{CardFace, Presence as _};
use prism_host::links::{MAX_ADDRESS_CHARS, Page};
use prism_host::outside::{Clock as _, Now};
use prism_host::realm::{Act, Asker, Homes};
use prism_host::refusals::Fault;
use prism_host::routes::Places;
use prism_host::saving::{name_of, weighs};
use prism_host::sync::State;
use prism_host::system::GUARD_MS;
use prism_host::system::form::{Form, Of};
use prism_host::testkit::{
    CATALOG_DIGEST, FakeClock, FakeDraw, FakeHolder, FakeHome, FakeLockWatch, FakePresence,
    at_the_doors, following, wait_for,
};
use prism_host::transport::{Net, Socket};
use semver::Version;
use serde_json::{Value as Json, json};
use zeroize::Zeroizing;

use crate::{json as read_json, kind_of, spelled, steps};

/// Every fault a host gives itself. One that is added is a row of the
/// vector, and of this.
const FAULTS: [Fault; 15] = [
    Fault::KernelOnly,
    Fault::UseAsset,
    Fault::Malformed,
    Fault::Unsendable,
    Fault::NumberReused,
    Fault::EpochOver,
    Fault::TooLarge,
    Fault::Busy,
    Fault::CardOpen,
    Fault::FormOpen,
    Fault::QuestionOpen,
    Fault::NotGranted,
    Fault::AssetCorrupt,
    Fault::CatalogMismatch,
    Fault::Uncertain,
];

fn fault(reason: &Json) -> Fault {
    let is_it = |fault: &Fault| fault.reason() == text(reason);
    FAULTS.into_iter().find(is_it).expect("a host gives it")
}

/// A bridge in its first session, whose home it agrees with.
fn agreed() -> Bridge {
    let mut bridge = Bridge::new(Catalog::GENERATED);
    assert!(bridge.raise(1).is_empty());
    bridge.enable();
    bridge
}

fn enveloped(msg: &Json) -> String {
    json!({"epoch": 1, "msg": msg}).to_string()
}

const fn lane(lane: Lane) -> &'static str {
    match lane {
        Lane::System => "system",
        Lane::Interactive => "interactive",
        Lane::Bulk => "bulk",
    }
}

/// The generation and the number of a request of the application's.
fn asked(asker: Asker) -> [u64; 2] {
    match asker {
        Asker::App { generation, id, .. } => [generation, id],
        Asker::Form { .. } => panic!("no form asked"),
    }
}

fn act_json(act: &HostAct) -> (&'static str, Option<Json>) {
    match act {
        HostAct::Form(form, of) => {
            let name = match form {
                Form::Secret => "secret_form",
                Form::Pair => "pair_form",
                Form::Share => "share_form",
                Form::Security => "security",
            };
            let arg = of.map(|of| match of {
                Of::Entry(entry) => entry.to_string().into(),
                Of::Service(service) => service.name().into(),
            });
            (name, arg)
        }
        HostAct::Homes => ("homes", None),
        HostAct::Cards => ("cards", None),
        HostAct::OpenLink(page) => ("open_link", Some(page.as_str().into())),
        HostAct::Copy(copied) => ("copy", Some(copied.0.as_str().into())),
        HostAct::Download(Saved::File { path }) => {
            ("download", Some(json!({"kind": "file", "path": path})))
        }
        HostAct::Download(Saved::Attachment {
            thread,
            message,
            index,
        }) => {
            let arg = json!({"kind": "attachment", "thread": thread.to_string(),
                "message": message.to_string(), "index": index});
            ("download", Some(arg))
        }
        HostAct::Pick { accept, many } => ("pick", Some(json!({"accept": accept, "many": many}))),
    }
}

/// The message `said` was, from what the host took of it.
fn msg_of(said: &FromApp) -> Json {
    match said {
        FromApp::Op { id, call } => {
            assert_eq!(call.confirmation, None, "the application names no card");
            json!({"t": "op", "id": id, "op": call.op, "args": read_json(call.args.as_str()),
                "idem": call.idem.as_str()})
        }
        FromApp::Sub { id, reading, .. } => {
            let mut msg = json!({"t": "sub", "id": id, "stream": reading.stream,
                "args": read_json(reading.args.as_str()), "credit": reading.credit});
            if let Some(cursor) = reading.cursor {
                msg["cursor"] = cursor.to_string().into();
            }
            msg
        }
        FromApp::Unsub { id } => json!({"t": "unsub", "id": id}),
        FromApp::Credit { id, n } => json!({"t": "credit", "id": id, "n": n}),
        FromApp::Asset { id, thread, blob } => {
            json!({"t": "asset", "id": id, "thread": thread.to_string(),
                "blob": blob.to_string()})
        }
        FromApp::Cancel { id } => json!({"t": "cancel", "id": id}),
        FromApp::Draft(draft) => json!({"t": "draft", "draft": draft.0}),
        FromApp::Page(Whereabouts { page, thread }) => {
            let mut said = json!({"t": "page", "page": page.name()});
            if let Some(thread) = thread {
                said["thread"] = thread.to_string().into();
            }
            said
        }
        FromApp::Unread(unread) => json!({"t": "unread", "unread": unread}),
        FromApp::Host { id, act } => {
            let (act, arg) = act_json(act);
            let mut msg = json!({"t": "host", "id": id, "act": act});
            if let Some(arg) = arg {
                msg["arg"] = arg;
            }
            msg
        }
    }
}

/// The message the application hears, held to its own framing. Its bytes
/// are where it says, as the vectors write them.
fn heard(payload: &Payload) -> Json {
    fn resolved(value: Json, bytes: &[u8], named: &mut usize) -> Json {
        match value {
            Json::Object(members) if members.contains_key("$bytes") => {
                let part = |at: usize| usize::try_from(integer(&members["$bytes"][at])).unwrap();
                let (offset, length) = (part(0), part(1));
                assert_eq!((members.len(), offset), (1, *named), "each after the last");
                *named += length;
                json!({"$base64": b64::encode(&bytes[offset..offset + length])})
            }
            Json::Object(members) => members
                .into_iter()
                .map(|(name, it)| (name, resolved(it, bytes, named)))
                .collect(),
            Json::Array(items) => items
                .into_iter()
                .map(|it| resolved(it, bytes, named))
                .collect(),
            other => other,
        }
    }
    let message = payload.encode();
    let (length, rest) = message.split_at(4);
    let length = u32::from_be_bytes(length.try_into().unwrap());
    let (json, bytes) = rest.split_at(usize::try_from(length).unwrap());
    let mut named = 0;
    let json = resolved(serde_json::from_slice(json).unwrap(), bytes, &mut named);
    assert_eq!(named, bytes.len(), "every byte is named");
    json
}

/// Whether `heard` is `said`. A refusal the vectors say by its class and its
/// reason alone is in the host's own words.
fn is(heard: &Json, said: &Json) -> bool {
    let mut heard = heard.clone();
    let own = said["msg"]["refusal"].as_object();
    if own.is_some_and(|refusal| refusal.len() == 2)
        && let Some(refusal) = heard.pointer_mut("/msg/refusal")
    {
        let refusal = refusal.as_object_mut().unwrap();
        let words = refusal.remove("message").unwrap();
        assert!(!text(&words).is_empty());
        assert_eq!(refusal.remove("stage").unwrap(), "surface");
    }
    heard == *said
}

fn assert_heard(heard: &[Json], said: &Json, why: &str) {
    let said = said.as_array().unwrap_or_else(|| panic!("{why}: no says"));
    let same = heard.len() == said.len() && heard.iter().zip(said).all(|(one, two)| is(one, two));
    assert!(same, "{why}: the application heard {heard:?}");
}

/// The answer an `ok` of the vectors is.
fn reply_of(ok: &Json) -> Reply {
    let bytes = |it: &Json| b64::decode(text(&it["bytes"]["$base64"])).unwrap();
    let (name, held) = ok.as_object().unwrap().iter().next().unwrap();
    match name.as_str() {
        "state" => Reply::Form(match text(held) {
            "done" => FormEnd::Done,
            "signing" => FormEnd::Signing,
            "closed" => FormEnd::Closed,
            other => panic!("{other}"),
        }),
        "shown" => Reply::Shown,
        "opened" => Reply::Opened,
        "copied" => Reply::Copied,
        "saved" => Reply::Saved,
        "cancelled" => Reply::Cancelled,
        "picked" => {
            let file = |it: &Json| Picked {
                name: text(&it["name"]).to_owned(),
                bytes: bytes(it),
            };
            Reply::Picked(cases(held).iter().map(file).collect())
        }
        _ => {
            assert_eq!(ok["media"], Media::Png.name(), "{ok}");
            Reply::Asset(Asset {
                media: Media::Png,
                bytes: bytes(ok).into(),
            })
        }
    }
}

fn vectors() -> Vectors {
    own_vectors("host_bridge")
}

#[test]
fn a_host_counts_and_refuses_as_the_vector_says() {
    let vectors = vectors();
    let read = [
        "catalog",
        "limits",
        "refusals",
        "taken",
        "malformed",
        "unread",
        "sizes",
        "picks",
        "saves",
        "sites",
        "answers",
        "framing",
        "exchanges",
        "homes",
        "generations",
    ];
    vectors.assert_sections(&read, &[]);
    let limits = vectors.section("limits");
    let counts = json!({
        "message_bytes": MAX_MESSAGE_BYTES,
        "message_depth": MAX_MESSAGE_DEPTH,
        "args_bytes": MAX_ARGS_BYTES,
        "beside_bytes": MAX_BESIDE_BYTES,
        "draft_bytes": MAX_DRAFT_BYTES,
        "address_chars": MAX_ADDRESS_CHARS,
        "copy_chars": MAX_COPY_CHARS,
        "path_chars": MAX_PATH_CHARS,
        "accept": MAX_ACCEPT,
        "download_bytes": MAX_DOWNLOAD_BYTES,
        "asset_bytes": MAX_ASSET_BYTES,
        "picked": MAX_PICKED,
        "picked_bytes": MAX_PICKED_BYTES,
        "picked_together_bytes": MAX_PICKED_TOGETHER,
    });
    assert_eq!(*limits, counts);

    let refusals = vectors.cases("refusals");
    assert_eq!(refusals.len(), FAULTS.len());
    for (case, fault) in refusals.iter().zip(FAULTS) {
        assert_eq!(case["reason"], fault.reason());
        let rejection = fault.rejection();
        let class = serde_json::to_value(rejection.refusal().class).unwrap();
        assert_eq!(case["class"], class, "{}", case["reason"]);
        assert_eq!(rejection.refusal().reason.as_str(), fault.reason());
        if let Some(message) = case.get("message") {
            assert_eq!(*message, *rejection.refusal().message);
        }
    }

    let catalog = vectors.section("catalog");
    for (name, says) in catalog["operations"].as_object().unwrap() {
        let declared = Catalog::GENERATED.operation(name).expect(name);
        let door = if declared.http { "http" } else { "sync" };
        let says_it = json!({"kernel_only": declared.kernel_only, "door": door});
        assert_eq!(*says, says_it, "{name}");
    }
    for (name, says) in catalog["streams"].as_object().unwrap() {
        let declared = Catalog::GENERATED.stream(name).expect(name);
        let says_it = json!({"kernel_only": declared.kernel_only, "lane": lane(declared.lane)});
        assert_eq!(*says, says_it, "{name}");
    }
    for case in vectors.cases("picks") {
        let sizes: Vec<usize> = serde_json::from_value(case["sizes"].clone()).unwrap();
        assert_eq!(
            is_within_a_pick(&sizes),
            case["handed_over"],
            "{}",
            case["why"]
        );
    }
    for case in vectors.cases("saves") {
        let path = case["path"].as_str().unwrap();
        assert_eq!(case["name"], name_of(path), "{path}");
        assert_eq!(case["weighs"], weighs(case["size"].as_u64().unwrap()));
    }
    for case in vectors.cases("sites") {
        let url = case["url"].as_str().unwrap();
        assert_eq!(Page::parse(url).unwrap().site(), case["site"], "{url}");
    }
}

#[test]
fn a_message_is_taken_whole_or_is_none() {
    let vectors = vectors();
    let streams = &vectors.section("catalog")["streams"];
    for case in vectors.cases("taken") {
        let taken = agreed().receive(&enveloped(&case["msg"]));
        let Ok(Some(said)) = taken else {
            panic!("{}: {taken:?}", case["why"]);
        };
        assert_eq!(msg_of(&said), case["msg"], "{}", case["why"]);
        if let FromApp::Sub { lane: on, .. } = said {
            assert_eq!(streams[text(&case["msg"]["stream"])]["lane"], lane(on));
        }
    }
    let first = vectors.cases("taken")[0]["msg"].clone();
    for case in vectors.cases("malformed") {
        let mut bridge = agreed();
        let refused = bridge.receive(&enveloped(&case["msg"]));
        let malformed = Err(Refused::Message(Fault::Malformed));
        assert_eq!(refused, malformed, "{}", case["why"]);
        // It brought no number: the first is still to come.
        assert!(
            bridge.receive(&enveloped(&first)).is_ok(),
            "{}",
            case["why"]
        );
    }
    for case in vectors.cases("unread") {
        let refused = agreed().receive(text(&case["text"]));
        let expected = Err(Refused::Message(fault(&case["refusal"])));
        assert_eq!(refused, expected, "{}", case["why"]);
    }
}

/// The text `msg` is said in, once it is made as large as `fill` says.
fn filled(msg: &Json, fill: &Json) -> String {
    let at = text(&fill["at"]);
    let size = |name: &str| Some(usize::try_from(integer(fill.get(name)?)).unwrap());
    let mut msg = msg.clone();
    if let Some(depth) = size("depth") {
        // The envelope, and each object the place is within.
        let above = at.matches('/').count() + 1;
        let nested = (above..depth).fold(json!(1), |held, _| json!({"a": held}));
        *msg.pointer_mut(at).unwrap() = nested;
        return enveloped(&msg);
    }
    let held = text(msg.pointer(at).unwrap()).to_owned();
    let count = if let Some(chars) = size("chars") {
        chars - held.chars().count()
    } else if let Some(bytes) = size("args_bytes") {
        bytes - msg["args"].to_string().len()
    } else {
        size("message_bytes").unwrap() - enveloped(&msg).len()
    };
    let of = fill.get("of").map_or("a", text);
    *msg.pointer_mut(at).unwrap() = (held + &of.repeat(count)).into();
    let message = enveloped(&msg);
    let beside = message.len() - msg.get("args").map_or(0, |args| args.to_string().len());
    let spaces = size("beside_bytes").map_or(0, |bytes| bytes - beside);
    " ".repeat(spaces) + &message
}

#[test]
fn a_message_has_its_bounds() {
    for case in vectors().cases("sizes") {
        let message = filled(&case["msg"], &case["fill"]);
        let came = agreed().receive(&message).map(|said| said.is_some());
        let expected = match case.get("refusal") {
            Some(reason) => Err(Refused::Message(fault(reason))),
            None => Ok(true),
        };
        assert_eq!(came, expected, "{}: {}", case["why"], case["fill"]);
    }
}

#[test]
fn an_answer_has_its_bytes_beside_it() {
    let vectors = vectors();
    for case in vectors.cases("answers") {
        let mut bridge = agreed();
        assert!(bridge.receive(&enveloped(&case["msg"])).is_ok());
        let id = integer(&case["msg"]["id"]);
        let payload = bridge.reply(id, &reply_of(&case["ok"])).unwrap();
        let ret = json!({"epoch": 1, "msg": {"t": "ret", "id": id, "ok": case["ok"]}});
        assert_eq!(heard(&payload), ret, "{}", case["why"]);
    }
    for case in vectors.cases("framing") {
        let payload = Payload {
            json: text(&case["json"]).to_owned(),
            bytes: b64::decode(text(&case["bytes"])).unwrap(),
        };
        let message = b64::encode(&payload.encode());
        assert_eq!(message, text(&case["message"]), "{}", case["why"]);
    }
}

/// What comes of a message the application says in `step`.
fn says(bridge: &mut Bridge, step: &Json, why: &str) {
    let said = &step["app"];
    let came = bridge.receive(&said.to_string());
    if let Some(reason) = step.get("refusal") {
        assert_eq!(came, Err(Refused::Message(fault(reason))), "{why}");
    } else if step.get("says").is_some() {
        let Err(Refused::Request(payload)) = came else {
            panic!("{why}: {came:?}");
        };
        assert_heard(&[heard(&payload)], &step["says"], why);
    } else {
        match (text(&step["gives"]), came) {
            ("dropped", Ok(None)) => {}
            ("taken", Ok(Some(taken))) => assert_eq!(msg_of(&taken), said["msg"], "{why}"),
            (_, came) => panic!("{why}: {came:?}"),
        }
    }
}

/// What the home of `bridge` does of a request, as its host passes it on.
fn from_home(bridge: &mut Bridge, it: &'static Json) -> Option<Payload> {
    let raw = |value: &Json| Raw::parse(&value.to_string()).unwrap();
    let (does, id) = kind_of(it, &["answers", "item", "ends"]);
    let id = integer(id);
    match does {
        "answers" => {
            let answer = match it.get("ok") {
                Some(ok) => Ok(raw(ok)),
                None => {
                    let refusal: GateRejection = spelled(&it["refusal"]);
                    assert_eq!(refusal.card(), None, "a host holds a call that has a card");
                    Err(refusal)
                }
            };
            bridge.answer(id, &answer)
        }
        "item" => bridge.item(id, text(&it["seq"]).parse().unwrap(), &raw(&it["data"])),
        _ => bridge.end(id, text(&it["reason"])),
    }
}

#[test]
fn an_exchange_goes_as_it_is_written() {
    const HAPPENS: [&str; 6] = ["app", "session", "agrees", "shut", "home", "host"];
    for exchange in vectors().cases("exchanges") {
        let mut bridge = Bridge::new(Catalog::GENERATED);
        for (why, step) in steps(exchange) {
            let told = match kind_of(step, &HAPPENS) {
                ("app", _) => {
                    says(&mut bridge, step, &why);
                    continue;
                }
                ("agrees", _) => {
                    bridge.enable();
                    continue;
                }
                ("shut", reason) => {
                    bridge.shut(fault(reason));
                    continue;
                }
                ("session", epoch) => bridge.raise(integer(epoch)),
                ("home", it) => from_home(&mut bridge, it).into_iter().collect(),
                (_, it) => {
                    let reply = reply_of(&it["ok"]);
                    let ret = bridge.reply(integer(&it["answers"]), &reply);
                    ret.into_iter().collect()
                }
            };
            let told: Vec<Json> = told.iter().map(heard).collect();
            assert_heard(&told, &step["says"], &why);
        }
    }
}

/// A home as the application is told it, in each state there is.
#[test]
fn a_home_is_told_by_its_state() {
    let vectors = vectors();
    let home = &vectors.cases("homes")[0];
    for state in [
        State::Live,
        State::Lost,
        State::Locked,
        State::KeyLocked,
        State::Mismatch,
        State::SignedOut,
    ] {
        let says = HomeSays {
            origin: text(&home["origin"]),
            name: text(&home["name"]),
            activation: Some(Activation::parse(text(&home["activation"])).unwrap()),
            state,
        };
        let mut told = home.clone();
        told["epoch"] = 1.into();
        told["state"] = state.name().into();
        assert_eq!(
            heard(&agreed().home(&says, Beside::default())),
            json!({"t": "home", "home": told})
        );
    }
}

/// A native host with every home of the vectors live, and what is on the
/// other side of it.
struct Host {
    homes: Homes,
    clock: Arc<FakeClock>,
    presence: FakePresence,
    /// Each generation's application, and what it was told.
    told: Vec<(u64, Json)>,
    /// What each home was sent.
    sent: Vec<(Home, Json)>,
    /// What the device was to do for a request.
    did: Vec<Json>,
    /// The last presentation's token, the last prompt, and the instance of
    /// the system document.
    token: String,
    arm: u64,
    prompt: Option<CardFace>,
    instance: u64,
    /// The generation that is there.
    generation: u64,
    /// Each home's end of the device's channel, and its last `/sync`.
    doors: BTreeMap<String, FakeHome>,
    sockets: BTreeMap<String, Socket>,
}

fn origin(json: &Json) -> Home {
    Home::parse(text(json)).unwrap()
}

impl Host {
    fn new(vectors: &Vectors) -> Self {
        let watch = Arc::new(FakeLockWatch::unlocked());
        let holder = Arc::new(FakeHolder::new([3; 32], watch.clone()));
        let keys = prism_host::testkit::signed_in(&holder, &watch);
        let key = holder.key();
        let homes = Homes::new(
            Catalog::GENERATED,
            Version::new(2, 1, 0),
            Arc::new(FakeDraw::default()),
            keys,
            following(&holder, true),
            "Laptop",
            DESK_CACHE_BYTES,
        );
        let clock = Arc::new(FakeClock::at(1_000));
        let mut host = Self {
            homes,
            presence: FakePresence::new(clock.clone()),
            clock,
            did: Vec::new(),
            token: String::new(),
            arm: 0,
            prompt: None,
            instance: 0,
            told: Vec::new(),
            sent: Vec::new(),
            generation: 0,
            doors: BTreeMap::new(),
            sockets: BTreeMap::new(),
        };
        for (nth, home) in (1..).zip(vectors.cases("homes")) {
            let at = origin(&home["origin"]);
            let door = FakeHome::new(at.clone(), key);
            let known = Some(door.known());
            let met = door.met(host.now().wall);
            host.doors.insert(at.as_str().to_owned(), door);
            let enrolled =
                host.homes
                    .enroll(at.clone(), Places::default(), text(&home["name"]), known);
            assert_eq!(enrolled, Ok(()));
            let acts = host.homes.connect(&at, None, host.now()).unwrap();
            host.done(acts);
            let acts = host
                .homes
                .opened(&at, host.sockets[at.as_str()], met, host.now());
            host.done(acts);
            host.brings(
                &at,
                &json!({"t": "ready", "activation": home["activation"],
                    "session_id": SessionId::mint(1, [nth; 10]).to_string(),
                    "session_expires": 1, "app": "", "catalog": CATALOG_DIGEST,
                    "release": "2.1.0"}),
            );
        }
        host
    }

    fn now(&self) -> Now {
        self.clock.now()
    }

    /// Does what a platform does of `acts`. Its windows come and go, and it
    /// says so once all of them are done.
    fn done(&mut self, acts: Vec<Act>) {
        let mut windows = Vec::new();
        let now = self.now();
        for act in at_the_doors(&mut self.homes, &mut self.doors, acts, now) {
            match act {
                Act::ToMain {
                    generation,
                    payload,
                } => self.told.push((generation, heard(&payload))),
                Act::Net {
                    home,
                    net: Net::Dial(socket),
                } => {
                    self.sockets.insert(home.as_str().to_owned(), socket);
                }
                Act::Net {
                    home,
                    net: Net::Send(_, sent),
                } => self.sent.push((home, read_json(&sent.0))),
                Act::CreateMain { generation, .. } => self.generation = generation,
                Act::DestroyMain { .. } | Act::CreateSystem { .. } | Act::DestroySystem { .. } => {
                    windows.push(act);
                }
                Act::Copy { asker, text } => {
                    self.did.push(json!({"copy": text.0, "for": asked(asker)}))
                }
                Act::ToSystem { told, .. } => {
                    let told = read_json(&told.write());
                    if let Some(token) = told.pointer("/showing/token") {
                        self.token = text(token).to_owned();
                    }
                    if let Some(nth) = told.get("nth") {
                        self.arm = integer(nth);
                    }
                }
                Act::Prompt(face) => self.prompt = Some(face),
                Act::Net { .. }
                | Act::Keep(_)
                | Act::Unread(_)
                | Act::Calls(_)
                | Act::Counts(_) => {}
                other => panic!("{other:?}"),
            }
        }
        for window in windows {
            let now = self.now();
            let acts = match window {
                Act::DestroyMain { generation, .. } => self.homes.main_gone(generation, now),
                Act::CreateSystem { instance } => {
                    self.instance = instance;
                    let mut acts = self.homes.is_come(true, now);
                    acts.extend(self.homes.system_listen(instance, now));
                    acts
                }
                Act::DestroySystem { instance } => self.homes.system_gone(instance, now),
                other => panic!("{other:?}"),
            };
            self.done(acts);
        }
    }

    /// The person signs the card they are shown, and is there for it.
    fn signs(&mut self) {
        self.clock.pass(GUARD_MS);
        let acts = self.homes.tick(self.now());
        self.done(acts);
        let verdict =
            json!({"t": "verdict", "token": self.token, "arm": self.arm, "verdict": "sign"});
        let verdict = Zeroizing::new(verdict.to_string());
        let (command, now) = (Command::SystemVerdict, self.now());
        let acts = self
            .homes
            .system_respond(self.instance, command, verdict, now);
        self.done(acts);
        let face = self.prompt.take().expect("a prompt is out");
        let presence = wait_for(self.presence.confirm(&face));
        let acts = self.homes.decided(face.decision, presence, now);
        self.done(acts);
    }

    fn brings(&mut self, home: &Home, frame: &Json) {
        let socket = self.sockets[home.as_str()];
        let acts = self
            .homes
            .text(home, socket, &frame.to_string(), self.now());
        self.done(acts);
    }

    /// The last frame `home` was sent of which `is_it`.
    fn last(&self, home: &Home, is_it: impl Fn(&Json) -> bool) -> &Json {
        let its = self.sent.iter().rev().filter(|(to, _)| to == home);
        let mut its = its.map(|(_, frame)| frame).filter(|frame| is_it(frame));
        its.next().expect("the home was sent one")
    }
}

#[test]
fn a_generation_is_one_homes_and_is_over_with_it() {
    const HAPPENS: [&str; 7] = [
        "shows", "posts", "listens", "answers", "card", "signs", "did",
    ];
    let vectors = vectors();
    for exchange in vectors.cases("generations") {
        let mut host = Host::new(&vectors);
        for (why, step) in steps(exchange) {
            host.told.clear();
            host.did.clear();
            let calls = |host: &Host| {
                let is_call = |(_, frame): &&(Home, Json)| frame["t"] == "call";
                host.sent.iter().filter(is_call).count()
            };
            let before = calls(&host);
            let mut called = 0;
            match kind_of(step, &HAPPENS) {
                ("shows", home) => {
                    let acts = host.homes.show(&origin(home), host.now());
                    host.done(acts);
                    assert_eq!(step["generation"], host.generation, "{why}");
                    let now = host.now();
                    let acts = host.homes.bridge_listen(host.generation, now).unwrap();
                    host.done(acts);
                }
                ("posts", message) => {
                    let (generation, now) = (integer(&step["generation"]), host.now());
                    let posted = host
                        .homes
                        .bridge_post(generation, &message.to_string(), now);
                    let refused = step.get("refusal").map(fault);
                    assert_eq!(posted.as_ref().err().copied(), refused, "{why}");
                    host.done(posted.unwrap_or_default());
                    if let Some(home) = step.get("calls") {
                        let call = host.last(&origin(home), |frame| frame["t"] == "call");
                        for name in ["op", "args", "idem"] {
                            assert_eq!(call[name], message["msg"][name], "{why}");
                        }
                        assert_eq!(call.get("confirmation"), None, "{why}");
                        called = 1;
                    }
                }
                ("listens", generation) => {
                    let now = host.now();
                    let listened = host.homes.bridge_listen(integer(generation), now);
                    let refused = step.get("refusal").map(fault);
                    assert_eq!(listened.as_ref().err().copied(), refused, "{why}");
                    host.done(listened.unwrap_or_default());
                }
                ("answers", home) => {
                    let home = origin(home);
                    let id = &host.last(&home, |frame| frame["t"] == "call")["id"];
                    let (name, came) = kind_of(step, &["ok", "refusal"]);
                    let mut ret = json!({"t": "ret", "id": id});
                    ret[name] = came.clone();
                    host.brings(&home, &ret);
                    if let Some(again) = step.get("repeats") {
                        let call = host.last(&home, |frame| frame["t"] == "call");
                        for name in ["op", "args", "idem", "confirmation"] {
                            assert_eq!(call[name], again[name], "{why}");
                        }
                        called = 1;
                    }
                }
                ("signs", home) => {
                    host.signs();
                    let call = host.last(&origin(home), |frame| frame["t"] == "call");
                    assert_eq!(call["op"], "system.settle", "{why}");
                    let mut args = call["args"].clone();
                    let signed = args.as_object_mut().unwrap().remove("signed");
                    assert!(!text(&signed.unwrap()).is_empty(), "{why}");
                    assert_eq!(args, step["settles"], "{why}");
                    called = 1;
                }
                ("did", asker) => {
                    let asker = Asker::App {
                        generation: integer(&asker[0]),
                        load: 0,
                        id: integer(&asker[1]),
                    };
                    let acts = host.homes.replied(asker, Ok(reply_of(&step["ok"])));
                    host.done(acts);
                }
                (_, home) => {
                    let home = origin(home);
                    let id = &host.last(&home, |frame| frame["stream"] == "system.cards")["id"];
                    let item = json!({"t": "ev", "id": id, "seq": 1, "data": step["record"]});
                    host.brings(&home, &item);
                }
            }
            assert_eq!(
                calls(&host) - before,
                called,
                "{why}: no other home is asked"
            );
            let does = step.get("does").cloned().unwrap_or(json!([]));
            assert_eq!(Json::from(host.did.clone()), does, "{why}");
            let generation = host.generation;
            assert!(host.told.iter().all(|(to, _)| *to == generation), "{why}");
            let told: Vec<Json> = host.told.iter().map(|(_, it)| it.clone()).collect();
            assert_heard(&told, step.get("says").unwrap_or(&json!([])), &why);
        }
    }
}
