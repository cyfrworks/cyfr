// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What carries the native client's traffic: each home's two sockets and its
//! HTTP door, under the session its device unlocked there, and the account
//! service's logs. The rules of all of it are `prism-host`'s: this does what
//! it is told, and tells the `Program` what came.
//!
//! What is kept for one home, its session with it, is in its own `Way` and
//! part of no other's. Nothing here is written down, and nothing that was
//! carried is said in an error: what does not come is none.
#![forbid(unsafe_code)]

mod dial;
mod directory;
mod http;
mod link;
mod registry;
mod socket;
mod whose;

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use hyper::header::HeaderName;
use hyper::{Method, StatusCode};
use prism_host::by_link::TunnelKey;
use prism_host::making::Question;
use prism_host::oauth::{CALLBACK_PATH, Handed, Redeem};
use prism_host::outside::Now;
use prism_host::prima::device::login::{self, Unnamed};
use prism_host::prima::device::unlock::{COMPLETE_FORM, COMPLETE_PATH};
use prism_host::prima::device::whose::HomeKey;
use prism_host::prima::identity::Identifier;
use prism_host::prima::identity::grammar::{Address, Home};
use prism_host::prima::json::{self, object};
use prism_host::prima::link::PlainLink;
use prism_host::prima::websocket::Closed;
use prism_host::realm::{Act, Homes};
use prism_host::routes::Route;
use prism_host::signin::Directory;
use prism_host::sync::frame::{Answer, posted};
use prism_host::transport::{Errand, Line, Post, Program, Socket, Transport};
use tokio::runtime::Handle;
use tokio::sync::mpsc;
use tokio::task::AbortHandle;

use dial::{Place, Trust, Unmet};
use directory::Service;
use http::{As, Bounds, Way, held};
pub use link::Dial;
use link::{Dialer, Starts, Turn};
use socket::{Came, Open};
use whose::Whose;

/// The page of a home that names its people's directory.
const PAGE: Bounds = Bounds {
    bytes: 256 * 1024,
    within: Duration::from_secs(15),
};

/// What says whether something was done, and nothing else.
const WORD: Bounds = Bounds {
    bytes: 16 * 1024,
    within: Duration::from_secs(30),
};

/// The answer of a call, which is at most one frame's of `/sync`. A call may
/// be long at work: nobody is told that its answer is lost while it may come.
const CALL: Bounds = Bounds {
    bytes: 512 * 1024,
    within: Duration::from_secs(10 * 60),
};

const FORM: &str = "application/x-www-form-urlencoded";
const JSON: &str = "application/json";
const IDEMPOTENCY_KEY: HeaderName = HeaderName::from_static("idempotency-key");
const CONFIRMATION: HeaderName = HeaderName::from_static("cyfr-confirmation");

/// What is sent over a socket that is there. Once it is dropped, whoever has
/// the other end sends what waits, and closes.
type Orders = mpsc::UnboundedSender<String>;

/// All there is of one home.
struct Reached {
    way: Arc<Way>,
    sockets: BTreeMap<Line, (Socket, Orders)>,
    posts: BTreeMap<Errand, AbortHandle>,
    /// The page that is read.
    looks: Option<AbortHandle>,
    /// The ticket that is redeemed.
    redeems: Option<AbortHandle>,
}

impl Drop for Reached {
    fn drop(&mut self) {
        let asks = self.looks.iter().chain(&self.redeems);
        for task in self.posts.values().chain(asks) {
            task.abort();
        }
    }
}

/// Has whatever speaks TLS in this process do so by the one library that the
/// homes have too, the updater among them. It is the first thing the program
/// does: whoever asks before has none, and does not connect.
///
/// # Panics
///
/// Where another was provided before.
pub fn provide() {
    let provided = rustls::crypto::aws_lc_rs::default_provider().install_default();
    assert!(provided.is_ok(), "nothing else provides one");
}

struct Shared {
    program: Arc<dyn Program>,
    runtime: Handle,
    trust: Arc<Trust>,
    /// What starts `cyfr-dial`.
    dial: Arc<dyn Starts>,
    /// The account service, where it may be gone to at all.
    account: Option<Arc<Service>>,
    /// By the name that the host has each by.
    homes: Mutex<BTreeMap<String, Reached>>,
    /// Of each home that was gone to by its link, by the same. It outlasts what
    /// there is of the home, whose program may be there a moment longer.
    turns: Mutex<BTreeMap<String, Turn>>,
}

pub struct Network(Arc<Shared>);

