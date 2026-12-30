// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The runtime of a Locus at the other end of a home's stream, in the test's
//! own process. It takes a hello as the shipped one does, from the homes it
//! has, and holds each to the credit it gave.

use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use prima::HomeId;
use prima::json::Members;
use prima::locus::envelope;
use prima::locus::host_api::{CallFields, CallRefusal, Standing};
use prima::locus::stream::{Control, End, Frame, Refused, Unwelcome, Welcome};
use prima::mac::Unverified;
use prima::task::BoxFuture;
use sanctum::testing::recipient::Locus as Signs;
use tokio::io::{AsyncWriteExt, DuplexStream};
use tokio::net::TcpStream;
use tokio::sync::watch;
use tokio::task::AbortHandle;

use super::homes::{Homes, Unheard};
use super::worker::{BOOT, SERVICE};
use crate::Opus;
use crate::locus::stream::{self, Asked, Line};
use crate::locus::{LocusClient, host, now_ms, random};
use crate::ports::{DialedLocus, LocusDial, LocusRole, NoLocus, RoleBytes};
use crate::testkit::Spawns;

/// How much of what one end says is on its way at once.
const ON_ITS_WAY: usize = 1 << 20;

#[expect(
    clippy::disallowed_methods,
    reason = "a test starts work of its own, under no home's scope"
)]
fn spawn(work: impl Future<Output = ()> + Send + 'static) -> AbortHandle {
    tokio::spawn(work).abort_handle()
}

/// Both ends of one stream, which is over once this is let go of.
pub(crate) struct Pair {
    pub(crate) home: Line,
    pub(crate) locus: Line,
    ends: [AbortHandle; 2],
}

impl Drop for Pair {
    fn drop(&mut self) {
        self.ends.iter().for_each(AbortHandle::abort);
    }
}

impl Pair {
    /// One whose ends answer each other so.
    pub(crate) fn new(
        home: impl Fn(Asked) + Send + Sync + 'static,
        locus: impl Fn(Asked) + Send + Sync + 'static,
    ) -> Self {
        let (here, there) = tokio::io::duplex(ON_ITS_WAY);
        let carries = |own, at: DuplexStream, answers: Box<dyn Fn(Asked) + Send + Sync>| {
            let line = Line::new(own);
            let carried = line.clone();
            let (from, to) = tokio::io::split(at);
            let ends = spawn(async move {
                let _ = carried.carries(from, to, answers).await;
            });
            (line, ends)
        };
        let (home, one) = carries(End::Home, here, Box::new(home));
        let (locus, other) = carries(End::Locus, there, Box::new(locus));
        Self {
            home,
            locus,
            ends: [one, other],
        }
    }

    /// One at whose home's end `opus` answers: its own Locus's, or that of the
    /// one node it has a place on.
    pub(crate) fn of(opus: &Arc<Opus>) -> Self {
        let opus = opus.clone();
        let has_runs = |locus: &Arc<LocusClient>| locus.has_runs();
        Self::new(
            move |asked| {
                // A call comes from the Locus whose keys it is signed with. What
                // is said under none comes from the first there is.
                let mut loci = opus.loci.all().into_iter().filter(has_runs);
                let header = asked.open.header.as_deref();
                let signed = |it: &Arc<LocusClient>| header.is_none_or(|by| has_signed(it, by));
                let locus = loci.find(signed);
                let locus = locus.unwrap_or_else(|| opus.locus.clone());
                drop(spawn(host::answers(opus.clone(), locus, asked)));
            },
            drop,
        )
    }
}

/// Whether `header` is of a call that is signed with what `locus` and the home
/// share.
fn has_signed(locus: &LocusClient, header: &str) -> bool {
    let Ok(endpoint) = locus.endpoint() else {
        return false;
    };
    let nobodys = Standing {
        generation: 0,
        member: "",
    };
    let keys_of = |attempt: &_| endpoint.root.attempt_keys(attempt);
    let verified = CallFields::verify(header, now_ms(), nobodys, keys_of);
    let bad_mac = CallRefusal::Header(Unverified::BadMac);
    verified.map(drop) != Err(bad_mac)
}

/// What a home asks its Locus's runtime.
pub struct Question {
    /// Whose stream it came over.
    pub home: HomeId,
    pub op: String,
    /// The arguments, and none of the one operation that has no such body.
    pub args: Members,
    pub body: Vec<u8>,
}

/// What a test's runtime answers: at a status, or nothing at all.
pub type Told = Option<(u16, String)>;

