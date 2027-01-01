// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What each host call of an open attempt is answered.
//!
//! A call is its attempt's only while the run has not ended, the attempt is
//! the one open, its runner is the one that attached, and whoever the run
//! answers to may still act: each is found so in the transaction of the
//! writer the call is answered in. What a manifest does not declare is
//! refused without asking anyone, and a guarded call that no standing
//! answer covers waits at a card of Sanctum's.
//!
//! A file here has the calls of one kind: `life` an attempt from its claim
//! to its close, `egress` where it sends requests, `secrets` what of a
//! credential it is shown, `questions` what it asks its person, `children`
//! the runs it starts, `tools` the operations it calls, `storage` the files
//! it reaches, and `events` what it says. `aloud` is what it says where
//! others read, and `shown` what the teller looks at before a card shows it.

mod aloud;
mod children;
mod egress;
mod events;
mod life;
mod questions;
mod secrets;
mod shown;
pub(crate) mod storage;
pub(crate) mod tools;

use std::convert::Infallible;
use std::sync::Arc;
use std::time::Duration;

use arca::{
    AthanorGrant, AthanorRead, AthanorTx, HomeTx, Lane, ScopedRead, ScopedTx, StoreError, Tx as _,
    WriteTx,
};
use compendium::{Compendium, Moved, Need, Runnable};
use prima::digest::Digest;
use prima::json::{Value, object};
use prima::locus::envelope::Retry;
use prima::locus::host_api::{CallFields, Callback, Pin};
use prima::{Actor, CardId, Class, Generation, PersonId, Reason, Refusal, RunId, ScopeId};
use sanctum::cards::{Allowed, Checked, Fact, Line, LineKind};
use sanctum::{Execution, Reader, SHARE_USED_UP, Sanctum, UNANSWERED, asking};

use crate::core::run::Event;
use crate::core::{self, Asked, Standing};
use crate::locus::host::{Answer, Call, Presenter};
use crate::locus::{LocusClient, read_attempt_id};
use crate::places::{BUSY, CALL_WAITS, Place, Use};
use crate::ports::RunReaders;
use crate::runs::{
    Answered, EXPIRED, Ending, RUN_EVENTS, RunEnd, UncertainPost, settle, settle_anywhere,
    undecided,
};
use crate::tables::OpusTables;
use crate::{Opus, rows};
use compendium::described;

use shown::{Guard, Looked, Unasked};

pub use aloud::{Aloud, Spoken};
pub(crate) use events::{MAX_EVENTS, Unsaid};
pub(crate) use life::deliverable;

/// How long a call may take to be decided: what the keeper waits for its
/// answer (`host_api.json`'s `timeouts_ms`).
const CALL_WITHIN: Duration = Duration::from_secs(30);

/// The attempt is no longer the one open, or is another runner's.
const LOST: &str = "lost";
/// The run ended, and nothing more is asked of it.
const ENDED: &str = "ended";

const UNANSWERED_FOR: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("authority_ended"),
    "The person who started this is no longer allowed to run it.",
);

/// Why a call's attempt is not its own.
enum Gone {
    /// It is not the one open, is another runner's, or nobody answers for
    /// its run any more.
    Lost,
    /// The run ended.
    Ended,
    /// The home could not say.
    Failed(Refusal),
}

impl From<StoreError> for Gone {
    fn from(why: StoreError) -> Self {
        Self::Failed(why.into())
    }
}

impl From<Refusal> for Gone {
    fn from(why: Refusal) -> Self {
        Self::Failed(why)
    }
}

/// Why a call goes no further in its transaction: it has its answer, which
/// is given once the transaction has committed, or the home could not
/// decide it, and nothing the transaction did is kept. Nor is anything kept
/// where it was decided, and what it was then to do in the same transaction
/// was refused (`Undone`). One that may ask a guarded call can come to what
/// the teller is to look at first (`shown`), and no other can.
enum Halt<S = Infallible> {
    Answered(Answer),
    Failed(Refusal),
    Undone(Refusal),
    Shows(S),
}

