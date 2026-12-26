// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What an app in a frame asks to do as its person: asked on one card, and
//! made once when they say yes. The app names an operation and its
//! arguments, and is told what became of that and nothing more.

use std::collections::BTreeSet;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use arca::{Consumer, ConsumerSpec, Delivered, Lane, Reaction, StoreError, Tx, WallTime, WriteTx};
use prima::confirm::{Record, Reference, Unconfirmable};
use prima::identity::grammar::{Address, Home};
use prima::identity::sign_in::{Purpose, Request, fragment};
use prima::json;
use prima::op::Reduces;
use prima::task::Tasks;
use prima::{AthanorId, CardId, Class, EntryRef, FrameId, OpDecl, OpName, Reason, Refusal, Stage};
use serde::{Deserialize, Serialize};
use serde_json::value::RawValue;
use tokio::time::{Duration, timeout};

use crate::authority::{self, Card};
use crate::cards::{Also, Arguments, preview, unshowable};
use crate::deck::{
    self, CARD_SETTLED, CARDS, CardSettled, Drawn, MAX_SIGNING_CHARS, NO_SESSION, SIGN_MS, Shown,
    ShownFact,
};
use crate::frames::{NO_FRAME, entered};
use crate::gate::{
    ANSWERED, Caller, ENDED, Found, Gate, PersonCaller, RawCall, Session, malformed, misread,
};
use crate::live::NOT_A_FRAMES;
use crate::ops::system::{self, Verdict};
use crate::people::RETURN_PATH;
use crate::rows::{AthanorRow, CardKind, CardRow, CardState, FrameRow, SessionRow};
use crate::tables::{RowsMut, SanctumTables};
use crate::{Core, Frames, Sanctum};

const UNDECLARED: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("undeclared"),
    "This tincture does not say that it asks for this.",
)
.at(Stage::May);

/// The most characters of the arguments a frame request shows.
const MAX_PAYLOAD_CHARS: usize = 4_096;

/// What became of what a frame asked for.
#[derive(Debug, Clone, PartialEq, Eq)]
#[must_use]
pub enum Requested {
    /// Its person approved it, and it was done.
    Approved,
    /// Its person did not approve it, or was not asked in time.
    Cancelled,
    /// Its person approved it, and it was refused all the same.
    Refused(Refusal),
}

/// What a card that a frame raised keeps: who asks, for what, with exactly
/// the arguments it sent. They are kept as they came, byte for byte.
#[derive(Serialize, Deserialize)]
struct Kept {
    app: EntryRef,
    operation: String,
    args: Box<RawValue>,
}

impl Kept {
    fn write(app: &EntryRef, name: &OpName, args: &RawValue) -> Result<String, Refusal> {
        let kept = Self {
            app: app.clone(),
            operation: name.to_string(),
            args: args.to_owned(),
        };
        serde_json::to_string(&kept).map_err(|_| StoreError::Internal.into())
    }

    fn read(text: &str) -> Result<(OpName, Arc<RawValue>), Refusal> {
        const UNREAD: StoreError = StoreError::Corrupt {
            statement: "STORED_CALL",
        };
        let kept: Self = serde_json::from_str(text).map_err(|_| UNREAD)?;
        let name = OpName::parse(&kept.operation).ok_or(UNREAD)?;
        Ok((name, kept.args.into()))
    }
}

/// One request that passed every step but the person's own.
struct Asked<'a> {
    decl: &'static OpDecl,
    frame: &'a FrameRow,
    session: &'a SessionRow,
    /// Whose card it is, and as whom it is done: the frame's person, or the
    /// owner of the share the frame is a visit by.
    athanor: &'a AthanorRow,
    whose: Found,
    args: &'a RawValue,
    drawn: Drawn,
}

