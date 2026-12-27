// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The judge that ships: every step of admission, read from the home's own
//! rows.

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex, PoisonError};

use arca::{Lane, ReadTx, StandingRev, WriteTx};
use prima::op::{CallerClass, Effect, Reduces, ScopeClass};
use prima::task::{BoxFuture, Canceller, Token};
use prima::{
    Class, EntryRef, FrameId, GateRejection, OpDecl, PersonId, Reason, Refusal, Revision,
    SharedThreadId, Stage, StandingId, StreamDecl,
};

use crate::Core;
use crate::authority::{self, CallerKind, StandingKind};
use crate::cards::Arguments;
use crate::channels::CHANNELS;
use crate::deck;
use crate::devices::{self, Connection};
use crate::frames::{self, FrameBinding, names};
use crate::gate::{
    Basis, Caller, Decided, ENDED, Ended, Found, IDEMPOTENCY_RETENTION_MS, Judge, KEY_TAKEN, Met,
    NOBODY, NOT_KNOWN, NOWHERE, Named, Reach, RecordId, Recorded, STILL_AT_WORK, Session,
};
use crate::people;
use crate::rates::{Counting, Tried};
use crate::rows::{AthanorRow, DecisionRow, StandingState};
use crate::shared_threads::Seats;
use crate::standings::{self, Acting};
use crate::tables::{Rows, RowsMut, SanctumTables};

pub(crate) struct Live;

const NOT_THIS_CALLER: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("caller_not_allowed"),
    "This cannot be asked for this way.",
)
.at(Stage::Who);
const CEILING: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("above_ceiling"),
    "This cannot be done from here. Open CYFR to do it.",
)
.at(Stage::May);
const NO_FRAME: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("frame_not_found"),
    "There is no such frame.",
)
.at(Stage::May);
pub(crate) const NOT_A_FRAMES: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("not_a_frames_to_ask"),
    "A frame cannot do this.",
)
.at(Stage::May);

const UNDECLARED: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("undeclared"),
    "This tincture does not name that reagent.",
)
.at(Stage::May);

/// One token for everyone who reads or works by the same right: cancelled
/// when that right is taken away, and never before.
///
/// Whether a right stands is the rows' to say. This only wakes whoever waits,
/// so a right is ended here by the commit that changes its rows, and a token
/// is taken before they are read: whoever took one by then is told, and
/// whoever takes one later reads that the right is gone.
#[derive(Default)]
pub(crate) struct Rights(Mutex<Held>);

/// By whose right, by which of their standings, and in which shared thread.
type Held = BTreeMap<(PersonId, Option<StandingId>, Option<SharedThreadId>), (Canceller, Token)>;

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
        let entry = held.entry((person, via, thread));
        let (_, token) = entry.or_insert_with(Token::new);
        token.clone()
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
            rights
                .held()
                .retain(|(person, via, thread), (canceller, _)| {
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
        standing: StandingRev(Revision(revision)),
    })
}

/// Whether `person` administers the home, as the rows have them now.
fn administrator(rows: &Rows<'_, '_>, person: PersonId) -> Result<bool, Refusal> {
    let row = rows.person(person)?;
    Ok(row.is_some_and(|row| row.admitted && row.administrator))
}

/// Whether what `person` calls by goes on, as the rows have it: the session
/// was not ended, and the device is let in. Whoever holds either is told
/// only after its row has committed, and others read meanwhile.
fn goes_on(
    rows: &Rows<'_, '_>,
    person: PersonId,
    session: Option<&Session>,
    device: Option<&Connection>,
) -> Result<(), Refusal> {
    if let Some(session) = session {
        let row = rows.session(session.id())?;
        if row.is_none_or(|row| row.ended) {
            return Err(ENDED);
        }
    }
    if let Some(device) = device
        && !devices::stands(rows, device.kid, person)?
    {
        return Err(ENDED);
    }
    Ok(())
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
    frame: Option<FrameId>,
    kernel_only: bool,
    /// Whether it is a run of an entry: what a frame's invoke is.
    invokes: bool,
    resource: Option<String>,
}

