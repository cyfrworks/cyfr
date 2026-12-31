// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How what was kept of a batch is put back: piece by piece, and each piece
//! whole or not at all.
//!
//! Which of them go back is known before anything is done, from the canvas as
//! it is. A piece stays if anything it writes, moves or takes was written,
//! attached or used since, or is locked, if what it needs is not there, or if
//! it needs a piece that stays. So a node that was there before the batch is
//! never taken with one the batch added: that one stays with it. What needs
//! what is gone along once, however long a chain of it is, and nothing stays
//! that no such chain comes to.
//!
//! Those that go back do so the last first, each after what it needs. What is
//! there then is held to the canvas's rules, and as few of them stay besides
//! as it takes to hold.

use std::collections::{BTreeMap, BTreeSet};

use prima::Refusal;
use prima::canvas::NodeId;
use prima::digest::Digest;
use serde_json::Value as Json;

use crate::ops::canvas::OutlinedKind;
use crate::scene::bounds;
use crate::scene::doc::{Bag, By, Mark, Node, Weight};
use crate::scene::draft::{Draft, News, Step, Stop};
use crate::scene::kinds::{self, Grip};
use crate::scene::undo::{Grasp, Of, Piece, Put, Snapshot, Was};
use crate::scene::{layout, needs, refusals as no};

/// How often all of it is done again at most, for what only shows as it is
/// done. Once is enough where nothing was changed since, and what is worked
/// out before and after leaves no more than a third.
const ROUNDS: usize = 8;
/// How often the nodes of one undo are tried with a piece and without. Of one
/// that is tried no more, all that would not hold together stays.
const TRIES: usize = 256;

#[cfg(test)]
thread_local! {
    /// How often the last undo here was done.
    pub(crate) static ROUNDS_TAKEN: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
}

/// Each property of a node, with every piece that writes it and how that does.
type Writes<'p> = BTreeMap<&'p str, Vec<(usize, &'p Put)>>;

/// What the pieces of one batch say of each node, by their places in it.
struct Said<'p> {
    pieces: &'p [Piece],
    values: BTreeMap<&'p NodeId, Writes<'p>>,
    /// Every piece that puts a node somewhere, the one that brings it back,
    /// and the one that takes it out.
    places: BTreeMap<&'p NodeId, Vec<usize>>,
    restores: BTreeMap<&'p NodeId, (usize, &'p Snapshot)>,
    removes: BTreeMap<&'p NodeId, (usize, u64)>,
    /// Which pieces are one: the first of those each is one with.
    wholes: Vec<usize>,
}

/// The name of all that is one with `nth`. The way there is half as long for
/// whoever asks again.
fn whole_of(ties: &mut [usize], nth: usize) -> usize {
    let mut at = nth;
    while ties[at] != at {
        ties[at] = ties[ties[at]];
        at = ties[at];
    }
    at
}

