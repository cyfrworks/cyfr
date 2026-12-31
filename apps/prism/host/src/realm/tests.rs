// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use std::collections::VecDeque;

use prima::digest::Digest;
use prima::testkit::{own_vectors, text};
use prima::{Reason, Refusal};
use serde_json::{Value as Json, json};

use super::*;
use crate::keys::Presence as _;
use crate::outside::{Clock as _, Millis};
use crate::signin::{ATTEMPT_MS, Directory};
use crate::system::GUARD_MS;
use crate::testkit::{
    CATALOG_DIGEST, FakeClock, FakeDraw, FakeHolder, FakeLockWatch, FakeLog, FakePresence,
    FakeTransport, Holds, confirm_signing, following, wait_for,
};
use crate::wire::Text;

const ACT: &str = "act_01a09fee-045b-770b-b745-a62792bb8800";
const OTHER_ACT: &str = "act_01a09fee-07cc-791f-a598-e7f90608c9e2";
const THREAD: &str = "thr_01a09fee-045b-770b-b745-a62792bb8798";

fn origin(name: &str) -> Home {
    Home::parse(&format!("https://{name}.example")).unwrap()
}

/// A session of a home: the first, or a later one.
fn session(nth: u8) -> String {
    SessionId::mint(1, [nth; 10]).to_string()
}

/// The homes of a device, and how its app stands.
fn homes_of(keys: Keys, sign_in: SignIn) -> Homes {
    let draw = Arc::new(FakeDraw::default());
    let release = Version::new(2, 1, 0);
    let room = assets::DESK_CACHE_BYTES;
    Homes::new(
        Catalog::GENERATED,
        release,
        draw,
        keys,
        sign_in,
        "Laptop",
        room,
    )
}

/// A client enrolled at two homes, the network and windows it is on, and the
/// person at it.
struct App {
    homes: Homes,
    net: FakeTransport,
    clock: Arc<FakeClock>,
    watch: Arc<FakeLockWatch>,
    holder: Arc<FakeHolder>,
    presence: FakePresence,
    /// What each home was sent and has not answered, in order.
    sent: BTreeMap<&'static str, VecDeque<Json>>,
    posts: VecDeque<(Home, Post)>,
    /// What each generation of the application was told.
    told: Vec<(u64, Json)>,
    /// What the last presentation was, and its token.
    shown: Json,
    prompts: Vec<CardFace>,
    /// What else there was to do, each in a word.
    did: Vec<String>,
}

impl App {
    fn new() -> Self {
        let clock = Arc::new(FakeClock::at(1_000));
        let watch = Arc::new(FakeLockWatch::unlocked());
        let holder = Arc::new(FakeHolder::new([3; 32], watch.clone()));
        let keys = Keys::new(holder.clone(), watch.clone(), Box::new(|_| ()));
        let mut homes = homes_of(keys, following(&holder, true));
        for name in ["alice", "bob"] {
            homes.enroll(origin(name), name, "alice@account").unwrap();
        }
        Self {
            homes,
            net: FakeTransport::default(),
            presence: FakePresence::new(clock.clone()),
            clock,
            watch,
            holder,
            sent: BTreeMap::from([("alice", VecDeque::new()), ("bob", VecDeque::new())]),
            posts: VecDeque::new(),
            told: Vec::new(),
            shown: Json::Null,
            prompts: Vec::new(),
            did: Vec::new(),
        }
    }

    /// Both homes live, and the application shown alice's.
    fn live() -> Self {
        let mut app = Self::new();
        for name in ["alice", "bob"] {
            app.connects(name, ACT, 1);
        }
        app.shows("alice");
        app.told.clear();
        app.did.clear();
        app
    }

    fn now(&self) -> Now {
        self.clock.now()
    }

    fn done(&mut self, acts: Vec<Act>) {
        for act in acts {
            let word = match act {
                Act::Net { home, net } => {
                    net.carry(&home, &self.net);
                    continue;
                }
                Act::ToMain {
                    generation,
                    payload,
                } => {
                    let said = serde_json::from_str(&payload.json).unwrap();
                    self.told.push((generation, said));
                    continue;
                }
                Act::CreateSystem { instance } => {
                    let now = self.now();
                    let acts = self.homes.system_listen(instance, now);
                    self.done(acts);
                    continue;
                }
                Act::ToSystem { told, .. } => {
                    let told: Json = serde_json::from_str(&told.write()).unwrap();
                    if told.get("showing").is_some() {
                        self.shown = told;
                    } else if told["t"] == "say" {
                        self.did.push(format!("say {}", told["refusal"]["reason"]));
                    }
                    continue;
                }
                Act::Prompt(face) => {
                    self.prompts.push(face);
                    continue;
                }
                Act::CreateMain { generation, home } => {
                    format!("create {generation} {}", home.host())
                }
                Act::DestroyMain { generation, .. } => format!("destroy {generation}"),
                // The platform says so.
                Act::DestroySystem { instance } => {
                    let now = self.now();
                    let acts = self.homes.system_gone(instance, now);
                    self.done(acts);
                    continue;
                }
                Act::Unmade { webview } => format!("unmade {webview}"),
                Act::SignIn(act) => match act {
                    signin::Act::Keep(_) => "keep".to_owned(),
                    signin::Act::Forget => "forget".to_owned(),
                    signin::Act::Remember(it) => format!("remember {}", it.signed_in),
                    signin::Act::Open(_) => "open".to_owned(),
                    signin::Act::Read(_) => "read".to_owned(),
                    signin::Act::SignedIn(_) => "signed in".to_owned(),
                    signin::Act::Show(_) => panic!("it is shown here"),
                },
                Act::Update(version) => format!("update {version}"),
                Act::StopUpdate => "stop update".to_owned(),
                Act::CopyCommand { command, .. } => format!("copy {command}"),
                Act::Provider(page) => format!("provider {}", page.host()),
                Act::Redeem(it) => format!("redeem {}", it.home.host()),
                Act::NotFinished => "not finished".to_owned(),
                Act::Quit { failed } => format!("quit{}", if failed { " failed" } else { "" }),
                Act::EndPrompt(_) => "end prompt".to_owned(),
                Act::Compose { form, .. } => format!("compose {form:?}"),
                Act::Copy { .. } => "copy".to_owned(),
                Act::Save { saved, .. } => format!("save {saved:?}"),
                Act::Pick { accept, many, .. } => format!("pick {accept:?} {many}"),
                Act::Agreed { .. } => "agreed".to_owned(),
                Act::Browse { page, .. } => format!("browse {}", page.host()),
                Act::GiveUp { .. } => "give up".to_owned(),
                Act::Unread(unread) => format!("unread {unread}"),
                Act::Submitted { submit, .. } => format!("submitted {submit:?}"),
                Act::Mismatch { older, .. } => format!("mismatch {older:?}"),
                Act::Revoked { reason, .. } => format!("revoked {reason}"),
            };
            self.did.push(word);
        }
        for (home, net) in self.net.taken() {
            let name = home.host().split('.').next().unwrap().to_owned();
            match net {
                Net::Send(Text(text)) => {
                    let frame = serde_json::from_str(&text).unwrap();
                    self.sent.get_mut(&*name).unwrap().push_back(frame);
                }
                Net::Post(post) => self.posts.push_back((home, post)),
                Net::Abort(errand) => {
                    self.posts.retain(|(_, post)| post.errand != errand);
                    self.did.push("abort".to_owned());
                }
                Net::Renew => self.did.push(format!("renew {}", home.host())),
                Net::Dial | Net::Close => {}
            }
        }
    }

    fn did(&mut self) -> Vec<String> {
        std::mem::take(&mut self.did)
    }

    /// What the application was told since, by any generation.
    fn told(&mut self) -> Vec<Json> {
        std::mem::take(&mut self.told)
            .into_iter()
            .map(|(_, it)| it)
            .collect()
    }

    fn says(&mut self, name: &str, frame: &Json) {
        let now = self.now();
        let acts = self.homes.text(&origin(name), &frame.to_string(), now);
        self.done(acts);
    }

    fn connects(&mut self, name: &str, activation: &str, nth: u8) {
        self.connects_as(name, activation, nth, "2.1.0");
    }

    /// The same, of a home that is of this release.
    fn connects_as(&mut self, name: &str, activation: &str, nth: u8, release: &str) {
        let now = self.now();
        let acts = self.homes.connect(&origin(name), now).unwrap();
        self.done(acts);
        let acts = self.homes.opened(&origin(name), now);
        self.done(acts);
        self.says(
            name,
            &json!({"t": "ready", "activation": activation,
            "session_id": session(nth), "session_expires": 1, "app": "",
            "catalog": CATALOG_DIGEST, "release": release}),
        );
    }

    /// Loses a home and has it back at once.
    fn reconnects(&mut self, name: &str, activation: &str, nth: u8) {
        let now = self.now();
        let acts = self.homes.closed(&origin(name), now);
        self.done(acts);
        self.sent.get_mut(name).unwrap().clear();
        let acts = self.homes.wake(now);
        self.done(acts);
        self.connects(name, activation, nth);
    }

    /// Shows a home, from having the WebView made to its document listening.
    fn shows(&mut self, name: &str) {
        let now = self.now();
        let before = self.homes.generation;
        let acts = self.homes.show(&origin(name), now);
        self.done(acts);
        if let Main::Going { generation, .. } = self.homes.main {
            let acts = self.homes.main_gone(generation, now);
            self.done(acts);
        }
        assert_eq!(self.homes.generation, before + 1);
        self.listens();
    }

