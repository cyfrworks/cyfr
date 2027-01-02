// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use std::collections::VecDeque;

use prima::device::whose::HomeKey;
use prima::device::wire::Close;
use prima::digest::Digest;
use prima::websocket::Closed;
use prima::{Reason, Refusal};
use serde_json::{Value as Json, json};

use super::*;
use crate::by_link::ByLink;
use crate::kept::{Kept, Unread, Written};
use crate::keys::{Holder as _, HolderError, Presence as _};
use crate::links::{AttemptId, SCHEME};
use crate::oauth::Handed;
use crate::outside::{Clock as _, Millis};
use crate::passkeys::Ungiven;
use crate::routes::Route;
use crate::signin::{ATTEMPT_MS, Attempt, Called, Directory};
use crate::system::GUARD_MS;
use crate::system::menu::Choice;
use crate::testkit::{
    CATALOG_DIGEST, FakeClock, FakeDraw, FakeHolder, FakeHome, FakeLockWatch, FakeLog,
    FakePresence, FakeTransport, Holds, Lets, at_the_doors, confirm_signing, directory, following,
    wait_for,
};
use crate::transport::{Socket, Unmet};
use crate::whose::Met;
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

/// What of the account is kept otherwise than before, in a word.
fn of_the_account(before: &Kept, now: &Kept) -> Option<String> {
    if before.pending != now.pending {
        let word = if now.pending.is_some() {
            "keep"
        } else {
            "forget"
        };
        return Some(word.to_owned());
    }
    let account = now
        .account
        .as_ref()
        .filter(|_| before.account != now.account);
    account.map(|it| format!("remember {}", it.signed_in))
}

/// The homes of a device, and how its app stands.
fn homes_of(keys: Keys, sign_in: SignIn) -> Homes {
    homes_on("Laptop", keys, sign_in)
}

