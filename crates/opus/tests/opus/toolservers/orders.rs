// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Each use of a server's tool in a run goes out as its person last said of it, in
//! every order of their answers and of time.

use std::future::{Future, poll_fn};
use std::pin::Pin;
use std::task::Poll;

use opus::testkit::with_places;
use prima::{CardId, RunId};
use sanctum::testing::athanor_kept;
use sanctum::testing::orders::{
    After, Came, Event, Kind, PASSES_MS, after, all_hold, follows, orders,
};

use super::*;
use crate::support::{Runner, Worker, passes, settles};

/// One use of `get` by a run, in an order of its own.
struct Uses<'h> {
    home: &'h Home,
    who: &'h Caller,
    by: &'h Caller,
    runner: &'h mut Runner,
    /// What it is called with, which no other order calls it with.
    with: usize,
    /// The cards it was asked on, the last of them last.
    cards: Vec<CardId>,
}

impl Uses<'_> {
    fn call(arguments: Value) -> RawCall {
        let args = json!({ "server": "github", "tool": "get", "arguments": arguments });
        raw(None, &args)
    }

    async fn tries(&mut self, arguments: Value) -> Came {
        let sent = self.home.sent().len();
        self.home.answers(json!({ "content": [] }));
        let came = self.home.call(self.by, Self::call(arguments)).await;
        let gone = self.home.sent().len() - sent;
        let came = match &came {
            Ok(came) if came.get("returned").is_some() => {
                assert_eq!(gone, 1);
                return Came::Done;
            }
            Ok(came) => came,
            Err(why) => {
                assert_eq!(gone, 0);
                return Came::refused(why.refusal());
            }
        };
        assert_eq!(gone, 0);
        let card = CardId::parse(came["asked"]["card"].as_str().unwrap()).unwrap();
        let anew = !self.cards.contains(&card);
        if anew {
            self.cards.push(card);
        }
        Came::Asked { anew }
    }

    async fn answers(&self, verdict: &str) {
        let card = *self.cards.last().unwrap();
        settles(&self.home.sanctum, self.who, card, verdict).await;
    }

    async fn goes(&mut self, event: Event) -> After {
        let mut came = None;
        match event {
            Event::Tries => came = Some(self.tries(json!({ "a": self.with })).await),
            Event::AllowsOnce => self.answers("allow_once").await,
            Event::Denies => self.answers("deny").await,
            Event::AllowsAlways => self.answers("allow_always").await,
            // On the card of another use.
            Event::LetsFirst => {
                let cards = std::mem::take(&mut self.cards);
                let asked = self.tries(json!({ "b": self.with })).await;
                assert_eq!(asked, Came::Asked { anew: true });
                self.answers("allow_always").await;
                self.cards = cards;
            }
            Event::TakesBack => self.home.forgets(self.who, "tool").await,
            Event::TimePasses => {
                passes(&self.home.clock, self.runner, PASSES_MS / 60_000).await;
            }
            Event::LetsSecond | Event::Joins | Event::Leaves => {
                panic!("it is one thing, and nobody reads it")
            }
        }
        after(&self.home.sanctum, came, &self.cards).await
    }
}

#[tokio::test]
async fn a_tool_is_used_by_a_run_as_was_last_said_of_it() {
    let kind = Kind {
        has_two_parts: false,
        is_heard: false,
        is_of_a_run: true,
    };
    let all = orders(kind, 6);
    assert_eq!(all.len(), 143);
    let mut worker = Worker::serve();
    let (home, who, _) = Home::with_get(&worker.runtime).await;
    home.has_shipped().await;
    let mut wrong = Vec::new();
    for (with, order) in all.iter().enumerate() {
        let (run, by, mut runner) = home.has_run(&mut worker).await;
        let mut uses = Uses {
            home: &home,
            who: &who,
            by: &by,
            runner: &mut runner,
            with,
            cards: Vec::new(),
        };
        wrong.extend(follows(order, async |event| uses.goes(event).await).await);
        home.ends(run).await;
        home.forgets(&who, "tool").await;
    }
    all_hold(&wrong);
}