    fn listens(&mut self) {
        let acts = self
            .homes
            .bridge_listen(self.homes.generation, self.now())
            .unwrap();
        self.done(acts);
    }

    fn posts_as(&mut self, generation: u64, epoch: u64, msg: &Json) -> Result<(), Fault> {
        let now = self.now();
        let message = json!({"epoch": epoch, "msg": msg}).to_string();
        let acts = self.homes.bridge_post(generation, &message, now)?;
        self.done(acts);
        Ok(())
    }

    fn app(&mut self, msg: &Json) {
        let epoch = self.homes.realm().unwrap().bridge.epoch();
        self.posts_as(self.homes.generation, epoch, msg).unwrap();
    }

    /// The last frame of `kind` a home was sent.
    fn frame(&mut self, name: &str, kind: &str) -> Json {
        let sent = self.sent.get_mut(name).unwrap();
        let at = sent.iter().rposition(|it| it["t"] == kind);
        sent.remove(at.unwrap_or_else(|| panic!("no {kind}: {sent:?}")))
            .unwrap()
    }

    /// The home answers the last call it was sent, of this operation.
    fn answers(&mut self, name: &str, op: &str, answer: &Json) -> Json {
        let call = self.frame(name, "call");
        assert_eq!(call["op"], op);
        let mut ret = json!({"t": "ret", "id": call["id"]});
        for (member, value) in answer.as_object().unwrap() {
            ret[member] = value.clone();
        }
        self.says(name, &ret);
        call
    }

    /// Whoever has the number of the cards' stream sends one.
    fn card(&mut self, name: &str, card: &Json) {
        let sub = self.sent[name]
            .iter()
            .rev()
            .find(|it| it["stream"] == CARDS)
            .unwrap_or_else(|| panic!("{name}'s cards are read"));
        let ev = json!({"t": "ev", "id": sub["id"], "seq": 1, "data": card});
        self.says(name, &ev);
    }

    fn pass(&mut self, ms: Millis) {
        self.clock.pass(ms);
        let now = self.now();
        let acts = self.homes.tick(now);
        self.done(acts);
    }

    fn responds(&mut self, command: Command, mut message: Json) {
        self.pass(GUARD_MS);
        message["token"] = self.shown["showing"]["token"].clone();
        let (instance, now) = (self.homes.surface.instance().unwrap(), self.now());
        let text = Zeroizing::new(message.to_string());
        let acts = self.homes.system_respond(instance, command, text, now);
        self.done(acts);
    }

    fn verdict(&mut self, verdict: &str) {
        self.responds(
            Command::SystemVerdict,
            json!({"t": "verdict", "verdict": verdict}),
        );
    }

    fn submits(&mut self, submit: &Json) {
        self.responds(
            Command::SystemSubmit,
            json!({"t": "submit", "submit": submit}),
        );
    }

    fn attends(&mut self) {
        let face = self.prompts.pop().expect("a prompt is out");
        let presence = wait_for(self.presence.confirm(&face));
        let now = self.now();
        let acts = self.homes.decided(face.decision, presence, now);
        self.done(acts);
    }
}

fn card_id(nth: u8) -> CardId {
    CardId::mint(1, [nth; 10])
}

fn line(nth: u8) -> Json {
    json!({"card": card_id(nth).to_string(), "revision": 0, "kind": "line", "state": "open",
        "title": "Send a request", "facts": [], "verdicts": ["deny", "allow_once"]})
}

fn confirmation(name: &str, nth: u8) -> Json {
    let signing = confirm_signing(&origin(name), "Store", nth);
    json!({"card": card_id(nth).to_string(), "revision": 0, "kind": "fresh_confirmation",
        "state": "open", "title": "Store this credential", "facts": [],
        "verdicts": ["cancel", "sign"], "signing": signing})
}

fn needs(nth: u8) -> Json {
    json!({"refusal": GateRejection::confirm(card_id(nth))})
}

fn op(id: u64, name: &str) -> Json {
    json!({"t": "op", "id": id, "op": name, "args": {"thread": THREAD}, "idem": format!("k{id}")})
}

fn sub(id: u64, stream: &str) -> Json {
    json!({"t": "sub", "id": id, "stream": stream, "args": {"thread": THREAD}, "credit": 8})
}

fn host(id: u64, act: &str) -> Json {
    json!({"t": "host", "id": id, "act": act})
}

#[test]
fn the_application_is_told_its_home_and_no_other() {
    let mut app = App::new();
    app.shows("alice");
    let home = |epoch: u64, state: &str, activation: &str| {
        json!({"t": "home", "home": {"origin": "https://alice.example", "name": "alice",
            "epoch": epoch, "activation": activation, "state": state}})
    };
    let quiet = json!({"t": "sys_state", "open": false, "waiting": 0});
    assert_eq!(app.told(), [home(0, "lost", ""), quiet]);
    let generation = app.homes.generation;
    assert_eq!(
        app.posts_as(generation, 0, &op(1, "message.send")),
        Err(Fault::EpochOver)
    );
    app.connects("bob", ACT, 1);
    app.card("bob", &line(1));
    // Bob's home, its state and its card are nobody's here: only that the
    // host is asking something is said.
    let asking = json!({"t": "sys_state", "open": true, "waiting": 0});
    assert_eq!(app.told(), [asking]);
    app.connects("alice", ACT, 1);
    assert_eq!(app.told(), [home(1, "live", ACT)]);
    app.app(&op(1, "message.send"));
    let call = app.answers("alice", "message.send", &json!({"ok": {"sent": {}}}));
    assert_eq!(
        (&call["idem"], &call["args"]["thread"]),
        (&json!("k1"), &json!(THREAD))
    );
    let ret = json!({"epoch": 1, "msg": {"t": "ret", "id": 1, "ok": {"sent": {}}}});
    assert_eq!(app.told(), [ret]);
    assert!(!app.sent["bob"].iter().any(|frame| frame["t"] == "call"));
}

#[test]
fn a_card_of_any_home_is_presented_under_its_own_line() {
    let mut app = App::live();
    app.card("bob", &line(1));
    assert_eq!(
        app.shown["showing"]["home"]["origin"],
        "https://bob.example"
    );
    app.verdict("allow_once");
    let settle = app.answers("bob", "system.settle", &json!({"ok": {}}));
    let args = json!({"card": card_id(1).to_string(), "revision": 0, "verdict": "allow_once"});
    assert_eq!(settle["args"], args);
    let told = app.told();
    let asking = |open: bool| json!({"t": "sys_state", "open": open, "waiting": 0});
    assert_eq!(told, [asking(true), asking(false)]);
    assert!(!app.sent["alice"].iter().any(|frame| frame["t"] == "call"));
}

#[test]
fn switching_ends_one_realm_before_the_next_is_made() {
    let mut app = App::live();
    let old = app.homes.generation;
    app.app(&json!({"t": "draft", "draft": "to alice"}));
    app.app(&sub(1, "canvas.changes"));
    app.app(&op(2, "message.send"));
    let blob = Digest::of(b"x").to_string();
    app.app(&json!({"t": "asset", "id": 3, "thread": THREAD, "blob": blob}));
    let now = app.now();
    let acts = app.homes.show(&origin("bob"), now);
    app.done(acts);
    // Its stream is read no more and its piece is given up. Nothing is made.
    assert_eq!(
        app.did(),
        ["abort".to_owned(), format!("destroy {old}")]
            .into_iter()
            .rev()
            .collect::<Vec<_>>()
    );
    assert_eq!(app.frame("alice", "unsub")["t"], "unsub");
    assert_eq!(app.homes.current(Command::BridgePost), None);
    assert_eq!(
        app.posts_as(old, 1, &op(4, "message.send")),
        Err(Fault::EpochOver)
    );
    // Another's being gone is not this one's.
    let acts = app.homes.main_gone(old + 1, now);
    assert!(acts.is_empty());
    // The person changed their mind meanwhile, twice.
    for name in ["alice", "bob"] {
        assert!(app.homes.show(&origin(name), now).is_empty());
    }
    let acts = app.homes.main_gone(old, now);
    app.done(acts);
    assert_eq!(app.did(), [format!("create {} bob.example", old + 1)]);
    app.told.clear();
    app.listens();
    let home = app.told()[0].clone();
    assert_eq!(home["home"]["origin"], "https://bob.example");
    assert!(
        home.get("draft").is_none(),
        "alice's draft is no other home's"
    );
    // What comes for the realm before is told to nobody.
    app.answers("alice", "message.send", &json!({"ok": {}}));
    assert!(app.told().is_empty());
    // A call of the earlier generation is refused by it, whatever it names.
    assert_eq!(
        app.posts_as(old, 1, &op(9, "message.send")),
        Err(Fault::EpochOver)
    );
    // The draft goes back to its own home, in the first message alone.
    app.shows("alice");
    let told = app.told();
    assert_eq!(told[0]["draft"], "to alice");
    assert!(told[1..].iter().all(|it| it.get("draft").is_none()));
}

#[test]
fn a_webview_that_dies_is_made_again_for_its_home() {
    let mut app = App::live();
    let old = app.homes.generation;
    app.app(&json!({"t": "draft", "draft": "half a"}));
    app.app(&json!({"t": "page", "page": "settings.shares"}));
    let now = app.now();
    let acts = app.homes.main_gone(old, now);
    app.done(acts);
    assert_eq!(app.did(), [format!("create {} alice.example", old + 1)]);
    app.listens();
    let told = app.told();
    assert_eq!(told[0]["draft"], "half a");
    // And they are on the page they were on, which the first message alone says.
    assert_eq!(told[0]["page"], "settings.shares");
    assert!(told[1..].iter().all(|it| it.get("page").is_none()));
}

