// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Frames in a home: what each is bound to, what ends one, and what its app
//! may ask its person to do for it.

use std::sync::atomic::AtomicBool;

use arca::testkit::seated;
use arca::{OutboxRecord, ScopedTx};
use prima::op::{Fresh, check_text};
use prima::{ShareId, SharedThreadId, ThreadId};
use sanctum::Requested;
use sanctum::testing::{
    FrameEnd, Inline, archive, frames_end, known, people, person, shares_tincture, sits,
};
use serde_json::value::RawValue;

use super::*;

/// Something an app may ask for, that nobody signs for.
pub(super) struct Pin;
/// Something an app may ask for, that its person signs for.
pub(super) struct HandOver;
/// Something an app may ask for, that only takes authority away.
struct Shed;
/// Something an app may ask for, that the test's tincture does not declare.
struct Rename;
/// The kernel's own, though the tincture declares it.
struct Settle;

#[derive(Debug, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct NoteArgs {
    note: String,
    #[serde(default)]
    #[allow(dead_code, reason = "nobody is shown it")]
    times: u64,
}

impl Bounded for NoteArgs {
    fn check(&self) -> Result<(), OutOfBounds> {
        check_text("note", &self.note, 1, 12)
    }
}

const NOTE: &[(&str, &str)] = &[("note", "Note")];

macro_rules! asked_for {
    ($($op:ident = $name:literal, $requestable:literal, $kernel:literal, $fresh:expr, $reduces:expr;)+) => {$(
        impl Operation for $op {
            const NAME: OpName = OpName::declared($name);
            const DECL: &'static OpDecl = &{
                let mut decl = declared(Self::NAME, Effect::Write, &[Plane::External], None);
                decl.requestable = $requestable;
                decl.kernel_only = $kernel;
                decl.fresh = $fresh;
                decl.reduces_authority = $reduces;
                decl.labels = NOTE;
                decl.title = "Keep a note";
                decl
            };
            type Args = NoteArgs;
            type Answer = String;

            fn thread(_args: &NoteArgs) -> Option<ThreadRef> {
                None
            }
        }
    )+};
}
asked_for! {
    Pin = "test.pin", true, false, None, Reduces::No;
    HandOver = "test.hand_over", true, false, Some(Fresh::PairingRevocation), Reduces::No;
    Shed = "test.shed", true, false, None, Reduces::Yes;
    Rename = "test.rename", true, false, None, Reduces::No;
    Settle = "test.settle", true, true, None, Reduces::No;
}

/// One call as whoever owns its operation was handed it.
#[derive(Debug, Clone, PartialEq, Eq)]
struct Made {
    name: String,
    person: PersonId,
    args: String,
    key: Option<String>,
    confirmation: Option<CardId>,
}

/// Who owns those operations. Each that is let through is written down.
#[derive(Default)]
struct Owner {
    sanctum: OnceLock<Weak<Sanctum>>,
    handed: Mutex<Vec<Made>>,
    done: Arc<AtomicUsize>,
    refuses: AtomicBool,
    /// Its answers never come.
    stalls: AtomicBool,
}

impl Owner {
    fn handed(&self) -> Vec<Made> {
        self.handed.lock().unwrap().clone()
    }

    /// How many calls were let through to be done.
    fn done(&self) -> usize {
        self.done.load(Ordering::Relaxed)
    }

    async fn answers<O: Operation<Args = NoteArgs, Answer = String>>(
        &self,
        call: Dispatch,
    ) -> Outcome {
        let sanctum = self.sanctum.get().and_then(Weak::upgrade).unwrap();
        let (home, done) = (sanctum.clone(), self.done.clone());
        let refuses = self.refuses.load(Ordering::Relaxed);
        let stalls = self.stalls.load(Ordering::Relaxed);
        let first = move |call: Admitted<O>| -> BoxFuture<'static, Result<String, Refusal>> {
            Box::pin(async move {
                done.fetch_add(1, Ordering::Relaxed);
                if stalls {
                    std::future::pending::<()>().await;
                }
                let changed = home.store().write(Lane::Normal, move |tx| {
                    drop(call.enter(tx)?);
                    if O::DECL.fresh.is_some() {
                        let _ = call.consume_confirmation(tx)?;
                    }
                    if refuses { Err(FULL) } else { Ok(()) }
                });
                changed.await?;
                Ok("what the owner answers".to_owned())
            })
        };
        let again = |_| -> BoxFuture<'static, Result<String, Refusal>> {
            Box::pin(async { Ok("the same".to_owned()) })
        };
        let gate = sanctum.gate();
        gate.answer::<O>(&call.caller, call.raw, first, again).await
    }
}

const FULL: Refusal = Refusal::new(
    Class::Conflict,
    prima::Reason::new("board_full"),
    "There is no room for another.",
);

impl Handlers for Owner {
    fn call(&self, call: Dispatch) -> BoxFuture<'_, Outcome> {
        self.handed.lock().unwrap().push(Made {
            name: call.name.to_string(),
            person: call.caller.person().unwrap(),
            args: call.raw.args.get().to_owned(),
            key: call.raw.idem.clone(),
            confirmation: call.raw.confirmation,
        });
        Box::pin(async move {
            if call.name == Pin::NAME {
                self.answers::<Pin>(call).await
            } else if call.name == HandOver::NAME {
                self.answers::<HandOver>(call).await
            } else {
                panic!("nobody asks for {}", call.name)
            }
        })
    }

    fn subscribe(&self, subscribe: Subscribe) -> BoxFuture<'_, Result<Subscription, Refusal>> {
        panic!("nobody reads {}", subscribe.name)
    }
}

/// The one tincture there is, in whichever athanor asks, and what its app
/// asks for.
struct Board;