type Answers = Arc<dyn Fn(Question) -> BoxFuture<'static, Told> + Send + Sync>;

#[derive(Default)]
struct State {
    /// Whether a dial finds nobody.
    is_down: bool,
    /// What it says of the next hello, if it takes none.
    refuses: Option<Unwelcome>,
    boot: String,
    attempts: Vec<String>,
    /// The end of each stream that is not over.
    streams: Vec<AbortHandle>,
    /// Each thing that came of a dial, as the home was told of it.
    came_to: Vec<Result<(), NoLocus>>,
}

/// A runtime that a home dials. Clones are the same one.
#[derive(Clone)]
pub struct Runtime {
    homes: Homes,
    state: Arc<Mutex<State>>,
    /// How many hellos it welcomed.
    welcomed: watch::Sender<usize>,
    /// How many dials wait, and whether any is to.
    waiting: watch::Sender<(usize, bool)>,
    answers: Answers,
}

impl Runtime {
    pub fn new<F>(answers: impl Fn(Question) -> F + Send + Sync + 'static) -> Self
    where
        F: Future<Output = Told> + Send + 'static,
    {
        Self::of(Homes::default(), answers)
    }

    /// One that has these homes.
    pub fn of<F>(homes: Homes, answers: impl Fn(Question) -> F + Send + Sync + 'static) -> Self
    where
        F: Future<Output = Told> + Send + 'static,
    {
        Self {
            homes,
            state: Arc::new(Mutex::new(State {
                boot: BOOT.to_owned(),
                ..State::default()
            })),
            welcomed: watch::Sender::new(0),
            waiting: watch::Sender::default(),
            answers: Arc::new(move |asked| Box::pin(answers(asked))),
        }
    }

    /// One that nobody reaches.
    pub fn nowhere() -> Self {
        let nowhere = Self::new(|_| async { None });
        nowhere.goes_down();
        nowhere
    }

    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Every stream to it is over, and no dial finds it.
    pub fn goes_down(&self) {
        self.state().is_down = true;
        self.hangs_up();
    }

    /// Dials find it, which had this start and these attempts by then.
    pub fn comes_up(&self, boot: &str, attempts: &[String]) {
        let mut state = self.state();
        (state.is_down, state.refuses) = (false, None);
        (state.boot, state.attempts) = (boot.to_owned(), attempts.to_vec());
    }

    /// Every dial from now on waits until `lets_dials_go`.
    pub fn holds_dials(&self) {
        self.waiting.send_modify(|(_, holds)| *holds = true);
    }

    pub fn lets_dials_go(&self) {
        self.waiting.send_modify(|(_, holds)| *holds = false);
    }

    /// Ready once a dial waits.
    pub async fn is_dialed(&self) {
        let mut waiting = self.waiting.subscribe();
        let _ = waiting.wait_for(|(waiting, _)| *waiting > 0).await;
    }

    /// Every stream to it is over, and no hello is taken, for this.
    pub fn refuses(&self, why: Unwelcome) {
        self.state().refuses = Some(why);
        self.hangs_up();
    }

    /// Every stream to it is over.
    pub fn hangs_up(&self) {
        let streams = std::mem::take(&mut self.state().streams);
        streams.iter().for_each(AbortHandle::abort);
    }

    /// Everything that came of a dial since the test last looked.
    pub fn came_to(&self) -> Vec<Result<(), NoLocus>> {
        std::mem::take(&mut self.state().came_to)
    }

    /// How many hellos it welcomed so far.
    pub fn welcomed(&self) -> usize {
        *self.welcomed.borrow()
    }

    /// Ready once it welcomed `count` of them.
    pub async fn has_welcomed(&self, count: usize) {
        let mut welcomed = self.welcomed.subscribe();
        // It has the sender itself.
        let _ = welcomed.wait_for(|welcomed| *welcomed >= count).await;
    }

    /// Takes the hello that comes over `at`, and answers what the home asks.
    async fn serves(self, at: DuplexStream, exporter: [u8; 32]) -> Option<()> {
        let (mut from, mut to) = tokio::io::split(at);
        let hello = stream::read(&mut from).await.ok()?;
        let Frame::Control {
            says: Control::Hello(hello),
            exchange: 0,
        } = hello
        else {
            return None;
        };
        let known = match self.homes.known(hello.home) {
            // Of one it cannot speak for it says nothing.
            Err(Unheard::Unsaid) => return None,
            known => known.map_err(|_| Unwelcome::UnknownHome),
        };
        let taken = known.and_then(|known| {
            let worker = known.root().worker_key(SERVICE).ok();
            let is_its = worker.is_some_and(|worker| hello.is_of(&worker, &exporter));
            is_its.then_some(known).ok_or(Unwelcome::BadMac)
        });
        let says = {
            let state = self.state();
            match state.refuses.or(taken.err()) {
                Some(why) => Control::Refused(Refused { why }),
                None => Control::Welcome(Welcome {
                    service: SERVICE.to_owned(),
                    boot: state.boot.clone(),
                    attempts: state.attempts.clone(),
                }),
            }
        };
        let is_welcome = matches!(says, Control::Welcome(_));
        let says = Frame::Control { exchange: 0, says };
        to.write_all(&says.write().ok()?).await.ok()?;
        to.flush().await.ok()?;
        if is_welcome && let Ok(known) = taken {
            self.welcomed.send_modify(|count| *count += 1);
            let (home, answers) = (hello.home, self.answers);
            let asked = move |asked| drop(spawn(answered(home, answers.clone(), asked)));
            let line = Line::new(End::Locus);
            // It goes on for as long as the home is known by what it said.
            tokio::select! {
                _ = line.carries(from, to, asked) => {}
                () = self.homes.until_not(home, known) => {}
            }
        }
        None
    }
}

/// Answers one thing that `home` asks.
async fn answered(home: HomeId, answers: Answers, asked: Asked) {
    let Asked { open, mut exchange } = asked;
    assert_eq!(open.header, None, "a home signs nothing it asks");
    let Some(body) = exchange.whole(usize::MAX).await else {
        return;
    };
    let args = envelope::read_request(&body).map(|(op, args)| {
        assert_eq!(op, open.op, "a body is of what it is asked as");
        args
    });
    let question = Question {
        home,
        op: open.op,
        args: args.unwrap_or_default(),
        body,
    };
    if let Some((status, answer)) = answers(question).await {
        exchange.answers(status, Some(answer.len()));
        let _ = exchange.sends(answer.into_bytes()).await;
    }
}

impl LocusDial for Runtime {
    fn dial(&self) -> BoxFuture<'_, Result<DialedLocus, NoLocus>> {
        Box::pin(async {
            let exporter = random().map_err(|_| NoLocus::Unreached("no entropy".to_owned()))?;
            self.waiting.send_modify(|(waiting, _)| *waiting += 1);
            let _ = self.waiting.subscribe().wait_for(|(_, holds)| !holds).await;
            self.waiting.send_modify(|(waiting, _)| *waiting -= 1);
            let (here, there) = tokio::io::duplex(ON_ITS_WAY);
            let mut state = self.state();
            if state.is_down {
                return Err(NoLocus::Unreached("nobody is there".to_owned()));
            }
            let serves = self.clone().serves(there, exporter);
            state.streams.push(spawn(async move {
                let _ = serves.await;
            }));
            drop(state);
            let (from, to) = tokio::io::split(here);
            Ok(DialedLocus {
                from: Box::new(from),
                to: Box::new(to),
                exporter,
            })
        })
    }

    /// A role that a test plays listens on this machine alone, and proves nothing.
    fn reaches<'a>(
        &'a self,
        _role: LocusRole,
        at: &'a str,
    ) -> BoxFuture<'a, Result<RoleBytes, NoLocus>> {
        Box::pin(async move {
            let stream = TcpStream::connect(at).await;
            let stream = stream.map_err(|why| NoLocus::Unreached(why.to_string()))?;
            Ok(Box::new(stream) as RoleBytes)
        })
    }

    fn vouches(&self, name: &str, statement: &str, signature: &[u8]) -> bool {
        let signed = prima::b64::decode_url(&Signs::new(1).signs(statement));
        name == Signs::NAME && signed.as_deref() == Some(signature)
    }

    fn comes_to(&self, told: Result<(), &NoLocus>) {
        self.state().came_to.push(told.map_err(NoLocus::clone));
    }
}

/// Keeps `opus` on its Locus, as its home would.
pub(crate) fn keeps(opus: &Opus) {
    let opus = Arc::new(opus.clone());
    let (locus, for_good) = (opus.locus.clone(), prima::task::Token::default());
    let work = opus.keeps_on_locus(locus, for_good, Arc::new(Spawns));
    spawn(async move { drop(work(prima::task::Token::default()).await) });
}