impl Shared {
    /// Tells the host, on a thread that may wait: it may open a key to sign,
    /// and does what comes of it before it is done.
    async fn tell(&self, then: impl FnOnce(&mut Homes, Now) -> Vec<Act> + Send + 'static) {
        let program = self.program.clone();
        let tells = self
            .runtime
            .spawn_blocking(move || program.tell(Box::new(then)));
        let _ = tells.await;
    }

    /// What there is of a home at a place, which begins here.
    fn reached(&self, place: Place) -> Reached {
        let whose = Whose::of(&place.home, place.link());
        let to = (place, Some(whose));
        let way = Way::to(to, self.trust.clone(), self.runtime.clone());
        Reached {
            way: Arc::new(way),
            sockets: BTreeMap::new(),
            posts: BTreeMap::new(),
            looks: None,
            redeems: None,
        }
    }

    /// Does something with what there is of a home. None for one that nobody
    /// goes to, or that no way is said to.
    fn there<T>(&self, home: &Home, then: impl FnOnce(&mut Reached) -> T) -> Option<T> {
        held(&self.homes).get_mut(home.as_str()).map(then)
    }
}

/// Has a socket carry what is said either way until either end is done with
/// it, and tells the host.
async fn carries(
    shared: Arc<Shared>,
    way: Arc<Way>,
    (home, socket): (Home, Socket),
    mut orders: mpsc::UnboundedReceiver<String>,
) {
    let tells_over = |why: Option<Closed>| {
        let (shared, home) = (shared.clone(), home.clone());
        async move {
            let tells =
                move |homes: &mut Homes, now| homes.closed(&home, socket, why.as_ref(), now);
            shared.tell(tells).await;
        }
    };
    let opened = tokio::select! {
        opened = Open::over(&way, socket.line) => opened,
        // Nothing is said before it is open: it was given up.
        _ = orders.recv() => return,
    };
    let (mut open, met) = match opened {
        Ok(opened) => opened,
        Err(why) => {
            let Some(why) = why.told() else {
                return tells_over(None).await;
            };
            let tells = move |homes: &mut Homes, now| homes.unmet(&home, Some(socket), why, now);
            return shared.tell(tells).await;
        }
    };
    let is = home.clone();
    let tells = move |homes: &mut Homes, now| homes.opened(&is, socket, met, now);
    shared.tell(tells).await;
    loop {
        // Whatever is written is written here, where nothing breaks it off.
        let is_taken = tokio::select! {
            biased;
            order = orders.recv() => match order {
                Some(text) => open.says(&text).await,
                None => return open.leaves().await,
            },
            came = open.next() => match came {
                Came::Text(text) => {
                    let home = home.clone();
                    let tells = move |homes: &mut Homes, now| homes.text(&home, socket, &text, now);
                    shared.tell(tells).await;
                    Some(())
                }
                Came::Ping(ping) => open.pongs(&ping).await,
                Came::Quiet => open.pings().await,
                Came::Over(why) => return tells_over(why).await,
            },
        };
        if is_taken.is_none() {
            return tells_over(None).await;
        }
    }
}

/// What the page a home signs in at says of its people's directory.
async fn directory_of(way: &Way) -> Result<Result<Address, Unnamed>, Unmet> {
    let request = way.request(Method::GET, login::PATH, As::Nobody);
    let request = request.ok_or(Unmet::Silent)?;
    let answer = way.asks(request, PAGE).await?;
    match answer.status {
        StatusCode::OK => {
            let page = std::str::from_utf8(&answer.body).map_err(|_| Unnamed::Missing);
            Ok(page.and_then(login::read))
        }
        status if way.says_nothing(status, &answer.body) => Err(Unmet::Silent),
        // Somebody is there, and it is no home.
        _ => Ok(Err(Unnamed::Missing)),
    }
}

/// What became of a provider's code by what its home answered. A home that refused it
/// says why: without that, and where it says that it does not know, it may have taken
/// it.
fn handed(answer: Option<http::Answer>) -> Handed {
    let Some(answer) = answer else {
        return Handed::Unknown;
    };
    if answer.status == StatusCode::OK {
        return Handed::Taken;
    }
    let said = json::read(&answer.body).ok();
    let says = |name: &str| said.as_ref()?.get(name)?.as_text();
    match (says("class"), says("reason")) {
        (Some(class), Some(_)) if class != "uncertain" => Handed::Refused,
        _ => Handed::Unknown,
    }
}

/// Redeems a ticket for the session it is of, which `way` keeps.
async fn redeems(way: &Way, ticket: &str) -> bool {
    let [_, field] = COMPLETE_FORM;
    let form = (FORM, format!("{field}={ticket}"));
    let to = (COMPLETE_PATH, As::Page);
    let answer = way.posts(to, form, Vec::new(), WORD).await;
    answer.is_some_and(|it| it.status == StatusCode::OK && way.keeps(&it.headers))
}

