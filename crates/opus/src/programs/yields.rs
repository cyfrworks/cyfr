// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Which session of a program gives its place at the teller to one that finds
//! none.

use prima::PersonId;
use prima::task::BoxFuture;

use super::held::Live;
use crate::Opus;
use crate::places::Rested;

/// The sessions that are at nothing and have a place at the teller. Each gives
/// it up by its end, and another is begun when it is next used.
pub(super) struct Yields<'o>(pub(super) &'o Opus);

impl Rested for Yields<'_> {
    /// Of the brains that only rest the one that has for the longest, and
    /// where there is none of the servers of tools the one that nobody has
    /// used for the longest.
    fn gives_way(&self, whose: Option<PersonId>) -> BoxFuture<'_, bool> {
        // Whatever is given a credential has a place while it is read.
        let is_one =
            move |live: &Live| live.is_shown && whose.is_none_or(|whose| live.person == whose);
        Box::pin(async move {
            let held = &self.0.held;
            held.rests.gives_way(self.0, is_one).await || held.talks.gives_way(is_one).await
        })
    }

    fn another(&self) -> BoxFuture<'_, ()> {
        Box::pin(self.0.held.idles.notified())
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;
    use std::time::Duration;

    use super::*;
    use crate::ops::program::Way;
    use crate::places::{BUSY, Place, SESSION_WAITS, Use};
    use crate::programs::held::tests::{live, person};
    use crate::programs::output::tests::quiet;
    use crate::programs::server::tests::greeted;
    use crate::testkit::with_places;
    use crate::triggers::tests::Home;

    /// A place for something of `whose` that goes on.
    async fn stream(opus: &Opus, whose: PersonId) -> Place {
        let place = opus.place(whose, Use::Stream, Duration::ZERO).await;
        place.expect("there is one")
    }

    /// The programs of those that go on.
    fn goes_on(all: &[Arc<Live>]) -> Vec<String> {
        let go_on = all.iter().filter(|live| live.over().is_none());
        go_on.map(|live| live.server.clone()).collect()
    }

    /// Where the home has no place left, whoever finds none has their own at
    /// nothing end, and anybody else's only where they have none: a brain
    /// before a server of tools, and of each the one that has been so for the
    /// longest. What is at something never ends.
    #[tokio::test]
    #[expect(
        clippy::disallowed_methods,
        reason = "each server of tools is read by a task, which leaves its place"
    )]
    async fn ones_own_give_way_before_anybody_elses() {
        let home = Home::open().await;
        let (me, other) = (person(1), person(2));
        // In the order they come to be at nothing, or are at something.
        let sessions = [
            (1, other, Way::Brain, false),
            (2, me, Way::Brain, false),
            (3, other, Way::Mcp, true),
            (4, other, Way::Brain, true),
            (5, me, Way::Mcp, true),
            (6, me, Way::Mcp, true),
            (7, me, Way::Brain, true),
            (8, me, Way::Brain, true),
        ];
        // They have all there are, and nobody has as many as they may.
        let opus = &with_places(&home.opus, 2 * sessions.len(), sessions.len());
        let held = &opus.held;
        tokio::time::pause();
        let mut all = Vec::new();
        for (n, whose, way, is_idle) in sessions {
            let place = stream(opus, whose).await;
            let live = if way == Way::Brain {
                let live = held.rests.has_one(held, n, whose);
                live.was_read(quiet(opus, &live, place));
                held.rests.hears_of(n, is_idle);
                live
            } else {
                let live = live(n, whose, way, true);
                let (leaves, ends) = (greeted(held, live.clone()), live.clone());
                tokio::spawn(async move {
                    ends.ended.cancelled().await;
                    drop(place);
                    leaves.cancel();
                });
                live
            };
            all.push(live);
            tokio::time::advance(Duration::from_secs(1)).await;
        }
        tokio::time::resume();
        let yields = Yields(opus);
        let takes = async |within| opus.place_beside(me, Use::Stream, within, &yields).await;
        let mut at_work = Vec::new();
        for next in [7, 8, 5, 6, 4, 3] {
            let before = goes_on(&all);
            let place = takes(SESSION_WAITS).await;
            at_work.push(place.expect("one gives way"));
            let after = goes_on(&all);
            let ended: Vec<_> = before.iter().filter(|it| !after.contains(it)).collect();
            assert_eq!(ended, [&format!("prg_{next}")]);
        }
        let no = takes(Duration::from_millis(1)).await;
        assert_eq!(no.err(), Some(BUSY));
        assert_eq!(goes_on(&all), ["prg_1", "prg_2"]);
    }
}
