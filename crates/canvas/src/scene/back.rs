// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How what was kept of a batch is put back: piece by piece, the last first,
//! and each piece whole or not at all.
//!
//! A piece is held against what happened since the batch it undoes. Whatever
//! was written, attached or used since stays, and everything it would take
//! with it stays too. So does a piece that needs one that stays: the canvas
//! holds to its rules with whatever is put back, and nothing is put back that
//! was only there while the batch was being done.

use std::collections::{BTreeMap, BTreeSet};

use prima::Refusal;
use prima::canvas::NodeId;
use serde_json::Value as Json;

use crate::ops::canvas::OutlinedKind;
use crate::scene::bounds;
use crate::scene::doc::{Bag, Mark, Node, Weight};
use crate::scene::draft::{Draft, News, Step, Stop};
use crate::scene::undo::{Grasp, Of, Piece, Put, Snapshot, Was};
use crate::scene::{kinds, layout, needs, refusals as no};

/// How often all of it is gone through at most, to leave what does not go with
/// the rest, and how many things are put back in that: whoever else writes in
/// the home waits for it. The first half of the rounds leave one piece for
/// each thing that is wrong, and the others whatever has any part in it. What
/// is wrong still after all of them has everything left. Few undos need a
/// second.
const ROUNDS: usize = 12;
const PUT_BACK: usize = 40_000;
/// How often a node is tried with a piece and without, in one round.
const TRIES: usize = 256;

/// What the pieces of one batch say of each node, by their places in it.
struct Said<'p> {
    pieces: &'p [Piece],
    /// Every piece that writes a property.
    values: BTreeMap<(&'p NodeId, &'p str), Vec<usize>>,
    /// Every piece that puts a node somewhere, the one that brings it back,
    /// and the one that takes it out.
    places: BTreeMap<&'p NodeId, Vec<usize>>,
    restores: BTreeMap<&'p NodeId, usize>,
    removes: BTreeMap<&'p NodeId, usize>,
    /// Which pieces are one: each names another of them, or itself.
    ties: Vec<usize>,
}

impl<'p> Said<'p> {
    /// Pieces that write the same thing are one, since what was there between
    /// the two was never there to anyone. So are those of a file and of what
    /// it says it was made from, which is one claim, and all that was done to
    /// a node before it was removed, which nobody saw either.
    fn of(pieces: &'p [Piece]) -> Self {
        let mut said = Self {
            pieces,
            values: BTreeMap::new(),
            places: BTreeMap::new(),
            restores: BTreeMap::new(),
            removes: BTreeMap::new(),
            ties: (0..pieces.len()).collect(),
        };
        let mut firsts: BTreeMap<(&NodeId, &str), usize> = BTreeMap::new();
        for (nth, piece) in pieces.iter().enumerate() {
            for put in &piece.puts {
                let (id, what) = match put {
                    Put::Value { node, what, .. } => {
                        said.values.entry((&node.id, what)).or_default().push(nth);
                        let is_claim = what == "made_from";
                        (&node.id, if is_claim { "asset" } else { what.as_str() })
                    }
                    Put::Place { node, .. } => {
                        said.places.entry(&node.id).or_default().push(nth);
                        (&node.id, "place")
                    }
                    Put::Restore { nodes } => {
                        let nodes = nodes.iter().map(|it| (&it.node.id, nth));
                        said.restores.extend(nodes);
                        continue;
                    }
                    Put::Remove { nodes } => {
                        said.removes.extend(nodes.iter().map(|it| (&it.id, nth)));
                        continue;
                    }
                };
                let first = *firsts.entry((id, what)).or_insert(nth);
                said.is_one_with(first, nth);
            }
        }
        for ((id, _), first) in firsts {
            if let Some(restores) = said.restores.get(id).copied() {
                said.is_one_with(first, restores);
            }
        }
        said
    }

    /// What names all the pieces that are one with `nth`.
    fn whole(&self, nth: usize) -> usize {
        let mut at = nth;
        while self.ties[at] != at {
            at = self.ties[at];
        }
        at
    }

    fn is_one_with(&mut self, one: usize, other: usize) {
        let (one, other) = (self.whole(one), self.whole(other));
        // The way to the name of each stays as short as it is.
        self.ties[one.max(other)] = one.min(other);
    }

    /// Every piece that writes the property `what` of `id`.
    fn writes(&self, id: &NodeId, what: &str) -> Vec<usize> {
        self.values.get(&(id, what)).cloned().unwrap_or_default()
    }

