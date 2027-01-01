// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The runs a run starts. Each is a run of its own under the one that asked:
//! its person's and its standing's as that one is, held to its own manifest
//! and answered for by its own lines, and counted against the root of the
//! tree it is of.
//!
//! It runs beside the one that asked, on the same runner, which never claims
//! it: it is that runner's from the transaction that admits it. The key the
//! runner gave the call names it, so that a call whose answer was lost is
//! answered the same child.

use arca::{AthanorTx, ScopedRead, ScopedTx, StoreError, WriteTx};
use compendium::Runnable;
use prima::digest::Digest;
use prima::json::{self, Members, Value, object};
use prima::locus::worker::seal_attempt_keys;
use prima::{Class, EntryRef, Generation, Reason, Refusal, RunId};

use super::{Halt, LOST, Live, Of, Step, answered, deliverable, denied, unread};
use crate::core::budget::{DEPTH, Kind};
use crate::core::run::Attempt;
use crate::locus::calls::{Child, read_admit_child, read_release_child};
use crate::locus::host::Answer;
use crate::locus::{now_ms, random};
use crate::runs::{
    CLAIM_MS, Ending, Given, LEASE_MS, RUN_EVENTS, RUN_STARTED, RunEnd, UNASSIGNABLE,
    UNDELIVERABLE, call_document, over_by, settle, timeout_ms, undecided,
};
use crate::{Opus, rows};

/// The most bytes of a function's canonical name.
const MAX_FUNCTION_BYTES: usize = 512;

const NO_SHARE: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("runs_full"),
    "CYFR has as many runs right now as it can handle.",
);

const GIVEN_BACK: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("child_given_back"),
    "This couldn't be started.",
);

/// What a guest that holds a credential is told of a child or a tool.
pub(super) fn holds_one() -> Answer {
    let message = "A run that has read a credential can't start another run or use a tool.";
    Answer::guest("credential_holder", message)
}

fn invalid<T>(message: &str) -> Step<T> {
    answered(Answer::guest("invalid_request", message))
}

/// What a run is told that has a child use a credential of its person's, by
/// name. A run uses what its own manifest declares, as its person answers.
const NAMED: &str =
    "A credential that is named for a child is not used here. Leave the child's connection out.";

/// All that `child` asks for beside its key.
fn digest(child: &Child) -> Digest {
    let all = object([
        ("args", child.args.clone()),
        ("function", child.function.as_str().into()),
        (
            "need",
            child.need.as_deref().map_or(Value::Null, Value::from),
        ),
        ("reference", child.reference.as_str().into()),
    ]);
    Digest::of(json::write(&all).as_bytes())
}

/// The key a run's own attempt gave a child, as the child's row holds it: no
/// other run's, and no person's, is the same.
fn keyed(of: &Of, key: &str) -> String {
    format!("{}.{}/{key}", of.run, of.fence.get())
}

/// The entries from the root of `run`'s tree down to its own.
fn chain(rows: &AthanorTx<'_, '_>, run: &rows::Run) -> Result<Vec<String>, StoreError> {
    let mut chain = vec![run.entry.unversioned().to_string()];
    let mut above = run.parent;
    while let Some(parent) = above {
        // A tree is no deeper than a run may be under its root.
        let Some(run) = rows::run(rows, parent)? else {
            break;
        };
        chain.push(run.entry.unversioned().to_string());
        above = run.parent;
    }
    chain.reverse();
    Ok(chain)
}

impl Opus {
    /// Admits a reagent the calling run's manifest names, and hands it to
    /// the calling runner.
    pub(super) async fn admit_child(&self, of: Of, args: &Members) -> Answer {
        let Some(child) = read_admit_child(args) else {
            return unread();
        };
        let opus = self.clone();
        self.answered(move |tx| {
            let live = of.live(tx, false)?;
            // Whatever it names is told the same, unread: nobody learns so
            // what their person has.
            if child.connection.is_some() {
                denied(&live, "child_connection")?;
                return answered(Answer::guest("connection_not_granted", NAMED));
            }
            let key = keyed(&of, &child.key);
            match rows::called(&live.rows, &key)? {
                Some(known) => opus.known(&of, &live, &child, known),
                None => opus.new_child(tx, &of, &live, &child, key),
            }
        })
        .await
    }