impl<S> From<Gone> for Halt<S> {
    fn from(gone: Gone) -> Self {
        match gone {
            Gone::Lost => Self::Answered(Answer::refused(LOST)),
            Gone::Ended => Self::Answered(Answer::refused(ENDED)),
            Gone::Failed(why) => Self::Failed(why),
        }
    }
}

impl<S> From<StoreError> for Halt<S> {
    fn from(why: StoreError) -> Self {
        Self::Failed(why.into())
    }
}

impl<S> From<Refusal> for Halt<S> {
    fn from(why: Refusal) -> Self {
        Self::Failed(why)
    }
}

type Step<T> = Result<T, Halt>;

fn answered<T, S>(answer: Answer) -> Result<T, Halt<S>> {
    Err(Halt::Answered(answer))
}

/// The attempt a verified call is of, in the opening that answers it.
#[derive(Clone)]
struct Of {
    sanctum: Arc<Sanctum>,
    compendium: Arc<Compendium>,
    readers: Arc<dyn RunReaders>,
    /// Who called, and by which nonce, as its header said and its keys
    /// signed.
    call: Arc<CallFields>,
    /// The Locus whose runner called.
    locus: Arc<LocusClient>,
    scope: ScopeId,
    run: RunId,
    fence: Generation,
}

/// An attempt found live in one transaction of the writer, with the rows
/// its run may reach there.
struct Live<'t, 'x> {
    home: HomeTx<'t, 'x, OpusTables>,
    /// The leave to enter the athanor of whoever the run answers to, for
    /// this attempt alone, and its rows.
    grant: AthanorGrant<'x>,
    rows: AthanorTx<'t, 'x>,
    attempt: rows::Live,
    /// What it runs, at its version, and whom it is counted with.
    run: rows::Run,
    /// Whether it was shown a credential, or is about to be.
    holder: bool,
}

impl Live<'_, '_> {
    /// What the run was admitted with.
    fn runnable(&self, of: &Of) -> Result<Runnable, Refusal> {
        self.run.runnable(&of.compendium.entries(), &self.rows)
    }

    /// Which case its function `returned`, as the version that ran declares
    /// what it returns. None of one that declares no `result`, nor where that
    /// version is there no more: its run ends all the same.
    fn case_of(&self, of: &Of, returned: &Value) -> Result<Option<Answered>, Refusal> {
        match self.runnable(of) {
            Ok(_) => {}
            Err(why) if undecided(&why) => return Err(why),
            Err(_) => return Ok(None),
        }
        let entries = of.compendium.entries();
        let functions = entries.inspect(&self.rows, &self.run.entry)?.functions;
        let function = functions.as_ref();
        let function = function.and_then(|all| described(all, &self.run.function));
        let returns = function.and_then(|function| function.get("result"));
        Ok(returns.and_then(|returns| Answered::of(returned, returns)))
    }
}

