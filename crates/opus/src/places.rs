// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Room at the teller, which everything of Opus's that asks it takes first.
//!
//! The teller serves so many connections for the whole home, one for each
//! thing it is asked, and a request may take minutes and a mask hours. So
//! each person has so many places at once, and the home so many for all of
//! them. Places are of three kinds that never give way to one another: what
//! ends by itself waits for no mask, a person's own or anyone's.
//!
//! What only rests gives way to what is at work: a mask of a session that is
//! at nothing is ended for one that finds no place, and nothing else is
//! (`Rested`). Whoever finds none has their own end before anybody else's.
//!
//! A request of a person's that carries no credential does not go by the
//! teller, and takes a place all the same: it is one more that they have out.
//!
//! What finds no place waits for as long as whoever asks lets it, and is then
//! refused as busy. It has not reached the teller by then, so nothing of it
//! left the home.

use std::collections::HashMap;
use std::future::poll_fn;
use std::pin::pin;
use std::sync::{Arc, Mutex, PoisonError, Weak};
use std::task::Poll;
use std::time::Duration;

use prima::task::BoxFuture;
use prima::teller::Recipient;
use prima::{Class, PersonId, Reason, Refusal, StandingId};
use sanctum::cards::Allowed;
use sanctum::{
    Attach, Attached, Custody, Disclosed, Items, MacScheme, Masked, OutwardHttp, PresentedMac, Raw,
    Reader, Source, Unattached, Verified,
};
use tokio::sync::{OwnedSemaphorePermit, Semaphore};

use crate::Opus;

/// How long a host call waits for a place: less than its runner waits for an
/// answer, so that it is told that it is busy.
pub(crate) const CALL_WAITS: Duration = Duration::from_secs(20);
/// How long a session waits for one, and what is asked for it.
pub(crate) const SESSION_WAITS: Duration = Duration::from_secs(10);

pub(crate) const BUSY: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("teller_busy"),
    "Too much is going on at once. Try again when some of it is finished.",
);

/// What a place is for.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Use {
    /// A request with a credential, a disclosure or a signature: it ends by
    /// itself.
    Ask,
    /// A text of a run's, masked: it ends as soon as it was read.
    Look,
    /// What a session writes, masked for as long as the session goes on.
    Stream,
}

impl Use {
    const ALL: [Self; 3] = [Self::Ask, Self::Look, Self::Stream];

    /// How many places of the kind one person has, and how many the home.
    ///
    /// A person has 144 of the home's 448, which leaves more than two thirds
    /// of them to everybody else, whatever one of them does. The home has 448
    /// of the teller's 512: the rest are for what the home asks for itself. Of
    /// those that go on as long as they like the teller has 256, so the masks
    /// of sessions have no more than 200 of them, and a run's text finds one
    /// of the 48 beside those.
    const fn most(self) -> (usize, usize) {
        match self {
            Self::Ask | Self::Stream => (64, 200),
            Self::Look => (16, 48),
        }
    }
}

/// Those that have a place and are at nothing.
pub(crate) trait Rested: Sync {
    /// Ends one of them, of `whose` or of anybody's, and answers once its
    /// place is given back. False where none of those is at nothing.
    fn gives_way(&self, whose: Option<PersonId>) -> BoxFuture<'_, bool>;

    /// Once another has come to be at nothing since this was asked.
    fn another(&self) -> BoxFuture<'_, ()>;
}

/// Where nothing gives way.
pub(crate) struct Nobody;

impl Rested for Nobody {
    fn gives_way(&self, _whose: Option<PersonId>) -> BoxFuture<'_, bool> {
        Box::pin(std::future::ready(false))
    }

    fn another(&self) -> BoxFuture<'_, ()> {
        Box::pin(std::future::pending())
    }
}

/// Has one of `rested` give way, of the first of `among` who has any.
async fn gives_way(rested: &dyn Rested, among: &[Option<PersonId>]) -> bool {
    for whose in among {
        if rested.gives_way(*whose).await {
            return true;
        }
    }
    false
}

/// The places somebody has, by their kind.
struct Room([Arc<Semaphore>; Use::ALL.len()]);

impl Room {
    fn new(most: [usize; Use::ALL.len()]) -> Self {
        Self(most.map(|most| Arc::new(Semaphore::new(most))))
    }