#[test]
fn a_document_listens_before_it_posts() {
    let mut app = App::live();
    let generation = app.homes.generation;
    let now = app.now();
    let acts = app.homes.main_gone(generation, now);
    app.done(acts);
    let next = app.homes.generation;
    assert_eq!(
        app.posts_as(next, 1, &op(1, "message.send")),
        Err(Fault::EpochOver)
    );
    assert_eq!(
        app.homes.bridge_listen(generation, now).err(),
        Some(Fault::EpochOver)
    );
    assert!(app.homes.bridge_listen(next, now).is_ok());
}

#[test]
fn a_page_that_is_loaded_anew_goes_on_and_hears_nothing_of_the_one_before_it() {
    let mut app = App::live();
    let generation = app.homes.generation;
    app.app(&json!({"t": "draft", "draft": "half a"}));
    app.app(&json!({"t": "page", "page": "settings.shares"}));
    app.app(&json!({"t": "unread", "unread": true}));
    app.app(&op(1, "message.send"));
    app.app(&sub(2, "thread.events"));
    app.app(&json!({"t": "host", "id": 3, "act": "copy", "arg": "a"}));
    app.app(&json!({"t": "host", "id": 4, "act": "homes"}));
    assert!(app.homes.surface.is_open());
    app.did();
    app.told();
    app.listens();
    assert_eq!(app.homes.generation, generation, "its window stays");
    assert!(!app.homes.surface.is_open(), "the page it had asked for");
    assert_eq!(app.did(), ["unread false"]);
    let told = app.told();
    assert_eq!(told[0]["t"], "home");
    assert_eq!(told[0]["draft"], "half a");
    assert_eq!(told[0]["page"], "settings.shares");
    assert_eq!(
        told[1],
        json!({"t": "sys_state", "open": false, "waiting": 0})
    );
    assert_eq!(told.len(), 2);
    // Its numbers begin again, and none is answered with what the page before
    // it had asked under the same.
    app.app(&json!({"t": "host", "id": 3, "act": "copy", "arg": "b"}));
    let asker = Asker {
        generation,
        load: 0,
        id: 3,
    };
    let acts = app.homes.replied(asker, Ok(Reply::Copied));
    app.done(acts);
    app.answers("alice", "message.send", &json!({"ok": {}}));
    assert_eq!(app.told(), Vec::<Json>::new());
    let acts = app
        .homes
        .replied(Asker { load: 1, ..asker }, Ok(Reply::Copied));
    app.done(acts);
    assert_eq!(app.told()[0]["msg"]["ok"], json!({"copied": {}}));
}

#[test]
fn another_session_is_another_epoch() {
    let mut app = App::live();
    app.app(&op(1, "message.send"));
    app.app(&sub(2, "thread.events"));
    app.card("alice", &confirmation("alice", 1));
    app.verdict("sign");
    app.told.clear();
    app.reconnects("alice", ACT, 2);
    assert_eq!(app.did(), ["end prompt"]);
    let told = app.told();
    let under = |epoch: u64| -> Vec<&Json> {
        told.iter()
            .filter(|it| it["epoch"] == epoch)
            .map(|it| &it["msg"])
            .collect()
    };
    let ended = under(1);
    assert_eq!(ended.len(), 2, "{told:?}");
    assert!(ended.iter().any(|it| it["reason"] == "session"));
    assert!(ended.iter().any(|it| it["refusal"]["class"] == "uncertain"));
    let home = told.iter().rfind(|it| it["t"] == "home").unwrap();
    assert_eq!(
        (&home["home"]["epoch"], &home["home"]["state"]),
        (&json!(2), &json!("live"))
    );
    let generation = app.homes.generation;
    assert_eq!(
        app.posts_as(generation, 1, &op(3, "message.send")),
        Err(Fault::EpochOver)
    );
    assert!(app.posts_as(generation, 2, &op(1, "message.send")).is_ok());
    // The decision was of the session before: its presence signs nothing.
    app.attends();
    assert!(!app.sent["alice"].iter().any(|it| it["op"] == SETTLE));
    // Bob's home knows nothing of it.
    assert_eq!(app.homes.homes[1].epoch, 1);
}

#[test]
fn a_home_that_restarted_ends_its_streams_and_keeps_the_epoch() {
    let mut app = App::live();
    app.app(&sub(1, "canvas.changes"));
    app.told.clear();
    app.reconnects("alice", OTHER_ACT, 1);
    let told = app.told();
    let end = json!({"epoch": 1, "msg": {"t": "end", "id": 1, "reason": "activation_changed"}});
    let at = told
        .iter()
        .position(|it| *it == end)
        .expect("the stream ended");
    let home = told.iter().rposition(|it| it["t"] == "home").unwrap();
    assert!(at < home, "it ends before the home is told");
    assert_eq!(told[home]["home"]["activation"], OTHER_ACT);
    assert_eq!(told[home]["home"]["epoch"], 1);
}

#[test]
fn a_mismatch_shuts_the_bridge_and_leaves_the_other_homes() {
    let mut app = App::live();
    let now = app.now();
    let acts = app.homes.closed(&origin("alice"), now);
    app.done(acts);
    let acts = app.homes.wake(now);
    app.done(acts);
    app.told.clear();
    app.says(
        "alice",
        &json!({"t": "ready", "activation": ACT, "session_id": session(1),
        "session_expires": 1, "app": "", "catalog": Digest::of(b"other").to_string(),
        "release": "1.0.0"}),
    );
    assert_eq!(app.did(), ["mismatch Home"]);
    assert_eq!(app.told()[0]["home"]["state"], "mismatch");
    let generation = app.homes.generation;
    assert_eq!(
        app.posts_as(generation, 1, &op(1, "message.send")),
        Err(Fault::CatalogMismatch)
    );
    app.card("bob", &line(1));
    assert_eq!(app.shown["t"], "card");
    // One that is shown while it differs is shut from the start.
    app.shows("bob");
    app.shows("alice");
    let generation = app.homes.generation;
    assert_eq!(
        app.posts_as(generation, 1, &op(1, "message.send")),
        Err(Fault::CatalogMismatch)
    );
}

#[test]
fn a_call_that_needs_a_card_is_made_again_once_it_is_signed() {
    let mut app = App::live();
    app.app(&op(1, "message.send"));
    let first = app.answers("alice", "message.send", &needs(1));
    // The application is told nothing yet, and not that there is a card.
    assert!(app.told().is_empty());
    app.card("alice", &confirmation("alice", 1));
    app.verdict("sign");
    app.attends();
    let settle = app.answers("alice", "system.settle", &json!({"ok": {}}));
    assert!(settle["args"]["signed"].is_string());
    let again = app.answers("alice", "message.send", &json!({"ok": {"sent": {}}}));
    assert_eq!(again["confirmation"], card_id(1).to_string());
    assert_eq!(
        (&again["idem"], &again["args"]),
        (&first["idem"], &first["args"])
    );
    let ret = json!({"epoch": 1, "msg": {"t": "ret", "id": 1, "ok": {"sent": {}}}});
    assert!(app.told().contains(&ret));
}

#[test]
fn a_call_whose_card_is_not_signed_is_answered_as_the_home_did() {
    let over = |state: &str| {
        json!({"card": card_id(1).to_string(), "revision": 1, "kind": "fresh_confirmation",
            "state": state, "title": "Store", "facts": [], "verdicts": []})
    };
    for ends in ["cancel", "expired", "withdrawn"] {
        let mut app = App::live();
        app.app(&op(1, "message.send"));
        app.answers("alice", "message.send", &needs(1));
        app.card("alice", &confirmation("alice", 1));
        if ends == "cancel" {
            app.verdict("cancel");
            app.answers("alice", "system.settle", &json!({"ok": {}}));
        } else {
            app.card("alice", &over(ends));
        }
        let told = app.told();
        let ret = told
            .iter()
            .find(|it| it["msg"]["t"] == "ret")
            .expect("it is answered");
        assert_eq!(ret["msg"]["refusal"], needs(1)["refusal"], "{ends}");
        assert!(
            !app.sent["alice"]
                .iter()
                .any(|it| it["op"] == "message.send")
        );
    }
    // Signed on another device, it is made again here.
    let mut app = App::live();
    app.app(&op(1, "message.send"));
    app.answers("alice", "message.send", &needs(1));
    let mut signed = over("settled");
    signed["verdict"] = "sign".into();
    app.card("alice", &signed);
    let again = app.frame("alice", "call");
    assert_eq!(again["confirmation"], card_id(1).to_string());
}

/// A call is kept for its card in the session it was made in, and no longer.
#[test]
fn a_call_that_waits_for_a_card_ends_with_its_session() {
    let mut app = App::live();
    app.app(&op(1, "message.send"));
    app.answers("alice", "message.send", &needs(1));
    app.reconnects("alice", ACT, 2);
    let mut signed = confirmation("alice", 1);
    signed["state"] = "settled".into();
    signed["verdict"] = "sign".into();
    app.card("alice", &signed);
    assert!(!app.sent["alice"].iter().any(|it| it["t"] == "call"));
}

