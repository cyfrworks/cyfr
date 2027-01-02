// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The judge that ships: every step of admission, read from the home's own
//! rows.

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex, PoisonError};

use arca::{Lane, ReadTx, StandingRev, StoreError, WriteTx};
use prima::op::{CallerClass, CameTo, ScopeClass};
use prima::task::{BoxFuture, Canceller, Token};
use prima::{
    Class, GateRejection, OpDecl, PersonId, Reason, Refusal, Revision, ScopeSet, Seq,
    SharedThreadId, Stage, StandingId, StreamDecl,
};

use crate::Core;
use crate::authority::{self, CallerKind, StandingKind};
use crate::cards::Arguments;
use crate::channels::CHANNELS;
use crate::deck;
use crate::devices::{self, Connection};
use crate::gate::{
    Basis, Caller, ENDED, Ended, Footing, Found, GoOn, IDEMPOTENCY_RETENTION_MS, Judge, KEY_TAKEN,
    MISDECLARED, Met, NOBODY, NOT_KNOWN, NOWHERE, Named, Reach, RecordId, Recorded, STILL_AT_WORK,
    Session,
};
use crate::people;
use crate::rates::Counted;
use crate::rows::{AthanorRow, DecisionRow, StandingState, Through};
use crate::shared_threads::Seats;
use crate::standings::{self, Acting};
use crate::tables::{Rows, SanctumTables};
use crate::taken::Taking;
use crate::tally::{self, Unsaid};

pub(crate) struct Live;

const NOT_THIS_CALLER: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("caller_not_allowed"),
    "This can't be asked for this way.",
)
.at(Stage::Who);
const CEILING: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("above_ceiling"),
    "This can't be done from here. Open CYFR to do it.",
)
.at(Stage::May);

/// One token for everyone who reads or works by the same right: cancelled
/// when that right is taken away, and never before.
///
/// Whether a right stands is the rows' to say. This only wakes whoever waits,
/// so a right is ended here by the commit that changes its rows, and a token
/// is taken before they are read: whoever took one by then is told, and
/// whoever takes one later reads that the right is gone. One is taken for
/// whatever is asked for, a thread that never was among it, so what nobody
/// has a token of any more is let go of as the next is taken.
#[derive(Default)]
pub(crate) struct Rights(Mutex<Held>);

/// By whose right, by which of their standings, and in which shared thread.
type Held = BTreeMap<(PersonId, Option<StandingId>, Option<SharedThreadId>), Canceller>;

impl Rights {
    fn held(&self) -> std::sync::MutexGuard<'_, Held> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// What is cancelled when `person` may act no more, by `via` or at all,
    /// or sits in `thread` no more.
    pub(crate) fn of(
        &self,
        person: PersonId,
        via: Option<StandingId>,
        thread: Option<SharedThreadId>,
    ) -> Token {
        let mut held = self.held();
        held.retain(|_, canceller| canceller.is_waited_for());
        let entry = held.entry((person, via, thread));
        entry.or_insert_with(|| Token::new().0).token()
    }

    /// Ends what was opened or started by `standing`, which `tx` has act no
    /// more. What is by it afterwards, if it ever acts again, is not ended
    /// by this.
    pub(crate) fn end_standing(self: &Arc<Self>, tx: &WriteTx<'_>, standing: StandingId) {
        // A chat may be among what ended.
        tx.home::<SanctumTables>().signal(CHANNELS);
        self.end(tx, move |_, via, _| via == Some(standing));
    }

    /// Ends what `person` opened or started, themselves or by any standing
    /// of theirs. Whatever denies them or archives their athanor calls it in
    /// its own `tx`. What is theirs afterwards, if they are ever let in
    /// again, is not ended by this.
    pub(crate) fn end_person(self: &Arc<Self>, tx: &WriteTx<'_>, person: PersonId) {
        tx.home::<SanctumTables>().signal(CHANNELS);
        self.end(tx, move |whose, _, _| whose == person);
    }

    /// Ends what `person` opened in `thread`, themselves or by any standing
    /// of theirs, once `tx` has taken their seat there away. What they open
    /// after they are seated again is not ended by this.
    pub(crate) fn end_seat(
        self: &Arc<Self>,
        tx: &WriteTx<'_>,
        person: PersonId,
        thread: SharedThreadId,
    ) {
        self.end(tx, move |whose, _, of| {
            whose == person && of == Some(thread)
        });
    }

