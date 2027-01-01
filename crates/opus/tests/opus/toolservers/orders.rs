// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Each use of a server's tool in a run goes out as its person last said of it, in
//! every order of their answers and of time.

use prima::CardId;
use sanctum::testing::athanor_kept;
use sanctum::testing::orders::{
    After, Came, Event, Kind, PASSES_MS, all_hold, follows, orders, waits,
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
        After {
            came,
            waits: waits(&self.home.sanctum, &self.cards).await,
        }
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
    let of = (home.me, athanor_kept(&home.sanctum, home.me).await);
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
        let opus = home.opus.clone();
        let ended = home.sanctum.store().write(Lane::Normal, move |tx| {
            let grant = arca::testkit::athanor(tx, of.1);
            opus.runs().end(&tx.athanor(&grant), run)
        });
        ended.await.unwrap();
        home.forgets(&who, "tool").await;
    }
    all_hold(&wrong);
}
