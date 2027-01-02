// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The host's state behind the windows, and its acts carried out one after
//! another.

use std::borrow::Cow;
use std::collections::{BTreeMap, VecDeque};
use std::io::ErrorKind;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, PoisonError, TryLockError};
use std::time::Duration;

use prism_host::assets::DESK_CACHE_BYTES;
use prism_host::bridge::Reply;
use prism_host::catalog::Catalog;
use prism_host::commands::{Command, MAIN, SYSTEM};
use prism_host::kept::{Kept, Unread};
use prism_host::keys::Presence;
use prism_host::links::Sessions;
use prism_host::lock::Keys;
use prism_host::outside::{Alarm, Clock, Millis, Now, SystemDraw};
use prism_host::passkeys::{Ask, Make, Passkeys};
use prism_host::prima::GateRejection;
use prism_host::prima::identity::grammar::Address;
use prism_host::realm::sight::Closes;
use prism_host::realm::{Act, Asker, Homes};
use prism_host::refusals::Fault;
use prism_host::signin::SignIn;
use prism_host::store::Store;
use prism_host::system::page::Seen;
use prism_host::transport::{Program, Telling, Transport as _};
use prism_host::update::PAGE as RELEASES;
use prism_net::{Dial, Network};
use prism_platform::Platform;
use semver::Version;
use tauri::async_runtime::JoinHandle;
use tauri::ipc::{Channel, InvokeResponseBody};
use tauri::{AppHandle, Manager as _, Resource, Webview};
use tokio::sync::Notify;

use crate::links::Early;
use crate::rest::{copy, dialog, grants, open, pick, save};
use crate::store::OnDisk;
use crate::update::Updates;
use crate::windows::{By, Does, Turn};
use crate::{computer, menu, notice, windows};

pub(crate) fn held<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

/// The directory the app's account is of, whose pages a sign-in opens.
const DIRECTORY: &str = "https://cyfr.run";

/// What the person is told as what the host asks can be shown no more: beside
/// the application, and where there is no window at all.
const GIVEN_UP: &str = "CYFR’s own window keeps stopping on this computer. \
     Nothing was answered for you.\n\nTry again, or open this CYFR in a browser.";
const NO_WINDOW: &str = "CYFR can’t keep a window open on this computer, so it will close.\n\n\
     Start it again, or open this CYFR in a browser.";
/// The same, where the engine was not told what no page may do.
const NOT_SHUT_IN: &str = if cfg!(windows) {
    "CYFR can’t run its pages safely with the Microsoft Edge WebView2 on this computer, \
     so it will close."
} else {
    "CYFR can’t run its pages safely on this version of macOS, so it will close."
};

/// The most a call waits for its WebView to be told which it is.
const TOLD_WITHIN: Duration = Duration::from_secs(5);

/// Which generation a WebView was made under, kept in that very instance:
/// the next one under its label has another. The page reaches it by no
/// command, since it is granted none of the framework's.
struct Made(u64);

const MADE: &str = "prism generation";

impl Resource for Made {
    fn name(&self) -> Cow<'_, str> {
        MADE.into()
    }
}

/// The generation that instance was made under.
pub(crate) fn told_of(webview: &impl tauri::Manager<tauri::Wry>) -> Option<u64> {
    let table = webview.resources_table();
    let mut names = table.names();
    let told = names.find_map(|(id, name)| (name == MADE).then_some(id))?;
    table.get::<Made>(told).ok().map(|made| made.0)
}

/// What is to be done next, in the order in which it came about.
enum Next {
    /// The host says it.
    Act(Box<Act>),
    /// The windows' part of what their person pressed.
    Turn(Does),
}

impl Next {
    /// What a press comes to that has the host say `acts`, and `leads` to something.
    fn led(by: By, acts: Vec<Act>, leads: bool) -> impl Iterator<Item = Self> {
        windows::led(
            Self::Turn(Box::new(windows::pressed)),
            acts.into_iter().map(Self::from).collect(),
            leads,
            Self::Turn(Box::new(|turn| windows::brings(turn, by))),
        )
    }
}

impl From<Act> for Next {
    fn from(act: Act) -> Self {
        Self::Act(Box::new(act))
    }
}

/// The shell, as whatever learns something tells it. Before there is one
/// there is no host to be told: a device is watched and a network is there
/// from before that.
struct Told(AppHandle);