impl Home {
    async fn ends(&self, run: RunId) {
        let (opus, of) = (
            self.opus.clone(),
            athanor_kept(&self.sanctum, self.me).await,
        );
        let ended = self.sanctum.store().write(Lane::Normal, move |tx| {
            let grant = arca::testkit::athanor(tx, of);
            opus.runs().end(&tx.athanor(&grant), run)
        });
        ended.await.unwrap();
    }
}

/// What happens while uses of the same by one run go on beside each other.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Beside {
    /// The run uses it once more. Where it is let on it waits for its place.
    Uses,
    /// Its person answers the card that waits.
    AllowsOnce,
    Denies,
    AllowsAlways,
    /// They always allow it, on the card of something else, or take that back.
    Lets,
    TakesBack,
}

/// What a use comes to.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Heard {
    Waits,
    Done,
    Asked,
    Denied,
    /// Something that its person did not say.
    Other,
}

/// What was said last of one step.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Word {
    None,
    Asked,
    Yes,
    No,
}

/// Where the uses of the same are, by the rule that each is held to: it is the step
/// that was on as it began, and one that was refused is over once any use of it was
/// told so.
#[derive(Debug, Clone)]
struct Steps {
    /// What was said of each step, the one that is on last.
    words: Vec<Word>,
    is_always: bool,
    /// The step of each use that waits for its place.
    waiting: Vec<usize>,
}

impl Steps {
    /// It is always allowed, and a use waits that was let on by that.
    fn first() -> Self {
        Self {
            words: vec![Word::None],
            is_always: true,
            waiting: vec![0],
        }
    }

    fn on(&self) -> usize {
        self.words.len() - 1
    }

    fn is_let(&self, step: usize) -> bool {
        let word = self.words[step];
        word == Word::Yes || word != Word::No && self.is_always
    }

    fn may(&self, event: Beside) -> bool {
        match event {
            // At most two wait, beside one that does not.
            Beside::Uses => self.waiting.len() < 2 || !self.is_let(self.on()),
            Beside::AllowsOnce | Beside::Denies | Beside::AllowsAlways => {
                self.words[self.on()] == Word::Asked
            }
            Beside::Lets => !self.is_always,
            Beside::TakesBack => self.is_always,
        }
    }

    fn goes(&mut self, event: Beside) -> Option<Heard> {
        let on = self.on();
        let word = self.words[on];
        match event {
            Beside::Uses if self.is_let(on) => {
                self.waiting.push(on);
                return Some(Heard::Waits);
            }
            Beside::Uses => return Some(self.looks(on)),
            Beside::AllowsOnce => self.words[on] = Word::Yes,
            Beside::Denies => self.words[on] = Word::No,
            Beside::AllowsAlways | Beside::Lets => {
                self.is_always = true;
                if word == Word::Asked {
                    self.words[on] = Word::None;
                }
            }
            Beside::TakesBack => {
                self.is_always = false;
                if word == Word::Yes {
                    self.words[on] = Word::None;
                }
            }
        }
        None
    }

    /// A use of `step` is about to go out, or to be told why not.
    fn looks(&mut self, step: usize) -> Heard {
        if self.words[step] == Word::No {
            if step == self.on() {
                self.words.push(Word::None);
            }
            return Heard::Denied;
        }
        if self.is_let(step) {
            self.words[step] = Word::None;
            return Heard::Done;
        }
        self.words[step] = Word::Asked;
        Heard::Asked
    }
}

/// Every order of `length` of these, from `Steps::first` on.
fn beside(length: usize) -> Vec<Vec<Beside>> {
    const ALL: [Beside; 6] = [
        Beside::Uses,
        Beside::AllowsOnce,
        Beside::Denies,
        Beside::AllowsAlways,
        Beside::Lets,
        Beside::TakesBack,
    ];
    let mut all = vec![(Steps::first(), Vec::new())];
    for _ in 0..length {
        all = all
            .iter()
            .flat_map(|(steps, before)| {
                let may = ALL.into_iter().filter(|event| steps.may(*event));
                may.map(move |event| {
                    let (mut steps, mut order) = (steps.clone(), before.clone());
                    steps.goes(event);
                    order.push(event);
                    (steps, order)
                })
            })
            .collect();
    }
    all.into_iter().map(|(_, order)| order).collect()
}

type Answered = Result<Value, GateRejection>;
type Use<'h> = Pin<Box<dyn Future<Output = Answered> + 'h>>;

