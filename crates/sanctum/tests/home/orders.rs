// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What was last said of a step is done, and nothing is done that was last denied:
//! in every order of its person's answers, of time and of who reads there.

use prima::flow::Widening;
use prima::{ScopeId, SharedThreadId};
use sanctum::cards::StorageAction;
use sanctum::testing::orders::{
    After, Came, Event, Kind, MOST_OTHERS, OTHERS, PASSES_MS, after, all_hold, follows, orders,
};
use sanctum::testing::{athanor_kept, known, people, person, sits};
use sanctum::writes::{There, Writes};
use sanctum::{Clearance, Said};

use super::*;

/// What a turn is about to do.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Does {
    Writes,
    Moves,
    /// Words that draw on one thing she alone has read.
    Says,
    /// The same of two.
    SaysMore,
}

impl Does {
    fn is_heard(self) -> bool {
        matches!(self, Self::Says | Self::SaysMore)
    }
}

/// How many orders one home goes through, each by a turn of its own.
const PER_HOME: usize = 25;

/// Ten bytes of an id that is the `n`th's alone.
fn of(n: usize) -> [u8; 10] {
    let mut bytes = [9; 10];
    bytes[..8].copy_from_slice(&n.to_be_bytes());
    bytes
}

/// One step of a turn, in an order of its own.
struct Step<'h> {
    home: &'h Home,
    me: &'h Caller,
    does: Does,
    n: usize,
    thread: SharedThreadId,
    /// Two things that she alone has read.
    read: [ScopeId; 2],
    others: [PersonId; MOST_OTHERS],
    reading: usize,
    /// The cards it was asked on, the last of them last.
    cards: Vec<CardId>,
    /// How many other steps its person was asked about.
    beside: u64,
}

impl Step<'_> {
    fn said(&self, read: &[ScopeId], words: &str) -> Said {
        Said {
            by: Actor::Turn {
                id: TurnId::mint(1, of(self.n)),
                person: person_of(self.me),
            },
            fence: Generation::FIRST,
            code: Code::whole(Digest::of(&of(self.n))),
            read_scopes: read.iter().copied().collect(),
            digest: Digest::of(words.as_bytes()),
            asked: None,
        }
    }

    fn line(said: Said, number: u64, kind: LineKind) -> Line {
        Line {
            by: said.by,
            fence: said.fence,
            number,
            entry: None,
            code: said.code,
            digest: said.digest,
            kind,
            facts: Vec::new(),
            until: None,
        }
    }

    async fn sits(&self) {
        let mut all = vec![person_of(self.me)];
        all.extend(&self.others[..self.reading]);
        sits(&self.home.sanctum, self.thread, &all).await;
    }

    /// What `said` would tell those who read there, unless it may be said.
    async fn widens(&self, said: &Said) -> Result<Option<Widening>, Refusal> {
        let (flow, said) = (self.home.sanctum.flow(), said.clone());
        let (thread, me) = (self.thread, person_of(self.me));
        let store = self.home.sanctum.store();
        let decided = store.write(Lane::Normal, move |tx| {
            let seat = arca::testkit::seated(tx, thread, me);
            Ok::<_, Refusal>(match flow.clear(&tx.shared(&seat), &said)? {
                Clearance::Cleared(_) => Ok(None),
                Clearance::Wider(widening) => Ok(Some(widening)),
                Clearance::Refused(why) => Err(why),
            })
        });
        decided.await.unwrap()
    }

    async fn tries(&mut self) -> Came {
        let read = &self.read[..if self.does == Does::SaysMore { 2 } else { 1 }];
        let said = self.said(read, "what it is about");
        let (kind, question) = match self.does {
            Does::Writes => (writes("data/sub/a"), said.digest),
            Does::Moves => (moves("data/sub/a", "notes/a"), said.digest),
            Does::Says | Does::SaysMore => match self.widens(&said).await {
                Ok(None) => return Came::Done,
                Ok(Some(widening)) => {
                    // Another audience is another question.
                    let about = format!("{} {}", said.digest, widening.audience_rev.0);
                    (LineKind::Aloud { widening }, Digest::of(about.as_bytes()))
                }
                Err(why) => return Came::refused(&why),
            },
        };
        let (cards, by, fence) = (self.home.sanctum.cards(), said.by, said.fence);
        let number = self.home.sanctum.store().write(Lane::Normal, move |tx| {
            sanctum::asking::number(question, |it| cards.is_used_up(tx, by, fence, it))
        });
        let line = Self::line(said, number.await.unwrap(), kind);
        match self.home.checks(line).await {
            Checked::Allowed(_) => Came::Done,
            Checked::Refused(why) => Came::refused(&why),
            Checked::Asked(card) => {
                let anew = !self.cards.contains(&card);
                if anew {
                    self.cards.push(card);
                }
                Came::Asked { anew }
            }
        }
    }

    /// Its person always allows one part of it, on the card of another step: of a file
    /// the whole of a folder that its own is in, or the very folder it is in.
    async fn lets(&mut self, part: usize) {
        self.beside += 1;
        let words = format!("something else {}", self.beside);
        let said = self.said(&[self.read[part]], &words);
        let kind = match self.does {
            Does::Writes | Does::Moves => writes(["data/b", "notes/b"][part]),
            Does::Says | Does::SaysMore => LineKind::Aloud {
                widening: self.widens(&said).await.unwrap().unwrap(),
            },
        };
        let other = self.home.checks(Self::line(said, self.beside, kind)).await;
        answer(
            self.home
                .says(self.me, asked_card(other), "allow_always")
                .await,
        );
    }

    async fn answers(&self, verdict: &str) {
        let card = *self.cards.last().unwrap();
        answer(self.home.says(self.me, card, verdict).await);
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
            Event::TakesBack => {
                for stands in self.home.stands(self.me).await {
                    let id = stands["answer"].as_str().unwrap();
                    answer(self.home.forget(self.me, id).await);
                }
            }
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
        after(&self.home.sanctum, came, &self.cards).await
    }
}