fn ties(ties: &mut [usize], one: usize, other: usize) {
    let (one, other) = (whole_of(ties, one), whole_of(ties, other));
    ties[one.max(other)] = one.min(other);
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
            wholes: (0..pieces.len()).collect(),
        };
        let mut firsts: BTreeMap<(&NodeId, &str), usize> = BTreeMap::new();
        for (nth, piece) in pieces.iter().enumerate() {
            for put in &piece.puts {
                let (id, what) = match put {
                    Put::Value { node, what, .. } => {
                        let writes = said.values.entry(&node.id).or_default();
                        writes.entry(what).or_default().push((nth, put));
                        let is_claim = what == "made_from";
                        (&node.id, if is_claim { "asset" } else { what.as_str() })
                    }
                    Put::Place { node, .. } => {
                        said.places.entry(&node.id).or_default().push(nth);
                        (&node.id, "place")
                    }
                    Put::Restore { nodes, .. } => {
                        let nodes = nodes.iter().map(|it| (&it.node.id, (nth, it)));
                        said.restores.extend(nodes);
                        continue;
                    }
                    Put::Remove { nodes, .. } => {
                        let nodes = nodes.iter().map(|it| (&it.id, (nth, it.made)));
                        said.removes.extend(nodes);
                        continue;
                    }
                };
                let first = *firsts.entry((id, what)).or_insert(nth);
                ties(&mut said.wholes, first, nth);
            }
        }
        for ((id, _), first) in firsts {
            if let Some((restores, _)) = said.restores.get(id) {
                ties(&mut said.wholes, first, *restores);
            }
        }
        for nth in 0..pieces.len() {
            said.wholes[nth] = whole_of(&mut said.wholes, nth);
        }
        said
    }

    /// The first of all the pieces that are one with `nth`, which names them.
    fn whole(&self, nth: usize) -> usize {
        self.wholes[nth]
    }

    /// How each piece from `nth` on writes the property `what` of `id`, the
    /// first of them first: once those went back, it is as it was when `nth`
    /// was done.
    fn writes_from(&self, nth: usize, id: &NodeId, what: &str) -> &[(usize, &'p Put)] {
        let all = self.values.get(id).and_then(|it| it.get(what));
        let all = all.map_or(&[][..], Vec::as_slice);
        &all[all.partition_point(|(it, _)| *it < nth)..]
    }

    /// Whether `put`, one of the piece `nth`, is what says how it was before
    /// the batch. Of all that a batch did to one thing the first of it does,
    /// and nobody goes back to what was there between: the others only have it
    /// let go of whatever it names, or leave wherever it is.
    fn is_first(&self, nth: usize, put: &Put) -> bool {
        match put {
            Put::Value { node, what, .. } => {
                let first = self.writes_from(0, &node.id, what).first();
                first.is_some_and(|(_, it)| std::ptr::eq(*it, put))
            }
            Put::Place { node, .. } => self.places_of(&node.id).first() == Some(&nth),
            Put::Restore { .. } | Put::Remove { .. } => true,
        }
    }

    /// Whether anything was done to the property `what` of `id`, or to where
    /// it is, before what brings it back. That says how it was, and what
    /// brings it back does not.
    fn is_between(&self, id: &NodeId, what: &str) -> bool {
        if what == "place" {
            return self.places.contains_key(id);
        }
        !self.writes_from(0, id, what).is_empty()
    }

    /// What the node of `snapshot` comes back into, as far as that says so.
    fn container_of<'s>(&self, snapshot: &'s Snapshot) -> Option<&'s Was> {
        let inside = snapshot.inside.as_ref();
        inside.filter(|_| !self.is_between(&snapshot.node.id, "place"))
    }

    /// Every piece that puts the node `id` somewhere.
    fn places_of(&self, id: &NodeId) -> &[usize] {
        self.places.get(id).map_or(&[], Vec::as_slice)
    }

    /// The piece that takes out `node`, if the batch added it.
    fn takes(&self, node: &Node) -> Option<usize> {
        let (nth, made) = self.removes.get(&node.id)?;
        (*made == node.made).then_some(*nth)
    }

    /// Which revision had removed the node `id` before the batch brought it
    /// back, or 0 for one that it added.
    fn went(&self, id: &NodeId) -> u64 {
        let puts = self.removes.get(id).map(|(nth, _)| &self.pieces[*nth].puts);
        let went = puts.into_iter().flatten().find_map(|put| match put {
            Put::Remove { wrote, .. } => wrote.get(id).copied(),
            _ => None,
        });
        went.unwrap_or(0)
    }

    /// The piece that brings back the node that is the one `was`, and as what.
    fn brings(&self, was: &Was) -> Option<(usize, &'p Snapshot)> {
        let (nth, snapshot) = self.restores.get(&was.id)?;
        (snapshot.node.made == was.made).then_some((*nth, *snapshot))
    }

    /// Every piece that writes something of `id`, the last first, with those
    /// that are one beside each other.
    fn writes_any(&self, id: &NodeId) -> Vec<Vec<usize>> {
        let of_it = self.values.get(id).into_iter().flat_map(BTreeMap::values);
        let mut wholes: BTreeMap<usize, BTreeSet<usize>> = BTreeMap::new();
        for (nth, _) in of_it.flatten() {
            wholes.entry(self.whole(*nth)).or_default().insert(*nth);
        }
        let wholes = wholes.into_values().rev();
        wholes.map(|it| it.into_iter().rev().collect()).collect()
    }

    /// All the pieces, each after those it needs and after whatever was done
    /// later to the same list of a node, and the last first besides.
    fn order(&self, asked: &[Asked]) -> Vec<usize> {
        let mut after: Vec<Vec<usize>> = vec![Vec::new(); self.pieces.len()];
        let mut last: BTreeMap<(&NodeId, &str), usize> = BTreeMap::new();
        for (nth, piece) in self.pieces.iter().enumerate().rev() {
            for put in &piece.puts {
                let of = match put {
                    Put::Value { node, what, .. } => (&node.id, kinds::list_of(what)),
                    Put::Place { node, .. } => (&node.id, "place"),
                    Put::Restore { .. } | Put::Remove { .. } => continue,
                };
                if let Some(later) = last.insert(of, nth).filter(|it| *it != nth) {
                    after[nth].push(later);
                }
            }
        }
        let mut order = Vec::with_capacity(self.pieces.len());
        let mut is_seen = vec![false; self.pieces.len()];
        let mut way: Vec<(usize, usize)> = Vec::new();
        for nth in (0..self.pieces.len()).rev() {
            if !std::mem::replace(&mut is_seen[nth], true) {
                way.push((nth, 0));
            }
            while let Some((at, gone)) = way.last_mut() {
                let mut before = asked[*at].needs.iter().chain(&after[*at]);
                let Some(next) = before.nth(*gone).copied() else {
                    order.push(*at);
                    way.pop();
                    continue;
                };
                *gone += 1;
                if !std::mem::replace(&mut is_seen[next], true) {
                    way.push((next, 0));
                }
            }
        }
        order
    }
}

/// What one piece goes by.
struct Asked {
    /// The pieces it goes back after, and only with.
    needs: Vec<usize>,
    /// What keeps it whatever becomes of the others.
    stays: Option<Stop>,
}

/// Which pieces stay, and which of the others that keeps: each by its whole.
struct Staying {
    stays: Vec<bool>,
    needed_by: Vec<Vec<usize>>,
}

impl Staying {
    fn of(said: &Said<'_>, asked: &[Asked]) -> Self {
        let mut staying = Self {
            stays: vec![false; asked.len()],
            needed_by: vec![Vec::new(); asked.len()],
        };
        for (nth, asked) in asked.iter().enumerate() {
            for needs in &asked.needs {
                staying.needed_by[said.whole(*needs)].push(said.whole(nth));
            }
        }
        let stays = asked.iter().enumerate();
        let stays = stays.filter(|(_, it)| it.stays.is_some());
        staying.keeps(stays.map(|(nth, _)| said.whole(nth)));
        staying
    }

    /// Has each of `wholes` stay, with all that needs it. Answers those that
    /// did not before.
    fn keeps(&mut self, wholes: impl IntoIterator<Item = usize>) -> Vec<usize> {
        let mut next: Vec<usize> = wholes.into_iter().collect();
        let mut kept = Vec::new();
        while let Some(whole) = next.pop() {
            if !std::mem::replace(&mut self.stays[whole], true) {
                next.extend(&self.needed_by[whole]);
                kept.push(whole);
            }
        }
        kept
    }
}

/// Works out what one piece goes by, on the canvas as it is before anything of
/// the undo is done.
struct Asking<'a, 'p> {
    draft: &'a Draft,
    said: &'a Said<'p>,
    /// The revision that is undone.
    undone: u64,
    nth: usize,
    needs: Vec<usize>,
}

