// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `canvas.act`: what a person did with a control. It answers what was on
//! their screen, writes a slider's or a toggle's value as any batch would,
//! and is told to their own Aqua in a thread of theirs. Where others read it
//! stands on the control, attributed, and wakes nobody.

use std::sync::Arc;

use arca::{Lane, ScopedRead, ScopedTx, Value, WriteTx};
use prima::canvas::NodeId;
use prima::digest::Digest;
use prima::{PersonId, Refusal, ScopeId, ScopeSet};
use sanctum::{Admitted, Repeat};

use crate::commit::{ByHand, Drawn, Passage, commit_own, commit_shared};
use crate::open::{NOT_FOUND, Opened, open, reopen};
use crate::ops::canvas::Did;
use crate::ops::{CanvasAct, CanvasActAnswer};
use crate::rows::{self, load, sound};
use crate::scene::act::{Effect, effect};
use crate::scene::batch::{self, Outcome, Writing};
use crate::scene::doc::{By, Node, Used};
use crate::scene::{digests, kinds, refusals};
use crate::tables::{
    ADD_ACT, ActRow, DROP_ACT, HAS_ACTED, OLDEST_ACT, SET_ACT, There, integer, json,
};
use crate::told::{self, Told};
use crate::{Parts, answers};

/// How many people's acts one control keeps, the newest.
const KEPT: u64 = 1_000;

pub(crate) async fn act(
    parts: &Arc<Parts>,
    call: Admitted<CanvasAct>,
) -> Result<CanvasActAnswer, Refusal> {
    let (parts, store) = (parts.clone(), parts.store().clone());
    store
        .write(Lane::Normal, move |tx| {
            let thread = call.args().thread;
            let opened = open(&call, tx, &*parts.threads, thread)?;
            let answer = acts(tx, &call, &opened)?;
            let own = tx.athanor(&call.enter(tx)?);
            answers::keep(&own, call.key(), thread, &answer)?;
            Ok(answer)
        })
        .await
}

pub(crate) async fn repeat(
    parts: &Arc<Parts>,
    call: Repeat<CanvasAct>,
) -> Result<CanvasActAnswer, Refusal> {
    let (parts, store) = (parts.clone(), parts.store().clone());
    let kept = store.read(move |tx| {
        let thread = call.args().thread;
        let own = reopen(&call, tx, &*parts.threads, thread)?;
        answers::kept(&own, call.key(), thread)
    });
    kept.await?.ok_or(Repeat::<CanvasAct>::unanswerable())
}

fn acts(
    tx: &WriteTx<'_>,
    call: &Admitted<CanvasAct>,
    opened: &Opened<'_, '_>,
) -> Result<CanvasActAnswer, Refusal> {
    // Nobody presses anything for a person.
    let hand = ByHand::of(call).ok_or(NOT_FOUND)?;
    match opened {
        Opened::Own(rows, thread, _) => {
            let Some((drawn, acted)) = uses(tx, (call, &hand), rows, ScopeSet::new())? else {
                return changed(rows, call);
            };
            let at = commit_own(rows, *thread, drawn)?;
            acted.keep(rows, at.0)?;
            if acted.tells {
                told::tell(rows, *thread, at, &acted.told)?;
            }
            Ok(CanvasActAnswer::Acted {
                revision: at.0,
                told: acted.tells,
            })
        }
        Opened::Shared(rows, thread, _) => {
            let sources = ScopeSet::from_iter([ScopeId::Shared(*thread)]);
            let Some((drawn, acted)) = uses(tx, (call, &hand), rows, sources)? else {
                return changed(rows, call);
            };
            let at = commit_shared(rows, Passage::Hand(hand), drawn)?;
            acted.keep(rows, at.0)?;
            Ok(CanvasActAnswer::Acted {
                revision: at.0,
                told: false,
            })
        }
    }
}

/// Nothing was done: the control says or asks something else by now, is not
/// there, or what it moves is locked.
fn changed(rows: &impl ScopedRead, call: &Admitted<CanvasAct>) -> Result<CanvasActAnswer, Refusal> {
    let revision = rows::revision(rows, &call.args().thread.to_string())?;
    Ok(CanvasActAnswer::Changed { revision })
}

/// One act that is about to be kept.
struct Act {
    thread: String,
    made: u64,
    did: Did,
    told: Told,
    tells: bool,
    /// Whether its person used the control before.
    is_again: bool,
    /// Whose act goes, for a control that keeps no more.
    goes: Option<PersonId>,
}