fn writes(path: &str) -> LineKind {
    LineKind::Storage {
        path: path.to_owned(),
        action: StorageAction::Write,
        declared: folder(path),
        writes: Some(Writes::all(b"", There::Nothing, "not text")),
    }
}

fn moves(path: &str, to: &str) -> LineKind {
    LineKind::Move {
        path: path.to_owned(),
        to: to.to_owned(),
        declared: [path, to].map(folder),
    }
}

fn folder(path: &str) -> String {
    format!("{}/", path.rsplit_once('/').unwrap().0)
}

/// Goes through each order of `length` events of what a turn `does`, of which there
/// are `count`.
async fn holds(does: Does, length: usize, count: usize) {
    let kind = Kind {
        has_two_parts: matches!(does, Does::Moves | Does::SaysMore),
        is_heard: does.is_heard(),
        is_of_a_run: false,
    };
    let all = orders(kind, length);
    assert_eq!(all.len(), count);
    let others = people().seated;
    let callers = others.map(person);
    let mut wrong = Vec::new();
    for some in all.chunks(PER_HOME) {
        let home = home();
        let me = home.alice().await;
        known(&home.sanctum, &callers.each_ref()).await;
        let alone = SharedThreadId::mint(2, [0; 10]);
        sits(&home.sanctum, alone, &[person_of(&me)]).await;
        for (n, order) in some.iter().enumerate() {
            let mut step = Step {
                home: &home,
                me: &me,
                does,
                n,
                thread: SharedThreadId::mint(1, of(n)),
                read: [
                    ScopeId::Athanor(athanor_kept(&home.sanctum, person_of(&me)).await),
                    ScopeId::Shared(alone),
                ],
                others,
                reading: OTHERS,
                cards: Vec::new(),
                beside: 0,
            };
            step.sits().await;
            wrong.extend(follows(order, async |event| step.goes(event).await).await);
        }
    }
    all_hold(&wrong);
}

#[tokio::test]
async fn a_write_is_done_as_was_last_said_of_it() {
    holds(Does::Writes, 7, 351).await;
}

#[tokio::test]
async fn a_move_is_done_as_was_last_said_of_it() {
    holds(Does::Moves, 5, 219).await;
}

#[tokio::test]
async fn what_others_read_is_said_as_was_last_said_of_it() {
    holds(Does::Says, 5, 230).await;
}

#[tokio::test]
async fn what_draws_on_two_things_is_said_as_was_last_said_of_it() {
    holds(Does::SaysMore, 4, 92).await;
}