/// The page to enter a credential on, sent as a person fills it in.
fn enters(app: &mut App) {
    app.app(&host(1, "secret_form"));
    assert_eq!(app.did(), ["compose Secret(None)"]);
    let asker = Asker {
        generation: app.homes.generation,
        load: 0,
        id: 1,
    };
    let page = Page::Secret {
        kinds: vec![prima::teller::CredentialKind::ApiKey],
    };
    let now = app.now();
    let acts = app.homes.open_form(asker, page, now);
    app.done(acts);
    app.submits(
        &json!({"page": "secret", "name": "A key", "kind": "api_key",
        "hosts": ["api.example.com"], "paths": [], "methods": ["GET"], "disclosable": false,
        "placement": "authorization: Bearer {}",
        "fields": [{"key": "value", "value": "sk-secret"}]}),
    );
}

fn intake(kid: &str) -> Json {
    let key = own_vectors("teller_intake");
    let public_key = text(&key.section("intake")["public_key"]);
    json!({"ok": {"intake": {"home": "abcdefghijklmnop",
        "athanor": "ath_01a09fee-045b-770b-b745-a62792bb8798",
        "kid": kid, "public_key": public_key}}})
}

fn refuses(reason: &'static str) -> Json {
    let refusal = Refusal::new(Class::InvalidArgument, Reason::new(reason), "No.");
    json!({"refusal": GateRejection::from(refusal)})
}

fn form_state(app: &mut App) -> Option<Json> {
    let told = app.told();
    let ret = told.iter().find(|it| it["msg"]["t"] == "ret")?;
    Some(ret["msg"]["ok"]["state"].clone())
}

#[test]
fn a_credential_is_sealed_stored_and_signed_for() {
    let mut app = App::live();
    enters(&mut app);
    app.answers("alice", "vault.intake", &intake("one"));
    let put = app.answers("alice", "vault.put", &needs(1));
    assert_eq!(put["args"]["sealed"]["kid"], "one");
    let everything = format!("{:?}{:?}{:?}", app.sent, app.told, put);
    assert!(!everything.contains("sk-secret"));
    // The page is over, and what was typed with it: the card asks now.
    assert!(app.homes.entering.is_empty());
    assert_eq!(form_state(&mut app), Some("signing".into()));
    app.card("alice", &confirmation("alice", 1));
    app.verdict("sign");
    app.attends();
    app.answers("alice", "system.settle", &json!({"ok": {}}));
    let again = app.answers("alice", "vault.put", &json!({"ok": {"stored": {}}}));
    assert_eq!(
        (&again["args"], &again["idem"]),
        (&put["args"], &put["idem"])
    );
    assert_eq!(again["confirmation"], card_id(1).to_string());
}

/// What was signed for may stand otherwise as the call is made again. The
/// card it is answered with then is signed as the first was, for a call of the
/// host's own and for one of the application's, which is told once.
#[test]
fn a_call_that_another_card_is_asked_for_is_made_again_once_that_is_signed() {
    for op_name in ["vault.put", "message.send"] {
        let mut app = App::live();
        if op_name == "vault.put" {
            enters(&mut app);
            app.answers("alice", "vault.intake", &intake("one"));
        } else {
            app.app(&op(1, op_name));
        }
        let first = app.answers("alice", op_name, &needs(1));
        for (signed, answer) in [(1, needs(2)), (2, json!({"ok": {"done": {}}}))] {
            app.card("alice", &confirmation("alice", signed));
            app.verdict("sign");
            app.attends();
            app.answers("alice", "system.settle", &json!({"ok": {}}));
            let again = app.answers("alice", op_name, &answer);
            assert_eq!(again["confirmation"], card_id(signed).to_string());
            assert_eq!(
                (&again["args"], &again["idem"]),
                (&first["args"], &first["idem"])
            );
        }
        // Each was answered above, and none is made after the last.
        assert!(app.sent["alice"].iter().all(|it| it["op"] != op_name));
        let told = app.told();
        let rets = told.iter().filter(|it| it["msg"]["t"] == "ret");
        // The application is told once: how its call ended, or that its form
        // was filled in and waits for a signature.
        let rets: Vec<_> = rets.map(|it| &it["msg"]["ok"]).collect();
        let ended = match op_name {
            "vault.put" => json!({"state": "signing"}),
            _ => json!({"done": {}}),
        };
        assert_eq!(rets, [&ended]);
    }
}

#[test]
fn a_refused_credential_is_said_so_and_what_was_typed_is_gone() {
    let mut app = App::live();
    enters(&mut app);
    app.answers("alice", "vault.intake", &intake("one"));
    assert!(app.homes.entering.is_empty());
    app.answers("alice", "vault.put", &refuses("entry_taken"));
    assert_eq!(app.did(), ["say \"entry_taken\""]);
    // The page is there to be filled in again.
    assert_eq!(
        (form_state(&mut app), &app.shown["page"]["page"]),
        (None, &json!("secret"))
    );
}

#[test]
fn a_page_whose_home_is_over_drops_what_was_typed() {
    let mut app = App::live();
    enters(&mut app);
    app.says("alice", &json!({"t": "revoke", "reason": "ended"}));
    assert_eq!(app.did(), ["revoked ended"]);
    assert!(app.homes.entering.is_empty() && app.homes.opened.is_empty());
    let told = app.told();
    let home = told.iter().rfind(|it| it["t"] == "home").unwrap();
    assert_eq!(home["home"]["state"], "signed_out");
    let generation = app.homes.generation;
    assert_eq!(
        app.posts_as(generation, 1, &op(5, "message.send")),
        Err(Fault::EpochOver)
    );
}

#[test]
fn the_switcher_is_the_hosts() {
    let mut app = App::live();
    app.app(&host(1, "homes"));
    let homes = app.shown["page"]["homes"].clone();
    let row = |name: &str, shown: bool| {
        let origin = format!("https://{name}.example");
        json!({"home": origin, "name": name, "origin": origin, "state": "live",
            "waiting": 0, "shown": shown})
    };
    assert_eq!(homes, json!([row("alice", true), row("bob", false)]));
    let old = app.homes.generation;
    let show = json!({"page": "homes", "act": {"show": {"home": "https://bob.example"}}});
    app.submits(&show);
    assert_eq!(app.did(), [format!("destroy {old}")]);
    // It closed before its realm did, and nothing more is told to either.
    assert_eq!(form_state(&mut app), Some("done".into()));

    let mut app = App::live();
    let now = app.now();
    let acts = app.homes.open_switcher(now);
    app.done(acts);
    app.submits(&json!({"page": "homes", "act": {"rename": {"home": "https://alice.example", "name": "Mine"}}}));
    let told = app.told();
    assert_eq!(
        told.iter().rfind(|it| it["t"] == "home").unwrap()["home"]["name"],
        "Mine"
    );
}

#[test]
fn a_home_that_is_removed_takes_everything_with_it() {
    let mut app = App::live();
    let old = app.homes.generation;
    app.app(&json!({"t": "draft", "draft": "x"}));
    app.card("alice", &line(1));
    let now = app.now();
    let acts = app.homes.remove(&origin("alice"), now);
    app.done(acts);
    assert_eq!(app.did(), [format!("destroy {old}")]);
    assert!(!app.homes.surface.is_open());
    let acts = app.homes.main_gone(old, now);
    app.done(acts);
    assert_eq!(app.did(), [format!("create {} bob.example", old + 1)]);
    // Enrolled again, it has none of what it had.
    app.homes.enroll(origin("alice"), "alice", "alice").unwrap();
    app.listens();
    app.shows("alice");
    assert!(app.told().iter().all(|it| it.get("draft").is_none()));
    assert_eq!(
        app.homes.enroll(origin("bob"), "bob", ""),
        Err(Unenrolled::Already)
    );

    app.did();
    let acts = app.homes.sign_out(now);
    app.done(acts);
    let gone = app.homes.generation;
    assert_eq!(
        app.did(),
        [format!("destroy {gone}"), "remember false".to_owned()]
    );
    assert!(app.homes.main_gone(gone, now).is_empty());
    assert_eq!(app.homes.shown(), None);
}

#[test]
fn nothing_the_application_asks_opens_over_a_card() {
    let mut app = App::live();
    app.card("bob", &line(1));
    app.told.clear();
    for (id, act) in [(1, "homes"), (2, "secret_form")] {
        app.app(&host(id, act));
    }
    let mut copy = host(3, "copy");
    copy["arg"] = "x".into();
    app.app(&copy);
    assert!(app.did().is_empty());
    let reasons: Vec<Json> = app
        .told()
        .iter()
        .map(|it| it["msg"]["refusal"]["reason"].clone())
        .collect();
    assert_eq!(reasons, ["card_open"; 3]);
}

#[test]
fn a_link_is_opened_once_its_person_said_yes() {
    let open = |app: &mut App| {
        let mut link = host(1, "open_link");
        link["arg"] = "https://example.com/a".into();
        app.app(&link);
        assert_eq!(app.shown["facts"][0]["value"], "example.com");
    };
    let mut app = App::live();
    open(&mut app);
    app.responds(Command::SystemAnswer, json!({"t": "answer", "yes": true}));
    assert_eq!(app.did(), ["browse example.com"]);
    let asker = Asker {
        generation: app.homes.generation,
        load: 0,
        id: 1,
    };
    let acts = app.homes.replied(asker, Ok(Reply::Opened));
    app.done(acts);
    let ok = |app: &mut App| {
        app.told()
            .iter()
            .find_map(|it| it["msg"].get("ok").cloned())
    };
    assert_eq!(ok(&mut app), Some(json!({"opened": {}})));
    let mut app = App::live();
    open(&mut app);
    app.responds(Command::SystemAnswer, json!({"t": "answer", "yes": false}));
    assert_eq!(
        (app.did(), ok(&mut app)),
        (vec![], Some(json!({"cancelled": {}})))
    );
    // Given up, its question goes.
    let mut app = App::live();
    open(&mut app);
    app.app(&json!({"t": "cancel", "id": 1}));
    assert!(!app.homes.surface.is_open());
    assert_eq!(ok(&mut app), None);
    // And so does what the shell was doing for one.
    let mut pick = host(2, "pick");
    pick["arg"] = json!({"accept": [], "many": false});
    app.app(&pick);
    app.did();
    app.app(&json!({"t": "cancel", "id": 2}));
    assert_eq!(app.did(), ["give up"]);
}