impl EntryFacts for Board {
    fn manifest(
        &self,
        _rows: &AthanorRead<'_, '_>,
        _entry: &EntryRef,
    ) -> Result<Option<Digest>, Refusal> {
        Ok(Some(manifest()))
    }

    fn frame(
        &self,
        _rows: &AthanorRead<'_, '_>,
        entry: &EntryRef,
    ) -> Result<Option<FrameFacts>, Refusal> {
        let facts = FrameFacts {
            manifest: manifest(),
            invokes: vec![EntryRef::parse(REAGENT).unwrap()],
            requests: vec![
                Pin::NAME,
                HandOver::NAME,
                Shed::NAME,
                Settle::NAME,
                Probe::NAME,
            ],
        };
        Ok((entry.to_string() == TINCTURE).then_some(facts))
    }

    fn page(&self, rows: &SharedTx<'_, '_>) -> Result<Option<FrameFacts>, Refusal> {
        Tinctures.page(rows)
    }
}

/// A home whose tincture's app asks for things.
pub(super) struct Apps {
    pub(super) home: Home,
    owner: Arc<Owner>,
    tasks: Arc<Inline>,
}

pub(super) fn apps_of(gate: impl FnOnce(Parts) -> Sanctum) -> Apps {
    let clock = arca::testkit::clock();
    let directory = Arc::new(Directory::holding(&[&alice(), &bob()]));
    let (teller, open) = (FakeCustody::default(), Open::default());
    let (owner, tasks) = (Arc::new(Owner::default()), Arc::new(Inline::default()));
    let sanctum = Arc::new(gate(Parts {
        clock: clock.clone(),
        catalog: sanctum::ops::declare(Catalog::default())
            .with::<Invoke>()
            .with::<Probe>()
            .with::<Pin>()
            .with::<HandOver>()
            .with::<Shed>()
            .with::<Rename>()
            .with::<Settle>(),
        handlers: owner.clone(),
        directory: directory.clone(),
        custody: teller.custody(),
        entries: Arc::new(Board),
        fences: Arc::new(open.clone()),
        tasks: tasks.clone(),
        ..Parts::default()
    }));
    owner.sanctum.set(Arc::downgrade(&sanctum)).unwrap();
    let owed = sanctum.store().signal(Head::of(sanctum::CARD_SETTLED));
    let home = Home {
        sanctum,
        clock,
        directory,
        teller,
        open,
        owed,
        file: None,
        served: Served::default(),
    };
    Apps { home, owner, tasks }
}

pub(super) fn apps() -> Apps {
    apps_of(|parts| LiveGate.sanctum(parts))
}

fn text(args: &str) -> Arc<RawValue> {
    RawValue::from_string(args.to_owned()).unwrap().into()
}

/// Exactly this, as an app wrote it: no canonical form is its own.
pub(super) const ARGS: &str = "{ \"note\" : \"caf\\u00e9\",\n\t\"times\":2 }";

fn new(binding: FrameBinding) -> NewFrame {
    NewFrame {
        entry: EntryRef::parse(TINCTURE).unwrap(),
        manifest: manifest(),
        binding,
    }
}

/// Has a commit of `caller`'s owe `record`, in their own athanor.
pub(super) async fn owes(home: &Home, caller: &Caller, record: OutboxRecord) {
    let gate = home.sanctum.gate();
    let call = gate.admit::<Probe>(caller, raw(json!({}))).await.unwrap();
    let owed = home.sanctum.store().write(Lane::Normal, move |tx| {
        let athanor = tx.athanor(&call.enter(tx)?);
        athanor.emit(record).map_err(Refusal::from)
    });
    owed.await.unwrap();
}

/// How a test opens a frame, in the transaction that keeps it.
type Opens = Box<
    dyn for<'x> FnOnce(
            &Sanctum,
            &arca::WriteTx<'x>,
            &arca::AthanorGrant<'x>,
            &Session,
        ) -> Result<FrameId, Refusal>
        + Send,
>;

/// What a frame's context said in the transaction that read it.
#[derive(Debug)]
pub(super) struct Entered {
    binding: FrameBinding,
    share: Option<ShareId>,
    person: PersonId,
}

impl Entered {
    fn binding(&self) -> FrameBinding {
        self.binding
    }

    fn share(&self) -> Option<ShareId> {
        self.share
    }

    fn person(&self) -> PersonId {
        self.person
    }
}

/// The page `thread` has of its own, whose manifest is `manifest`.
fn page_of(thread: SharedThreadId, manifest: Digest) -> NewFrame {
    NewFrame {
        manifest,
        ..new(FrameBinding::Shared(thread))
    }
}

impl Apps {
    async fn opens(&self, caller: &Caller, opens: Opens) -> Result<FrameId, Refusal> {
        let gate = self.home.sanctum.gate();
        let call = gate.admit::<Probe>(caller, raw(json!({}))).await.unwrap();
        let (sanctum, session) = (self.home.sanctum.clone(), session_of(caller));
        let store = self.home.sanctum.store();
        store
            .write(Lane::Normal, move |tx| {
                let grant = call.enter(tx)?;
                opens(&sanctum, tx, &grant, &session)
            })
            .await
    }

    /// A frame of the caller's own tincture.
    pub(super) async fn own(&self, caller: &Caller) -> FrameId {
        self.showing(caller, manifest()).await
    }

    /// The same, of the version whose manifest is `manifest`.
    pub(super) async fn showing(&self, caller: &Caller, manifest: Digest) -> FrameId {
        let opens: Opens = Box::new(move |sanctum, tx, grant, session| {
            let frame = NewFrame {
                manifest,
                ..new(FrameBinding::Tincture)
            };
            sanctum.frames().open(tx, grant, session, frame)
        });
        self.opens(caller, opens).await.unwrap()
    }