impl Home {
    /// `used`, once it waits for its place, with the number it has by then. What it came
    /// to where it does not.
    async fn begins<'h>(&self, mut used: Use<'h>) -> Result<(u64, Use<'h>), Answered> {
        let mut looks = 0;
        let came = poll_fn(|cx| match used.as_mut().poll(cx) {
            Poll::Ready(came) => Poll::Ready(Some(came)),
            Poll::Pending if looks > 1_000 => Poll::Ready(None),
            Poll::Pending => {
                looks += 1;
                cx.waker().wake_by_ref();
                Poll::Pending
            }
        });
        match came.await {
            Some(came) => Err(came),
            None => Ok((self.asked.fetch_add(1, Ordering::Relaxed) + 1, used)),
        }
    }
}

/// What `came` of a use, and the card where its person is asked.
fn heard(came: Answered) -> (Heard, Option<CardId>) {
    match came {
        Ok(came) if came.get("returned").is_some() => (Heard::Done, None),
        Ok(came) => {
            let card = CardId::parse(came["asked"]["card"].as_str().unwrap()).unwrap();
            (Heard::Asked, Some(card))
        }
        Err(why) if why.refusal().reason == sanctum::DENIED_BY_PERSON => (Heard::Denied, None),
        Err(_) => (Heard::Other, None),
    }
}

/// Uses of the same by one run go on beside each other: one that was begun before, one
/// that is asked about, and one that begins after. Each goes out, or is told a no, as
/// was last said of the step it is, in every order of what its person says.
#[tokio::test]
async fn uses_beside_each_other_each_go_by_what_was_said_of_their_step() {
    let all = beside(7);
    assert_eq!(all.len(), 238);
    let mut worker = Worker::serve();
    let (mut home, who, _) = Home::with_get(&worker.runtime).await;
    home.has_shipped().await;
    home.opus = Arc::new(with_places(&home.opus, 1, 1));
    for (with, order) in all.iter().enumerate() {
        let (run, by, _runner) = home.has_run(&mut worker).await;
        let call = |arguments: Value| home.call(&by, Uses::call(arguments));
        let same = || -> Use<'_> { Box::pin(call(json!({ "a": with }))) };
        let lets = async || {
            let (_, card) = heard(call(json!({ "b": with })).await);
            settles(&home.sanctum, &who, card.unwrap(), "allow_always").await;
        };
        lets().await;
        let held = home.holds(&who, "github").await;
        let mut steps = Steps::first();
        let mut waiting = vec![home.begins(same()).await.ok().unwrap()];
        let (mut card, mut is) = (None, Vec::new());
        for event in order {
            let expected = steps.goes(*event);
            let verdict = match event {
                Beside::Uses => {
                    let came = match home.begins(same()).await {
                        Ok(used) => {
                            waiting.push(used);
                            (Heard::Waits, None)
                        }
                        Err(came) => heard(came),
                    };
                    card = came.1.or(card);
                    is.push((expected.unwrap(), came.0));
                    continue;
                }
                Beside::AllowsOnce => "allow_once",
                Beside::Denies => "deny",
                Beside::AllowsAlways => "allow_always",
                Beside::Lets => {
                    lets().await;
                    continue;
                }
                Beside::TakesBack => {
                    home.forgets(&who, "tool").await;
                    continue;
                }
            };
            settles(&home.sanctum, &who, card.unwrap(), verdict).await;
        }
        // There is a place, and each that waited looks once more.
        drop(held);
        for (step, (id, used)) in steps.waiting.clone().into_iter().zip(waiting) {
            let expected = steps.looks(step);
            if expected == Heard::Done {
                home.returns(id, &json!({ "content": [] }));
            }
            is.push((expected, heard(used.await).0));
        }
        for _ in 0..2 {
            let expected = steps.looks(steps.on());
            if expected == Heard::Done {
                home.answers(json!({ "content": [] }));
            }
            is.push((expected, heard(same().await).0));
        }
        // What the server was to answer a use that did not come is left for the next.
        let is_so = is.iter().all(|(expected, came)| expected == came);
        assert!(is_so, "{order:?}: {is:?}");
        home.ends(run).await;
        home.forgets(&who, "tool").await;
        // So that it is not too often for one minute.
        home.clock.advance_ms(60_000);
    }
}