impl Frames {
    /// Asks the person of a frame of `session` to have `name` done with
    /// `args` as them, and answers the one card it is asked on: a
    /// confirmation that names the app for an operation that is signed for,
    /// and a frame request for any other. A visit by a share is asked of the
    /// share's owner. The same request of the same frame is the same card
    /// while that waits.
    ///
    /// It is refused, and no card is raised, when the frame is not open or
    /// its right is gone, when the operation is none a frame may ask for,
    /// when the frame's release does not declare it, and when the arguments
    /// are none of its. They are looked at in that order.
    pub async fn request(
        &self,
        session: &Session,
        frame: FrameId,
        name: OpName,
        args: Arc<RawValue>,
    ) -> Result<CardId, Refusal> {
        let (core, session, drawn) = (self.core.clone(), session.clone(), Drawn::new()?);
        // What only takes authority away is asked for while the home's
        // storage is depleted too, as its person's own call of it is.
        let decl = core.catalog.operation(&name);
        let lane = match decl.map(|decl| decl.reduces_authority) {
            Some(Reduces::Yes) => Lane::Control,
            Some(Reduces::No | Reduces::ByCard) | None => Lane::Normal,
        };
        let asked = self.core.store.write(lane, move |tx| {
            ask(&core, tx, (&session, frame), &name, &args, drawn)
        });
        asked.await
    }

    /// Waits until what `card` asked for a frame of `session` has come to
    /// something, for as long as the frame is open. The app is told this and
    /// never what the operation answered.
    pub async fn outcome(
        &self,
        session: &Session,
        frame: FrameId,
        card: CardId,
    ) -> Result<Requested, Refusal> {
        let store = &self.core.store;
        // A frame that ends withdraws what it asked, so this rises then too.
        let mut cards = store.signal(CARDS);
        loop {
            // What happens from here on is heard below.
            cards.borrow_and_update();
            let (core, session) = (self.core.clone(), session.clone());
            let looked = store.read(move |tx| {
                let _ = entered(&core, tx, frame, Some(&session))?;
                let (rows, now) = (core.rows(tx), tx.now().0);
                let row = rows.card(card)?.filter(|row| row.frame == Some(frame));
                let row = row.ok_or(deck::NOT_FOUND)?;
                if deck::late(&row, now) {
                    return Ok(Ok(Requested::Cancelled));
                }
                if deck::waits(&row) {
                    return Ok(Err(row.deadline.map(|at| at.saturating_sub(now))));
                }
                if !approved(&row) {
                    return Ok(Ok(Requested::Cancelled));
                }
                Ok::<_, Refusal>(match rows.card_came_to(card)? {
                    None => Err(None),
                    Some(came_to) => Ok(read_outcome(&came_to)?),
                })
            });
            let left = match looked.await? {
                Ok(outcome) => return Ok(outcome),
                Err(left) => left,
            };
            let heard = match left {
                None => cards.changed().await,
                // Past its time it is cancelled, whether or not anyone says so.
                Some(left) => timeout(Duration::from_millis(left), cards.changed())
                    .await
                    .unwrap_or(Ok(())),
            };
            heard.map_err(|_| Refusal::from(StoreError::Unavailable))?;
        }
    }
}

/// Every step of a request, on the rows of the transaction that raises its
/// card.
fn ask(
    core: &Arc<Core>,
    tx: &WriteTx<'_>,
    (session, frame): (&Session, FrameId),
    name: &OpName,
    args: &RawValue,
    drawn: Drawn,
) -> Result<CardId, Refusal> {
    let (rows, now) = (core.rows_mut(tx), tx.now().0);
    let (frame, place) = entered(core, tx, frame, Some(session))?;

    let offered = core
        .catalog
        .operation(name)
        .filter(|decl| decl.requestable && !decl.kernel_only && core.judge.answers(&decl.name));
    let decl = offered.ok_or(NOT_A_FRAMES)?;

    let release = core
        .entries
        .frame(&tx.read_athanor(place.grant()), &frame.entry)?;
    // A page that was replaced is another page.
    let release = release.filter(|release| release.manifest == frame.manifest);
    if !release.ok_or(NO_FRAME)?.requests.contains(name) {
        return Err(UNDECLARED);
    }

    let reads = core.catalog.reads(name, args.get()).ok_or(NOT_A_FRAMES)?;
    reads.map_err(misread)?;
    let read = json::read(args.get().as_bytes()).map_err(|_| malformed())?;
    let shown = Arguments::of(&read).ok_or_else(malformed)?;

    let call = Kept::write(&frame.entry, name, args)?;
    for row in rows.cards_waiting(frame.athanor)? {
        let same = row.frame == Some(frame.id) && row.stored_call.as_ref() == Some(&call);
        if same && deck::waits(&deck::current(&rows, row.clone(), now)?) {
            return Ok(row.id);
        }
    }

    let held = rows.session(frame.session)?.ok_or(NO_FRAME)?;
    let athanor = rows.athanor(frame.athanor)?.ok_or(NO_FRAME)?;
    // Whoever is asked still stands, as the frame's person does.
    let whose = core.judge.whose(&rows, athanor.person, None)?;
    let asked = Asked {
        decl,
        whose,
        frame: &frame,
        session: &held,
        athanor: &athanor,
        args,
        drawn,
    };
    let mut row = match authority::tables().frame_request(decl.fresh.is_some()) {
        Card::FreshConfirmation => asked.confirmation(core, shown, now)?,
        Card::FrameRequest => asked.request(shown, now)?,
        Card::Line | Card::LineSecret | Card::Ask | Card::RestoreChecklist => {
            return Err(StoreError::Internal.into());
        }
    };
    row.stored_call = Some(call);
    deck::raise(&rows, &mut row)?;
    Ok(row.id)
}