impl<'a> Asking<'a, '_> {
    /// A piece needs none of itself.
    fn needs(&mut self, pieces: impl IntoIterator<Item = usize>) {
        let nth = self.nth;
        self.needs
            .extend(pieces.into_iter().filter(|it| *it != nth));
    }

    /// Whether the property `what` of `id` is what it was as the piece was
    /// done once others went back, which it needs then.
    fn goes_first(&mut self, id: &NodeId, what: &str) -> bool {
        let later = self.said.writes_from(self.nth, id, what);
        self.needs(later.iter().map(|(nth, _)| *nth));
        !later.is_empty()
    }

    /// The node that is the one `was`, none if another piece brings it back,
    /// or why it is not there.
    fn finds(&mut self, was: &Was) -> Step<Option<&'a Node>> {
        let there = self.draft.doc.get(&was.id);
        if let Some(node) = there.filter(|it| it.made == was.made) {
            return Ok(Some(node));
        }
        if let Some((nth, _)) = self.said.brings(was) {
            self.needs([nth]);
            return Ok(None);
        }
        Err(there.map_or_else(
            || Stop::News(self.draft.is_gone(&was.id)),
            |node| self.draft.is_other(node, "there"),
        ))
    }

    /// Fails for a locked node, unless a hand undoes and it was the batch that
    /// locked it.
    fn is_unlocked(&mut self, node: &Node, what: &str) -> Step<()> {
        let is_hand = self.draft.by.is_hand();
        if !node.is_locked() || is_hand && what == "locked" {
            return Ok(());
        }
        // On one the batch added, a newer lock keeps it as anything newer does.
        let is_own = self.said.takes(node).is_some();
        if is_hand && (is_own || self.goes_first(&node.id, "locked")) {
            return Ok(());
        }
        let mark = node.mark("locked");
        let (at, by) = mark.map_or((node.changed, node.by), |it| (it.at, it.by));
        Err(Stop::News(self.draft.news(&node.id, "locked", at, by)))
    }

    /// Fails if anybody wrote what is there as `what` of `node` since, or took
    /// it out. What an undo put back is no newer than it was.
    fn is_old(&self, node: &Node, what: &str) -> Step<()> {
        let mark = node.mark(what);
        if mark.is_some_and(|it| !self.draft.is_newer(it.wrote())) {
            return Ok(());
        }
        let newer = self.draft.newer(node, what);
        newer.map_or(Ok(()), |news| Err(Stop::News(news)))
    }

    /// Fails unless what is there as `what` of `node` is what the batch left:
    /// what the revision `left` wrote, or, where that is not kept, what
    /// nothing was done to since.
    fn is_as_left(&self, node: &Node, what: &str, left: Option<u64>) -> Step<()> {
        match node.mark(what).zip(left) {
            Some((mark, left)) if mark.wrote() == left => Ok(()),
            Some(_) => Err(Stop::News(self.draft.stands(&node.id, what))),
            None => {
                let newer = self.draft.newer(node, what);
                newer.map_or(Ok(()), |news| Err(Stop::News(news)))
            }
        }
    }

    /// Fails unless all of `node`, which the batch added or brought back, is
    /// as it left it: that is what `left` says of it, and otherwise all the
    /// batch's own.
    fn is_whole(&mut self, node: &Node, left: Option<&Digest>) -> Step<()> {
        self.is_unlocked(node, "place")?;
        for what in node.bag.held().marks.keys() {
            self.is_old(node, what)?;
        }
        self.is_unused(node)?;
        if left.is_some_and(|left| *left != node.written()) {
            let marks = node.bag.held().marks.iter();
            let last = marks.max_by_key(|(_, mark)| mark.at);
            let what = last.map_or("place", |(what, _)| what);
            return Err(Stop::News(self.draft.stands(&node.id, what)));
        }
        Ok(())
    }

    /// Fails if somebody was at anything of `node` since.
    fn is_untouched(&mut self, node: &Node) -> Step<()> {
        self.is_unlocked(node, "place")?;
        let marks = node.bag.held().marks.keys().map(String::as_str);
        let mut marks = ["place"].into_iter().chain(marks);
        if let Some(news) = marks.find_map(|what| self.draft.newer(node, what)) {
            return Err(Stop::News(news));
        }
        self.is_unused(node)
    }

    /// Fails if somebody used `node` since.
    fn is_unused(&self, node: &Node) -> Step<()> {
        let used = node.used.filter(|it| self.draft.is_newer(it.last));
        used.map_or(Ok(()), |it| {
            let news = self.draft.news(&node.id, "acted", it.last, By::hand(it.by));
            Err(Stop::News(news))
        })
    }

    fn put(&mut self, put: &Put) -> Step<()> {
        match put {
            Put::Value {
                node: was,
                what,
                value,
                holds,
                left,
                ..
            } => {
                if let Some(node) = self.finds(was)? {
                    if self.draft.is_done(put) {
                        return Ok(());
                    }
                    self.is_unlocked(node, what)?;
                    self.is_as_left(node, what, *left)?;
                    if what == "asset" {
                        self.shows(node, value.as_ref())?;
                    }
                    if value.is_none() {
                        self.moves_nothing(node, what)?;
                    }
                }
                if !self.said.is_first(self.nth, put) {
                    return Ok(());
                }
                holds.iter().try_for_each(|it| self.names(it))
            }
            Put::Place {
                node: was,
                inside,
                left,
                ..
            } => {
                let node = self.finds(was)?;
                if let Some(node) = node {
                    self.is_unlocked(node, "place")?;
                    self.is_as_left(node, "place", *left)?;
                }
                let is_first = self.said.is_first(self.nth, put);
                let Some(inside) = inside.as_ref().filter(|_| is_first) else {
                    return Ok(());
                };
                let inside = self.finds(inside)?;
                node.zip(inside)
                    .map_or(Ok(()), |(node, inside)| self.is_outside(node, inside))
            }
            Put::Restore { nodes, left } => self.has_room(nodes, left),
            Put::Remove { nodes, left, .. } => self.takes_its_own(nodes, left),
        }
    }

    /// Everything that is said of the parts of the file that `node` shows goes
    /// before another takes its place, and what that says it was made from
    /// with it.
    fn shows(&mut self, node: &Node, next: Option<&Json>) -> Step<()> {
        let assets = &self.draft.doc.assets;
        let next = next.and_then(Json::as_str).and_then(|it| assets.get(it));
        if self.draft.shows(&node.id) == next.map(|it| it.blob) {
            return Ok(());
        }
        let of_it = |what: &&String| what.starts_with("parts.") || *what == "made_from";
        for what in node.bag.held().marks.keys().filter(of_it) {
            self.is_old(node, what)?;
            let is_said = what != "made_from" && node.value(what).is_some();
            if is_said && !self.goes_first(&node.id, what) {
                return Err(Stop::Follows);
            }
        }
        // And of those that were taken out since and that nobody knows of.
        self.is_old(node, "parts")?;
        for (holder, what, ..) in self.draft.holds_on_parts(&node.id) {
            let Some(holder) = self.draft.doc.get(&holder) else {
                continue;
            };
            if let Some(takes) = self.said.takes(holder) {
                self.needs([takes]);
                continue;
            }
            self.is_unlocked(holder, &what)?;
            self.is_old(holder, &what)?;
            if !self.goes_first(&holder.id, &what) {
                return Err(Stop::Follows);
            }
        }
        Ok(())
    }

    /// Every control that moves the parameter `what` of `node` goes, or moves
    /// something else, before that does.
    fn moves_nothing(&mut self, node: &Node, what: &str) -> Step<()> {
        for control in self.draft.controls_of(&node.id, what) {
            let Some(control) = self.draft.doc.get(&control) else {
                continue;
            };
            if let Some(takes) = self.said.takes(control) {
                self.needs([takes]);
            } else if !self.goes_first(&control.id, "moves") {
                self.is_untouched(control)?;
                return Err(Stop::Follows);
            }
        }
        Ok(())
    }

    /// Fails unless what was named is there, or comes back first: the same
    /// node, and of it the same parameter, or the part of the same file.
    fn names(&mut self, grasp: &Grasp) -> Step<()> {
        let there = self.finds(&grasp.node)?;
        let id = &grasp.node.id;
        let what = match &grasp.of {
            None => return Ok(()),
            Some(Of::Param { key, .. }) => format!("params.{key}"),
            Some(Of::Part { .. }) => "asset".to_owned(),
        };
        let blob = |asset: Option<&str>| Some(self.draft.doc.assets.get(asset?)?.blob);
        let first = self.said.writes_from(self.nth, id, &what).first();
        let snapshot = self.said.brings(&grasp.node).map(|(_, it)| &it.held);
        let held = there.map(|it| it.bag.held()).or(snapshot);
        let is_it = match (&grasp.of, first) {
            (Some(Of::Param { made, .. }), Some((_, Put::Value { value, since, .. }))) => {
                value.is_some() && since.as_ref() == Some(made)
            }
            (Some(Of::Param { made, .. }), _) => held.is_some_and(|held| {
                let mark = held.marks.get(&what);
                kinds::value(&held.props, &what).is_some()
                    && mark.is_some_and(|it| it.made == *made)
            }),
            (Some(Of::Part { blob: is, .. }), Some((_, Put::Value { value, .. }))) => {
                blob(value.as_ref().and_then(Json::as_str)) == Some(*is)
            }
            (Some(Of::Part { blob: is, .. }), _) => {
                let asset = held.and_then(|held| held.props.get("asset"));
                blob(asset.and_then(Json::as_str)) == Some(*is)
            }
            (None, _) => true,
        };
        if !is_it {
            return Err(Stop::News(self.draft.stands(id, &what)));
        }
        self.goes_first(id, &what);
        Ok(())
    }

    /// Fails if `inside` is somewhere in `node` and stays there.
    fn is_outside(&mut self, node: &Node, inside: &Node) -> Step<()> {
        let doc = &self.draft.doc;
        let way = [inside].into_iter().chain(doc.above(&inside.id));
        let way: Vec<&Node> = way.take_while(|it| it.id != node.id).collect();
        let is_in = way.last().and_then(|it| it.inside.as_ref()) == Some(&node.id);
        if !is_in {
            return Ok(());
        }
        let moves = way.iter().flat_map(|it| self.said.places_of(&it.id));
        let moves: Vec<usize> = moves.copied().collect();
        if moves.is_empty() {
            return Err(Stop::News(self.draft.is_elsewhere(inside)));
        }
        self.needs(moves);
        Ok(())
    }

    /// Fails unless each of `nodes` may come back: it is gone by the batch, or
    /// by the revision that `left` says of it, nobody has its id, and what it
    /// was in and all it named are there or come back too.
    fn has_room(&mut self, nodes: &[Snapshot], left: &BTreeMap<NodeId, u64>) -> Step<()> {
        let back: BTreeSet<&NodeId> = nodes.iter().map(|it| &it.node.id).collect();
        for snapshot in nodes {
            if let Some(node) = self.draft.doc.get(&snapshot.node.id) {
                let Some(takes) = self.said.takes(node) else {
                    return Err(self.draft.is_other(node, "there"));
                };
                self.needs([takes]);
            } else {
                let Was { id, made } = snapshot.node.clone();
                let left = left.get(&id).unwrap_or(&self.undone);
                if self.draft.doc.went.get(&(id, made)) != Some(left) {
                    return Err(Stop::News(self.draft.is_gone(&snapshot.node.id)));
                }
            }
            let id = &snapshot.node.id;
            let inside = self.said.container_of(snapshot);
            if let Some(inside) = inside.filter(|it| !back.contains(&it.id)) {
                self.finds(inside)?;
            }
            for (what, grasp) in &snapshot.holds {
                if !back.contains(&grasp.node.id) && !self.said.is_between(id, what) {
                    self.names(grasp)?;
                }
            }
        }
        Ok(())
    }

    /// Fails unless `nodes`, which the batch added, go with nothing but what
    /// it added too. Whatever else is in one of them, or holds on to one, goes
    /// from there first, or keeps them all. One that somebody removed since is
    /// in nobody's way.
    fn takes_its_own(&mut self, nodes: &[Was], left: &BTreeMap<NodeId, Digest>) -> Step<()> {
        let doc = &self.draft.doc;
        let there = nodes.iter().filter_map(|it| {
            let node = doc.get(&it.id);
            node.filter(|node| node.made == it.made)
        });
        let there: Vec<&Node> = there.collect();
        if there.is_empty() {
            let first = nodes.first().map(|it| self.draft.is_gone(&it.id));
            return first.map_or(Ok(()), |news| Err(Stop::News(news)));
        }
        let own: BTreeSet<&NodeId> = there.iter().map(|it| &it.id).collect();
        for node in &there {
            self.is_whole(node, left.get(&node.id))?;
        }
        for node in there {
            for inside in doc
                .within(Some(&node.id))
                .filter(|it| !own.contains(&it.id))
            {
                let moves = self.said.places_of(&inside.id);
                if let Some(takes) = self.said.takes(inside) {
                    self.needs([takes]);
                } else if moves.is_empty() {
                    self.is_untouched(inside)?;
                    return Err(Stop::Follows);
                } else {
                    self.needs(moves.iter().copied());
                }
            }
            for holder in doc.holders(&node.id).filter(|it| !own.contains(&it.id)) {
                if let Some(takes) = self.said.takes(holder) {
                    self.needs([takes]);
                    continue;
                }
                for (what, value) in kinds::each(holder.props()) {
                    let holding = kinds::holding(&what, value);
                    let holding = holding.filter(|it| it.node == node.id.as_str());
                    let Some(holding) = holding else {
                        continue;
                    };
                    if self.goes_first(&holder.id, &what) {
                        continue;
                    }
                    match holding.grip {
                        Grip::Firm => self.is_untouched(holder)?,
                        Grip::Loose => {
                            self.is_unlocked(holder, &what)?;
                            if let Some(news) = self.draft.newer(holder, &what) {
                                return Err(Stop::News(news));
                            }
                        }
                    }
                    return Err(Stop::Follows);
                }
            }
        }
        Ok(())
    }
}

