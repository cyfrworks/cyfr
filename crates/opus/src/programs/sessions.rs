// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Sessions of programs: how one is opened, who may go on with it, and the
//! one place it ends.
//!
//! A session goes on as an execution its athanor's rows hold open, at the
//! generation of whoever holds it, so that what it does is entered for with
//! nobody there. It is written down before its process is asked for, and the
//! name its process has is, too. Once it was asked for it is asked for again
//! by that name alone, which is the same process however often it is, and
//! never at another start of the service: it may have run there.

use std::sync::Arc;

use arca::{AthanorGrant, AthanorTx, Head, Lane, OutboxRecord, RecordKind, ScopedTx, Tx, WriteTx};
use prima::{
    AthanorId, Class, Generation, PersonId, Reason, Refusal, Revision, RunId, Seq, StandingId,
};
use sanctum::{Execution, ProgramSessionEnded, ProgramVersion};
use serde_json::json;

use super::brain::NO_BRAIN;
use super::held::{Asked, Held, Holds, Live, New, Wanted, lock};
use super::resume::nonce;
use super::rows::{self, Opens, Program, Session};
use super::{NO_PROGRAM, NO_SESSION, NOT_KNOWN, UNANSWERED, not_done};
use crate::Opus;
use crate::core::program::PROGRAM;
use crate::core::session::{Faults, No, Over, State, in_words};
use crate::locus::backends::client::Undone;
use crate::locus::backends::message::{Open, Process, Size};
use crate::locus::backends::{Code, Lifetime};
use crate::locus::random;
use crate::ops::program::Way;
use crate::runs::{insists, undecided};
use crate::tables::OpusTables;
use crate::toolservers::ToolServers;

/// Rises when a program is changed, and when a session of one opens, runs or
/// ends, but for one that is there for one question.
pub const PROGRAMS_CHANGED: Head = Head::new("opus.program.changed");
/// Rises when a session of a program ends.
pub const SESSION_ENDED: Head = Head::of(SESSION_ENDS);
/// Owed when a session of a program ends, in its athanor's scope.
pub const SESSION_ENDS: RecordKind = sanctum::PROGRAM_SESSION_ENDED;

pub(super) const NO_USE: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("program_no_use"),
    "This program can no longer be used. You can remove it.",
);
const OTHER_WAY: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("program_other_way"),
    "The program can't be used this way. Open its terminal instead.",
);
pub(super) const TOO_MANY: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("program_sessions_limit"),
    "The program has as many sessions open as it can have. Close one first.",
);
const HELD_BACK: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("program_held_back"),
    "The program crashed too often.",
);
const SUPERSEDED: Refusal = Refusal::new(
    Class::Stale,
    Reason::new("session_superseded"),
    "This session is being used somewhere else now.",
);
pub(super) const SESSION_OVER: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("session_ended"),
    "The session has ended.",
);

/// The refusal of whatever would start a program again that is held back for
/// so long yet.
fn held_back(faults: Faults, wait_ms: u64) -> Refusal {
    let message = format!(
        "The program crashed {} times in a row. It can be started again in {}. You can open its \
         terminal at any time.",
        faults.count,
        in_words(wait_ms),
    );
    Refusal {
        message: message.into(),
        ..HELD_BACK
    }
}

/// The most sessions of one program that go on at once, as the service has
/// it, and how many that are over are kept beside them.
const MAX_OPEN: usize = 16;
pub(super) const MAX_OVER: usize = 4;
/// How often a session is made ready for a service that starts again each
/// time.
const TRIES: usize = 3;

/// Enters a person's rows in the transaction it is handed, if whoever asks
/// for them may still do so there.
pub(crate) type Enter =
    Arc<dyn for<'x> Fn(&WriteTx<'x>) -> Result<AthanorGrant<'x>, Refusal> + Send + Sync>;

/// `enter` as `Enter` has it.
pub(crate) fn entering<F>(enter: F) -> Enter
where
    F: for<'x> Fn(&WriteTx<'x>) -> Result<AthanorGrant<'x>, Refusal> + Send + Sync + 'static,
{
    Arc::new(enter)
}

pub(super) const CHANGED_SINCE: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("program_changed"),
    "The program was changed in the meantime. Look at it again.",
);
pub(super) const BEING_INSTALLED: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("program_being_installed"),
    "The program is being installed.",
);
const TERMINAL_IS_OPEN: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("program_in_use"),
    "Its terminal is open. End it first.",
);
const IT_ANSWERS: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("program_in_use"),
    "An Aqua is answering with it. Try again when it’s done.",
);
pub(super) const KEEPS_NOTHING: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("program_keeps_no_folder"),
    "The program has no folder of its own: what it writes is deleted as each session ends. Give \
     it a folder first.",
);