    /// Every piece that writes something of `id`, the last first, with those
    /// that are one beside each other.
    fn writes_any(&self, id: &NodeId) -> Vec<Vec<usize>> {
        let of_it = self.values.range((id, "")..);
        let of_it = of_it.take_while(|((it, _), _)| *it == id);
        let mut wholes: BTreeMap<usize, BTreeSet<usize>> = BTreeMap::new();
        for nth in of_it.flat_map(|(_, pieces)| pieces) {
            wholes.entry(self.whole(*nth)).or_default().insert(*nth);
        }
        let wholes = wholes.into_values().rev();
        wholes.map(|it| it.into_iter().rev().collect()).collect()
    }
}

impl Draft {
    /// Puts back what `pieces` say, as far as nothing was done there since and
    /// nothing of it needs what is left. What is left as it is is told in
    /// `replaced`.
    pub(crate) fn undoes(&mut self, pieces: &[Piece]) -> Result<(), Refusal> {
        let said = Said::of(pieces);
        let mut left: BTreeSet<usize> = BTreeSet::new();
        let mut why: BTreeMap<usize, News> = BTreeMap::new();
        let puts = pieces.iter().flat_map(|it| &it.puts).map(|put| match put {
            Put::Restore { nodes } => nodes.len(),
            _ => 1,
        });
        let rounds = (PUT_BACK / puts.sum::<usize>().max(1)).clamp(2, ROUNDS);
        for round in 0..=rounds {
            if round == rounds {
                left = (0..pieces.len()).map(|nth| said.whole(nth)).collect();
            }
            let back = self.goes_back(&said, &left, &mut why)?;
            let is_torn = |nth: &usize| !back.contains(nth);
            let torn = (0..pieces.len()).filter(is_torn).map(|nth| said.whole(nth));
            let torn: BTreeSet<usize> = torn.collect();
            let mut needing: BTreeSet<usize> = back
                .iter()
                .map(|nth| said.whole(*nth))
                .filter(|it| torn.contains(it))
                .collect();
            if needing.is_empty() {
                let wrong = self.needing(&said, &back, round < rounds / 2);
                self.is_held = wrong.is_none();
                let wrong = wrong.into_iter().flatten();
                needing = wrong.map(|nth| said.whole(nth)).collect();
            }
            if needing.is_empty() {
                break;
            }
            // With these left too, another may need one of them.
            left.extend(needing);
            let mut doc = std::mem::take(&mut self.doc);
            doc.back_to(0);
            *self = Self::new(doc, self.by, self.since, std::mem::take(&mut self.sources));
        }
        // For an undo, what stops a piece stops no other.
        self.replaced = std::mem::take(&mut self.stops);
        let doc = &self.doc;
        self.touched.retain(|id| doc.has(id));
        Ok(())
    }

    /// Puts back each piece that nothing stops and that is none of `left`, and
    /// answers which those are. `why` is what stopped a piece, which is told
    /// of it from then on.
    fn goes_back(
        &mut self,
        said: &Said<'_>,
        left: &BTreeSet<usize>,
        why: &mut BTreeMap<usize, News>,
    ) -> Result<BTreeSet<usize>, Refusal> {
        let mut back = BTreeSet::new();
        let mut left = left.clone();
        for (nth, piece) in said.pieces.iter().enumerate().rev() {
            let whole = said.whole(nth);
            if left.contains(&whole) {
                match why.get(&nth) {
                    Some(news) => self.stops.hears(news.clone()),
                    None => self.leaves(piece)?,
                }
                continue;
            }
            // One thing is asked for all it needs before it is done, and is
            // never to be taken back.
            let is_one = matches!(&piece.puts[..], [Put::Value { .. } | Put::Place { .. }]);
            let mark = (!is_one).then(|| self.doc.mark());
            let done = if is_one {
                piece.puts.iter().try_for_each(|put| {
                    self.asks(put)?;
                    self.rests(put)?;
                    self.does(put)
                })
            } else {
                let mut puts = piece.puts.iter().rev();
                let done = puts.try_for_each(|put| {
                    self.asks(put)?;
                    self.does(put)
                });
                // What one of them names another may only have put back.
                done.and_then(|()| piece.puts.iter().try_for_each(|put| self.rests(put)))
            };
            let Err(stop) = done else {
                self.seals();
                back.insert(nth);
                continue;
            };
            if let Some(mark) = mark {
                self.doc.back_to(mark);
            }
            match &stop {
                Stop::News(news) => drop(why.insert(nth, news.clone())),
                Stop::Follows => self.leaves(piece)?,
                Stop::Refused(_) => {}
            }
            self.settles(Err(stop))?;
            left.insert(whole);
        }
        Ok(back)
    }