fn too_long() -> Refusal {
    unshowable(&Unconfirmable::TooLong(None))
}

impl Asked<'_> {
    fn home(&self) -> Result<Home, Refusal> {
        Home::parse(&self.session.address).ok_or(NO_SESSION)
    }

    /// The app, as every card it raises names it.
    fn app(&self) -> Also {
        Also {
            name: "app",
            label: "App",
            value: self.frame.entry.to_string(),
        }
    }

    /// The card, with what is so of either kind. It waits no longer than the
    /// frame is known to be open.
    fn row(&self, kind: CardKind, asker: String, shown: String, now: u64) -> CardRow {
        CardRow {
            id: CardId::mint(now, self.drawn.card),
            athanor: self.athanor.id,
            kind,
            asker,
            number: None,
            digest: crate::gate::digest(self.args),
            manifest: Some(self.frame.manifest),
            line: None,
            entry: None,
            shown,
            stored_call: None,
            frame: Some(self.frame.id),
            thread: None,
            audience_rev: None,
            revision: 0,
            state: CardState::Open,
            verdict: None,
            deadline: Some(self.frame.expires_at.min(now + SIGN_MS)),
            seq: 0,
        }
    }

    /// The card of an operation nobody signs for.
    fn request(&self, asked: Arguments<'_>, now: u64) -> Result<CardRow, Refusal> {
        if self.args.get().chars().count() > MAX_PAYLOAD_CHARS {
            return Err(too_long());
        }
        let name = self.athanor.name.clone();
        let shown = preview(self.home()?, name, self.decl, asked, Vec::new());
        let shown = shown.map_err(|why| unshowable(&why))?;
        let app = self.app();
        let mut facts = vec![ShownFact {
            label: app.label.to_owned(),
            value: app.value,
            untrusted: false,
        }];
        // The app wrote every value.
        let said = deck::confirmation_facts(&shown).into_iter();
        facts.extend(said.map(|fact| ShownFact {
            label: fact.label,
            value: fact.value,
            untrusted: true,
        }));
        let listed: Vec<_> = facts
            .iter()
            .map(|fact| system::Fact {
                label: fact.label.clone(),
                untrusted: fact.untrusted,
                value: fact.value.clone(),
            })
            .collect();
        if !deck::shows(&listed) {
            return Err(too_long());
        }
        let shown = Shown::of(self.decl.title.to_owned(), facts);
        let shown = serde_json::to_string(&shown).map_err(|_| StoreError::Internal)?;
        let asker = format!("frame:{}", self.frame.id);
        Ok(self.row(CardKind::FrameRequest, asker, shown, now))
    }

    /// The card of an operation that is signed for: what its person signs
    /// says which app asks.
    fn confirmation(
        &self,
        core: &Core,
        asked: Arguments<'_>,
        now: u64,
    ) -> Result<CardRow, Refusal> {
        let (decl, home) = (self.decl, self.home()?);
        let fresh = decl.fresh.ok_or(StoreError::Internal)?;
        let mut also = vec![self.app()];
        also.extend(crate::handlers::shown_too(core, &self.whose, decl, asked)?);
        let name = self.athanor.name.clone();
        let shown =
            preview(home.clone(), name, decl, asked, also).map_err(|why| unshowable(&why))?;
        if !deck::shows(&deck::confirmation_facts(&shown)) {
            return Err(too_long());
        }
        let mut row = self.row(CardKind::Fresh, decl.name.to_string(), String::new(), now);
        let expires_at = row.deadline.unwrap_or(now);
        let record = Record {
            id: Reference::of(&row.id.to_string()),
            rp_id: home.host().to_owned(),
            home: home.clone(),
            athanor: row.athanor,
            person: self.athanor.person,
            operation: decl.name.clone(),
            args_digest: row.digest,
            action: fresh.word().to_owned(),
            preview: shown,
            challenge: self.drawn.challenge,
            expires_at,
        };
        let return_to = Address::parse(&format!("{}{RETURN_PATH}", home.as_str()));
        let request = Request {
            audience: home,
            challenge: self.drawn.challenge,
            expires_at,
            return_to: return_to.ok_or(NO_SESSION)?,
            purpose: Purpose::Confirm {
                subject: record.digest(),
                record: Some(Box::new(record)),
                title: Some(decl.title.to_owned()),
            },
        };
        let request = request.to_json();
        if fragment(&request).len() > MAX_SIGNING_CHARS {
            return Err(too_long());
        }
        row.shown = json::write(&request);
        Ok(row)
    }
}