    fn end(
        self: &Arc<Self>,
        tx: &WriteTx<'_>,
        ends: impl Fn(PersonId, Option<StandingId>, Option<SharedThreadId>) -> bool + Send + 'static,
    ) {
        let rights = self.clone();
        tx.after_commit(move || {
            rights.held().retain(|(person, via, thread), canceller| {
                let ended = ends(*person, *via, *thread);
                if ended {
                    canceller.cancel();
                }
                !ended
            });
        });
    }
}

/// Whose: `person` as the rows have them now, with their athanor and the
/// standing they call by. Someone the home does not let in, one whose
/// athanor is not live and a standing that does not act are refused alike.
pub(crate) fn whose(
    rows: &Rows<'_, '_>,
    person: PersonId,
    via: Option<StandingId>,
) -> Result<Found, Refusal> {
    const NOT_LET_IN: Refusal = NOBODY.at(Stage::Whose);
    let known = rows.person(person)?.filter(|row| row.admitted);
    let known = known.ok_or(NOT_LET_IN)?;
    let athanor = rows.athanor_of(person)?.filter(AthanorRow::live);
    let athanor = athanor.ok_or(NOT_LET_IN)?;
    let mut revision = known.rev + athanor.rev;
    if let Some(via) = via {
        let acts = rows
            .standing(via)?
            .filter(|row| row.athanor == athanor.id && row.state == StandingState::Active);
        revision += acts.ok_or(NOT_LET_IN)?.rev;
    }
    Ok(Found {
        person,
        athanor: athanor.id,
        via,
        through: None,
        standing: StandingRev(Revision(revision)),
    })
}

/// Whether `person` administers the home, as the rows have them now.
fn administrator(rows: &Rows<'_, '_>, person: PersonId) -> Result<bool, Refusal> {
    Ok(rows.person(person)?.is_some_and(|row| row.administers()))
}

/// What `person` calls by, if it goes on, as the rows have it: the session was
/// not ended, and the device is let in. Whoever holds either is told only after
/// its row has committed, and others read meanwhile.
fn goes_on(
    rows: &Rows<'_, '_>,
    person: PersonId,
    session: Option<&Session>,
    device: Option<&Connection>,
) -> Result<Option<Through>, Refusal> {
    let mut through = None;
    if let Some(session) = session {
        let row = rows.session(session.id())?.filter(|row| !row.ended);
        let row = row.ok_or(ENDED)?;
        let unlocked_by = row.device.map(Through::Device);
        through = unlocked_by.or(Some(Through::Session(row.id)));
    }
    if let Some(device) = device {
        if !devices::stands(rows, device.kid, person)? {
            return Err(ENDED);
        }
        through = Some(Through::Device(device.kid));
    }
    Ok(through)
}