/// Whose the session is, and what it goes on as.
fn claimed(live: &Live) -> (PersonId, Execution) {
    let claim = Execution::Run {
        run: live.id,
        attempt: live.generation(),
    };
    (live.person, claim)
}

/// Why a session was not opened, and what it ended by, where it had begun and
/// somebody found that.
pub(super) struct NotOpened {
    pub(super) why: Refusal,
    pub(super) ended: Option<Over>,
}

impl From<Refusal> for NotOpened {
    fn from(why: Refusal) -> Self {
        Self { why, ended: None }
    }
}

impl From<NotOpened> for Refusal {
    fn from(not: NotOpened) -> Self {
        not.why
    }
}

/// A session somebody asks for.
pub(super) struct Wants {
    /// The program, as its person calls it.
    pub(super) program: String,
    pub(super) way: Way,
    /// What its process runs under, where the last one there has to be gone
    /// first. None for one that runs beside every other.
    pub(super) key: Option<String>,
    /// The words after its command, and its terminal's size.
    pub(super) argv: Vec<String>,
    pub(super) size: Option<Size>,
    pub(super) call_key: Option<String>,
    /// Who answers for it, and what of theirs it is started by.
    pub(super) person: PersonId,
    pub(super) standing: Option<StandingId>,
    pub(super) does: Does,
}

/// What a session is for.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Does {
    /// What its person has the program for.
    Work,
    /// One question to it, of which its person hears the answer alone.
    Ask,
    /// Its terminal, where its person finds out what is wrong with it.
    Terminal,
    /// Installs the program, as it was at this revision, in the folder it
    /// keeps. Nothing else of its person's is there, and it is shown nothing of
    /// their vault: what installs a program is its maker's, not the program they
    /// signed for.
    Install(u64),
    /// Signs its person in to the program, as it was at this revision, at a
    /// terminal of it: that stays in the folder it keeps.
    SignIn(u64),
}

impl Program {
    /// Whether it is the program that its person saw at the revision `seen`,
    /// and one for thinking that keeps what it is installed as and signed in to.
    pub(super) fn is_kept_as(&self, seen: u64) -> Result<(), Refusal> {
        if self.way != Some(Way::Brain) {
            return Err(NO_BRAIN);
        }
        if self.revision != seen {
            return Err(CHANGED_SINCE);
        }
        self.definition.is_kept().then_some(()).ok_or(KEEPS_NOTHING)
    }
}

/// The refusal of whatever is asked of a session that ended so.
pub(super) fn over(over: Option<&Over>) -> Refusal {
    match over {
        Some(over) if *over == Over::ASKED => super::brain::PROGRAM_PERMISSION_DENIED,
        Some(over) => Refusal {
            message: format!("The session has ended. {}", over.says()).into(),
            ..SESSION_OVER
        },
        None => SESSION_OVER,
    }
}

/// How a session ended that the service refuses so, where it says that it
/// did.
pub(super) fn over_by(code: Code) -> Option<Over> {
    Some(match code {
        Code::StaleBoot => Over::RESTARTED,
        Code::StaleEpoch => Over::CHANGED,
        Code::UnknownOwner | Code::Lapsed | Code::EpochAhead | Code::UnknownSession => Over::LET_GO,
        Code::LifetimeOver => Over::GONE,
        _ => return None,
    })
}

/// Whether `run` is a session of `rows` that goes on, held at `attempt`.
pub(crate) fn holds(
    rows: &impl arca::ScopedRead,
    run: RunId,
    attempt: Generation,
) -> Result<bool, Refusal> {
    Ok(rows::holds(rows, run, attempt)?)
}

/// Ends the session `id` in its athanor's rows, and owes its end to whoever
/// waits for it and its process's to the service. The first end stands, one
/// that only the home's own list has too: false when it had ended.
pub(super) fn settle(
    held: &Arc<Held>,
    tx: &WriteTx<'_>,
    rows: &AthanorTx<'_, '_>,
    id: RunId,
    over: &Over,
) -> Result<bool, Refusal> {
    let first = rows::first_end(rows, id)?;
    let over = first.as_ref().unwrap_or(over);
    if !rows::end(rows, id, over)? {
        return Ok(false);
    }
    if first.is_some() {
        rows::written_end(rows, id)?;
    } else {
        rows::end_attached(rows, id, over, true)?;
    }
    let is_heard_out = |live: &Arc<Live>| live.way == Way::Brain && live.is_heard_out();
    if let Some(live) = held.live(id).filter(is_heard_out) {
        rows::heard_out(rows, (&live.server, &live.process_key), id)?;
    }
    ended(rows, id)?;
    goes(held, tx, id, over);
    Ok(first.is_none())
}

