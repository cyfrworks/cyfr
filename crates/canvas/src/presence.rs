// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `canvas.presence` and `canvas.tell`: who has a canvas open, and where on
//! it they are. All of it is in memory, nothing of it is kept or written
//! down, and it is gone when the home stops.
//!
//! A screen is a subscription: opening one makes it, and its end, whichever
//! way it comes, takes it away. Who is on an item is who was admitted, and
//! where they are is checked: it holds numbers and the ids of nodes there
//! are, and nothing anyone could read.

use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::pin::pin;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::task::Poll;
use std::time::Duration;

use arca::{ScopedRead, StoreError, Value};
use prima::canvas::NodeId;
use prima::task::BoxFuture;
use prima::{Class, PersonId, Reason, Refusal, Seq, ThreadRef};
use sanctum::{Admitted, CameBy, Event, Grant, Items, Source};
use tokio::sync::watch;
use tokio::time::{Instant, sleep_until};

use crate::Parts;
use crate::changes::can_be_read;
use crate::open::{NOT_FOUND, look};
use crate::ops::canvas::{Present, PresentHereItem, Where, WhereCursor, WhereView};
use crate::ops::{CanvasPresence, CanvasTell, CanvasTellAnswer};
use crate::scene::view;
use crate::tables::{HAS_NODE, There};

/// The most bytes of one message, and of one item with what is around it.
const MESSAGE: usize = 8 * 1024;
const ITEM: usize = 65_536;
/// The most screens of one item, as its schema has it.
const HERE: usize = 64;
const OF_ONE_PERSON: usize = 8;
const OF_ONE_CANVAS: usize = 64;
/// How often one screen is heard, how often a home hears anyone, and how
/// often a reader is told, in a second.
const HEARD: u32 = 20;
const HEARD_BY_ALL: u32 = 1_000;
const TOLD: u32 = 10;
/// How long a screen that says nothing is there.
const SILENT: Duration = Duration::from_secs(15);
const SECOND: Duration = Duration::from_secs(1);

const TOO_LONG: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("place_too_long"),
    "A screen's position can have at most 8 KiB.",
);
const TOO_MANY: Refusal = Refusal::new(
    Class::RateLimited,
    Reason::new("too_many_screens"),
    "You can have at most 8 screens on a canvas, and a canvas at most 64.",
);

/// How many of something there were in the second that goes on.
#[derive(Default)]
struct Pace {
    since: Option<Instant>,
    count: u32,
}

impl Pace {
    /// Whether one more is within `most` of a second, and counts it.
    fn takes(&mut self, most: u32, now: Instant) -> bool {
        if self.since.is_none_or(|since| now - since >= SECOND) {
            (self.since, self.count) = (Some(now), 0);
        }
        self.count += 1;
        self.count <= most
    }
}

struct Screen {
    person: PersonId,
    came_by: Option<CameBy>,
    now: Where,
    heard_at: Instant,
    pace: Pace,
    /// Rises with everything it says, among all screens.
    change: u64,
}

impl Screen {
    fn is_there(&self, now: Instant) -> bool {
        now - self.heard_at < SILENT
    }
}

#[derive(Default)]
struct Held {
    canvases: BTreeMap<String, BTreeMap<u64, Screen>>,
    /// The number the next screen has, and the next change.
    screens: u64,
    changes: u64,
    pace: Pace,
}

/// Every screen that has a canvas open.
pub(crate) struct Presence {
    held: Mutex<Held>,
    /// Rises with every change of any of them.
    changed: watch::Sender<u64>,
}

impl Default for Presence {
    fn default() -> Self {
        Self {
            held: Mutex::default(),
            changed: watch::Sender::new(0),
        }
    }
}

impl Presence {
    fn held(&self) -> MutexGuard<'_, Held> {
        self.held.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn rises(&self) {
        self.changed.send_modify(|at| *at = at.wrapping_add(1));
    }

