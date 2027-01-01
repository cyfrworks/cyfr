// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a turn draws where others read is drawn as its person last said of it, in
//! every order of their answers, of time and of who reads there.

use prima::{CardId, PersonId, ScopeId, SharedThreadId, ThreadRef};
use sanctum::ops::{SystemAnswers, SystemForget, SystemHandlers};
use sanctum::testing::orders::{
    After, Came, Event, Kind, MOST_OTHERS, OTHERS, PASSES_MS, all_hold, follows, orders, waits,
};
use sanctum::testing::{known, people, person, sits};
use sanctum::{Caller, unrepeatable};
use serde_json::{Value as Json, json};

use super::support::*;

/// How many orders one home goes through, each by a turn and in a thread of its own.
const PER_HOME: usize = 25;

/// One batch of a turn, in an order of its own.
struct Draws<'h> {
    home: &'h Home,
    turn: Caller,
    thread: SharedThreadId,
    /// Two things that Alice alone has read.
    read: [ScopeId; 2],
    others: [PersonId; MOST_OTHERS],
    reading: usize,
    /// The cards it was asked on, the last of them last.
    cards: Vec<CardId>,
    /// How often it was drawn, each time one thing more.
    drawn: u64,
    /// How many other batches she was asked about.
    beside: u64,
}

impl Draws<'_> {
    async fn sits(&self) {
        let mut all = vec![person_of(&self.home.alice)];
        all.extend(&self.others[..self.reading]);
        sits(&self.home.sanctum, self.thread, &all).await;
    }

    fn batch(&self, node: &str) -> Json {
        let ops = json!([note(node, "From my notes: Tuesday.")]);
        batch(ThreadRef::Shared(self.thread), self.drawn, ops)
    }

    async fn tries(&mut self) -> Came {
        let batch = self.batch(&format!("a{}", self.drawn));
        let came = match self.home.apply(&self.turn, batch).await.0 {
            Ok(came) => came,
            Err(why) => return Came::refused(&why),
        };
        let Some(asked) = came.get("asked") else {
            assert!(came.get("applied").is_some(), "{came}");
            self.drawn += 1;
            return Came::Done;
        };
        let card = CardId::parse(asked["card"].as_str().unwrap()).unwrap();
        let anew = !self.cards.contains(&card);
        if anew {
            self.cards.push(card);
        }
        Came::Asked { anew }
    }

    /// Its person always allows one part of it, on the card of another batch.
    async fn lets(&mut self, part: usize) {
        self.beside += 1;
        self.home.drew_on(&self.turn, &self.read[part..=part]);
        let batch = self.batch(&format!("b{}", self.beside));
        let asked = self.home.apply(&self.turn, batch).await.is("asked");
        let (home, alice) = (self.home, &self.home.alice);
        home.settles(alice, &asked["card"], "allow_always").await;
        home.drew_on(&self.turn, &self.read);
    }

    /// She takes back all that she always allows.
    async fn takes_back(&self) {
        let (gate, alice) = (self.home.sanctum.gate(), &self.home.alice);
        let listing = self.home.sanctum.clone();
        let listed = gate.answer::<SystemAnswers>(
            alice,
            raw(&json!({})),
            move |call| Box::pin(async move { SystemHandlers::answers(&*listing, call).await }),
            unrepeatable,
        );
        let listed: Json = serde_json::from_str(listed.await.unwrap().get()).unwrap();
        for stands in listed["answers"]["answers"].as_array().unwrap() {
            let sanctum = self.home.sanctum.clone();
            let forgotten = gate.answer::<SystemForget>(
                alice,
                raw(&json!({ "answer": stands["answer"] })),
                move |call| Box::pin(async move { SystemHandlers::forget(&*sanctum, call).await }),
                unrepeatable,
            );
            forgotten.await.unwrap();
        }
    }

    async fn answers(&self, verdict: &str) {
        let card = json!(self.cards.last().unwrap());
        self.home.settles(&self.home.alice, &card, verdict).await;
    }

    async fn goes(&mut self, event: Event) -> After {
        let mut came = None;
        match event {
            Event::Tries => came = Some(self.tries().await),
            Event::AllowsOnce => self.answers("allow_once").await,
            Event::Denies => self.answers("deny").await,
            Event::AllowsAlways => self.answers("allow_always").await,
            Event::LetsFirst => self.lets(0).await,
            Event::LetsSecond => self.lets(1).await,
            Event::TakesBack => self.takes_back().await,
            Event::TimePasses => self.home.clock.advance_ms(PASSES_MS),
            Event::Joins => {
                self.reading += 1;
                self.sits().await;
            }
            Event::Leaves => {
                self.reading -= 1;
                self.sits().await;
            }
        }
        After {
            came,
            waits: waits(&self.home.sanctum, &self.cards).await,
        }
    }
}

#[tokio::test]
async fn a_canvas_is_drawn_on_as_was_last_said_of_it() {
    let kind = Kind {
        has_two_parts: true,
        is_heard: true,
        is_of_a_run: false,
    };
    let all = orders(kind, 4);
    assert_eq!(all.len(), 91);
    let others = people().seated;
    let callers = others.map(person);
    let mut wrong = Vec::new();
    for some in all.chunks(PER_HOME) {
        let home = Home::new().await;
        known(&home.sanctum, &callers.each_ref()).await;
        let alone = SharedThreadId::mint(2, [0; 10]);
        sits(&home.sanctum, alone, &[person_of(&home.alice)]).await;
        for (n, order) in (0..).zip(some) {
            let thread = SharedThreadId::mint(3, [n; 10]);
            let beside = Some(ThreadRef::Shared(thread));
            let mut draws = Draws {
                home: &home,
                turn: home.turn(&home.alice, n, home.own, beside),
                thread,
                read: [home.scope(&home.alice), ScopeId::Shared(alone)],
                others,
                reading: OTHERS,
                cards: Vec::new(),
                drawn: 0,
                beside: 0,
            };
            draws.sits().await;
            home.drew_on(&draws.turn, &draws.read);
            wrong.extend(follows(order, async |event| draws.goes(event).await).await);
        }
    }
    all_hold(&wrong);
}