impl Of {
    /// The attempt, in a transaction of the opening the call named, while
    /// it is live, its runner's, and answered for. One that only claims
    /// the attempt has not attached yet.
    ///
    /// The transaction is the proof that this process still holds the home:
    /// a call that comes after it is lost reaches no row. In it the attempt
    /// is the one its row says is open and held in time, and Sanctum finds
    /// the run's person, and the standing that started it, still entitled
    /// to their athanor for this very attempt. No session is asked: a
    /// browser that signed out ends nothing it began. A run nobody answers
    /// for any more, or that nobody holds, is ended here, which the
    /// transaction commits with the call's answer.
    fn live<'t, 'x>(&self, tx: &'t WriteTx<'x>, claiming: bool) -> Result<Live<'t, 'x>, Gone> {
        let store = self.sanctum.store();
        let named = store.activation().to_string() == self.call.member
            && store.generation().get() == self.call.attempt.generation;
        if !named {
            return Err(Gone::Lost);
        }
        let home = tx.home::<OpusTables>();
        let Some(attempt) = rows::live(&home, self.run)? else {
            return Err(Gone::Lost);
        };
        if attempt.ended {
            return Err(Gone::Ended);
        }
        let held = match &attempt.runner {
            None => claiming,
            Some(runner) => *runner == self.call.runner,
        };
        if attempt.generation != self.fence || attempt.opening != self.call.member || !held {
            return Err(Gone::Lost);
        }
        if attempt.lapsed(tx.now().0) {
            self.ends(tx, &RunEnd::Failed(EXPIRED))?;
            return Err(Gone::Ended);
        }
        let claim = Execution::Run {
            run: self.run,
            attempt: self.fence,
        };
        let entered = self
            .sanctum
            .enter_execution(tx, attempt.person, claim, attempt.standing);
        let grant = match entered {
            Ok(grant) => grant,
            // The home could not say, which ends nothing.
            Err(why) if undecided(&why) => return Err(Gone::Failed(why)),
            Err(_) => {
                self.ends(tx, &RunEnd::Failed(UNANSWERED_FOR))?;
                return Err(Gone::Lost);
            }
        };
        let rows = tx.athanor(&grant);
        let run = rows::run(&rows, self.run)?;
        let Some(run) = run.filter(|_| rows.scope() == self.scope) else {
            return Err(Gone::Lost);
        };
        let event = if claiming { Event::Attach } else { Event::Call };
        let stands = rows::attempt(&rows, self.run, self.fence)?;
        let Some(next) = stands.state.step(event) else {
            return Err(Gone::Lost);
        };
        if next != stands.state {
            rows::set_attempt(&rows, self.run, self.fence, next)?;
        }
        Ok(Live {
            home,
            grant,
            rows,
            attempt,
            run,
            holder: stands.holds_credential,
        })
    }

    /// Its run, as whoever decides a question of it in `tx` is asked.
    fn asker<'a, 't, 'x>(
        &'a self,
        tx: &WriteTx<'x>,
        live: &'a Live<'t, 'x>,
        runnable: &'a Runnable,
        looked: &'a Looked,
    ) -> Result<Asker<'a, 't, 'x>, Refusal> {
        let (rows, ends) = (tx.read_athanor(&live.grant), live.attempt.deadline);
        Ok(Asker {
            sanctum: &self.sanctum,
            rows: &live.rows,
            run: &live.run,
            person: live.attempt.person,
            fence: self.fence,
            until: asked_until(&*self.readers, &rows, &live.run, ends)?,
            runnable,
            holder: live.holder,
            looked,
        })
    }

    /// Ends the run, and owes its worker service the word.
    fn ends(&self, tx: &WriteTx<'_>, end: &RunEnd) -> Result<(), Refusal> {
        settle_anywhere(&self.sanctum, tx, self.run, end, Ending::HERE).map(drop)
    }

    /// Who reads what is disclosed to it, and is masked for as long as it
    /// says anything.
    fn reader(&self) -> Reader {
        Reader::Attempt {
            run: self.run,
            attempt: self.fence,
        }
    }

    /// The call itself, for what of it nobody may know: its operation and
    /// the nonce its header carried, which its runner names it by too.
    fn post(&self, callback: Callback) -> UncertainPost {
        UncertainPost {
            op: callback.name().to_owned(),
            key: self.call.nonce.clone(),
        }
    }
}

/// The provider whose credential a manifest's `need` is for, as its type
/// names it (`api_key:github.com`), or the need's own name where it names
/// none.
fn provider(need: &Need) -> &str {
    need.kind
        .split_once(':')
        .map_or(need.name.as_str(), |(_, provider)| provider)
}

/// One guarded call: the number and the digest it is asked under, what it
/// is about to do, and what is shown of it.
struct Guarded {
    ask_no: u64,
    /// Of everything the call names but its number.
    digest: Digest,
    kind: LineKind,
    facts: Vec<Fact>,
    /// What of `kind` and `facts` its guest wrote in another spelling.
    written: Vec<String>,
    /// The default its person changed that has it go where it goes, of a
    /// credential's.
    moved: Option<Moved>,
    /// The revision of what it would do away with or write over, where an
    /// answer is of that alone. With something else there by then it is
    /// another question, under the same number of its run.
    stands: Option<u64>,
}