    /// Makes a screen of `person`'s on `thread`, which is there until what
    /// this answers is dropped.
    fn enter(
        self: &Arc<Self>,
        thread: &str,
        person: PersonId,
        came_by: Option<CameBy>,
    ) -> Result<Entered, Refusal> {
        let mut held = self.held();
        let there = held.canvases.get(thread);
        let count = there.map_or(0, BTreeMap::len);
        let own = there.into_iter().flat_map(BTreeMap::values);
        let own = own.filter(|it| it.person == person).count();
        if own >= OF_ONE_PERSON || count >= OF_ONE_CANVAS {
            return Err(TOO_MANY);
        }
        held.screens += 1;
        held.changes += 1;
        let (id, change) = (held.screens, held.changes);
        let screen = Screen {
            person,
            came_by,
            now: Where {
                cursor: None,
                drags: None,
                moves: None,
                picked: None,
                view: None,
            },
            heard_at: Instant::now(),
            pace: Pace::default(),
            change,
        };
        let screens = held.canvases.entry(thread.to_owned()).or_default();
        screens.insert(id, screen);
        drop(held);
        self.rises();
        Ok(Entered {
            presence: self.clone(),
            thread: thread.to_owned(),
            screen: id,
        })
    }

    /// Whether `screen` of `thread` is one that `person` holds by `came_by`.
    fn is_of(&self, thread: &str, screen: u64, person: PersonId, came_by: &CameBy) -> bool {
        let held = self.held();
        let screen = held.canvases.get(thread).and_then(|it| it.get(&screen));
        screen.is_some_and(|it| it.person == person && it.came_by.as_ref() == Some(came_by))
    }

    /// Has `screen` be at `now`. What comes faster than it is heard is
    /// dropped: the next says all of it.
    fn hears(&self, thread: &str, screen: u64, now: Where) {
        let mut guard = self.held();
        let (held, at) = (&mut *guard, Instant::now());
        let screens = held.canvases.get_mut(thread);
        let Some(screen) = screens.and_then(|it| it.get_mut(&screen)) else {
            return;
        };
        // One that says more than it is heard takes nothing of what the home
        // hears of the others.
        if !screen.pace.takes(HEARD, at) || !held.pace.takes(HEARD_BY_ALL, at) {
            return;
        }
        held.changes += 1;
        (screen.now, screen.heard_at, screen.change) = (now, at, held.changes);
        drop(guard);
        self.rises();
    }
}

/// One screen, for as long as its subscription goes on.
struct Entered {
    presence: Arc<Presence>,
    thread: String,
    screen: u64,
}

impl Drop for Entered {
    fn drop(&mut self) {
        let mut held = self.presence.held();
        if let Some(screens) = held.canvases.get_mut(&self.thread) {
            screens.remove(&self.screen);
            if screens.is_empty() {
                held.canvases.remove(&self.thread);
            }
        }
        drop(held);
        self.presence.rises();
    }
}

/// What one reader was told, and is to be told next.
struct Telling {
    entered: Entered,
    /// Everyone it was told of, each by the change that was told last.
    told: BTreeMap<u64, u64>,
    /// Who was there as it opened, until the last of them is told.
    begins: Option<VecDeque<(u64, u64, PresentHereItem)>>,
    is_first: bool,
}

/// One reader, for as long as it may read.
struct Reading {
    telling: Telling,
    grant: Grant<CanvasPresence>,
    changed: watch::Receiver<u64>,
    told_at: Option<Instant>,
    seq: Seq,
}

/// What a reader does next.
enum Next {
    Tells(Present),
    /// Nothing is another, until something changes or, at this time, a screen
    /// has been silent for too long.
    Waits(Option<Instant>),
}

impl Telling {
    /// What the screen `entered` is told, from who is there now on.
    fn of(entered: Entered) -> Self {
        let begins = {
            let (held, now) = (entered.presence.held(), Instant::now());
            let there = held.canvases.get(&entered.thread).into_iter().flatten();
            let there = there.filter(|(id, it)| **id != entered.screen && it.is_there(now));
            there
                .map(|(id, it)| (*id, it.change, item_of(*id, it)))
                .collect()
        };
        Self {
            entered,
            told: BTreeMap::new(),
            begins: Some(begins),
            is_first: true,
        }
    }

    fn item(&self, here: Vec<PresentHereItem>, left: Vec<u64>) -> Present {
        Present {
            done: None,
            here,
            left,
            you: self.is_first.then_some(self.entered.screen),
        }
    }

    /// Everyone there as it opened, as many to an item as it holds.
    fn begins(&mut self) -> Option<Present> {
        let mut begins = self.begins.take()?;
        let (mut here, mut bytes) = (Vec::new(), 256);
        while let Some((_, _, item)) = begins.front() {
            let long = view::bytes(item) + 1;
            if here.len() == HERE || bytes + long > ITEM {
                break;
            }
            bytes += long;
            if let Some((screen, change, item)) = begins.pop_front() {
                self.told.insert(screen, change);
                here.push(item);
            }
        }
        let mut item = self.item(here, Vec::new());
        if begins.is_empty() {
            item.done = Some(true);
        } else {
            self.begins = Some(begins);
        }
        Some(item)
    }

