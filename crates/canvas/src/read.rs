// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `canvas.read`: a page at a time, by the nodes' ids. A person and a turn
//! read the same document. A turn's pages are smaller, and each says what it
//! was worked out from.

use std::sync::Arc;

use arca::{ScopedRead, Value};
use prima::canvas::{NodeId, Pointing};
use prima::digest::Digest;
use prima::{Class, PersonId, Reason, Refusal};
use sanctum::Admitted;

use crate::Parts;
use crate::apply::draws_on;
use crate::open::look;
use crate::ops::canvas::{Acted, Asset, Look, NodeView, Outlined};
use crate::ops::{CanvasRead, CanvasReadAnswer};
use crate::rows::{load, load_names, sound};
use crate::scene::doc::{Doc, Node};
use crate::scene::{pointing, view};
use crate::tables::{ACTS_AFTER, ActRow, integer};

/// The most bytes of one answer: inside one frame of a person's socket, and
/// inside what a turn keeps of a result.
pub(crate) const TO_A_PERSON: usize = 240 * 1024;
const TO_A_TURN: usize = 31 * 1024;
/// What an answer is beside what is listed in it.
const AROUND: usize = 256;

const NODES: usize = 200;
const ASSETS: usize = 64;
const ACTS: usize = 50;
const PARTS: usize = 128;
const PLAYS: usize = 64;
/// What the place of a movement begins with, before how many came ahead of
/// it. The place of a part is the place of its node, a number alone.
const OF_PLAYS: &str = "plays.";

const NO_SUCH_PLACE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("place_unreadable"),
    "You can't read from there. Continue from the point the last answer gave.",
);
const UNREADABLE: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("canvas_unreadable"),
    "Something went wrong.",
);

pub(crate) async fn read(
    parts: &Arc<Parts>,
    call: Admitted<CanvasRead>,
) -> Result<CanvasReadAnswer, Refusal> {
    let (parts, store) = (parts.clone(), parts.store().clone());
    let read = store.read(move |tx| {
        let rows = look(&call, tx, &*parts.threads, call.args().thread)?;
        let thread = call.args().thread.to_string();
        let mut doc = load(&rows, &thread)?;
        let asked = asks_names(&doc, call.args().of.as_ref());
        load_names(&rows, &thread, &mut doc, asked)?;
        let acts = |of: ActsOf<'_>| kept_acts(&rows, &thread, of);
        let answer = answers(&call, &doc, &acts)?;
        sound(&doc)?;
        Ok(answer)
    });
    read.await
}

/// Every asset whose names an answer to `look` goes by.
fn asks_names(doc: &Doc, look: Option<&Look>) -> Vec<String> {
    match look {
        Some(Look::Parts(blob)) => {
            let blob = Digest::parse(blob).ok();
            let held = doc.assets.values().filter(|it| Some(it.blob) == blob);
            held.take(1).map(|it| it.id.clone()).collect()
        }
        Some(Look::Pointed(pointing)) => pointing::asks_names(doc, pointing),
        _ => Vec::new(),
    }
}

/// Some of what people did with one control: those after a person's id, and no
/// more than so many.
pub(crate) struct ActsOf<'a> {
    pub(crate) node: &'a Node,
    pub(crate) after: &'a str,
    pub(crate) most: usize,
}

fn kept_acts(
    rows: &impl ScopedRead,
    thread: &str,
    ActsOf { node, after, most }: ActsOf<'_>,
) -> Result<Vec<ActRow>, Refusal> {
    let of = [
        ("thread", Value::Text(thread)),
        ("node", Value::Text(node.id.as_str())),
        ("made", integer(node.made)),
        ("after", Value::Text(after)),
        ("limit", integer(most as u64)),
    ];
    Ok(rows.many(ACTS_AFTER, of)?)
}

/// Finds what people did with a control.
pub(crate) type Finds<'a> = dyn Fn(ActsOf<'_>) -> Result<Vec<ActRow>, Refusal> + 'a;

/// What `call` is answered of `doc`. `acts` finds what people did.
pub(crate) fn answers(
    call: &Admitted<CanvasRead>,
    doc: &Doc,
    acts: &Finds<'_>,
) -> Result<CanvasReadAnswer, Refusal> {
    let args = call.args();
    let after = args.after.as_deref();
    let most = if call.execution().is_some() {
        TO_A_TURN
    } else {
        TO_A_PERSON
    };
    match &args.of {
        None => canvas(call, doc, doc.after(after), most),
        Some(Look::Nodes(nodes)) => {
            let nodes = within(doc, nodes)?;
            let nodes = nodes
                .into_iter()
                .filter(|it| after.is_none_or(|after| it.id.as_str() > after));
            canvas(call, doc, nodes, most)
        }
        Some(Look::Outline(_)) => Ok(outline(call, doc, after, most)),
        Some(Look::Pointed(pointing)) => pointed(call, doc, pointing),
        Some(Look::Acts(node)) => self::acts(call, doc, (node, acts), most),
        Some(Look::Parts(blob)) => self::parts(call, doc, blob, most),
    }
}

