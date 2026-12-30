// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person says of the programs they run: adding one, changing it,
//! looking at them and removing one.
//!
//! What a program runs and is given is signed for. The signature is used up
//! in the transaction that writes the program down, and in it Sanctum gives
//! the program the credentials its person was shown. Each change is another
//! epoch: whatever ran by the last one ends in that same commit, and what it
//! was given is given to nobody by it any more.

use arca::{Lane, ScopedRead, ScopedTx, WriteTx};
use prima::confirm::Detail;
use prima::{Class, EntryId, OpName, Operation, Reason, Refusal};
use sanctum::cards::{self, Also, Confirmed, Defined, Defining};
use sanctum::{Admitted, Repeat};
use serde::Serialize;

use super::rows::{self, Program, Session};
use super::sessions::{MAX_OVER, NO_USE, PROGRAMS_CHANGED, settle, written_down};
use super::{NO_PROGRAM, Programs};
use crate::card::{Listed, said, text, until_now};
use crate::core::program::{Definition, check_name};
use crate::core::session::{Faults, Over, State};
use crate::locus::backends::answer::HostReason;
use crate::locus::random;
use crate::ops::program::{self, Made, SessionState};
use crate::ops::{
    ProgramCreate, ProgramCreateArgs, ProgramDelete, ProgramInspect, ProgramInspectAnswer,
    ProgramUpdate, ProgramUpdateArgs,
};
use crate::revisions;
use crate::tables::OpusTables;
use crate::toolservers::ToolServers;

const NAME_TAKEN: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("program_exists"),
    "You have a program of this name already.",
);
const TOO_MANY: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("program_limit"),
    "You have as many programs as you may. Remove one first.",
);
const CHANGED_SINCE: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("program_changed"),
    "The program was changed meanwhile. Look at it again.",
);

const ENVIRONMENT: Listed = Listed {
    name: "environment",
    label: "Environment",
    new_name: "new_environment",
    new_label: "New in its environment",
};
const KEYS: Listed = Listed {
    name: "keys",
    label: "Provider keys",
    new_name: "new_keys",
    new_label: "New provider keys",
};
const HOSTS: Listed = Listed {
    name: "hosts",
    label: "May reach",
    new_name: "new_hosts",
    new_label: "May reach from now on",
};
const EVERY_HOST: &str = "Every public host";

/// An item of a list as a card shows one that is several things together.
fn written(item: &impl Serialize) -> String {
    serde_json::to_string(item).unwrap_or_default()
}

/// The most programs of one person: a list of them is one answer.
const MAX_PROGRAMS: usize = 32;

impl From<&ProgramCreateArgs> for Definition {
    fn from(args: &ProgramCreateArgs) -> Self {
        Self {
            command: args.command.clone(),
            environment: args.environment.clone().unwrap_or_default(),
            keys: args.keys.clone().unwrap_or_default(),
            folder: args.folder.clone(),
            hosts: args.hosts.clone(),
        }
    }
}

impl From<&ProgramUpdateArgs> for Definition {
    fn from(args: &ProgramUpdateArgs) -> Self {
        Self {
            command: args.command.clone(),
            environment: args.environment.clone().unwrap_or_default(),
            keys: args.keys.clone().unwrap_or_default(),
            folder: args.folder.clone(),
            hosts: args.hosts.clone(),
        }
    }
}

/// A name of a new thing at the service, which nobody else has.
fn drawn(kind: &str) -> Result<String, Refusal> {
    let drawn = prima::digest::encode_hex(&random::<16>()?);
    Ok(format!("{kind}_{drawn}"))
}

fn made(program: &Program) -> Made {
    let warnings = program.definition.warnings();
    Made {
        program: program.name.clone(),
        revision: program.revision,
        warnings: (!warnings.is_empty()).then_some(warnings),
    }
}