    /// The newest of whoever moved, and whoever left. What does not fit goes
    /// first in the next.
    fn moves(&mut self) -> Next {
        let now = Instant::now();
        let held = self.entered.presence.held();
        let screens = held.canvases.get(&self.entered.thread);
        let there: BTreeMap<u64, &Screen> = screens
            .into_iter()
            .flatten()
            .filter(|(id, it)| **id != self.entered.screen && it.is_there(now))
            .map(|(id, it)| (*id, it))
            .collect();
        let left: BTreeSet<u64> = self.told.keys().copied().collect();
        let left = left.into_iter().filter(|it| !there.contains_key(it));
        let left: Vec<u64> = left.take(HERE).collect();
        let mut moved: Vec<(u64, &Screen)> = there
            .iter()
            .filter(|(id, it)| self.told.get(id) != Some(&it.change))
            .map(|(id, it)| (*id, *it))
            .collect();
        // Whoever has waited longest to be told of goes first.
        moved.sort_unstable_by_key(|(id, _)| (self.told.get(id).copied().unwrap_or(0), *id));
        let mut bytes = 256 + left.len() * 20;
        let mut here = Vec::new();
        let mut changes = Vec::new();
        for (id, screen) in moved {
            let item = item_of(id, screen);
            let long = view::bytes(&item) + 1;
            if here.len() == HERE || bytes + long > ITEM {
                break;
            }
            bytes += long;
            changes.push((id, screen.change));
            here.push(item);
        }
        if here.is_empty() && left.is_empty() {
            let silent = there.values().map(|it| it.heard_at + SILENT).min();
            return Next::Waits(silent);
        }
        drop(held);
        for screen in &left {
            self.told.remove(screen);
        }
        self.told.extend(changes);
        Next::Tells(self.item(here, left))
    }
}

fn item_of(id: u64, screen: &Screen) -> PresentHereItem {
    PresentHereItem {
        now: screen.now.clone(),
        person: screen.person,
        screen: id,
    }
}

impl Items<Event<Present>> for Reading {
    fn next(&mut self) -> BoxFuture<'_, Option<Event<Present>>> {
        Box::pin(async move {
            let item = loop {
                if self.grant.revoked().is_cancelled() {
                    return None;
                }
                if let Some(item) = self.telling.begins() {
                    break item;
                }
                // Each is told at most so often, whatever happens meanwhile.
                if let Some(told_at) = self.told_at {
                    self.waits(Some(told_at + SECOND / TOLD), false).await?;
                }
                self.changed.borrow_and_update();
                match self.telling.moves() {
                    Next::Tells(item) => {
                        self.told_at = Some(Instant::now());
                        break item;
                    }
                    Next::Waits(until) => self.waits(until, true).await?,
                }
            };
            self.telling.is_first = false;
            self.seq = Seq(self.seq.0 + 1);
            Some(Event {
                seq: self.seq,
                data: item,
            })
        })
    }
}

impl Reading {
    /// Waits until `until`, or for a change where `for_change`. None once the
    /// right to read has ended.
    async fn waits(&mut self, until: Option<Instant>, for_change: bool) -> Option<()> {
        let mut ends = pin!(self.grant.revoked().cancelled());
        let mut rises = pin!(self.changed.changed());
        let mut time = pin!(async {
            match until {
                Some(until) => sleep_until(until).await,
                None => std::future::pending().await,
            }
        });
        std::future::poll_fn(|cx| {
            if ends.as_mut().poll(cx).is_ready() {
                return Poll::Ready(None);
            }
            if for_change && rises.as_mut().poll(cx).is_ready() {
                return Poll::Ready(Some(()));
            }
            time.as_mut().poll(cx).map(Some)
        })
        .await
    }
}

/// Makes a screen, and reads who else is there.
pub(crate) async fn open(
    parts: &Arc<Parts>,
    grant: Grant<CanvasPresence>,
) -> Result<Source<Event<Present>>, Refusal> {
    let grant = Arc::new(grant);
    let thread = grant.subject().thread;
    {
        let (grant, threads) = (grant.clone(), parts.threads.clone());
        let read = parts.store().read(move |tx| {
            let rows = grant.read(tx)?;
            can_be_read(&rows, &*threads, thread)
        });
        read.await?;
    }
    let grant = Arc::try_unwrap(grant).map_err(|_| NOT_FOUND)?;
    let changed = parts.presence.changed.subscribe();
    let id = thread.to_string();
    let entered = parts.presence.enter(&id, grant.person(), grant.came_by())?;
    Ok(Source::new(Reading {
        telling: Telling::of(entered),
        grant,
        changed,
        told_at: None,
        seq: Seq(0),
    }))
}

