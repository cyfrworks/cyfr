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

use std::time::Duration;

use arca::{Lane, ScopedRead, ScopedTx, StoreError, WriteTx};
use prima::words::{counted, in_words};
use prima::{Class, EntryId, OpName, Operation, Reason, Refusal};
use sanctum::cards::{
    self, Also, Confirmed, Defined, Defining, credential_sent, credential_shown, one_of_several,
};
use sanctum::{Admitted, Credentials, Repeat};
use tokio::time::timeout;

use super::held::Owner;
use super::resume::nonce;
use super::rows::{self, Program, Session};
use super::sessions::{
    CHANGED_SINCE, KEEPS_NOTHING, MAX_OVER, NO_USE, PROGRAMS_CHANGED, settle, written_down,
};
use super::{NO_PROGRAM, Programs};
use crate::Opus;
use crate::card::{Listed, Stands, said, several, text, until_now};
use crate::core::egress::EgressPolicy;
use crate::core::program::{Definition, check_name};
use crate::core::session::{Faults, Over, State};
use crate::locus::backends::OwnerVersion;
use crate::locus::backends::answer::HostReason;
use crate::locus::random;
use crate::ops::program::{self, Folder, Key, Made, SessionState, Variable, VariableIs, Way};
use crate::ops::{
    ProgramCreate, ProgramCreateArgs, ProgramDelete, ProgramEmpty, ProgramFolder,
    ProgramFolderAnswer, ProgramInspect, ProgramInspectAnswer, ProgramUpdate, ProgramUpdateArgs,
};
use crate::revisions;
use crate::tables::OpusTables;
use crate::toolservers::ToolServers;

const NAME_TAKEN: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("program_exists"),
    "You already have a program with this name.",
);
const TOO_MANY: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("program_limit"),
    "You have as many programs as you can have. Remove one first.",
);

const ANOTHER_FOLDER: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("program_folder_changed"),
    "The program has a different folder by now. Look at it again.",
);

/// How long whoever looks at a folder waits for how full it is.
const MEASURED_WITHIN: Duration = Duration::from_secs(2);

const ENVIRONMENT: Listed = Listed {
    name: "environment",
    label: "Environment variables",
    new: ("new_environment", "New environment variables"),
    again: Some((
        "again_environment",
        "Environment variables given again, after you took them back or changed them",
    )),
};
const KEYS: Listed = Listed {
    name: "keys",
    label: "Provider keys",
    new: ("new_keys", "New provider keys"),
    again: Some((
        "again_keys",
        "Provider keys given again, after you took them back or changed them",
    )),
};
const HOSTS: Listed = Listed {
    name: "hosts",
    label: "Can connect to",
    new: ("new_hosts", "Can now connect to"),
    again: None,
};
const EVERY_HOST: &str = "Every public host";
/// What else the card of a change says of a program in one fact: its name.
const OTHERS: usize = 1;

/// A variable of a program's environment as a card shows it: with its text, or
/// with the credential it holds.
fn variable_said(Variable { name, is }: &Variable, named: &dyn Fn(EntryId) -> String) -> String {
    match is {
        VariableIs::Text(text) => one_of_several(name, &in_words(&text.as_str().into())),
        VariableIs::Credential(shown) => {
            let says = credential_shown(&named(shown.entry), shown.field.as_deref());
            one_of_several(name, &says)
        }
    }
}

/// A provider's key as a card shows it: which credential it is, and where it goes.
fn key_said(key: &Key, named: &dyn Fn(EntryId) -> String) -> String {
    let says = credential_sent(&named(key.entry), &key.url);
    one_of_several(key.provider.said(), &says)
}