/// Each of `named` that is there and all inside them, by their ids.
fn within<'d>(doc: &'d Doc, named: &[String]) -> Result<Vec<&'d Node>, Refusal> {
    let mut nodes: Vec<&Node> = Vec::new();
    for id in named {
        let id = NodeId::parse(id).map_err(|_| crate::scene::refusals::NAME)?;
        nodes.extend(doc.get(&id));
        nodes.extend(doc.below(&id));
    }
    nodes.sort_unstable_by(|one, other| one.id.cmp(&other.id));
    nodes.dedup_by(|one, other| one.id == other.id);
    Ok(nodes)
}

fn canvas<'d>(
    call: &Admitted<CanvasRead>,
    doc: &'d Doc,
    nodes: impl Iterator<Item = &'d Node>,
    most: usize,
) -> Result<CanvasReadAnswer, Refusal> {
    let mut nodes = nodes.peekable();
    let (mut told, mut views, mut assets) = (Vec::new(), Vec::<NodeView>::new(), Vec::new());
    let mut bytes = AROUND;
    while let Some(node) = nodes.peek() {
        let view = view::view(doc, node).ok_or(UNREADABLE)?;
        let named = node.assets.iter().filter_map(|it| doc.assets.get(it));
        let new = named.map(|it| it.wire());
        let new: Vec<Asset> = new.filter(|it| !assets.contains(it)).collect();
        let adds = |it: usize| it + 1;
        let long =
            adds(view::bytes(&view)) + new.iter().map(|it| adds(view::bytes(it))).sum::<usize>();
        let is_full =
            views.len() == NODES || assets.len() + new.len() > ASSETS || bytes + long > most;
        // One node always fits, whatever else does.
        if is_full && !views.is_empty() {
            break;
        }
        bytes += long;
        told.push(node.id.clone());
        views.push(view);
        assets.extend(new);
        nodes.next();
    }
    let next = nodes.peek().and(told.last()).map(ToString::to_string);
    draws_on(call, doc, told);
    Ok(CanvasReadAnswer::Canvas {
        assets,
        next,
        nodes: views,
        revision: doc.revision,
    })
}

fn outline(
    call: &Admitted<CanvasRead>,
    doc: &Doc,
    after: Option<&str>,
    most: usize,
) -> CanvasReadAnswer {
    let mut nodes = doc.after(after).peekable();
    let (mut told, mut outlined, mut bytes) = (Vec::new(), Vec::<Outlined>::new(), AROUND);
    while let Some(node) = nodes.peek() {
        let line = view::outlined(node);
        let long = view::bytes(&line) + 1;
        if outlined.len() == NODES || bytes + long > most {
            break;
        }
        bytes += long;
        told.push(node.id.clone());
        outlined.push(line);
        nodes.next();
    }
    let next = nodes.peek().and(told.last()).map(ToString::to_string);
    draws_on(call, doc, told);
    CanvasReadAnswer::Outline {
        next,
        nodes: outlined,
        revision: doc.revision,
    }
}

fn pointed(
    call: &Admitted<CanvasRead>,
    doc: &Doc,
    pointing: &Pointing,
) -> Result<CanvasReadAnswer, Refusal> {
    let pointed = pointing::resolve(doc, pointing)?;
    let node = pointed.node;
    let asset = node.and_then(|it| it.text("asset"));
    let asset = asset.and_then(|it| doc.assets.get(it)).map(|it| it.wire());
    let told = pointing.nodes.iter().cloned();
    // The old file says whether a part's name was its only one.
    let picked = pointing.pick.as_ref().and_then(|it| it.asset);
    let old = doc.assets.values().filter(|it| Some(it.blob) == picked);
    if call.execution().is_some() {
        let from = old.flat_map(|it| it.sources.iter());
        from.for_each(|scope| call.drew_on(*scope));
    }
    draws_on(call, doc, told);
    let node = node.map(|it| view::view(doc, it).ok_or(UNREADABLE));
    Ok(CanvasReadAnswer::Pointed {
        asset,
        first: pointed.first,
        node: node.transpose()?,
        revision: doc.revision,
        still: pointed.still,
    })
}