    /// A frame of `thread`, from a seat a test hands out.
    pub(super) async fn at(&self, caller: &Caller, thread: SharedThreadId) -> FrameId {
        self.at_page(caller, thread, page_manifest()).await
    }

    /// A frame of `thread`, whose page is the one of `manifest`.
    pub(super) async fn at_page(
        &self,
        caller: &Caller,
        thread: SharedThreadId,
        manifest: Digest,
    ) -> FrameId {
        let person = person_of(caller);
        let opens: Opens = Box::new(move |sanctum, tx, grant, session| {
            let (seat, frame) = (seated(tx, thread, person), page_of(thread, manifest));
            sanctum
                .frames()
                .open_seated(tx, grant, &seat, session, frame)
        });
        self.opens(caller, opens).await.unwrap()
    }

    /// A visit to `share`.
    async fn visits(&self, caller: &Caller, share: ShareId, frame: NewFrame) -> Visited {
        let person = person_of(caller);
        let opens: Opens = Box::new(move |sanctum, tx, _grant, session| {
            let used = sanctum.shares().enter(tx, person, share)?;
            sanctum.frames().visit(tx, &used, session, frame)
        });
        self.opens(caller, opens).await
    }

    pub(super) async fn asks(
        &self,
        caller: &Caller,
        frame: FrameId,
        name: OpName,
        args: &str,
    ) -> Result<CardId, Refusal> {
        let frames = self.home.sanctum.frames();
        let session = session_of(caller);
        frames.request(&session, frame, name, text(args)).await
    }

    /// What entering `frame` finds, read out of the transaction that found
    /// it: a context is of that transaction, and leaves it with nobody.
    pub(super) async fn enters(&self, frame: FrameId) -> Result<Entered, Refusal> {
        let frames = self.home.sanctum.frames();
        let store = self.home.sanctum.store();
        let entered = store.read(move |tx| {
            let context = frames.enter(tx, frame)?;
            Ok::<_, Refusal>(Entered {
                binding: context.binding(),
                share: context.share(),
                person: context.person(),
            })
        });
        entered.await
    }

    /// Hands Sanctum's own consumer all it is owed, and does what that
    /// started.
    async fn settles(&self) -> Vec<&'static str> {
        let sanctum = &self.home.sanctum;
        while testing::react(sanctum).await != Ok(Delivery::Idle) {}
        self.tasks.settle().await
    }

    /// What became of `card`, for the app that asked, or none while it
    /// waits.
    async fn became(&self, caller: &Caller, frame: FrameId, card: CardId) -> Option<Requested> {
        // As for `Home::waiting`.
        tokio::task::yield_now().await;
        let frames = self.home.sanctum.frames();
        ready(frames.outcome(&session_of(caller), frame, card)).map(Result::unwrap)
    }

    async fn closes(&self, caller: &Caller, frame: FrameId) {
        let (frames, session) = (self.home.sanctum.frames(), session_of(caller));
        let revoke = move |tx: &arca::WriteTx<'_>| frames.revoke(tx, &session, frame);
        let store = self.home.sanctum.store();
        store.write(Lane::Normal, revoke).await.unwrap();
    }
}

type Visited = Result<FrameId, Refusal>;

fn session_of(caller: &Caller) -> Session {
    caller.session().unwrap().clone()
}

fn told<T>(refused: Result<T, Refusal>) -> (Class, String, Stage) {
    let refused = refused.map(drop).unwrap_err();
    (
        refused.class,
        refused.reason.as_str().to_owned(),
        refused.stage,
    )
}

/// What every refusal of a frame that is not there is.
fn no_frame() -> Refusal {
    Refusal::new(
        Class::NotFound,
        prima::Reason::new("frame_not_found"),
        "There is no such frame.",
    )
}