/// Owes the end of `id` to whoever waits for it. The last session of its
/// program's version ends that, too: what the version was shown is forgotten
/// with it. An end that was the program's own fault is held against it,
/// whichever version ran. At its terminal its person sees how it ended, and
/// opens it again themselves or does not, and whom they signed it in as there is
/// known to nobody else.
fn ended(rows: &impl ScopedTx, id: RunId) -> Result<(), Refusal> {
    let of = rows::session(rows, id)?.ok_or(rows::CORRUPT)?;
    if let (Some(over), Some(program)) = (&of.reason, rows::program_of(rows, &of.server)?)
        && of.way != Way::Terminal
        && of.epoch == program.epoch
    {
        let faults = program.faults.after(over, of.opened, rows.now().0);
        rows::has_faults(rows, &of.server, faults)?;
        if of.way == Way::Mcp && over.is_fault() {
            ToolServers::ends_starting(rows, &program.name)?;
        }
    }
    if of.way == Way::Terminal {
        rows::another_account(rows, &of.server)?;
    }
    let is_over = rows::version_over(rows, &of.server, of.epoch)?;
    let over = is_over.then_some(ProgramVersion {
        server: of.server,
        epoch: of.epoch,
    });
    let session = id.to_string();
    rows.emit(OutboxRecord {
        kind: SESSION_ENDS,
        source_id: session.clone(),
        source_revision: Revision(1),
        payload: json!(ProgramSessionEnded { session, over }),
    })?;
    if of.once {
        // Nobody who looks at the program saw it, nor sees how it ended.
        return Ok(rows::drop_session(rows, id)?);
    }
    rows.signal(PROGRAMS_CHANGED);
    Ok(())
}

/// Has this opening let go of the session once its end has committed.
fn goes(held: &Arc<Held>, tx: &WriteTx<'_>, id: RunId, over: &Over) {
    let (held, over) = (held.clone(), over.clone());
    tx.after_commit(move || held.ended(id, over));
}

/// Ends the session `id` with nobody's rows entered: whoever answers for it
/// is let in for this alone, as the session's own. Of a person the home lets
/// in no more nothing is entered, and the home's own list says how it ended
/// until they are (`written_down`).
pub(super) fn settle_anywhere(
    opus: &Opus,
    tx: &WriteTx<'_>,
    id: RunId,
    over: &Over,
) -> Result<bool, Refusal> {
    let home = tx.home::<OpusTables>();
    let Some(of) = rows::attached(&home, id)? else {
        return Ok(false);
    };
    let claim = Execution::Run {
        run: id,
        attempt: of.generation,
    };
    // What it was started by may act no more, or its person's account was
    // closed since, and that is no reason to leave it open: ending it takes
    // away and gives nothing.
    match opus.sanctum.looks_after(tx, of.person, claim) {
        Ok(grant) => settle(&opus.held, tx, &tx.athanor(&grant), id, over),
        Err(why) if undecided(&why) => Err(why),
        Err(_) => {
            let first = rows::end_attached(&home, id, over, false)?;
            home.signal(SESSION_ENDED);
            goes(&opus.held, tx, id, over);
            Ok(first)
        }
    }
}

/// Writes down the ends of this athanor's sessions that only the home's own
/// list says, now that its person is let in again.
pub(crate) fn written_down(rows: &AthanorTx<'_, '_>) -> Result<(), Refusal> {
    for (id, over) in rows::unwritten(rows)? {
        if rows::end(rows, id, &over)? {
            ended(rows, id)?;
        }
        rows::written_end(rows, id)?;
    }
    Ok(())
}

/// Ends every session of `athanor` that `standing` started before the record
/// at `before`, or every one where that says that its person's own place in
/// the home was taken away.
pub(crate) fn ends_under(
    opus: &Opus,
    tx: &WriteTx<'_>,
    athanor: AthanorId,
    standing: Option<StandingId>,
    before: Seq,
) -> Result<(), Refusal> {
    let home = tx.home::<OpusTables>();
    for id in rows::attached_under(&home, athanor, standing, before)? {
        settle_anywhere(opus, tx, id, &Over::RIGHT_ENDED)?;
    }
    Ok(())
}