/// Whether its person said yes to what `row` asked.
fn approved(row: &CardRow) -> bool {
    matches!(row.state, CardState::Settled | CardState::Spent)
        && matches!(row.verdict, Some(Verdict::Approve | Verdict::Sign))
}

/// What a call came to, as its card keeps it: `null` once it was done, or
/// why it was refused.
fn read_outcome(came_to: &str) -> Result<Requested, Refusal> {
    let refused: Option<Refusal> =
        serde_json::from_str(came_to).map_err(|_| StoreError::Corrupt {
            statement: "CARD_CAME_TO",
        })?;
    Ok(refused.map_or(Requested::Approved, Requested::Refused))
}

/// Makes the calls that frames asked for and their people approved. It
/// hears of each by its card's settling, and as the home starts it takes up
/// those whose card was settled and whose call came to nothing yet.
///
/// A call is made through the Gate under its card's id as its key, so one
/// that was made and whose outcome was not written before the home stopped
/// is not made twice: the Gate answers it from the first.
#[derive(Clone)]
pub(crate) struct FrameCalls {
    core: Arc<Core>,
    gate: Gate,
    tasks: Arc<dyn Tasks>,
    /// The cards whose calls are being made.
    at_work: Arc<Mutex<BTreeSet<CardId>>>,
}

/// One call being made, until this is dropped.
struct Working {
    card: CardId,
    all: Arc<Mutex<BTreeSet<CardId>>>,
}

fn lock(cards: &Mutex<BTreeSet<CardId>>) -> MutexGuard<'_, BTreeSet<CardId>> {
    cards.lock().unwrap_or_else(PoisonError::into_inner)
}

impl Drop for Working {
    fn drop(&mut self) {
        lock(&self.all).remove(&self.card);
    }
}

impl Consumer for FrameCalls {
    type Domain = SanctumTables;
    const SPEC: ConsumerSpec = ConsumerSpec {
        name: "sanctum.frame_call",
        subscribes: &[CARD_SETTLED],
        cursors: "sanctum_cursors",
        parked: "sanctum_parked",
    };

    fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
        let settled: CardSettled = record.read()?;
        let row = self.core.rows(tx).card(settled.card)?;
        let calls = row.is_some_and(|row| approved(&row) && row.stored_call.is_some());
        if settled.allowed && calls {
            // The card's own row says that the call is owed until it has
            // come to something: whatever ends the home from here on, its
            // next start takes the call up.
            let this = self.clone();
            tx.after_commit(move || this.begin(settled.card));
        }
        Ok(Reaction::Done)
    }
}

/// A call as it is made, or why it is not.
type Call = Result<(Caller, OpName, RawCall), Refusal>;

impl FrameCalls {
    pub(crate) fn of(sanctum: &Sanctum) -> Self {
        Self {
            core: sanctum.core.clone(),
            gate: sanctum.gate.clone(),
            tasks: sanctum.tasks.clone(),
            at_work: Arc::default(),
        }
    }

    fn begin(&self, card: CardId) {
        let this = self.clone();
        let call = async move { this.call(card).await };
        self.tasks.effect("sanctum.frame_call", Box::pin(call));
    }