impl Program for Told {
    fn tell(&self, then: Telling<'_>) {
        if let Some(shell) = self.0.try_state::<Shell>() {
            shell.with(then);
        }
    }
}

/// What the system has open for its person, in a window of its own.
struct Session {
    /// It is closed as this is ended.
    opened: JoinHandle<()>,
    /// The page that it shows, where it is one.
    address: Option<String>,
}

pub struct Shell {
    app: AppHandle,
    presence: Arc<dyn Presence>,
    /// The prompt of each decision that is still to be made. Ended, it takes
    /// its prompt away.
    prompts: Mutex<BTreeMap<u64, JoinHandle<()>>>,
    sessions: Option<Arc<dyn Sessions>>,
    passkeys: Option<Arc<dyn Passkeys>>,
    session: Mutex<Option<Session>>,
    network: Network,
    store: Store<OnDisk>,
    updates: Updates,
    clock: Arc<dyn Clock>,
    homes: Mutex<Homes>,
    /// When the ticking sleeps to.
    alarm: Mutex<Alarm>,
    /// What came about and is not done yet. It is filled while the host's state is
    /// held, so its order is the order things happened in.
    acts: Mutex<VecDeque<Next>>,
    /// Held by whoever carries them out.
    carrying: Mutex<()>,
    /// The generation under which there is a window of each label, from
    /// before it is made until the platform says that it is gone.
    made: Mutex<BTreeMap<&'static str, u64>>,
    /// Whether the last that could not be made was one whose engine cannot be
    /// told what no page may do.
    is_not_shut_in: AtomicBool,
    /// Told whenever that changes, or an instance learns which it is.
    told: Condvar,
    /// The channel each has handed over.
    channels: Mutex<BTreeMap<&'static str, (u64, Channel)>>,
    changed: Notify,
    quit: AtomicBool,
    /// It ends for the one that is in its place now.
    gives_way: AtomicBool,
}

/// The program `name` of this app's own, which lies beside this one and nowhere
/// else: no other of that name is looked for. Where the system does not say
/// where this one lies it is the name alone, which starts none (`Dial`).
fn beside(name: &str) -> PathBuf {
    let own = std::env::current_exe().unwrap_or_default();
    own.with_file_name(format!("{name}{}", std::env::consts::EXE_SUFFIX))
}

impl Shell {
    pub(crate) fn new(
        app: AppHandle,
        clock: Arc<dyn Clock>,
        platform: Platform,
        store: Store<OnDisk>,
    ) -> Self {
        let Platform {
            holder,
            watch,
            presence,
            sessions,
        } = platform;
        let told = Told(app.clone());
        // The key is held to the state itself, read at each signature.
        let on = Box::new(move |state| {
            told.tell(Box::new(|homes, now| homes.device(state, now)));
        });
        let keys = Keys::new(holder.clone(), watch, on);
        if let Some(why) = keys.fault() {
            eprintln!("{why}");
        }
        let release = Version::parse(env!("CYFR_RELEASE")).expect("a release has a version");
        let directory = Address::parse(DIRECTORY).expect("an address");
        let passkeys = prism_platform::passkeys(directory.home().host());
        let sign_in = SignIn::new(holder, directory.clone());
        let sign_in = sign_in.with_passkeys(passkeys.is_some());
        let runtime = tauri::async_runtime::handle().inner().clone();
        let dial = Dial {
            program: beside("cyfr-dial"),
            ties: prism_platform::ends_with_this,
        };
        let network = Network::new(Arc::new(Told(app.clone())), directory, runtime, dial);
        let homes = Homes::new(
            Catalog::GENERATED,
            release,
            Arc::new(SystemDraw),
            keys,
            sign_in,
            &computer::name(),
            DESK_CACHE_BYTES,
        );
        Self {
            app,
            presence,
            prompts: Mutex::default(),
            sessions,
            passkeys,
            session: Mutex::default(),
            network,
            store,
            updates: Updates::default(),
            clock,
            homes: Mutex::new(homes),
            alarm: Mutex::default(),
            acts: Mutex::default(),
            carrying: Mutex::default(),
            made: Mutex::default(),
            is_not_shut_in: AtomicBool::new(false),
            told: Condvar::new(),
            channels: Mutex::default(),
            changed: Notify::new(),
            quit: AtomicBool::new(false),
            gives_way: AtomicBool::new(false),
        }
    }