/// What a call or a subscription is of, as its catalog file declares it.
#[derive(Clone, Copy)]
enum Declared {
    Operation(&'static OpDecl),
    Stream(&'static StreamDecl),
}

/// What steps three to six are told of a call or a subscription.
struct Asked {
    caller: Caller,
    declared: Declared,
    class: CallerClass,
    scope: ScopeClass,
    reach: Option<Reach>,
}

impl Asked {
    fn of(met: &Met, declared: Declared) -> Self {
        let (class, scope) = match declared {
            Declared::Operation(decl) => (decl.caller, decl.scope),
            Declared::Stream(decl) => (decl.caller, decl.scope),
        };
        Self {
            caller: met.caller.clone(),
            declared,
            class,
            scope,
            reach: met.reach,
        }
    }

    /// The kind of caller this is, as `contracts/authority.json` names the
    /// kinds, and what standing it is where it is one: both are its row's.
    /// One of a kind that calls nothing by name is no caller at all.
    fn calls_as(&self, rows: &Rows<'_, '_>) -> Result<(CallerKind, Option<StandingKind>), Refusal> {
        let kind = match &self.caller {
            Caller::Anonymous(_) => CallerKind::Anonymous,
            Caller::Person(caller) if caller.session().is_some() => CallerKind::Session,
            Caller::Person(_) => CallerKind::Device,
            Caller::Standing(caller) => {
                let row = rows.standing(caller.standing)?;
                let standing = row.ok_or(NOBODY.at(Stage::Whose))?.kind;
                let kind = standings::caller_of(standing).ok_or(NOT_THIS_CALLER)?;
                return Ok((kind, Some(standing)));
            }
            Caller::Run(_) => CallerKind::Run,
            Caller::Turn(_) => CallerKind::Turn,
        };
        Ok((kind, None))
    }

    /// Who, whose, where and may, on one snapshot.
    fn found(&self, core: &Core, tx: &ReadTx<'_>) -> Result<Found, Refusal> {
        let rows = core.rows(tx);
        // Who: the classes that admit this kind of caller are the tables'.
        // An attempt and a step act as their person, for as long as the
        // standing that started them does. That they are open is the Gate's
        // own to hold them to.
        let (tables, (kind, standing)) = (authority::tables(), self.calls_as(&rows)?);
        if !tables.admits(kind, self.class) {
            let nobody = matches!(self.caller, Caller::Anonymous(_));
            return Err(if nobody { NOBODY } else { NOT_THIS_CALLER });
        }
        let person = self.caller.person().ok_or(NOBODY)?;
        let via = self.caller.standing();
        let mut found = whose(&rows, person, via)?;
        // Whoever calls by what is over is told that, and nothing of who
        // sits where.
        let (session, device) = (self.caller.session(), self.caller.device());
        let going = session.map(|it| &it.going).or(device.map(|it| &it.going));
        if going.is_some_and(|it| it.is_over(tx.now())) {
            return Err(ENDED);
        }
        found.through = goes_on(&rows, person, session, device)?;
        match self.reach {
            // Whoever has no seat there, an administrator like anyone, is
            // told what they are of a thread that is not there.
            Some(Reach::Shared(thread)) => {
                Live.seated(&rows, person, thread)?;
            }
            Some(Reach::Unscoped) if self.scope == ScopeClass::Home => {
                // Whoever does not administer the home is told what anyone
                // is of what is not there.
                if !administrator(&rows, person)? {
                    return Err(NOWHERE);
                }
            }
            Some(Reach::Own | Reach::Unscoped) | None => {}
        }
        // May: what a standing asks for itself is under its ceiling. A step
        // it started calls on a plane of its own, and is held above to the
        // standing alone.
        if let Some(kind) = standing {
            let within = match self.declared {
                Declared::Operation(decl) => tables.may_call(kind, decl),
                Declared::Stream(decl) => tables.may_read(kind, decl),
            };
            if !within {
                return Err(CEILING);
            }
        }
        Ok(found)
    }
}

/// What a name that the catalog does not have is written down as: whoever is
/// refused writes no text of their own choosing into the home.
const UNKNOWN: &str = "unknown";

/// A decision's row, before it has a place. Nobody's call has none.
fn row(core: &Core, met: &Met) -> Result<DecisionRow, Refusal> {
    let (name, stream) = match &met.named {
        Named::Operation(name) => {
            let known = core.catalog.operation(name).is_some();
            (known.then(|| name.to_string()), false)
        }
        Named::Stream(name) => {
            let known = core.catalog.stream(name).is_some();
            (known.then(|| name.to_string()), true)
        }
    };
    let named = name.unwrap_or_else(|| UNKNOWN.to_owned());
    let scope = match met.reach {
        Some(Reach::Shared(thread)) => Some(thread.to_string()),
        Some(Reach::Own | Reach::Unscoped) | None => None,
    };
    let actor = met.caller.actor().ok_or(NOBODY)?;
    Ok(DecisionRow {
        id: 0,
        person: met.caller.person().ok_or(NOBODY)?,
        place: 0,
        actor: serde_json::to_string(&actor).ok(),
        named,
        stream,
        scope,
        digest: met.digest.filter(|_| met.once),
        idem: met.idem.as_ref().map(|key| key.as_str().to_owned()),
        admitted: false,
        refusal: None,
        at: core.store.now().0,
        ended_at: None,
        came_to: None,
        read_scopes: None,
        more: 0,
        card: met.alone.card(),
    })
}

pub(crate) fn written(why: &Refusal) -> Option<String> {
    serde_json::to_string(why).ok()
}

/// What an earlier call under the same key says of this one.
fn again(core: &Core, earlier: &DecisionRow, row: &DecisionRow) -> Result<Recorded, GateRejection> {
    if earlier.named != row.named || earlier.digest != row.digest {
        return Err(KEY_TAKEN.into());
    }
    if earlier.ended_at.is_none() {
        let at_work = core.at_work.has(RecordId(earlier.id));
        return Err(if at_work { STILL_AT_WORK } else { NOT_KNOWN }.into());
    }
    // What was kept and does not read is not what was never kept.
    let read = earlier.read_scopes.as_deref();
    let read = read.map(serde_json::from_str::<ScopeSet>).transpose();
    let read = read.map_err(|_| NOT_KNOWN);
    match &earlier.refusal {
        None => {
            let read = read?.ok_or(NOT_KNOWN)?;
            Ok(Recorded::Again(RecordId(earlier.id), read))
        }
        // Another turn may have been asked elsewhere, and what this one was
        // told of the thread it was in is not for that one.
        Some(_) if earlier.actor != row.actor => Err(KEY_TAKEN.into()),
        // Its owner refused it, and refuses it so again: from what that was
        // told from, which a refusal of before this was kept does not say.
        Some(why) => {
            let why: Refusal = serde_json::from_str(why).unwrap_or(NOT_KNOWN);
            Err(GateRejection::from(why).told_from(read?.unwrap_or_default()))
        }
    }
}

/// Who holds a key.
pub(crate) enum Holder {
    Nobody,
    /// The call of this decision did, and its time is over: the decision goes
    /// in the write that decides the next call under the key, if it is not gone
    /// yet (`purge::forget`).
    Over(u64),
    By(Box<DecisionRow>),
}

impl Holder {
    pub(crate) fn by(self) -> Option<DecisionRow> {
        match self {
            Self::By(earlier) => Some(*earlier),
            Self::Nobody | Self::Over(_) => None,
        }
    }
}

/// Who holds `person`'s key `idem` at `now`. A call that was admitted
/// `IDEMPOTENCY_RETENTION_MS` ago holds it no more. While it is still being
/// answered it holds its key however long that takes.
pub(crate) fn holder(
    core: &Core,
    rows: &Rows<'_, '_>,
    person: PersonId,
    idem: &str,
    now: u64,
) -> Result<Holder, Refusal> {
    let Some(earlier) = rows.decision_of(person, idem)? else {
        return Ok(Holder::Nobody);
    };
    let is_over = now.saturating_sub(earlier.at) >= IDEMPOTENCY_RETENTION_MS;
    Ok(if !is_over || core.at_work.has(RecordId(earlier.id)) {
        Holder::By(Box::new(earlier))
    } else {
        Holder::Over(earlier.id)
    })
}

/// Whether `why` is that the disk is nearly full.
fn is_full(why: &Refusal) -> bool {
    *why == Refusal::from(StoreError::Depleted)
}

/// Once, and `met` written down as let in, in the one write.
/// What it answers within is decided, and what it fails with is that nothing
/// was.
fn once(
    core: &Core,
    tx: &WriteTx<'_>,
    mut row: DecisionRow,
    met: &Met,
) -> Result<Result<Recorded, GateRejection>, Refusal> {
    let (rows, now) = (core.rows_mut(tx), tx.now().0);
    row.at = now;
    if met.once
        && let Some(idem) = &row.idem
    {
        match holder(core, &rows, row.person, idem, now)? {
            Holder::Nobody | Holder::Over(_) if met.is_forgotten(tx.now()) => {
                return Ok(Err(NOT_KNOWN.into()));
            }
            Holder::Nobody => {}
            Holder::Over(earlier) => rows.drop_decision(earlier)?,
            Holder::By(earlier) => return Ok(again(core, &earlier, &row)),
        }
    }
    rows.add_decision(&mut row)?;
    // At work before anyone else can read the row.
    let working = core.at_work.begin(RecordId(row.id));
    Ok(Ok(Recorded::First(Some(working))))
}

/// Whether `person`'s account was closed since what `record` recorded was
/// asked for.
pub(crate) fn is_closed_since(
    rows: &Rows<'_, '_>,
    person: PersonId,
    record: Seq,
) -> Result<bool, Refusal> {
    let row = rows.person(person)?;
    Ok(row.is_some_and(|row| row.closed_since(record)))
}

/// What `found` comes to for work of `person`'s, started by `via` if it was
/// by something that acts for them: a right that is gone is gone for it, and
/// what waits for their account to be read waits. What was asked for by
/// `record`, and the account closed after, is over for good.
pub(crate) fn go_on(
    found: Result<Found, Refusal>,
    rows: &Rows<'_, '_>,
    person: PersonId,
    via: Option<StandingId>,
    record: Seq,
) -> Result<GoOn, Refusal> {
    if is_closed_since(rows, person, record)? {
        return Ok(GoOn::Never);
    }
    match found.and_then(|_| people::unpaused(rows, person, via)) {
        Ok(()) => Ok(GoOn::Now),
        Err(why) if people::is_paused(&why) => Ok(GoOn::Later),
        Err(why) if why.class == Class::Unauthenticated => Ok(GoOn::Never),
        Err(why) => Err(why),
    }
}

impl Judge for Live {
    fn admit(
        &self,
        core: &Core,
        tx: &ReadTx<'_>,
        decl: &'static OpDecl,
        met: &Met,
    ) -> Result<Found, Refusal> {
        Asked::of(met, Declared::Operation(decl)).found(core, tx)
    }

    fn fresh<'a>(
        &'a self,
        core: &'a Arc<Core>,
        decl: &'static OpDecl,
        met: &'a Met,
        basis: &'a Basis,
        asked: Arguments<'a>,
    ) -> BoxFuture<'a, Result<(), GateRejection>> {
        let (held, members) = (core.clone(), asked.0.clone());
        let digest = met.digest.ok_or(MISDECLARED);
        let drawn = digest.and_then(|digest| Ok((digest, deck::Drawn::new()?)));
        let change = drawn.map(|(digest, drawn)| deck::Change {
            decl,
            digest,
            basis: basis.clone(),
            session: met.caller.session().map(|session| session.id()),
            device: met.caller.device().map(|device| device.home().clone()),
            confirmation: met.confirmation,
            drawn,
        });
        Box::pin(async move {
            let change = change.map_err(|why| why.at(Stage::Fresh))?;
            // A card that is raised is kept: the call is refused with it,
            // and the write commits all the same. A change that only takes
            // authority away is asked for in the lane of such changes, which
            // a home whose storage is depleted still takes.
            let lane = if met.reduces {
                Lane::Control
            } else {
                Lane::Normal
            };
            let decided = core.store.write(lane, move |tx| {
                Ok::<_, Refusal>(deck::fresh(&held, tx, &change, Arguments(&members)))
            });
            let decided = decided.await?;
            if let Some(card) = decided.as_ref().err().and_then(GateRejection::card)
                && deck::only_takes(decl)
            {
                met.alone.is_of(basis.found.through, card);
            }
            decided
        })
    }