/// Makes a call at the home's HTTP door. None where no answer of the home's
/// came: it may have been done.
async fn calls(way: &Way, post: Post) -> Option<Answer> {
    let target = format!("/api/v2/call/{}", post.op);
    let idem = post
        .idem
        .map(|it| (IDEMPOTENCY_KEY, it.as_str().to_owned()));
    let card = post.confirmation.map(|it| (CONFIRMATION, it.to_string()));
    let beside = idem.into_iter().chain(card).collect();
    let body = (JSON, post.args.as_str().to_owned());
    let answer = way
        .posts((&target, As::Session), body, beside, CALL)
        .await?;
    posted(answer.status == StatusCode::OK, &answer.body)
}

impl Network {
    /// `directory` is the one the app's account is of. What it carries runs on
    /// `runtime`, and `dial` opens private links.
    pub fn new(program: Arc<dyn Program>, directory: Address, runtime: Handle, dial: Dial) -> Self {
        let dial = Arc::new(dial);
        Self::by(Trust::of_the_system(), program, directory, runtime, dial)
    }

    fn by(
        trust: Trust,
        program: Arc<dyn Program>,
        directory: Address,
        runtime: Handle,
        dial: Arc<dyn Starts>,
    ) -> Self {
        let trust = Arc::new(trust);
        let account = Place::of(&directory.home(), false).map(|place| {
            let way = Way::to((place, None), trust.clone(), runtime.clone());
            Arc::new(Service { way, directory })
        });
        Self(Arc::new(Shared {
            program,
            runtime,
            trust,
            dial,
            account,
            homes: Mutex::default(),
            turns: Mutex::default(),
        }))
    }

    /// Asks the account service, as an account is made in the app.
    /// `Homes::answered_by_accounts` is told what came, by that `number`.
    pub fn asks_accounts(&self, number: u64, question: Question) {
        let shared = self.0.clone();
        self.0.runtime.spawn(async move {
            let came = match &shared.account {
                Some(service) => service.answers(question).await,
                None => registry::unasked(&question),
            };
            let tells = move |homes: &mut Homes, now| homes.answered_by_accounts(number, came, now);
            shared.tell(tells).await;
        });
    }

    /// Reads an account's log. `Homes::account_read` is told what came.
    pub fn read(&self, account: &Identifier) {
        let (shared, account) = (self.0.clone(), *account);
        self.0.runtime.spawn(async move {
            let came = match &shared.account {
                Some(service) => service.reads(&account).await,
                None => Directory::Unreachable,
            };
            let tells = move |homes: &mut Homes, now| homes.account_read(&account, &came, now);
            shared.tell(tells).await;
        });
    }

    /// Hands a provider's code to the home that asked for it, under its
    /// session. `Homes::handed_in` is told what became of it.
    pub fn hand_in(&self, code: Redeem) {
        let way = self.0.there(&code.home, |it| it.way.clone());
        let shared = self.0.clone();
        self.0.runtime.spawn(async move {
            let body = object([
                ("state", code.state.as_str().into()),
                ("code", code.code.expose_secret().as_str().into()),
            ]);
            let came = match way {
                Some(way) => {
                    let to = (CALLBACK_PATH, As::Session);
                    let body = (JSON, json::write(&body));
                    handed(way.posts(to, body, Vec::new(), WORD).await)
                }
                // Nothing goes to one that was left meanwhile.
                None => Handed::Refused,
            };
            let Redeem { home, state, .. } = code;
            let tells = move |homes: &mut Homes, now| homes.handed_in(&home, &state, came, now);
            shared.tell(tells).await;
        });
    }
}

impl Transport for Network {
    fn leads(&self, number: u64, link: &PlainLink, key: &TunnelKey) {
        let (shared, link, key) = (self.0.clone(), link.clone(), key.clone());
        self.0.runtime.spawn(async move {
            let came = link::leads(&*shared.dial, &link, &key).await;
            let tells = move |homes: &mut Homes, now| homes.led(number, came, now);
            shared.tell(tells).await;
        });
    }