    pub(crate) fn app(&self) -> &AppHandle {
        &self.app
    }

    /// Opens an address of the host's own in the system's own window for it,
    /// where there is one, which it answers. The one before is taken away:
    /// its return is waited for no more.
    pub(crate) fn opens(&self, address: &str) -> bool {
        let Some(sessions) = self.sessions.clone() else {
            return false;
        };
        let (app, at) = (self.app.clone(), address.to_owned());
        let opened = tauri::async_runtime::spawn(async move {
            let shell = app.state::<Self>();
            match sessions.open(&at).await {
                Some(link) => shell.returned(&link),
                None => shell.with(|homes, now| homes.not_returned(&at, now)),
            }
        });
        self.holds(Some(Session {
            opened,
            address: Some(address.to_owned()),
        }));
        true
    }

    /// What the system has open for its person is this from now on. What it had
    /// before is taken away, and whoever waited for that page is told, unless this
    /// is the same one.
    fn holds(&self, session: Option<Session>) {
        let at = session.as_ref().and_then(|it| it.address.clone());
        let Some(before) = std::mem::replace(&mut *held(&self.session), session) else {
            return;
        };
        before.opened.abort();
        if let Some(gone) = before.address.filter(|it| Some(it) != at.as_ref()) {
            let app = self.app.clone();
            tauri::async_runtime::spawn(async move {
                let shell = app.state::<Self>();
                shell.with(|homes, now| homes.not_returned(&gone, now));
            });
        }
    }

    /// Has the system ask for a passkey, and says what came.
    fn asks(&self, ask: Ask) {
        self.opens_for_passkeys(move |app, passkeys| async move {
            let came = passkeys.ask(&ask).await;
            app.state::<Self>()
                .with(|homes, now| homes.given(&ask.challenge, came, now));
        });
    }

    /// The same where it has its person make one.
    fn makes(&self, make: Make) {
        self.opens_for_passkeys(move |app, passkeys| async move {
            let came = passkeys.make(&make).await;
            app.state::<Self>()
                .with(|homes, now| homes.made(&make.challenge, came, now));
        });
    }

    /// The system's window is open for as long as this goes on. Nothing is asked where
    /// it has none.
    fn opens_for_passkeys<Goes>(&self, opens: impl FnOnce(AppHandle, Arc<dyn Passkeys>) -> Goes)
    where
        Goes: Future<Output = ()> + Send + 'static,
    {
        let Some(passkeys) = self.passkeys.clone() else {
            return;
        };
        let opened = tauri::async_runtime::spawn(opens(self.app.clone(), passkeys));
        self.holds(Some(Session {
            opened,
            address: None,
        }));
    }

    /// Whether the app sent its person to where `link` is from, and waits for it.
    pub(crate) fn awaits(&self, link: &str) -> bool {
        held(&self.homes).awaits(link, self.clock.now())
    }

    /// `link` came back by the system's own window for it. Its person, who pressed
    /// there, comes back to the app where that waits for the link yet.
    fn returned(&self, link: &str) {
        if !self.awaits(link) {
            return self.with(|homes, now| homes.returned(link, now));
        }
        self.pressed(By::Desktop(None), |homes, now| {
            let mut acts = homes.reopens(now);
            acts.extend(homes.returned(link, now));
            (true, acts)
        });
    }

    pub(crate) fn begin(&self, kept: Result<Kept, Unread>) {
        windows::clear(&self.app);
        windows::starts(&self.app);
        let app = self.app.clone();
        tauri::async_runtime::spawn(async move {
            loop {
                let shell = app.state::<Self>();
                let wait = Duration::from_millis(shell.sleeps());
                // Whatever happens first: something is due, or something
                // came to be due sooner.
                let _ = tokio::time::timeout(wait, shell.changed.notified()).await;
                shell.with(Homes::tick);
            }
        });
        let mut early = self.app.state::<Early>().begin().into_iter();
        let first = early.next();
        self.with(|homes, now| homes.begin(kept, first.as_deref(), now));
        for link in early {
            self.with(|homes, now| homes.returned(&link, now));
        }
    }

