// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Every order in which a step is tried, its person answers, time passes and people
//! come and go, and what is to come of each: what was last said of a step is done,
//! and nothing is done that was last denied. A test drives each through what it is
//! of (`orders`), and this is the rule it is held to, written down by itself.

use prima::{CardId, Refusal};

use crate::{DENIED_BY_PERSON, Sanctum, UNANSWERED, WAITS_MS, deck};

/// One thing that happens.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Event {
    /// Whoever asks tries the step, as they do each time.
    Tries,
    /// Its person answers the card that waits.
    AllowsOnce,
    Denies,
    AllowsAlways,
    /// They always allow the first part of what it takes, or the second, on the card
    /// of another step.
    LetsFirst,
    LetsSecond,
    /// They take back all that they always allow.
    TakesBack,
    /// `PASSES_MS` go by.
    TimePasses,
    /// One more reads there from now on, or one fewer.
    Joins,
    Leaves,
}

/// Every one, in no order that matters.
const EVENTS: [Event; 10] = [
    Event::Tries,
    Event::AllowsOnce,
    Event::Denies,
    Event::AllowsAlways,
    Event::LetsFirst,
    Event::LetsSecond,
    Event::TakesBack,
    Event::TimePasses,
    Event::Joins,
    Event::Leaves,
];

/// How long `Event::TimePasses` is: a card that waits is over by then, and so is a
/// run's yes to one use. A turn's is not.
pub const PASSES_MS: u64 = WAITS_MS;

/// How many others read there as an order begins, and how many there ever are.
pub const OTHERS: usize = 2;
pub const MOST_OTHERS: usize = 3;

/// What a step is, as far as what comes of it goes by that.
#[derive(Debug, Clone, Copy)]
pub struct Kind {
    /// Whether always allowing it takes two answers, each to a part of it.
    pub has_two_parts: bool,
    /// Whether others read it: whoever joins them was not among those a yes was for.
    pub is_heard: bool,
    /// Whether a run does it. Each of its uses is a step of its own once it was told
    /// what came of the one before, and a turn does the same thing once.
    pub is_of_a_run: bool,
}

/// What comes of trying the step.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Came {
    Done,
    /// Its person is asked: on a card of its own, or on the one that waits.
    Asked {
        anew: bool,
    },
    /// It is not done, since they said no to it.
    Denied,
    /// Nor here, since they said nothing in time.
    Unanswered,
}

impl Came {
    /// The same of a step that was refused.
    ///
    /// # Panics
    ///
    /// Where it was for nothing that its person said or did not say.
    #[must_use]
    pub fn refused(why: &Refusal) -> Self {
        if why.reason == DENIED_BY_PERSON {
            Self::Denied
        } else if why.reason == UNANSWERED {
            Self::Unanswered
        } else {
            panic!("it is of no answer: {why:?}")
        }
    }
}

/// What is so after an event.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct After {
    /// What came of it, where the step was tried.
    pub came: Option<Came>,
    /// Whether a card of the step waits for its person.
    pub waits: bool,
}

/// What was said last of the step.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Word {
    /// Nothing, of this use of it: nobody was asked, or what they said is used.
    None,
    /// They are asked, for the audience there was.
    Asked(u32),
    /// Once, for the audience there was.
    Yes(u32),
    No,
    Late,
}

#[derive(Debug, Clone, Copy)]
struct Stands {
    kind: Kind,
    word: Word,
    /// Which parts are always allowed to those who read there now.
    always: [bool; 2],
    /// Which audience that is.
    audience: u32,
    others: usize,
    was_tried: bool,
}

impl Stands {
    fn first(kind: Kind) -> Self {
        Self {
            kind,
            word: Word::None,
            always: [false, !kind.has_two_parts],
            audience: 0,
            others: OTHERS,
            was_tried: false,
        }
    }

    fn is_always_allowed(&self) -> bool {
        self.always == [true; 2]
    }

    /// Whether `event` can happen now, and is not as if nothing had.
    fn may(&self, event: Event) -> bool {
        match event {
            Event::Tries => true,
            Event::AllowsOnce | Event::Denies | Event::AllowsAlways => {
                matches!(self.word, Word::Asked(_))
            }
            Event::LetsFirst => !self.always[0],
            Event::LetsSecond => !self.always[1],
            Event::TakesBack => self.always != Self::first(self.kind).always,
            Event::TimePasses => matches!(self.word, Word::Asked(_) | Word::Yes(_)),
            Event::Joins => self.was_tried && self.kind.is_heard && self.others < MOST_OTHERS,
            Event::Leaves => self.was_tried && self.kind.is_heard && self.others > 1,
        }
    }