    fn through(&self, home: &Home, by: &Route) {
        let mut homes = held(&self.0.homes);
        if homes
            .get(home.as_str())
            .is_some_and(|it| it.way.place.is_by(by))
        {
            return;
        }
        let place = match by {
            Route::Address { home, is_told } => Place::of(home, *is_told),
            Route::Link(link) => {
                let (starts, runtime) = (self.0.dial.clone(), self.0.runtime.clone());
                let mut turns = held(&self.0.turns);
                let turn = turns.entry(home.as_str().to_owned()).or_default().clone();
                let at = by.home();
                let dialer = Dialer::to(&at, link.clone(), starts, turn, runtime);
                dialer.and_then(|it| Place::through(&at, it))
            }
        };
        // What there was goes, whatever comes in its place.
        homes.remove(home.as_str());
        if let Some(place) = place {
            homes.insert(home.as_str().to_owned(), self.0.reached(place));
        }
    }

    fn knows(&self, home: &Home, key: &HomeKey) {
        self.0.there(home, |reached| reached.way.knows(*key));
    }

    fn look(&self, home: &Home) {
        let (shared, at) = (self.0.clone(), home.clone());
        let begun = self.0.there(home, |reached| {
            let way = reached.way.clone();
            let looks = self.0.runtime.spawn(async move {
                let page = directory_of(&way).await;
                let tells = move |homes: &mut Homes, now| match page {
                    Ok(page) => homes.looked(&at, Some(page), now),
                    Err(why) => match why.told() {
                        Some(why) => homes.unmet(&at, None, why, now),
                        None => homes.looked(&at, None, now),
                    },
                };
                shared.tell(tells).await;
            });
            if let Some(before) = reached.looks.replace(looks.abort_handle()) {
                before.abort();
            }
        });
        if begun.is_none() {
            let (shared, at) = (self.0.clone(), home.clone());
            self.0.runtime.spawn(async move {
                let tells = move |homes: &mut Homes, now| homes.looked(&at, None, now);
                shared.tell(tells).await;
            });
        }
    }

    fn dial(&self, home: &Home, socket: Socket) {
        let begun = self.0.there(home, |reached| {
            let (orders, taken) = mpsc::unbounded_channel();
            reached.sockets.insert(socket.line, (socket, orders));
            let way = reached.way.clone();
            way.begins_anew();
            let carries = carries(self.0.clone(), way, (home.clone(), socket), taken);
            self.0.runtime.spawn(carries);
        });
        // No way leads there, and nobody waits to hear that.
        if begun.is_none() {
            let (shared, at) = (self.0.clone(), home.clone());
            self.0.runtime.spawn(async move {
                let tells = move |homes: &mut Homes, now| homes.closed(&at, socket, None, now);
                shared.tell(tells).await;
            });
        }
    }

    fn send(&self, home: &Home, socket: Socket, text: &str) {
        self.0.there(home, |reached| {
            if let Some((of, orders)) = reached.sockets.get(&socket.line)
                && *of == socket
            {
                // One that is over has told so, or is about to.
                let _ = orders.send(text.to_owned());
            }
        });
    }

    fn close(&self, home: &Home, socket: Socket) {
        self.0.there(home, |reached| {
            let is_its = reached.sockets.get(&socket.line);
            if is_its.is_some_and(|(of, _)| *of == socket) {
                reached.sockets.remove(&socket.line);
            }
        });
    }

    fn redeem(&self, home: &Home, number: u64, ticket: &str) {
        let (shared, at, ticket) = (self.0.clone(), home.clone(), ticket.to_owned());
        self.0.there(home, |reached| {
            let way = reached.way.clone();
            let redeems = self.0.runtime.spawn(async move {
                let came = redeems(&way, &ticket).await;
                let tells = move |homes: &mut Homes, now| homes.redeemed(&at, number, came, now);
                shared.tell(tells).await;
            });
            if let Some(before) = reached.redeems.replace(redeems.abort_handle()) {
                before.abort();
            }
        });
    }

    fn post(&self, home: &Home, post: &Post) {
        let (shared, at, errand) = (self.0.clone(), home.clone(), post.errand);
        let post = post.clone();
        self.0.there(home, |reached| {
            let way = reached.way.clone();
            let calls = self.0.runtime.spawn(async move {
                let came = calls(&way, post).await;
                shared.there(&at, |reached| reached.posts.remove(&errand));
                let tells = move |homes: &mut Homes, now| homes.posted(&at, errand, came, now);
                shared.tell(tells).await;
            });
            reached.posts.insert(errand, calls.abort_handle());
        });
    }

    fn abort(&self, home: &Home, errand: Errand) {
        let post = self.0.there(home, |reached| reached.posts.remove(&errand));
        if let Some(post) = post.flatten() {
            post.abort();
        }
    }

    fn leave(&self, home: &Home) {
        held(&self.0.homes).remove(home.as_str());
    }
}

#[cfg(test)]
mod tests;