/// Has one screen of the caller's own say where it is. Their session and
/// their seat are read afresh for each.
pub(crate) async fn tell(
    parts: &Arc<Parts>,
    call: Admitted<CanvasTell>,
) -> Result<CanvasTellAnswer, Refusal> {
    if view::bytes(&call.args().now) > MESSAGE {
        return Err(TOO_LONG);
    }
    let came_by = call.came_by().ok_or(NOT_FOUND)?;
    let (person, screen) = (call.person(), call.args().screen);
    let thread = call.args().thread.to_string();
    let threads = parts.threads.clone();
    let checked = parts.store().read(move |tx| {
        let thread = call.args().thread;
        let rows = look(&call, tx, &*threads, thread)?;
        Ok::<_, Refusal>(there(&rows, thread, &call.args().now)?)
    });
    let now = checked.await?;
    if !parts.presence.is_of(&thread, screen, person, &came_by) {
        return Err(NOT_FOUND);
    }
    parts.presence.hears(&thread, screen, now);
    Ok(CanvasTellAnswer::Told {})
}

/// `said` without whatever it says of a node that is not on the canvas.
fn there(rows: &impl ScopedRead, thread: ThreadRef, said: &Where) -> Result<Where, StoreError> {
    let thread = thread.to_string();
    let is_there = |node: &str| -> Result<bool, StoreError> {
        let Ok(id) = NodeId::parse(node) else {
            return Ok(false);
        };
        let of = [
            ("thread", Value::Text(&thread)),
            ("node", Value::Text(id.as_str())),
        ];
        Ok(rows.one::<_, There>(HAS_NODE, of)?.is_some())
    };
    let mut now = said.clone();
    if let Some(WhereCursor::Scene(at)) = &now.cursor
        && !is_there(&at.scene)?
    {
        now.cursor = None;
    }
    if let Some(WhereView::Scene(at)) = &now.view
        && !is_there(&at.scene)?
    {
        now.view = None;
    }
    if let Some(picked) = now.picked.take() {
        let mut kept = Vec::new();
        for node in picked {
            if is_there(&node)? {
                kept.push(node);
            }
        }
        now.picked = (!kept.is_empty()).then_some(kept);
    }
    if let Some(drags) = now.drags.take() {
        let mut kept = Vec::new();
        for drag in drags {
            if is_there(&drag.node)? {
                kept.push(drag);
            }
        }
        now.drags = (!kept.is_empty()).then_some(kept);
    }
    if let Some(moves) = &now.moves
        && !is_there(&moves.node)?
    {
        now.moves = None;
    }
    Ok(now)
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;

    #[test]
    fn a_canvas_has_so_many_screens_and_each_person_so_many_of_them() {
        let presence = Arc::new(Presence::default());
        let person = |nth: u8| PersonId::mint(1, [nth; 10]);
        let enter = |thread: &str, nth: u8| presence.enter(thread, person(nth), None);
        let mut there = Vec::new();
        for nth in 0..64 {
            there.push(enter("one", nth / 8).map_err(|why| why.reason).unwrap());
        }
        for nth in [0, 8] {
            assert_eq!(enter("one", nth).err(), Some(TOO_MANY));
        }
        // Each has a number of its own, on whichever canvas it is.
        there.push(enter("two", 0).map_err(|why| why.reason).unwrap());
        let numbers: BTreeSet<u64> = there.iter().map(|it| it.screen).collect();
        assert_eq!(numbers.len(), 65);
        // One that leaves makes room for whoever has some left.
        drop(there.remove(0));
        assert_eq!(enter("one", 1).err(), Some(TOO_MANY));
        assert!(enter("one", 8).is_ok());
        drop(there);
        assert!(presence.held().canvases.is_empty());
    }

    /// A screen that says far more than it is heard is heard no more for that,
    /// and every other is heard as if it said nothing: the home hears so much
    /// a second of all of them, and what it does not hear is not of that.
    #[test]
    fn one_screen_that_floods_the_home_silences_no_other() {
        let presence = Arc::new(Presence::default());
        let person = |nth: u8| PersonId::mint(1, [nth; 10]);
        let floods = presence.enter("one", person(1), None).ok().unwrap();
        let other = presence.enter("two", person(2), None).ok().unwrap();
        let picks = |nth: usize| Where {
            picked: Some(vec![format!("n{nth}")]),
            cursor: None,
            drags: None,
            moves: None,
            view: None,
        };
        let is_at = |of: &Entered| {
            let held = presence.held();
            held.canvases[&of.thread][&of.screen].now.picked.clone()
        };
        let began = Instant::now();
        for nth in 0..5_000 {
            presence.hears("one", floods.screen, picks(nth));
        }
        presence.hears("two", other.screen, picks(1));
        assert_eq!(is_at(&other), picks(1).picked);
        // Where this took longer, everybody is heard anew.
        if began.elapsed() < SECOND {
            let last = is_at(&floods).unwrap();
            assert_eq!(last, [format!("n{}", HEARD - 1)]);
            assert_eq!(presence.held().pace.count, HEARD + 1);
        }
    }

    /// The longest thing the catalog lets a screen say of where it is.
    fn at_most() -> Where {
        let node = |nth: usize| format!("{nth:-<64}");
        let far = -9_999_999_999_i64;
        let at = json!({ "x": far, "y": far, "z": far });
        let turn = json!({ "x": -359_999, "y": -359_999, "z": -359_999 });
        let rect = json!({ "x": -999_999, "y": -999_999, "w": 19_999, "h": 19_999 });
        let pose = json!({ "at": at, "turn": turn, "scale": 999_999 });
        let drags = (0..16).map(|nth| json!({ "node": node(nth), "pose": pose, "rect": rect }));
        let now = json!({
            "cursor": { "scene": { "scene": node(0), "point": at } },
            "picked": (0..32).map(node).collect::<Vec<_>>(),
            "view": { "scene": { "scene": node(0), "eye": at, "looks_at": at } },
            "moves": { "node": node(0), "value": -9_007_199_254_740_991_i64 },
            "drags": drags.collect::<Vec<_>>(),
        });
        prima::op::read(&now.to_string()).unwrap()
    }

    /// As many screens as there are, each with as much to say as it may, all
    /// at once: as a reader begins, as everyone moves, and as half of them
    /// leave while the others move. Whoever reads is told all of it, and no
    /// item is more than its bytes.
    #[test]
    fn no_item_is_longer_than_it_may_be_whoever_is_there() {
        let presence = Arc::new(Presence::default());
        // The numbers of screens are as long as numbers get.
        presence.held().screens = u64::MAX - 1_000;
        let person = |nth: usize| PersonId::mint(1, [nth as u8; 10]);
        let enter = |nth: usize| presence.enter("one", person(nth / 8), None);
        let enter = |nth: usize| enter(nth).map_err(|why| why.reason).unwrap();
        let mut others: Vec<Entered> = (0..63).map(enter).collect();
        let says = |screens: &[Entered]| {
            for it in screens {
                let mut held = presence.held();
                held.changes += 1;
                let change = held.changes;
                let screens = held.canvases.get_mut("one").unwrap();
                let screen = screens.get_mut(&it.screen).unwrap();
                (screen.now, screen.change) = (at_most(), change);
            }
        };
        let one = view::bytes(&at_most());
        assert!((6_000..=MESSAGE).contains(&one), "{one}");
        says(&others);
        let mut reader = Telling::of(enter(63));
        let mut longest = 0;
        let mut takes = |item: &Present| {
            let long = view::bytes(item);
            longest = longest.max(long);
            assert!(long <= ITEM, "{long}");
        };

        let mut here = Vec::new();
        loop {
            let item = reader.begins().unwrap();
            takes(&item);
            assert_eq!(item.you.is_some(), reader.is_first);
            reader.is_first = false;
            here.extend(item.here.iter().map(|it| it.screen));
            if item.done == Some(true) {
                break;
            }
        }
        assert_eq!(here.len(), 63);
        says(&others);
        let gone: Vec<u64> = others.drain(..31).map(|it| it.screen).collect();
        says(&others);
        let (mut here, mut left) = (BTreeSet::new(), Vec::new());
        while let Next::Tells(item) = reader.moves() {
            takes(&item);
            here.extend(item.here.iter().map(|it| it.screen));
            left.extend(item.left);
        }
        assert_eq!(here, others.iter().map(|it| it.screen).collect());
        assert_eq!(left, gone);
        // They were as long as that, and not cut short long before.
        assert!(longest > ITEM - one - 256, "{longest}");
    }
}