#[test]
fn a_file_is_saved_once_its_person_said_yes() {
    let mut app = App::live();
    let mut save = host(1, "download");
    save["arg"] = json!({"kind": "file", "path": "/notes/a.md"});
    app.app(&save);
    assert_eq!(app.did().len(), 1);
    let asker = Asker {
        generation: app.homes.generation,
        load: 0,
        id: 1,
    };
    let facts = vec![Fact {
        label: "Name".into(),
        value: "a.md".into(),
        untrusted: true,
    }];
    let now = app.now();
    let acts = app
        .homes
        .ask_download(asker, crate::bridge::MAX_DOWNLOAD_BYTES, facts.clone(), now);
    app.done(acts);
    assert_eq!(
        (&app.shown["t"], &app.shown["ask"]),
        (&json!("ask"), &json!("download"))
    );
    app.responds(Command::SystemAnswer, json!({"t": "answer", "yes": true}));
    assert_eq!(app.did(), ["agreed"]);
    let acts = app.homes.replied(asker, Ok(Reply::Saved));
    app.done(acts);
    // One nobody waits for any more is asked about nobody.
    assert!(
        app.homes
            .ask_download(asker, 1, facts.clone(), now)
            .is_empty()
    );

    // One larger than is saved is refused, and nobody is asked.
    save["id"] = 2.into();
    app.app(&save);
    app.told.clear();
    let asker = Asker { id: 2, ..asker };
    let size = crate::bridge::MAX_DOWNLOAD_BYTES + 1;
    let acts = app.homes.ask_download(asker, size, facts, now);
    app.done(acts);
    let told = app.told();
    assert_eq!(told.len(), 1, "{told:?}");
    assert_eq!(told[0]["msg"]["refusal"]["reason"], "too_large");
}

#[test]
fn an_asset_goes_by_http_under_the_stream_that_covers_it() {
    let bytes = b"\x89PNG\r\n\x1a\nrest".to_vec();
    let blob = Digest::of(&bytes).to_string();
    let asset = |id: u64| json!({"t": "asset", "id": id, "thread": THREAD, "blob": blob});
    let piece = json!({"piece": {"media": "png", "size": bytes.len(),
        "base64": prima::b64::encode(&bytes)}});
    let answers = |app: &mut App, piece: &Json| {
        let (home, post) = app.posts.pop_front().expect("a piece is asked for");
        assert_eq!(
            (home.host(), &*post.op, post.idem),
            ("alice.example", "canvas.asset", None)
        );
        let now = app.now();
        let answer = Raw::parse(&piece.to_string()).unwrap();
        let acts = app.homes.posted(&home, post.errand, Some(Ok(answer)), now);
        app.done(acts);
    };
    let given = |app: &mut App| {
        let told = app.told();
        told.iter()
            .filter(|it| it["msg"]["ok"]["media"] == "png")
            .count()
    };
    let mut app = App::live();
    app.app(&sub(1, "canvas.changes"));
    let stream = app.frame("alice", "sub")["id"].clone();
    app.says(
        "alice",
        &json!({"t": "ev", "id": stream, "seq": 1, "data": {}}),
    );
    app.app(&asset(2));
    answers(&mut app, &piece);
    assert_eq!(given(&mut app), 1);
    app.app(&asset(3));
    assert_eq!(
        (given(&mut app), app.posts.len()),
        (1, 0),
        "one admission stands"
    );
    // The home refuses something of the thread: the grant is over.
    app.app(&op(4, "canvas.read"));
    let refusal = Refusal::new(Class::NotFound, Reason::new("thread_not_found"), "Gone.");
    app.answers(
        "alice",
        "canvas.read",
        &json!({"refusal": GateRejection::from(refusal)}),
    );
    app.app(&asset(5));
    assert_eq!((given(&mut app), app.posts.len()), (0, 1));
    answers(&mut app, &piece);
    app.told.clear();
    // And with the stream.
    app.says(
        "alice",
        &json!({"t": "ev", "id": stream, "seq": 2, "data": {}}),
    );
    app.says(
        "alice",
        &json!({"t": "end", "id": stream, "reason": "revoked"}),
    );
    app.app(&asset(6));
    assert_eq!((given(&mut app), app.posts.len()), (0, 1));
    // The connection takes what is in flight with it.
    let now = app.now();
    let acts = app.homes.closed(&origin("alice"), now);
    app.done(acts);
    assert!(app.posts.is_empty());
    let told = app.told();
    let ret = told.iter().find(|it| it["msg"]["id"] == 6).unwrap();
    assert_eq!(ret["msg"]["refusal"]["reason"], "not_granted");
}

#[test]
fn a_locked_device_cancels_what_was_to_be_signed() {
    let mut app = App::live();
    app.card("alice", &confirmation("alice", 1));
    app.verdict("sign");
    let now = app.now();
    app.homes
        .keys()
        .renew_at(&origin("alice"), now.steady + 100);
    app.homes.keys().renew_at(&origin("bob"), now.steady + 100);
    app.watch.enter(DeviceState::Suspended);
    let acts = app.homes.device(DeviceState::Suspended, now);
    app.done(acts);
    assert_eq!(app.did(), ["end prompt"]);
    app.attends();
    assert!(!app.sent["alice"].iter().any(|it| it["op"] == SETTLE));
    app.pass(5_000);
    assert!(app.did().is_empty(), "no proof is made");
    // A home that lapses meanwhile says why.
    app.told.clear();
    let acts = app.homes.closed(&origin("alice"), now);
    app.done(acts);
    assert_eq!(app.told()[0]["home"]["state"], "locked");
    app.watch.enter(DeviceState::Unlocked);
    let acts = app.homes.device(DeviceState::Unlocked, now);
    app.done(acts);
    assert_eq!(app.told()[0]["home"]["state"], "lost");
    app.homes.keys().renew_at(&origin("bob"), now.steady);
    app.pass(1);
    assert_eq!(app.did(), ["renew bob.example"]);
}

#[test]
fn a_page_of_the_hosts_own_is_told_to_its_caller() {
    use crate::system::page::SignInPage;
    let mut app = App::new();
    let now = app.now();
    let (number, acts) = app.homes.present(Page::SignIn(SignInPage::Start), now);
    app.done(acts);
    app.submits(&json!({"page": "sign_in", "act": {"start": {}}}));
    assert_eq!(app.did(), ["submitted a step of a sign-in"]);
    let waiting = SignInPage::Waiting {
        name: "Laptop".into(),
        code: "96aa".into(),
    };
    let now = app.now();
    let acts = app.homes.present_again(number, Page::SignIn(waiting), now);
    app.done(acts);
    assert_eq!(app.shown["page"]["step"], "waiting");
    app.submits(&json!({"page": "sign_in", "act": {"cancel": {}}}));
    let now = app.now();
    let acts = app.homes.finish(number, Ok(FormEnd::Done), now);
    app.done(acts);
    assert_eq!(app.shown["page"]["page"], "homes");
}

/// A main window that is refused, or taken away before its document spoke, is
/// asked for a few times, each after a wait, and never in answer.
#[test]
fn a_main_window_that_cannot_be_made_is_given_up() {
    type Refuses = fn(&mut Homes, u64, Now) -> Vec<Act>;
    let refusals: [Refuses; 2] = [Homes::main_failed, Homes::main_gone];
    for refuse in refusals {
        let mut app = App::new();
        let now = app.now();
        let mut acts = app.homes.show(&origin("alice"), now);
        let mut made = 0;
        let last = loop {
            let [Act::CreateMain { generation, .. }] = acts[..] else {
                panic!("{acts:?}");
            };
            made += 1;
            let now = app.now();
            let came = refuse(&mut app.homes, generation, now);
            assert_eq!(app.homes.current(Command::BridgePost), None);
            let Some(due) = app.homes.due(now) else {
                break came;
            };
            assert!(came.is_empty(), "nothing is made in answer: {came:?}");
            assert!(due > now.steady);
            app.clock.pass(due - now.steady);
            let now = app.now();
            acts = app.homes.tick(now);
        };
        assert!(
            matches!(
                last[..],
                [Act::Unmade { webview: MAIN }, Act::CreateSystem { .. }]
            ),
            "{last:?}"
        );
        assert_eq!(made, 5);
        app.pass(1_000_000);
        assert!(app.did().is_empty());
        let now = app.now();
        let acts = app.homes.wake(now);
        let made = acts.iter().any(|act| matches!(act, Act::CreateMain { .. }));
        assert!(made, "{acts:?}");
        // One that was to go is not made again for its own home.
        let gone = app.homes.generation;
        app.listens();
        let now = app.now();
        app.homes.show(&origin("bob"), now);
        let acts = app.homes.main_failed(gone, now);
        assert!(
            matches!(&acts[..], [Act::CreateMain { home, .. }] if *home == origin("bob")),
            "{acts:?}"
        );
    }
}

