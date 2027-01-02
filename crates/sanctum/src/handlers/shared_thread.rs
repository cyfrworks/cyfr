// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Shared threads: who sits where, and who there is to sit with.

use arca::Lane;
use prima::Refusal;
use prima::identity::directory::Name;
use prima::task::BoxFuture;

use crate::ops::shared_thread::Named;
use crate::ops::{
    SharedThreadAdd, SharedThreadAddAnswer, SharedThreadCreate, SharedThreadCreateAnswer,
    SharedThreadEveryone, SharedThreadEveryoneAnswer, SharedThreadHandlers, SharedThreadList,
    SharedThreadListAnswer, SharedThreadPair, SharedThreadPairAnswer, SharedThreadPeople,
    SharedThreadPeopleAnswer, SharedThreadRemove, SharedThreadRemoveAnswer, SharedThreadUpdate,
    SharedThreadUpdateAnswer,
};
use crate::rows::NamedRow;
use crate::shared_threads::Manner;
use crate::{Admitted, Repeat, Sanctum};

/// How many people, or threads, a page names.
const PAGE: usize = 100;

impl SharedThreadHandlers for Sanctum {
    fn add(
        &self,
        call: Admitted<SharedThreadAdd>,
    ) -> BoxFuture<'_, Result<SharedThreadAddAnswer, Refusal>> {
        let threads = self.shared_threads();
        Box::pin(self.core.store.write(Lane::Normal, move |tx| {
            let (thread, person) = (call.args().thread, call.args().person);
            let seat = call.seat(tx, thread)?;
            threads.add(tx, &seat, person)?;
            Ok(SharedThreadAddAnswer::Seated { person, thread })
        }))
    }

    fn create(
        &self,
        call: Admitted<SharedThreadCreate>,
    ) -> BoxFuture<'_, Result<SharedThreadCreateAnswer, Refusal>> {
        let threads = self.shared_threads();
        Box::pin(self.core.store.write(Lane::Normal, move |tx| {
            let grant = call.enter(tx)?;
            let args = call.args();
            let people = args.people.as_deref().unwrap_or_default();
            let thread = threads.make(tx, &grant, &args.title, people, call.key())?;
            Ok(SharedThreadCreateAnswer::Created { thread })
        }))
    }

    fn create_repeat(
        &self,
        call: Repeat<SharedThreadCreate>,
    ) -> BoxFuture<'_, Result<SharedThreadCreateAnswer, Refusal>> {
        let threads = self.shared_threads();
        Box::pin(self.core.store.read(move |tx| {
            call.read(tx)?;
            let made = threads.made_under(tx, call.key())?;
            let thread = made.ok_or(Repeat::<SharedThreadCreate>::unanswerable())?;
            Ok(SharedThreadCreateAnswer::Created { thread })
        }))
    }

    /// Everyone the home lets in, as the rows the answer is read from have
    /// them.
    fn everyone(
        &self,
        call: Admitted<SharedThreadEveryone>,
    ) -> BoxFuture<'_, Result<SharedThreadEveryoneAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.read(move |tx| {
            // Whoever is told is of the home still, as this transaction has it.
            drop(call.enter(tx)?);
            let mut listed = core.rows(tx).named_after(call.args().after, PAGE + 1)?;
            let more = listed.len() > PAGE;
            listed.truncate(PAGE);
            let named = |row: NamedRow| Named {
                name: row.name.map(Name::into_text),
                person: row.person,
            };
            Ok(SharedThreadEveryoneAnswer::Everyone {
                more,
                people: listed.into_iter().map(named).collect(),
            })
        }))
    }

    /// Each thread is one its caller has a live seat in, by the rows the
    /// answer is read from.
    fn list(
        &self,
        call: Admitted<SharedThreadList>,
    ) -> BoxFuture<'_, Result<SharedThreadListAnswer, Refusal>> {
        let threads = self.shared_threads();
        Box::pin(self.core.store.read(move |tx| {
            let mut seats = call.seats(tx)?;
            if let Some(after) = &call.args().after {
                seats.retain(|seat| seat.thread().to_string() > *after);
            }
            let more = seats.len() > PAGE;
            let page = seats.iter().take(PAGE);
            let page = page.map(|seat| threads.sitting(tx, seat));
            Ok(SharedThreadListAnswer::Threads {
                more,
                threads: page.collect::<Result<_, _>>()?,
            })
        }))
    }

    fn pair(
        &self,
        call: Admitted<SharedThreadPair>,
    ) -> BoxFuture<'_, Result<SharedThreadPairAnswer, Refusal>> {
        let threads = self.shared_threads();
        Box::pin(self.core.store.write(Lane::Normal, move |tx| {
            let grant = call.enter(tx)?;
            let thread = threads.pair(tx, &grant, call.args().person)?;
            Ok(SharedThreadPairAnswer::Paired { thread })
        }))
    }

    /// Two people have one thread between them, so whichever call opened it,
    /// it is the one the first was answered with.
    fn pair_repeat(
        &self,
        call: Repeat<SharedThreadPair>,
    ) -> BoxFuture<'_, Result<SharedThreadPairAnswer, Refusal>> {
        let threads = self.shared_threads();
        Box::pin(self.core.store.read(move |tx| {
            call.read(tx)?;
            let between = threads.between(tx, call.person(), call.args().person)?;
            let thread = between.ok_or(Repeat::<SharedThreadPair>::unanswerable())?;
            Ok(SharedThreadPairAnswer::Paired { thread })
        }))
    }

    fn people(
        &self,
        call: Admitted<SharedThreadPeople>,
    ) -> BoxFuture<'_, Result<SharedThreadPeopleAnswer, Refusal>> {
        let threads = self.shared_threads();
        Box::pin(self.core.store.read(move |tx| {
            let seat = call.seat(tx, call.args().thread)?;
            let mut people = threads.people(tx, &seat)?;
            if let Some(after) = call.args().after {
                people.retain(|person| *person > after);
            }
            let more = people.len() > PAGE;
            Ok(SharedThreadPeopleAnswer::People {
                more,
                people: people.into_iter().take(PAGE).collect(),
            })
        }))
    }

    /// It only takes authority away, and a home whose storage is depleted
    /// takes it all the same.
    fn remove(
        &self,
        call: Admitted<SharedThreadRemove>,
    ) -> BoxFuture<'_, Result<SharedThreadRemoveAnswer, Refusal>> {
        let threads = self.shared_threads();
        Box::pin(self.core.store.write(Lane::Control, move |tx| {
            let (thread, person) = (call.args().thread, call.args().person);
            let seat = call.seat(tx, thread)?;
            let open = threads.remove(tx, &seat, person)?.open;
            Ok(SharedThreadRemoveAnswer::Unseated {
                open,
                person,
                thread,
            })
        }))
    }

    fn update(
        &self,
        call: Admitted<SharedThreadUpdate>,
    ) -> BoxFuture<'_, Result<SharedThreadUpdateAnswer, Refusal>> {
        let threads = self.shared_threads();
        Box::pin(self.core.store.write(Lane::Normal, move |tx| {
            let args = call.args();
            let seat = call.seat(tx, args.thread)?;
            if let Some(title) = &args.title {
                threads.rename(tx, &seat, title)?;
            }
            let manner = Manner {
                aqua_listens: args.aqua_listens,
                archived: args.archived,
            };
            if manner != Manner::default() {
                threads.arrange(tx, &seat, manner)?;
            }
            Ok(SharedThreadUpdateAnswer::Updated {
                thread: args.thread,
            })
        }))
    }
}