    /// Takes up every call an earlier opening of the home left.
    pub(crate) fn take_up(&self) {
        let this = self.clone();
        let left = async move {
            let core = this.core.clone();
            let left = this
                .core
                .store
                .read(move |tx| core.rows(tx).cards_to_call().map_err(Refusal::from));
            // One that cannot be read now is taken up at the next start.
            let left = left.await.unwrap_or_default();
            left.iter()
                .filter(|row| approved(row))
                .for_each(|row| this.begin(row.id));
        };
        self.tasks.effect("sanctum.frame_calls", Box::pin(left));
    }

    /// Makes the call `card` keeps, if it came to nothing yet and nobody is
    /// making it, and writes down what it came to.
    async fn call(&self, card: CardId) {
        if !lock(&self.at_work).insert(card) {
            return;
        }
        let _working = Working {
            card,
            all: self.at_work.clone(),
        };
        let core = self.core.clone();
        let owed = self.core.store.read(move |tx| owed(&core, tx, card));
        let Ok(Some(call)) = owed.await else {
            return;
        };
        let refused = match call {
            Err(why) => Some(why),
            Ok((caller, name, raw)) => match self.gate.dispatch(&caller, name, raw).await {
                Ok(_) => None,
                Err(why) if *why.refusal() == ANSWERED => None,
                Err(why) => Some(why.refusal().clone()),
            },
        };
        let core = self.core.clone();
        // What was approved is used up: that takes nothing on.
        let written = self.core.store.write(Lane::Control, move |tx| {
            came_to(&core.rows_mut(tx), card, refused.as_ref())
        });
        // One that is not written is taken up at the next start, and the
        // Gate answers it as it was answered here.
        let _: Result<(), Refusal> = written.await;
    }
}

/// The call that is owed for `card`: exactly what its frame sent, as the
/// person whose card it was. None when nothing is owed any more.
fn owed(core: &Core, tx: &arca::ReadTx<'_>, card: CardId) -> Result<Option<Call>, Refusal> {
    let rows = core.rows(tx);
    let row = rows.card(card)?.filter(approved);
    let Some((row, stored)) = row.and_then(|row| Some((row.clone(), row.stored_call?))) else {
        return Ok(None);
    };
    if rows.card_came_to(card)?.is_some() {
        return Ok(None);
    }
    let frame = row.frame.map(|frame| rows.frame(frame)).transpose()?;
    let session = frame.flatten().map(|frame| {
        let session = rows.session(frame.session)?;
        Ok::<_, StoreError>(session.map(|session| (frame, session)))
    });
    let Some((frame, session)) = session.transpose()?.flatten() else {
        return Ok(Some(Err(ENDED)));
    };
    let (name, args) = Kept::read(&stored)?;
    let caller = match frame.share {
        // It is made in the session the app was open in, and ends with it.
        None => {
            let going = core
                .sessions
                .of(session.id, WallTime(session.expires_at))
                .filter(|_| !session.ended);
            let Some(going) = going else {
                return Ok(Some(Err(ENDED)));
            };
            PersonCaller {
                person: frame.person,
                ingress: session.ingress,
                session: Some(Session {
                    id: session.id,
                    going,
                }),
                device: None,
                frame: None,
            }
        }
        // The share's owner approved it, and no session of theirs asked.
        Some(_) => PersonCaller {
            person: whose(&rows, row.athanor)?,
            ingress: session.ingress,
            session: None,
            device: None,
            frame: None,
        },
    };
    let raw = RawCall {
        idem: Some(card.to_string()),
        confirmation: (row.kind == CardKind::Fresh).then_some(card),
        ..RawCall::new(args)
    };
    Ok(Some(Ok((caller.into(), name, raw))))
}

fn whose(
    rows: &crate::tables::Rows<'_, '_>,
    athanor: AthanorId,
) -> Result<prima::PersonId, Refusal> {
    Ok(rows.athanor(athanor)?.ok_or(ENDED)?.person)
}

/// Writes down what the call of `card` came to, and uses the card up.
fn came_to(rows: &RowsMut<'_, '_>, card: CardId, refused: Option<&Refusal>) -> Result<(), Refusal> {
    let came_to = serde_json::to_string(&refused).map_err(|_| StoreError::Internal)?;
    rows.set_card_came_to(card, &came_to)?;
    if let Some(mut row) = rows.card(card)?.filter(|it| it.state == CardState::Settled) {
        row.state = CardState::Spent;
        deck::keep(rows, &mut row)?;
    }
    // Whoever waits for the outcome looks again.
    rows.signal(CARDS);
    Ok(())
}