impl Opus {
    /// Ends every session an earlier opening of the home left. It only takes
    /// away, and a home whose disk is nearly full opens all the same.
    pub(crate) async fn left_sessions(&self) -> Result<(), Refusal> {
        let store = self.sanctum.store();
        let opening = store.generation().get();
        loop {
            let opus = self.clone();
            let left = store.write(Lane::Control, move |tx| {
                let left = rows::attached_before(&tx.home::<OpusTables>(), opening)?;
                for id in &left {
                    settle_anywhere(&opus, tx, *id, &Over::REOPENED)?;
                }
                Ok::<_, Refusal>(!left.is_empty())
            });
            if !left.await? {
                return Ok(());
            }
        }
    }

    /// Opens a session, and answers it once its process runs, or once the
    /// service was asked for it and did not say: it is `opening` then, and
    /// whoever uses it asks again. One that could not be asked for, or that
    /// the service refused, has ended.
    ///
    /// It is whoever's asks, from before anything of it is written down:
    /// wherever they stop waiting for this, it is over.
    pub(super) async fn opens(&self, wants: Wants, enter: Enter) -> Result<Holds, NotOpened> {
        // Taken before anything is entered, so that no end of the right is
        // missed.
        let right = self.sanctum.watch_execution(wants.person, wants.standing);
        self.is_there(&enter).await?;
        let store = self.sanctum.store();
        let id = RunId::mint(store.now().0, random()?);
        let (wanted, is_wanted) = Wanted::new(&self.held, id);
        let (opus, opening) = (self.clone(), store.generation().get());
        let live = store.write(Lane::Normal, move |tx| {
            let owner = enter(tx)?;
            let rows = tx.athanor(&owner);
            written_down(&rows)?;
            let program = rows::program(&rows, &wants.program)?.ok_or(NO_PROGRAM)?;
            // What was let go of, or may go on no more, and whose end nobody
            // wrote down yet, does not count.
            for live in opus.held.all() {
                if live.server != program.server {
                    continue;
                }
                if live.over().is_none() && !opus.still_stands(tx, &live)? {
                    live.finds(Over::RIGHT_ENDED);
                }
                if let Some(ended) = live.over() {
                    settle(&opus.held, tx, &rows, live.id, ended)?;
                }
            }
            let mut program = rows::program(&rows, &wants.program)?.ok_or(NO_PROGRAM)?;
            if let Does::Install(seen) | Does::SignIn(seen) = wants.does {
                program.is_kept_as(seen)?;
            }
            // Two would write over each other in the folder it keeps, and whatever
            // else ran would be half of what was there and half of what comes.
            if opus.held.installs(&program.server) {
                return Err(BEING_INSTALLED);
            }
            // A sign-in that somebody left open is of no use beside another.
            if matches!(wants.does, Does::SignIn(_)) {
                for live in opus.held.signs_in(&program.server) {
                    settle(&opus.held, tx, &rows, live.id, &Over::CLOSED)?;
                }
            }
            let apart = matches!(wants.does, Does::Install(_));
            if apart {
                opus.is_cleared(tx, &rows, &program.server)?;
                program = rows::program_of(&rows, &program.server)?.ok_or(NO_PROGRAM)?;
            }
            has_room(&rows, &program, &wants)?;
            // Whoever looks after a program that ended badly is not held back.
            if let Some(wait) = program.faults.held_back_ms(tx.now().0)
                && matches!(wants.does, Does::Work | Does::Ask)
            {
                return Err(held_back(program.faults, wait));
            }
            let program = opus.lets_have(tx, &owner, program)?;
            // A brain that runs under a key goes on with what was there.
            let goes_on = wants.way == Way::Brain && wants.key.is_some();
            let key = wants.key.unwrap_or_else(|| id.to_string());
            let new = Opens {
                id,
                person: wants.person,
                standing: wants.standing,
                program: &program,
                way: wants.way,
                call_key: wants.call_key,
                opening,
                process_key: &key,
                once: wants.does == Does::Ask,
            };
            rows::add_session(&rows, &new)?;
            let once = new.once;
            let unheard = goes_on && rows::goes_on_with(&rows, (&program.server, &key), id)?;
            if !once {
                rows.signal(PROGRAMS_CHANGED);
            }
            let live = Arc::new(Live::new(New {
                id,
                athanor: owner.athanor(),
                person: wants.person,
                server: program.server,
                epoch: program.epoch,
                revision: program.revision,
                way: wants.way,
                is_shown: !apart && program.definition.shown().next().is_some(),
                loads_packs: !apart && program.definition.wire(program.way).packs,
                apart,
                once,
                unheard,
                // At its terminal it is its person's to sign in.
                asks: match wants.way {
                    Way::Brain if !apart => program.definition.keys.clone(),
                    Way::Brain | Way::Terminal | Way::Mcp => Vec::new(),
                },
                folder: program.folder,
                process_key: key,
                argv: wants.argv,
                size: wants.size,
                now: tx.now().0,
                right,
            }));
            let begun = live.clone();
            tx.after_commit(move || opus.held.begins(begun, &is_wanted));
            Ok::<_, Refusal>(live)
        });
        let live = Holds::new(live.await?, wanted);
        if live.apart {
            // Nothing of it runs before they are gone, and it may be closed meanwhile.
            tokio::select! {
                biased;
                () = live.ended.cancelled() => {}
                () = self.held.until_alone(&live.server) => {}
            }
        }
        match self.process(&live).await {
            Ok(_) => Ok(live),
            Err(why) if live.over().is_some() => {
                let ended = live.over().cloned();
                Err(NotOpened { why, ended })
            }
            Err(_) if live.asked().is_some() => Ok(live),
            Err(why) => {
                self.ends(&live, Over::refused("unavailable")).await;
                Err(why.into())
            }
        }
    }