/// The same, on a computer that is called `written`.
fn homes_on(written: &str, keys: Keys, sign_in: SignIn) -> Homes {
    let draw = Arc::new(FakeDraw::default());
    let release = Version::new(2, 1, 0);
    let room = assets::DESK_CACHE_BYTES;
    Homes::new(
        Catalog::GENERATED,
        release,
        draw,
        keys,
        sign_in,
        written,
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
    /// Each home's end of the device's channel, by its origin.
    doors: BTreeMap<String, FakeHome>,
    /// The homes that were left since.
    left: Vec<String>,
    /// Where the network was told that each home is, in order, and by which link
    /// where it is by one.
    gone: Vec<(String, String)>,
    /// The account's pages that were opened.
    pages: Vec<String>,
    through: Vec<(String, ByLink)>,
    /// What passkey the system was asked for last.
    asked: Option<Ask>,
    /// The page that stood there as it was.
    asked_over: Json,
    /// The last link that was asked where it leads, and its number.
    leads: Option<(u64, PlainLink, TunnelKey)>,
    /// By which key each home is held to have to show itself.
    knows: Vec<(String, HomeKey)>,
    /// What each home was sent and has not answered, in order.
    sent: BTreeMap<&'static str, VecDeque<Json>>,
    posts: VecDeque<(Home, Post)>,
    /// What each generation of the application was told.
    told: Vec<(u64, Json)>,
    /// What the last presentation was, and its token.
    shown: Json,
    /// The last arming that it was told of.
    arm: u64,
    prompts: Vec<CardFace>,
    /// What a form was told of its calls, and of what it follows.
    heard: Vec<Json>,
    /// What was last to be kept, and whether the disk has no room for more.
    kept: Option<Kept>,
    is_full: bool,
    /// Whether nothing there can be set aside either.
    is_stuck: bool,
    /// After how many more writes it has none.
    is_full_after: Option<usize>,
    /// What was there before and after each write, with what the device's key was.
    cuts: Vec<(Kept, Holds)>,
    /// The same with all that the host's own pages said, one after another.
    life: Vec<owed::Life>,
    /// Whether the host does not hear of a write for now, and what came of those that it
    /// did not.
    holds_writes: bool,
    unheard_writes: VecDeque<Written>,
    /// What else there was to do, each in a word.
    did: Vec<String>,
    /// The words of what the surface was last told is refused.
    said: String,
    /// Who asked last for text on the clipboard.
    copies: Option<Asker>,
    /// What stands in the menu at the name of the home, while that is open.
    menu: Vec<Offer>,
    /// How many windows were made for what the host asks, and how many taken
    /// away.
    windows: [u32; 2],
    /// Each presentation there was, by what it is: a card, or which page.
    /// And each time the document was told that nothing stands there any
    /// more, by `closed`: what takes another's place does so without that.
    seen: Vec<String>,
    /// Each home that a list there was had a row of.
    listed: BTreeSet<String>,
    /// What the person was called for.
    called: Vec<Option<Calls>>,
    /// The notices that stand, each by its place with its two lines, and how
    /// many were given.
    notices: BTreeMap<u64, [String; 2]>,
    given: usize,
    /// What the app's icon says.
    icon: usize,
}

impl App {
    fn new() -> Self {
        Self::on(DeviceState::Unlocked)
    }

    /// The program starts while the device is locked.
    fn behind_a_lock() -> Self {
        Self::on(DeviceState::Locked)
    }

    fn on(state: DeviceState) -> Self {
        let clock = Arc::new(FakeClock::at(1_000));
        let watch = Arc::new(FakeLockWatch::unlocked());
        watch.set(state);
        let holder = Arc::new(FakeHolder::new([3; 32], watch.clone()));
        let keys = Keys::new(holder.clone(), watch.clone(), Box::new(|_| ()));
        let mut homes = homes_of(keys, following(&holder, true));
        let mut doors = BTreeMap::new();
        for name in ["alice", "bob"] {
            let door = FakeHome::new(origin(name), holder.key());
            let known = Some(door.known());
            doors.insert(origin(name).as_str().to_owned(), door);
            homes
                .enroll(origin(name), Places::default(), name, known)
                .unwrap();
        }
        Self {
            homes,
            net: FakeTransport::default(),
            presence: FakePresence::new(clock.clone()),
            clock,
            watch,
            holder,
            doors,
            left: Vec::new(),
            gone: Vec::new(),
            pages: Vec::new(),
            through: Vec::new(),
            asked: None,
            asked_over: Json::Null,
            leads: None,
            knows: Vec::new(),
            sent: ["alice", "bob", "carol"]
                .map(|name| (name, VecDeque::new()))
                .into(),
            posts: VecDeque::new(),
            told: Vec::new(),
            shown: Json::Null,
            arm: 0,
            prompts: Vec::new(),
            heard: Vec::new(),
            kept: None,
            is_full: false,
            is_stuck: false,
            is_full_after: None,
            cuts: Vec::new(),
            life: Vec::new(),
            holds_writes: false,
            unheard_writes: VecDeque::new(),
            did: Vec::new(),
            said: String::new(),
            copies: None,
            menu: Vec::new(),
            windows: [0; 2],
            seen: Vec::new(),
            listed: BTreeSet::new(),
            called: Vec::new(),
            notices: BTreeMap::new(),
            given: 0,
            icon: 0,
        }
    }

    /// Nobody is signed in, and the page of that is the only window.
    fn signed_out() -> Self {
        Self::signed_out_on(false)
    }

    /// The same, on a system that gives this app the passkeys of the account
    /// pages where it `has_passkeys`.
    fn signed_out_on(has_passkeys: bool) -> Self {
        let mut app = Self::new();
        let holder = Arc::new(FakeHolder::empty(app.watch.clone()));
        let keys = Keys::new(holder.clone(), app.watch.clone(), Box::new(|_| ()));
        let sign_in = SignIn::new(holder, directory(), None).with_passkeys(has_passkeys);
        app.homes = homes_of(keys, sign_in);
        let now = app.now();
        let acts = app.homes.begin(Ok(Kept::default()), None, now);
        app.done(acts);
        app
    }

    /// The person uses the passkey of `log` for what the system asked last.
    fn gives(&mut self, log: &FakeLog) {
        let (ask, now) = (self.asked.take().unwrap(), self.now());
        let came = Ok(log.gives(&ask.challenge));
        let acts = self.homes.given(&ask.challenge, came, now);
        self.done(acts);
    }

    /// The directory answers with `log`.
    fn reads_log(&mut self, log: &FakeLog) {
        let (directory, now) = (
            Directory::Answered {
                log: log.values(),
                handle: Called::Held("alice".to_owned()),
            },
            self.now(),
        );
        let acts = self.homes.account_read(&log.account(), &directory, now);
        self.done(acts);
    }

    /// There is no home any more, and the list of none is the only window.
    fn homeless() -> Self {
        let mut app = Self::live();
        let now = app.now();
        for name in ["alice", "bob"] {
            let acts = app.homes.remove(&origin(name), now);
            app.done(acts);
        }
        app.did();
        let going = app.homes.generation;
        assert!(app.homes.main_gone(going, now).is_empty());
        app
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
        let now = self.now();
        // What the host says of a write is done after all that it said before.
        let mut next = Vec::new();
        for act in at_the_doors(&mut self.homes, &mut self.doors, acts, now) {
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
                    self.windows[0] += 1;
                    let now = self.now();
                    let acts = self.homes.system_listen(instance, now);
                    self.done(acts);
                    continue;
                }
                Act::ToSystem { told, .. } => {
                    let told: Json = serde_json::from_str(&told.write()).unwrap();
                    if told.get("showing").is_some() {
                        let page = told["page"]["page"].as_str().or(told["t"].as_str());
                        self.seen.extend(page.map(str::to_owned));
                        let rows = told["page"]["homes"].as_array().into_iter().flatten();
                        let homes = rows.filter_map(|it| it["home"].as_str());
                        self.listed.extend(homes.map(str::to_owned));
                        self.life.push(owed::Life::Shows(told["page"].clone()));
                        (self.shown, self.arm) = (told, 0);
                    } else if told["t"] == "arm" {
                        self.arm = told["nth"].as_u64().unwrap();
                    } else if told["t"] == "close" && told["why"] != "replaced" {
                        self.seen.push("closed".to_owned());
                        self.life.push(owed::Life::Closes);
                    } else if told["t"] == "say" {
                        self.did.push(format!("say {}", told["refusal"]["reason"]));
                        let reason = told["refusal"]["reason"].as_str().unwrap();
                        self.life.push(owed::Life::Says(reason.to_owned()));
                        self.said = told["refusal"]["message"].as_str().unwrap().to_owned();
                    } else if told["t"] == "ret" || told["t"] == "changes" {
                        assert_eq!(told["token"], self.shown["showing"]["token"]);
                        self.heard.push(told);
                    }
                    continue;
                }
                Act::Prompt(face) => {
                    self.prompts.push(face);
                    continue;
                }
                Act::Lead { number, link, key } => {
                    self.leads = Some((number, link, key));
                    continue;
                }
                Act::CreateMain { generation, home } => {
                    format!("create {generation} {}", home.host())
                }
                Act::DestroyMain { generation, .. } => format!("destroy {generation}"),
                Act::HideMain => "hide".to_owned(),
                Act::GiveWay => "give way".to_owned(),
                Act::ShowMain => "show".to_owned(),
                // The platform says so.
                Act::DestroySystem { instance } => {
                    self.windows[1] += 1;
                    self.life.push(owed::Life::Closes);
                    let now = self.now();
                    let acts = self.homes.system_gone(instance, now);
                    self.done(acts);
                    continue;
                }
                Act::Menu(offers) => {
                    self.menu = offers;
                    continue;
                }
                Act::Unmade { webview } => format!("unmade {webview}"),
                Act::Keep(kept) => {
                    let before = self.kept.clone().unwrap_or_default();
                    match &mut self.is_full_after {
                        Some(0) => (self.is_full, self.is_full_after) = (true, None),
                        Some(left) => *left -= 1,
                        None => {}
                    }
                    self.may_end_with(before.clone());
                    // As the shell's store does it (`shell/src/store.rs`).
                    let came = match (self.is_full, before.is_called_off_by(&kept)) {
                        (false, _) => Written::Done,
                        (true, true) if !self.is_stuck => Written::Aside,
                        (true, _) => Written::Not,
                    };
                    match came {
                        Written::Done => self.kept = Some((*kept).clone()),
                        Written::Aside => self.kept = Some(before.clone().aside()),
                        Written::Not => {}
                    }
                    let is = self.kept.clone().unwrap_or_default();
                    self.may_end_with(is);
                    if self.holds_writes {
                        self.unheard_writes.push_back(came);
                    } else {
                        let now = self.now();
                        next.extend(self.homes.was_kept(came, now));
                    }
                    match of_the_account(&before, &kept) {
                        Some(word) => word,
                        None => continue,
                    }
                }
                Act::Open(Text(address)) => {
                    self.pages.push(address);
                    "open".to_owned()
                }
                Act::Ask(ask) => {
                    self.asked = Some(ask);
                    self.asked_over = self.shown["page"].clone();
                    "ask".to_owned()
                }
                Act::Unask => "unask".to_owned(),
                Act::Visit(home) => format!("visit {}", home.host()),
                Act::Guide => "guide".to_owned(),
                Act::Licences => "licences".to_owned(),
                Act::Read(_) => "read".to_owned(),
                Act::Append(..) => "append".to_owned(),
                Act::Update(version) => format!("update {version}"),
                Act::StopUpdate => "stop update".to_owned(),
                Act::CopyCommand { command, .. } => format!("copy {command}"),
                Act::Provider { asker, page } => {
                    let acts = self.homes.replied(asker, Ok(Reply::Opened));
                    self.done(acts);
                    format!("provider {}", page.site())
                }
                Act::Redeem(it) => format!("redeem {}", it.home.host()),
                Act::Quit { failed } => format!("quit{}", if failed { " failed" } else { "" }),
                Act::EndPrompt(_) => "end prompt".to_owned(),
                Act::Copy { asker, .. } => {
                    self.copies = Some(asker);
                    "copy".to_owned()
                }
                Act::Save { name, .. } => format!("save {name}"),
                Act::Write { bytes, .. } => format!("write {}", bytes.escape_ascii()),
                Act::Pick { accept, many, .. } => format!("pick {accept:?} {many}"),
                Act::Browse { asker, page } => {
                    // What the application asked for is answered by its test.
                    if matches!(asker, Asker::Form(_)) {
                        let acts = self.homes.replied(asker, Ok(Reply::Opened));
                        self.done(acts);
                    }
                    format!("browse {}", page.as_str())
                }
                Act::Unread(unread) => format!("unread {unread}"),
                Act::Calls(what) => {
                    self.called.push(what);
                    continue;
                }
                Act::Tells { place, title, says } => {
                    self.notices.insert(place, [title, says]);
                    self.given += 1;
                    continue;
                }
                Act::TellsNoMore { place } => {
                    assert!(self.notices.remove(&place).is_some(), "it stands");
                    continue;
                }
                Act::Counts(count) => {
                    assert_ne!(std::mem::replace(&mut self.icon, count), count);
                    continue;
                }
            };
            self.did.push(word);
        }
        for (home, net) in self.net.taken() {
            let name = home.host().split('.').next().unwrap().to_owned();
            match net {
                Net::Send(_, Text(text)) => {
                    let frame = serde_json::from_str(&text).unwrap();
                    self.sent.get_mut(&*name).unwrap().push_back(frame);
                }
                Net::Post(post) => self.posts.push_back((home, post)),
                Net::Abort(errand) => {
                    self.posts.retain(|(_, post)| post.errand != errand);
                    self.did.push("abort".to_owned());
                }
                Net::Leave => self.left.push(name),
                Net::Through(route) => self.goes_by(&home, route),
                Net::Knows(key) => self.knows.push((name, key)),
                Net::Dial(_) | Net::Close(_) => {}
                Net::Look | Net::Redeem { .. } => panic!("a home answers it"),
            }
        }
        // A Mac and GNOME take the window that asks off the screen with the
        // application's, and tell nobody.
        let asks = self.homes.surface.instance().is_some();
        assert!(
            !(asks && self.homes.is_unseen()),
            "it asks where nobody sees it"
        );
        if !next.is_empty() {
            self.done(next);
        }
    }

    /// The program could end now, and the next start find `kept`.
    fn may_end_with(&mut self, kept: Kept) {
        self.cuts.push((kept.clone(), self.holder.holds()));
        let holder = self.holder.as_it_is();
        self.life.push(owed::Life::Finds(Box::new(kept), holder));
    }

    /// The network is told by which way a home is reached.
    fn goes_by(&mut self, home: &Home, route: Route) {
        let name = home.host().split('.').next().unwrap().to_owned();
        let address = route.home().as_str().to_owned();
        self.gone.push((name.clone(), address));
        if let Route::Link(by) = route {
            self.through.push((name, by));
        }
    }

    /// What comes with a socket to the home `name`.
    fn met(&self, name: &str) -> Met {
        let door = &self.doors[origin(name).as_str()];
        door.met(self.now().wall)
    }

    /// The home is gone to once it is due, and nobody is met there for this.
    fn comes_to_nothing(&mut self, home: &Home, why: Unmet) {
        let at = self.homes.at(home).unwrap();
        let due = self.homes.homes[at].channel.due().unwrap();
        self.clock.pass(due.saturating_sub(self.now().steady));
        let now = self.now();
        let acts = self.homes.tick(now);
        let dials = |act: &Act| {
            matches!(
                act,
                Act::Net {
                    net: Net::Dial(_),
                    ..
                }
            )
        };
        assert!(acts.iter().any(dials), "{acts:?}");
        for act in acts {
            if let Act::Net {
                home,
                net: Net::Through(route),
            } = act
            {
                self.goes_by(&home, route);
            }
        }
        let acts = self.homes.unmet(home, None, why, now);
        self.done(acts);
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
        let socket = self.socket(name);
        let text = frame.to_string();
        let acts = self.homes.text(&origin(name), socket, &text, now);
        self.done(acts);
    }

    /// The last `/sync` of a home that was dialed.
    fn socket(&self, name: &str) -> Socket {
        let at = self.homes.at(&origin(name)).unwrap();
        self.homes.homes[at].socket(Line::Sync)
    }

    fn connects(&mut self, name: &str, activation: &str, nth: u8) {
        self.connects_as(name, activation, nth, "2.1.0");
    }

    /// The same, of a home that is of this release.
    fn connects_as(&mut self, name: &str, activation: &str, nth: u8, release: &str) {
        let now = self.now();
        let acts = self.homes.connect(&origin(name), None, now).unwrap();
        self.done(acts);
        let socket = self.socket(name);
        let met = self.met(name);
        let acts = self.homes.opened(&origin(name), socket, met, now);
        self.done(acts);
        self.says(
            name,
            &json!({"t": "ready", "activation": activation,
            "session_id": session(nth), "session_expires": 1, "app": "",
            "catalog": CATALOG_DIGEST, "release": release}),
        );
    }

    /// Its `/sync` closes, and nobody says why.
    fn loses(&mut self, name: &str) {
        let (now, socket) = (self.now(), self.socket(name));
        let acts = self.homes.closed(&origin(name), socket, None, now);
        self.done(acts);
        self.sent.get_mut(name).unwrap().clear();
    }

    /// Loses a home and has it back at once.
    fn reconnects(&mut self, name: &str, activation: &str, nth: u8) {
        self.loses(name);
        self.finds(name, activation, nth);
    }

    /// A home that was lost is dialed, and there.
    fn finds(&mut self, name: &str, activation: &str, nth: u8) {
        let now = self.now();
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

    /// The application's page ends by itself, and whatever may be tried again
    /// in the next moments is.
    fn falls(&mut self) {
        let (generation, now) = (self.homes.generation, self.now());
        let acts = self.homes.main_gone(generation, now);
        self.done(acts);
        self.pass(2_000);
    }

    /// The page of what the host asks ends by itself.
    fn asking_falls(&mut self) {
        let (instance, now) = (self.homes.surface.instance().unwrap(), self.now());
        let acts = self.homes.system_gone(instance, now);
        self.done(acts);
    }

    fn is_put_out_by(&mut self, name: &str) {
        self.is_put_out(&origin(name));
    }

    /// The home lets the device in no more, and says so again as it says hello
    /// once more.
    fn is_put_out(&mut self, home: &Home) {
        self.doors.get_mut(home.as_str()).unwrap().lets = Lets::Nobody;
        for close in [Close::StandingEnded, Close::Unproven] {
            let at = self.homes.at(home).unwrap();
            let socket = self.homes.homes[at].socket(Line::Device);
            let why = Closed {
                code: close.code(),
                reason: String::new(),
            };
            let acts = self.homes.closed(home, socket, Some(&why), self.now());
            self.done(acts);
        }
    }

    /// The person closes the window of what the host asks, which goes by that.
    fn dismisses(&mut self) {
        let (instance, now) = (self.homes.surface.instance().unwrap(), self.now());
        let acts = self.homes.system_dismissed(instance, now);
        self.done(acts);
        let acts = self.homes.system_gone(instance, now);
        self.done(acts);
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

    /// Its person is here, or is so no more.
    fn attended(&mut self, is: bool) {
        let now = self.now();
        let acts = self.homes.attended(is, now);
        self.done(acts);
    }

    /// The window of the surface is in front, where there is one.
    fn is_in_front(&mut self) {
        if self.homes.surface.is_there() {
            let now = self.now();
            self.homes.surface.has_front(true, now.steady);
        }
    }

    /// Its person is at that, and the guard passes.
    fn arms(&mut self) {
        self.is_in_front();
        self.pass(GUARD_MS);
    }

    fn responds(&mut self, command: Command, message: Json) {
        self.arms();
        self.says_by(command, message);
    }

    /// The system document says something now, whatever its guard.
    fn says_by(&mut self, command: Command, mut message: Json) {
        message["token"] = self.shown["showing"]["token"].clone();
        message["arm"] = self.arm.into();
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

    /// The form that is presented calls its home, once it is armed.
    fn calls(&mut self, id: u64, op: &str, args: &Json) {
        self.responds(
            Command::SystemCall,
            json!({"t": "call", "id": id, "op": op, "args": args}),
        );
    }

    /// The system document says that it closed what it was shown.
    fn closes(&mut self) {
        self.responds(Command::SystemClosed, json!({"t": "closed"}));
    }

    /// The person chooses in the menu at the name of the home, or closes it.
    fn chooses(&mut self, choice: Option<Choice>) {
        self.menu.clear();
        let now = self.now();
        let acts = self.homes.chose(choice, now);
        self.done(acts);
    }

    /// The person opens the list of their homes, by the program's menu.
    fn lists(&mut self) {
        let now = self.now();
        let acts = self.homes.pressed(Entry::Homes, now);
        self.done(acts);
    }

    /// The lines of the menu, with a mark at the home that is shown.
    fn offers(&self) -> Vec<String> {
        let line = |it: &Offer| format!("{}{}", if it.is_shown { "* " } else { "" }, it.label);
        self.menu.iter().map(line).collect()
    }

    /// The person takes up again what was set aside, by the program's menu.
    fn takes_up(&mut self) {
        let now = self.now();
        let acts = self.homes.pressed(Entry::Cards, now);
        self.done(acts);
    }

    /// The person signs the `nth` card of alice's, and the home takes it.
    fn signs(&mut self, nth: u8) {
        self.card("alice", &confirmation("alice", nth));
        self.verdict("sign");
        self.attends();
        self.answers("alice", "system.settle", &json!({"ok": {}}));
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
fn a_person_is_called_for_each_card_that_comes_to_ask_and_for_none_twice() {
    let mut app = App::live();
    app.attended(true);
    let called = |app: &mut App| std::mem::take(&mut app.called);
    let another = Some(Calls::Card);
    app.card("alice", &line(1));
    assert_eq!(called(&mut app), [another]);
    // Behind the first, and of another home.
    app.card("bob", &line(2));
    assert_eq!(called(&mut app), [another]);
    // It is the same card, told again.
    let mut told = line(2);
    told["revision"] = 1.into();
    app.card("bob", &told);
    // One that was begun elsewhere comes up by nobody's press but theirs.
    app.card("alice", &confirmation("alice", 3));
    // The first is over, and the second asks still.
    let over = |nth: u8| {
        let mut over = line(nth);
        over["revision"] = 2.into();
        over["state"] = "expired".into();
        over
    };
    app.card("alice", &over(1));
    assert_eq!(called(&mut app), []);
    // That the one they had before them is over is said on a page of its
    // own, which waits for no answer.
    app.card("bob", &over(2));
    assert_eq!(called(&mut app), [Some(Calls::Word)]);
    // The next card is another again, and they answer it.
    app.card("bob", &line(4));
    assert_eq!(called(&mut app), [another]);
    app.closes();
    assert_eq!(called(&mut app), []);
    app.verdict("allow_once");
    app.answers("bob", "system.settle", &json!({"ok": {}}));
    assert_eq!(called(&mut app), [None]);
}

#[test]
fn a_person_is_called_for_a_page_that_comes_by_itself_while_no_card_asks() {
    let mut app = App::live();
    app.attended(true);
    let called = |app: &mut App| std::mem::take(&mut app.called);
    let word = Some(Calls::Word);
    // Their device was removed from the home, and the list says so.
    let (home, now) = (origin("alice"), app.now());
    let socket = app.homes.homes[app.homes.at(&home).unwrap()].socket(Line::Device);
    let why = Closed {
        code: Close::StandingEnded.code(),
        reason: String::new(),
    };
    let acts = app.homes.closed(&home, socket, Some(&why), now);
    app.done(acts);
    assert_eq!(app.shown["page"]["page"], "homes");
    assert_eq!(called(&mut app), [word]);
    let says = |app: &mut App| {
        let acts = app.homes.says(Notice::NotFinished, now);
        app.done(acts);
    };
    says(&mut app);
    assert_eq!(called(&mut app), [word], "another behind it");
    // While a card asks for an answer, that is what they are called for.
    app.card("bob", &line(1));
    says(&mut app);
    assert_eq!(called(&mut app), [Some(Calls::Card)]);
    for _ in 0..3 {
        app.closes();
    }
    assert_eq!(app.shown["card"]["card"], card_id(1).to_string());
    says(&mut app);
    assert_eq!(called(&mut app), []);
    app.verdict("allow_once");
    app.answers("bob", "system.settle", &json!({"ok": {}}));
    assert_eq!(
        called(&mut app),
        [word],
        "what came behind the card is there"
    );
    app.closes();
    assert_eq!(called(&mut app), [None]);
}

#[test]
fn a_person_is_called_as_they_are_signed_out_before_a_window_goes_for_it() {
    let mut app = App::live();
    app.card("alice", &line(1));
    app.called.clear();
    let now = app.now();
    let acts = app.homes.sign_out(now);
    let of_note = |act: &Act| match act {
        Act::Calls(what) => Some(format!("{what:?}")),
        Act::DestroyMain { .. } => Some("the application goes".to_owned()),
        _ => None,
    };
    let order: Vec<String> = acts.iter().filter_map(of_note).collect();
    assert_eq!(order, ["None", "Some(SignedOut)", "the application goes"]);
    app.done(acts);
    // The page that asks them to sign in is there, and was not called for apart.
    assert_eq!(app.shown["page"]["page"], "sign_in");
    assert_eq!(app.called, [None, Some(Calls::SignedOut)]);
}

#[test]
fn a_card_of_a_home_that_is_out_of_reach_stands_in_nobodys_way() {
    let mut app = App::live();
    app.card("bob", &line(1));
    app.loses("alice");
    assert!(app.homes.surface.is_open(), "another home's");
    app.loses("bob");
    assert!(!app.homes.surface.is_open());
    // Its person goes on with their other home, and with the list of them.
    app.told.clear();
    app.app(&host(1, "homes"));
    assert_eq!(app.offers()[..2], ["* alice", "bob · 1 card waiting"]);
    app.chooses(Some(Choice::All));
    assert_eq!(app.shown["page"]["page"], "homes");
    assert_eq!(app.shown["page"]["homes"][1]["waiting"], 1);
    app.closes();
    app.reconnects("bob", ACT, 1);
    assert_eq!(app.shown["card"]["card"], card_id(1).to_string());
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
        let acts = app.homes.show(&origin(name), now);
        assert!(acts.iter().all(|it| matches!(it, Act::Keep(_))), "{acts:?}");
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
    app.falls();
    assert_eq!(app.did(), [format!("create {} alice.example", old + 1)]);
    app.listens();
    let told = app.told();
    assert_eq!(told[0]["draft"], "half a");
    // And they are on the page they were on, which the first message alone says.
    assert_eq!(told[0]["page"], "settings.shares");
    assert!(told[1..].iter().all(|it| it.get("page").is_none()));
}

/// A home that lets this computer in no more leaves nothing of what was
/// being written at the host. The application cannot have the host let go of
/// it then: nothing but what is the host's own is taken once the session is
/// over.
#[test]
fn a_draft_is_let_go_of_as_the_home_lets_nobody_in() {
    let mut app = App::live();
    app.app(&json!({"t": "draft", "draft": "half a"}));
    let (home, now) = (origin("alice"), app.now());
    app.doors.get_mut(home.as_str()).unwrap().lets = Lets::Nobody;
    let at = app.homes.at(&home).unwrap();
    let socket = app.homes.homes[at].socket(Line::Device);
    let why = Closed {
        code: Close::StandingEnded.code(),
        reason: String::new(),
    };
    let acts = app.homes.closed(&home, socket, Some(&why), now);
    app.done(acts);
    let told = app.told();
    let home = told.iter().rfind(|it| it["t"] == "home").unwrap();
    assert_eq!(home["home"]["state"], "signed_out");
    let (generation, epoch) = (
        app.homes.generation,
        app.homes.realm().unwrap().bridge.epoch(),
    );
    let lets_go = json!({"t": "draft", "draft": ""});
    assert_eq!(
        app.posts_as(generation, epoch, &lets_go),
        Err(Fault::EpochOver)
    );
    app.listens();
    let told = app.told();
    assert_eq!(told[0]["t"], "home");
    assert!(told[0].get("draft").is_none(), "{}", told[0]);
}

#[test]
fn a_document_listens_before_it_posts() {
    let mut app = App::live();
    let generation = app.homes.generation;
    app.falls();
    let (next, now) = (app.homes.generation, app.now());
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
    app.app(&json!({"t": "host", "id": 4, "act": "security"}));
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
    let asker = |load| Asker::App {
        generation,
        load,
        id: 3,
    };
    let acts = app.homes.replied(asker(0), Ok(Reply::Copied));
    app.done(acts);
    app.answers("alice", "message.send", &json!({"ok": {}}));
    assert_eq!(app.told(), Vec::<Json>::new());
    let acts = app.homes.replied(asker(1), Ok(Reply::Copied));
    app.done(acts);
    assert_eq!(app.told()[0]["msg"]["ok"], json!({"copied": {}}));
}

/// A call that waited for its home and never left is not one of which nobody
/// knows: as its session ends the application is told that the session is over,
/// and that the answer was lost only of what was on its way.
#[test]
fn a_call_that_never_left_is_not_uncertain_as_its_session_ends() {
    let mut app = App::live();
    app.app(&op(1, "message.send"));
    app.loses("alice");
    // The home is out of reach: these wait in the host, whatever kind they are.
    app.app(&op(2, "message.send"));
    app.app(&op(3, "thread.stop"));
    app.told.clear();
    app.finds("alice", ACT, 2);
    let told = app.told();
    let said = |id: u64| -> Vec<(&Json, &Json)> {
        told.iter()
            .filter(|it| it["epoch"] == 1 && it["msg"]["id"] == id)
            .map(|it| {
                let refusal = &it["msg"]["refusal"];
                (&refusal["class"], &refusal["reason"])
            })
            .collect()
    };
    assert_eq!(said(1), [(&json!("uncertain"), &json!("uncertain"))]);
    for never_left in [2, 3] {
        assert_eq!(said(never_left), [(&json!("stale"), &json!("epoch_over"))]);
    }
    // Each is told before the application hears of the next session.
    let home = told.iter().rposition(|it| it["t"] == "home").unwrap();
    assert!(told[home + 1..].iter().all(|it| it["msg"]["id"].is_null()));
    assert_eq!(told[home]["home"]["epoch"], 2);
}

#[test]
fn another_session_is_another_epoch() {
    let mut app = App::live();
    app.app(&op(1, "message.send"));
    app.app(&sub(2, "thread.events"));
    app.card("alice", &confirmation("alice", 1));
    app.takes_up();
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
    app.loses("alice");
    let now = app.now();
    let acts = app.homes.wake(now);
    app.done(acts);
    app.told.clear();
    app.says(
        "alice",
        &json!({"t": "ready", "activation": ACT, "session_id": session(1),
        "session_expires": 1, "app": "", "catalog": Digest::of(b"other").to_string(),
        "release": "1.0.0"}),
    );
    let told = app.told();
    let home = told.iter().rfind(|it| it["t"] == "home").unwrap();
    assert_eq!(home["home"]["state"], "mismatch");
    // It is the one before its person, who is told why it stands still.
    let row = &app.shown["page"]["homes"][0];
    assert_eq!(row["note"], json!({"home_older": {}}));
    app.responds(Command::SystemClosed, json!({"t": "closed"}));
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

#[test]
fn a_card_that_was_set_aside_is_asked_again_from_the_application() {
    let mut app = App::live();
    app.card("alice", &line(1));
    app.closes();
    assert_eq!(app.homes.surface.instance(), None, "nothing is asked now");
    // It waits, and the application is told so, and may open a page.
    let asking = json!({"t": "sys_state", "open": false, "waiting": 1});
    assert_eq!(app.told().last(), Some(&asking));
    app.lists();
    assert_eq!(app.shown["page"]["page"], "homes");
    app.closes();
    app.app(&host(2, "cards"));
    assert_eq!(app.shown["card"]["card"], card_id(1).to_string());
    let shown = json!({"epoch": 1, "msg": {"t": "ret", "id": 2, "ok": {"shown": {}}}});
    assert!(app.told().contains(&shown));
}

/// What the application itself waits for is before its person until they
/// answer it.
#[test]
fn a_card_that_a_call_of_the_application_waits_for_is_not_set_aside() {
    let mut app = App::live();
    app.app(&op(1, "message.send"));
    app.answers("alice", "message.send", &needs(1));
    app.card("alice", &confirmation("alice", 1));
    assert_eq!(app.shown["own"], true);
    app.closes();
    assert!(app.homes.surface.instance().is_some(), "it is asked still");
    // A line that is presented as a call comes to wait for it is so anew.
    let mut app = App::live();
    app.app(&op(1, "message.send"));
    app.card("alice", &line(1));
    assert_eq!(app.shown.get("own"), None);
    let before = app.shown["showing"]["token"].clone();
    app.answers("alice", "message.send", &needs(1));
    assert_eq!(app.shown["own"], true);
    assert_ne!(app.shown["showing"]["token"], before);
}

/// Somebody began it in a browser, or on another device: it is counted, and
/// takes nobody from what they are at here.
#[test]
fn a_card_to_sign_that_was_begun_elsewhere_does_not_come_up_by_itself() {
    let mut app = App::live();
    app.card("alice", &confirmation("alice", 1));
    assert_eq!(app.homes.surface.instance(), None);
    assert_eq!(app.homes.what_waits().aside, 1);
    let waits = json!({"t": "sys_state", "open": false, "waiting": 1});
    assert_eq!(app.told().last(), Some(&waits));
    // Every other card opens as it comes.
    app.card("alice", &line(2));
    assert_eq!(app.shown["card"]["card"], card_id(2).to_string());
    app.verdict("deny");
    app.answers("alice", "system.settle", &json!({"ok": {}}));
    // Taken up, it may be signed here.
    app.takes_up();
    assert_eq!(app.shown["card"]["card"], card_id(1).to_string());
    app.verdict("sign");
    app.attends();
    let settle = app.answers("alice", "system.settle", &json!({"ok": {}}));
    assert!(settle["args"]["signed"].is_string());
    // One that a call of this app comes to wait for is asked at once,
    // whichever of the two came first.
    let mut app = App::live();
    app.card("alice", &confirmation("alice", 1));
    assert_eq!(app.homes.surface.instance(), None);
    app.app(&op(1, "message.send"));
    app.answers("alice", "message.send", &needs(1));
    assert_eq!(app.shown["own"], true);
    assert_eq!(app.homes.what_waits().aside, 0);
}

#[test]
fn the_programs_menu_leads_to_what_is_the_hosts_own() {
    let mut app = App::live();
    let presses = |app: &mut App, entry: Entry| {
        let now = app.now();
        let acts = app.homes.pressed(entry, now);
        app.done(acts);
    };
    presses(&mut app, Entry::Security);
    let page = &app.shown["page"];
    assert_eq!(
        (&page["page"], &page["form"]),
        (&"form".into(), &"security".into())
    );
    assert_eq!(
        app.shown["showing"]["home"]["origin"],
        "https://alice.example"
    );
    // Nothing of it opens over what is presented.
    presses(&mut app, Entry::Homes);
    assert_eq!(app.shown["page"]["page"], "form");
    app.closes();
    presses(&mut app, Entry::Homes);
    assert_eq!(app.shown["page"]["page"], "homes");
    app.closes();
    // The cards that were set aside are counted for it, and asked again.
    app.card("bob", &line(1));
    app.closes();
    assert_eq!(app.homes.what_waits().aside, 1);
    assert!(!app.homes.surface.is_open());
    presses(&mut app, Entry::Cards);
    assert_eq!(app.shown["card"]["card"], card_id(1).to_string());
    assert_eq!(app.homes.what_waits().aside, 0);
    // Whose each part of the program is opens beside the app.
    let before = app.shown.clone();
    app.did.clear();
    presses(&mut app, Entry::Licences);
    assert_eq!(
        (&app.did, &app.shown),
        (&vec!["licences".to_owned()], &before)
    );
    // Signing out asks how, and takes it and everything else away.
    presses(&mut app, Entry::SignOut);
    app.comes();
    assert_eq!(app.shown["page"]["page"], "sign_out");
    app.submits(&json!({"page": "sign_out", "act": {"sign_out": {}}}));
    assert!(!app.homes.is_signed_in());
    assert_eq!(
        app.shown["page"],
        json!({"page": "sign_in", "step": "start", "accounts": "account.example",
            "left": "signed_out"})
    );
    // With no home shown there is no page of one.
    presses(&mut app, Entry::Security);
    assert_eq!(app.shown["page"]["page"], "sign_in");
}

/// Who presses as a card runs out, is taken back or changes is not told
/// that somebody answered in their name.
#[test]
fn a_late_answer_is_told_what_the_home_said_and_no_more() {
    let refuses = |class, reason, says: &'static str| json!({"refusal": GateRejection::from(Refusal::new(class, Reason::new(reason), says))});
    for says in ["This card has expired.", "This card was withdrawn."] {
        let mut app = App::live();
        app.card("alice", &line(1));
        app.verdict("deny");
        let late = refuses(Class::Conflict, "card_settled", says);
        app.answers("alice", "system.settle", &late);
        let page = &app.shown["page"];
        assert_eq!(
            (&page["notice"], &page["says"]),
            (&"late".into(), &says.into())
        );
    }
    let mut app = App::live();
    app.card("alice", &line(1));
    app.verdict("deny");
    let changed = refuses(
        Class::Stale,
        "card_changed",
        "This card changed. Look at it again.",
    );
    app.answers("alice", "system.settle", &changed);
    assert_eq!(app.shown["card"]["card"], card_id(1).to_string());
    let mut newer = line(1);
    (newer["revision"], newer["state"]) = (1.into(), "left".into());
    app.card("alice", &newer);
    assert_eq!(app.shown["card"]["revision"], 1);
}

/// What a form sends of a credential: it is sealed before it comes here.
fn stores() -> Json {
    json!({"entry": "ent_01a09fee-045b-770b-b745-a62792bb8798", "revision": 1,
        "sealed": {"kid": "one", "enc": "e", "ciphertext": "c"}})
}

/// The form to enter a credential on, as the application asked for it.
fn opens(app: &mut App, act: &str) {
    app.app(&host(1, act));
    assert_eq!(app.shown["showing"]["home"]["name"], "alice");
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
fn a_form_calls_its_home_and_no_other() {
    let mut app = App::live();
    let mut asks = host(1, "secret_form");
    asks["arg"] = "ent_01a09fee-045b-770b-b745-a62792bb8798".into();
    app.app(&asks);
    let form = json!({"page": "form", "form": "secret", "accounts": "account.example",
        "entry": "ent_01a09fee-045b-770b-b745-a62792bb8798"});
    assert_eq!(app.shown["page"], form);
    app.calls(1, "vault.intake", &json!({}));
    let call = app.answers("alice", "vault.intake", &json!({"ok": {"intake": {}}}));
    assert_eq!(call["args"], json!({}));
    assert!(call["idem"].as_str().is_some_and(|key| !key.is_empty()));
    let ret = app.heard.pop().unwrap();
    assert_eq!(
        (&ret["id"], &ret["ok"]),
        (&1.into(), &json!({"intake": {}}))
    );
    // Another card, of another home, waits for the form to end.
    app.card("bob", &line(7));
    app.calls(2, "vault.put", &stores());
    app.answers("alice", "vault.put", &refuses("entry_taken"));
    let ret = app.heard.pop().unwrap();
    assert_eq!(
        (&ret["id"], &ret["refusal"]["reason"]),
        (&2.into(), &"entry_taken".into())
    );
    assert_eq!(
        app.shown["page"]["page"], "form",
        "it stands, to be sent again"
    );
    assert!(!app.sent["bob"].iter().any(|it| it["t"] == "call"));
    // Nothing was changed in it, and nothing is said to have been.
    app.told.clear();
    app.closes();
    assert_eq!(form_state(&mut app), Some("closed".into()));
    assert_eq!(app.shown["showing"]["home"]["name"], "bob");
}

/// The document counts its calls anew in each window it is made in. An
/// answer to one of a window that is gone is not told as the next one's.
#[test]
fn an_answer_is_told_to_the_presentation_that_asked() {
    let mut app = App::live();
    // It says what became of a signature, so nobody's request opened it.
    opens(&mut app, "security");
    app.calls(1, "pairing.remove", &json!({"device": "x"}));
    app.answers("alice", "pairing.remove", &needs(1));
    app.signs(1);
    app.answers("alice", "pairing.remove", &json!({"ok": {"removed": {}}}));
    app.calls(1, "vault.list", &json!({}));
    let first = app.frame("alice", "call");
    let (generation, now) = (app.homes.generation, app.now());
    let acts = app.homes.main_gone(generation, now);
    app.done(acts);
    app.heard.clear();
    app.calls(1, "session.list", &json!({}));
    app.says(
        "alice",
        &json!({"t": "ret", "id": first["id"], "ok": {"entries": {}}}),
    );
    assert_eq!(app.heard, Vec::<Json>::new());
    app.answers("alice", "session.list", &json!({"ok": {"listed": {}}}));
    assert_eq!(app.heard.pop().unwrap()["ok"], json!({"listed": {}}));
}

/// Whether the application was told since that its person changed something.
fn is_told_signed(app: &mut App) -> bool {
    app.told().iter().any(|it| it["signed"] == true)
}

#[test]
fn a_form_whose_call_is_signed_for_says_what_became_of_it() {
    let mut app = App::live();
    opens(&mut app, "secret_form");
    app.calls(1, "vault.put", &stores());
    let put = app.answers("alice", "vault.put", &needs(1));
    // The form is over: the card asks now.
    assert_eq!(form_state(&mut app), Some("signing".into()));
    assert!(app.heard.is_empty());
    app.signs(1);
    // The card stands for what comes of it, and nothing says yet that it is
    // at work.
    assert!(app.shown["card"].is_object(), "{}", app.shown);
    let again = app.answers("alice", "vault.put", &json!({"ok": {"stored": {}}}));
    assert_eq!(
        (&again["args"], &again["idem"]),
        (&put["args"], &put["idem"])
    );
    assert_eq!(again["confirmation"], card_id(1).to_string());
    let done = json!({"op": "vault.put", "args": stores(), "title": "Store this credential",
        "ok": {"stored": {}}});
    assert_eq!(app.shown["page"]["done"], done);
    assert!(is_told_signed(&mut app));
    app.closes();
    assert_eq!(form_state(&mut app), None, "whoever opened it was answered");
    assert!(app.homes.opened.is_empty() && !app.homes.surface.is_open());
}

/// From the card that tells of a device that one is removed: the host calls for
/// it, the card to sign comes next, and how it ends is said. The one that told of
/// it waits, set aside, until its home takes it back.
#[test]
fn a_device_is_removed_from_the_card_that_tells_of_it() {
    let mut app = App::live();
    let device = json!({"device": "sha256:x"});
    let news = json!({"card": card_id(7).to_string(), "revision": 0, "kind": "news",
        "state": "open", "title": "A device was let in with your passkey", "facts": [],
        "verdicts": ["dismiss"], "device": {"key": "sha256:x", "name": "edda-pc"}});
    app.card("alice", &news);
    app.responds(Command::SystemCall, json!({"t": "removes"}));
    let asked = app.answers("alice", "pairing.remove", &needs(1));
    assert_eq!(asked["args"], device);
    assert_eq!(app.homes.what_waits().aside, 1, "it waits still");
    app.signs(1);
    let again = app.answers(
        "alice",
        "pairing.remove",
        &json!({"ok": {"removed": device}}),
    );
    assert_eq!(again["confirmation"], card_id(1).to_string());
    assert_eq!(
        app.shown["page"]["done"],
        json!({"op": "pairing.remove", "args": device, "title": "Store this credential",
            "ok": {"removed": device}})
    );
    assert!(is_told_signed(&mut app));
    // From there they go on to their account's devices, which lists it still: the
    // page has no address, and names none.
    app.did();
    app.responds(Command::SystemCall, json!({"t": "visit", "id": 1}));
    assert_eq!(
        app.did(),
        ["browse https://account.example/account/devices"]
    );
    assert_eq!(app.heard.pop().unwrap()["ok"], json!({}));
}

/// Whoever removes one in the application's own list hears the same of it, and
/// the application is told as of any call of its. So do they whose page was loaded
/// anew meanwhile, which nobody answers any more.
#[test]
fn a_device_that_the_application_had_removed_is_told_of_like_any() {
    let device = json!({"device": "sha256:x"});
    let removed = json!({"ok": {"removed": device}});
    for is_past in [false, true] {
        let mut app = App::live();
        let mut asks = op(1, "pairing.remove");
        asks["args"] = device.clone();
        app.app(&asks);
        app.answers("alice", "pairing.remove", &needs(1));
        app.signs(1);
        if is_past {
            app.listens();
        }
        app.told.clear();
        app.answers("alice", "pairing.remove", &removed);
        assert_eq!(app.shown["page"]["form"], "security", "{is_past}");
        let done = &app.shown["page"]["done"];
        assert_eq!(
            (&done["op"], &done["args"]),
            (&json!("pairing.remove"), &device)
        );
        let is_ret = |it: &Json| it["msg"]["t"] == "ret" && it["msg"]["id"] == 1;
        assert_eq!(app.told().iter().any(is_ret), !is_past);
    }
    // What came to nothing is the application's to say, as ever.
    let mut app = App::live();
    let mut asks = op(1, "pairing.remove");
    asks["args"] = device;
    app.app(&asks);
    app.answers("alice", "pairing.remove", &refuses("device_not_found"));
    assert!(!app.homes.surface.is_open());
}

/// A call that asks for another card as it is made again has that one asked
/// in the window of the card that was signed, which stands until it is there.
#[test]
fn a_second_card_takes_the_place_of_the_one_that_was_signed() {
    let mut app = App::live();
    opens(&mut app, "secret_form");
    app.calls(1, "vault.put", &stores());
    app.answers("alice", "vault.put", &needs(1));
    app.signs(1);
    app.answers("alice", "vault.put", &needs(2));
    assert_eq!(app.shown["card"]["card"], card_id(1).to_string());
    app.card("alice", &confirmation("alice", 2));
    assert_eq!(app.shown["card"]["card"], card_id(2).to_string());
    assert_eq!(app.seen, ["form", "card", "card"]);
    assert_eq!(app.windows, [1, 0], "none is made, and none taken away");
}

/// Something alice signed for is at work, and says so.
fn at_work() -> App {
    let mut app = App::live();
    opens(&mut app, "secret_form");
    app.calls(1, "vault.put", &stores());
    app.answers("alice", "vault.put", &needs(1));
    app.signs(1);
    app.pass(system::CARRIED_MS);
    assert_eq!(app.shown["page"], json!({"page": "works"}));
    app
}

/// One home that is long at it, or says nothing any more, keeps nobody from
/// another, nor from closing its page. How it ended is said once it is known.
#[test]
fn nothing_waits_for_what_is_at_work() {
    let ended = |app: &mut App| {
        app.answers("alice", "vault.put", &json!({"ok": {"stored": {}}}));
        assert_eq!(app.shown["page"]["done"]["op"], "vault.put");
        assert_eq!(app.shown["showing"]["home"]["name"], "alice");
    };
    let mut app = at_work();
    app.closes();
    assert!(!app.homes.surface.is_open());
    ended(&mut app);

    // Another home's card is asked at once, and what came of it said after.
    let mut app = at_work();
    app.card("bob", &line(7));
    assert_eq!(app.shown["showing"]["home"]["name"], "bob");
    app.answers("alice", "vault.put", &json!({"ok": {"stored": {}}}));
    assert_eq!(app.shown["showing"]["home"]["name"], "bob");
    app.verdict("deny");
    app.answers("bob", "system.settle", &json!({"ok": {}}));
    assert_eq!(app.shown["page"]["done"]["op"], "vault.put");

    let mut app = at_work();
    let now = app.now();
    let acts = app.homes.open_switcher(now);
    app.done(acts);
    assert_eq!(app.shown["page"]["page"], "homes");
    app.closes();
    assert!(!app.homes.surface.is_open(), "it is not said twice");
    ended(&mut app);
}

#[test]
fn what_is_at_work_is_not_said_while_its_home_is_out_of_reach() {
    let mut app = at_work();
    app.loses("alice");
    assert!(app.homes.opened.is_empty() && !app.homes.surface.is_open());
    app.finds("alice", ACT, 1);
    assert!(!app.homes.surface.is_open());
    // It is made again under its key, and says how it ended.
    app.answers("alice", "vault.put", &refuses("intake_over"));
    assert_eq!(
        app.shown["page"]["done"]["refusal"]["reason"],
        "intake_over"
    );
    assert!(!is_told_signed(&mut app));
}

/// What was signed for may stand otherwise as the call is made again. The
/// card it is answered with then is signed as the first was, for a call of the
/// host's own and for one of the application's, which is told once.
#[test]
fn a_call_that_another_card_is_asked_for_is_made_again_once_that_is_signed() {
    for op_name in ["vault.put", "message.send"] {
        let mut app = App::live();
        if op_name == "vault.put" {
            opens(&mut app, "secret_form");
            app.calls(1, op_name, &stores());
        } else {
            app.app(&op(1, op_name));
        }
        let first = app.answers("alice", op_name, &needs(1));
        for (signed, answer) in [(1, needs(2)), (2, json!({"ok": {"done": {}}}))] {
            app.card("alice", &confirmation("alice", signed));
            // The second stands for the first, which was signed, and says so.
            assert_eq!(app.shown["own"], true);
            assert_eq!(app.shown.get("again").is_some(), signed == 2);
            // What was filled in to CYFR's own form goes with either.
            let filled = app.shown.get("filled").is_some();
            assert_eq!(filled, op_name == "vault.put");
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
fn a_form_whose_home_is_over_is_over() {
    let mut app = App::live();
    opens(&mut app, "secret_form");
    app.calls(1, "vault.put", &stores());
    app.says("alice", &json!({"t": "revoke", "reason": "ended"}));
    assert!(app.did().is_empty());
    assert!(app.homes.opened.is_empty() && !app.homes.surface.is_open());
    let told = app.told();
    let home = told.iter().rfind(|it| it["t"] == "home").unwrap();
    assert_eq!(home["home"]["state"], "lost");
    let generation = app.homes.generation;
    assert_eq!(
        app.posts_as(generation, 1, &op(5, "message.send")),
        Err(Fault::EpochOver)
    );
}

#[test]
fn a_form_has_its_text_copied() {
    let mut app = App::live();
    opens(&mut app, "security");
    app.responds(
        Command::SystemCall,
        json!({"t": "copy", "id": 1, "text": "https://alice.example/invite#K7Q2MXW9D"}),
    );
    assert_eq!(app.did(), ["copy"]);
    let asker = app.copies.unwrap();
    for (came, says) in [
        (Ok(Reply::Copied), "ok"),
        // It was answered, and is not again.
        (Err(Fault::NotGranted.rejection()), "none"),
    ] {
        let acts = app.homes.replied(asker, came);
        app.done(acts);
        let heard = app.heard.pop().map(|it| it["ok"].clone());
        assert_eq!(heard, (says == "ok").then(|| json!({})));
    }
}

#[test]
fn the_switcher_is_the_hosts() {
    let mut app = App::live();
    app.lists();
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

    let mut app = App::live();
    app.lists();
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
    app.homes
        .enroll(origin("alice"), Places::default(), "alice", None)
        .unwrap();
    app.listens();
    app.shows("alice");
    assert!(app.told().iter().all(|it| it.get("draft").is_none()));
    assert_eq!(
        app.homes
            .enroll(origin("bob"), Places::default(), "bob", None),
        Err(Unenrolled::Already)
    );
    // In the clear nobody is gone to but this very computer.
    let mut enroll = |home: &str| {
        let home = Home::parse(home).unwrap();
        app.homes.enroll(home, Places::default(), "one", None)
    };
    assert_eq!(enroll("http://carol.example"), Err(Unenrolled::InTheClear));
    assert_eq!(enroll("http://10.0.0.1:4000"), Err(Unenrolled::InTheClear));
    let linked = "http://h-hm66mhqsq43xng7g77b4uinxcp.localhost:4000";
    assert_eq!(enroll(linked), Err(Unenrolled::InTheClear));
    assert_eq!(enroll("http://localhost:4000"), Ok(()));
    assert_eq!(enroll("http://one.localhost:4000"), Ok(()));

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

/// The name at the top of the strip is what somebody presses first whose home
/// turned them away: its menu is the host's own, and no session's.
#[test]
fn the_menu_of_the_homes_opens_whatever_became_of_the_session() {
    let goes: [fn(&mut App); 3] = [
        |app| app.is_put_out_by("alice"),
        |app| {
            app.watch.enter(DeviceState::KeyLocked);
            let now = app.now();
            let acts = app.homes.device(DeviceState::KeyLocked, now);
            app.done(acts);
        },
        |app| app.says("alice", &json!({"t": "revoke", "reason": "expired"})),
    ];
    for (nth, goes) in goes.into_iter().enumerate() {
        let mut app = App::live();
        goes(&mut app);
        if app.homes.surface.is_open() {
            app.closes();
        }
        app.told();
        let generation = app.homes.generation;
        for id in [1, 2] {
            app.app(&host(id, "homes"));
            assert!(!app.menu.is_empty(), "{nth}");
            assert_eq!(
                app.posts_as(generation, 1, &host(3, "security")),
                Err(Fault::EpochOver)
            );
            app.chooses(None);
            let told = app.told();
            let ret = told.iter().find(|it| it["msg"]["t"] == "ret").unwrap();
            assert_eq!(
                (&ret["msg"]["id"], &ret["msg"]["ok"]["state"]),
                (&json!(id), &json!("closed"))
            );
        }
    }

    // One that ends or begins meanwhile leaves the list where it is.
    let mut app = App::live();
    app.lists();
    app.says("alice", &json!({"t": "revoke", "reason": "expired"}));
    assert_eq!(app.shown["page"]["page"], "homes");
    app.connects("alice", ACT, 2);
    assert!(app.homes.surface.is_open());
    app.closes();
    assert!(!app.homes.surface.is_open());
}

/// Only the platform is told that there is another home, and the application
/// that the menu is gone.
#[test]
fn the_menu_at_the_name_leads_to_the_other_homes() {
    let mut app = App::live();
    app.told();
    app.app(&host(1, "homes"));
    assert_eq!(
        app.offers(),
        ["* alice", "bob", "Add a CYFR…", "Your CYFRs…"]
    );
    assert!(!app.homes.surface.is_open(), "it is no page");
    assert!(app.told().is_empty());
    app.chooses(Some(Choice::Home(origin("alice"))));
    assert_eq!(form_state(&mut app), Some("closed".into()));
    assert!(app.did().is_empty(), "it is shown already");

    app.app(&host(2, "homes"));
    let old = app.homes.generation;
    app.chooses(Some(Choice::Home(origin("bob"))));
    assert_eq!(form_state(&mut app), Some("closed".into()));
    assert_eq!(app.did(), [format!("destroy {old}")]);
}

#[test]
fn the_menu_is_gone_once_and_leads_nowhere_by_itself() {
    let mut app = App::live();
    app.told();
    for id in [1, 2] {
        app.app(&host(id, "homes"));
        app.chooses(None);
        assert_eq!(form_state(&mut app), Some("closed".into()));
    }
    // Asked for again while it is open, the first asking is over.
    app.app(&host(3, "homes"));
    app.app(&host(4, "homes"));
    let told = app.told();
    assert_eq!((told.len(), &told[0]["msg"]["id"]), (1, &json!(3)));
    app.chooses(None);
    assert_eq!(app.told()[0]["msg"]["id"], 4);
    app.chooses(None);
    assert!(app.told().is_empty() && app.did().is_empty());
    assert!(!app.homes.surface.is_open());
}

#[test]
fn a_home_that_needs_its_person_first_leads_to_the_list() {
    let mut app = App::live();
    let at = app.homes.at(&origin("bob")).unwrap();
    app.homes.homes[at].note = Some(Note::Waits {
        says: "Let it in.".to_owned(),
        code: "1234".to_owned(),
        new_key: false,
        passkey: None,
    });
    app.app(&host(1, "homes"));
    assert_eq!(app.offers()[1], "bob…");
    app.chooses(Some(Choice::Home(origin("bob"))));
    assert_eq!(app.shown["page"]["page"], "homes");
    assert!(app.did().is_empty(), "the one that is shown stays");
    app.closes();
    // What goes with the next try keeps nobody from it.
    app.homes.homes[at].note = Some(Note::Untrusted {});
    app.app(&host(2, "homes"));
    assert_eq!(app.offers()[1], "bob");
    // One that was taken out meanwhile leads there too.
    let now = app.now();
    let acts = app.homes.remove(&origin("bob"), now);
    app.done(acts);
    app.chooses(Some(Choice::Home(origin("bob"))));
    assert_eq!(app.shown["page"]["page"], "homes");
}

/// One line of the menu adds a home and the other lists them, and the newer
/// release there is has its own.
#[test]
fn each_line_of_the_menu_leads_to_its_own_page() {
    let mut app = App::live();
    app.app(&host(1, "homes"));
    assert_eq!(
        app.offers(),
        ["* alice", "bob", "Add a CYFR…", "Your CYFRs…"]
    );
    app.chooses(Some(Choice::Add));
    assert_eq!(app.shown["page"]["adds"], true);
    // It stands as the homes come to say something else, until its person
    // has the list again.
    app.loses("bob");
    assert_eq!(app.shown["page"]["adds"], true);
    app.submits(&json!({"page": "homes", "act": {"stop": {}}}));
    assert_eq!(app.shown["page"].get("adds"), None);
    app.closes();
    app.chooses(Some(Choice::Add));
    app.closes();
    app.chooses(Some(Choice::All));
    assert_eq!(app.shown["page"].get("adds"), None);
    app.closes();
}

/// Nobody is told of a release that is found while the program runs, nor again
/// of one they said "not now" to: from then on both menus name it, and a press
/// in either brings its page, as often as its person asks.
#[test]
fn a_release_that_waits_is_reached_from_both_menus() {
    for at_start in [false, true] {
        let mut app = App::live();
        // What the shell draws of the program's menu, and what it hands on of a
        // press there.
        let entry = Entry::of("update").unwrap();
        let drawn = |app: &App| {
            let waits = app.homes.what_waits();
            (entry.label(&waits), entry.is_live(&waits))
        };
        let named = ("Update to 2.2.0…".to_owned(), true);
        assert_eq!(drawn(&app), ("No update waiting".to_owned(), false));
        app.app(&host(1, "homes"));
        assert_eq!(
            app.offers(),
            ["* alice", "bob", "Add a CYFR…", "Your CYFRs…"]
        );
        app.chooses(None);
        let found = |app: &mut App, at_start| {
            let now = app.now();
            let acts = app.homes.newer(version("2.2.0"), at_start, now);
            app.done(acts);
        };
        found(&mut app, at_start);
        if at_start {
            assert_eq!(app.update()["newer"], "2.2.0");
            app.puts_away();
        }
        for press in 2..4 {
            // The look of the next day finds the same one.
            found(&mut app, false);
            app.pass(1);
            assert_eq!(app.shown, Json::Null, "it does not come by itself");
            assert_eq!(drawn(&app), named);
            let now = app.now();
            let acts = app.homes.pressed(entry, now);
            app.done(acts);
            assert_eq!(app.update()["newer"], "2.2.0");
            app.puts_away();
            app.app(&host(press, "homes"));
            assert_eq!(app.offers().last(), Some(&named.0));
            app.chooses(Some(Choice::Update));
            assert_eq!(app.update()["newer"], "2.2.0");
            app.puts_away();
        }
    }
}

#[test]
fn whoever_comes_back_to_a_home_is_in_the_thread_they_left() {
    let mut app = App::live();
    let thread = "thr_01a09fee-045b-770b-b745-a62792bb8798";
    app.app(&json!({"t": "page", "page": "thread", "thread": thread}));
    app.told.clear();
    app.shows("bob");
    let at = |told: &[Json]| [told[0]["page"].clone(), told[0]["thread"].clone()];
    assert_eq!(at(&app.told()), [Json::Null, Json::Null]);
    app.app(&json!({"t": "page", "page": "files"}));
    app.told.clear();
    app.shows("alice");
    assert_eq!(at(&app.told()), ["thread", thread]);
    // Today's has no name, and the one before it is not kept.
    app.app(&json!({"t": "page", "page": "thread"}));
    app.told.clear();
    app.listens();
    assert_eq!(at(&app.told()), [json!("thread"), Json::Null]);
}

#[test]
fn the_window_is_called_by_its_home_and_says_what_waits_elsewhere() {
    let mut app = App::live();
    assert_eq!(app.homes.title(), "alice · CYFR");
    // What waits at the home that is shown its own page counts.
    app.card("alice", &line(1));
    app.closes();
    assert_eq!(
        (
            app.homes.what_waits().aside,
            app.homes.what_waits().elsewhere
        ),
        (1, 0)
    );
    app.card("bob", &line(2));
    assert_eq!(app.homes.title(), "alice · CYFR", "it is asked just now");
    app.closes();
    let waits = "alice · CYFR · 1 card waiting in another CYFR";
    assert_eq!(app.homes.title(), waits);
    app.shows("bob");
    assert_eq!(app.homes.title(), waits.replace("alice", "bob"));
    let now = app.now();
    let acts = app.homes.rename(&origin("alice"), "bob", now);
    app.done(acts);
    app.takes_up();
    assert_eq!(app.homes.title(), "bob (bob.example) · CYFR");
}

#[test]
fn two_homes_of_one_name_are_told_apart_in_the_menu() {
    let mut app = App::live();
    let now = app.now();
    let acts = app.homes.rename(&origin("bob"), "alice", now);
    app.done(acts);
    app.app(&host(1, "homes"));
    assert_eq!(
        app.offers()[..2],
        ["* alice (alice.example)", "alice (bob.example)"]
    );
}

/// One computer may have several, and one that nobody named is called by it.
#[test]
fn two_homes_at_one_host_are_told_apart_by_the_port() {
    let mut app = App::live();
    for (home, name) in [
        ("https://p1.example:10443", "p1.example"),
        ("https://p1.example:10444", "p1.example"),
        ("http://localhost:4000", "This computer"),
        ("http://localhost:4002", "This computer"),
    ] {
        let home = Home::parse(home).unwrap();
        app.homes
            .enroll(home, Places::default(), name, None)
            .unwrap();
    }
    app.app(&host(1, "homes"));
    assert_eq!(
        app.offers()[2..6],
        [
            "p1.example (p1.example:10443)",
            "p1.example (p1.example:10444)",
            "This computer (localhost:4000)",
            "This computer (localhost:4002)",
        ]
    );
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
    assert_eq!(app.did(), ["browse https://example.com/a"]);
    let generation = app.homes.generation;
    let asker = Asker::App {
        generation,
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
    // And what the shell still did for one is told to nobody.
    let mut pick = host(2, "pick");
    pick["arg"] = json!({"accept": [], "many": false});
    app.app(&pick);
    app.did();
    app.app(&json!({"t": "cancel", "id": 2}));
    app.told.clear();
    let asker = Asker::App {
        generation: app.homes.generation,
        load: 0,
        id: 2,
    };
    let acts = app.homes.replied(asker, Ok(Reply::Picked(Vec::new())));
    app.done(acts);
    assert_eq!((app.did(), app.told()), (vec![], vec![]));
}

/// The application asks to have `/notes/a.md` saved, by this number.
fn saves(app: &mut App, id: u64) -> Asker {
    let mut save = host(id, "download");
    save["arg"] = json!({"kind": "file", "path": "data/notes/a.md"});
    app.app(&save);
    Asker::App {
        generation: app.homes.generation,
        load: 0,
        id,
    }
}

/// What `file.read` answers with one piece of a text of 7 bytes.
fn piece(text: &str, next: Option<u64>) -> Json {
    let mut piece = json!({"revision": 4, "size": 7, "content": {"text": text}});
    if let Some(next) = next {
        piece["next"] = next.into();
    }
    json!({"ok": {"piece": piece}})
}

fn refusals(app: &mut App) -> Vec<Json> {
    let told = app.told();
    told.iter()
        .filter_map(|it| it["msg"].get("refusal"))
        .map(|it| it["reason"].clone())
        .collect()
}

#[test]
fn nothing_is_asked_beside_a_window_for_files() {
    let mut app = App::live();
    let mut pick = host(1, "pick");
    pick["arg"] = json!({"accept": [], "many": false});
    app.app(&pick);
    assert_eq!(app.did(), ["pick [] false"]);
    let refused = |app: &mut App, id: u64| {
        let mut copy = host(id, "copy");
        copy["arg"] = "a".into();
        app.told.clear();
        app.app(&copy);
        let told = app.told();
        let reason = told.iter().find_map(|it| it["msg"].get("refusal"));
        (app.did(), reason.map(|it| it["reason"].clone()))
    };
    let is_open = (vec![], Some(json!("question_open")));
    assert_eq!(refused(&mut app, 2), is_open);
    // The application called it off, and it is on the screen all the same.
    app.app(&json!({"t": "cancel", "id": 1}));
    app.did();
    assert_eq!(refused(&mut app, 3), is_open);
    let generation = app.homes.generation;
    let asker = Asker::App {
        generation,
        load: 0,
        id: 1,
    };
    // And so it is once the page has loaded anew.
    let now = app.now();
    let acts = app.homes.bridge_listen(generation, now).unwrap();
    app.done(acts);
    assert_eq!(refused(&mut app, 1), is_open);
    let acts = app.homes.chosen(asker);
    app.done(acts);
    assert_eq!(refused(&mut app, 2), (vec!["copy".to_owned()], None));
}

#[test]
fn a_file_is_saved_once_its_person_said_yes_and_where() {
    let mut app = App::live();
    let asker = saves(&mut app, 1);
    let call = app.answers("alice", "file.read", &piece("one\n", Some(4)));
    assert_eq!(call["args"], json!({"path": "data/notes/a.md"}));
    assert_eq!(
        (&app.shown["ask"], &app.shown["facts"]),
        (
            &json!("download"),
            &json!([
                {"label": "Name", "value": "a.md", "untrusted": true},
                {"label": "Size", "value": "7 bytes", "untrusted": false},
            ])
        )
    );
    // No more of it is read before they said yes, and said where.
    app.responds(Command::SystemAnswer, json!({"t": "answer", "yes": true}));
    assert_eq!(app.did(), ["save a.md"]);
    assert!(!app.sent["alice"].iter().any(|it| it["t"] == "call"));
    // Nothing else is begun while the system's window for it is open, nor
    // another file while this one is read.
    saves(&mut app, 2);
    assert_eq!(refusals(&mut app), ["question_open"]);
    let acts = app.homes.chosen(asker);
    app.done(acts);
    saves(&mut app, 3);
    assert_eq!(refusals(&mut app), ["busy"]);
    let now = app.now();
    let acts = app.homes.placed(asker, now);
    app.done(acts);
    let call = app.answers("alice", "file.read", &piece("two", None));
    assert_eq!(call["args"], json!({"path": "data/notes/a.md", "from": 4}));
    assert_eq!(app.did(), ["write one\\ntwo"]);
    // It is written, and nothing is said of where.
    let acts = app.homes.replied(asker, Ok(Reply::Saved));
    app.done(acts);
    let told = app.told();
    assert_eq!(told.last().unwrap()["msg"]["ok"], json!({"saved": {}}));
    // Then another may be.
    saves(&mut app, 4);
    app.answers("alice", "file.read", &piece("one\ntwo", None));
    assert_eq!(app.shown["ask"], "download");
}

#[test]
fn a_file_that_is_not_saved_is_read_no_further() {
    // Its person says no.
    let mut app = App::live();
    let asker = saves(&mut app, 1);
    app.answers("alice", "file.read", &piece("one\n", Some(4)));
    app.responds(Command::SystemAnswer, json!({"t": "answer", "yes": false}));
    let now = app.now();
    let acts = app.homes.placed(asker, now);
    app.done(acts);
    assert_eq!(app.did(), Vec::<String>::new());
    assert!(!app.sent["alice"].iter().any(|it| it["t"] == "call"));

    // The application calls it off, before the home answered or after its
    // person said where.
    let mut app = App::live();
    saves(&mut app, 1);
    app.app(&json!({"t": "cancel", "id": 1}));
    app.answers("alice", "file.read", &piece("one\n", Some(4)));
    assert!(!app.homes.surface.is_open());
    let asker = saves(&mut app, 2);
    app.answers("alice", "file.read", &piece("one\n", Some(4)));
    app.responds(Command::SystemAnswer, json!({"t": "answer", "yes": true}));
    let now = app.now();
    let acts = app.homes.placed(asker, now);
    app.done(acts);
    app.did();
    app.app(&json!({"t": "cancel", "id": 2}));
    app.answers("alice", "file.read", &piece("two", None));
    assert_eq!(app.did(), Vec::<String>::new());

    // The session ends, and what was read of it goes.
    let mut app = App::live();
    let asker = saves(&mut app, 1);
    app.answers("alice", "file.read", &piece("one\n", Some(4)));
    assert!(app.homes.saving(asker).is_some());
    app.says("alice", &json!({"t": "revoke", "reason": "ended"}));
    assert!(app.homes.saving(asker).is_none());

    // The home refuses it, in its own words.
    let mut app = App::live();
    saves(&mut app, 1);
    let gone = Refusal::new(Class::NotFound, Reason::new("file_not_found"), "Gone.");
    let gone = serde_json::to_value(GateRejection::from(gone.at(prima::Stage::Handler))).unwrap();
    app.answers("alice", "file.read", &json!({"refusal": gone}));
    assert_eq!(refusals(&mut app), ["file_not_found"]);
    assert!(!app.homes.surface.is_open());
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
    app.loses("alice");
    assert!(app.posts.is_empty());
    let told = app.told();
    let ret = told.iter().find(|it| it["msg"]["id"] == 6).unwrap();
    assert_eq!(ret["msg"]["refusal"]["reason"], "not_granted");
}

/// Whoever is signed in reads in the list of their CYFRs that the keyring
/// is locked, and has it asked again from there.
#[test]
fn a_locked_keyring_is_named_in_the_list_and_asked_again_from_it() {
    let mut app = App::live();
    app.holder.lock(true);
    app.watch.enter(DeviceState::KeyLocked);
    let now = app.now();
    let acts = app.homes.device(DeviceState::KeyLocked, now);
    app.done(acts);
    app.says("alice", &json!({"t": "revoke", "reason": "expired"}));
    let acts = app.homes.open_switcher(now);
    app.done(acts);
    assert_eq!(app.shown["page"]["homes"][0]["state"], "key_locked");
    // Adding one says what is locked, and of an open computer not that it is.
    app.did.clear();
    app.submits(&json!({"page": "homes", "act": {"add": {"address": "https://carol.example"}}}));
    assert_eq!(app.did(), ["say \"key_locked\""]);
    assert_eq!(app.holder.asked(), 1, "the press that adds asks for it");
    app.holder.lock(true);
    let attempt = Attempt {
        id: AttemptId::draw(&FakeDraw::default()),
        expires_at: 1,
    };
    assert_eq!(
        app.holder.create_pending(&attempt),
        Err(HolderError::Locked)
    );
    app.submits(&json!({"page": "homes", "act": {"unlock": {}}}));
    assert!(app.holder.create_pending(&attempt).is_ok(), "it was asked");
    assert_eq!(app.holder.asked(), 2);
    assert_eq!(app.shown["page"]["page"], "homes", "the list stands");
    assert_eq!(app.shown["page"]["homes"][0]["state"], "key_locked");
    // Its person opens it, and the list says so: by the device's word, and
    // by each home's as it comes back.
    app.watch.enter(DeviceState::Unlocked);
    let now = app.now();
    let acts = app.homes.device(DeviceState::Unlocked, now);
    app.done(acts);
    assert_ne!(app.shown["page"]["homes"][0]["state"], "key_locked");
    assert_ne!(app.shown["page"]["homes"][1]["state"], "key_locked");
    app.connects("bob", ACT, 2);
    assert_eq!(app.shown["page"]["homes"][1]["state"], "live");
}

/// With no CYFR yet there is no row to unlock the keyring from: each press
/// that adds one is refused and asks for the keyring, and nothing else does.
#[test]
fn adding_the_first_home_asks_for_a_locked_keyring_by_each_press() {
    let mut app = App::live();
    let now = app.now();
    for name in ["bob", "alice"] {
        let acts = app.homes.remove(&origin(name), now);
        app.done(acts);
    }
    app.watch.enter(DeviceState::KeyLocked);
    let acts = app.homes.device(DeviceState::KeyLocked, now);
    app.done(acts);
    let acts = app.homes.open_switcher(now);
    app.done(acts);
    assert_eq!(app.shown["page"]["homes"], json!([]));
    assert_eq!(app.holder.asked(), 0, "nothing asks without a press");
    for presses in 1..=2 {
        app.did.clear();
        app.submits(
            &json!({"page": "homes", "act": {"add": {"address": "https://carol.example"}}}),
        );
        assert_eq!(app.did(), ["say \"key_locked\""]);
        assert_eq!(app.holder.asked(), presses);
    }
    assert_eq!(app.shown["page"]["homes"], json!([]));
}

/// Whoever has no CYFR yet can have the page opened that says how one of
/// their own is started. Its address is the host's: the document names none,
/// and one that tries is refused. A list with a CYFR in it offers no such key.
#[test]
fn an_empty_list_opens_the_hosts_own_guide() {
    let mut app = App::live();
    let now = app.now();
    let acts = app.homes.open_switcher(now);
    app.done(acts);
    app.did.clear();
    app.submits(&json!({"page": "homes", "act": {"guide": {}}}));
    assert_eq!(app.did(), ["say \"malformed\""], "a list that has one");
    for name in ["bob", "alice"] {
        let acts = app.homes.remove(&origin(name), now);
        app.done(acts);
    }
    let acts = app.homes.open_switcher(now);
    app.done(acts);
    let empty = app.shown["page"].clone();
    assert_eq!(empty["homes"], json!([]));
    app.did.clear();
    for chosen in [
        json!({"address": "https://elsewhere.example"}),
        json!({"home": "https://alice.example"}),
    ] {
        app.submits(&json!({"page": "homes", "act": {"guide": chosen}}));
        assert_eq!(app.did(), ["say \"malformed\""]);
    }
    app.submits(&json!({"page": "homes", "act": {"guide": {}}}));
    assert_eq!(app.did(), ["guide"]);
    assert_eq!(app.shown["page"], empty, "the list stands");
}

/// The list says who is signed in, and signs them out as the menu does: with
/// no CYFR yet no window has that menu. Whoever signs in again is told where
/// the browser opens.
#[test]
fn the_list_says_who_is_signed_in_and_signs_them_out() {
    let mut app = App::live();
    let now = app.now();
    for name in ["bob", "alice"] {
        let acts = app.homes.remove(&origin(name), now);
        app.done(acts);
    }
    let acts = app.homes.open_switcher(now);
    app.done(acts);
    assert_eq!(app.shown["page"]["homes"], json!([]));
    assert_eq!(app.shown["page"]["account"]["name"], "alice");
    app.did.clear();
    app.submits(&json!({"page": "homes", "act": {"sign_out": {"account": "per_1"}}}));
    assert_eq!(app.did(), ["say \"malformed\""]);
    assert!(app.homes.is_signed_in());
    app.submits(&json!({"page": "homes", "act": {"sign_out": {}}}));
    app.submits(&json!({"page": "sign_out", "act": {"sign_out": {}}}));
    assert!(!app.homes.is_signed_in());
    // The page is the one that somebody new has, and names nobody.
    let page = json!({"page": "sign_in", "step": "start", "accounts": "account.example",
        "left": "signed_out"});
    assert_eq!(app.shown["page"], page);
}

/// A list that is opened while nobody is signed in names nobody, though the
/// app has an account still, and signs nobody out.
#[test]
fn a_list_names_nobody_who_is_signed_out() {
    let mut app = App::live();
    let now = app.now();
    let acts = app.homes.sign_out(now);
    app.done(acts);
    assert_eq!(app.shown["page"]["page"], "sign_in");
    assert!(app.homes.sign_in.account().is_some());
    app.closes();
    let acts = app.homes.open_switcher(now);
    app.done(acts);
    assert_eq!(app.shown["page"], json!({"page": "homes", "homes": []}));
    app.did.clear();
    app.submits(&json!({"page": "homes", "act": {"sign_out": {}}}));
    assert_eq!(app.did(), ["say \"malformed\""]);
}

/// Where the system says that it opened no browser, the sign-in is over and
/// says why, and can be begun again. Where its person closed the window the
/// system had for it, they know: the first page comes back without a word.
#[test]
fn a_sign_in_that_no_browser_opened_for_says_so() {
    let mut app = App::live();
    let now = app.now();
    let acts = app.homes.sign_out(now);
    app.done(acts);
    let start = json!({"page": "sign_in", "act": {"start": {}}});
    app.submits(&start);
    assert_eq!(app.shown["page"]["step"], "waiting");
    let now = app.now();
    let opened = app.pages.pop().expect("a page is opened");
    // Another page than this one is nothing to it.
    let acts = app
        .homes
        .not_opened("https://account.example/account/sign", now);
    assert!(acts.is_empty());
    let acts = app.homes.not_opened(&opened, now);
    app.done(acts);
    let page = &app.shown["page"];
    assert_eq!(
        (&page["step"], &page["why"]),
        (&json!("failed"), &json!("no_browser"))
    );
    assert_eq!(app.homes.sign_in.attempt(), None);
    // Said once more, where nothing waits, it changes nothing.
    let acts = app.homes.not_opened(&opened, now);
    assert!(acts.is_empty());
    // The account's log is read as after any attempt that ended, and then
    // another begins.
    let mut log = FakeLog::new(1);
    log.add(app.holder.key());
    let directory = Directory::Answered {
        log: log.values(),
        handle: Called::Held("alice".to_owned()),
    };
    let acts = app.homes.account_read(&log.account(), &directory, now);
    app.done(acts);
    assert_eq!(app.shown["page"]["why"], "no_browser", "it stands");
    app.submits(&start);
    assert_eq!(app.shown["page"]["step"], "waiting");
    let now = app.now();
    let acts = app.homes.not_returned(&opened, now);
    assert!(acts.is_empty(), "the one before");
    let opened = app.pages.pop().expect("a page is opened");
    let acts = app.homes.not_returned(&opened, now);
    app.done(acts);
    assert_eq!(app.shown["page"]["step"], "start");
}

/// The device is open, and its keyring is not: a home says so by a word of its
/// own, and its person can be asked once more.
#[test]
fn a_keyring_that_is_locked_is_no_locked_device() {
    let mut app = App::live();
    app.holder.lock(true);
    app.watch.enter(DeviceState::KeyLocked);
    let now = app.now();
    let acts = app.homes.device(DeviceState::KeyLocked, now);
    app.done(acts);
    app.says("alice", &json!({"t": "revoke", "reason": "expired"}));
    let told = app.told();
    let home = told.iter().rfind(|it| it["t"] == "home").unwrap();
    assert_eq!(home["home"]["state"], "key_locked");
    let attempt = Attempt {
        id: AttemptId::draw(&FakeDraw::default()),
        expires_at: 1,
    };
    assert_eq!(
        app.holder.create_pending(&attempt),
        Err(HolderError::Locked)
    );
    app.homes.keys().asks_to_open();
    assert!(app.holder.create_pending(&attempt).is_ok());
}

#[test]
fn a_locked_device_cancels_what_was_to_be_signed() {
    let mut app = App::live();
    app.card("alice", &confirmation("alice", 1));
    app.takes_up();
    app.verdict("sign");
    let now = app.now();
    app.watch.enter(DeviceState::Suspended);
    let acts = app.homes.device(DeviceState::Suspended, now);
    app.done(acts);
    // It went for the lock: nothing says that a home is out of reach.
    assert_eq!(app.did(), ["end prompt", "say \"not_answered\""]);
    assert!(!app.homes.surface.is_open());
    app.attends();
    assert!(!app.sent["alice"].iter().any(|it| it["op"] == SETTLE));
    // Every home is left, and what was unlocked there is locked.
    assert_eq!(std::mem::take(&mut app.left), ["alice", "bob"]);
    assert!(app.doors.values().all(|it| it.open.is_empty()));
    let told = app.told();
    let home = told.iter().rfind(|it| it["t"] == "home").unwrap();
    assert_eq!(home["home"]["state"], "locked", "it is told why");
    let said = |app: &App| app.doors.values().map(|it| it.heard.len()).sum::<usize>();
    let before = said(&app);
    app.pass(120_000);
    assert_eq!(said(&app), before, "no proof is made");
    app.watch.enter(DeviceState::Unlocked);
    let now = app.now();
    let acts = app.homes.device(DeviceState::Unlocked, now);
    app.done(acts);
    assert_eq!(app.told()[0]["home"]["state"], "lost");
    // The homes are there again by themselves, under other sessions.
    assert!(app.doors.values().all(|it| it.open.len() == 1));
    app.connects("alice", ACT, 2);
    let told = app.told();
    let home = told.iter().rfind(|it| it["t"] == "home").unwrap();
    assert_eq!(
        (&home["home"]["state"], &home["home"]["epoch"]),
        (&json!("live"), &json!(2))
    );
}

/// The lock ends the prompt, and with it every session. The card that is asked
/// again after it says that nobody answered, and comes back by itself. It alone
/// says so, also where its home was out of reach by then and a page said that.
#[test]
fn a_card_whose_prompt_a_lock_took_away_says_so_after_it() {
    for is_lost in [false, true] {
        let mut app = App::live();
        app.card("alice", &confirmation("alice", 1));
        app.takes_up();
        app.verdict("sign");
        if is_lost {
            app.loses("alice");
            assert_eq!(app.shown["page"]["notice"], "lost");
        }
        for state in [DeviceState::Suspended, DeviceState::Unlocked] {
            app.watch.enter(state);
            let now = app.now();
            let acts = app.homes.device(state, now);
            app.done(acts);
            assert!(!app.homes.surface.is_open(), "{state:?}: {}", app.shown);
        }
        app.connects("alice", ACT, 2);
        assert!(!app.homes.surface.is_open(), "{}", app.shown);
        app.did();
        app.card("alice", &confirmation("alice", 1));
        assert_eq!(app.shown["card"]["title"], "Store this credential");
        assert_eq!(app.did(), ["say \"not_answered\""]);
    }
}

/// The home ends the session, or starts again and is there with another. What
/// is typed for the prompt is typed for no page of the application's: the
/// window that asked has the keyboard still.
#[test]
fn a_session_that_ends_during_a_prompt_leaves_its_window_there() {
    let ends: [fn(&mut App); 2] = [
        |app| app.says("alice", &json!({"t": "revoke", "reason": "expired"})),
        |app| app.loses("alice"),
    ];
    for ends in ends {
        let mut app = App::live();
        app.card("alice", &confirmation("alice", 1));
        app.takes_up();
        app.verdict("sign");
        app.did();
        ends(&mut app);
        assert_eq!(app.did(), ["end prompt"]);
        let lost = |again: bool| {
            json!({"page": "notice", "notice": "lost",
                "title": "Store this credential", "again": again})
        };
        assert_eq!(app.shown["page"], lost(true));
        // The next session is there, and the page of the last stands.
        app.pass(250);
        app.connects("alice", ACT, 2);
        assert!(app.homes.surface.is_open());
        assert_eq!(app.shown["page"], lost(true));
        app.card("alice", &confirmation("alice", 1));
        app.closes();
        assert_eq!(app.shown["card"]["title"], "Store this credential");
        // Of a home that is let go of nobody is asked again.
        app.verdict("sign");
        let now = app.now();
        let acts = app.homes.remove(&origin("alice"), now);
        app.done(acts);
        assert_eq!(app.shown["page"], lost(false));
        // It is said to nobody who comes after them.
        app.pass(system::TYPES_ON_MS);
        assert!(!app.homes.surface.is_open(), "{}", app.shown);
    }
}

/// A keyring that locks ends the prompt and the session, and is no screen of
/// its own to type to: the window stands, and nothing of the card comes before
/// its person closes it.
#[test]
fn a_keyring_that_locks_during_a_prompt_leaves_its_window_there() {
    let mut app = App::live();
    app.card("alice", &confirmation("alice", 1));
    app.takes_up();
    app.verdict("sign");
    app.did();
    for state in [DeviceState::KeyLocked, DeviceState::Unlocked] {
        app.watch.enter(state);
        let now = app.now();
        let acts = app.homes.device(state, now);
        app.done(acts);
        assert!(app.homes.surface.is_open());
        assert_eq!(app.shown["page"]["notice"], "lost", "{state:?}");
        assert_eq!(app.shown["showing"]["rests"], true);
    }
    app.connects("alice", ACT, 2);
    app.did();
    app.card("alice", &confirmation("alice", 1));
    assert_eq!(app.shown["page"]["notice"], "lost");
    app.closes();
    assert_eq!(app.shown["card"]["title"], "Store this credential");
    assert_eq!(app.did(), ["say \"not_answered\""]);
}

/// Something that is typed in a window is said before that is closed itself.
#[test]
fn a_window_with_something_typed_in_it_stays_once() {
    let mut app = App::live();
    opens(&mut app, "secret_form");
    let instance = app.homes.surface.instance().unwrap();
    let now = app.now();
    assert!(app.homes.system_leaves(instance, now).is_none());
    app.responds(Command::SystemCall, json!({"t": "typed", "is": true}));
    let now = app.now();
    let acts = app.homes.system_leaves(instance, now).unwrap();
    assert!(matches!(
        &acts[..],
        [Act::ToSystem {
            told: ToSystem::Leaves { .. },
            ..
        }]
    ));
    app.pass(GUARD_MS);
    let now = app.now();
    assert!(app.homes.system_leaves(instance, now).is_none());
}

/// A platform that says nothing of a change is asked all the same, and one
/// that stays as it was is acted on once.
#[test]
fn a_lock_and_an_unlock_that_nobody_told_are_seen() {
    let mut app = App::live();
    app.card("alice", &confirmation("alice", 1));
    app.takes_up();
    app.verdict("sign");
    app.watch.set(DeviceState::Locked);
    app.pass(1);
    assert_eq!(app.did(), ["end prompt", "say \"not_answered\""]);
    assert_eq!(std::mem::take(&mut app.left), ["alice", "bob"]);
    let told = app.told();
    let home = told.iter().rfind(|it| it["t"] == "home").unwrap();
    assert_eq!(home["home"]["state"], "locked");
    // What it does not know is no unlock.
    app.watch.set(DeviceState::Unknown);
    app.pass(60_000);
    assert!(app.left.is_empty() && app.doors.values().all(|it| it.open.is_empty()));

    app.watch.set(DeviceState::Unlocked);
    app.pass(1);
    assert!(app.doors.values().all(|it| it.open.len() == 1));
    app.connects("alice", ACT, 2);
    let told = app.told();
    let home = told.iter().rfind(|it| it["t"] == "home").unwrap();
    assert_eq!(home["home"]["state"], "live");
    app.pass(1);
    assert!(
        app.doors.values().all(|it| it.open.len() == 1),
        "it is once"
    );
}

/// The home says that the session is over: the device unlocks another, and
/// the application goes on in its next epoch.
#[test]
fn a_session_that_is_over_is_followed_by_the_next() {
    let mut app = App::live();
    app.says("alice", &json!({"t": "revoke", "reason": "expired"}));
    app.told.clear();
    app.pass(250);
    app.connects("alice", ACT, 2);
    let told = app.told();
    let home = told.iter().rfind(|it| it["t"] == "home").unwrap();
    assert_eq!(
        (&home["home"]["state"], &home["home"]["epoch"]),
        (&json!("live"), &json!(2))
    );
}

/// However a home stands just then, a lock ends all there is of it at the
/// network, and an unlock brings it back by itself.
#[test]
fn a_lock_and_an_unlock_reach_every_home_however_it_stands() {
    let turns = |app: &mut App, state: DeviceState| {
        app.watch.enter(state);
        let now = app.now();
        let acts = app.homes.device(state, now);
        app.done(acts);
    };
    let revoke = json!({"t": "revoke", "reason": "expired"});
    let is_live = |_: &mut App| {};
    let is_lost = |app: &mut App| app.loses("alice");
    let lapsed = |app: &mut App| {
        let door = app.doors.get_mut(origin("alice").as_str()).unwrap();
        door.open.clear();
        app.says("alice", &revoke);
    };
    let stands: [&dyn Fn(&mut App); 3] = [&is_live, &is_lost, &lapsed];
    for stand in stands {
        for says_late in [false, true] {
            let mut app = App::live();
            stand(&mut app);
            let (before, now) = (app.socket("alice"), app.now());
            turns(&mut app, DeviceState::Locked);
            assert_eq!(std::mem::take(&mut app.left), ["alice", "bob"]);
            if says_late {
                // The home says so once nobody is there any more.
                let text = revoke.to_string();
                let acts = app.homes.text(&origin("alice"), before, &text, now);
                app.done(acts);
            }
            app.pass(120_000);
            turns(&mut app, DeviceState::Unlocked);
            assert!(app.doors.values().all(|it| it.open.len() == 1));
            assert_ne!(app.socket("alice"), before, "it is dialed anew");
            app.told.clear();
            app.connects("alice", ACT, 2);
            let told = app.told();
            let home = told.iter().rfind(|it| it["t"] == "home").unwrap();
            assert_eq!(home["home"]["state"], "live");
        }
    }
}

/// A home that is over is so at the network too, whoever ends it and however
/// it stands: its person, who signs out or removes it, or the home itself.
#[test]
fn a_home_that_is_over_leaves_nothing_at_the_network() {
    let signs_out = |app: &mut App| {
        let now = app.now();
        let acts = app.homes.sign_out(now);
        app.done(acts);
    };
    let removes = |app: &mut App| {
        let now = app.now();
        let acts = app.homes.remove(&origin("bob"), now);
        app.done(acts);
    };
    let closes = |app: &mut App, close: Close| {
        let (home, now) = (origin("bob"), app.now());
        let at = app.homes.at(&home).unwrap();
        let socket = app.homes.homes[at].socket(Line::Device);
        let why = Closed {
            code: close.code(),
            reason: String::new(),
        };
        let acts = app.homes.closed(&home, socket, Some(&why), now);
        app.done(acts);
    };
    let is_ended = |app: &mut App| app.is_put_out_by("bob");
    // Its channel is lost, and waits to be dialed again.
    let channel_goes = |app: &mut App| closes(app, Close::Closing);
    let nothing = |_: &mut App| {};
    let ends: [&dyn Fn(&mut App); 3] = [&signs_out, &removes, &is_ended];
    let stands: [&dyn Fn(&mut App); 3] = [&nothing, &|app| app.loses("bob"), &channel_goes];
    for (nth, end) in ends.iter().enumerate() {
        for stand in stands {
            let mut app = App::live();
            stand(&mut app);
            if nth == 2 {
                // It is there again by then: only a home that is there ends it.
                app.pass(250);
            }
            end(&mut app);
            let bobs = app.left.iter().filter(|it| *it == "bob").count();
            // One that is put out asks why, and that is left too.
            assert_eq!(bobs, if nth == 2 { 2 } else { 1 }, "{nth}");
            // What ends after it has nothing left to end.
            if nth == 2 {
                signs_out(&mut app);
                assert_eq!(app.left.iter().filter(|it| *it == "bob").count(), 2);
            }
        }
    }
}

/// However its computer is called, a home reads what the device calls itself,
/// and it is what the account pages were told.
#[test]
fn a_home_is_told_what_the_device_calls_itself() {
    let long = "\u{5bb6}".repeat(30);
    for (written, name) in [
        // As Linux says what a computer is called.
        ("Laptop\n", "Laptop".to_owned()),
        ("Laptop\u{200f}", "Laptop".to_owned()),
        ("Two   words", "Two words".to_owned()),
        (long.as_str(), "\u{5bb6}".repeat(21)),
    ] {
        let watch = Arc::new(FakeLockWatch::unlocked());
        let holder = Arc::new(FakeHolder::new([3; 32], watch.clone()));
        let keys = Keys::new(holder.clone(), watch.clone(), Box::new(|_| ()));
        let mut homes = homes_on(written, keys, following(&holder, true));
        let (home, now) = (origin("alice"), FakeClock::at(1_000).now());
        homes
            .enroll(home.clone(), Places::default(), "alice", None)
            .unwrap();
        let door = FakeHome::new(home.clone(), holder.key());
        let mut doors = BTreeMap::from([(home.as_str().to_owned(), door)]);
        let acts = homes.connect(&home, None, now).unwrap();
        at_the_doors(&mut homes, &mut doors, acts, now);
        assert_eq!(doors[home.as_str()].device_name, name);
    }
}

/// A ticket that was asked for before a lock is not the one after it.
#[test]
fn what_became_of_a_ticket_is_told_of_that_ticket_alone() {
    let mut app = App::new();
    let (home, now) = (origin("alice"), app.now());
    app.doors.get_mut(home.as_str()).unwrap().is_slow = true;
    let ticket = |app: &mut App, acts: Vec<Act>| {
        let left = at_the_doors(&mut app.homes, &mut app.doors, acts, now);
        let redeems = left.iter().find_map(|act| match act {
            Act::Net {
                net: Net::Redeem { number, .. },
                ..
            } => Some(*number),
            _ => None,
        });
        redeems.expect("a ticket")
    };
    let acts = app.homes.connect(&home, None, now).unwrap();
    let before = ticket(&mut app, acts);
    let mut acts = Vec::new();
    app.homes.rest(now, &mut acts);
    acts.extend(app.homes.wake(now));
    let after = ticket(&mut app, acts);
    assert!(app.homes.redeemed(&home, before, true, now).is_empty());
    let acts = app.homes.redeemed(&home, after, true, now);
    let is_dialed = |act: &Act| matches!(act, Act::Net { net: Net::Dial(socket), .. } if socket.line == Line::Sync);
    assert!(acts.iter().any(is_dialed), "{acts:?}");
}

/// What is too large for a frame is on its way as its home is lost: it is given
/// up there and then, and made again once the home is back.
#[test]
fn a_large_message_goes_on_once_its_home_is_back() {
    let mut app = App::live();
    let args = json!({"thread": THREAD, "pad": "x".repeat(300_000)});
    app.app(&json!({"t": "op", "id": 7, "op": "canvas.read", "args": args, "idem": "k7"}));
    let (_, first) = app.posts.back().cloned().unwrap();
    app.loses("alice");
    assert!(app.posts.is_empty());
    app.reconnects("alice", ACT, 1);
    let (home, again) = app.posts.pop_front().unwrap();
    assert_eq!((&again, app.posts.len()), (&first, 0));
    app.told();
    let (now, answer) = (app.now(), Raw::parse(r#"{"nodes":[]}"#).unwrap());
    let acts = app.homes.posted(&home, again.errand, Some(Ok(answer)), now);
    app.done(acts);
    let told = app.told();
    assert!(told.iter().any(|it| it["msg"]["id"] == 7), "{told:?}");
}

/// That nobody vouches for who answers is told of a home whichever of its
/// sockets finds it, and the last one there is alone.
#[test]
fn who_is_not_vouched_for_is_told_by_either_socket() {
    let mut app = App::live();
    app.loses("alice");
    app.pass(250);
    let (home, now, socket) = (origin("alice"), app.now(), app.socket("alice"));
    let before = Socket {
        nth: socket.nth - 1,
        ..socket
    };
    assert!(
        app.homes
            .unmet(&home, Some(before), Unmet::Untrusted, now)
            .is_empty()
    );
    let acts = app.homes.unmet(&home, Some(socket), Unmet::Untrusted, now);
    app.done(acts);
    assert_eq!(
        app.row_of(origin("alice").as_str())["note"],
        json!({"untrusted": {}})
    );
    let told = app.told();
    let last = told.iter().rfind(|it| it["t"] == "home").unwrap();
    assert_eq!(last["home"]["state"], "lost");
    // It is tried again.
    app.pass(500);
    assert!(app.socket("alice").nth > socket.nth);
}

/// The account service says that the account is closed: its person is signed
/// out, and the device is still theirs.
#[test]
fn an_account_that_is_closed_takes_no_key() {
    let mut app = App::live();
    let now = app.now();
    let mut acts = Vec::new();
    app.homes.check_account(now, &mut acts);
    app.done(acts);
    app.did();
    let holds = app.holder.holds();
    let acts = app
        .homes
        .account_read(&FakeLog::new(1).account(), &Directory::Closed, now);
    app.done(acts);
    assert!(app.did().contains(&"remember false".to_owned()));
    assert!(!app.homes.is_signed_in());
    assert_eq!(app.left, ["alice", "bob"]);
    assert_eq!(app.holder.holds(), holds);
}

/// The home ends the device: nothing goes on, and the account's log is read,
/// which says whether it is this home's alone to say.
#[test]
fn a_home_that_ends_the_device_is_left_and_the_account_asked() {
    let mut app = App::live();
    app.is_put_out_by("alice");
    assert_eq!(app.did(), ["read"]);
    assert_eq!(std::mem::take(&mut app.left), ["alice", "alice"]);
    let told = app.told();
    let home = told.iter().rfind(|it| it["t"] == "home").unwrap();
    assert_eq!(home["home"]["state"], "signed_out");
    // The account lists the device still: the other home goes on.
    let reads = |app: &mut App, log: &FakeLog| {
        let directory = Directory::Answered {
            log: log.values(),
            handle: Called::Held("alice".to_owned()),
        };
        let now = app.now();
        let acts = app.homes.account_read(&log.account(), &directory, now);
        app.done(acts);
    };
    let mut log = FakeLog::new(1);
    log.add(app.holder.key());
    reads(&mut app, &log);
    assert_eq!(app.did(), ["remember true"]);
    assert!(app.homes.is_signed_in() && app.left.is_empty());
    // It lists it no more.
    log.remove(app.holder.key().kid());
    let now = app.now();
    let mut acts = Vec::new();
    app.homes.check_account(now, &mut acts);
    app.done(acts);
    assert_eq!(app.did(), ["read"]);
    reads(&mut app, &log);
    assert_eq!(app.did(), ["destroy 1", "remember false"]);
    assert_eq!(
        (app.left.as_slice(), app.holder.holds()),
        (&["bob".to_owned()][..], Holds::Nothing)
    );
    assert!(!app.homes.is_signed_in());
}

/// Whatever a home still says when it is over is nothing of the next one's,
/// at the same address and by another person of the same device.
#[test]
fn what_one_sign_in_asked_is_never_answered_in_the_next() {
    let big = |id: u64| {
        let pad = "x".repeat(300_000);
        json!({"t": "op", "id": id, "op": "canvas.read",
            "args": {"thread": THREAD, "pad": pad}, "idem": format!("k{id}")})
    };
    let mut app = App::live();
    app.app(&big(1));
    let (home, first) = app.posts.pop_front().unwrap();
    // A home that is lost just then is left as well.
    app.loses("alice");
    let (before, now) = (app.socket("alice"), app.now());
    let acts = app.homes.sign_out(now);
    app.done(acts);
    assert_eq!(app.left, ["alice", "bob"]);
    let gone = app.homes.generation;
    let acts = app.homes.main_gone(gone, now);
    app.done(acts);
    app.homes.sign_in = following(&app.holder, true);
    app.homes.keys.follow(&app.homes.sign_in);
    let known = Some(app.doors[home.as_str()].known());
    app.homes
        .enroll(home.clone(), Places::default(), "alice", known)
        .unwrap();
    app.sent.get_mut("alice").unwrap().clear();
    app.connects("alice", ACT, 9);
    app.shows("alice");
    app.app(&big(1));
    app.told.clear();
    let (_, second) = app.posts.pop_front().unwrap();
    assert_ne!(first.errand, second.errand);
    assert_ne!(before, app.socket("alice"));
    let answer = || Some(Ok(Raw::of(&object([("of", "a person".into())]))));
    let acts = app.homes.posted(&home, first.errand, answer(), now);
    app.done(acts);
    let acts = app.homes.closed(&home, before, None, now);
    app.done(acts);
    assert!(app.told().is_empty());
    let acts = app.homes.posted(&home, second.errand, answer(), now);
    app.done(acts);
    assert_eq!(app.told().len(), 1);
}

/// A page that ends as soon as it has begun is not made again for ever, and
/// nothing its own end brings about has it tried sooner or more often. Its
/// person is told, and goes to another home from there or to it again.
#[test]
fn an_application_that_ends_each_time_is_given_up_and_its_person_told() {
    let mut app = App::live();
    let ends_each_time = |app: &mut App| {
        let mut made = 0;
        loop {
            let before = app.homes.generation;
            app.falls();
            if app.homes.generation == before {
                return made;
            }
            made += 1;
            assert!(made < 50, "it is made again for ever");
            app.listens();
            let now = app.now();
            let acts = app.homes.wake(now);
            app.done(acts);
        }
    };
    assert_eq!(ends_each_time(&mut app), 4);
    assert_eq!(app.did().last().unwrap(), "unmade main");
    let notes = |app: &App| -> Vec<Json> {
        let homes = app.shown["page"]["homes"].as_array().unwrap();
        homes.iter().map(|it| it["note"].clone()).collect()
    };
    assert_eq!(notes(&app), [json!({"stopped": {}}), Json::Null]);
    let now = app.now();
    let acts = app.homes.wake(now);
    assert!(!acts.iter().any(|it| matches!(it, Act::CreateMain { .. })));

    app.submits(&json!({"page": "homes", "act": {"show": {"home": "https://bob.example"}}}));
    app.listens();
    assert_eq!(app.homes.shown(), Some(&origin("bob")));
    app.shows("alice");
    assert_eq!(ends_each_time(&mut app), 4, "it was asked for again");
}

#[test]
fn a_page_that_stood_for_a_while_is_made_again_whenever_it_ends() {
    let mut app = App::live();
    for _ in 0..20 {
        app.pass(60_000);
        let before = app.homes.generation;
        app.falls();
        assert_eq!(app.homes.generation, before + 1);
        app.listens();
    }
}

/// The same of the host's own window. A card waits then for its person to take
/// it up, as one that was set aside does.
#[test]
fn a_card_whose_window_ends_each_time_waits() {
    let mut app = App::live();
    app.card("alice", &line(1));
    let mut shown = 0;
    while let Some(instance) = app.homes.surface.instance() {
        shown += 1;
        assert!(shown < 50, "it is shown again for ever");
        let now = app.now();
        let acts = app.homes.system_gone(instance, now);
        app.done(acts);
        // The focus goes to the window beneath.
        let acts = app.homes.wake(now);
        app.done(acts);
        assert_eq!(app.homes.surface.instance(), None, "never in answer");
        if let Some(due) = app.homes.surface.due() {
            app.pass(due - now.steady);
        }
    }
    assert_eq!(shown, 5);
    let waits = |app: &App| app.homes.surface.waiting(&origin("alice"));
    assert_eq!(waits(&app), 1);
    app.app(&host(90, "cards"));
    assert!(app.homes.surface.is_open(), "its person asked for it");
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
        acts.retain(|it| !matches!(it, Act::Keep(_)));
        let mut made = 0;
        let last = loop {
            let [Act::CreateMain { generation, .. }] = acts[..] else {
                panic!("{acts:?}");
            };
            made += 1;
            let now = app.now();
            let came = refuse(&mut app.homes, generation, now);
            assert_eq!(app.homes.current(Command::BridgePost), None);
            // It is given up, and its person is told: the list is there, and
            // what is due from then on is the list's.
            if came.iter().any(|it| matches!(it, Act::Unmade { .. })) {
                break came;
            }
            let due = app.homes.due(now).expect("it is tried again");
            assert!(came.is_empty(), "nothing is made in answer: {came:?}");
            assert!(due > now.steady);
            app.clock.pass(due - now.steady);
            let now = app.now();
            acts = app.homes.tick(now);
        };
        assert!(
            matches!(
                last[..],
                [
                    Act::Unmade { webview: MAIN },
                    Act::Calls(Some(Calls::Word)),
                    Act::CreateSystem { .. }
                ]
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
fn whoever_is_signed_out_since_nothing_kept_reads_is_told_so() {
    let watch = Arc::new(FakeLockWatch::unlocked());
    let holder = Arc::new(FakeHolder::empty(watch.clone()));
    let mut app = App::new();
    let keys = Keys::new(holder.clone(), watch, Box::new(|_| ()));
    app.homes = homes_of(keys, SignIn::new(holder, directory(), None));
    let now = app.now();
    let acts = app.homes.begin(Err(Unread), None, now);
    app.done(acts);
    assert_eq!(
        app.shown["page"],
        json!({"page": "sign_in", "step": "failed", "why": "unread"})
    );
    // They sign in as anybody does.
    app.submits(&json!({"page": "sign_in", "act": {"start": {}}}));
    assert_eq!(app.shown["page"]["step"], "waiting");
}

#[test]
fn a_person_who_is_signed_out_reaches_no_home() {
    let watch = Arc::new(FakeLockWatch::unlocked());
    let holder = Arc::new(FakeHolder::new([3; 32], watch.clone()));
    let mut app = App::new();
    let keys = Keys::new(holder.clone(), watch, Box::new(|_| ()));
    app.homes = homes_of(keys, following(&holder, false));
    let known = app.doors[origin("alice").as_str()].known();
    app.homes
        .enroll(origin("alice"), Places::default(), "alice", Some(known))
        .unwrap();
    let now = app.now();
    assert_eq!(
        app.homes.connect(&origin("alice"), None, now).err(),
        Some(SignedOut)
    );
    assert!(app.homes.wake(now).is_empty());
    assert_eq!(app.homes.keys().key(), None);

    // The whole of a sign-in, on the page the host itself presents.
    let acts = app.homes.begin(Ok(Kept::default()), None, now);
    app.done(acts);
    assert_eq!(
        app.shown["page"],
        json!({"page": "sign_in", "step": "start", "accounts": "account.example"})
    );
    app.submits(&json!({"page": "sign_in", "act": {"start": {}}}));
    assert_eq!(app.did(), ["keep", "open"]);
    assert_eq!(app.shown["page"]["step"], "waiting");
    // The account lists this device's key already: its person is asked for a
    // passkey, and nothing is written.
    let mut log = FakeLog::new(1);
    log.add(holder.key());
    log.passkey();
    let id = app.homes.sign_in.attempt().unwrap();
    let attempt = Attempt { id, expires_at: 0 };
    let offered = holder.create_pending(&attempt).unwrap().kid();
    let proof = prima::json::object([("proof", log.proves(&id, &offered).to_json())]);
    let signed = prima::identity::sign_in::fragment(&proof);
    let attempt = id.encoded();
    let link = format!("{SCHEME}:/account/done?attempt={attempt}&signed={signed}");
    let now = app.now();
    let acts = app.homes.returned(&link, now);
    app.done(acts);
    assert_eq!(app.did(), ["read"]);
    // Nothing is dialed before the log has said that it was theirs.
    assert_eq!(
        app.homes.connect(&origin("alice"), None, now).err(),
        Some(SignedOut)
    );
    let directory = Directory::Answered {
        log: log.values(),
        handle: Called::Held("alice".to_owned()),
    };
    let acts = app.homes.account_read(&log.account(), &directory, now);
    app.done(acts);
    // It is the account the app was of: the home there is comes before its
    // person at once.
    assert_eq!(
        app.did(),
        ["forget", "remember true", "create 1 alice.example"]
    );
    assert_eq!(app.homes.keys().key(), Some(holder.key()));
    let now = app.now();
    let dialed = app.homes.connect(&origin("alice"), None, now).unwrap();
    let nets = dialed.iter().filter_map(|act| match act {
        Act::Net { net, .. } => Some(net),
        _ => None,
    });
    let nets: Vec<&Net> = nets.collect();
    assert!(
        matches!(nets[..], [Net::Through(_), Net::Knows(_), Net::Dial(_)]),
        "{nets:?}"
    );
}

#[test]
fn a_change_on_the_security_page_is_told_to_the_application() {
    let mut app = App::live();
    opens(&mut app, "security");
    let device = json!({"device": "dev_1"});
    app.calls(1, "pairing.refuse", &device);
    let call = app.answers("alice", "pairing.refuse", &json!({"ok": {"refused": {}}}));
    assert_eq!(call["args"], device);
    assert_eq!(app.heard.pop().unwrap()["ok"], json!({"refused": {}}));
    assert!(is_told_signed(&mut app));
    // One that only reads changes nothing.
    app.calls(2, "session.list", &json!({}));
    app.answers("alice", "session.list", &json!({"ok": {"listed": {}}}));
    assert!(!is_told_signed(&mut app));
    app.closes();
    assert_eq!(form_state(&mut app), Some("done".into()));
}

#[test]
fn the_security_page_hears_where_its_person_signs_in() {
    let mut app = App::live();
    opens(&mut app, "security");
    let sub = app.frame("alice", "sub");
    assert_eq!(sub["stream"], "session.changes");
    let item = |sub: &Json| json!({"t": "ev", "id": sub["id"], "seq": 1, "data": {"item": {}}});
    app.says("alice", &item(&sub));
    assert_eq!(app.heard.pop().unwrap()["lost"], false);
    let credit = app.frame("alice", "credit");
    assert_eq!((&credit["id"], &credit["n"]), (&sub["id"], &1.into()));
    // One that missed something is read again from its start.
    app.says(
        "alice",
        &json!({"t": "end", "id": sub["id"], "reason": "gap"}),
    );
    let anew = app.frame("alice", "sub");
    assert_eq!(anew["stream"], "session.changes");
    assert_ne!(anew["id"], sub["id"]);
    assert_eq!(app.heard.pop().unwrap()["lost"], false);
    // While the home is out of reach nothing is heard, and then it is again.
    app.loses("alice");
    assert_eq!(app.heard.pop().unwrap()["lost"], true);
    app.finds("alice", ACT, 1);
    assert_eq!(app.heard.pop().unwrap()["lost"], false);
    // It hears no more of it once it has closed.
    let last = app.sent["alice"]
        .iter()
        .rfind(|it| it["stream"] == "session.changes");
    let last = last.unwrap()["id"].clone();
    app.closes();
    assert_eq!(app.frame("alice", "unsub")["id"], last);
}

/// What its person always allows is none of any stream's: the page is told to
/// read it again as a card of theirs there ends with that, here or elsewhere,
/// and by no other end and no other home's.
#[test]
fn the_security_page_hears_that_something_is_always_allowed() {
    let mut app = App::live();
    opens(&mut app, "security");
    let is_told = |app: &mut App| {
        let told = app.heard.iter().any(|it| it["t"] == "changes");
        app.heard.clear();
        told
    };
    app.heard.clear();
    let ends = |nth: u8, verdict: &str| {
        let mut card = line(nth);
        for (name, is) in [
            ("revision", json!(1)),
            ("state", json!("settled")),
            ("verdict", json!(verdict)),
            ("verdicts", json!([])),
        ] {
            card[name] = is;
        }
        card
    };
    for (nth, verdict) in [(1, "allow_once"), (2, "deny")] {
        app.card("alice", &ends(nth, verdict));
        assert!(!is_told(&mut app), "{verdict}");
    }
    app.card("alice", &ends(3, "allow_always"));
    assert!(is_told(&mut app));
    app.closes();
    app.heard.clear();
    app.card("alice", &ends(4, "allow_always"));
    assert!(!is_told(&mut app));
}

/// Where the system gives this app the passkeys of the account pages it is asked
/// for one, twice on a new computer, and the page says each time what it is for.
/// The browser is the other way, at each step.
#[test]
fn the_page_of_a_sign_in_says_what_the_system_asks_a_passkey_for() {
    let page = |is: Json| {
        let mut page = json!({"page": "sign_in", "accounts": "account.example"});
        let of = page.as_object_mut().unwrap();
        of.extend(is.as_object().unwrap().clone());
        page
    };
    let act = |name: &str| json!({"page": "sign_in", "act": {name: {}}});
    let mut app = App::signed_out_on(true);
    app.did();
    let start = page(json!({"step": "start", "passkey": true}));
    assert_eq!(app.shown["page"], start);
    let mut log = FakeLog::new(1);
    log.passkey();

    app.submits(&act("start"));
    assert_eq!(app.did(), ["keep", "ask"]);
    let first = page(json!({"step": "passkey", "touch": "first"}));
    assert_eq!(app.shown["page"], first);
    app.gives(&log);
    assert_eq!(app.did(), ["read"]);
    assert_eq!(app.shown["page"]["step"], "signing_in");
    app.reads_log(&log);
    assert_eq!(app.did(), ["ask"]);
    let second = page(json!({"step": "passkey", "touch": "second"}));
    assert_eq!(app.shown["page"], second);

    // The same attempt goes on in the browser.
    app.submits(&act("browse"));
    assert_eq!(app.did(), ["unask", "open"]);
    assert_eq!(app.shown["page"], page(json!({"step": "waiting"})));
    app.submits(&act("cancel"));
    assert_eq!(app.shown["page"], start);
    app.did();

    // By itself, where the system has none to give.
    app.submits(&act("start"));
    app.did();
    let ask = app.asked.take().unwrap();
    let now = app.now();
    let acts = app.homes.given(&ask.challenge, Err(Ungiven::Nothing), now);
    app.done(acts);
    assert_eq!(app.did(), ["unask", "open"]);
    let instead = page(json!({"step": "waiting", "instead": true}));
    assert_eq!(app.shown["page"], instead);
}

/// Behind a lock nobody can read what a passkey is asked for: the question comes
/// as the device is open again, and not at all where the attempt is over by then.
#[test]
fn the_system_asks_for_no_passkey_behind_a_lock() {
    let act = |name: &str| json!({"page": "sign_in", "act": {name: {}}});
    for is_called_off in [false, true] {
        let mut app = App::signed_out_on(true);
        let mut log = FakeLog::new(1);
        log.passkey();
        app.submits(&act("start"));
        app.gives(&log);
        let enters = |app: &mut App, state: DeviceState| {
            app.watch.enter(state);
            let now = app.now();
            let acts = app.homes.device(state, now);
            app.done(acts);
        };
        enters(&mut app, DeviceState::Locked);
        app.did();
        app.reads_log(&log);
        assert_eq!(app.did(), [""; 0]);
        assert_eq!(app.shown["page"]["touch"], "second");
        if is_called_off {
            app.pass(ATTEMPT_MS);
            assert_eq!(app.shown["page"]["step"], "failed");
            app.did();
        }
        enters(&mut app, DeviceState::Unlocked);
        let asked = app.did().iter().filter(|it| *it == "ask").count();
        assert_eq!(asked, usize::from(!is_called_off));
    }
}

#[test]
fn signing_out_ends_everything_and_asks_to_sign_in() {
    let mut app = App::live();
    opens(&mut app, "security");
    let old = app.homes.generation;
    app.responds(Command::SystemCall, json!({"t": "sign_out", "id": 1}));
    assert_eq!(app.comes(), [""; 0], "they are asked first");
    app.submits(&json!({"page": "sign_out", "act": {"sign_out": {}}}));
    assert_eq!(
        app.did(),
        [format!("destroy {old}"), "remember false".to_owned()]
    );
    assert_eq!(
        app.shown["page"],
        json!({"page": "sign_in", "step": "start", "accounts": "account.example",
            "left": "signed_out"})
    );
    assert_eq!(app.homes.keys().key(), None);
    let now = app.now();
    assert_eq!(
        app.homes.connect(&origin("alice"), None, now).err(),
        Some(SignedOut)
    );
    // The window that is going is not followed by another.
    assert!(app.homes.main_gone(old, now).is_empty());
    // Its account removed the device: the same, and its key goes too.
    let mut app = App::live();
    let now = app.now();
    let mut acts = Vec::new();
    app.homes.check_account(now, &mut acts);
    let log = FakeLog::new(1);
    let directory = Directory::Answered {
        log: log.values(),
        handle: Called::Held("alice".to_owned()),
    };
    acts.extend(app.homes.account_read(&log.account(), &directory, now));
    app.done(acts);
    assert_eq!(app.did(), ["read", "destroy 1", "remember false"]);
    assert_eq!(app.holder.holds(), Holds::Nothing);
}

/// A sign-in that nothing comes of ends by the wall's time, and says so.
#[test]
fn an_attempt_expires_by_the_date() {
    let watch = Arc::new(FakeLockWatch::unlocked());
    let holder = Arc::new(FakeHolder::empty(watch.clone()));
    let mut app = App::new();
    let keys = Keys::new(holder.clone(), watch, Box::new(|_| ()));
    let sign_in = SignIn::new(holder, directory(), None);
    app.homes = homes_of(keys, sign_in);
    let now = app.now();
    let acts = app.homes.begin(Ok(Kept::default()), None, now);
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
    app.takes_up();
    let token = app.shown["showing"]["token"].clone();
    let verdict = |app: &mut App| {
        let now = app.now();
        let acts = app.homes.tick(now);
        app.done(acts);
        let instance = app.homes.surface.instance().unwrap();
        let (arm, sign) = (app.arm, "sign");
        let text = json!({"t": "verdict", "token": token, "arm": arm, "verdict": sign}).to_string();
        let command = Command::SystemVerdict;
        let acts = app
            .homes
            .system_respond(instance, command, Zeroizing::new(text), now);
        app.done(acts);
        app.prompts.len()
    };
    app.is_in_front();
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
    use crate::links::GrantState;
    const DRAWN: &str = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8";
    let link = format!("{SCHEME}:/oauth?state=n.{DRAWN}&code=c0de");
    let answer = |url: &str| {
        json!({"ok": {"authorizing": {"entry": "ent_01a09fee-045b-770b-b745-a62792bb8798",
            "url": url, "expires_at": 1_000_000}}})
    };
    let page = format!("https://provider.example/a?state=n.{DRAWN}");
    let signed = |url: &str| {
        let mut app = App::live();
        opens(&mut app, "secret_form");
        // It leads back to this app, or it is not asked for.
        app.calls(1, "vault.authorize", &json!({"returns": "browser"}));
        assert_eq!(app.heard.pop().unwrap()["refusal"]["reason"], "malformed");
        app.calls(2, "vault.authorize", &json!({"returns": "native"}));
        app.answers("alice", "vault.authorize", &needs(1));
        app.signs(1);
        app.answers("alice", "vault.authorize", &answer(url));
        app
    };
    let begun = || {
        let mut app = signed(&page);
        assert_eq!(app.shown["page"]["done"]["op"], "vault.authorize");
        assert!(app.did().is_empty(), "nothing is opened before they say so");
        // It is answered once the page is open, and not where nothing was.
        let visits = |id: u64| json!({"t": "visit", "id": id});
        let now = app.now();
        let acts = app.homes.system_disturbed(now);
        app.done(acts);
        app.says_by(Command::SystemCall, visits(1));
        assert_eq!(app.heard.pop().unwrap()["refusal"]["reason"], "guarded");
        assert!(app.did().is_empty());
        app.responds(Command::SystemCall, visits(2));
        assert_eq!(app.did(), ["provider provider.example"]);
        assert_eq!(app.heard.pop().unwrap()["ok"], json!({}));
        assert!(app.homes.surface.is_open(), "it says where to go on");
        app
    };
    let returns = |app: &mut App| {
        let now = app.now();
        let acts = app.homes.returned(&link, now);
        app.done(acts);
        app.did()
    };
    let not_finished = json!({"page": "notice", "notice": "not_finished"});
    let awaits = |app: &App| app.homes.awaits(&link, app.now());
    let mut app = begun();
    assert!(awaits(&app));
    assert_eq!(returns(&mut app), ["redeem alice.example"]);
    assert!(!awaits(&app), "it came");
    assert!(!app.homes.surface.is_open(), "they came back");
    // The button on its page was pressed twice.
    assert!(returns(&mut app).is_empty() && !app.homes.surface.is_open());
    // The home did not take it. Its person is told, and the button brings it
    // again.
    let state = GrantState::parse(&format!("n.{DRAWN}")).unwrap();
    let now = app.now();
    let acts = app
        .homes
        .handed_in(&origin("alice"), &state, Handed::Refused, now);
    app.done(acts);
    assert_eq!(app.shown["page"], not_finished);
    app.closes();
    assert_eq!(returns(&mut app), ["redeem alice.example"]);
    // The home took it, and the application reads its accounts again.
    app.told();
    let acts = app
        .homes
        .handed_in(&origin("alice"), &state, Handed::Taken, now);
    app.done(acts);
    let told = app.told();
    assert_eq!((told.len(), &told[0]["signed"]), (1, &json!(true)));
    assert!(!app.homes.surface.is_open());
    // Nobody knows whether the home took it: its person is told so, the
    // application reads its accounts again, and the code is not brought twice.
    let mut app = begun();
    assert_eq!(returns(&mut app), ["redeem alice.example"]);
    app.told();
    let acts = app
        .homes
        .handed_in(&origin("alice"), &state, Handed::Unknown, now);
    app.done(acts);
    // That something stands over the application is told it too.
    let told = app.told();
    let again = told.iter().filter(|it| it["signed"] == true).count();
    assert_eq!(again, 1, "{told:?}");
    let not_confirmed = json!({"page": "notice", "notice": "not_confirmed"});
    assert_eq!(app.shown["page"], not_confirmed);
    app.closes();
    assert!(returns(&mut app).is_empty() && !app.homes.surface.is_open());
    let mut app = begun();
    app.reconnects("alice", ACT, 2);
    assert!(returns(&mut app).is_empty());
    assert_eq!(
        app.shown["page"], not_finished,
        "the session that asked is over"
    );
    app.closes();
    assert!(!app.homes.surface.is_open(), "it is said once");
    // Nor does the page lead anywhere then that was to be opened yet.
    let mut app = signed(&page);
    app.reconnects("alice", ACT, 2);
    assert_eq!(app.shown["page"], not_finished);
    app.closes();
    assert!(!app.homes.surface.is_open());
    // Behind a lock it is the same, and nothing else is said of that page.
    let mut app = signed(&page);
    for state in [DeviceState::Locked, DeviceState::Unlocked] {
        app.watch.enter(state);
        let acts = app.homes.device(state, app.now());
        app.done(acts);
    }
    app.sent.get_mut("alice").unwrap().clear();
    app.connects("alice", ACT, 2);
    assert_eq!(app.shown["page"], not_finished);
    app.closes();
    assert!(!app.homes.surface.is_open(), "{}", app.shown);
    // Of a session that ends for good nobody is told: another may be there next.
    let goes: [fn(&mut App) -> Vec<Act>; 2] = [
        |app| app.homes.sign_out(app.now()),
        |app| app.homes.remove(&origin("alice"), app.now()),
    ];
    for goes in goes {
        let mut app = signed(&page);
        let acts = goes(&mut app);
        app.done(acts);
        let says_it = |page: &Page| *page == Page::Notice(Notice::NotFinished);
        assert!(app.homes.surface.page(says_it).is_none(), "{}", app.shown);
    }
    // One that names no page a person is sent to is said so, and leads nowhere.
    let mut app = signed("http://provider.example/a");
    assert_eq!(
        app.shown["page"]["done"]["refusal"]["reason"],
        "unreadable_answer"
    );
    app.responds(Command::SystemCall, json!({"t": "visit", "id": 1}));
    assert!(app.did().is_empty());
    assert_eq!(app.heard.pop().unwrap()["refusal"]["reason"], "malformed");
    // On a cold start nobody has asked.
    let mut app = App::new();
    let now = app.now();
    let acts = app.homes.begin(Ok(Kept::default()), Some(&link), now);
    app.done(acts);
    assert_eq!(app.shown["page"], not_finished);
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
    assert_eq!(app.shown["page"]["homes"], json!([]));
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

/// The person closes the last window, by whichever way they have.
#[test]
fn a_program_that_shows_nothing_ends() {
    for close in [App::closes, App::dismisses] {
        // The page of a sign-in nobody began, and the switcher of no homes.
        for alone in [App::signed_out, App::homeless] {
            let mut app = alone();
            close(&mut app);
            assert_eq!(app.did(), ["quit"]);
            assert!(!app.homes.surface.is_open());
        }

        // A sign-in that goes on in the browser is shown for as long, and
        // ends with it.
        let mut app = App::signed_out();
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

/// Each thing the host asks, and what is there beside it.
fn asks() -> [(&'static str, App); 7] {
    let over = |ask: &dyn Fn(&mut App)| {
        let mut app = App::live();
        ask(&mut app);
        app
    };
    let link = |app: &mut App| {
        let mut link = host(1, "open_link");
        link["arg"] = "https://example.com/a".into();
        app.app(&link);
    };
    let own = |app: &mut App| {
        app.app(&op(1, "message.send"));
        app.answers("alice", "message.send", &needs(1));
        app.card("alice", &line(1));
    };
    [
        ("the sign-in, alone", App::signed_out()),
        ("the list, alone", App::homeless()),
        ("the list", over(&|app| app.lists())),
        ("a card", over(&|app| app.card("bob", &line(1)))),
        ("a card of a call made here", over(&own)),
        ("a form", over(&|app| opens(app, "secret_form"))),
        ("a question", over(&link)),
    ]
}

/// The page of what the host asks ends by itself. Nobody answered, put off or
/// closed anything by that: it is asked again as it was, under its guard, and
/// the program goes on also where it had no other window.
#[test]
fn a_page_that_ends_by_itself_answers_nothing() {
    for (what, mut app) in asks() {
        app.did();
        app.told();
        let before = app.shown.clone();
        app.asking_falls();
        assert!(!app.homes.surface.is_open(), "{what}: not at once");
        app.pass(250);
        assert!(app.homes.surface.is_open(), "{what}");
        let mut again = app.shown.clone();
        assert_ne!(again["showing"]["token"], before["showing"]["token"]);
        for one in ["token", "seq"] {
            again["showing"][one] = before["showing"][one].clone();
        }
        assert_eq!(again, before, "{what}");
        // A press that was meant for the last one is none.
        let says = json!({"t": "verdict", "verdict": "deny"});
        app.says_by(Command::SystemVerdict, says);
        app.says_by(Command::SystemAnswer, json!({"t": "answer", "yes": true}));
        assert_eq!(app.did(), Vec::<String>::new(), "{what}");
        assert_eq!(app.homes.what_waits().aside, 0, "{what}");
        let told = app.told();
        assert!(!told.iter().any(|it| it["msg"]["t"] == "ret"), "{what}");
        assert!(!app.sent["bob"].iter().any(|it| it["t"] == "call"));
        assert!(!app.sent["alice"].iter().any(|it| it["t"] == "call"));
    }
    let mut app = App::signed_out();
    app.asking_falls();
    app.pass(250);
    app.submits(&json!({"page": "sign_in", "act": {"start": {}}}));
    assert_eq!(app.did(), ["keep", "open"], "and it is of use");
    // The browser has it now, and the page that waits for that ends too.
    app.asking_falls();
    app.pass(500);
    assert_eq!(app.shown["page"]["step"], "waiting");
}

/// Where each ends that is made, it is given up after a few, and the program
/// says so: it ends where it has no other window, and goes on where it has.
/// What was asked came to nothing then, but for a card, which waits.
#[test]
fn what_ends_each_time_is_given_up_and_said_to_be() {
    for (what, mut app) in asks() {
        app.did();
        app.told();
        let is_alone = app.homes.shown().is_none();
        let is_card = app.shown["card"].is_object();
        let mut shown = 0;
        while app.homes.surface.instance().is_some() {
            shown += 1;
            assert!(shown < 50, "{what}: it is shown again for ever");
            app.asking_falls();
            if let Some(due) = app.homes.surface.due() {
                app.pass(due - app.now().steady);
            }
        }
        assert_eq!(shown, 5, "{what}");
        let mut did = vec!["unmade system"];
        did.extend(is_alone.then_some("quit failed"));
        assert_eq!(app.did(), did, "{what}");
        let told = app.told();
        let ended = told.iter().any(|it| it["msg"]["t"] == "ret");
        // Whoever asked for it is told, and nobody asked for the others.
        let is_asked = matches!(what, "a form" | "a question");
        assert_eq!(ended, is_asked, "{what}");
        if !is_alone {
            // Its person asks for something, and it is tried again.
            if is_card {
                app.app(&host(90, "cards"));
            } else {
                app.lists();
            }
            assert!(app.homes.surface.is_open(), "{what}");
        }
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
        let place = app.homes.place(1).unwrap();
        let shown = app.homes.surface.card(place, card.unwrap(), now.steady);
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

/// A device that does not say when it is locked signs nothing, ever. Whoever
/// is at it is told so, signed in or not, and adds no key to their account.
#[test]
fn nobody_signs_in_where_the_lock_cannot_be_watched() {
    for signed_in in [false, true] {
        let watch = Arc::new(FakeLockWatch::refusing("no login manager"));
        let holder = Arc::new(FakeHolder::new([3; 32], watch.clone()));
        let mut app = App::new();
        let keys = Keys::new(holder.clone(), watch, Box::new(|_| ()));
        app.homes = homes_of(keys, following(&holder, signed_in));
        let now = app.now();
        let acts = app.homes.begin(Ok(Kept::default()), None, now);
        app.done(acts);
        let said = json!({"page": "sign_in", "step": "failed", "why": "lock_unwatched"});
        for _ in 0..2 {
            assert_eq!(app.shown["page"], said, "signed in: {signed_in}");
            app.submits(&json!({"page": "sign_in", "act": {"start": {}}}));
        }
        assert_eq!(app.shown["page"], said, "signed in: {signed_in}");
        // The account's log is read as at every start. No key is made, and no
        // page opened to add one.
        let read = ["read"];
        assert_eq!(app.did(), read[..usize::from(signed_in)]);
        assert_eq!(holder.holds(), Holds::Own);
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
            app.falls();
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

mod adding;
mod carried;
mod confirming;
mod leaving;
mod news;
mod owed;
mod replaced;
mod sight;
mod ways;
fn version(text: &str) -> Version {
    Version::parse(text).unwrap()
}

impl App {
    /// There is a newer release.
    fn hears_of(&mut self, of: &str) {
        let now = self.now();
        let acts = self.homes.newer(version(of), true, now);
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

    /// Its person closes what is up, and nothing is shown.
    fn puts_away(&mut self) {
        self.shown = {
            self.responds(Command::SystemClosed, json!({"t": "closed"}));
            Json::Null
        };
    }
}

#[test]
fn an_update_is_asked_about_and_names_the_homes_as_they_say_their_release() {
    let mut app = App::live();
    let door = FakeHome::new(origin("carol"), app.holder.key());
    let known = Some(door.known());
    app.doors.insert(origin("carol").as_str().to_owned(), door);
    app.homes
        .enroll(origin("carol"), Places::default(), "carol", known)
        .unwrap();
    app.sent.insert("carol", VecDeque::new());
    app.did.clear();
    app.hears_of("2.2.0");
    let said = json!({"page": "update", "step": "asks", "this": "2.1.0", "newer": "2.2.0",
        "older": ["alice", "bob"], "unknown": ["carol"], "unsent": [], "why": null,
        "notes": "github.com/cyfrworks/cyfr/releases"});
    assert_eq!(*app.update(), said);
    assert_eq!(app.shown["showing"]["home"], Json::Null, "it is of no home");
    // One says so only now.
    app.connects_as("carol", ACT, 1, "2.2.0");
    assert_eq!(app.update()["unknown"], json!([]));
    assert_eq!(app.update()["older"], json!(["alice", "bob"]));
    assert_eq!(app.did(), [""; 0], "nothing is done before the answer");
}

/// It stands before the page that asks them to sign in again.
#[test]
fn the_page_of_an_update_names_no_home_of_whoever_is_signed_out() {
    let mut app = App::live();
    app.hears_of("2.2.0");
    assert_eq!(app.update()["older"], json!(["alice", "bob"]));
    let now = app.now();
    let acts = app.homes.sign_out(now);
    app.done(acts);
    let page = app.update();
    for names in ["older", "unknown", "unsent"] {
        assert_eq!(page[names], json!([]), "{names}");
    }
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
    app.puts_away();
    app.hears_of("2.2.0");
    app.pass(1);
    assert_eq!(app.shown, Json::Null, "nor is it asked about again");
    // A later one is. Its person closes it while it is fetched.
    app.hears_of("2.3.0");
    app.begins_update();
    app.puts_away();
    assert_eq!(app.did(), ["update 2.3.0", "stop update"]);
    let now = app.now();
    let (goes_on, acts) = app.homes.installs(now);
    app.done(acts);
    assert!(!goes_on);
    assert_eq!(app.shown, Json::Null);
}

/// The app that starts anew has nothing of what was not sent. So that is said
/// where its person agrees, and what is written later is asked about once more
/// before the app ends.
#[test]
fn an_update_says_what_is_not_sent_before_it_goes() {
    let writes = |app: &mut App| app.app(&json!({"t": "draft", "draft": "half a"}));
    let installs = |app: &mut App| {
        let now = app.now();
        let (goes_on, acts) = app.homes.installs(now);
        app.done(acts);
        goes_on
    };
    let mut app = App::live();
    writes(&mut app);
    app.hears_of("2.2.0");
    assert_eq!(app.update()["unsent"], json!(["alice"]));
    app.begins_update();
    assert_eq!(app.did(), ["update 2.2.0"]);
    assert!(installs(&mut app), "they agreed to it");

    // And wrote more since, while it is fetched: that was of less.
    let mut app = App::live();
    writes(&mut app);
    app.hears_of("2.2.0");
    app.begins_update();
    app.writes("half a loaf");
    assert!(!installs(&mut app));
    assert_eq!(app.update()["unsent"], json!(["alice"]));
    app.begins_update();
    assert!(installs(&mut app));

    // Written while the page stands, which did not say so yet.
    let mut app = App::live();
    app.hears_of("2.2.0");
    assert_eq!(app.update()["unsent"], json!([]));
    app.arms();
    writes(&mut app);
    app.says_by(
        Command::SystemSubmit,
        json!({"t": "submit", "submit": {"page": "update"}}),
    );
    assert_eq!(app.update()["unsent"], json!(["alice"]));
    assert_eq!(app.did(), [""; 0]);
    app.begins_update();
    assert_eq!(app.did(), ["update 2.2.0"]);

    // Or while it is fetched.
    let mut app = App::live();
    app.hears_of("2.2.0");
    app.begins_update();
    writes(&mut app);
    assert!(!installs(&mut app));
    assert_eq!(
        (&app.update()["step"], &app.update()["unsent"]),
        (&json!("asks"), &json!(["alice"]))
    );
    app.begins_update();
    assert!(installs(&mut app));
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
    app.puts_away();
    app.pass(1);
    assert_eq!(app.update()["newer"], "2.3.0");
    app.hears_of("2.2.0");
    assert_eq!(app.update()["newer"], "2.3.0");
    app.hears_of("2.4.0");
    assert_eq!(app.update()["newer"], "2.4.0");
    app.puts_away();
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
    // It is on the clipboard: the page says so and stands, since it says
    // what to do with it, and copies it again as often as it is asked.
    for again in [false, true] {
        if again {
            app.begins_update();
            assert_eq!(app.did().last().unwrap(), "copy sudo it");
        }
        let now = app.now();
        let acts = app.homes.command_copied(page, Ok(()), now);
        app.done(acts);
        let mut copied = fetched.clone();
        copied["copied"] = true.into();
        assert_eq!(*app.update(), copied);
    }
    // Closed, it waits in the menus, and comes back as it was.
    app.puts_away();
    app.pass(1);
    assert_eq!(app.shown, Json::Null);
    assert_eq!(app.homes.update_waits(), Some(&version("2.2.0")));
    let now = app.now();
    let acts = app.homes.asks_update(now);
    app.done(acts);
    assert_eq!(app.update()["command"], "sudo it");
}

/// A release that is found while the program runs comes up over nobody's
/// work: the menus name it, and its page comes when its person asks for it
/// there. So does one they said "not now" to.
#[test]
fn an_update_comes_by_itself_only_at_a_start() {
    let mut app = App::live();
    assert_eq!(app.homes.update_waits(), None);
    let now = app.now();
    let acts = app.homes.newer(version("2.2.0"), false, now);
    app.done(acts);
    app.pass(1);
    assert_eq!(app.shown, Json::Null, "nothing comes up");
    assert_eq!(app.homes.update_waits(), Some(&version("2.2.0")));
    let now = app.now();
    let acts = app.homes.asks_update(now);
    app.done(acts);
    assert_eq!(app.update()["step"], "asks");
    // A later one takes its place on the page that stands.
    let now = app.now();
    let acts = app.homes.newer(version("2.3.0"), false, now);
    app.done(acts);
    assert_eq!(app.update()["newer"], "2.3.0");
    app.puts_away();
    app.pass(1);
    assert_eq!(app.shown, Json::Null, "not now");
    assert_eq!(app.homes.update_waits(), Some(&version("2.3.0")));
    let now = app.now();
    let acts = app.homes.asks_update(now);
    app.done(acts);
    assert_eq!(app.update()["newer"], "2.3.0");
    // While something else is up it waits for that, as the start's does.
    app.puts_away();
    let now = app.now();
    let mut acts = app.homes.open_switcher(now);
    acts.extend(app.homes.asks_update(now));
    app.done(acts);
    assert_eq!(app.shown["page"]["page"], "homes");
}

/// A home that is known and does not come back is given thirty seconds
/// before its row says so, and says so no more once it is there.
#[test]
fn the_row_of_a_home_that_does_not_come_back_says_so_after_a_while() {
    let mut app = App::live();
    let now = app.now();
    let acts = app.homes.open_switcher(now);
    app.done(acts);
    let row = |app: &App| app.shown["page"]["homes"][0].clone();
    assert_eq!(row(&app)["state"], "live");
    app.loses("alice");
    assert_eq!(row(&app)["state"], "lost");
    assert_eq!(row(&app).get("note"), None);
    for _ in 0..29 {
        app.pass(1_000);
        assert_eq!(row(&app)["state"], "lost");
        assert_eq!(row(&app).get("note"), None, "it is given a while");
    }
    app.pass(2_000);
    assert_eq!(row(&app)["note"], json!({"unreached": {}}));
    // It is there again.
    app.finds("alice", ACT, 2);
    assert_eq!(row(&app)["state"], "live");
    assert_eq!(row(&app).get("note"), None);
}