    /// Tells that `piece` is left as it is, by whoever wrote that last.
    fn leaves(&mut self, piece: &Piece) -> Result<(), Refusal> {
        for put in &piece.puts {
            let (id, what) = match put {
                Put::Value { node, what, .. } => (&node.id, what.as_str()),
                Put::Place { node, .. } => (&node.id, "place"),
                Put::Restore { nodes } => {
                    for id in nodes.iter().map(|it| &it.node.id) {
                        let gone = self.is_gone(id);
                        self.settles(Err(Stop::News(gone)))?;
                    }
                    continue;
                }
                Put::Remove { nodes } => {
                    for id in nodes.iter().map(|it| &it.id) {
                        let there = self.stands(id, "place");
                        self.settles(Err(Stop::News(there)))?;
                    }
                    continue;
                }
            };
            let stands = self.stands(id, what);
            self.settles(Err(Stop::News(stands)))?;
        }
        Ok(())
    }

    /// `what` of the node `id` as somebody wrote it last.
    fn stands(&self, id: &NodeId, what: &str) -> News {
        let node = self.doc.get(id);
        let mark = node.and_then(|node| node.mark(what)).copied();
        let (at, by) = mark.map_or((0, self.by), |it| (it.at, it.by));
        self.news(id, what, at, by)
    }

    /// Pieces that went `back` and are to be left, for the canvas to hold to
    /// its rules. Where it is `careful` that is as few as each thing that is
    /// wrong goes away without, and otherwise all that have a part in it. None
    /// where nothing is wrong.
    fn needing(
        &self,
        said: &Said<'_>,
        back: &BTreeSet<usize>,
        careful: bool,
    ) -> Option<BTreeSet<usize>> {
        let before = self.doc.before();
        let wrong = Wrong {
            draft: self,
            said,
            back,
            before: &before,
            careful,
        };
        let (mut needing, mut is_wrong) = (BTreeSet::new(), false);
        let mut leaves = |pieces: Vec<usize>| {
            is_wrong = true;
            needing.extend(pieces);
        };
        let mut tries = if careful { TRIES } else { 0 };
        for id in &self.touched {
            let node = self.doc.get(id);
            let in_scene = self.doc.is_in_scene(id);
            if node.is_some_and(|node| needs::hold(node, in_scene).is_err()) {
                leaves(wrong.holds_not(id, in_scene, &mut tries));
            }
        }
        for (id, what) in self.without_parts() {
            leaves(wrong.back(said.writes(&id, &what)));
        }
        for ring in layout::rings(&self.doc, &self.touched) {
            leaves(wrong.closes(&ring));
        }
        for id in said.removes.keys() {
            let takes = wrong.takes_from(id);
            if !takes.is_empty() {
                leaves(takes);
            }
        }
        for it in needs::misnamed(&self.doc, &self.touched, &self.restored) {
            leaves(wrong.names_not(&it));
        }
        is_wrong.then_some(needing)
    }

    /// The node that is the one `was`, or why it is not there.
    fn still(&self, was: &Was) -> Step<&Node> {
        match self.doc.get(&was.id) {
            Some(node) if node.made == was.made => Ok(node),
            Some(node) => Err(self.is_other(node, "there")),
            None => Err(Stop::News(self.is_gone(&was.id))),
        }
    }

    /// Fails unless what was named is there still: the same node, and of it
    /// the same parameter, or the part of the same file.
    fn still_named(&self, grasp: &Grasp) -> Step<()> {
        let node = self.still(&grasp.node)?;
        let what = match &grasp.of {
            None => return Ok(()),
            Some(Of::Param { key, made }) => {
                let what = format!("params.{key}");
                let is_it = |mark: &Mark| mark.made == *made;
                if node.value(&what).is_some() && node.mark(&what).is_some_and(is_it) {
                    return Ok(());
                }
                what
            }
            Some(Of::Part { blob, .. }) => {
                if self.shows(&node.id) == Some(*blob) {
                    return Ok(());
                }
                "asset".to_owned()
            }
        };
        Err(Stop::News(self.stands(&node.id, &what)))
    }

    /// Whether `put` takes out what is not there, and nobody took out since.
    fn is_done(&self, put: &Put) -> bool {
        let Put::Value {
            node,
            what,
            value: None,
            ..
        } = put
        else {
            return false;
        };
        let at = self.doc.get(&node.id);
        at.is_some_and(|at| at.value(what).is_none() && at.mark(what).is_none())
    }