    /// Ends whatever of the program `server` would be in the way of what is installed
    /// in its folder: what rests, and each question to it, which may renew its sign-in
    /// there. It is refused, and ends nothing, while somebody is at its terminal or a
    /// turn has it, also where either is only being opened. None begins after this,
    /// which `Held::installs` says from this commit on.
    fn is_cleared(
        &self,
        tx: &WriteTx<'_>,
        rows: &AthanorTx<'_, '_>,
        server: &str,
    ) -> Result<(), Refusal> {
        let its = |live: &Arc<Live>| live.server == server && live.over().is_none();
        let open: Vec<_> = self.held.all().into_iter().filter(its).collect();
        self.held.rests.lets_all_go(server, |rest| {
            let works = |live: &&Arc<Live>| !live.once && !rest.contains(&live.id);
            let way = open.iter().find(works).map(|live| live.way)?;
            Some(match way {
                Way::Terminal => TERMINAL_IS_OPEN,
                Way::Brain | Way::Mcp => IT_ANSWERS,
            })
        })?;
        for live in open {
            live.finds(Over::CLOSED);
            if let Some(ended) = live.over() {
                settle(&self.held, tx, rows, live.id, ended)?;
            }
        }
        Ok(())
    }

    /// What the service calls the session's process. It is asked for until
    /// the service says that it runs, by one at a time.
    pub(super) async fn process(&self, live: &Live) -> Result<String, Refusal> {
        let named = live.named.get_or_try_init(|| self.starts(live));
        tokio::select! {
            biased;
            () = live.ended.cancelled() => Err(over(live.over())),
            named = named => named.cloned(),
        }
    }

    async fn starts(&self, live: &Live) -> Result<String, Refusal> {
        for _ in 0..TRIES {
            let (asked, is_first) = match live.asked() {
                Some(asked) => {
                    self.programs_at(live.athanor).await?;
                    (asked, false)
                }
                None => (self.prepares(live).await?, true),
            };
            let packs = self.holds_packs(live, &asked).await;
            if matches!(packs, Ok(Ok(_))) {
                self.may_start(live).await?;
            }
            // From here to where it is asked for nothing else comes between.
            let locus = self.loci.programs_now(live.athanor)?;
            // The place was had anew since. Nothing is ready there, or what is was
            // let go of as the service was greeted, and nobody renews it. What may
            // run already is asked for by its name wherever it is.
            let owner = &asked.owner;
            if is_first && !(owner.is_ready_at(&locus) && self.held.has(owner)) {
                continue;
            }
            let backends = locus.backends()?;
            let opened = match packs? {
                Ok(packs) => {
                    let (nonce, name) = (nonce()?, packs.as_ref().map(|given| given.name));
                    *lock(&live.packs) = packs;
                    // From here on it may run, whatever is heard of it.
                    *lock(&live.asked) = Some(asked.clone());
                    let open = Open {
                        process: asked.process.clone(),
                        argv: live.argv.clone(),
                        size: live.size,
                        packs: name,
                        apart: live.apart,
                        nonce: nonce.clone(),
                    };
                    let opened = backends.open(&asked.owner.of, open).await;
                    opened.map(|opened| (opened, nonce))
                }
                Err(undone) => Err(undone),
            };
            match opened {
                Ok((opened, nonce)) => {
                    let named = opened.session.clone();
                    self.begins_in(live, &asked.owner.of, opened, &nonce)
                        .await?;
                    self.runs_now(live).await?;
                    return Ok(named);
                }
                Err(Undone::Lost) => return Err(UNANSWERED),
                // Another start of the service never heard of it, and it was
                // asked of no earlier one: it is made ready anew.
                Err(Undone::Refused(refused)) if is_first && refused.code == Code::StaleBoot => {
                    self.restarted(&locus, &asked.owner.of.boot);
                    *lock(&live.asked) = None;
                }
                Err(Undone::Refused(refused)) => {
                    let ended = over_by(refused.code);
                    if refused.code == Code::StaleBoot {
                        self.restarted(&locus, &asked.owner.of.boot);
                    }
                    let refusal = ended.as_ref().map(|ended| over(Some(ended)));
                    let ended = ended.unwrap_or_else(|| Over::refused(refused.code.name()));
                    self.ends(live, ended).await;
                    return Err(refusal.unwrap_or(not_done(refused.code)));
                }
            }
        }
        Err(UNANSWERED)
    }