    /// The next place there is, for whoever asked first. While there is none
    /// one of `rested` gives way, of the first of `among` who has any: a
    /// person, or anybody.
    async fn place(
        &self,
        of: Use,
        among: &[Option<PersonId>],
        rested: &dyn Rested,
    ) -> Option<OwnedSemaphorePermit> {
        let places = &self.0[of as usize];
        // One that is free is nobody's who waits, and is taken without a wait:
        // that may have to let other tasks go on before it finds it, and one of
        // `rested` would end for nothing.
        if let Ok(place) = places.clone().try_acquire_owned() {
            return Some(place);
        }
        let mut place = pin!(places.clone().acquire_owned());
        loop {
            // Asked before any is looked for, so that none is missed.
            let another = rested.another();
            let now = poll_fn(|cx| Poll::Ready(place.as_mut().poll(cx)));
            if let Poll::Ready(place) = now.await {
                return place.ok();
            }
            // Its place may be another's who waits for longer.
            if gives_way(rested, among).await {
                continue;
            }
            tokio::select! {
                biased;
                place = &mut place => return place.ok(),
                () = another => {}
            }
        }
    }
}

/// What each person has a share of, for as long as they use any of it.
pub(crate) struct Shares<T>(Mutex<HashMap<PersonId, Weak<T>>>);

impl<T> Default for Shares<T> {
    fn default() -> Self {
        Self(Mutex::default())
    }
}

impl<T> Shares<T> {
    /// The share of `whose`: the one they use, or a `new` one. Those of
    /// everyone who uses none are forgotten.
    pub(crate) fn of(&self, whose: PersonId, new: impl FnOnce() -> T) -> Arc<T> {
        let mut people = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(share) = people.get(&whose).and_then(Weak::upgrade) {
            return share;
        }
        people.retain(|_, share| share.strong_count() > 0);
        let share = Arc::new(new());
        people.insert(whose, Arc::downgrade(&share));
        share
    }
}

/// The places there are.
pub(crate) struct Places {
    home: Room,
    /// How many of each kind one person has,
    one: [usize; Use::ALL.len()],
    /// and those of each who has or waits for one.
    people: Shares<Room>,
}

impl Default for Places {
    fn default() -> Self {
        Self::with(Use::most)
    }
}

/// One place, for as long as it is kept.
struct Held {
    _home: OwnedSemaphorePermit,
    _own: OwnedSemaphorePermit,
    /// Their room is there while any place of it is.
    _room: Arc<Room>,
}

impl Places {
    /// As many of each kind as `most` says that one person has, and the home.
    pub(crate) fn with(most: impl Fn(Use) -> (usize, usize)) -> Self {
        Self {
            home: Room::new(Use::ALL.map(|of| most(of).1)),
            one: Use::ALL.map(|of| most(of).0),
            people: Shares::default(),
        }
    }

    /// A place of `whose`, waited for no longer than `within`: one of their
    /// own first, so that nobody has more than theirs waiting for the home's.
    /// Where they have none left one of their own `rested` gives way, and
    /// where the home has none, one of their own again and anybody else's only
    /// where none of theirs can.
    async fn take(
        &self,
        whose: PersonId,
        of: Use,
        within: Duration,
        rested: &dyn Rested,
    ) -> Result<Held, Refusal> {
        let room = self.people.of(whose, || Room::new(self.one));
        let both = async {
            let own = room.place(of, &[Some(whose)], rested).await?;
            let home = self.home.place(of, &[Some(whose), None], rested).await?;
            Some((own, home))
        };
        let both = tokio::time::timeout(within, both).await;
        let (own, home) = both.ok().flatten().ok_or(BUSY)?;
        Ok(Held {
            _home: home,
            _own: own,
            _room: room,
        })
    }
}

/// A place at the teller, for one thing to be asked.
#[must_use]
pub(crate) struct Place {
    held: Held,
    custody: Custody,
}

/// What comes of something the teller was asked, which keeps its place until
/// there is no more of it.
struct Coming<T> {
    items: Source<T>,
    held: Option<Held>,
}

impl<T: Send> Items<T> for Coming<T> {
    fn next(&mut self) -> BoxFuture<'_, Option<T>> {
        Box::pin(async move {
            let next = self.items.next().await;
            if next.is_none() {
                self.held = None;
            }
            next
        })
    }
}