    /// Asks for all that `put` writes, moves or takes.
    fn asks(&mut self, put: &Put) -> Step<()> {
        match put {
            Put::Value {
                node, what, value, ..
            } => {
                self.still(node)?;
                if self.is_done(put) {
                    return Ok(());
                }
                self.touches(&node.id, what)?;
                self.touches_what_it_shows(&node.id, what, value.as_ref())
            }
            Put::Place { node, inside, .. } => {
                self.still(node)?;
                self.touches(&node.id, "place")?;
                let Some(inside) = inside else {
                    return Ok(());
                };
                let inside = self.still(inside)?;
                let mut above = self.doc.above(&inside.id);
                if inside.id == node.id || above.any(|it| it.id == node.id) {
                    return Err(Stop::News(self.is_elsewhere(inside)));
                }
                Ok(())
            }
            Put::Restore { nodes } => self.has_room(nodes),
            Put::Remove { nodes } => nodes.iter().try_for_each(|it| self.still(it).map(drop)),
        }
    }

    /// Fails unless everything that `put` names is there still, and is what it
    /// is taken for.
    fn rests(&self, put: &Put) -> Step<()> {
        let Put::Value {
            node,
            what,
            value: Some(value),
            holds,
            ..
        } = put
        else {
            return Ok(());
        };
        holds.iter().try_for_each(|it| self.still_named(it))?;
        let kind = self.still(node)?.kind;
        self.names((&node.id, kind), what, value)
    }

    fn does(&mut self, put: &Put) -> Step<()> {
        match put {
            Put::Value {
                node,
                what,
                value,
                since,
                place,
                stands,
                ..
            } => {
                if self.is_done(put) {
                    return Ok(());
                }
                if let Some((fills, stands)) = value.as_ref().zip(*stands) {
                    self.known.insert(fills.to_string(), stands);
                }
                // What it was is what `puts` writes down, so an undo is undone
                // alike.
                self.puts(&node.id, what, value.clone());
                let mark = self.mark_since(*since);
                if place.is_some() {
                    // An entry comes back where it was among the others.
                    self.writes(&node.id, what, None, mark, None);
                }
                self.writes(&node.id, what, value.clone(), mark, *place);
            }
            Put::Place {
                node,
                inside,
                order,
            } => {
                let inside = inside.as_ref().map(|it| it.id.clone());
                self.moves(&node.id, inside, *order);
            }
            Put::Restore { nodes } => return self.restores(nodes),
            Put::Remove { nodes } => {
                let ids: Vec<NodeId> = nodes.iter().map(|it| it.id.clone()).collect();
                return self.removes(&ids);
            }
        }
        Ok(())
    }

    /// That something is there again since now, which was made at `since`.
    fn mark_since(&self, since: Option<u64>) -> Mark {
        Mark {
            at: self.revision,
            by: self.by,
            made: since.unwrap_or(self.revision),
        }
    }

    /// Asks for what goes with the property `what` of `id` as that becomes
    /// `value`: with another file, all that is said of the parts of the one it
    /// shows, and what that was made from; with no parameter, every control
    /// that moves it.
    fn touches_what_it_shows(&mut self, id: &NodeId, what: &str, value: Option<&Json>) -> Step<()> {
        if what == "asset" {
            let next = value.and_then(Json::as_str);
            let next = next
                .and_then(|it| self.doc.assets.get(it))
                .map(|it| it.blob);
            if self.shows(id) != next {
                let marks = self.doc.get(id).map(|node| node.bag.held().marks.keys());
                let marks = marks.into_iter().flatten();
                let of_it = marks.filter(|it| it.starts_with("parts.") || *it == "made_from");
                for what in of_it.cloned().collect::<Vec<_>>() {
                    self.touches(id, &what)?;
                }
                for (holder, what, ..) in self.holds_on_parts(id) {
                    self.touches(&holder, &what)?;
                }
            }
        }
        if value.is_none()
            && let Some(moves) = self.controls_of(id, what).first()
        {
            self.touches_all(moves)?;
            // It is of the batch itself, and was left.
            return Err(Stop::Follows);
        }
        Ok(())
    }