    /// Has the service run the session's program, and writes down the name
    /// of the process that is about to be asked for.
    async fn prepares(&self, live: &Live) -> Result<Asked, Refusal> {
        for _ in 0..TRIES {
            let locus = self.programs_at(live.athanor).await?;
            let greeting = self.greeted(&locus).await?;
            let Some(owner) = self.synced(live, &locus, &greeting).await? else {
                continue;
            };
            let lifetime = Lifetime::new(&greeting.boot, random()?);
            let process = Process {
                program: PROGRAM.to_owned(),
                home_id: live.folder.clone(),
                key: live.process_key.clone(),
                mode: rows::mode(live.way),
                lifetime,
            };
            let (id, name) = (live.id, process.lifetime.as_str().to_owned());
            let is_open = self.sanctum.store().write(Lane::Normal, move |tx| {
                Ok::<_, Refusal>(rows::asks(&tx.home::<OpusTables>(), id, &name)?)
            });
            if !is_open.await? {
                return Err(over(live.over()));
            }
            return Ok(Asked { owner, process });
        }
        Err(UNANSWERED)
    }

    /// Writes down that the session's process runs, if it goes on.
    async fn runs_now(&self, live: &Live) -> Result<(), Refusal> {
        let (enter, id, once) = (self.as_session(live), live.id, live.once);
        let runs = self.sanctum.store().write(Lane::Normal, move |tx| {
            let rows = tx.athanor(&enter(tx)?);
            rows::runs(&rows, id)?;
            if !once {
                rows.signal(PROGRAMS_CHANGED);
            }
            Ok(())
        });
        match runs.await {
            Err(why) if !undecided(&why) => {
                // Whoever it was opened for may act no more, or it has ended.
                self.ends(live, Over::RIGHT_ENDED).await;
                Err(why)
            }
            said => said,
        }
    }