/// What a guarded call comes to the first time it is decided.
enum Verdict {
    Allowed(Allowed),
    /// It waits at this card. Of a run nobody watches the card is left for
    /// its person, and the run has ended.
    Asked(CardId),
    Refused(Refusal),
}

/// The name a refusal by a guarded call's number carries.
fn by_number(error: &'static str, ask_no: u64) -> Answer {
    Answer::refused(error).with("ask_no", ask_no.into())
}

/// What a number that needs no new decision is answered, or the pin it
/// already holds.
fn standing_answer(standing: &Standing, ask_no: u64) -> Option<Answer> {
    Some(match standing {
        // Whoever waits for the answer is told there that nobody gave one.
        Standing::Waiting | Standing::Unanswered => by_number("asked", ask_no),
        Standing::Denied => by_number("line_denied", ask_no),
        Standing::Spent => by_number("spent", ask_no),
        Standing::Mismatch => by_number("call_mismatch", ask_no),
        Standing::Decide | Standing::Allowed(_) => return None,
    })
}

/// By when an answer to what `run` asks comes too late, though its person had
/// their time: it is over at its `deadline`, however long it waited for answers,
/// and with the turn it is of, if that is sooner. None of one that nobody
/// watches: its card is left for its person, and outlasts it.
pub(crate) fn asked_until(
    readers: &dyn RunReaders,
    rows: &AthanorRead<'_, '_>,
    run: &rows::Run,
    deadline: Option<u64>,
) -> Result<Option<u64>, Refusal> {
    if !run.origin.is_watched() {
        return Ok(None);
    }
    let turn = run.thread.map(|thread| readers.waits_until(rows, thread));
    Ok(deadline
        .into_iter()
        .chain(turn.transpose()?.flatten())
        .min())
}

/// A run that asks, in the transaction its question is decided in.
struct Asker<'a, 't, 'x> {
    sanctum: &'a Sanctum,
    rows: &'a AthanorTx<'t, 'x>,
    run: &'a rows::Run,
    person: PersonId,
    fence: Generation,
    /// By when an answer comes too late for it (`asked_until`).
    until: Option<u64>,
    runnable: &'a Runnable,
    /// Whether its attempt was shown a credential, and what the teller has
    /// looked at for it.
    holder: bool,
    looked: &'a Looked,
}

/// Asks Sanctum about one guarded call and writes down what its number has
/// come to. What a card would show of an attempt that holds a credential is
/// what the teller has looked at, or Sanctum is not asked. A run that nobody
/// is there to answer for ends here: a card waits for its person from the very
/// transaction that ends it, or did before, and whatever began the tree it is of
/// ends with it, since nothing of it goes on without the answer.
fn asks(tx: &WriteTx<'_>, by: &Asker<'_, '_, '_>, guarded: Guarded) -> Result<Verdict, Unasked> {
    let Guarded {
        ask_no,
        digest,
        kind,
        facts,
        written,
        stands,
        moved: _,
    } = guarded;
    let shown = || shown::text(&kind, &facts, &written);
    by.looked.holds(by.holder, shown)?;
    let (rows, run, cards) = (by.rows, by.run, by.sanctum.cards());
    let asker = Actor::Run {
        id: run.id,
        principal: by.person,
    };
    let (number, question) = match stands {
        None => (ask_no, digest),
        Some(stands) => {
            let question = Digest::of(format!("{digest}\n{ask_no}\n{stands}").as_bytes());
            let is_used_up = |it| cards.is_used_up(tx, asker, by.fence, it);
            (asking::number(question, is_used_up)?, question)
        }
    };
    let line = Line {
        by: asker,
        fence: by.fence,
        number,
        code: by.runnable.code,
        entry: Some(by.runnable.entry.clone()),
        digest: question,
        kind,
        facts,
        until: by.until,
    };
    let checked = if run.origin.is_watched() {
        cards.check(tx, line)
    } else {
        cards.check_unwatched(tx, line)
    };
    let (state, verdict) = match checked? {
        Checked::Allowed(allowed) => (Asked::Allowed(None), Verdict::Allowed(allowed)),
        Checked::Asked(card) => (Asked::Open(card), Verdict::Asked(card)),
        // Nobody said no to it, so nothing is written down: whoever asks
        // under the number again is decided anew.
        Checked::Refused(why) if why.reason == SHARE_USED_UP => return Ok(Verdict::Refused(why)),
        Checked::Refused(why) if why.reason == UNANSWERED => {
            (Asked::Unanswered, Verdict::Refused(why))
        }
        Checked::Refused(why) => (Asked::Denied, Verdict::Refused(why)),
    };
    rows::decide(rows, run.id, ask_no, &core::Line { digest, state })?;
    if let Verdict::Asked(card) = verdict {
        let told = rows::Told::State("parked", Some(card));
        rows::tell(rows, run.id, &told)?;
        if !run.origin.is_watched() {
            settle(rows, run.id, &RunEnd::Lapsed, Ending::HERE)?;
            settle(rows, run.root, &RunEnd::Lapsed, Ending::HERE)?;
        }
    }
    rows.signal(RUN_EVENTS);
    Ok(verdict)
}