/// What the act of `call` comes to on the canvas these rows have, or none
/// where the control is not the one its person saw. Nothing is written.
fn uses(
    tx: &WriteTx<'_>,
    (call, hand): (&Admitted<CanvasAct>, &ByHand),
    rows: &impl ScopedRead,
    sources: ScopeSet,
) -> Result<Option<(Drawn, Act)>, Refusal> {
    let args = call.args();
    let id = NodeId::parse(&args.node).map_err(|_| refusals::NAME)?;
    let seen = Digest::parse(&args.seen).map_err(|_| refusals::DIGEST)?;
    let thread = args.thread.to_string();
    let doc = load(rows, &thread, false)?;
    let node = doc.get(&id).cloned();
    let node = node.filter(|node| digests::face(&doc, node) == Some(seen));
    sound(&doc)?;
    let Some(node) = node else {
        return Ok(None);
    };
    let person = call.person();
    let Effect {
        writes,
        said,
        tells,
        label,
    } = effect(&doc, &node, &args.did)?;
    // What it moves has the figure's range and its unit.
    let mut source_scopes = node.sources.clone();
    let moved = node.holds.iter().filter_map(|it| doc.get(it));
    moved.for_each(|it| source_scopes.absorb(&it.sources));
    source_scopes.absorb(&sources);
    let drawn_by = drawn_by(&node);
    let told = Told {
        at: tx.now().0,
        person,
        node: id.clone(),
        kind: kinds::word(node.kind).to_owned(),
        label,
        drawn_by: drawn_by.person,
        drawn_by_hand: drawn_by.is_hand(),
        said,
        source_scopes,
    };
    let of = [
        ("thread", Value::Text(&thread)),
        ("node", Value::Text(id.as_str())),
        ("made", integer(node.made)),
    ];
    let [thread_of, node_of, made_of] = of;
    let name = person.to_string();
    let before = [thread_of, node_of, made_of, ("person", Value::Text(&name))];
    let is_again = rows.one::<_, There>(HAS_ACTED, before)?.is_some();
    let people = node.used.map_or(0, |it| it.people);
    let goes = if is_again || people < KEPT {
        None
    } else {
        rows.one::<_, ActRow>(OLDEST_ACT, of)?.map(|it| it.person)
    };
    let used = Used {
        people: (people + u64::from(!is_again)).min(KEPT),
        last: doc.revision + 1,
        by: person,
    };
    let writing = Writing {
        by: By::hand(person),
        sources,
    };
    let writes = writes.as_ref();
    let writes = writes.map(|(node, what, value)| (node, what.as_str(), value.clone()));
    let outcome = batch::writes(doc, writing, writes, (&id, used))?;
    let Outcome::Done(done) = outcome else {
        return Ok(None);
    };
    let act = Act {
        thread,
        made: node.made,
        did: args.did.clone(),
        told,
        tells,
        is_again,
        goes,
    };
    Ok(Some((Drawn::by_hand(*done, hand), act)))
}

/// Who wrote what a control shows, the last of it.
fn drawn_by(node: &Node) -> By {
    let shown = ["fields", "label", "moves", "send", "title", "tone"];
    let marks = node.bag.held().marks.iter();
    let marks = marks.filter(|(what, _)| {
        let name = what.split('.').next().unwrap_or_default();
        shown.contains(&name)
    });
    let last = marks.map(|(_, mark)| mark).max_by_key(|mark| mark.at);
    last.map_or(node.by, |mark| mark.by)
}

impl Act {
    /// Keeps it as what its person last did there.
    fn keep(&self, rows: &impl ScopedTx, revision: u64) -> Result<(), Refusal> {
        let node = Value::Text(self.told.node.as_str());
        if let Some(goes) = self.goes {
            let goes = goes.to_string();
            let row = [
                ("thread", Value::Text(&self.thread)),
                ("node", node),
                ("made", integer(self.made)),
                ("person", Value::Text(&goes)),
            ];
            rows.run(DROP_ACT, row)?;
        }
        let (person, did) = (self.told.person.to_string(), json(&self.did)?);
        let sources = json(&self.told.source_scopes)?;
        let row = [
            ("thread_id", Value::Text(&self.thread)),
            ("node", node),
            ("made", integer(self.made)),
            ("person_id", Value::Text(&person)),
            ("revision", integer(revision)),
            ("did", Value::Text(&did)),
            ("source_scopes", Value::Text(&sources)),
            ("at", integer(self.told.at)),
        ];
        let change = if self.is_again { SET_ACT } else { ADD_ACT };
        Ok(rows.run(change, row).map(drop)?)
    }
}