/// Rule 7: whatever the account's log lists and whatever a caller holds, no
/// home is dialed and nothing is signed before its person says who they are.
#[test]
fn a_person_who_is_signed_out_reaches_no_home() {
    let watch = Arc::new(FakeLockWatch::unlocked());
    let holder = Arc::new(FakeHolder::new([3; 32], watch.clone()));
    let mut app = App::new();
    let keys = Keys::new(holder.clone(), watch, Box::new(|_| ()));
    app.homes = homes_of(keys, following(&holder, false));
    app.homes.enroll(origin("alice"), "alice", "alice").unwrap();
    let now = app.now();
    assert_eq!(
        app.homes.connect(&origin("alice"), now).err(),
        Some(SignedOut)
    );
    assert!(app.homes.wake(now).is_empty());
    assert_eq!(app.homes.keys().key(), None);

    // The whole of a sign-in, on the page the host itself presents.
    let acts = app.homes.begin(None, None, now);
    app.done(acts);
    assert_eq!(
        app.shown["page"],
        json!({"page": "sign_in", "step": "start"})
    );
    app.submits(&json!({"page": "sign_in", "act": {"start": {}}}));
    assert_eq!(app.did(), ["keep", "open"]);
    assert_eq!(app.shown["page"]["step"], "waiting");
    let mut log = FakeLog::new(1);
    log.add(holder.key());
    let known = holder.key().kid();
    let attempt = app.homes.sign_in.attempt().unwrap().encoded();
    let account = log.account();
    let link =
        format!("run.cyfr.app:/account/done?attempt={attempt}&account={account}&kid={known}");
    let now = app.now();
    let acts = app.homes.returned(&link, now);
    app.done(acts);
    assert_eq!(app.did(), ["keep", "read"]);
    let directory = Directory::Answered {
        log: log.values(),
        handle: "alice".to_owned(),
    };
    let acts = app.homes.account_read(&directory, now);
    app.done(acts);
    assert_eq!(app.did(), ["forget", "remember false"]);
    assert_eq!(app.shown["page"]["account"], "alice");
    // The account lists the key, and still nothing is dialed.
    assert_eq!(
        app.homes.connect(&origin("alice"), now).err(),
        Some(SignedOut)
    );
    app.submits(&json!({"page": "sign_in", "act": {"confirm": {}}}));
    assert_eq!(app.did(), ["remember true", "signed in"]);
    // With no window there is yet, the homes are what is shown next.
    assert_eq!(app.shown["page"]["page"], "homes");
    assert_eq!(app.homes.keys().key(), Some(holder.key()));
    let now = app.now();
    assert_eq!(app.homes.connect(&origin("alice"), now).unwrap().len(), 1);
}

#[test]
fn security_page_settles_waiting_devices_at_the_home() {
    use crate::system::page::{DeviceVerdict, SecurityItem};

    let catalog: serde_yaml_ng::Value = serde_yaml_ng::from_str(include_str!(
        "../../../../../contracts/catalog/pairing.yaml"
    ))
    .unwrap();
    let verdicts =
        &catalog["operations"]["pairing.settle"]["args"]["properties"]["verdict"]["enum"];
    assert_eq!(
        verdicts
            .as_sequence()
            .unwrap()
            .iter()
            .map(|word| word.as_str().unwrap())
            .collect::<Vec<_>>(),
        [
            DeviceVerdict::Approve.catalog_verdict(),
            DeviceVerdict::Deny.catalog_verdict()
        ]
    );

    for (action, verdict, outcome) in [
        ("approve", "admit", "admitted"),
        ("deny", "refuse", "refused"),
    ] {
        let mut app = App::live();
        let device = "waiting-device";
        let asker = Asker {
            generation: app.homes.generation,
            load: 0,
            id: 1,
        };
        app.app(&host(asker.id, "security"));
        let page = Page::Security {
            devices: vec![SecurityItem {
                id: device.to_owned(),
                name: "Waiting device".to_owned(),
                facts: Vec::new(),
            }],
            answers: Vec::new(),
            suspended: Vec::new(),
            may_invite: false,
        };
        let now = app.now();
        let acts = app.homes.open_form(asker, page, now);
        app.done(acts);
        app.did();

        app.submits(&json!({"page": "security", "act": {"settle_device": {"id": device, "verdict": action}}}));
        assert!(app.did().iter().all(|act| !act.starts_with("submitted")));
        let call = app.answers(
            "alice",
            "pairing.settle",
            &json!({"ok": {(outcome): {"device": device}}}),
        );
        assert_eq!(call["args"], json!({"device": device, "verdict": verdict}));
        assert!(call["idem"].as_str().is_some_and(|key| !key.is_empty()));
        assert!(
            app.told
                .iter()
                .any(|(_, said)| said["msg"]
                    == json!({"t": "ret", "id": 1, "ok": {"state": "done"}}))
        );
    }
}

#[test]
fn signing_out_ends_everything_and_asks_to_sign_in() {
    let mut app = App::live();
    app.app(&host(1, "security"));
    let asker = Asker {
        generation: app.homes.generation,
        load: 0,
        id: 1,
    };
    let page = Page::Security {
        devices: Vec::new(),
        answers: Vec::new(),
        suspended: Vec::new(),
        may_invite: false,
    };
    let now = app.now();
    let acts = app.homes.open_form(asker, page, now);
    app.done(acts);
    app.did();
    let old = app.homes.generation;
    app.submits(&json!({"page": "security", "act": {"sign_out": {}}}));
    assert_eq!(
        app.did(),
        [format!("destroy {old}"), "remember false".to_owned()]
    );
    assert_eq!(
        app.shown["page"],
        json!({"page": "sign_in", "step": "start"})
    );
    assert_eq!(app.homes.keys().key(), None);
    let now = app.now();
    assert_eq!(
        app.homes.connect(&origin("alice"), now).err(),
        Some(SignedOut)
    );
    // The window that is going is not followed by another.
    assert!(app.homes.main_gone(old, now).is_empty());
    // Its account removed the device: the same, and its key goes too.
    let mut app = App::live();
    let now = app.now();
    let acts = app.homes.removed(now);
    app.done(acts);
    assert_eq!(app.did(), ["destroy 1", "forget"]);
    assert_eq!(app.holder.holds(), Holds::Nothing);
}

/// A sign-in that nothing comes of ends by the wall's time, and says so.
#[test]
fn an_attempt_expires_by_the_date() {
    let watch = Arc::new(FakeLockWatch::unlocked());
    let holder = Arc::new(FakeHolder::empty(watch.clone()));
    let mut app = App::new();
    let keys = Keys::new(holder.clone(), watch, Box::new(|_| ()));
    let sign_in = SignIn::new(holder, "https://account.example", None);
    app.homes = homes_of(keys, sign_in);
    let now = app.now();
    let acts = app.homes.begin(None, None, now);
    app.done(acts);
    app.submits(&json!({"page": "sign_in", "act": {"start": {}}}));
    app.pass(GUARD_MS);
    let now = app.now();
    let due = app.homes.due(now).unwrap();
    assert!(due - now.steady <= ATTEMPT_MS);
    app.pass(due - now.steady);
    assert_eq!(
        app.shown["page"],
        json!({"page": "sign_in", "step": "failed", "why": "expired"})
    );
    // Closed, it stays closed until it is asked for.
    app.responds(Command::SystemClosed, json!({"t": "closed"}));
    assert_eq!(
        (app.homes.sign_in_page, app.homes.surface.is_open()),
        (None, false)
    );
}

/// Setting the machine's date hurries nothing that is the host's own.
#[test]
fn the_date_arms_nothing_and_keeps_nothing_waiting() {
    let mut app = App::live();
    app.card("alice", &confirmation("alice", 1));
    let token = app.shown["showing"]["token"].clone();
    let verdict = |app: &mut App| {
        let now = app.now();
        let acts = app.homes.tick(now);
        app.done(acts);
        let instance = app.homes.surface.instance().unwrap();
        let text = json!({"t": "verdict", "token": token, "verdict": "sign"}).to_string();
        let command = Command::SystemVerdict;
        let acts = app
            .homes
            .system_respond(instance, command, Zeroizing::new(text), now);
        app.done(acts);
        app.prompts.len()
    };
    app.clock.set_wall(1_000_000_000);
    assert_eq!(verdict(&mut app), 0, "it is guarded still");
    app.clock.set_wall(0);
    app.clock.pass(GUARD_MS);
    assert_eq!(verdict(&mut app), 1, "and no longer than it was to be");
    // The decision and the presence stand by the steady clock too.
    app.clock.set_wall(1_000_000_000_000);
    app.pass(1);
    app.attends();
    let settle = app.frame("alice", "call");
    assert_eq!(
        (&settle["op"], settle["args"]["signed"].is_string()),
        (&json!(SETTLE), true)
    );
}