fn coming<T: Send + 'static>(items: Source<T>, held: Held) -> Source<T> {
    let held = Some(held);
    Source::new(Coming { items, held })
}

impl Place {
    /// Sends one request with the credential `allowed` names.
    pub(crate) async fn sends(self, allowed: Allowed, attach: Attach) -> Result<Attached, Refusal> {
        let Self { held, custody } = self;
        let answered = custody.send(allowed, attach).await?;
        Ok(Attached {
            body: coming(answered.body, held),
            ..answered
        })
    }

    /// Sends one that carries none by `outward`.
    pub(crate) async fn sends_bare(
        self,
        outward: &dyn OutwardHttp,
        request: Unattached,
    ) -> Result<Attached, Refusal> {
        let answered = outward.send(request).await?;
        Ok(Attached {
            body: coming(answered.body, self.held),
            ..answered
        })
    }

    /// Has fields of credentials sealed for `to`.
    pub(crate) async fn discloses(
        self,
        values: Vec<Allowed>,
        to: Recipient,
    ) -> Result<Disclosed, Refusal> {
        self.custody.disclose(values, to).await
    }

    /// Masks what `of` writes, for as long as `raw` goes on.
    pub(crate) async fn masks(self, of: Reader, raw: Source<Raw>) -> Result<Masked, Refusal> {
        let Self { held, custody } = self;
        let Masked { masked } = custody.mask(of, raw).await?;
        Ok(Masked {
            masked: coming(masked, held),
        })
    }

    /// Whether the secret of `standing` signed `body`.
    pub(crate) async fn verifies(
        self,
        standing: StandingId,
        body: &[u8],
        given: &PresentedMac,
    ) -> Result<Verified, Refusal> {
        let by = MacScheme::HmacSha256;
        self.custody.verify(standing, by, body, given).await
    }
}

impl Opus {
    /// A place at the teller for something of `whose`, waited for no longer
    /// than `within`. Nothing of Opus's asks the teller by any other way.
    pub(crate) async fn place(
        &self,
        whose: PersonId,
        of: Use,
        within: Duration,
    ) -> Result<Place, Refusal> {
        self.place_beside(whose, of, within, &Nobody).await
    }

    /// The same, for which one of `rested` gives way.
    pub(crate) async fn place_beside(
        &self,
        whose: PersonId,
        of: Use,
        within: Duration,
        rested: &dyn Rested,
    ) -> Result<Place, Refusal> {
        let held = self.places.take(whose, of, within, rested).await?;
        let custody = self.sanctum.custody().clone();
        Ok(Place { held, custody })
    }
}

#[cfg(test)]
mod tests {
    use tokio::time::Instant;

    use super::*;

    const LONG: Duration = Duration::from_secs(5);

    fn person(n: u8) -> PersonId {
        PersonId::mint(1, [n; 10])
    }

    /// As many places of a kind as `whose` is given at once.
    async fn all(places: &Places, whose: PersonId, of: Use) -> Vec<Held> {
        let mut held = Vec::new();
        while let Ok(place) = places.take(whose, of, Duration::ZERO, &Nobody).await {
            held.push(place);
        }
        held
    }

    #[tokio::test(start_paused = true)]
    async fn what_finds_no_place_waits_its_time_and_is_refused_as_busy() {
        let (places, me, other) = (Places::default(), person(1), person(2));
        let mut mine = all(&places, me, Use::Ask).await;
        assert_eq!(mine.len(), Use::Ask.most().0);
        let began = Instant::now();
        let refused = places.take(me, Use::Ask, LONG, &Nobody).await;
        assert_eq!(refused.err(), Some(BUSY));
        assert_eq!(began.elapsed(), LONG);
        // Nobody else waits for them.
        let theirs = places.take(other, Use::Ask, Duration::ZERO, &Nobody).await;
        assert!(theirs.is_ok());
        // One that is let go of is the next one's.
        let lets = async {
            tokio::time::sleep(LONG / 5).await;
            drop(mine.pop());
        };
        let (next, ()) = tokio::join!(places.take(me, Use::Ask, LONG, &Nobody), lets);
        assert!(next.is_ok());
        assert_eq!(began.elapsed(), LONG + LONG / 5);
    }