impl Draft {
    /// Puts back what `pieces` say, as far as nothing was done there since and
    /// nothing of it needs what stays. What stays is told in `replaced`.
    pub(crate) fn undoes(&mut self, undone: u64, pieces: &[Piece]) -> Result<(), Refusal> {
        let said = Said::of(pieces);
        let asks = |nth: usize| {
            let mut asking = Asking {
                draft: self,
                said: &said,
                undone,
                nth,
                needs: Vec::new(),
            };
            let mut puts = pieces[nth].puts.iter().rev();
            let stays = puts.try_for_each(|put| asking.put(put)).err();
            let needs = asking.needs;
            Asked { needs, stays }
        };
        let mut asked: Vec<Asked> = (0..pieces.len()).map(asks).collect();
        let order = said.order(&asked);
        let mut staying = Staying::of(&said, &asked);
        for round in 0..=ROUNDS {
            #[cfg(test)]
            ROUNDS_TAKEN.set(round + 1);
            if round == ROUNDS {
                staying.keeps(0..pieces.len());
            }
            let stopped = self.goes_back(&said, &order, &staying);
            let keeps = if stopped.is_empty() {
                self.holds_back(&said, &mut staying)
            } else {
                staying.keeps(stopped.iter().map(|(nth, _)| said.whole(*nth)));
                for (nth, stop) in stopped {
                    asked[nth].stays = Some(stop);
                }
                true
            };
            if !keeps {
                break;
            }
            let mut doc = std::mem::take(&mut self.doc);
            doc.back_to(0);
            *self = Self::new(doc, self.by, self.since, std::mem::take(&mut self.sources));
        }
        for (nth, piece) in pieces.iter().enumerate().rev() {
            if staying.stays[said.whole(nth)] {
                match asked[nth].stays.take() {
                    Some(Stop::News(news)) => self.replaced.hears(news),
                    _ => self.stays(piece),
                }
            }
        }
        let doc = &self.doc;
        self.touched.retain(|id| doc.has(id));
        Ok(())
    }

