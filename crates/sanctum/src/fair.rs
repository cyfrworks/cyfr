// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! So many of something at once in the whole home, and no more than some of them one
//! person's: whoever asks for much of it waits for themselves, and no other does.

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex, PoisonError, Weak};

use prima::PersonId;
use tokio::sync::{AcquireError, OwnedSemaphorePermit, Semaphore};

/// The places there are.
pub struct Fair {
    all: Arc<Semaphore>,
    /// How many of them one person has at most.
    each: usize,
    /// The places of each person who has one or waits for one.
    own: Mutex<BTreeMap<PersonId, Weak<Semaphore>>>,
}

/// One of them, for as long as it is kept.
#[must_use]
pub struct Place {
    _all: OwnedSemaphorePermit,
    _own: OwnedSemaphorePermit,
}

impl Fair {
    pub fn new(all: usize, each: usize) -> Self {
        Self {
            all: Arc::new(Semaphore::new(all)),
            each,
            own: Mutex::default(),
        }
    }

    /// Waits for a place of `person`'s own first, so that whatever else is
    /// theirs is not in the line that everyone waits in.
    pub async fn enter(&self, person: PersonId) -> Result<Place, AcquireError> {
        let own = self.of(person).acquire_owned().await?;
        let all = self.all.clone().acquire_owned().await?;
        Ok(Place {
            _all: all,
            _own: own,
        })
    }

    fn of(&self, person: PersonId) -> Arc<Semaphore> {
        let mut own = self.own.lock().unwrap_or_else(PoisonError::into_inner);
        own.retain(|_, it| it.strong_count() > 0);
        if let Some(there) = own.get(&person).and_then(Weak::upgrade) {
            return there;
        }
        let new = Arc::new(Semaphore::new(self.each));
        own.insert(person, Arc::downgrade(&new));
        new
    }
}

#[cfg(test)]
mod tests {
    use std::future::Future;
    use std::pin::pin;
    use std::task::{Context, Poll, Waker};

    use super::*;

    /// One person who asks for more than is theirs waits, and keeps nobody else from
    /// what is left. What is let go of is the next one's, and nobody is remembered.
    #[test]
    fn one_person_has_some_of_the_places_and_others_have_the_rest() {
        let fair = Fair::new(3, 2);
        let [one, other, third] = [1, 2, 3].map(|n| PersonId::mint(1, [n; 10]));
        let mut cx = Context::from_waker(Waker::noop());
        let mut has = |person| match pin!(fair.enter(person)).poll(&mut cx) {
            Poll::Ready(place) => Some(place.unwrap()),
            Poll::Pending => None,
        };
        let hers = [has(one), has(one)];
        assert!(hers.iter().all(Option::is_some) && has(one).is_none());
        let his = has(other);
        assert!(his.is_some() && has(third).is_none(), "all are taken");
        drop(his);
        assert!(has(one).is_none() && has(third).is_some());
        drop(hers);
        assert!(has(one).is_some());
        drop(has(other));
        let kept = fair.own.lock().unwrap().len();
        assert!(kept <= 1, "{kept} are remembered");
    }
}