    /// Whether what the session goes on by stands still, whoever uses it now:
    /// one from before its person's account was closed is not theirs to go on
    /// with once they are back.
    pub(super) fn still_stands<'x>(&self, tx: &impl Tx<'x>, live: &Live) -> Result<bool, Refusal> {
        let (person, claim) = claimed(live);
        match self.sanctum.enter_execution(tx, person, claim, None) {
            Ok(_) => Ok(!live.right.is_cancelled()),
            Err(why) if undecided(&why) => Err(why),
            Err(_) => Ok(false),
        }
    }

    /// Asks that once more before anything is started for it, since making it
    /// ready takes its time, and ends it where it may go on no more.
    async fn may_start(&self, live: &Live) -> Result<(), Refusal> {
        let (sanctum, (person, claim)) = (self.sanctum.clone(), claimed(live));
        let entered = self.sanctum.store().read(move |tx| {
            let entered = sanctum.enter_execution(tx, person, claim, None);
            entered.map(drop)
        });
        match entered.await {
            Ok(()) if !live.right.is_cancelled() => Ok(()),
            Err(why) if undecided(&why) => Err(why),
            _ => {
                self.ends(live, Over::RIGHT_ENDED).await;
                Err(over(live.over()))
            }
        }
    }

    /// Enters the rows of whoever answers for the session, for as long as it
    /// goes on and they are let in.
    pub(super) fn as_session(&self, live: &Live) -> Enter {
        let (sanctum, (person, claim)) = (self.sanctum.clone(), claimed(live));
        entering(move |tx| sanctum.enter_execution(tx, person, claim, None))
    }

    /// Has the rows say that the session ended so, unless it was found to
    /// have ended otherwise first, and whatever ran of it be ended. What
    /// could not be written down is written by whoever pays what is owed.
    pub(super) async fn ends(&self, live: &Live, over: Over) {
        live.finds(over.clone());
        let over = live.over().cloned().unwrap_or(over);
        if !self.writes_end(live, over).await {
            self.held.owes.notify_one();
        }
    }

    /// Has the rows say that the session ended so. False where that could not be
    /// written down: whoever pays what is owed tries it again in their next round.
    pub(super) async fn writes_end(&self, live: &Live, over: Over) -> bool {
        let (opus, id) = (self.clone(), live.id);
        let ended = self.sanctum.store().write(Lane::Control, move |tx| {
            settle_anywhere(&opus, tx, id, &over)
        });
        ended.await.is_ok()
    }

    /// What becomes of the session when the service said `undone` to
    /// something it was asked for it: whether it is over, and what whoever
    /// asked is told.
    pub(super) async fn meets(&self, live: &Live, undone: Undone) -> Refusal {
        let Undone::Refused(refused) = undone else {
            return NOT_KNOWN;
        };
        let Some(ended) = over_by(refused.code) else {
            return not_done(refused.code);
        };
        if refused.code == Code::StaleBoot
            && let Some(asked) = live.asked()
            && let Ok(locus) = self.loci.programs_now(live.athanor)
        {
            self.restarted(&locus, &asked.owner.of.boot);
        }
        self.ends(live, ended).await;
        over(live.over())
    }

    /// The session `id`, if whoever `enter`s its athanor's rows may do
    /// something with it there now, and one that several use may still have
    /// what it was shown. `by` is the generation it is held at, for one who
    /// holds it. `of` says which it has to be.
    pub(super) async fn admits(
        &self,
        id: RunId,
        by: Option<Generation>,
        enter: Enter,
        of: impl Fn(&Program, &Session) -> bool + Send + Sync + 'static,
    ) -> Result<Arc<Live>, Refusal> {
        let (opus, held) = (self.clone(), self.held.live(id));
        let admitted = insists(self.sanctum.store(), move |tx| {
            let owner = enter(tx)?;
            let program = stands(&tx.athanor(&owner), id, by, &of)?;
            let Some(live) = &held else {
                return Ok(Some(tx.now().0));
            };
            if !opus.still_stands(tx, live)? {
                return Ok(None);
            }
            if live.is_shared() {
                opus.may_still_have(tx, &owner, &program, live, false)?;
            }
            Ok::<_, Refusal>(Some(tx.now().0))
        });
        let now = admitted.await?;
        let live = self.held.live(id).ok_or(SESSION_OVER)?;
        let Some(now) = now else {
            self.ends(&live, Over::RIGHT_ENDED).await;
            return Err(over(live.over()));
        };
        live.uses(now);
        Ok(live)
    }

    /// Has whoever `enter`s its athanor's rows go on with `live`, which was
    /// held at `by`. From then on nothing is done for whoever had it. It is
    /// new work: a session that may not have what it was shown any more, or
    /// whose person's vault has something newer, is gone on with by nobody.
    /// `is_busy` is whether it is at something by itself, which no renewal
    /// ends.
    pub(super) async fn takes_over(
        &self,
        live: &Arc<Live>,
        by: Generation,
        is_busy: bool,
        enter: Enter,
    ) -> Result<Generation, Refusal> {
        let (opus, taken) = (self.clone(), live.clone());
        let next = by.next().ok_or(SESSION_OVER)?;
        let taking = self.sanctum.store().write(Lane::Normal, move |tx| {
            let owner = enter(tx)?;
            let rows = tx.athanor(&owner);
            let program = stands(&rows, taken.id, Some(by), |_, _| true)?;
            if !opus.still_stands(tx, &taken)? {
                return Err(over(Some(&Over::RIGHT_ENDED)));
            }
            if !opus.may_still_have(tx, &owner, &program, &taken, is_busy)? {
                return Err(over(Some(&Over::RENEWED)));
            }
            rows::takes(&rows, taken.id, next)?;
            tx.after_commit(move || taken.is_held_by(next));
            Ok::<_, Refusal>(next)
        });
        taking.await
    }
}

/// The program of the session `id` of `rows`. It is refused to whoever holds
/// the session at `by`, where they may do nothing with it now. None is any of
/// its person's.
pub(super) fn stands(
    rows: &impl arca::ScopedRead,
    id: RunId,
    by: Option<Generation>,
    of: impl Fn(&Program, &Session) -> bool,
) -> Result<Program, Refusal> {
    let session = rows::session(rows, id)?.ok_or(NO_SESSION)?;
    let program = rows::program_of(rows, &session.server)?.ok_or(NO_SESSION)?;
    if !of(&program, &session) {
        return Err(NO_SESSION);
    }
    let by = by.unwrap_or(session.generation);
    match session.stands(&program).admits(by) {
        Ok(()) => Ok(program),
        Err(No::Older) => Err(SUPERSEDED),
        Err(No::Ended) => Err(over(session.reason.as_ref())),
    }
}