impl Programs<'_> {
    /// Adds a program.
    pub async fn create(&self, op: Admitted<ProgramCreate>) -> Result<Made, Refusal> {
        let args = op.args();
        check_name(&args.program)?;
        let definition = Definition::from(args);
        definition.check(args.way)?;
        let folder = definition.is_kept().then(|| drawn("fld")).transpose()?;
        let mut program = Program {
            name: args.program.clone(),
            server: drawn("prg")?,
            way: Some(args.way),
            definition,
            // It is given one as it is kept.
            revision: 0,
            epoch: 1,
            folder,
            shown: None,
            faults: Faults::default(),
        };
        let opus = self.opus.clone();
        let added = self.opus.sanctum.store().write(Lane::Normal, move |tx| {
            let owner = op.enter(tx)?;
            let signed = op.consume_confirmation(tx)?;
            let rows = tx.athanor(&owner);
            if rows::program(&rows, &program.name)?.is_some() {
                return Err(NAME_TAKEN);
            }
            if rows::programs(&rows)?.len() >= MAX_PROGRAMS {
                return Err(TOO_MANY);
            }
            program.revision = revisions::next(&rows)?;
            rows::add_program(&rows, &program, &op.key().map(|key| key.key().to_owned()))?;
            opus.programs().gives(tx, &op, signed, &program)?;
            let home = tx.home::<OpusTables>();
            // Its athanor is one of the home's from the first of its folders
            // on: what the service has of any other is nobody's.
            crate::usage::counts(&home, owner.athanor(), op.person())?;
            if let Some(folder) = &program.folder {
                rows::add_folder(&home, folder, owner.athanor())?;
            }
            ToolServers::asks_anew(tx, &rows, &program.name)?;
            rows.signal(PROGRAMS_CHANGED);
            Ok(made(&program))
        });
        added.await
    }

    /// Has a program run, and be given, what is said now, if it is as it was
    /// when its person looked. What ran of it ends.
    pub async fn update(&self, op: Admitted<ProgramUpdate>) -> Result<Made, Refusal> {
        let definition = Definition::from(op.args());
        let another = drawn("fld")?;
        let opus = self.opus.clone();
        let changed = self.opus.sanctum.store().write(Lane::Normal, move |tx| {
            let owner = op.enter(tx)?;
            let signed = op.consume_confirmation(tx)?;
            let rows = tx.athanor(&owner);
            let args = op.args();
            let was = rows::program(&rows, &args.program)?.ok_or(NO_PROGRAM)?;
            definition.check(was.way.ok_or(NO_USE)?)?;
            // A folder that is kept on stays what it is. One that was let go
            // of is not the one a program keeps later.
            let folder = match (definition.is_kept(), &was.folder) {
                (true, Some(folder)) => Some(folder.clone()),
                (true, None) => Some(another),
                (false, _) => None,
            };
            let program = Program {
                definition,
                revision: revisions::next(&rows)?,
                epoch: was.epoch + 1,
                folder,
                ..was.clone()
            };
            let key = op.key().map(|key| key.key().to_owned());
            if !rows::set_program(&rows, &program, args.seen, &key)? {
                return Err(CHANGED_SINCE);
            }
            if program.definition.takes_from(&was.definition) {
                op.takes_away(tx)?;
            }
            opus.programs().gives(tx, &op, signed, &program)?;
            opus.programs()
                .ends_all(tx, &rows, &was.server, &Over::CHANGED)?;
            // It may be let reach others now. This is after its sessions ended.
            let (held, server) = (opus.held.clone(), was.server.clone());
            tx.after_commit(move || held.forgets(&server));
            if program.folder != was.folder {
                let home = tx.home::<OpusTables>();
                if let Some(folder) = &program.folder {
                    rows::add_folder(&home, folder, owner.athanor())?;
                }
                opus.programs().leaves(tx, was.folder.as_deref())?;
            }
            ToolServers::asks_anew(tx, &rows, &program.name)?;
            rows.signal(PROGRAMS_CHANGED);
            Ok(made(&program))
        });
        changed.await
    }

    /// Removes a program. What ran of it ends in the same commit, and what
    /// it was given is given to nobody any more. Its folder is removed at
    /// the service afterwards, however long that takes.
    pub async fn delete(&self, op: Admitted<ProgramDelete>) -> Result<String, Refusal> {
        let opus = self.opus.clone();
        // It only takes away, and is done though the disk is nearly full.
        let gone = self.opus.sanctum.store().write(Lane::Control, move |tx| {
            let owner = op.enter(tx)?;
            let rows = tx.athanor(&owner);
            let program = rows::program(&rows, &op.args().program)?.ok_or(NO_PROGRAM)?;
            written_down(&rows)?;
            opus.programs()
                .ends_all(tx, &rows, &program.server, &Over::REMOVED)?;
            for session in rows::sessions_of(&rows, &program.server)? {
                rows::drop_session(&rows, session.id)?;
            }
            rows::drop_program(&rows, &program.name)?;
            let given = Defined::Program(&program.server);
            let cards = opus.sanctum.cards();
            cards.removed(tx, &owner, given, &program.name)?;
            opus.programs().leaves(tx, program.folder.as_deref())?;
            ToolServers::asks_anew(tx, &rows, &program.name)?;
            rows.signal(PROGRAMS_CHANGED);
            let (held, server) = (opus.held.clone(), program.server);
            tx.after_commit(move || held.forgets(&server));
            Ok(program.name)
        });
        gone.await
    }

    /// What `op` made or changed, asked for again.
    pub(crate) fn changed<O: Operation>(
        rows: &impl ScopedRead,
        op: &Repeat<O>,
    ) -> Result<Made, Refusal> {
        let changed = rows::program_by_key(rows, op.key().key())?;
        let changed = changed.ok_or(Repeat::<O>::unanswerable())?;
        Ok(made(&changed))
    }

    /// One program of `rows` as `update` takes it. One that can no longer be
    /// used is not changed, and so begins no change.
    pub(crate) fn inspected(
        rows: &impl ScopedRead,
        op: &Admitted<ProgramInspect>,
    ) -> Result<ProgramInspectAnswer, Refusal> {
        let it = rows::program(rows, &op.args().program)?.ok_or(NO_PROGRAM)?;
        Ok(ProgramInspectAnswer::Program {
            program: it.name,
            revision: it.revision,
            way: it.way.ok_or(NO_USE)?,
            command: it.definition.command,
            environment: it.definition.environment,
            keys: it.definition.keys,
            folder: it.definition.folder,
            hosts: it.definition.hosts,
        })
    }

    /// What a confirmation of a program shows first, and the credentials the
    /// program is given. It shows what the program is given and where it may
    /// reach, what of either is new apart from the rest, and that it is every
    /// public host where none is named. How each part that changes was stands
    /// behind that. `lost` says which credentials the
    /// program is not given any more: one that its person took back is given
    /// again by a change that names it. What could not be run so, or was
    /// changed since they looked, is refused before they sign.
    pub(crate) fn shows(
        rows: &impl ScopedRead,
        operation: &OpName,
        args: &str,
        lost: &dyn Fn(&cards::Definition) -> Result<Vec<EntryId>, Refusal>,
    ) -> Result<Option<Defining>, Refusal> {
        let (now, was) = if *operation == ProgramCreate::NAME {
            let args: ProgramCreateArgs = said(args)?;
            check_name(&args.program)?;
            let definition = Definition::from(&args);
            definition.check(args.way)?;
            (definition, None)
        } else if *operation == ProgramUpdate::NAME {
            let args: ProgramUpdateArgs = said(args)?;
            let was = rows::program(rows, &args.program)?.ok_or(NO_PROGRAM)?;
            let way = was.way.ok_or(NO_USE)?;
            if was.revision != args.seen {
                return Err(CHANGED_SINCE);
            }
            let definition = Definition::from(&args);
            definition.check(way)?;
            (definition, Some(was))
        } else {
            return Ok(None);
        };
        let lost = match was.as_ref().map(Program::as_signed).transpose()?.flatten() {
            Some(signed) => lost(&cards::Definition::Program(signed))?,
            None => Vec::new(),
        };
        // Of one that is added all of it is new, and none of it is said to be.
        let before = was.as_ref().map_or(&now, |was| &was.definition);
        let mut shown = Vec::new();
        shown.extend(ENVIRONMENT.apart(
            &now.environment,
            |it| before.environment.contains(it),
            written,
        ));
        shown.extend(KEYS.apart(&now.keys, |it| before.keys.contains(it), written));
        match &now.hosts {
            None => shown.push(text("hosts", "May reach", EVERY_HOST)),
            Some(hosts) => {
                let there = |it: &String| before.hosts.as_ref().is_none_or(|was| was.contains(it));
                shown.extend(HOSTS.apart(hosts, there, String::clone));
            }
        }
        let again = now.given_again(before, &lost);
        if !again.is_empty() {
            shown.push(Also {
                name: "given_again",
                label: "Given again, after you took it back or changed it",
                value: Detail::List(again),
            });
        }
        shown.extend(until_now(&before.apart_from(&now)));
        let variables = now.shown().map(|(entry, _)| entry);
        let given = variables.chain(now.keys.iter().map(|key| key.entry));
        Ok(Some(Defining {
            first: shown,
            given: given.collect(),
        }))
    }

    /// The programs of `rows`, each with every session of it that goes on and
    /// the last few that ended.
    pub(crate) fn listed(rows: &impl ScopedRead) -> Result<Vec<program::Program>, Refusal> {
        let programs = rows::programs(rows)?.into_iter().take(MAX_PROGRAMS);
        let listed = programs.map(|it| {
            let sessions = rows::sessions_of(rows, &it.server)?.into_iter();
            let (over, open): (Vec<_>, Vec<_>) =
                sessions.partition(|session| session.state == State::Ended);
            let over = over.into_iter().take(MAX_OVER);
            let keys = it.definition.providers().collect();
            let environment = it.definition.environment.into_iter();
            Ok(program::Program {
                program: it.name,
                way: it.way,
                revision: it.revision,
                command: it.definition.command,
                folder: it.definition.folder,
                environment: environment.map(|variable| variable.name).collect(),
                keys,
                hosts: it.definition.hosts,
                sessions: open.into_iter().map(program::Session::from).collect(),
                ended: over.map(program::Ended::from).collect(),
            })
        });
        listed.collect()
    }

    /// The hosts the program `name` of `rows` asked for by name, as it is now,
    /// and did not reach: those this opening of the home heard of.
    pub(crate) fn refusals(
        &self,
        rows: &impl ScopedRead,
        name: &str,
    ) -> Result<Vec<program::Refusal>, Refusal> {
        let program = rows::program(rows, name)?.ok_or(NO_PROGRAM)?;
        let refused = self.opus.held.refused(&program.server);
        let told = refused.into_iter().map(|it| program::Refusal {
            host: it.of.host,
            reason: match it.of.reason {
                HostReason::NotNamed => program::RefusalReason::NotNamed,
                HostReason::NoIpv4 => program::RefusalReason::NoIpv4,
            },
            at: it.at,
        });
        Ok(told.collect())
    }

    /// Has the program that is as `program` says from here on be given the
    /// credentials of its environment and its keys, which its person `signed`
    /// for with `op`, in the place of any it had.
    fn gives<'x, O: Operation>(
        &self,
        tx: &WriteTx<'x>,
        op: &Admitted<O>,
        signed: Confirmed<'x>,
        program: &Program,
    ) -> Result<(), Refusal> {
        let cards = self.opus.sanctum.cards();
        match program.as_signed()? {
            Some(it) => cards.define(tx, op, signed, &cards::Definition::Program(it)),
            None => cards.undefine(tx, &op.enter(tx)?, Defined::Program(&program.server)),
        }
    }

    /// Ends every session of the program `server`.
    fn ends_all(
        &self,
        tx: &WriteTx<'_>,
        rows: &arca::AthanorTx<'_, '_>,
        server: &str,
        over: &Over,
    ) -> Result<(), Refusal> {
        let sessions = rows::sessions_of(rows, server)?.into_iter();
        for session in sessions.filter(|it| it.state != State::Ended) {
            settle(&self.opus.held, tx, rows, session.id, over)?;
        }
        Ok(())
    }

    /// No program keeps `folder` from here on.
    fn leaves(&self, tx: &WriteTx<'_>, folder: Option<&str>) -> Result<(), Refusal> {
        if let Some(folder) = folder {
            rows::drop_folder(&tx.home::<OpusTables>(), folder)?;
            let held = self.opus.held.clone();
            tx.after_commit(move || held.left_a_folder());
        }
        Ok(())
    }
}

impl From<Session> for program::Session {
    fn from(session: Session) -> Self {
        Self {
            session: session.id.to_string(),
            state: if session.state == State::Opening {
                SessionState::Opening
            } else {
                SessionState::Open
            },
            opened_at: session.opened.at,
        }
    }
}

impl From<Session> for program::Ended {
    fn from(session: Session) -> Self {
        let over = session.reason.unwrap_or(Over::CLOSED);
        Self {
            session: session.id.to_string(),
            opened_at: session.opened.at,
            reason: over.says().into_owned(),
        }
    }
}