/// A thread the person sits in no more gives nothing out, though a stream
/// over it has not ended yet.
#[test]
fn a_thread_that_left_the_list_is_given_out_nothing_of() {
    let seat = |nth: u8| prima::SharedThreadId::mint(1, [nth; 10]).to_string();
    let bytes = b"\x89PNG\r\n\x1a\nrest".to_vec();
    let blob = Digest::of(&bytes).to_string();
    let piece = json!({"piece": {"media": "png", "size": bytes.len(),
        "base64": prima::b64::encode(&bytes)}});
    let granted = || {
        let mut app = App::live();
        app.app(&json!({"t": "sub", "id": 1, "stream": "canvas.changes",
            "args": {"thread": seat(1)}, "credit": 8}));
        let stream = app.frame("alice", "sub")["id"].clone();
        app.says(
            "alice",
            &json!({"t": "ev", "id": stream, "seq": 1, "data": {}}),
        );
        app.app(&json!({"t": "asset", "id": 2, "thread": seat(1), "blob": blob}));
        let (home, post) = app.posts.pop_front().unwrap();
        let now = app.now();
        let answer = Raw::parse(&piece.to_string()).unwrap();
        let acts = app.homes.posted(&home, post.errand, Some(Ok(answer)), now);
        app.done(acts);
        app
    };
    // Whether it is handed over without the home being asked.
    let stands = |app: &mut App, id: u64| {
        app.app(&json!({"t": "asset", "id": id, "thread": seat(1), "blob": blob}));
        app.posts.is_empty()
    };
    let list = |app: &mut App, id: u64, after: Option<String>, seats: &[u8], more: bool| {
        let args = after.map_or(json!({}), |after| json!({"after": after}));
        app.app(&json!({"t": "op", "id": id, "op": SEATS, "args": args, "idem": "k"}));
        let threads: Vec<Json> = seats
            .iter()
            .map(|nth| {
                json!({"thread": seat(*nth), "kind": "group", "archived": false,
                "aqua_listens": true})
            })
            .collect();
        app.answers(
            "alice",
            SEATS,
            &json!({"ok": {"threads": {"threads": threads, "more": more}}}),
        );
    };
    let mut app = granted();
    assert!(stands(&mut app, 3));
    // It is on the second page: half a list says nothing of it.
    list(&mut app, 4, None, &[2], true);
    assert!(stands(&mut app, 5));
    list(&mut app, 6, Some(seat(2)), &[1], false);
    assert!(stands(&mut app, 7));
    // A page that goes on from none that was read says nothing either.
    list(&mut app, 8, Some(seat(2)), &[3], false);
    assert!(stands(&mut app, 9));
    list(&mut app, 10, None, &[2, 3], false);
    assert!(!stands(&mut app, 11));

    let mut app = granted();
    let args = json!({"thread": seat(1), "person": "usr_01a09fee-0000-7000-8000-000000000001"});
    app.app(&json!({"t": "op", "id": 4, "op": LEAVE, "args": args, "idem": "k"}));
    app.answers("alice", LEAVE, &json!({"ok": {"unseated": {}}}));
    assert!(!stands(&mut app, 5));
}

#[test]
fn a_providers_code_goes_to_the_session_that_asked() {
    use crate::oauth::{Authorizing, Unopenable};
    const DRAWN: &str = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8";
    let link = format!("run.cyfr.app:/oauth?state=n.{DRAWN}&code=c0de");
    let answer = Authorizing {
        entry: EntryId::mint(1, [1; 10]),
        url: format!("https://provider.example/a?state=n.{DRAWN}"),
        expires_at: 1_000_000,
    };
    let begun = || {
        let mut app = App::live();
        let now = app.now();
        let acts = app
            .homes
            .authorizing(&origin("alice"), &answer, now)
            .unwrap();
        app.done(acts);
        assert_eq!(app.did(), ["provider provider.example"]);
        app
    };
    let returns = |app: &mut App| {
        let now = app.now();
        let acts = app.homes.returned(&link, now);
        app.done(acts);
        app.did()
    };
    let mut app = begun();
    assert_eq!(returns(&mut app), ["redeem alice.example"]);
    assert_eq!(returns(&mut app), ["not finished"]);
    let mut app = begun();
    app.reconnects("alice", ACT, 2);
    assert_eq!(
        returns(&mut app),
        ["not finished"],
        "the session that asked is over"
    );
    // A home without a session has nobody asking, and a cold start neither.
    let mut app = App::new();
    let now = app.now();
    let refused = app.homes.authorizing(&origin("alice"), &answer, now);
    assert_eq!(refused.err(), Some(Unopenable::Expired));
    let acts = app.homes.begin(None, Some(&link), now);
    app.done(acts);
    assert_eq!(app.did(), ["not finished"]);
}

/// With no home left there is no application to add one from.
#[test]
fn removing_the_last_home_leaves_the_switcher() {
    let mut app = App::live();
    let now = app.now();
    for name in ["bob", "alice"] {
        assert!(!app.homes.surface.is_open());
        let acts = app.homes.remove(&origin(name), now);
        app.done(acts);
    }
    assert_eq!(app.shown["page"], json!({"page": "homes", "homes": []}));
}

/// Cards wait as the app starts, and another home's card is up as it
/// switches: the surface is asked for after the window it is to stand over.
#[test]
fn the_surface_is_made_after_the_window_it_stands_over() {
    let order = |acts: &[Act]| -> Vec<&'static str> {
        let word = |act: &Act| match act {
            Act::CreateMain { .. } => Some("main"),
            Act::CreateSystem { .. } => Some("system"),
            Act::DestroySystem { .. } => Some("system goes"),
            _ => None,
        };
        acts.iter().filter_map(word).collect()
    };
    let mut app = App::new();
    app.connects("bob", ACT, 1);
    app.card("bob", &line(1));
    let first = app.homes.surface.instance().unwrap();
    let now = app.now();
    let acts = app.homes.show(&origin("alice"), now);
    assert_eq!(order(&acts), ["main", "system goes"]);
    let acts = app.homes.system_gone(first, now);
    assert_eq!(order(&acts), ["system"]);
    app.done(acts);
    app.listens();
    let second = app.homes.surface.instance().unwrap();
    assert!(second > first && app.homes.surface.is_open());

    let old = app.homes.generation;
    app.homes.show(&origin("bob"), now);
    assert_eq!(
        app.homes.surface.instance(),
        Some(second),
        "it asks still, meanwhile"
    );
    let acts = app.homes.main_gone(old, now);
    assert_eq!(order(&acts), ["main", "system goes"]);
    assert_eq!(order(&app.homes.system_gone(second, now)), ["system"]);
    // The other order needs nothing: the window is there already.
    let mut app = App::live();
    app.card("bob", &line(1));
    let instance = app.homes.surface.instance();
    app.pass(GUARD_MS);
    assert_eq!(app.homes.surface.instance(), instance);
}

/// The last window goes, by whichever way the person or the platform has.
#[test]
fn a_program_that_shows_nothing_ends() {
    let signed_out = || {
        let watch = Arc::new(FakeLockWatch::unlocked());
        let holder = Arc::new(FakeHolder::empty(watch.clone()));
        let mut app = App::new();
        let keys = Keys::new(holder.clone(), watch, Box::new(|_| ()));
        let sign_in = SignIn::new(holder, "https://account.example", None);
        app.homes = homes_of(keys, sign_in);
        let now = app.now();
        let acts = app.homes.begin(None, None, now);
        app.done(acts);
        app
    };
    let closes = |app: &mut App| app.responds(Command::SystemClosed, json!({"t": "closed"}));
    let taken = |app: &mut App| {
        let (instance, now) = (app.homes.surface.instance().unwrap(), app.now());
        let acts = app.homes.system_gone(instance, now);
        app.done(acts);
    };
    let ways: [&dyn Fn(&mut App); 2] = [&closes, &taken];
    for close in ways {
        // The page of a sign-in nobody began, and the switcher of no homes.
        let mut app = signed_out();
        close(&mut app);
        assert_eq!(app.did(), ["quit"]);
        assert!(!app.homes.surface.is_open());
        let mut app = App::live();
        let now = app.now();
        for name in ["alice", "bob"] {
            let acts = app.homes.remove(&origin(name), now);
            app.done(acts);
        }
        app.did();
        let going = app.homes.generation;
        assert!(
            app.homes.main_gone(going, now).is_empty(),
            "the switcher is there"
        );
        close(&mut app);
        assert_eq!(app.did(), ["quit"]);

        // A sign-in that goes on in the browser is shown for as long, and
        // ends with it.
        let mut app = signed_out();
        app.submits(&json!({"page": "sign_in", "act": {"start": {}}}));
        assert_eq!(app.did(), ["keep", "open"]);
        close(&mut app);
        assert!(app.did().is_empty());
        assert_eq!(app.shown["page"]["step"], "waiting");
        app.submits(&json!({"page": "sign_in", "act": {"cancel": {}}}));
        app.did();
        close(&mut app);
        assert_eq!(app.did(), ["quit"]);

        // Over the application, closing a page closes that page.
        let mut app = App::live();
        let now = app.now();
        let acts = app.homes.open_switcher(now);
        app.done(acts);
        close(&mut app);
        assert!(app.did().is_empty() && !app.homes.surface.is_open());
        // A page was closed then, and that says nothing of what goes later.
        let acts = app.homes.sign_out(app.clock.now());
        app.done(acts);
        assert_eq!(app.shown["page"]["page"], "sign_in");
        app.did();
        let going = app.homes.generation;
        assert!(app.homes.main_gone(going, now).is_empty());
    }
}

/// What was finished is not dismissed: something comes after it.
#[test]
fn a_program_that_finished_something_shows_what_is_next() {
    let mut app = App::new();
    app.connects("alice", ACT, 1);
    app.card("alice", &line(1));
    app.verdict("deny");
    app.answers("alice", SETTLE, &json!({"ok": {}}));
    assert!(app.did().is_empty());
    assert_eq!(app.shown["page"]["page"], "homes");
}