/// Whether the session of `program` that `wants` says may be opened. Of those that
/// are over the first that ended are forgotten for it, where it is to be one of them:
/// a question is listed nowhere.
fn has_room(rows: &AthanorTx<'_, '_>, program: &Program, wants: &Wants) -> Result<(), Refusal> {
    let used = program.way.ok_or(NO_USE)?;
    if wants.way != Way::Terminal && wants.way != used {
        return Err(OTHER_WAY);
    }
    let sessions = rows::sessions_of(rows, &program.server)?;
    let (over, open): (Vec<_>, Vec<_>) = sessions.iter().partition(|it| it.state == State::Ended);
    if open.len() >= MAX_OPEN {
        return Err(TOO_MANY);
    }
    if wants.does == Does::Ask {
        return Ok(());
    }
    for old in over.iter().skip(MAX_OVER - 1) {
        rows::drop_session(rows, old.id)?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use sanctum::testing::people;

    use super::*;
    use crate::triggers::tests::Home;

    /// The process that was heard out may be written down as that only once
    /// another goes on in its place: nothing is known of that one by it.
    #[tokio::test]
    async fn what_is_known_of_a_process_is_of_no_other_that_went_on_after_it() {
        let home = Home::open().await;
        let athanor = home.athanor();
        let of = |n: u8| RunId::mint(1, [n; 10]);
        let goes_on = home.store().write(Lane::Control, move |tx| {
            let rows = tx.athanor(&arca::testkit::athanor(tx, athanor));
            let key = ("prg_1", "one");
            let mut told = vec![rows::goes_on_with(&rows, key, of(1))?];
            rows::heard_out(&rows, key, of(1))?;
            told.push(rows::goes_on_with(&rows, key, of(2))?);
            told.push(rows::goes_on_with(&rows, key, of(3))?);
            rows::heard_out(&rows, key, of(2))?;
            told.push(rows::goes_on_with(&rows, ("prg_1", "other"), of(4))?);
            told.push(rows::goes_on_with(&rows, key, of(5))?);
            Ok::<_, Refusal>(told)
        });
        assert_eq!(goes_on.await.unwrap(), [false, false, true, false, true]);
    }

    /// Its person was let in no more as it ended, so only the home's own list
    /// says how. Whoever ends it once they are back writes that end down, and
    /// it is owed once.
    #[tokio::test]
    async fn a_session_has_the_end_it_came_to_first() {
        let home = Home::open().await;
        let (id, athanor) = (RunId::mint(1, [1; 10]), home.athanor());
        let held = Arc::<Held>::default();
        let definition =
            json!({ "command": "shell", "environment": [], "folder": { "scratch": {} } });
        let program = Program {
            name: "shell".to_owned(),
            server: "prg_1".to_owned(),
            way: Some(Way::Brain),
            definition: serde_json::from_value(definition).unwrap(),
            revision: 1,
            epoch: 1,
            folder: None,
            shown: None,
            faults: Faults::default(),
        };
        let ends = home.store().write(Lane::Control, move |tx| {
            let rows = tx.athanor(&arca::testkit::athanor(tx, athanor));
            rows::add_program(&rows, &program, &None)?;
            let new = Opens {
                id,
                person: people().seated[0],
                standing: None,
                program: &program,
                way: Way::Brain,
                call_key: None,
                opening: 1,
                process_key: "one",
                once: false,
            };
            rows::add_session(&rows, &new)?;
            assert!(rows::end_attached(
                &rows,
                id,
                &Over::exited(Some(3)),
                false
            )?);
            for _ in 0..2 {
                assert!(
                    !settle(&held, tx, &rows, id, &Over::CLOSED)?,
                    "it had ended"
                );
            }
            assert!(
                rows::attached(&rows, id)?.is_none(),
                "nothing is owed for it"
            );
            let ended = rows::session(&rows, id)?.unwrap().reason;
            let program = rows::program_of(&rows, &program.server)?.unwrap();
            Ok::<_, Refusal>((ended, program.faults.count))
        });
        let as_it_was = (Some(Over::exited(Some(3))), 1);
        assert_eq!(ends.await.unwrap(), as_it_was);
    }
}