    /// How long the ticking sleeps, which is told to the alarm while nothing
    /// else can change what is due.
    fn sleeps(&self) -> Millis {
        // What nobody told the host, as that the device was unlocked, it sees
        // for itself within this.
        const LONGEST_MS: Millis = 60_000;
        let homes = held(&self.homes);
        let now = self.clock.now();
        let due = homes.due(now);
        held(&self.alarm).set(due);
        due.map_or(LONGEST_MS, |due| {
            due.saturating_sub(now.steady).clamp(1, LONGEST_MS)
        })
    }

    /// Tells the host something, and does what it says.
    pub fn with(&self, then: impl FnOnce(&mut Homes, Now) -> Vec<Act>) {
        self.comes(|homes, now| then(homes, now).into_iter().map(Next::from));
    }

    /// Tells the host something, and no more, from a thread that is to hear the next at
    /// once. What the host says to it is done by the ticking, which this wakes.
    pub(crate) fn tells(&self, then: impl FnOnce(&mut Homes, Now) -> Vec<Act>) {
        {
            let mut homes = held(&self.homes);
            let acts = then(&mut homes, self.clock.now());
            held(&self.acts).extend(acts.into_iter().map(Next::from));
        }
        self.changed.notify_one();
    }

    /// Tells it what its person does by a press for CYFR. They are here as the host
    /// hears of that, and where it `then` leads to something they have that before
    /// them by the press, once all the windows are there that come of it. Answers
    /// whether it does.
    pub(crate) fn pressed(
        &self,
        by: By,
        then: impl FnOnce(&mut Homes, Now) -> (bool, Vec<Act>),
    ) -> bool {
        let mut is_led = false;
        self.comes(|homes, now| {
            let mut acts = homes.attended(true, now);
            let (leads, then) = then(homes, now);
            acts.extend(then);
            is_led = leads;
            Next::led(by, acts, leads)
        });
        is_led
    }