    /// Fails unless each of `nodes` may come back: nobody has its id, and what
    /// it was in and all it named are there still or come back with it.
    fn has_room(&mut self, nodes: &[Snapshot]) -> Step<()> {
        let back: BTreeSet<&NodeId> = nodes.iter().map(|it| &it.node.id).collect();
        for snapshot in nodes {
            let id = &snapshot.node.id;
            self.touched.insert(id.clone());
            if let Some(node) = self.doc.get(id) {
                return Err(self.is_other(node, "there"));
            }
            let inside = snapshot.inside.iter();
            for inside in inside.filter(|it| !back.contains(&it.id)) {
                self.still(inside)?;
            }
            let named = snapshot.holds.iter();
            for grasp in named.filter(|it| !back.contains(&it.node.id)) {
                self.still_named(grasp)?;
            }
        }
        Ok(())
    }

    fn restores(&mut self, nodes: &[Snapshot]) -> Step<()> {
        for snapshot in nodes {
            let mut held = snapshot.held.clone();
            // It is there again since now, and so is whatever it is tied to by
            // what it holds. The rest of that is as old as it was.
            let ties = kinds::each(&snapshot.held.props);
            let ties = ties.filter(|(what, value)| kinds::holding(what, value).is_some());
            for what in ties.map(|(what, _)| what).chain(["place".to_owned()]) {
                if let Some(mark) = held.marks.get_mut(&what) {
                    (mark.at, mark.by) = (self.revision, self.by);
                }
            }
            let node = Node {
                id: snapshot.node.id.clone(),
                kind: snapshot.kind,
                inside: snapshot.inside.as_ref().map(|it| it.id.clone()),
                order: snapshot.order,
                bag: Bag::of(held),
                holds: BTreeSet::new(),
                assets: BTreeSet::new(),
                placed: None,
                made: snapshot.node.made,
                changed: self.revision,
                by: self.by,
                used: snapshot.used,
                weight: snapshot
                    .stands
                    .map_or_else(Weight::default, |it| Weight::of(it, 0)),
                sources: snapshot.sources.clone(),
            };
            let mut node = node.naming();
            node.sources.absorb(&self.sources);
            if let Some(stands) = snapshot.stands {
                self.known.insert(bounds::fills_of(&node), stands);
            }
            self.restored.insert(node.id.clone());
            self.doc.put(node);
        }
        for snapshot in nodes {
            let one = (&snapshot.node.id, snapshot.kind);
            for (what, value) in kinds::each(&snapshot.held.props) {
                self.names(one, &what, value)?;
            }
        }
        let nodes = nodes.iter().map(|it| it.node.clone()).collect();
        self.records_alone(Put::Remove { nodes });
        Ok(())
    }
}

/// What is wrong with a canvas that pieces were put back on, and which of
/// them that is for.
struct Wrong<'w> {
    draft: &'w Draft,
    said: &'w Said<'w>,
    back: &'w BTreeSet<usize>,
    before: &'w BTreeMap<&'w NodeId, Option<&'w Node>>,
    careful: bool,
}