    /// Puts back each piece that does not stay, in `order`. Answers those that
    /// could not be after all, and why: two that somebody put one in the other
    /// since, each by way of a third, are only met on the way.
    fn goes_back(
        &mut self,
        said: &Said<'_>,
        order: &[usize],
        staying: &Staying,
    ) -> Vec<(usize, Stop)> {
        let mut stopped = Vec::new();
        for nth in order.iter().copied() {
            let piece = &said.pieces[nth];
            self.touched.extend(piece.puts.iter().flat_map(Put::of));
            if staying.stays[said.whole(nth)] {
                continue;
            }
            // One thing is asked for all it needs before it is done, and is
            // never to be taken back.
            let is_one = matches!(&piece.puts[..], [Put::Value { .. } | Put::Place { .. }]);
            let mark = (!is_one).then(|| self.doc.mark());
            let done = if is_one {
                piece.puts.iter().try_for_each(|put| {
                    self.rests(said, nth, put)?;
                    self.does(said, nth, put)
                })
            } else {
                let mut puts = piece.puts.iter().rev();
                let done = puts.try_for_each(|put| self.does(said, nth, put));
                // What one of them names another may only have put back.
                let mut puts = piece.puts.iter();
                done.and_then(|()| puts.try_for_each(|put| self.rests(said, nth, put)))
            };
            let Err(stop) = done else {
                self.seals();
                continue;
            };
            if let Some(mark) = mark {
                self.doc.back_to(mark);
            }
            self.unseals();
            stopped.push((nth, stop));
        }
        stopped
    }