impl Asked {
    fn of(met: &Met, declared: Declared) -> Self {
        let (class, scope, kernel_only) = match declared {
            Declared::Operation(decl) => (decl.caller, decl.scope, decl.kernel_only),
            Declared::Stream(decl) => (decl.caller, decl.scope, decl.kernel_only),
        };
        Self {
            caller: met.caller.clone(),
            declared,
            class,
            scope,
            reach: met.reach,
            frame: met.frame,
            kernel_only,
            invokes: false,
            resource: met.resource.clone(),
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
        let found = whose(&rows, person, via)?;
        // Whoever calls by what is over is told that, and nothing of who
        // sits where.
        let (session, device) = (self.caller.session(), self.caller.device());
        let going = session.map(|it| &it.going).or(device.map(|it| &it.going));
        if going.is_some_and(|it| it.is_over(tx.now())) {
            return Err(ENDED);
        }
        goes_on(&rows, person, session, device)?;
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
        let of_caller = match &self.caller {
            Caller::Person(caller) => caller.frame,
            Caller::Anonymous(_) | Caller::Standing(_) | Caller::Run(_) | Caller::Turn(_) => None,
        };
        match (of_caller, self.frame) {
            (None, None) => {}
            (Some(one), Some(other)) if one != other => return Err(NO_FRAME),
            (frame, said) => self.framed(core, tx, &found, frame.or(said))?,
        }
        Ok(found)
    }

    /// May, for a frame's own message: the frame is open in the caller's
    /// session, and what it asks is a run of a reagent its release declares.
    fn framed(
        &self,
        core: &Core,
        tx: &ReadTx<'_>,
        found: &Found,
        frame: Option<FrameId>,
    ) -> Result<(), Refusal> {
        let (Some(session), Some(frame)) = (self.caller.session(), frame) else {
            return Err(NO_FRAME);
        };
        let entered = frames::own(core, tx, frame, Some(session));
        let (row, grant, _) = entered.map_err(|why| why.at(Stage::May))?;
        if row.person != found.person {
            return Err(NO_FRAME);
        }
        let asked = self.resource.as_deref().map(EntryRef::parse);
        // What a visit runs would run as the share's owner, and this caller
        // is the visitor. A shared thread's page does nothing in anybody's
        // athanor: those who sit there gave it to the thread, and not to
        // whoever opens it.
        let theirs = row.share.is_none() && !matches!(row.binding, FrameBinding::Shared(_));
        let asks = !self.kernel_only && self.invokes && theirs;
        let (true, Some(Ok(asked))) = (asks, asked) else {
            return Err(NOT_A_FRAMES);
        };
        // A page that was replaced is another page: its frames are over.
        let facts = core.entries.frame(&tx.athanor(&grant), &row.entry)?;
        let facts = facts.filter(|facts| facts.manifest == row.manifest);
        let facts = facts.ok_or(NO_FRAME)?;
        if facts.invokes.iter().any(|entry| names(&asked, entry)) {
            Ok(())
        } else {
            Err(UNDECLARED)
        }
    }
}

/// A decision's row, before it has a place. Nobody's call has none.
fn row(met: &Met) -> Result<DecisionRow, Refusal> {
    let (named, stream) = match &met.named {
        Named::Operation(name) => (name.to_string(), false),
        Named::Stream(name) => (name.to_string(), true),
    };
    let scope = match met.reach {
        Some(Reach::Shared(thread)) => Some(thread.to_string()),
        Some(Reach::Own | Reach::Unscoped) | None => None,
    };
    let actor = met.caller.actor().ok_or(NOBODY)?;
    Ok(DecisionRow {
        id: 0,
        person: met.caller.person().ok_or(NOBODY)?,
        actor: serde_json::to_string(&actor).ok(),
        named,
        stream,
        scope,
        digest: met.digest,
        bytes: met.bytes as u64,
        idem: met.idem.as_ref().map(|key| key.as_str().to_owned()),
        keyed: false,
        admitted: false,
        refusal: None,
        at: 0,
        ended_at: None,
        answer_bytes: 0,
        read_scopes: None,
    })
}

fn written(why: &Refusal) -> Option<String> {
    serde_json::to_string(why).ok()
}

/// What an earlier call under the same key says of this one.
fn again(core: &Core, earlier: &DecisionRow, row: &DecisionRow) -> Result<Recorded, Refusal> {
    if earlier.named != row.named || earlier.digest != row.digest {
        return Err(KEY_TAKEN);
    }
    if earlier.ended_at.is_none() {
        let at_work = core.at_work.has(RecordId(earlier.id));
        return Err(if at_work { STILL_AT_WORK } else { NOT_KNOWN });
    }
    match &earlier.refusal {
        None => {
            let read = earlier.read_scopes.as_deref();
            let read = read.and_then(|text| serde_json::from_str(text).ok());
            let read = read.ok_or(NOT_KNOWN)?;
            Ok(Recorded::Again(RecordId(earlier.id), read))
        }
        // Its owner refused it, and refuses it so again.
        Some(why) => Err(serde_json::from_str(why).unwrap_or(NOT_KNOWN)),
    }
}

/// The call that holds `person`'s key `idem` at `now`, if one does. One that
/// was admitted `IDEMPOTENCY_RETENTION_MS` ago holds it no more: that is
/// written here, in the write that decides the next call under it, and what
/// was decided of it stays written. While it is still being answered it holds
/// its key however long that takes.
fn holder(
    core: &Core,
    rows: &RowsMut<'_, '_>,
    person: PersonId,
    idem: &str,
    now: u64,
) -> Result<Option<DecisionRow>, Refusal> {
    let Some(mut earlier) = rows.decision_of(person, idem)? else {
        return Ok(None);
    };
    let is_over = now.saturating_sub(earlier.at) >= IDEMPOTENCY_RETENTION_MS;
    if !is_over || core.at_work.has(RecordId(earlier.id)) {
        return Ok(Some(earlier));
    }
    earlier.keyed = false;
    rows.set_decision(&earlier)?;
    Ok(None)
}

/// Whether a call that is `refused` or not came as far as to be counted:
/// one that raised its card did.
fn is_counted(refused: Option<&Refusal>) -> bool {
    refused.is_none_or(|why| why.stage == Stage::Fresh)
}

/// Once and recorded, in the one write, which counts the call as `tried`.
fn record(
    core: &Core,
    tx: &WriteTx<'_>,
    mut row: DecisionRow,
    refused: Option<Refusal>,
    tried: Option<Tried>,
    (once, recorded): (bool, bool),
) -> Result<Result<Recorded, Refusal>, Refusal> {
    let (rows, now) = (core.rows_mut(tx), tx.now().0);
    row.id = rows.last_decision()? + 1;
    row.at = now;
    let counted = match tried.filter(|_| is_counted(refused.as_ref())) {
        Some(tried) => Live.counts(&rows, &tried, tx.now()),
        None => Ok(()),
    };
    let refused = refused.or(counted.err());
    let held = match (&refused, &row.idem) {
        (None, Some(idem)) if once => holder(core, &rows, row.person, idem, now)?,
        _ => None,
    };
    let decided = match (refused, held) {
        (Some(why), _) => Err(why),
        (None, Some(earlier)) => match again(core, &earlier, &row) {
            Ok(repeat) => return Ok(Ok(repeat)),
            Err(why) => Err(why),
        },
        (None, None) => Ok(()),
    };
    match decided {
        Err(why) => {
            // A call that was refused holds no key, and none is kept of it:
            // whoever is refused writes no text of their own choosing into
            // the home.
            row.idem = None;
            row.refusal = written(&why);
            row.ended_at = Some(now);
            rows.add_decision(&row)?;
            Ok(Err(why))
        }
        Ok(()) if !recorded => Ok(Ok(Recorded::First(None))),
        // A subscription is decided and has no answer to wait for.
        Ok(()) if row.stream => {
            row.admitted = true;
            row.ended_at = Some(now);
            rows.add_decision(&row)?;
            Ok(Ok(Recorded::First(None)))
        }
        Ok(()) => {
            row.admitted = true;
            row.keyed = once;
            rows.add_decision(&row)?;
            // At work before anyone else can read the row.
            let working = core.at_work.begin(RecordId(row.id));
            Ok(Ok(Recorded::First(Some(working))))
        }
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
        let mut asked = Asked::of(met, Declared::Operation(decl));
        let of_an_entry = |resource: &prima::op::Resource| resource.kind == "entry";
        asked.invokes =
            decl.effect == Effect::Execute && decl.resource.as_ref().is_some_and(of_an_entry);
        asked.found(core, tx)
    }

    fn fresh<'a>(
        &'a self,
        core: &'a Arc<Core>,
        decl: &'static OpDecl,
        met: &'a Met,
        found: &'a Found,
        asked: Arguments<'a>,
    ) -> BoxFuture<'a, Result<(), GateRejection>> {
        let (held, members) = (core.clone(), asked.0.clone());
        let change = deck::Drawn::new().map(|drawn| deck::Change {
            decl,
            digest: met.digest,
            found: *found,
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
            let lane = match decl.reduces_authority {
                Reduces::Yes => Lane::Control,
                Reduces::No | Reduces::ByCard | Reduces::ByArguments => Lane::Normal,
            };
            let decided = core.store.write(lane, move |tx| {
                Ok::<_, Refusal>(deck::fresh(&held, tx, &change, Arguments(&members)))
            });
            decided.await?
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
        decided: Decided<'a>,
    ) -> BoxFuture<'a, Result<Recorded, GateRejection>> {
        let refused = match decided {
            Decided::Admitted => None,
            Decided::Refused(why) => Some(why.refusal().clone()),
        };
        let (held, row, tried) = (core.clone(), row(met), met.tried);
        let flags = (met.once, met.recorded);
        // A read that is not recorded and holds no key writes nothing, and
        // waits for no writer.
        let unwritten = refused.is_none() && !met.recorded && !met.once;
        Box::pin(async move {
            if unwritten {
                return Ok(Recorded::First(None));
            }
            let row = row?;
            let asked_again = refused.clone();
            let written = core
                .store
                .write(Lane::Audit, move |tx| {
                    record(&held, tx, row, refused, tried, flags)
                })
                .await?;
            match (written, asked_again) {
                // Whoever refused it says so. This wrote it down.
                (Err(_), Some(_)) => Ok(Recorded::First(None)),
                (written, _) => Ok(written?),
            }
        })
    }