impl Wrong<'_> {
    /// Those of `pieces` that went back.
    fn back(&self, pieces: impl IntoIterator<Item = usize>) -> Vec<usize> {
        let pieces = pieces.into_iter();
        pieces.filter(|nth| self.back.contains(nth)).collect()
    }

    fn was(&self, id: &NodeId) -> Option<&Node> {
        self.before.get(id).copied().flatten()
    }

    /// The node `id` does not hold with all that went back. Each piece that
    /// holds with those before it goes back all the same.
    fn holds_not(&self, id: &NodeId, in_scene: bool, tries: &mut usize) -> Vec<usize> {
        if let Some(nth) = self.said.restores.get(id) {
            return vec![*nth];
        }
        let Some(mut held) = self.was(id).cloned() else {
            return Vec::new();
        };
        let mut left = Vec::new();
        for whole in self.said.writes_any(id) {
            let whole = self.back(whole);
            if *tries == 0 {
                left.extend(whole);
                continue;
            }
            *tries -= 1;
            let mut tried = held.clone();
            let puts = whole
                .iter()
                .flat_map(|nth| self.said.pieces[*nth].puts.iter().rev());
            for put in puts {
                if let Put::Value {
                    node, what, value, ..
                } = put
                    && node.id == *id
                {
                    tried.writes(what, value.clone(), self.draft.mark_since(None), None);
                }
            }
            if needs::hold(&tried, in_scene).is_ok() {
                held = tried;
            } else {
                left.extend(whole);
            }
        }
        left
    }

    /// Each node of `ring` is placed by the next. Without the piece that
    /// closed it, which was the last of its pieces to go back, it is open.
    fn closes(&self, ring: &BTreeSet<NodeId>) -> Vec<usize> {
        let mut closes = Vec::new();
        for id in ring {
            closes.extend(self.back(self.said.restores.get(id).copied()));
            let now = self.draft.doc.get(id);
            for what in ["align_to", "from", "to"] {
                let was = self.was(id).and_then(|it| it.value(what));
                if was != now.and_then(|it| it.value(what)) {
                    closes.extend(self.back(self.said.writes(id, what)));
                }
            }
            closes.extend(self.moved(id));
        }
        self.least(closes)
    }

    /// As few of `pieces` as there may be: the one that went back last.
    fn least(&self, mut pieces: Vec<usize>) -> Vec<usize> {
        if self.careful {
            pieces = pieces.into_iter().min().into_iter().collect();
        }
        pieces
    }

    /// Every piece that has the node `id` in another container than it was.
    fn moved(&self, id: &NodeId) -> Vec<usize> {
        let now = self.draft.doc.get(id).map(|it| &it.inside);
        if self.was(id).map(|it| &it.inside) == now {
            return Vec::new();
        }
        self.back(self.said.places.get(id).into_iter().flatten().copied())
    }

    /// The node `id` was to go and is there: nothing of it was there before
    /// the batch, so it stays as it is. Whatever took from it what it was
    /// tied to is left with it.
    fn takes_from(&self, id: &NodeId) -> Vec<usize> {
        let Some((was, now)) = self.was(id).zip(self.draft.doc.get(id)) else {
            return Vec::new();
        };
        let held = kinds::each(was.props()).filter(|(what, value)| now.value(what) != Some(value));
        let held = held.filter_map(|(what, value)| {
            let holding = kinds::holding(&what, value)?;
            let held = NodeId::parse(holding.node).ok()?;
            self.said.removes.get(&held).copied()
        });
        self.back(held)
    }

    /// `wrong` names what is not there, or what is somewhere else. What says
    /// it is left, where that went back. What it names is left otherwise.
    fn names_not(&self, wrong: &needs::Misnamed) -> Vec<usize> {
        let restores = |id: &NodeId| self.said.restores.get(id).copied();
        let says = self.said.writes(&wrong.node, &wrong.what);
        let says = self.back(says.into_iter().chain(restores(&wrong.node)));
        let Some(held) = wrong.held.as_ref().filter(|_| says.is_empty()) else {
            return says;
        };
        let doc = &self.draft.doc;
        if wrong.why == no::NAMES_NOTHING {
            let value = doc.get(&wrong.node).and_then(|it| it.value(&wrong.what));
            let holding = value.and_then(|it| kinds::holding(&wrong.what, it));
            let param = holding.and_then(|it| it.param);
            let what = param.map_or_else(|| "asset".to_owned(), |key| format!("params.{key}"));
            return self.back(self.said.writes(held, &what));
        }
        let ends = [&wrong.node, held].into_iter();
        let ways = ends.flat_map(|id| doc.above(id).map(|it| &it.id).chain([id]));
        let mut moved: Vec<usize> = ways
            .flat_map(|id| {
                let mut moved = self.moved(id);
                moved.extend(self.back(restores(id)));
                moved
            })
            .collect();
        moved.sort_unstable();
        moved.dedup();
        let is_enough = |nth: &&usize| self.agrees_without(**nth, wrong, held);
        let one = moved.iter().find(is_enough).filter(|_| self.careful);
        one.map_or(moved.clone(), |nth| vec![*nth])
    }

    /// Whether `wrong` is right once `nth` and all that is one with it is
    /// left: whether it and what it names are in one scene then.
    fn agrees_without(&self, nth: usize, wrong: &needs::Misnamed, held: &NodeId) -> bool {
        let whole = self.said.whole(nth);
        let is_left = |id: &NodeId| {
            let mut places = self.said.places.get(id).into_iter().flatten();
            places.any(|nth| self.said.whole(*nth) == whole)
        };
        let scene_of = |id: &NodeId| {
            let mut at = self.draft.doc.get(id);
            for _ in 0..=bounds::MAX_NODES {
                let node = at?;
                if node.kind == OutlinedKind::Scene {
                    return Some(&node.id);
                }
                let was = self.was(&node.id).filter(|_| is_left(&node.id));
                at = self.draft.doc.get(was.unwrap_or(node).inside.as_ref()?);
            }
            None
        };
        let scene = match wrong.what.as_str() {
            "opens_at" => Some(&wrong.node),
            _ => scene_of(&wrong.node),
        };
        scene_of(held) == scene
    }
}