    /// The child that was admitted under the key `child` has, handed over
    /// again: this very one, whatever became of what it was admitted by.
    fn known(
        &self,
        of: &Of,
        live: &Live<'_, '_>,
        child: &Child,
        known: rows::Called,
    ) -> Step<Answer> {
        if known.digest != digest(child) {
            return invalid("Invalid child_key: its child was admitted with another call");
        }
        if known.ended {
            return answered(Answer::refused(LOST));
        }
        let run = rows::run(&live.rows, known.run)?.ok_or(rows::CORRUPT)?;
        let entries = of.compendium.entries();
        let runnable = run.runnable(&entries, &live.rows)?;
        let deadline = rows::live(&live.home, known.run)?.and_then(|it| it.deadline);
        let deadline = deadline.ok_or(rows::CORRUPT)?;
        self.handed_over(of, live, &run, &runnable, child, deadline)
    }

    fn new_child<'x>(
        &self,
        tx: &WriteTx<'x>,
        of: &Of,
        live: &Live<'_, 'x>,
        child: &Child,
        key: String,
    ) -> Step<Answer> {
        if live.holder {
            return answered(holds_one());
        }
        let named = EntryRef::parse(&child.reference);
        let Some(entry) = named.ok().filter(|entry| entry.version().is_some()) else {
            return invalid("Name the child as the dependency is named: r:publisher.name:version.");
        };
        let function = &child.function;
        let called = (1..=MAX_FUNCTION_BYTES).contains(&function.len())
            && function.contains('#')
            && !function.contains(char::is_control);
        if !called {
            return invalid("Name the function with its interface, such as api#fetch.");
        }
        if child.args.as_object().is_none() {
            return invalid("Give a function its arguments by name.");
        }
        if child.need.is_some() {
            return invalid("Leave the need out: a dependency is started by its own name.");
        }
        if !live.runnable(of)?.invokes.contains(&entry) {
            denied(live, "child_undeclared")?;
            let message = format!("The manifest doesn't name {entry} as a dependency.");
            return answered(Answer::guest("tool_denied", &message));
        }
        if !DEPTH.permits_child(live.run.depth) {
            let message = "Runs can't start one another any deeper than this.";
            return answered(Answer::guest("resource_limit", message));
        }
        let entries = of.compendium.entries();
        let runnable = match entries.runnable(&live.rows, &entry) {
            Ok(runnable) => runnable,
            Err(why) if undecided(&why) => return Err(why.into()),
            Err(why) => {
                // Why it is not run says something of what there is of it.
                let drew_on = entries.drew_on(&live.rows, &entry)?;
                rows::reads(&live.rows, &live.run, &drew_on)?;
                return answered(Answer::guest("dispatch_error", &why.message));
            }
        };
        let bytes = usize::try_from(runnable.artifact.size);
        if !bytes.is_ok_and(deliverable) {
            rows::reads(&live.rows, &live.run, &runnable.sources)?;
            let message = &UNDELIVERABLE.message;
            return answered(Answer::guest("dispatch_error", message));
        }
        let id = RunId::mint(now_ms(), random()?);
        let (run, root) = (&live.run, live.run.root);
        if !rows::hold(&live.rows, root, Kind::Children, &id.to_string())? {
            let message = "The run has started as many others as it is allowed to at once.";
            return answered(Answer::guest("resource_limit", message));
        }
        // It may be told whatever the one that asked was, in what it is
        // called with.
        let mut read_scopes = run.read_scopes.clone();
        read_scopes.insert(live.rows.scope());
        read_scopes.absorb(&runnable.sources);
        rows::admit(
            &live.rows,
            &rows::Admits {
                id,
                entry: &runnable.entry,
                manifest: runnable.code.manifest,
                artifact: runnable.artifact.digest,
                most_output: runnable.limits.max_response_size,
                changes: runnable.changes.as_deref(),
                function,
                input: &child.args,
                origin: run.origin,
                person: live.attempt.person,
                standing: live.attempt.standing,
                thread: run.thread,
                under: Some((run.id, root, run.depth + 1)),
                key: Some(key),
                called: Some(digest(child)),
                read_scopes: &read_scopes,
                opening: &of.call.member,
                claim_until: tx.now().0 + CLAIM_MS,
            },
        )?;
        // It is its runner's as it is admitted, and asks for no claim.
        let runner = &of.call.runner;
        rows::claim(&live.home, id, runner, tx.now().0 + LEASE_MS)?;
        rows::set_attempt(&live.rows, id, Generation::FIRST, Attempt::Attached)?;
        rows::tell(&live.rows, id, &rows::Told::State("running", None))?;
        // It is over no later than the one that waits for it.
        let own = over_by(timeout_ms(&runnable)?);
        let deadline = live.attempt.deadline.map_or(own, |above| own.min(above));
        rows::give_out(&live.home, id, deadline, tx.now().0 + CLAIM_MS)?;
        live.rows.signal(RUN_STARTED);
        live.rows.signal(RUN_EVENTS);
        let run = rows::run(&live.rows, id)?.ok_or(rows::CORRUPT)?;
        self.handed_over(of, live, &run, &runnable, child, deadline)
    }

    /// The child `run`, as its runner is handed it: what admits it, its
    /// assignment and its keys sealed for the attempt that asked; and beside
    /// that its attempt again, and what its function is called with. All of it
    /// is made before the child is so: where any of it cannot be, none was
    /// admitted.
    fn handed_over(
        &self,
        of: &Of,
        live: &Live<'_, '_>,
        run: &rows::Run,
        runnable: &Runnable,
        child: &Child,
        deadline: u64,
    ) -> Step<Answer> {
        let input = call_document(runnable, &child.function, &child.args);
        let endpoint = of.locus.endpoint()?;
        let assigned = self.assign(&Given {
            endpoint,
            id: run.id,
            scope: of.scope,
            person: live.attempt.person,
            runnable,
            input: &input,
            boot: &of.call.boot,
            parent: Some(of.run),
            root: run.root,
            chain: &chain(&live.rows, run)?,
            deadline,
        })?;
        // It is claimed as it is admitted, as `Attach` is of any other.
        if !self.nonces.sets_aside((run.id, Generation::FIRST)) {
            return Err(Halt::Failed(NO_SHARE));
        }
        let unsealed = |_| Halt::Failed(UNASSIGNABLE);
        let root = &endpoint.root;
        let own = root.attempt_keys(&of.call.attempt).map_err(unsealed)?;
        let iv = random()?;
        let sealed = seal_attempt_keys(&own.seal, &assigned.attempt, &assigned.keys, &iv);
        Ok(Answer::Admitted {
            admits: object([
                ("assignment", assigned.token.as_str().into()),
                ("attempt_keys", sealed.map_err(unsealed)?.as_str().into()),
            ]),
            answer: object([
                ("attempt", assigned.attempt.attempt.as_str().into()),
                ("input", input.as_str().into()),
            ]),
        })
    }

    /// Takes back a child its runner was handed and did not start. One that
    /// ended already was taken back before, or closed.
    pub(super) async fn release_child(&self, of: Of, args: &Members) -> Answer {
        let Some(key) = read_release_child(args) else {
            return unread();
        };
        self.answered(move |tx| {
            let live = of.live(tx, false)?;
            let Some(child) = rows::called(&live.rows, &keyed(&of, &key))? else {
                return Ok(Answer::refused(LOST));
            };
            if !child.ended {
                settle(
                    &live.rows,
                    child.run,
                    &RunEnd::Failed(GIVEN_BACK),
                    Ending::GONE,
                )?;
            }
            Ok(Answer::Ok(Value::Bool(true)))
        })
        .await
    }
}