/// The permission of a guarded call, if it was given one now, and the pin
/// its number already holds. A number that needs no decision is answered as
/// it stands.
fn decide<'x>(
    tx: &WriteTx<'x>,
    of: &Of,
    live: &Live<'_, 'x>,
    runnable: &Runnable,
    looked: &Looked,
    guarded: Guarded,
) -> Guard<(Option<Allowed>, Option<Pin>)> {
    let ask_no = guarded.ask_no;
    let line = rows::line(&live.rows, of.run, ask_no)?;
    let standing = core::standing(line.as_ref(), guarded.digest);
    if let Some(answer) = standing_answer(&standing, ask_no) {
        return answered(answer);
    }
    if let Standing::Allowed(pin) = standing {
        return Ok((None, pin));
    }
    let moved = guarded.moved.clone();
    let credential = matches!(
        guarded.kind,
        LineKind::Credential { .. } | LineKind::Secret { .. }
    );
    match asks(tx, &of.asker(tx, live, runnable, looked)?, guarded)? {
        Verdict::Allowed(allowed) => Ok((Some(allowed), None)),
        Verdict::Asked(_) => answered(by_number("asked", ask_no)),
        Verdict::Refused(why) if why.reason == UNANSWERED => answered(by_number("asked", ask_no)),
        // Nobody said no: there is no credential to say it of.
        Verdict::Refused(why) if credential && why.class == Class::NotFound => {
            answered(match moved {
                Some(Moved { default, host, .. }) => unconnected(&format!(
                    "{} It goes to {host} because you changed {default}. You can also go back \
                     to the reagent's own default.",
                    why.message
                )),
                None => unconnected(&why.message),
            })
        }
        // Nor of what another shares, which was used as often as its owner
        // allows in a day.
        Verdict::Refused(why) if why.reason == SHARE_USED_UP => {
            answered(Answer::guest("rate_limited", &why.message))
        }
        Verdict::Refused(_) => answered(by_number("line_denied", ask_no)),
    }
}

/// The permission of a call that is made once: its number answers nothing
/// more. One that was given its permission before, and did not use it, is
/// spent too, since no permission is kept from one call to the next.
fn once<'x>(
    tx: &WriteTx<'x>,
    of: &Of,
    live: &Live<'_, 'x>,
    runnable: &Runnable,
    looked: &Looked,
    guarded: Guarded,
) -> Guard<Allowed> {
    let (ask_no, digest) = (guarded.ask_no, guarded.digest);
    let (allowed, _) = decide(tx, of, live, runnable, looked, guarded)?;
    let Some(allowed) = allowed else {
        return answered(by_number("spent", ask_no));
    };
    let state = Asked::Spent;
    rows::decide(&live.rows, of.run, ask_no, &core::Line { digest, state })?;
    Ok(allowed)
}

/// What a call is answered that has no place at the teller: `busy` where
/// none was free in its time.
fn unplaced(why: &Refusal, busy: Answer) -> Answer {
    match why.class {
        _ if *why == BUSY => busy,
        Class::Stale => Answer::refused(LOST),
        _ => Answer::refused("unavailable"),
    }
}