/// What each person last did with one control, by the people's ids. Of one
/// that is not there nobody did anything.
fn acts(
    call: &Admitted<CanvasRead>,
    doc: &Doc,
    (node, found): (&str, &Finds<'_>),
    most: usize,
) -> Result<CanvasReadAnswer, Refusal> {
    let id = NodeId::parse(node).map_err(|_| crate::scene::refusals::NAME)?;
    let after = call.args().after.as_deref();
    let after = after.map(|it| it.parse::<PersonId>().map_err(|_| NO_SUCH_PLACE));
    let after = after.transpose()?.map(|it| it.to_string());
    let nothing = CanvasReadAnswer::Acts {
        acts: Vec::new(),
        next: None,
        revision: doc.revision,
    };
    let Some(node) = doc.get(&id) else {
        return Ok(nothing);
    };
    let found = found(ActsOf {
        node,
        after: after.as_deref().unwrap_or_default(),
        most: ACTS + 1,
    })?;
    let (mut acts, mut bytes, mut next) = (Vec::<Acted>::new(), AROUND, None);
    for row in found {
        let acted = Acted {
            at: row.at,
            did: row.did,
            person: row.person,
            revision: row.revision,
        };
        let long = view::bytes(&acted) + 1;
        if acts.len() == ACTS || bytes + long > most {
            next = acts.last().map(|it| it.person.to_string());
            break;
        }
        bytes += long;
        if call.execution().is_some() {
            row.sources.iter().for_each(|scope| call.drew_on(*scope));
        }
        acts.push(acted);
    }
    draws_on(call, doc, [id]);
    Ok(CanvasReadAnswer::Acts {
        acts,
        next,
        revision: doc.revision,
    })
}

/// What one model of the canvas is made of, by the places of its nodes. Of
/// bytes that no asset of it has, or that are no model's, that is nothing.
fn parts(
    call: &Admitted<CanvasRead>,
    doc: &Doc,
    blob: &str,
    most: usize,
) -> Result<CanvasReadAnswer, Refusal> {
    let digest = Digest::parse(blob).map_err(|_| crate::scene::refusals::DIGEST)?;
    // Every movement comes before any part.
    let after = call.args().after.as_deref();
    let (is_of_plays, place) = match after.map(|it| (it.strip_prefix(OF_PLAYS), it)) {
        None => (true, None),
        Some((Some(it), _)) => (true, Some(it)),
        Some((None, it)) => (false, Some(it)),
    };
    let place = place.map(|it| it.parse::<u64>().map_err(|_| NO_SUCH_PLACE));
    let place = place.transpose()?;
    let held: Vec<_> = doc.assets.values().filter(|it| it.blob == digest).collect();
    let Some(asset) = held.first() else {
        return Ok(CanvasReadAnswer::Parts {
            blob: blob.to_owned(),
            next: None,
            parts: Vec::new(),
            plays: Vec::new(),
        });
    };
    if call.execution().is_some() {
        let from = held.iter().flat_map(|it| it.sources.iter());
        from.for_each(|scope| call.drew_on(*scope));
    }
    let named = &asset.names().plays;
    let (plays, after) = if is_of_plays {
        let told = usize::try_from(place.unwrap_or(0)).ok();
        let left = told.and_then(|told| named.get(told..));
        (left.unwrap_or_default(), None)
    } else {
        (&[][..], place)
    };
    let mut bytes = AROUND;
    let mut told = Vec::new();
    for name in plays {
        let long = view::bytes(name) + 1;
        if told.len() == PLAYS || bytes + long > most {
            break;
        }
        bytes += long;
        told.push(name.clone());
    }
    if told.len() < plays.len() {
        let ahead = named.len() - plays.len() + told.len();
        return Ok(CanvasReadAnswer::Parts {
            blob: blob.to_owned(),
            next: Some(format!("{OF_PLAYS}{ahead}")),
            parts: Vec::new(),
            plays: told,
        });
    }
    let left = asset.told();
    let left = left.filter(|it| after.is_none_or(|after| it.node_index > after));
    let mut left = left.peekable();
    let mut parts: Vec<crate::ops::canvas::Part> = Vec::new();
    while let Some(part) = left.peek() {
        let long = view::bytes(part) + 1;
        if parts.len() == PARTS || bytes + long > most {
            break;
        }
        bytes += long;
        parts.extend(left.next());
    }
    // Where no part had room beside the movements, all of those were told.
    let last = parts.last().map(|it| it.node_index.to_string());
    let last = last.unwrap_or_else(|| format!("{OF_PLAYS}{}", named.len()));
    Ok(CanvasReadAnswer::Parts {
        blob: blob.to_owned(),
        next: left.peek().map(|_| last),
        parts,
        plays: told,
    })
}