    /// Tells that `piece` stays as it is, by whoever wrote that last. Of what
    /// is one inside the other, the outermost is told.
    fn stays(&mut self, piece: &Piece) {
        let mut news = Vec::new();
        for put in &piece.puts {
            match put {
                Put::Value { node, what, .. } => news.push(self.stands(&node.id, what)),
                Put::Place { node, .. } => news.push(self.stands(&node.id, "place")),
                Put::Restore { nodes, .. } => {
                    news.extend(nodes.iter().map(|it| self.is_gone(&it.node.id)));
                }
                Put::Remove { nodes, .. } => {
                    let all: BTreeSet<&NodeId> = nodes.iter().map(|it| &it.id).collect();
                    let there = nodes.iter().filter_map(|it| self.doc.get(&it.id));
                    let is_in = |it: &&Node| it.inside.as_ref().is_some_and(|it| all.contains(it));
                    let there = there.filter(|it| !is_in(it));
                    news.extend(there.map(|it| self.stands(&it.id, "place")));
                }
            }
        }
        self.replaced.extend(news);
    }

    /// `what` of the node `id` as somebody wrote it last.
    fn stands(&self, id: &NodeId, what: &str) -> News {
        let node = self.doc.get(id);
        let mark = node.and_then(|node| node.mark(what)).copied();
        let (at, by) = mark.map_or((0, self.by), |it| (it.at, it.by));
        self.news(id, what, at, by)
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
        at.is_some_and(|at| {
            let is_out = at.value(what).is_none() && at.mark(what).is_none();
            is_out && self.newer(at, what).is_none()
        })
    }

    /// The node that is the one `was`, or why it is not there.
    fn still(&self, was: &Was) -> Step<&Node> {
        match self.doc.get(&was.id) {
            Some(node) if node.made == was.made => Ok(node),
            Some(node) => Err(self.is_other(node, "there")),
            None => Err(Stop::News(self.is_gone(&was.id))),
        }
    }

    /// Fails unless everything that `put` names is there, and is what it is
    /// taken for.
    fn rests(&self, said: &Said<'_>, nth: usize, put: &Put) -> Step<()> {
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
        if !said.is_first(nth, put) {
            return Ok(());
        }
        holds
            .iter()
            .try_for_each(|it| self.still(&it.node).map(drop))?;
        let kind = self.still(node)?.kind;
        self.names((&node.id, kind), what, value)
    }

    fn does(&mut self, said: &Said<'_>, nth: usize, put: &Put) -> Step<()> {
        let is_first = said.is_first(nth, put);
        match put {
            Put::Value {
                node,
                what,
                value,
                since,
                wrote,
                place,
                stands,
                ..
            } => {
                self.still(node)?;
                if self.is_done(put) {
                    return Ok(());
                }
                if what == "fills" {
                    self.stood.remove(&node.id);
                    self.stood.extend(stands.map(|it| (node.id.clone(), it)));
                }
                let names = |it: &Json| kinds::holding(what, it).is_some();
                let is_let_go = !is_first && value.as_ref().is_some_and(names);
                let value = if is_let_go {
                    value.as_ref().and_then(|it| kinds::let_go(what, it))
                } else {
                    value.clone()
                };
                // So an undo is undone alike.
                self.records(&node.id, what);
                let mark = self.mark_back(*since, *wrote);
                self.writes(&node.id, what, value, mark, *place);
                Ok(())
            }
            Put::Place {
                node,
                inside,
                order,
                wrote,
                ..
            } => {
                self.still(node)?;
                let inside = inside.as_ref().filter(|_| is_first);
                if let Some(inside) = inside {
                    let inside = self.still(inside)?;
                    let mut above = self.doc.above(&inside.id);
                    if inside.id == node.id || above.any(|it| it.id == node.id) {
                        return Err(Stop::News(self.is_elsewhere(inside)));
                    }
                }
                let inside = inside.map(|it| it.id.clone());
                let mark = self.mark_back(None, *wrote);
                self.moves(&node.id, inside, *order, mark);
                Ok(())
            }
            Put::Restore { nodes, .. } => self.restores(said, nodes),
            Put::Remove { nodes, .. } => self.removes_own(said, nodes),
        }
    }

    /// Takes `nodes` out, which the batch added, and whatever else it added
    /// that is nothing without them. Fails if anything else is in them or
    /// holds on to them.
    fn removes_own(&mut self, said: &Said<'_>, nodes: &[Was]) -> Step<()> {
        let there = nodes.iter().filter(|it| self.still(it).is_ok());
        let there: Vec<NodeId> = there.map(|it| it.id.clone()).collect();
        let (goes, cleared) = self.follows(&there);
        let is_own = |id: &NodeId| self.doc.get(id).is_some_and(|it| said.takes(it).is_some());
        let mut all = goes.iter().chain(cleared.iter().map(|(id, _)| id));
        if !all.all(is_own) {
            return Err(Stop::Follows);
        }
        let went = goes.iter().map(|id| (id.clone(), said.went(id)));
        self.again.extend(went);
        self.goes(goes, cleared);
        Ok(())
    }