/// One whose windows cannot be made ends, whichever was given up last.
#[test]
fn a_program_that_can_show_nothing_ends() {
    for main_first in [true, false] {
        let mut app = App::new();
        app.connects("bob", ACT, 1);
        let now = app.now();
        app.homes.show(&origin("alice"), now);
        // A card has the surface asked for beside the window.
        let card = Card::read(&prima::json::read(line(1).to_string().as_bytes()).unwrap());
        let shown = app
            .homes
            .surface
            .card(app.homes.homes[1].place(), card.unwrap(), now.steady);
        assert!(matches!(shown[..], [system::Act::Create(_)]));
        let mut last = Vec::new();
        for main in [main_first, !main_first] {
            loop {
                let now = app.now();
                last = if main {
                    let generation = app.homes.generation;
                    app.homes.main_failed(generation, now)
                } else {
                    let instance = app.homes.surface.instance().unwrap_or_default();
                    app.homes.system_failed(instance, now)
                };
                if last.iter().any(|act| matches!(act, Act::Unmade { .. })) {
                    break;
                }
                app.clock.pass(2_000);
                let now = app.now();
                let acts = app.homes.tick(now);
                assert!(!acts.iter().any(|act| matches!(act, Act::Quit { .. })));
                if let Some(Act::DestroySystem { instance }) = acts
                    .iter()
                    .find(|act| matches!(act, Act::DestroySystem { .. }))
                {
                    app.homes.system_gone(*instance, now);
                }
            }
            let ends = last
                .iter()
                .any(|act| matches!(act, Act::Quit { failed: true }));
            assert_eq!(ends, main != main_first, "{last:?}");
        }
        assert!(!last.is_empty());
    }
}

#[test]
fn a_piece_of_a_file_is_the_page_s_that_asked_for_it() {
    let bytes = |of: &str| [b"\x89PNG\r\n\x1a\n", of.as_bytes()].concat();
    let blob = |of: &str| Digest::of(&bytes(of)).to_string();
    let asks = |app: &mut App, of: &str| {
        app.app(&sub(1, "canvas.changes"));
        let stream = app.frame("alice", "sub")["id"].clone();
        let item = json!({"t": "ev", "id": stream, "seq": 1, "data": {}});
        app.says("alice", &item);
        app.app(&json!({"t": "asset", "id": 2, "thread": THREAD, "blob": blob(of)}));
        app.told();
        app.posts.pop_front().unwrap()
    };
    let one = bytes("one");
    let piece = json!({"piece": {"media": "png", "size": one.len(),
        "base64": prima::b64::encode(&one)}});
    let answer = Raw::parse(&piece.to_string()).unwrap();
    // Its page is loaded anew, or its WebView dies and is made again, while
    // the answer is on its way.
    for dies in [false, true] {
        let mut app = App::live();
        let (home, before) = asks(&mut app, "one");
        let now = app.now();
        if dies {
            let acts = app.homes.main_gone(app.homes.generation, now);
            app.done(acts);
        }
        app.listens();
        let (_, after) = asks(&mut app, "two");
        assert_ne!(before.errand, after.errand);
        let came = Some(Ok(answer.clone()));
        let acts = app.homes.posted(&home, before.errand, came, now);
        app.done(acts);
        assert_eq!(app.told(), Vec::<Json>::new());
    }
}

#[test]
fn a_window_says_nothing_of_a_home_that_signed_its_person_out() {
    let mut app = App::live();
    app.app(&json!({"t": "unread", "unread": true}));
    assert_eq!(app.did(), ["unread true"]);
    app.says("alice", &json!({"t": "revoke", "reason": "signed_out"}));
    assert!(app.did().contains(&"unread false".to_owned()));
    // Another home's end is none of this window's.
    let mut app = App::live();
    app.app(&json!({"t": "unread", "unread": true}));
    app.did();
    app.says("bob", &json!({"t": "revoke", "reason": "signed_out"}));
    assert!(!app.did().contains(&"unread false".to_owned()));
}

fn version(text: &str) -> Version {
    Version::parse(text).unwrap()
}

impl App {
    /// There is a newer release.
    fn hears_of(&mut self, of: &str) {
        let now = self.now();
        let acts = self.homes.newer(version(of), now);
        self.done(acts);
    }

    /// The page of it that is up.
    fn update(&self) -> &Json {
        let page = &self.shown["page"];
        assert_eq!(page["page"], "update", "{}", self.shown);
        page
    }

    fn begins_update(&mut self) {
        self.submits(&json!({"page": "update"}));
    }

    fn closes(&mut self) {
        self.shown = {
            self.responds(Command::SystemClosed, json!({"t": "closed"}));
            Json::Null
        };
    }
}

#[test]
fn an_update_is_asked_about_and_names_the_homes_as_they_say_their_release() {
    let mut app = App::live();
    app.homes
        .enroll(origin("carol"), "carol", "alice@account")
        .unwrap();
    app.sent.insert("carol", VecDeque::new());
    app.did.clear();
    app.hears_of("2.2.0");
    let said = json!({"page": "update", "step": "asks", "this": "2.1.0", "newer": "2.2.0",
        "older": ["alice", "bob"], "unknown": ["carol"], "why": null});
    assert_eq!(*app.update(), said);
    assert_eq!(app.shown["showing"]["home"], Json::Null, "it is of no home");
    // One says so only now.
    app.connects_as("carol", ACT, 1, "2.2.0");
    assert_eq!(app.update()["unknown"], json!([]));
    assert_eq!(app.update()["older"], json!(["alice", "bob"]));
    assert_eq!(app.did(), [""; 0], "nothing is done before the answer");
}

#[test]
fn the_page_of_an_update_stays_until_the_app_starts_anew() {
    let mut app = App::live();
    app.hears_of("2.2.0");
    app.begins_update();
    assert_eq!(app.did(), ["update 2.2.0"]);
    assert_eq!(
        *app.update(),
        json!({"page": "update", "step": "fetching", "newer": "2.2.0"})
    );
    // Nothing begins it twice, and no other takes its place.
    app.begins_update();
    app.hears_of("2.3.0");
    assert_eq!(app.did(), ["say \"malformed\""]);
    assert_eq!(app.update()["newer"], "2.2.0");

    // It comes to nothing: its person is told why, and may try again.
    let now = app.now();
    let why = crate::update::NotUpdated::NotFetched;
    let acts = app.homes.not_updated(&why, now);
    app.done(acts);
    assert_eq!(
        (&app.update()["step"], &app.update()["why"]),
        (&json!("asks"), &json!(why.why()))
    );
    app.begins_update();
    assert_eq!(app.did(), ["update 2.2.0"]);
    let now = app.now();
    let (goes_on, acts) = app.homes.installs(now);
    app.done(acts);
    assert!(goes_on);
    assert_eq!(app.update()["step"], "installing");
    // Closed now, it is there again: nothing else may begin.
    app.responds(Command::SystemClosed, json!({"t": "closed"}));
    app.pass(1);
    assert_eq!(app.update()["step"], "installing");
    assert_eq!(app.did(), [""; 0]);
}

#[test]
fn an_update_that_is_closed_is_not_installed() {
    let mut app = App::live();
    app.hears_of("2.2.0");
    app.closes();
    app.hears_of("2.2.0");
    app.pass(1);
    assert_eq!(app.shown, Json::Null, "nor is it asked about again");
    // A later one is. Its person closes it while it is fetched.
    app.hears_of("2.3.0");
    app.begins_update();
    app.closes();
    assert_eq!(app.did(), ["update 2.3.0", "stop update"]);
    let now = app.now();
    let (goes_on, acts) = app.homes.installs(now);
    app.done(acts);
    assert!(!goes_on);
    assert_eq!(app.shown, Json::Null);
}

#[test]
fn a_newer_release_waits_for_whatever_is_up_and_takes_an_older_ones_place() {
    let mut app = App::live();
    let now = app.now();
    let acts = app.homes.open_switcher(now);
    app.done(acts);
    for of in ["2.1.0", "2.0.0", "2.2.0", "2.3.0"] {
        app.hears_of(of);
        assert_eq!(app.shown["page"]["page"], "homes", "{of}");
    }
    app.closes();
    app.pass(1);
    assert_eq!(app.update()["newer"], "2.3.0");
    app.hears_of("2.2.0");
    assert_eq!(app.update()["newer"], "2.3.0");
    app.hears_of("2.4.0");
    assert_eq!(app.update()["newer"], "2.4.0");
    app.closes();
    app.pass(1);
    assert_eq!(app.shown, Json::Null, "there is one page and no more");
}

#[test]
fn where_the_system_installs_the_app_its_person_is_given_the_command() {
    let mut app = App::live();
    app.hears_of("2.2.0");
    app.begins_update();
    assert_eq!(app.did(), ["update 2.2.0"]);
    let now = app.now();
    let (said, acts) = app.homes.fetched("sudo it".to_owned(), now);
    app.done(acts);
    assert!(said);
    let fetched =
        json!({"page": "update", "step": "fetched", "newer": "2.2.0", "command": "sudo it"});
    assert_eq!(*app.update(), fetched);
    app.begins_update();
    assert_eq!(
        app.did(),
        ["copy sudo it"],
        "the app does nothing else of it"
    );
    let page = app.homes.newer.as_ref().unwrap().page().unwrap();
    let now = app.now();
    let acts = app
        .homes
        .command_copied(page, Err(Fault::NotGranted.rejection()), now);
    app.done(acts);
    app.begins_update();
    assert_eq!(
        app.did().last().unwrap(),
        "copy sudo it",
        "it is there still"
    );
    let now = app.now();
    let acts = app.homes.command_copied(page, Ok(()), now);
    app.done(acts);
    app.shown = Json::Null;
    app.pass(1);
    assert_eq!(app.shown, Json::Null);
}