    fn open(
        &self,
        core: &Core,
        tx: &ReadTx<'_>,
        decl: &'static StreamDecl,
        met: &Met,
    ) -> Result<Found, Refusal> {
        Asked::of(met, Declared::Stream(decl)).found(core, tx)
    }

    fn watch(
        &self,
        core: &Core,
        person: PersonId,
        via: Option<StandingId>,
        thread: Option<SharedThreadId>,
    ) -> Token {
        core.rights.of(person, via, thread)
    }

    fn record<'a>(
        &'a self,
        core: &'a Arc<Core>,
        met: &'a Met,
        basis: &'a Basis,
        footing: &'a Arc<Footing>,
    ) -> BoxFuture<'a, Result<Recorded, GateRejection>> {
        Box::pin(async move {
            // What is not recorded writes nothing, and waits for no writer.
            if !met.recorded {
                return Ok(Recorded::First(None));
            }
            let unhanded = |why: Refusal| GateRejection::from(why).unhanded();
            if let Some(tried) = met.tried {
                core.count(&[tried]).map_err(unhanded)?;
            }
            let row = DecisionRow {
                admitted: true,
                ..row(core, met)?
            };
            if let Some(earlier) = &met.earlier {
                return again(core, earlier, &row);
            }
            if !met.reduces {
                let writes = |lane| {
                    let (held, of, row) = (core.clone(), met.clone(), row.clone());
                    core.store.write(lane, move |tx| once(&held, tx, row, &of))
                };
                let mut decided = writes(Lane::Audit).await;
                // What gives room back is written down where it is done.
                if met.gives_room && matches!(&decided, Err(why) if is_full(why)) {
                    decided = writes(Lane::Room).await;
                }
                return match decided {
                    // A home without room lets it in, and takes nothing on for
                    // it: neither does its row.
                    Err(why) if met.light && is_full(&why) => Ok(Recorded::First(None)),
                    // What `once` finds of an earlier call is that one's own.
                    decided => decided.map_err(unhanded)?,
                };
            }
            if met.is_forgotten(core.store.now()) {
                return Err(NOT_KNOWN.into());
            }
            let reach = met.reach.unwrap_or(Reach::Unscoped);
            let whose = (reach, basis.found.athanor);
            let said = (self.unsaid(core, met).ok_or(NOBODY)?, met.if_changed);
            let taking = Taking::new(row, whose, footing.clone(), said);
            Ok(Recorded::Takes(Arc::new(taking)))
        })
    }

    fn keep<'a>(
        &'a self,
        core: &'a Arc<Core>,
        met: &'a Met,
        ended: Result<Option<CameTo>, &'a Refusal>,
    ) -> BoxFuture<'a, ()> {
        Box::pin(async move {
            let (came_to, refused) = (ended.ok().flatten(), ended.err());
            let waits = refused.is_some_and(|why| why.stage == Stage::Fresh);
            if let Some(tried) = met.tried.filter(|_| waits) {
                // It is refused already, whether or not that was too often.
                let _: Result<(), Refusal> = core.count(&[tried]);
            }
            let (Ok(row), Some(by)) = (row(core, met), Counted::of(&met.caller)) else {
                return;
            };
            // It holds no key, and none is kept of it: whoever is refused
            // writes no text of their own choosing into the home.
            let row = DecisionRow {
                idem: None,
                digest: None,
                admitted: refused.is_none(),
                refusal: refused.and_then(written),
                came_to,
                ended_at: Some(row.at),
                ..row
            };
            let alike = (refused.map(|why| why.class), met.alone.whose());
            tally::keeps(core, by, alike, row).await;
        })
    }

    fn unsaid(&self, core: &Arc<Core>, met: &Met) -> Option<Unsaid> {
        let row = DecisionRow {
            idem: None,
            digest: None,
            admitted: true,
            ..row(core, met).ok()?
        };
        let by = Counted::of(&met.caller)?;
        Some(Unsaid::of(core, by, (None, met.alone.whose()), row))
    }

    fn finish<'a>(
        &'a self,
        core: &'a Arc<Core>,
        record: RecordId,
        lane: Lane,
        ended: Ended,
    ) -> BoxFuture<'a, ()> {
        let ends = move |lane| {
            let (held, ended) = (core.clone(), ended.clone());
            core.store.write(lane, move |tx| {
                let rows = held.rows_mut(tx);
                let Some(mut row) = rows.decision(record.0)? else {
                    return Ok(());
                };
                row.digest = row.digest.filter(|_| !ended.frees_key());
                row.refusal = ended.refused.as_ref().and_then(written);
                row.ended_at = Some(tx.now().0);
                row.came_to = ended.came_to;
                // Told to whoever makes the call again.
                let read = row.digest.map(|_| serde_json::to_string(&ended.read).ok());
                row.read_scopes = read.flatten();
                rows.set_decision(&row).map_err(Refusal::from)
            })
        };
        Box::pin(async move {
            // An ending that is not written is what `uncertain` is said of. The
            // row is there, so one of a call that was let in while there was
            // room takes none of what is left. What gives room back is let in
            // later than that, and its ending is held to what is kept as all of it.
            let ended = ends(lane).await;
            if lane == Lane::Audit && ended == Err(StoreError::Depleted.into()) {
                let _: Result<(), Refusal> = ends(Lane::Control).await;
            }
        })
    }

    fn whose(
        &self,
        rows: &Rows<'_, '_>,
        person: PersonId,
        via: Option<StandingId>,
    ) -> Result<Found, Refusal> {
        // One that could not be read is no right that ended.
        whose(rows, person, via).map_err(|why| match why.class {
            Class::Unauthenticated => ENDED,
            _ => why,
        })
    }

    fn may_go_on(
        &self,
        rows: &Rows<'_, '_>,
        person: PersonId,
        via: Option<StandingId>,
        record: Seq,
    ) -> Result<GoOn, Refusal> {
        go_on(whose(rows, person, via), rows, person, via, record)
    }

    fn administers(&self, rows: &Rows<'_, '_>, found: &Found) -> Result<bool, Refusal> {
        // Whatever a standing asks for is under its kind's ceiling: what it
        // calls itself, and what an attempt or a step it started calls.
        if let Some(standing) = found.via {
            let (_, kind) = self.hold(rows, standing)?;
            if !authority::tables().reaches_home(kind) {
                return Ok(false);
            }
        }
        administrator(rows, found.person)
    }

    fn stands(&self, rows: &Rows<'_, '_>, basis: &Basis) -> Result<StandingRev, Refusal> {
        let found = &basis.found;
        goes_on(
            rows,
            found.person,
            basis.session.as_ref(),
            basis.device.as_ref(),
        )?;
        let now = whose(rows, found.person, found.via).map_err(|_| ENDED)?;
        if !basis.reduces {
            people::unpaused(rows, found.person, found.via)?;
        }
        if basis.of_the_home && !administrator(rows, found.person)? {
            return Err(ENDED);
        }
        if now.athanor == found.athanor && now.standing == found.standing {
            Ok(now.standing)
        } else {
            Err(ENDED)
        }
    }
}