    fn restores(&mut self, said: &Said<'_>, nodes: &[Snapshot]) -> Step<()> {
        let back: BTreeSet<&NodeId> = nodes.iter().map(|it| &it.node.id).collect();
        for snapshot in nodes {
            if let Some(node) = self.doc.get(&snapshot.node.id) {
                return Err(self.is_other(node, "there"));
            }
            let inside = said.container_of(snapshot);
            if let Some(inside) = inside.filter(|it| !back.contains(&it.id)) {
                self.still(inside)?;
            }
        }
        for snapshot in nodes {
            let mut held = snapshot.held.clone();
            // It is there again since now, and so is whatever it is tied to by
            // what it holds. The rest of that is as old as it was.
            let ties = kinds::each(&snapshot.held.props);
            let ties = ties.filter(|(what, value)| kinds::holding(what, value).is_some());
            for what in ties.map(|(what, _)| what).chain(["place".to_owned()]) {
                if let Some(mark) = held.marks.get_mut(&what) {
                    let made = Some(mark.made);
                    *mark = Mark {
                        shaped: mark.shaped,
                        ..self.mark_back(made, Some(mark.wrote()))
                    };
                }
            }
            let node = Node {
                id: snapshot.node.id.clone(),
                kind: snapshot.kind,
                inside: said.container_of(snapshot).map(|it| it.id.clone()),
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
            for (what, _) in &snapshot.holds {
                if said.is_between(&node.id, what) {
                    let value = node.value(what).and_then(|it| kinds::let_go(what, it));
                    let mark = node.mark(what).copied();
                    node.writes(
                        what,
                        value,
                        mark.unwrap_or_else(|| self.mark_since(None)),
                        None,
                    );
                }
            }
            node.sources.absorb(&self.sources);
            if let Some(stands) = snapshot.stands {
                self.stood.insert(node.id.clone(), stands);
            }
            self.restored.insert(node.id.clone());
            self.doc.put(node);
        }
        for snapshot in nodes {
            let node = self.still(&snapshot.node)?;
            for (what, value) in kinds::each(node.props()) {
                self.names((&node.id, node.kind), &what, value)?;
            }
        }
        let nodes = nodes.iter().map(|it| it.node.clone()).collect();
        self.records_alone(Put::Remove {
            nodes,
            wrote: BTreeMap::new(),
            left: BTreeMap::new(),
        });
        Ok(())
    }

    /// Holds what went back to the canvas's rules, and has as few stay besides
    /// as it takes. Answers whether any does, which leaves what is there fit
    /// for nothing but to be begun anew.
    ///
    /// What stays is put back here to what it was before the undo, and only
    /// what that changes is asked again: each piece is gone through once.
    fn holds_back(&mut self, said: &Said<'_>, staying: &mut Staying) -> bool {
        let mut wrong = self.wrongs(&self.touched);
        if wrong.is_empty() {
            self.is_held = true;
            return false;
        }
        let before = self.doc.before().into_iter();
        let before = before.map(|(id, was)| (id.clone(), was.cloned()));
        let before: BTreeMap<NodeId, Option<Node>> = before.collect();
        let (mut tries, mut keeps) = (TRIES, false);
        while !wrong.is_empty() {
            let blame = Blame {
                draft: self,
                said,
                staying,
                before: &before,
            };
            let mut stays = Vec::new();
            for it in &wrong {
                stays.extend(blame.of(it, &mut tries));
            }
            let stays = staying.keeps(stays.into_iter().map(|nth| said.whole(nth)));
            // What no piece is to blame for, `Draft::done` tells.
            if stays.is_empty() {
                break;
            }
            keeps = true;
            let changed = self.unwinds(said, &stays, &before);
            wrong = self.wrongs(&changed);
        }
        keeps
    }

    /// All that does not hold to the canvas's rules of `asked` and of whatever
    /// names one of them.
    fn wrongs(&self, asked: &BTreeSet<NodeId>) -> Vec<Wrong> {
        let mut wrong = Vec::new();
        for id in asked {
            let in_scene = self.doc.is_in_scene(id);
            let node = self.doc.get(id);
            if node.is_some_and(|node| needs::hold(node, in_scene).is_err()) {
                wrong.push(Wrong::Node(id.clone(), in_scene));
            }
        }
        let parts = self.without_parts(asked).into_iter();
        wrong.extend(parts.map(|(id, what)| Wrong::Part(id, what)));
        let rings = layout::rings(&self.doc, asked).into_iter();
        wrong.extend(rings.map(Wrong::Ring));
        let misnamed = needs::misnamed(&self.doc, asked, &self.restored);
        wrong.extend(misnamed.into_iter().map(Wrong::Named));
        wrong
    }

    /// Has all that the pieces of `wholes` put back be as it was `before` the
    /// undo, and answers which nodes that is about.
    fn unwinds(
        &mut self,
        said: &Said<'_>,
        wholes: &[usize],
        before: &BTreeMap<NodeId, Option<Node>>,
    ) -> BTreeSet<NodeId> {
        let wholes: BTreeSet<usize> = wholes.iter().copied().collect();
        let mut changed = BTreeSet::new();
        for (nth, piece) in said.pieces.iter().enumerate() {
            if !wholes.contains(&said.whole(nth)) {
                continue;
            }
            for put in &piece.puts {
                changed.extend(put.of());
                match put {
                    Put::Value { node, what, .. } => {
                        if let Some(Some(was)) = before.get(&node.id) {
                            let mark = was.mark(what).copied();
                            let mark = mark.unwrap_or_else(|| self.mark_since(None));
                            let value = was.value(what).cloned();
                            self.doc
                                .writes(&node.id, what, value, mark, was.place_of(what));
                        }
                    }
                    Put::Place { node, .. } => {
                        if let Some(Some(was)) = before.get(&node.id) {
                            self.doc.moves(&node.id, was.inside.clone(), was.order);
                        }
                    }
                    Put::Restore { nodes, .. } => {
                        nodes.iter().for_each(|it| self.doc.take(&it.node.id));
                    }
                    Put::Remove { nodes, .. } => {
                        for it in nodes.iter().filter_map(|it| before.get(&it.id)?.as_ref()) {
                            self.doc.put(it.clone());
                        }
                    }
                }
            }
        }
        changed
    }
}

/// Something that is wrong with a canvas that pieces were put back on.
enum Wrong {
    /// A node does not hold together, which is in a scene or is not.
    Node(NodeId, bool),
    /// A model is said to have a part or a movement that its file has not.
    Part(NodeId, String),
    /// Each of these is placed by the next.
    Ring(BTreeSet<NodeId>),
    Named(needs::Misnamed),
}

/// Which of the pieces that went back what is wrong is for.
struct Blame<'w> {
    draft: &'w Draft,
    said: &'w Said<'w>,
    staying: &'w Staying,
    before: &'w BTreeMap<NodeId, Option<Node>>,
}