    /// A mask that goes on for hours takes the place of another mask of a
    /// session, and of nothing else: not of its own person's, and not of
    /// anyone's however many people have as many as they may.
    #[tokio::test(start_paused = true)]
    async fn no_mask_of_a_session_keeps_anything_else_waiting() {
        let places = Places::default();
        let mut masks = Vec::new();
        for n in 1..=9 {
            masks.extend(all(&places, person(n), Use::Stream).await);
        }
        assert_eq!(masks.len(), Use::Stream.most().1);
        // The last of them has none, and waits for one in vain.
        assert!(
            places
                .take(person(9), Use::Stream, LONG, &Nobody)
                .await
                .is_err()
        );
        for of in [Use::Ask, Use::Look] {
            let (one, home) = of.most();
            let mut held = Vec::new();
            for n in 1..=9 {
                let theirs = all(&places, person(n), of).await;
                assert!(theirs.len() <= one);
                held.extend(theirs);
            }
            assert_eq!(held.len(), home, "{of:?}");
        }
        // Nor does what ends keep a mask waiting.
        masks.clear();
        let _asks = all(&places, person(1), Use::Ask).await;
        let mine = all(&places, person(1), Use::Stream).await;
        assert_eq!(mine.len(), Use::Stream.most().0);
    }

    /// What one person does at their most leaves the others more than half,
    /// and all of it fits what the teller serves.
    #[test]
    fn the_places_are_among_those_the_teller_has() {
        let teller = |file: &str, name: &str| {
            let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"));
            let text = std::fs::read_to_string(root.join("../teller/src").join(file)).unwrap();
            let line = text.lines().find(|line| line.starts_with(name)).unwrap();
            let number = line.rsplit("= ").next().unwrap().trim_end_matches(';');
            number.parse::<usize>().unwrap()
        };
        let connections = teller("process.rs", "const MAX_CONNECTIONS:");
        let open_ended = teller("teller.rs", "const MAX_SESSIONS:");
        let most = Use::ALL.map(Use::most);
        assert_eq!(most, [(64, 200), (16, 48), (64, 200)]);
        let (one, home): (usize, usize) = most
            .iter()
            .fold((0, 0), |(one, home), of| (one + of.0, home + of.1));
        assert!(one < home - one);
        assert!(home < connections);
        assert!(Use::Look.most().1 + Use::Stream.most().1 <= open_ended);
        for (one, home) in most {
            assert!(home - one >= one, "{one} of {home}");
        }
    }

    #[tokio::test(start_paused = true)]
    async fn a_place_is_kept_for_as_long_as_what_was_asked_goes_on() {
        let (places, me) = (Places::default(), person(1));
        let mut mine = all(&places, me, Use::Ask).await;
        let is_full = async || {
            places
                .take(me, Use::Ask, Duration::ZERO, &Nobody)
                .await
                .is_err()
        };
        let listed = sanctum::testing::Listed([1, 2].into());
        let mut items = coming(Source::new(listed), mine.pop().unwrap());
        assert_eq!((items.next().await, is_full().await), (Some(1), true));
        assert_eq!((items.next().await, is_full().await), (Some(2), true));
        // Read to its end it keeps nothing, though whoever read it has it.
        assert_eq!((items.next().await, is_full().await), (None, false));
        let listed = sanctum::testing::Listed([1].into());
        let left = coming(Source::new(listed), mine.pop().unwrap());
        drop(left);
        assert!(!is_full().await);
        // Whoever has no place is forgotten as another comes.
        drop((mine, items));
        drop(places.take(person(2), Use::Ask, LONG, &Nobody).await);
        drop(places.take(person(3), Use::Ask, LONG, &Nobody).await);
        assert_eq!(places.people.0.lock().unwrap().len(), 1);
    }

    /// What rests with a place, the first of it the longest. Each gives its
    /// own back as it ends.
    #[derive(Default)]
    struct Resting {
        all: Mutex<Vec<(PersonId, Held)>>,
        ended: Mutex<Vec<PersonId>>,
        more: tokio::sync::Notify,
    }

    impl Resting {
        fn rests(&self, whose: PersonId, held: Held) {
            self.all.lock().unwrap().push((whose, held));
            self.more.notify_waiters();
        }

        fn ended(&self) -> Vec<PersonId> {
            self.ended.lock().unwrap().clone()
        }
    }