#[tokio::test]
async fn a_request_is_refused_at_each_step_in_turn_and_no_card_is_raised() {
    let apps = apps();
    let me = apps.home.alice().await;
    let frame = apps.own(&me).await;
    let raised = apps.home.sanctum.store().signal(CARDS_HEAD);
    let before = *raised.borrow();

    // First the frame, whatever else is wrong with the request.
    let never = FrameId::mint(1, [9; 10]);
    let nothing = OpName::declared("test.nothing");
    let gone = apps.asks(&me, never, nothing.clone(), "[]").await;
    assert_eq!(gone.unwrap_err(), no_frame());
    let elsewhere = apps.home.alice().await;
    let not_its_session = apps.asks(&elsewhere, frame, Pin::NAME, ARGS).await;
    assert_eq!(not_its_session.unwrap_err(), no_frame());

    // Then the operation: one there is, that a frame may ask for, and that
    // is no kernel's. What the release declares does not make it one.
    let not_a_frames = at(Class::Forbidden, "not_a_frames_to_ask", Stage::May);
    for name in [nothing, Probe::NAME, Settle::NAME] {
        assert_eq!(told(apps.asks(&me, frame, name, "[]").await), not_a_frames);
    }

    // Then what the release declares.
    let undeclared = told(apps.asks(&me, frame, Rename::NAME, "[]").await);
    assert_eq!(undeclared, at(Class::Forbidden, "undeclared", Stage::May));

    // Then the arguments, by their shape and by their bounds.
    let malformed = at(Class::InvalidArgument, "arguments_malformed", Stage::Shaped);
    for args in [
        "[]",
        "{}",
        r#"{"note":1}"#,
        r#"{"note":"a","as":"the owner"}"#,
        r#"{"note":"a","note":"b"}"#,
    ] {
        for name in [Pin::NAME, HandOver::NAME] {
            let refused = told(apps.asks(&me, frame, name, args).await);
            assert_eq!(refused, malformed, "{args}");
        }
    }
    let long = told(
        apps.asks(&me, frame, Pin::NAME, r#"{"note":"thirteen long"}"#)
            .await,
    );
    let out = at(
        Class::InvalidArgument,
        "argument_out_of_bounds",
        Stage::Shaped,
    );
    assert_eq!(long, out);

    assert!(apps.home.waiting(&me).await.is_empty());
    assert_eq!(*raised.borrow(), before);

    // And at last the person, who still has to stand.
    apps.asks(&me, frame, Pin::NAME, ARGS).await.unwrap();
    archive(&apps.home.sanctum, person_of(&me)).await;
    let asked = apps.asks(&me, frame, Pin::NAME, ARGS).await;
    assert_eq!(asked.unwrap_err(), no_frame());
    assert!(apps.owner.handed().is_empty());
}

const CARDS_HEAD: Head = Head::new("sanctum.card.raised");

/// The one card that waits for `caller`.
async fn only(home: &Home, caller: &Caller) -> Card {
    let mut waiting = home.waiting(caller).await;
    assert_eq!(waiting.len(), 1);
    waiting.remove(0)
}

fn shown(card: &Card) -> Vec<(&str, &str, bool)> {
    let facts = card.facts.iter();
    facts
        .map(|fact| (&*fact.label, &*fact.value, fact.untrusted))
        .collect()
}

#[tokio::test]
async fn an_approved_request_is_done_once_exactly_as_it_was_sent() {
    let apps = apps();
    let me = apps.home.alice().await;
    let frame = apps.own(&me).await;
    let card = apps.asks(&me, frame, Pin::NAME, ARGS).await.unwrap();
    // The same request is the same question while that waits, and another
    // one is another.
    assert_eq!(apps.asks(&me, frame, Pin::NAME, ARGS).await.unwrap(), card);

    let asked = only(&apps.home, &me).await;
    assert_eq!(
        (asked.card, asked.kind),
        (card, CardKind::FrameRequest),
        "one card, and no confirmation beside it"
    );
    assert_eq!(asked.verdicts, [Verdict::Deny, Verdict::Approve]);
    assert_eq!(asked.title, "Keep a note");
    assert_eq!(
        shown(&asked),
        [("App", TINCTURE, false), ("Note", "café", true)]
    );
    // It names its app and what that asks for, and says what would be sent
    // for as long as it waits.
    let asks = |card: &Card| (card.app.clone(), card.operation.clone());
    let named = (Some(TINCTURE.to_owned()), Some(Pin::NAME.to_string()));
    assert_eq!(asks(&asked), named);
    assert_eq!(asked.payload.as_deref(), Some(ARGS));
    assert_eq!(apps.became(&me, frame, card).await, None);
    assert!(apps.settles().await.is_empty());

    answer(apps.home.says(&me, card, "approve").await);
    let mut changes = apps.home.cards_after(&me, Some(0)).await;
    let mut approved = None;
    while let Some(Some(event)) = ready(changes.next()) {
        approved = Some(event.data).filter(|shown| shown.verdict.is_some());
    }
    let approved = approved.expect("its last change settled it");
    assert_eq!(asks(&approved), named);
    assert_eq!(approved.payload, None);
    // It is approved, and not done yet.
    assert_eq!(apps.became(&me, frame, card).await, None);
    assert_eq!(apps.settles().await, ["sanctum.frame_call"]);
    let made = Made {
        name: Pin::NAME.to_string(),
        person: person_of(&me),
        args: ARGS.to_owned(),
        key: Some(card.to_string()),
        confirmation: None,
    };
    assert_eq!(apps.owner.handed(), std::slice::from_ref(&made));
    assert_eq!(
        apps.became(&me, frame, card).await,
        Some(Requested::Approved)
    );

    // The record of it comes again, and nothing is done again: neither by
    // that nor by a home that starts.
    let settled = OutboxRecord {
        kind: sanctum::CARD_SETTLED,
        source_id: card.to_string(),
        source_revision: prima::Revision(99),
        payload: json!({ "card": card, "allowed": true }),
    };
    owes(&apps.home, &me, settled).await;
    apps.settles().await;
    apps.home.sanctum.start();
    assert_eq!(apps.tasks.settle().await, ["sanctum.frame_calls"]);
    assert_eq!(apps.owner.handed(), [made]);
    assert_eq!(apps.owner.done(), 1);
    // It was used up, and asked again it is another card.
    assert_ne!(apps.asks(&me, frame, Pin::NAME, ARGS).await.unwrap(), card);
}

#[tokio::test]
async fn an_operation_that_is_signed_for_is_asked_once_on_a_confirmation_that_names_the_app() {
    let apps = apps();
    let me = apps.home.alice().await;
    let frame = apps.own(&me).await;
    let card = apps.asks(&me, frame, HandOver::NAME, ARGS).await.unwrap();
    let again = apps.asks(&me, frame, HandOver::NAME, ARGS).await;
    assert_eq!(again.unwrap(), card);
    let asked = only(&apps.home, &me).await;
    assert_eq!(
        (asked.card, asked.kind),
        (card, CardKind::FreshConfirmation)
    );
    assert_eq!(asked.verdicts, [Verdict::Cancel, Verdict::Sign]);
    assert_eq!(
        shown(&asked),
        [("Note", "café", false), ("App", TINCTURE, false)]
    );
    // What is signed says what would be done: the card names who asks.
    assert_eq!(asked.app.as_deref(), Some(TINCTURE));
    assert_eq!(asked.operation.as_deref(), Some(HandOver::NAME.as_str()));
    assert_eq!(asked.payload, None);

    answer(apps.home.signs(&me, &alice(), card).await);
    assert!(apps.home.waiting(&me).await.is_empty());
    apps.settles().await;
    let made = Made {
        name: HandOver::NAME.to_string(),
        person: person_of(&me),
        args: ARGS.to_owned(),
        key: Some(card.to_string()),
        confirmation: Some(card),
    };
    assert_eq!(apps.owner.handed(), [made]);
    assert_eq!(
        apps.became(&me, frame, card).await,
        Some(Requested::Approved)
    );
    // The call used the signature up, and asked for no other.
    assert!(apps.home.waiting(&me).await.is_empty());
}

#[tokio::test]
async fn what_its_person_does_not_approve_is_not_done() {
    let apps = apps();
    let me = apps.home.alice().await;
    let frame = apps.own(&me).await;
    let pin = apps.asks(&me, frame, Pin::NAME, ARGS).await.unwrap();
    answer(apps.home.says(&me, pin, "deny").await);
    let sign = apps.asks(&me, frame, HandOver::NAME, ARGS).await.unwrap();
    answer(apps.home.says(&me, sign, "cancel").await);
    // Nobody answers this one in time.
    let late = apps.asks(&me, frame, Pin::NAME, ARGS).await.unwrap();
    assert_eq!(apps.became(&me, frame, late).await, None);
    apps.home.clock.advance_ms(5 * MINUTE_MS);
    for card in [pin, sign, late] {
        assert_eq!(
            apps.became(&me, frame, card).await,
            Some(Requested::Cancelled)
        );
    }
    assert!(apps.home.waiting(&me).await.is_empty());
    assert!(apps.settles().await.is_empty());
    apps.home.sanctum.start();
    apps.tasks.settle().await;
    assert!(apps.owner.handed().is_empty());

    // What became of one frame's request is not another's to hear.
    let other = apps.own(&me).await;
    let frames = apps.home.sanctum.frames();
    let heard = frames.outcome(&session_of(&me), other, pin).await;
    assert_eq!(
        told(heard),
        at(Class::NotFound, "card_not_found", Stage::Handler)
    );
}

#[tokio::test]
async fn an_app_is_told_why_what_was_approved_was_refused() {
    let apps = apps();
    let me = apps.home.alice().await;
    let frame = apps.own(&me).await;
    apps.owner.refuses.store(true, Ordering::Relaxed);
    for name in [Pin::NAME, HandOver::NAME] {
        let card = apps.asks(&me, frame, name.clone(), ARGS).await.unwrap();
        answer(if name == Pin::NAME {
            apps.home.says(&me, card, "approve").await
        } else {
            apps.home.signs(&me, &alice(), card).await
        });
        apps.settles().await;
        let refused = Some(Requested::Refused(FULL));
        assert_eq!(apps.became(&me, frame, card).await, refused);
        // It is over: nothing takes it up again.
        apps.home.sanctum.start();
        apps.tasks.settle().await;
        assert_eq!(apps.became(&me, frame, card).await, refused);
    }
    assert_eq!(apps.owner.done(), 2);
}

/// Whether the record was not heard yet or was, a home that starts takes the
/// call up once.
#[tokio::test]
async fn an_approved_request_outlives_the_home_that_stopped_before_it_was_made() {
    let apps = apps();
    let me = apps.home.alice().await;
    let frame = apps.own(&me).await;
    for (before, heard) in [(0, false), (1, true)] {
        let card = apps.asks(&me, frame, Pin::NAME, ARGS).await.unwrap();
        answer(apps.home.says(&me, card, "approve").await);
        if heard {
            // The consumer passes the record, and the call it began goes no
            // further.
            while testing::react(&apps.home.sanctum).await != Ok(Delivery::Idle) {}
        }
        assert_eq!(apps.owner.done(), before);
        apps.home.sanctum.start();
        apps.settles().await;
        assert_eq!(apps.owner.done(), before + 1, "heard: {heard}");
        let became = apps.became(&me, frame, card).await;
        assert_eq!(became, Some(Requested::Approved));
    }
}

/// As the home starts, a call may be both left over and owed by a record. It
/// is one call, though the first is still being made when the second begins.
#[tokio::test]
async fn a_call_that_is_being_made_is_not_begun_again() {
    let apps = apps();
    let me = apps.home.alice().await;
    let frame = apps.own(&me).await;
    let card = apps.asks(&me, frame, Pin::NAME, ARGS).await.unwrap();
    answer(apps.home.says(&me, card, "approve").await);
    apps.owner.stalls.store(true, Ordering::Relaxed);
    apps.home.sanctum.start();
    let (_running, mut consumer) = apps.tasks.take("sanctum.frame_call").unwrap();
    let mut waker = Context::from_waker(Waker::noop());

    let mut left_over = pin!(apps.tasks.settle());
    assert!(left_over.as_mut().poll(&mut waker).is_pending());
    assert_eq!(apps.owner.handed().len(), 1);
    assert!(consumer.as_mut().poll(&mut waker).is_pending());
    let begun = ready(apps.tasks.settle());
    assert_eq!(begun, Some(vec!["sanctum.frame_call"]));
    assert_eq!(apps.owner.handed().len(), 1);
}

#[tokio::test]
async fn a_depleted_home_asks_only_for_what_takes_authority_away() {
    let apps = apps();
    let me = apps.home.alice().await;
    let frame = apps.own(&me).await;
    let store = apps.home.sanctum.store();
    apps.home.clock.leave_free(0);
    arca::testkit::look_at_disk(store);
    assert_eq!(store.reserve(), arca::ReserveState::Depleted);
    let refused = told(apps.asks(&me, frame, Pin::NAME, ARGS).await);
    assert_eq!(
        refused,
        at(Class::Unavailable, "storage_depleted", Stage::Handler)
    );
    let card = apps.asks(&me, frame, Shed::NAME, ARGS).await.unwrap();
    assert_eq!(only(&apps.home, &me).await.card, card);
}

/// The home stopped while the call was being done. Whether it was is not
/// known, and it is not done again to find out.
#[tokio::test]
async fn a_call_that_was_cut_off_is_not_made_twice() {
    let apps = apps();
    let me = apps.home.alice().await;
    let frame = apps.own(&me).await;
    let card = apps.asks(&me, frame, Pin::NAME, ARGS).await.unwrap();
    answer(apps.home.says(&me, card, "approve").await);
    apps.owner.stalls.store(true, Ordering::Relaxed);
    tokio::task::yield_now().await;
    assert!(ready(apps.settles()).is_none());
    assert_eq!(apps.owner.done(), 1);

    apps.owner.stalls.store(false, Ordering::Relaxed);
    apps.home.sanctum.start();
    apps.tasks.settle().await;
    assert_eq!(apps.owner.done(), 1);
    let Some(Requested::Refused(why)) = apps.became(&me, frame, card).await else {
        panic!("it is not known what became of it");
    };
    assert_eq!(
        (why.class, why.reason.as_str()),
        (Class::Uncertain, "answer_lost")
    );
}

#[tokio::test]
async fn whatever_ends_a_frame_withdraws_what_it_asked_in_the_same_commit() {
    let thread = SharedThreadId::mint(1, [5; 10]);
    let apps = apps();
    let (me, sanctum) = (apps.home.alice().await, &apps.home.sanctum);
    let person = person_of(&me);
    sits(sanctum, thread, &[person]).await;
    let mut closed = sanctum.store().signal(FRAMES);
    for (what, of_its_own) in [
        (FrameEnd::Person(person), true),
        // One of its person's own stands on no seat.
        (FrameEnd::Seat(thread, person), false),
        (FrameEnd::Thread(thread), false),
    ] {
        let frame = apps.own(&me).await;
        let card = apps.asks(&me, frame, Pin::NAME, ARGS).await.unwrap();
        let owed = apps.home.owed();
        closed.borrow_and_update();
        frames_end(sanctum, what.clone()).await;
        assert_eq!(closed.has_changed().unwrap(), of_its_own, "{what:?}");
        assert_eq!(apps.enters(frame).await.is_err(), of_its_own, "{what:?}");
        let waits: Vec<_> = apps.home.waiting(&me).await;
        let waits: Vec<_> = waits.iter().map(|it| it.card).collect();
        if of_its_own {
            assert_eq!((waits, apps.home.owed()), (vec![], owed + 1), "{what:?}");
            let (session, frames) = (session_of(&me), sanctum.frames());
            let outcome = frames.outcome(&session, frame, card).await;
            assert_eq!(outcome.unwrap_err(), no_frame());
        } else {
            assert_eq!((waits, apps.home.owed()), (vec![card], owed), "{what:?}");
            apps.closes(&me, frame).await;
        }
    }
    // Nothing that was withdrawn is done afterwards.
    apps.settles().await;
    assert!(apps.owner.handed().is_empty());

    // And when its kernel closes it, or its session ends.
    for signs_out in [true, false] {
        let (me, token) = apps.home.signs_in(&alice()).await.unwrap();
        let elsewhere = apps.home.alice().await;
        let (frame, other) = (apps.own(&me).await, apps.own(&me).await);
        let card = apps.asks(&me, frame, HandOver::NAME, ARGS).await.unwrap();
        let beside = apps.asks(&me, other, Pin::NAME, ARGS).await.unwrap();
        let kept = if signs_out {
            let people = apps.home.sanctum.people();
            people.sign_out(&token, ORIGIN).await.unwrap();
            vec![]
        } else {
            apps.closes(&me, frame).await;
            vec![beside]
        };
        let waiting = apps.home.waiting(&elsewhere).await;
        assert_eq!(waiting.iter().map(|it| it.card).collect::<Vec<_>>(), kept);
        // Its person answers it no more.
        let args = json!({ "card": card, "revision": 0, "verdict": "cancel" });
        assert_eq!(
            why(apps.home.settle(&elsewhere, raw(args)).await),
            at(Class::Conflict, "card_settled", Stage::Handler)
        );
    }
}

/// What was approved in a session that ended before it was made is not made:
/// the app that asked is gone, and so is the right it asked by.
#[tokio::test]
async fn an_approval_ends_with_the_session_it_was_asked_in() {
    let apps = apps();
    let (me, token) = apps.home.signs_in(&alice()).await.unwrap();
    let frame = apps.own(&me).await;
    let card = apps.asks(&me, frame, Pin::NAME, ARGS).await.unwrap();
    answer(apps.home.says(&me, card, "approve").await);
    let people = apps.home.sanctum.people();
    people.sign_out(&token, ORIGIN).await.unwrap();
    apps.settles().await;
    assert!(apps.owner.handed().is_empty());
}

#[tokio::test]
async fn a_frame_is_bound_to_one_place_by_the_right_that_opened_it() {
    let apps = apps();
    let me = apps.home.alice().await;
    let (thread, other) = (
        SharedThreadId::mint(1, [5; 10]),
        SharedThreadId::mint(1, [6; 10]),
    );
    let mine = ThreadId::mint(1, [7; 10]);
    let nowhere = at(Class::NotFound, "not_found", Stage::Where);

    // A shared thread is opened from a seat there, and from no other and by
    // nobody else.
    let unseated: Opens = Box::new(move |sanctum, tx, grant, session| {
        let frame = new(FrameBinding::Shared(thread));
        sanctum.frames().open(tx, grant, session, frame)
    });
    assert_eq!(told(apps.opens(&me, unseated).await), nowhere);
    let person = person_of(&me);
    let nobody = PersonId::mint(1, [8; 10]);
    for (seat_in, who, binding) in [
        (thread, person, FrameBinding::Shared(other)),
        (thread, person, FrameBinding::Tincture),
        (thread, person, FrameBinding::Thread(mine)),
        (thread, nobody, FrameBinding::Shared(thread)),
    ] {
        let opens: Opens = Box::new(move |sanctum, tx, grant, session| {
            let seat = seated(tx, seat_in, who);
            let frame = new(binding);
            sanctum
                .frames()
                .open_seated(tx, grant, &seat, session, frame)
        });
        assert_eq!(told(apps.opens(&me, opens).await), nowhere, "{binding:?}");
    }

    // A thread of its person's own needs no seat, and is what its row says.
    let opens: Opens = Box::new(move |sanctum, tx, grant, session| {
        let frame = new(FrameBinding::Thread(mine));
        sanctum.frames().open(tx, grant, session, frame)
    });
    let frame = apps.opens(&me, opens).await.unwrap();
    let context = apps.enters(frame).await.unwrap();
    assert_eq!(
        (context.binding(), context.share(), context.person()),
        (FrameBinding::Thread(mine), None, person)
    );

    // A shared thread shows the page it has, and not what whoever opens it
    // has under that name.
    let opens: Opens = Box::new(move |sanctum, tx, grant, session| {
        let (seat, frame) = (
            seated(tx, thread, person),
            new(FrameBinding::Shared(thread)),
        );
        sanctum
            .frames()
            .open_seated(tx, grant, &seat, session, frame)
    });
    let refused = apps.opens(&me, opens).await.unwrap_err();
    assert_eq!(refused.reason.as_str(), "tincture_not_found");

    // One of a shared thread nobody sat them in opens nothing: the seat is
    // the rows' to say, each time.
    let frame = apps.at(&me, thread).await;
    assert_eq!(apps.enters(frame).await.unwrap_err(), no_frame());
}

/// A home whose Gate has everyone of `people()` in, with their rows.
async fn allowed(rights: &Rights) -> (Apps, Vec<Caller>) {
    let gate = AllowGate {
        rights: rights.clone(),
        ..AllowGate::default()
    };
    let apps = apps_of(|parts| gate.sanctum(parts));
    let callers: Vec<_> = people().seated.into_iter().map(person).collect();
    let all: Vec<_> = callers.iter().collect();
    known(&apps.home.sanctum, &all).await;
    (apps, callers)
}

#[tokio::test]
async fn a_frame_of_a_shared_thread_is_entered_by_the_seat_its_person_has() {
    let rights = Rights::default();
    let (apps, callers) = allowed(&rights).await;
    let (people, me) = (people(), &callers[0]);
    let frame = apps.at(me, people.thread).await;
    let context = apps.enters(frame).await.unwrap();
    assert_eq!(context.binding(), FrameBinding::Shared(people.thread));
    assert_eq!(context.person(), people.seated[0]);
    let frames = apps.home.sanctum.frames();
    assert!(frames.caller(&session_of(me), frame).await.is_ok());
    let pair = apps.at(me, people.pair).await;

    // The row is open, and the seat it stands on is not there.
    rights.unseat(people.seated[0], people.thread);
    assert_eq!(apps.enters(frame).await.unwrap_err(), no_frame());
    let caller = frames.caller(&session_of(me), frame).await;
    assert_eq!(caller.map(drop).unwrap_err(), no_frame());
    let asked = apps.asks(me, frame, Pin::NAME, ARGS).await;
    assert_eq!(asked.unwrap_err(), no_frame());
    assert!(apps.enters(pair).await.is_ok());
    rights.seat_again(people.seated[0], people.thread);
    assert!(apps.enters(frame).await.is_ok());

    // What closes the thread ends it for everyone there, and in no other.
    let of_both = [
        apps.at(me, people.thread).await,
        apps.at(&callers[1], people.thread).await,
    ];
    sits(&apps.home.sanctum, people.thread, &people.seated).await;
    frames_end(&apps.home.sanctum, FrameEnd::Thread(people.thread)).await;
    for frame in of_both {
        assert_eq!(apps.enters(frame).await.unwrap_err(), no_frame());
    }
    assert!(apps.enters(pair).await.is_ok());

    // What takes the seat away ends it for good, and no other's.
    let frame = apps.at(me, people.thread).await;
    let theirs = apps.at(&callers[1], people.thread).await;
    let seat = FrameEnd::Seat(people.thread, people.seated[0]);
    frames_end(&apps.home.sanctum, seat).await;
    assert_eq!(apps.enters(frame).await.unwrap_err(), no_frame());
    assert!(apps.enters(pair).await.is_ok());
    assert!(apps.enters(theirs).await.is_ok());

    rights.deny(people.seated[1]);
    assert_eq!(apps.enters(theirs).await.unwrap_err(), no_frame());
}

#[tokio::test]
async fn a_visit_is_of_what_its_share_is_of_for_as_long_as_that_stands() {
    let rights = Rights::default();
    let (apps, callers) = allowed(&rights).await;
    let sanctum = &apps.home.sanctum;
    let [owner, visitor, other] = people().seated;
    let share = |n: u8| ShareId::mint(1, [n; 10]);
    let entry = |named: &str| EntryRef::parse(named).unwrap();
    let thread = people().thread;
    // The first is with whoever sits in the thread, the second with everyone
    // and at one version, and the third is of something else.
    for (n, of, with) in [
        (1, "t:local.weather-lookup", Some(thread)),
        (2, TINCTURE, None),
        (3, "t:local.other", None),
    ] {
        rights.share(share(n), owner, [visitor, other]);
        shares_tincture(sanctum, share(n), owner, entry(of), with).await;
    }
    let visitor_calls = &callers[1];

    let by_share = |n| apps.visits(visitor_calls, share(n), new(FrameBinding::Tincture));
    let frame = by_share(1).await.unwrap();
    let context = apps.enters(frame).await.unwrap();
    assert_eq!(
        (context.person(), context.share(), context.binding()),
        (visitor, Some(share(1)), FrameBinding::Tincture)
    );
    // What it reads is the owner's.
    let (frames, session) = (sanctum.frames(), session_of(visitor_calls));
    let read = sanctum.store().read(move |tx| {
        let rows = frames.read(tx, &session, frame)?;
        Ok::<_, Refusal>(rows.scope())
    });
    let owners = prima::ScopeId::Athanor(testing::athanor_of(owner));
    assert_eq!(read.await.unwrap(), owners);

    // It opens that one thing, as its own data, for whom it is shared with.
    let no_tincture = at(Class::NotFound, "tincture_not_found", Stage::Handler);
    assert_eq!(told(by_share(3).await), no_tincture);
    for binding in [
        FrameBinding::Thread(ThreadId::mint(1, [7; 10])),
        FrameBinding::Shared(thread),
    ] {
        let visited = apps.visits(visitor_calls, share(1), new(binding)).await;
        assert_eq!(told(visited), no_tincture);
    }
    assert!(by_share(9).await.is_err());
    // Nobody opens another's athanor as if it were theirs.
    let as_own: Opens = Box::new(move |sanctum, tx, _grant, session| {
        let used = sanctum.shares().enter(tx, visitor, share(1))?;
        let frame = new(FrameBinding::Tincture);
        sanctum.frames().open(tx, used.grant(), session, frame)
    });
    assert_eq!(told(apps.opens(visitor_calls, as_own).await), no_tincture);

    // Every end of the right it stands on ends it, and no other visit.
    let mut kept = by_share(2).await.unwrap();
    for (what, both) in [
        (FrameEnd::Share(share(1)), false),
        (FrameEnd::Seat(thread, visitor), false),
        (FrameEnd::Person(owner), true),
        (FrameEnd::Person(visitor), true),
    ] {
        let frame = by_share(1).await.unwrap();
        frames_end(sanctum, what.clone()).await;
        assert_eq!(
            apps.enters(frame).await.unwrap_err(),
            no_frame(),
            "{what:?}"
        );
        assert_eq!(apps.enters(kept).await.is_err(), both, "{what:?}");
        if both {
            kept = by_share(2).await.unwrap();
        }
    }
    // And while no commit has said so, the share's own judge does.
    rights.end_share(share(2));
    assert_eq!(apps.enters(kept).await.unwrap_err(), no_frame());
}

#[tokio::test]
async fn what_a_visited_app_asks_is_its_owners_to_approve_and_is_done_as_them() {
    let rights = Rights::default();
    let (apps, callers) = allowed(&rights).await;
    let [owner, visitor, _] = people().seated;
    let (owner_calls, visitor_calls) = (&callers[0], &callers[1]);
    let share = ShareId::mint(1, [1; 10]);
    rights.share(share, owner, [visitor]);
    let entry = EntryRef::parse(TINCTURE).unwrap();
    shares_tincture(&apps.home.sanctum, share, owner, entry, None).await;
    let frame = apps.visits(visitor_calls, share, new(FrameBinding::Tincture));
    let frame = frame.await.unwrap();

    let asked = apps.asks(visitor_calls, frame, Pin::NAME, ARGS).await;
    let card = asked.unwrap();
    assert!(apps.home.waiting(visitor_calls).await.is_empty());
    assert_eq!(only(&apps.home, owner_calls).await.card, card);
    answer(apps.home.says(owner_calls, card, "approve").await);
    apps.settles().await;
    let made = apps.owner.handed();
    let done: Vec<_> = made.iter().map(|it| (it.person, &*it.args)).collect();
    assert_eq!(done, [(owner, ARGS)]);
    assert_eq!(
        apps.became(visitor_calls, frame, card).await,
        Some(Requested::Approved)
    );

    // The visit ends, and what it asked with it.
    let asked = apps.asks(visitor_calls, frame, Pin::NAME, ARGS).await;
    asked.unwrap();
    frames_end(&apps.home.sanctum, FrameEnd::Share(share)).await;
    assert!(apps.home.waiting(owner_calls).await.is_empty());
}

/// A visit is of two people's: the frame is in the athanor of whoever shares
/// the app, and in the session of whoever visits. Either is erased with it.
#[tokio::test]
async fn whoever_visited_an_app_and_whoever_shared_it_are_each_erased() {
    let apps = apps();
    let (home, sanctum) = (&apps.home, &apps.home.sanctum);
    let admin = home.alice().await;
    let (visitor, visits) = testing::lodger(sanctum, 1, false).await;
    let (owner, owns) = testing::lodger(sanctum, 2, false).await;
    let by_visitor = home.session_of(visitor).await;
    let share = home.lends(owner, TINCTURE, json!({ "everyone": {} })).await;
    for caller in [&by_visitor, &admin] {
        let visited = apps.visits(caller, share, new(FrameBinding::Tincture));
        assert!(apps.enters(visited.await.unwrap()).await.is_ok());
    }
    for account in [visits, owns] {
        let named = || json!({ "account": account });
        let admin = home.alice().await;
        answer(home.asks(&admin, "door.deny", raw(named())).await);
        home.clock.advance_ms(30 * 24 * 60 * MINUTE_MS);
        let admin = home.alice().await;
        let card = asked(home.asks(&admin, "athanor.erase", raw(named())).await);
        answer(home.signs(&admin, &alice(), card).await);
        answer(
            home.asks(&admin, "athanor.erase", with(card, named()))
                .await,
        );
        while testing::erase(sanctum).await.unwrap() != Delivery::Idle {}
        // Nobody is let in again while what they left is being erased.
        let allowed = home.asks(&admin, "door.allow", raw(named())).await;
        assert_eq!(answer(allowed)["allowed"]["account"], account);
    }
}