    fn finish<'a>(
        &'a self,
        core: &'a Arc<Core>,
        record: RecordId,
        ended: Ended,
    ) -> BoxFuture<'a, ()> {
        let held = core.clone();
        Box::pin(async move {
            let write = core.store.write(Lane::Audit, move |tx| {
                let rows = held.rows_mut(tx);
                let Some(mut row) = rows.decision(record.0)? else {
                    return Ok(());
                };
                row.keyed = row.keyed && !ended.frees_key();
                row.refusal = ended.refused.as_ref().and_then(written);
                row.ended_at = Some(tx.now().0);
                row.answer_bytes = ended.bytes as u64;
                // Told to whoever makes the call again.
                let repeats = row.keyed && ended.refused.is_none();
                row.read_scopes = repeats
                    .then(|| serde_json::to_string(&ended.read).ok())
                    .flatten();
                rows.set_decision(&row).map_err(Refusal::from)
            });
            // An ending that is not written is what `uncertain` is said of.
            let _: Result<(), Refusal> = write.await;
        })
    }

    fn whose(
        &self,
        rows: &Rows<'_, '_>,
        person: PersonId,
        via: Option<StandingId>,
    ) -> Result<Found, Refusal> {
        whose(rows, person, via).map_err(|_| ENDED)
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
        // Whoever comes after an end is not ended by it.
        let after = [(Some(chat), None), (None, Some(thread))];
        let after = after.map(|(via, thread)| rights.of(person, via, thread));
        assert_eq!(after.map(|token| token.is_cancelled()), [false; 2]);
    }
}