    impl Rested for Resting {
        fn gives_way(&self, whose: Option<PersonId>) -> BoxFuture<'_, bool> {
            Box::pin(async move {
                let ends = {
                    let mut all = self.all.lock().unwrap();
                    let its = |it: &(PersonId, Held)| whose.is_none_or(|whose| it.0 == whose);
                    all.iter().position(its).map(|at| all.remove(at))
                };
                let Some((whose, held)) = ends else {
                    return false;
                };
                // Its end takes a while, as one that is written down does.
                tokio::task::yield_now().await;
                self.ended.lock().unwrap().push(whose);
                drop(held);
                true
            })
        }

        fn another(&self) -> BoxFuture<'_, ()> {
            Box::pin(self.more.notified())
        }
    }

    /// One that rests ends for whoever finds no place, and only then: no more
    /// of them than there are who need one. It is their own where theirs are
    /// all taken, and where the home's are, too, though another's has rested
    /// for longer. Only where they have none it is that.
    #[tokio::test(start_paused = true)]
    async fn what_rests_gives_way_to_whoever_finds_no_place() {
        let (places, resting) = (Places::default(), Resting::default());
        let (me, other) = (person(1), person(2));
        let takes = async |whose, within| places.take(whose, Use::Stream, within, &resting).await;
        let (one, home) = Use::Stream.most();
        let mut mine = Vec::new();
        for _ in 1..one {
            mine.push(takes(me, Duration::ZERO).await.ok().unwrap());
        }
        resting.rests(other, takes(other, Duration::ZERO).await.ok().unwrap());
        resting.rests(me, mine.remove(0));
        // There is a place, so nothing ends for it.
        mine.push(takes(me, LONG).await.ok().unwrap());
        assert_eq!(resting.ended(), []);
        mine.push(takes(me, LONG).await.ok().unwrap());
        assert_eq!(resting.ended(), [me]);
        // None of theirs rests any more, and another's is of no use to them.
        let began = Instant::now();
        assert_eq!(takes(me, LONG).await.err(), Some(BUSY));
        assert_eq!((began.elapsed(), resting.ended()), (LONG, vec![me]));

        // One that comes to rest while they wait does. Two who wait for one
        // place are not both given it.
        let rests = async {
            tokio::time::sleep(LONG / 5).await;
            resting.rests(me, mine.pop().unwrap());
        };
        let (one, two, ()) = tokio::join!(takes(me, LONG), takes(me, LONG), rests);
        assert_eq!([one.is_ok(), two.is_ok()], [true, false]);
        assert_eq!(resting.ended(), [me, me]);
        mine.extend(one.ok());

        // The home has none left.
        let mut others = Vec::new();
        for n in 3..=9 {
            others.extend(all(&places, person(n), Use::Stream).await);
        }
        assert_eq!(others.len() + mine.len() + 1, home);
        resting.rests(person(3), others.remove(0));
        // Theirs that rests goes, and then what has rested the longest.
        let last = person(9);
        let theirs = takes(last, LONG).await.ok().unwrap();
        assert_eq!(resting.ended(), [me, me, other]);
        resting.rests(last, theirs);
        let mut theirs = Vec::new();
        for ended in [last, person(3)] {
            theirs.push(takes(last, LONG).await.ok().unwrap());
            assert_eq!(resting.ended().last(), Some(&ended));
        }
        assert_eq!(takes(last, LONG).await.err(), Some(BUSY));
    }

    /// Every file of Opus's that asks the teller does so from a place.
    #[test]
    fn nothing_else_asks_the_teller() {
        fn files(folder: &std::path::Path, found: &mut Vec<std::path::PathBuf>) {
            for file in std::fs::read_dir(folder).unwrap() {
                let path = file.unwrap().path();
                if path.is_dir() {
                    files(&path, found);
                } else {
                    found.push(path);
                }
            }
        }
        let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("src");
        let mut all = Vec::new();
        files(&root, &mut all);
        assert!(all.len() > 80);
        let asks = |path: &std::path::PathBuf| {
            let text = std::fs::read_to_string(path).unwrap();
            let own = text.split("#[cfg(test)]").next().unwrap_or_default();
            let is_a_test_s = path.ends_with("tests.rs") || path.starts_with(root.join("testkit"));
            !is_a_test_s && own.contains(".custody()")
        };
        all.retain(asks);
        assert_eq!(all, [root.join("places.rs")]);
    }
}