#[cfg(test)]
mod tests {
    use arca::testkit;

    use super::*;

    #[tokio::test]
    async fn a_right_ends_by_the_commit_that_takes_it_away_and_by_no_other() {
        let (store, rights) = (testkit::store(), Arc::new(Rights::default()));
        let [person, other] = [1, 2].map(|n| PersonId::mint(1, [n; 10]));
        let [chat, beside] = [1, 2].map(|n| StandingId::mint(1, [n; 10]));
        let [thread, elsewhere] = [1, 2].map(|n| SharedThreadId::mint(1, [n; 10]));
        let held = [
            (person, None, None),
            (person, None, Some(thread)),
            (person, None, Some(elsewhere)),
            (person, Some(chat), None),
            (person, Some(beside), Some(thread)),
            (other, None, Some(thread)),
        ];
        let held = held.map(|(person, via, thread)| rights.of(person, via, thread));
        let cancelled = || held.each_ref().map(Token::is_cancelled);
        type Ends = fn(&Arc<Rights>, &WriteTx<'_>, PersonId, StandingId, SharedThreadId);
        let standing: Ends = |rights, tx, _, chat, _| rights.end_standing(tx, chat);
        let seat: Ends = |rights, tx, person, _, thread| rights.end_seat(tx, person, thread);
        let whole: Ends = |rights, tx, person, _, _| rights.end_person(tx, person);
        for (ends, after) in [
            (standing, [false, false, false, true, false, false]),
            (seat, [false, true, false, true, true, false]),
            (whole, [true, true, true, true, true, false]),
        ] {
            let before = cancelled();
            for stays in [false, true] {
                let ending = rights.clone();
                let ended = store.write(Lane::Control, move |tx| {
                    ends(&ending, tx, person, chat, thread);
                    if stays { Ok(()) } else { Err(ENDED) }
                });
                assert_eq!(ended.await.is_ok(), stays);
                assert_eq!(cancelled(), if stays { after } else { before });
            }
        }
        // One that nobody has any more is not kept.
        for nth in 0..1_000_u64 {
            let [.., a, b] = nth.to_be_bytes();
            let never_was = SharedThreadId::mint(2, [a, b, 0, 0, 0, 0, 0, 0, 0, 0]);
            drop(rights.of(other, None, Some(never_was)));
        }
        let waited_for = 1;
        assert_eq!(rights.held().len(), waited_for + 1);
        assert!(!cancelled()[5]);
        // Whoever comes after an end is not ended by it.
        let after = [(Some(chat), None), (None, Some(thread))];
        let after = after.map(|(via, thread)| rights.of(person, via, thread));
        assert_eq!(after.map(|token| token.is_cancelled()), [false; 2]);
    }
}