/// What becomes of what a program writes to `folder`, and of what it wrote to
/// the one it keeps until now, if it `keeps` one.
fn kept_in(folder: &Folder, keeps: bool) -> String {
    match folder {
        Folder::Kept(kept) => format!("Kept, up to {}", counted(kept.megabytes, "megabyte")),
        Folder::Scratch(_) if keeps => {
            "None from now on. The folder it has is deleted with everything in it, also what it \
             installed and its sign-in."
                .to_owned()
        }
        Folder::Scratch(_) => "None: what it writes is deleted as each session ends".to_owned(),
    }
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

/// Refuses one more program where there is one called `name`, or as many as
/// there may be.
fn is_one_more(rows: &impl ScopedRead, name: &str) -> Result<(), Refusal> {
    if rows::program(rows, name)?.is_some() {
        return Err(NAME_TAKEN);
    }
    if rows::programs(rows)?.len() >= MAX_PROGRAMS {
        return Err(TOO_MANY);
    }
    Ok(())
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
        definition.check(args.way, &self.opus.egress)?;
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
            is_one_more(&rows, &program.name)?;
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
            definition.check(was.way.ok_or(NO_USE)?, &opus.egress)?;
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
            tx.after_commit(move || {
                held.forgets(&server);
                held.marks(&server);
            });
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

    /// Removes a program, if it is as it was when its person looked. What ran
    /// of it ends in the same commit, and what it was given is given to nobody
    /// any more. Its folder is removed at
    /// the service afterwards, however long that takes.
    pub async fn delete(&self, op: Admitted<ProgramDelete>) -> Result<String, Refusal> {
        let opus = self.opus.clone();
        // It only takes away, and is done though the disk is nearly full.
        let gone = self.opus.sanctum.store().write(Lane::Control, move |tx| {
            let owner = op.enter(tx)?;
            let rows = tx.athanor(&owner);
            let program = rows::program(&rows, &op.args().program)?.ok_or(NO_PROGRAM)?;
            if program.revision != op.args().seen {
                return Err(CHANGED_SINCE);
            }
            written_down(&rows)?;
            opus.programs()
                .ends_all(tx, &rows, &program.server, &Over::REMOVED)?;
            for session in rows::sessions_of(&rows, &program.server)? {
                rows::drop_session(&rows, session.id)?;
            }
            rows::drop_program(&rows, &program)?;
            let given = Defined::Program(&program.server);
            let cards = opus.sanctum.cards();
            cards.removed(tx, &owner, given, &program.name)?;
            opus.programs().leaves(tx, program.folder.as_deref())?;
            ToolServers::asks_anew(tx, &rows, &program.name)?;
            rows.signal(PROGRAMS_CHANGED);
            let (held, athanor) = (opus.held.clone(), owner.athanor());
            let server = program.server;
            tx.after_commit(move || {
                held.errors.forgets(athanor, &server);
                held.forgets(&server);
            });
            Ok(program.name)
        });
        gone.await
    }

    /// Empties the folder a program keeps, if it is the one its person looked
    /// at: what runs of it ends, and it goes on with another folder. The one it
    /// had is removed at the service afterwards, however long that takes.
    pub async fn empty(&self, op: Admitted<ProgramEmpty>) -> Result<String, Refusal> {
        let another = drawn("fld")?;
        let opus = self.opus.clone();
        // It takes a sign-in away and makes room, and is done though the disk is
        // nearly full.
        let emptied = self.opus.sanctum.store().write(Lane::Control, move |tx| {
            let owner = op.enter(tx)?;
            let rows = tx.athanor(&owner);
            let program = rows::program(&rows, &op.args().program)?.ok_or(NO_PROGRAM)?;
            let had = program.folder.as_deref().ok_or(KEEPS_NOTHING)?;
            if had != op.args().seen {
                return Err(ANOTHER_FOLDER);
            }
            opus.programs()
                .ends_all(tx, &rows, &program.server, &Over::EMPTIED)?;
            rows::set_folder(&rows, &program.name, &another)?;
            rows::another_account(&rows, &program.server)?;
            // What it did in the one it had is held against it no more.
            rows::has_faults(&rows, &program.server, program.faults.forgiven())?;
            let home = tx.home::<OpusTables>();
            rows::add_folder(&home, &another, owner.athanor())?;
            opus.programs().leaves(tx, Some(had))?;
            rows.signal(PROGRAMS_CHANGED);
            let (held, server) = (opus.held.clone(), program.server);
            tx.after_commit(move || held.marks(&server));
            Ok(program.name)
        });
        emptied.await
    }

    /// Which of its accounts the program `name` of these rows may be signed in to, by a
    /// name that is given once: it is another from when the program is changed, its
    /// folder is emptied, somebody leaves its terminal, or it says that nobody is signed
    /// in (`is_signed_out`). What its person's vault has for it is not in that. None
    /// where there is no such program, and while somebody is at its terminal: they may
    /// sign out there at any moment, and nobody hears of it.
    pub fn account(rows: &impl ScopedRead, name: &str) -> Result<Option<String>, Refusal> {
        Ok(rows::account(rows, name)?)
    }

    /// The program `name` of these rows said that nobody is signed in to it: what it
    /// answered before says nothing of it any more.
    pub fn is_signed_out(rows: &impl ScopedTx, name: &str) -> Result<(), Refusal> {
        if let Some(program) = rows::program(rows, name)? {
            rows::another_account(rows, &program.server)?;
        }
        Ok(())
    }

    /// Which folder a program keeps, and how full it is, as far as the service
    /// measured it: it does while something of the program runs. What it runs
    /// of the program as it was before had another.
    pub async fn folder(
        &self,
        op: Admitted<ProgramFolder>,
    ) -> Result<ProgramFolderAnswer, Refusal> {
        let named = self.opus.sanctum.store().read(move |tx| {
            let owner = op.enter(tx)?;
            let program = rows::program(&tx.athanor(&owner), &op.args().program)?;
            program.ok_or(NO_PROGRAM)
        });
        let program = named.await?;
        let (Folder::Kept(kept), Some(folder)) = (&program.definition.folder, program.folder)
        else {
            return Err(KEEPS_NOTHING);
        };
        let runs = self.opus.held.runs(&program.server);
        let bytes = match runs.filter(|it| it.of.epoch == program.epoch) {
            Some(owner) => self.opus.measured(&owner).await,
            None => None,
        };
        Ok(ProgramFolderAnswer::Folder {
            program: program.name,
            folder,
            megabytes: kept.megabytes,
            bytes,
        })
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

    /// The program that the backends service knows by `server`, as its person signed
    /// for it, if it is given any credential.
    pub(crate) fn signed(
        rows: &impl ScopedRead,
        server: &str,
    ) -> Result<Option<cards::Program>, StoreError> {
        let program = rows::program_of(rows, server)?;
        Ok(program.map(|it| it.as_signed()).transpose()?.flatten())
    }

    /// What a confirmation of a program shows first, and the credentials the
    /// program is given. It shows what the program runs, what it is given and
    /// where it may reach: what of all that is new, then what is given again,
    /// then what stays, and that it is every public host where none is named.
    /// How each part that changes was stands behind that. A credential that its
    /// person took back is given again by a change that names it
    /// (`Credentials::lost`). What would be refused once they had signed is
    /// refused here, by the same rules: one that cannot be run as it is
    /// written, that there is no place for or that was changed since they
    /// looked, and a credential that it cannot be given. It says too which key may not
    /// go with all that the program asks (`Credentials::fits`).
    pub(crate) fn shows(
        egress: &EgressPolicy,
        rows: &impl ScopedRead,
        operation: &OpName,
        args: &str,
        Credentials { lost, fits, named }: &Credentials<'_>,
    ) -> Result<Option<Defining>, Refusal> {
        let (name, way, now, was) = if *operation == ProgramCreate::NAME {
            let args: ProgramCreateArgs = said(args)?;
            check_name(&args.program)?;
            let definition = Definition::from(&args);
            definition.check(args.way, egress)?;
            is_one_more(rows, &args.program)?;
            (args.program, args.way, definition, None)
        } else if *operation == ProgramUpdate::NAME {
            let args: ProgramUpdateArgs = said(args)?;
            let was = rows::program(rows, &args.program)?.ok_or(NO_PROGRAM)?;
            let way = was.way.ok_or(NO_USE)?;
            if was.revision != args.seen {
                return Err(CHANGED_SINCE);
            }
            let definition = Definition::from(&args);
            definition.check(way, egress)?;
            (args.program, way, definition, Some(was))
        } else {
            return Ok(None);
        };
        // One that is added is known by nothing yet.
        let server = was.as_ref().map_or("", |was| &was.server);
        let in_part = match rows::as_signed((&name, server), Some(way), &now)? {
            Some(program) => fits(&cards::Definition::Program(program))?,
            None => Vec::new(),
        };
        let lost = match was.as_ref().map(Program::as_signed).transpose()?.flatten() {
            Some(signed) => lost(&cards::Definition::Program(signed))?,
            None => Vec::new(),
        };
        // Of one that is added all of it is new, and none of it is said to be.
        let before = was.as_ref().map_or(&now, |was| &was.definition);
        let stood = |was_there: bool| match was_there {
            true => Stands::Before,
            false => Stands::New,
        };
        // A credential that is given again is, under whatever name.
        let given = |entry: &EntryId, was_there: bool| match lost.contains(entry) {
            true => Stands::Again,
            false => stood(was_there),
        };
        let runs = stood(before.command == now.command);
        let command = match runs {
            Stands::New => "New command",
            Stands::Again | Stands::Before => "Command",
        };
        let mut shown = vec![(runs, text("command", command, &now.command))];
        let variable = |it: &Variable| {
            let was_there = before.environment.contains(it);
            match &it.is {
                VariableIs::Text(_) => stood(was_there),
                VariableIs::Credential(shown) => given(&shown.entry, was_there),
            }
        };
        shown.extend(ENVIRONMENT.apart(&now.environment, variable, |it| variable_said(it, named)));
        let key = |it: &Key| given(&it.entry, before.keys.contains(it));
        shown.extend(KEYS.apart(&now.keys, key, |it| key_said(it, named)));
        if !in_part.is_empty() {
            let label = "Key that can't make every request";
            let part = several("keys_in_part", label, in_part);
            shown.push((stood(before.keys == now.keys), part));
        }
        match (&now.hosts, &before.hosts) {
            (None, None) => shown.push((Stands::Before, text(HOSTS.name, HOSTS.label, EVERY_HOST))),
            (None, Some(_)) => {
                shown.push((Stands::New, text(HOSTS.name, HOSTS.new.1, EVERY_HOST)));
            }
            (Some(hosts), was) => {
                let host = |it: &String| stood(was.as_ref().is_none_or(|was| was.contains(it)));
                shown.extend(HOSTS.apart(hosts, host, String::clone));
            }
        }
        let folder = kept_in(&now.folder, before.is_kept());
        let stays = stood(before.folder == now.folder);
        shown.push((stays, text("folder", "Folder", &folder)));
        // What is allowed anew stands first, of whichever part it is.
        shown.sort_by_key(|(stands, _)| *stands);
        let mut first: Vec<_> = shown.into_iter().map(|(_, also)| also).collect();
        let taken = OTHERS + first.iter().map(Also::facts).sum::<usize>();
        let room = cards::MAX_FACTS.saturating_sub(taken);
        first.extend(until_now(&before.was(&now, named), room));
        let variables = now.shown().map(|(_, entry, _)| entry);
        let given = variables.chain(now.keys.iter().map(|key| key.entry));
        Ok(Some(Defining {
            first,
            given: given.collect(),
            kept: None,
        }))
    }

    /// The programs of `rows`, each with every session of it that goes on and
    /// the last few that ended, but for those that are there for one question.
    pub(crate) fn listed(rows: &impl ScopedRead) -> Result<Vec<program::Program>, Refusal> {
        let programs = rows::programs(rows)?.into_iter().take(MAX_PROGRAMS);
        let listed = programs.map(|it| {
            let sessions = rows::sessions_of(rows, &it.server)?.into_iter();
            let sessions = sessions.filter(|session| !session.once);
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
    /// and did not reach: those this opening of the home heard of. The revision
    /// it is at is said with them.
    pub(crate) fn refusals(
        &self,
        rows: &impl ScopedRead,
        name: &str,
    ) -> Result<(u64, Vec<program::Refusal>), Refusal> {
        let program = rows::program(rows, name)?.ok_or(NO_PROGRAM)?;
        let refused = self.opus.held.refused(&program.server, program.revision);
        let told = refused.into_iter().map(|it| program::Refusal {
            host: it.of.host,
            reason: match it.of.reason {
                HostReason::NotNamed => program::RefusalReason::NotNamed,
                HostReason::NoIpv4 => program::RefusalReason::NoIpv4,
            },
            at: it.at,
        });
        Ok((program.revision, told.collect()))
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

    /// Nothing uses the program `name` as a server of tools any more: what
    /// runs of it so ends. It stays, with its folder.
    pub(crate) fn serves_nobody(
        &self,
        tx: &WriteTx<'_>,
        rows: &arca::AthanorTx<'_, '_>,
        name: &str,
    ) -> Result<(), Refusal> {
        let Some(program) = rows::program(rows, name)? else {
            return Ok(());
        };
        let sessions = rows::sessions_of(rows, &program.server)?.into_iter();
        let serving = |it: &Session| it.state != State::Ended && it.way == Way::Mcp;
        for session in sessions.filter(serving) {
            settle(&self.opus.held, tx, rows, session.id, &Over::CLOSED)?;
        }
        rows.signal(PROGRAMS_CHANGED);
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
            way: session.way,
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

impl Opus {
    /// How much is in the folder of the program that `owner` runs, by the
    /// service, unless it does not say in time.
    async fn measured(&self, owner: &Owner) -> Option<u64> {
        let reported = async {
            let locus = self.programs_of(owner.of.athanor).await.ok()?;
            let (backends, by) = (locus.backends().ok()?, self.controller(&owner.of.boot));
            let version = OwnerVersion::from(&owner.of);
            let owners = vec![version.owner.clone()];
            let reports = backends.status(&by, owners, nonce().ok()?).await.ok()?;
            let report = reports.into_iter().find(|it| it.of == version)?;
            report.programs.into_iter().next()?.home_bytes
        };
        timeout(MEASURED_WITHIN, reported).await.ok().flatten()
    }
}