    fn after(&mut self, event: Event) -> After {
        let came = match event {
            Event::Tries => Some(self.tried()),
            Event::AllowsOnce => {
                if let Word::Asked(of) = self.word {
                    self.word = Word::Yes(of);
                }
                None
            }
            Event::Denies => {
                self.word = Word::No;
                None
            }
            Event::AllowsAlways => {
                if self.word == Word::Asked(self.audience) {
                    self.always = [true; 2];
                }
                self.word = Word::None;
                None
            }
            Event::LetsFirst | Event::LetsSecond => {
                self.always[usize::from(event == Event::LetsSecond)] = true;
                // That is the answer to the card that waits, once it is all it asks.
                if self.is_always_allowed() && self.word == Word::Asked(self.audience) {
                    self.word = Word::None;
                }
                None
            }
            Event::TakesBack => {
                self.always = Self::first(self.kind).always;
                // Nor is a yes to one use good any more.
                if matches!(self.word, Word::Yes(_)) {
                    self.word = Word::None;
                }
                None
            }
            Event::TimePasses => {
                self.word = match self.word {
                    Word::Asked(_) => Word::Late,
                    Word::Yes(_) if self.kind.is_of_a_run => Word::None,
                    word => word,
                };
                None
            }
            Event::Joins => {
                self.others += 1;
                self.audience += 1;
                self.always = Self::first(self.kind).always;
                None
            }
            Event::Leaves => {
                self.others -= 1;
                None
            }
        };
        After {
            came,
            waits: matches!(self.word, Word::Asked(_)),
        }
    }

    fn tried(&mut self) -> Came {
        self.was_tried = true;
        let why = match self.word {
            Word::No => Some(Came::Denied),
            Word::Late => Some(Came::Unanswered),
            Word::None | Word::Asked(_) | Word::Yes(_) => None,
        };
        if let Some(why) = why {
            if self.kind.is_of_a_run {
                self.word = Word::None;
            }
            return why;
        }
        if self.is_always_allowed() || self.word == Word::Yes(self.audience) {
            self.word = Word::None;
            return Came::Done;
        }
        let anew = self.word != Word::Asked(self.audience);
        self.word = Word::Asked(self.audience);
        Came::Asked { anew }
    }
}

/// Every order of `length` events of a step of `kind`, and what is so after each of
/// them. It ends as the step is tried, and every shorter one begins some of these.
#[must_use]
pub fn orders(kind: Kind, length: usize) -> Vec<Vec<(Event, After)>> {
    let mut all = vec![(Stands::first(kind), Vec::new())];
    for nth in 1..=length {
        let goes_on = |(stands, before): &(Stands, Vec<_>), event| {
            let (mut stands, mut order) = (*stands, before.clone());
            order.push((event, stands.after(event)));
            (stands, order)
        };
        all = all
            .iter()
            .flat_map(|it| {
                let may = move |event: &Event| {
                    it.0.may(*event) && (nth < length || *event == Event::Tries)
                };
                let events = EVENTS.into_iter().filter(may);
                events.map(move |event| goes_on(it, event))
            })
            .collect();
    }
    all.into_iter().map(|(_, order)| order).collect()
}

/// Whether one of `cards`, all that a step was asked on, waits for its person now.
///
/// # Panics
///
/// Where more than the last one does: whoever asks a second time about a step has
/// taken the first card away.
pub async fn waits(sanctum: &Sanctum, cards: &[CardId]) -> bool {
    let (core, all) = (sanctum.core.clone(), cards.to_vec());
    let read = sanctum.core.store.read(move |tx| {
        let (rows, now) = (core.rows(tx), tx.now().0);
        let mut waiting = Vec::new();
        for card in all {
            let row = rows.card(card)?.expect("the card is kept");
            if deck::waits(&row) && !deck::late(&row, now) {
                waiting.push(card);
            }
        }
        Ok::<_, Refusal>(waiting)
    });
    let waiting = read.await.expect("the cards are read");
    assert!(waiting.is_empty() || Some(&waiting[..]) == cards.last_chunk::<1>().map(|it| &it[..]));
    !waiting.is_empty()
}

/// Has each event of `order` happen by `goes`, and says where it did not go as it is
/// to.
pub async fn follows(
    order: &[(Event, After)],
    mut goes: impl AsyncFnMut(Event) -> After,
) -> Option<String> {
    for (at, (event, after)) in order.iter().enumerate() {
        let is = goes(*event).await;
        if is != *after {
            let so_far: Vec<_> = order[..=at].iter().map(|it| it.0).collect();
            return Some(format!("{so_far:?}: {is:?}, not {after:?}"));
        }
    }
    None
}

/// Every order went as it is to.
///
/// # Panics
///
/// With how many did not, and some of them.
pub fn all_hold(wrong: &[String]) {
    let some = &wrong[..wrong.len().min(10)];
    assert!(
        wrong.is_empty(),
        "{} do not:\n{}",
        wrong.len(),
        some.join("\n")
    );
}