    /// Has `does` done after all that the host said so far.
    pub(crate) fn after(&self, does: impl FnOnce(&Turn<'_>) + Send + 'static) {
        self.comes(|_, _| [Next::Turn(Box::new(does))]);
    }

    fn comes<All: IntoIterator<Item = Next>>(&self, then: impl FnOnce(&mut Homes, Now) -> All) {
        let (late, waits, title) = {
            let mut homes = held(&self.homes);
            let now = self.clock.now();
            let next = then(&mut homes, now);
            held(&self.acts).extend(next);
            let late = held(&self.alarm).is_late_for(homes.due(now));
            (late, homes.what_waits(), homes.title())
        };
        if late {
            self.changed.notify_one();
        }
        menu::says(&self.app, waits);
        windows::titled(&self.app, title);
        self.carry_all();
    }

    /// Does for `asker` what takes its time, off the thread that carries the
    /// acts out, and tells the host what it came to.
    pub(crate) fn answer(
        &self,
        asker: Asker,
        work: impl FnOnce() -> Result<Reply, GateRejection> + Send + 'static,
    ) {
        let app = self.app.clone();
        tauri::async_runtime::spawn_blocking(move || {
            let came = work();
            let shell = app.state::<Self>();
            shell.with(|homes, _| homes.replied(asker, came));
        });
    }

    /// The person quits. Answers whether the program goes on for now: what they wrote
    /// and did not send holds it back once, and says so before them. A desktop that
    /// ends their session waits for nobody.
    pub(crate) fn quits(&self, by: By) -> bool {
        self.pressed(by, |homes, now| {
            let acts = match prism_platform::session_ends() {
                true => homes.session_ends(now),
                false => homes.quits(now),
            };
            let ends = acts.iter().any(|it| matches!(it, Act::Quit { .. }));
            (!ends, acts)
        })
    }

    /// The program ends: its person quit, or was told why there is no window.
    pub fn quit(&self, code: i32) {
        // The host is not asked about every end, and nothing is signed after any.
        self.with(Homes::signs_no_more);
        notice::ends();
        #[cfg(target_os = "linux")]
        self.app.state::<crate::sandbox::Sandbox>().is_well();
        let ends = move |app: &AppHandle| {
            app.state::<Self>().quit.store(true, Ordering::Release);
            app.exit(code);
        };
        // Windows leaves a question on the screen whose program is gone. It is
        // seen to its end first, which takes the thread of the windows.
        #[cfg(windows)]
        {
            let app = self.app.clone();
            tauri::async_runtime::spawn_blocking(move || {
                prism_platform::asks_no_more();
                ends(&app);
            });
        }
        #[cfg(not(windows))]
        ends(&self.app);
    }

    /// Ends the program, for the one that is in its place now to begin.
    pub(crate) fn give_way(&self) {
        self.gives_way.store(true, Ordering::Release);
        self.quit(0);
    }

    pub(crate) fn gives_way(&self) -> bool {
        self.gives_way.load(Ordering::Acquire)
    }

    pub(crate) fn is_quit(&self) -> bool {
        self.quit.load(Ordering::Acquire)
    }

    /// Carries out what waits, unless another thread is at it, which then
    /// does this too.
    fn carry_all(&self) {
        while !held(&self.acts).is_empty() {
            let _carrying = match self.carrying.try_lock() {
                Ok(carrying) => carrying,
                Err(TryLockError::Poisoned(carrying)) => carrying.into_inner(),
                Err(TryLockError::WouldBlock) => return,
            };
            while let Some(next) = { held(&self.acts).pop_front() } {
                match next {
                    Next::Act(act) => self.carry(*act),
                    Next::Turn(does) => windows::then(&self.app, does),
                }
            }
        }
    }

    fn carry(&self, act: Act) {
        match act {
            Act::Net { home, net } => net.carry(&home, &self.network),
            Act::Lead { number, link, key } => self.network.leads(number, &link, &key),
            Act::CreateMain { generation, .. } => self.make(MAIN, generation),
            Act::CreateSystem { instance } => self.make(SYSTEM, instance),
            Act::DestroyMain { generation, .. } => self.unmake(MAIN, generation),
            Act::HideMain => windows::then(&self.app, windows::hides),
            Act::ShowMain => windows::then(&self.app, windows::shows_again),
            Act::DestroySystem { instance } => self.unmake(SYSTEM, instance),
            Act::Menu(offers) => menu::at::opens(&self.app, offers),
            Act::Quit { failed: true } => {
                let why = if self.is_not_shut_in.load(Ordering::Acquire) {
                    format!(
                        "{NOT_SHUT_IN}\n\nA newer CYFR may be able to:\n{RELEASES}\n\n\
                         Until then, open this CYFR in a browser."
                    )
                } else {
                    NO_WINDOW.to_owned()
                };
                dialog::says(&self.app, &why, |shell| shell.quit(1));
            }
            Act::Quit { failed: false } => self.quit(0),
            Act::GiveWay => self.give_way(),
            Act::ToMain {
                generation,
                payload,
            } => {
                let body = if payload.bytes.is_empty() {
                    InvokeResponseBody::Json(payload.json)
                } else {
                    InvokeResponseBody::Raw(payload.encode())
                };
                self.send(MAIN, generation, body);
            }
            Act::ToSystem { instance, told } => {
                self.send(SYSTEM, instance, InvokeResponseBody::Json(told.write()));
            }
            Act::Unread(unread) => windows::marks(&self.app, unread),
            Act::Calls(what) => {
                windows::then(&self.app, move |turn| windows::calls(turn, what));
            }
            Act::Tells { place, title, says } => notice::gives(place, &title, &says),
            Act::TellsNoMore { place } => notice::takes_back(place),
            Act::Counts(count) => notice::counts(&self.app, count),
            Act::Prompt(face) => {
                let app = self.app.clone();
                let presence = self.presence.clone();
                let decision = face.decision;
                // The list is held until the prompt is on it, which takes
                // itself off as it ends.
                let mut prompts = held(&self.prompts);
                let prompt = tauri::async_runtime::spawn(async move {
                    let came = presence.confirm(&face).await;
                    let shell = app.state::<Self>();
                    held(&shell.prompts).remove(&decision);
                    shell.with(|homes, now| homes.decided(decision, came, now));
                });
                prompts.insert(decision, prompt);
            }
            Act::EndPrompt(decision) => {
                if let Some(prompt) = held(&self.prompts).remove(&decision) {
                    prompt.abort();
                }
            }
            Act::Update(version) => self.updates.take(self, version),
            Act::StopUpdate => self.updates.stop(),
            Act::CopyCommand { page, command } => copy::command(self, page, &command),
            Act::Redeem(code) => self.network.hand_in(code),
            Act::Keep(kept) => {
                let there = self.store.keep(&kept);
                self.with(|homes, now| homes.was_kept(there, now));
            }
            Act::Find => {
                let found = self.store.reads();
                self.with(|homes, now| homes.found(found, now));
            }
            Act::Open(address) => open::address(self, &address.0),
            Act::Ask(ask) => self.asks(ask),
            Act::Make(make) => self.makes(make),
            Act::Asks { number, question } => self.network.asks_accounts(number, question),
            Act::CopySecret { page, text } => copy::secret(self, page, text),
            Act::Unask => self.holds(None),
            Act::Visit(home) => open::home(self, &home),
            Act::Guide => open::guide(self),
            Act::Licences => open::licences(self),
            Act::Read(account) => self.network.read(&account),
            Act::Provider { asker, page } => grants::provider(self, asker, &page),
            Act::Browse { asker, page } => open::link(self, asker, &page),
            Act::Copy { asker, text } => copy::copy(self, asker, &text),
            Act::Pick {
                asker,
                accept,
                many,
            } => pick::pick(self, asker, &accept, many),
            Act::Save { asker, name } => save::ask(self, asker, name),
            Act::Write { asker, bytes } => save::write(self, asker, bytes),
            // Where the application is given up, the list of homes says so. The
            // list and all else the host asks have no page to say it on, and
            // where there is no other window the program ends with a word.
            Act::Unmade { webview } => {
                if webview == SYSTEM && self.app.get_webview_window(MAIN).is_some() {
                    dialog::says(&self.app, GIVEN_UP, |_| ());
                }
            }
        }
    }

    /// Has a window made under `generation`. The host asks for one only when
    /// the last of that label is gone.
    fn make(&self, label: &'static str, generation: u64) {
        held(&self.made).insert(label, generation);
        windows::then(&self.app, move |turn| {
            let shell = turn.app().state::<Self>();
            if let Err(why) = windows::make(turn, label, generation, Made(generation)) {
                // The host decides when it is tried again, and it is never
                // from here.
                eprintln!("the {label} window could not be made: {why}");
                let is_refused =
                    matches!(&why, tauri::Error::Io(why) if why.kind() == ErrorKind::Unsupported);
                shell.is_not_shut_in.store(is_refused, Ordering::Release);
                shell.tell_made(|made| made.remove(label));
                shell.with(|homes, now| {
                    if label == MAIN {
                        homes.main_failed(generation, now)
                    } else {
                        homes.system_failed(generation, now)
                    }
                });
            }
            shell.tell_made(|_| ());
            windows::arrange(turn);
        });
    }

    /// Has the window made under `generation` destroyed, and no other. By
    /// the time this is carried out the platform may have taken it away by
    /// itself, and another may have its label.
    fn unmake(&self, label: &'static str, generation: u64) {
        windows::then(&self.app, move |turn| {
            let window = turn.app().get_webview_window(label);
            let its = window.filter(|window| told_of(window) == Some(generation));
            if its.is_some_and(|window| windows::goes(turn, &window.as_ref().window()).is_ok()) {
                // It is there until the platform says otherwise.
                return;
            }
            // It is not there, so nobody will. A host that was told already
            // is told nothing new.
            turn.app().state::<Self>().gone(label, generation);
        });
    }

    /// Changes which windows there are, or says that an instance was told
    /// which it is, and wakes whoever waits for either. The lock is held as
    /// they are woken: one that has just looked is waiting by then, and not
    /// about to.
    fn tell_made<T>(&self, change: impl FnOnce(&mut BTreeMap<&'static str, u64>) -> T) -> T {
        let mut made = held(&self.made);
        let changed = change(&mut made);
        self.told.notify_all();
        changed
    }

    /// Whether there is a window of `label` to be used, and not one that
    /// could not be made as it has to be and goes.
    pub(crate) fn has(&self, label: &str) -> bool {
        held(&self.made).contains_key(label)
    }

    /// The person is about to close the window of `label`. Answers whether it
    /// stays, and says first what goes with it. What has it stay is before them by
    /// that press, which may have come from a desktop's list of windows.
    pub(crate) fn leaves(&self, label: &str) -> bool {
        let made = held(&self.made).get(label).copied();
        let mut stays = false;
        if let Some(generation) = made {
            self.comes(|homes, now| {
                let told = homes.system_leaves(generation, now);
                stays = told.is_some();
                let leads = |acts| Next::led(By::Desktop(None), acts, true);
                told.map(leads).into_iter().flatten()
            });
        }
        stays
    }

    /// The person closes the last window there is, or the application's: the host's,
    /// where that `is_own`. The app is `seen` there without one.
    pub(crate) fn closes(&self, is_own: bool, seen: Seen) -> Closes {
        let mut closes = Closes::Ends;
        self.pressed(By::Desktop(None), |homes, now| {
            let acts;
            (closes, acts) = homes.closes(is_own, seen, now);
            (closes == Closes::Held, acts)
        });
        closes
    }

    /// The person closed the window of `label`, which goes now.
    pub(crate) fn dismissed(&self, label: &str) {
        let made = held(&self.made).get(label).copied();
        if let Some(generation) = made {
            self.with(|homes, now| homes.system_dismissed(generation, now));
        }
    }

    /// The platform took the window of `label` away, and its label is free once
    /// this has returned: only then does the framework let go of the window. On
    /// a Mac it keeps its WebViews by their labels, and would strike off with
    /// this one another that had been made meanwhile, whose page then never
    /// comes. So the host is told from another thread, and what it has made is
    /// made after this.
    pub(crate) fn destroyed(&self, label: &str) {
        let made = self.tell_made(|made| made.remove_entry(label));
        windows::then(&self.app, windows::arrange);
        if let Some((label, generation)) = made {
            let app = self.app.clone();
            tauri::async_runtime::spawn(async move {
                app.state::<Self>().gone(label, generation);
            });
        }
    }

    fn gone(&self, label: &'static str, generation: u64) {
        held(&self.channels).retain(|of, (it, _)| *of != label || *it != generation);
        self.with(|homes, now| {
            if label == MAIN {
                homes.main_gone(generation, now)
            } else {
                homes.system_gone(generation, now)
            }
        });
    }

    fn send(&self, label: &'static str, generation: u64, body: InvokeResponseBody) {
        let channel = held(&self.channels)
            .get(label)
            .filter(|(of, _)| *of == generation)
            .map(|(_, channel)| channel.clone());
        if let Some(channel) = channel {
            // One that is not delivered is its WebView's end, which is told
            // by its window.
            let _ = channel.send(body);
        }
    }

    /// The generation this very WebView was made under. A document may call
    /// before the platform has handed its window back to be told, and then
    /// waits for that: commands run off the thread that makes windows.
    pub(crate) fn generation_of(&self, webview: &Webview) -> Option<u64> {
        let being_made = |made: &mut BTreeMap<&'static str, u64>| {
            told_of(webview).is_none() && made.contains_key(webview.label())
        };
        let waited = self
            .told
            .wait_timeout_while(held(&self.made), TOLD_WITHIN, being_made)
            .unwrap_or_else(PoisonError::into_inner);
        drop(waited);
        told_of(webview)
    }

    pub(crate) fn current(&self, command: Command) -> Option<u64> {
        held(&self.homes).current(command)
    }

    pub(crate) fn bridge_listen(&self, generation: u64, channel: Channel) -> Result<(), Fault> {
        let mut taken = Ok(());
        self.with(|homes, now| match homes.bridge_listen(generation, now) {
            Ok(acts) => {
                held(&self.channels).insert(MAIN, (generation, channel));
                acts
            }
            Err(fault) => {
                taken = Err(fault);
                Vec::new()
            }
        });
        taken
    }

    pub(crate) fn bridge_post(&self, generation: u64, message: &str) -> Result<(), Fault> {
        let mut taken = Ok(());
        self.with(|homes, now| {
            homes
                .bridge_post(generation, message, now)
                .unwrap_or_else(|fault| {
                    taken = Err(fault);
                    Vec::new()
                })
        });
        taken
    }

    pub(crate) fn system_listen(&self, instance: u64, channel: Channel) {
        self.with(|homes, now| {
            // Of a second registration the host tears the surface down, and
            // what it was given goes with it.
            held(&self.channels).insert(SYSTEM, (instance, channel));
            homes.system_listen(instance, now)
        });
    }
}