impl Blame<'_> {
    fn of(&self, wrong: &Wrong, tries: &mut usize) -> Vec<usize> {
        match wrong {
            Wrong::Node(id, in_scene) => self.holds_not(id, *in_scene, tries),
            Wrong::Part(id, what) => self.shows_not(id, what),
            Wrong::Ring(ring) => self.closes(ring),
            Wrong::Named(wrong) => self.names_not(wrong),
        }
    }

    /// Those of `pieces` that went back.
    fn back(&self, pieces: impl IntoIterator<Item = usize>) -> Vec<usize> {
        let pieces = pieces.into_iter();
        let went = |nth: &usize| !self.staying.stays[self.said.whole(*nth)];
        pieces.filter(went).collect()
    }

    /// Those that write the property `what` of `id`.
    fn writes(&self, id: &NodeId, what: &str) -> Vec<usize> {
        let writes = self.said.writes_from(0, id, what).iter();
        self.back(writes.map(|(nth, _)| *nth))
    }

    /// The file the model `id` shows has no `what`. What says it stays, where
    /// that went back, and the file does otherwise.
    fn shows_not(&self, id: &NodeId, what: &str) -> Vec<usize> {
        let says = self.writes(id, what);
        if says.is_empty() {
            return self.writes(id, "asset");
        }
        says
    }

    fn restores(&self, id: &NodeId) -> Vec<usize> {
        let restores = self.said.restores.get(id);
        self.back(restores.map(|(nth, _)| *nth))
    }

    fn was(&self, id: &NodeId) -> Option<&Node> {
        self.before.get(id)?.as_ref()
    }

    /// The node `id` does not hold with all that went back. Each piece that
    /// holds with those before it goes back all the same.
    fn holds_not(&self, id: &NodeId, in_scene: bool, tries: &mut usize) -> Vec<usize> {
        let restores = self.restores(id);
        let Some(mut held) = self.was(id).cloned().filter(|_| restores.is_empty()) else {
            return restores;
        };
        let mut stays = Vec::new();
        for whole in self.said.writes_any(id) {
            let whole = self.back(whole);
            if *tries == 0 {
                stays.extend(whole);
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
                stays.extend(whole);
            }
        }
        stays
    }

    /// Each node of `ring` is placed by the next. Without the piece that
    /// closed it, which was the last of its pieces to go back, it is open.
    fn closes(&self, ring: &BTreeSet<NodeId>) -> Vec<usize> {
        let mut closes = Vec::new();
        for id in ring {
            closes.extend(self.restores(id));
            let now = self.draft.doc.get(id);
            for what in ["align_to", "from", "to"] {
                let was = self.was(id).and_then(|it| it.value(what));
                if was != now.and_then(|it| it.value(what)) {
                    closes.extend(self.writes(id, what));
                }
            }
            closes.extend(self.moved(id));
        }
        closes.into_iter().min().into_iter().collect()
    }

    /// Every piece that has the node `id` in another container than it was.
    fn moved(&self, id: &NodeId) -> Vec<usize> {
        let now = self.draft.doc.get(id).map(|it| &it.inside);
        if self.was(id).map(|it| &it.inside) == now {
            return Vec::new();
        }
        self.back(self.said.places_of(id).iter().copied())
    }

    /// `wrong` names what is not there, or what is somewhere else. What says
    /// it stays, where that went back. What it names does otherwise.
    fn names_not(&self, wrong: &needs::Misnamed) -> Vec<usize> {
        let mut says = self.writes(&wrong.node, &wrong.what);
        says.extend(self.restores(&wrong.node));
        let Some(held) = wrong.held.as_ref().filter(|_| says.is_empty()) else {
            return says;
        };
        let doc = &self.draft.doc;
        if wrong.why == no::NAMES_NOTHING {
            let value = doc.get(&wrong.node).and_then(|it| it.value(&wrong.what));
            let holding = value.and_then(|it| kinds::holding(&wrong.what, it));
            let param = holding.and_then(|it| it.param);
            let what = param.map_or_else(|| "asset".to_owned(), |key| format!("params.{key}"));
            return self.writes(held, &what);
        }
        let ends = [&wrong.node, held].into_iter();
        let ways = ends.flat_map(|id| doc.above(id).map(|it| &it.id).chain([id]));
        let moved = ways.flat_map(|id| {
            let mut moved = self.moved(id);
            moved.extend(self.restores(id));
            moved
        });
        let moved: BTreeSet<usize> = moved.collect();
        let is_enough = |nth: &&usize| self.agrees_without(**nth, wrong, held);
        let one = moved.iter().find(is_enough).copied();
        one.map_or_else(|| moved.into_iter().collect(), |nth| vec![nth])
    }

    /// Whether `wrong` is right once `nth` and all that is one with it stays:
    /// whether it and what it names are in one scene then.
    fn agrees_without(&self, nth: usize, wrong: &needs::Misnamed, held: &NodeId) -> bool {
        let whole = self.said.whole(nth);
        let stays = |id: &NodeId| {
            let mut places = self.said.places_of(id).iter();
            places.any(|nth| self.said.whole(*nth) == whole)
        };
        let scene_of = |id: &NodeId| {
            let mut at = self.draft.doc.get(id);
            for _ in 0..=bounds::MAX_NODES {
                let node = at?;
                if node.kind == OutlinedKind::Scene {
                    return Some(&node.id);
                }
                let was = self.was(&node.id).filter(|_| stays(&node.id));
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