/// What a guest is told where its person has no credential that fits.
fn unconnected(message: &str) -> Answer {
    let remedy = object([("kind", "credential".into())]);
    Answer::guest("setup_required", message).with("remediation", remedy)
}

impl Opus {
    /// One transaction of the writer.
    async fn write<T: Send + 'static>(
        &self,
        f: impl FnOnce(&WriteTx<'_>) -> Result<T, Refusal> + Send + 'static,
    ) -> Result<T, Refusal> {
        self.sanctum.store().write(Lane::Normal, f).await
    }

    /// What the home has of the attempt of `run` that is open, or that ended of
    /// late, as anybody reads it.
    async fn row_of(&self, run: RunId) -> Result<Option<rows::Live>, Refusal> {
        let store = self.sanctum.store();
        let row = store.read(move |tx| Ok(rows::live(&tx.home::<OpusTables>(), run)?));
        row.await
    }

    /// A place at the teller for something of `run`'s: one of those of the
    /// person it answers to.
    async fn place_of(&self, run: RunId, of: Use) -> Result<Place, Refusal> {
        const NOBODYS: Refusal = Refusal::new(
            Class::Stale,
            Reason::new("attempt_over"),
            "What asked for this has ended.",
        );
        let whose = self.row_of(run).await?.ok_or(NOBODYS)?.person;
        self.place(whose, of, CALL_WAITS).await
    }

    /// `f`, in a transaction of the writer: what it came to, or the answer
    /// it stopped at. Either is had only once the transaction has
    /// committed, with everything `f` wrote. Where it does not commit, or
    /// `f` could not decide, nothing it wrote is kept, and the call is
    /// answered as one the home could not take.
    async fn step<T: Send + 'static>(
        &self,
        f: impl FnOnce(&WriteTx<'_>) -> Step<T> + Send + 'static,
    ) -> Result<T, Answer> {
        let done = self.write(move |tx| match f(tx) {
            Ok(done) => Ok(Ok(done)),
            Err(Halt::Answered(answer)) => Ok(Err(answer)),
            Err(Halt::Failed(why) | Halt::Undone(why)) => Err(why),
            Err(Halt::Shows(never)) => match never {},
        });
        done.await
            .unwrap_or_else(|_| Err(Answer::refused("unavailable")))
    }

    /// `f`'s answer, made in a transaction of the writer.
    async fn answered(
        &self,
        f: impl FnOnce(&WriteTx<'_>) -> Step<Answer> + Send + 'static,
    ) -> Answer {
        match self.step(f).await {
            Ok(answer) | Err(answer) => answer,
        }
    }

    /// Writes down what is `known` of `post` once it is over. A run that ended
    /// meanwhile keeps it as it was sent, which says that nobody knows:
    /// whoever was to be told is gone.
    async fn came(&self, of: &Of, post: UncertainPost, known: rows::Known) {
        drop(self.written_down(of, post, known).await);
    }

    /// The same, for what may only be answered once it is written down: it
    /// is answered as this says where it was not.
    async fn written_down(
        &self,
        of: &Of,
        post: UncertainPost,
        known: rows::Known,
    ) -> Result<(), Answer> {
        let at = of.clone();
        let told = self.step(move |tx| {
            let live = at.live(tx, false)?;
            Ok(rows::posted(&live.rows, at.run, &post, known)?)
        });
        told.await
    }

    /// Answers one verified call of a runner, within what the keeper waits
    /// for an answer: nothing a call waits for is waited for past it. What
    /// was not decided by then is answered as its class says: one that may
    /// be asked again is told the home could not take it, and one that may
    /// not is told nothing, since what it asked may have been done, or may
    /// yet be. A call that asks somebody else bounds itself: giving it up
    /// before they are asked and after are not the same answer.
    pub(crate) async fn host_call(&self, call: Call) -> Answer {
        let callback = call.callback;
        if matches!(callback, Callback::AttachedFetch | Callback::ToolCall) {
            return self.decided(call).await;
        }
        let decided = tokio::time::timeout(CALL_WITHIN, self.decided(call));
        decided.await.unwrap_or_else(|_| match callback.retry() {
            Retry::Never => Answer::Unsure,
            Retry::Idempotent | Retry::Keyed | Retry::Outcome => Answer::refused("unavailable"),
        })
    }

    /// What a call of `fields` is of, where it comes from the Locus that has
    /// its athanor's runs and names each part of one attempt.
    fn of(&self, locus: &Arc<LocusClient>, fields: &CallFields) -> Option<Of> {
        let home = self.sanctum.store().home();
        let attempt = &fields.attempt;
        let (run, fence) = read_attempt_id(home, &attempt.attempt)?;
        let (of, local) = prima::locus::instance::decode(&attempt.athanor_id).ok()?;
        let scope = ScopeId::parse(local).ok().filter(|_| of == home)?;
        // One Locus speaks for no run of an athanor's that is with another.
        let is_its = matches!(&scope, ScopeId::Athanor(of) if self.loci.has_runs(locus, *of));
        let is_one =
            attempt.fence == fence && attempt.execution_id == crate::locus::execution_id(home, run);
        (is_its && is_one).then_some(Of {
            sanctum: self.sanctum.clone(),
            compendium: self.compendium.clone(),
            readers: self.readers.clone(),
            call: Arc::new(fields.clone()),
            locus: locus.clone(),
            scope,
            run,
            fence: Generation::new(fence)?,
        })
    }

    /// The attempt a call of `fields` is of, while its row says that it is
    /// open, and none once that says that it ended. Where the home has no such
    /// attempt, or cannot say, it is what the call is answered.
    pub(crate) async fn presenter(
        &self,
        locus: &Arc<LocusClient>,
        fields: &CallFields,
    ) -> Result<Option<Presenter>, &'static str> {
        let of = self.of(locus, fields).ok_or(LOST)?;
        let row = self.row_of(of.run).await.map_err(|_| "unavailable")?;
        let its = row.filter(|row| row.generation == of.fence).ok_or(LOST)?;
        Ok((!its.ended).then_some((of.run, of.fence)))
    }

    async fn decided(&self, call: Call) -> Answer {
        let Some(of) = self.of(&call.locus, &call.fields) else {
            return Answer::refused(LOST);
        };
        match call.callback {
            Callback::Attach
            | Callback::Renew
            | Callback::FetchArtifact
            | Callback::Complete
            | Callback::Fail => self.lives(of, call).await,
            Callback::TakeRate | Callback::EgressPin | Callback::AttachedFetch => {
                self.sends(of, call).await
            }
            Callback::PushDeltas | Callback::RecordDenial => self.says(of, call).await,
            Callback::SecretGet => self.secret_get(of, &call.args).await,
            Callback::OauthToken => self.oauth_token(of, &call.args).await,
            Callback::QuestionAsk => self.question_ask(of, &call.args).await,
            Callback::QuestionWait => self.question_wait(&of, &call.args).await,
            Callback::AdmitChild => self.admit_child(of, &call.args).await,
            Callback::ReleaseChild => self.release_child(of, &call.args).await,
            Callback::ToolCall => self.tool_call(of, &call.args, &call.gone).await,
            Callback::Storage => self.stored(of, &call.args).await,
            // A worker service's reports come under its own key.
            Callback::RunnerExited | Callback::ReportEvents => unread(),
        }
    }
}

/// What a call whose arguments do not read is answered.
fn unread() -> Answer {
    Answer::refused("malformed")
}

/// Has whoever watches a run be told that something was refused it, which
/// its manifest does not declare or its worker service would not send: by
/// the kind of it alone. It is one of what its tree may say in all, and
/// nothing is said of it once that is spent.
fn denied(live: &Live<'_, '_>, kind: &str) -> Result<(), Refusal> {
    let (root, run) = (live.run.root, live.run.id);
    let spent = core::budget::Kind::Emits;
    if rows::spend(&live.rows, root, spent, &run.to_string(), 1)? {
        let said = object([("denied", Value::from(kind))]);
        events::write(live, vec![said])?;
    }
    Ok(())
}
