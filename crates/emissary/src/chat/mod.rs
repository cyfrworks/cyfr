// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The chat gateway: one contract with every chat platform.
//!
//! A chat is paired with one person, and what is written there is theirs to
//! their own Aqua. The gateway reads what comes to each bot, once however
//! many chats are paired through it, has Sanctum say whose it is and calls
//! what that person may call, as any other surface does. It keeps how far
//! each bot was read and each chat was told, and nothing that was said.

mod bot;
mod card;
mod held;
mod push;
mod sends;
mod socket;
mod speaks;
mod unanswered;
mod voice;

use std::collections::{BTreeMap, HashMap};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};
use std::time::Duration;

use prima::chat::{BridgeError, ChatBridge, Platform};
use prima::task::{Canceller, Token};
use prima::{Class, EntryId, StandingId};
use sanctum::{CHANNELS, Channel, Paired};
use serde::de::DeserializeOwned;
use serde_json::value::RawValue;
use tokio::sync::{Semaphore, watch};
use tokio::time::sleep;

use crate::{Home, tables};
use bot::Bot;
use speaks::Chat;
use voice::{MAX_ASIDES, Voice};

/// How often the gateway looks which chats there are, when nothing told it
/// that they changed.
const LOOK_AGAIN: Duration = Duration::from_secs(30);
/// How long a chat that failed waits before it is tried again: twice as long
/// each time, and the most where its platform refuses its bot. Discord takes
/// a bot's token away that signs in anew more than a thousand times a day,
/// so the longest wait allows for fewer.
const FIRST_RETRY: Duration = Duration::from_secs(1);
const LAST_RETRY: Duration = Duration::from_secs(2 * 60);
const REFUSED_RETRY: Duration = Duration::from_secs(5 * 60);
/// How long a connection to a platform lasts at the least that was any good.
/// What ends sooner and took no message is one more failure, whatever its
/// platform said of it: the next wait is longer still.
const HEALTHY: Duration = Duration::from_secs(5 * 60);

pub(crate) struct Gateway {
    home: Arc<Home>,
    bridges: Vec<Arc<dyn ChatBridge>>,
    windows: Arc<Windows>,
    rights: Arc<Rights>,
    bots: Mutex<HashMap<BotId, Kept<Bot>>>,
    chats: Mutex<BTreeMap<StandingId, Kept<Chat>>>,
}

/// What the gateway keeps going.
struct Kept<T> {
    it: Arc<T>,
    over: Canceller,
    /// Whether whoever keeps it going is still there.
    alive: Weak<()>,
}

impl<T> Kept<T> {
    /// Whether it goes on. One that is not `wanted` any more is ended here,
    /// and one that ended by itself is begun anew by whoever keeps it.
    fn stays(&self, wanted: bool) -> bool {
        if !wanted {
            self.over.cancel();
        }
        wanted && self.alive.strong_count() > 0
    }
}

/// A bot, and the platform it is one of.
type BotId = (Platform, EntryId);

impl Gateway {
    pub(crate) fn new(home: Arc<Home>, bridges: Vec<Box<dyn ChatBridge>>) -> Self {
        let windows = Arc::new(Windows::new(home.sanctum.store().now().0));
        Self {
            home,
            bridges: bridges.into_iter().map(Arc::from).collect(),
            windows,
            rights: Arc::default(),
            bots: Mutex::default(),
            chats: Mutex::default(),
        }
    }

    /// Reads each bot for as long as a chat is paired through it or waits to
    /// be, and tells each chat that is paired, until the home takes nothing
    /// new.
    pub(crate) async fn run(self: Arc<Self>) {
        let (sanctum, closing) = (&self.home.sanctum, self.home.closing());
        let mut changed = sanctum.store().signal(CHANNELS);
        let _carries = Carries(&self);
        while !closing.is_cancelled() {
            // Marked as seen before the rows are read.
            changed.borrow_and_update();
            if let Ok(live) = sanctum.channels().live().await {
                self.keeps(live).await;
            }
            tokio::select! {
                () = closing.cancelled() => {}
                _ = changed.changed() => {}
                () = sleep(LOOK_AGAIN) => {}
            }
        }
    }

    fn bridge(&self, of: Platform) -> Option<&Arc<dyn ChatBridge>> {
        self.bridges.iter().find(|it| it.platform() == of)
    }

    /// Has what is kept going be what `live` needs, and no more.
    async fn keeps(&self, live: Vec<Channel>) {
        let mut by_bot: HashMap<BotId, Vec<StandingId>> = HashMap::new();
        for channel in &live {
            let bot = (channel.platform, channel.bot);
            by_bot.entry(bot).or_default().push(channel.channel);
        }
        let paired = |id: &StandingId| {
            live.iter()
                .any(|it| it.channel == *id && it.paired.is_some())
        };
        // First of all, so that nothing more is said by one that ended.
        self.rights
            .keeps(|id| live.iter().any(|it| it.channel == *id));
        lock(&self.bots).retain(|bot, it| it.stays(by_bot.contains_key(bot)));
        lock(&self.chats).retain(|channel, it| it.stays(paired(channel)));
        self.windows.keeps(paired);
        // What is left of one that is gone is looked for again. A chat that is
        // paused is not gone: it goes on where it was once it is given back.
        let known = by_bot.keys().map(|(_, bot)| *bot).collect();
        let store = self.home.sanctum.store();
        let mut ended = tables::chats(store).await.unwrap_or_default();
        ended.retain(|id| !live.iter().any(|it| it.channel == *id));
        if !ended.is_empty() {
            // Whichever cannot be asked about now are kept until they can.
            let asked = self.home.sanctum.channels().ended(ended).await;
            ended = asked.unwrap_or_default();
        }
        let _ = tables::forget_all_but(store, known, ended).await;

        let mut bots = lock(&self.bots);
        for (id, channels) in by_bot {
            if let Some(kept) = bots.get(&id) {
                kept.it.goes_by(channels);
            } else if let Some(bridge) = self.bridge(id.0) {
                bots.insert(id, self.reads(id.1, bridge.clone(), channels));
            }
        }
        let mut chats = lock(&self.chats);
        for Channel {
            channel,
            platform,
            paired,
            ..
        } in live
        {
            if let (Some(paired), Some(bridge)) = (paired, self.bridge(platform))
                && !chats.contains_key(&channel)
            {
                chats.insert(channel, self.tells(paired, bridge.clone()));
            }
        }
    }

    fn voice(&self, bridge: Arc<dyn ChatBridge>, channel: StandingId, over: Token) -> Voice {
        Voice {
            home: self.home.clone(),
            bridge,
            windows: self.windows.clone(),
            rights: self.rights.clone(),
            asides: Arc::new(Semaphore::new(MAX_ASIDES)),
            channel,
            over,
        }
    }

    fn reads(
        &self,
        bot: EntryId,
        bridge: Arc<dyn ChatBridge>,
        channels: Vec<StandingId>,
    ) -> Kept<Bot> {
        let (over, ended) = Token::new();
        // Whoever it speaks for is said each time it does.
        let voice = self.voice(bridge, channels[0], ended.or(&self.home.closing()));
        let it = Arc::new(Bot::new(voice, bot, channels));
        let alive = self.goes_on("chat.bot", it.clone().hears());
        Kept { it, over, alive }
    }

    fn tells(&self, paired: Paired, bridge: Arc<dyn ChatBridge>) -> Kept<Chat> {
        let ((over, ended), (ends, right_ended)) = (Token::new(), Token::new());
        let over_with = ended.or(&self.home.closing()).or(&right_ended);
        let voice = self.voice(bridge, paired.channel, over_with);
        let it = Arc::new(Chat::new(paired, voice, ends));
        let alive = self.goes_on("chat.out", it.clone().speaks());
        Kept { it, over, alive }
    }

    /// Begins `work` as a task the home waits for as it closes, and answers
    /// what is there for as long as it goes on.
    fn goes_on(
        &self,
        name: &'static str,
        work: impl Future<Output = ()> + Send + 'static,
    ) -> Weak<()> {
        let there = Arc::new(());
        let (alive, one) = (Arc::downgrade(&there), self.home.opened());
        let work = async move {
            work.await;
            drop((there, one));
        };
        self.home.tasks.effect(name, Box::pin(work));
        alive
    }
}

/// The gateway, for as long as it is run. Whatever it keeps going ends with
/// that, however that ends.
struct Carries<'a>(&'a Gateway);

impl Drop for Carries<'_> {
    fn drop(&mut self) {
        for (_, it) in lock(&self.0.bots).drain() {
            it.over.cancel();
        }
        for it in std::mem::take(&mut *lock(&self.0.chats)).values() {
            it.over.cancel();
        }
        self.0.rights.keeps(|_| false);
    }
}

/// The right of each channel to be spoken for, for as long as it is carried.
/// Whatever goes out by one ends with it, a message on its way above all.
#[derive(Default)]
struct Rights(Mutex<HashMap<StandingId, (Canceller, Token)>>);

impl Rights {
    /// Cancelled once `channel` is carried no more. One that is given back is
    /// carried by another right.
    fn of(&self, channel: StandingId) -> Token {
        let mut all = lock(&self.0);
        all.entry(channel).or_insert_with(Token::new).1.clone()
    }

    /// Ends those of every channel but the ones that are `there`.
    fn keeps(&self, there: impl Fn(&StandingId) -> bool) {
        lock(&self.0).retain(|channel, (right, _)| {
            let stays = there(channel);
            if !stays {
                right.cancel();
            }
            stays
        });
    }
}

/// Whether a bot may write in each chat now. A platform may let it only for
/// a while after its person wrote: what is to be said past that waits here
/// until they do.
struct Windows {
    of: watch::Sender<HashMap<StandingId, Window>>,
    /// The last time anyone wrote, by one count for every chat. It begins with
    /// the time of this opening: one that outlasts an earlier one, with a
    /// message, is none of this.
    counted: AtomicU64,
    began: u64,
}

#[derive(Clone, Copy)]
struct Window {
    /// When its person wrote last, as it was counted.
    wrote: u64,
    is_shut: bool,
}

impl Windows {
    fn new(began: u64) -> Self {
        Self {
            of: watch::Sender::default(),
            counted: AtomicU64::new(began),
            began,
        }
    }

    const fn begun(&self) -> Window {
        Window {
            wrote: self.began,
            is_shut: false,
        }
    }

    /// Forgets every chat but those that are `there`.
    fn keeps(&self, there: impl Fn(&StandingId) -> bool) {
        self.of.send_if_modified(|all| {
            all.retain(|channel, _| there(channel));
            false
        });
    }

    fn of(&self, channel: StandingId) -> Window {
        let of = self.of.borrow().get(&channel).copied();
        of.unwrap_or(self.begun())
    }

    /// The person of `channel` wrote there.
    fn opens(&self, channel: StandingId) {
        self.of.send_modify(|all| {
            let window = all.entry(channel).or_insert(self.begun());
            window.wrote = self.counted.fetch_add(1, Ordering::Relaxed) + 1;
            window.is_shut = false;
        });
    }

    /// The platform took no message there that was sent when its person had
    /// written last at `wrote`. If they wrote since, that says nothing of now.
    fn shuts(&self, channel: StandingId, wrote: u64) {
        self.of.send_modify(|all| {
            let window = all.entry(channel).or_insert(self.begun());
            window.is_shut |= window.wrote == wrote;
        });
    }

    /// Waits until a bot may write in `channel`.
    async fn opened(&self, channel: StandingId) {
        let mut all = self.of.subscribe();
        let is_open = |all: &HashMap<_, Window>| !all.get(&channel).is_some_and(|it| it.is_shut);
        // It ends with the gateway alone, which whoever waits here has.
        let _ = all.wait_for(is_open).await;
    }
}

/// The wait after a failure, and the one after that.
struct Backoff(Duration);

impl Backoff {
    const fn new() -> Self {
        Self(FIRST_RETRY)
    }

    fn after(&mut self, why: BridgeError) -> Duration {
        if why == BridgeError::Unauthorized {
            return REFUSED_RETRY;
        }
        let wait = self.0;
        self.0 = (self.0 * 2).min(LAST_RETRY);
        wait
    }
}

/// For how long a platform sends again what was not taken: Meta for seven days,
/// and no other for as long. It is well within what the key of a message is kept
/// for.
const REPEATS_FOR_MS: u64 = 7 * 24 * 60 * 60 * 1_000;

/// Whether the same call may well be taken a little later.
fn may_pass(class: Class) -> bool {
    matches!(
        class,
        Class::Unavailable | Class::Timeout | Class::NotOwner | Class::RateLimited
    )
}

/// What `answer` spells, as far as this folder reads it.
fn read<T: DeserializeOwned>(answer: &RawValue) -> Option<T> {
    serde_json::from_str(answer.get()).ok()
}

fn lock<T>(held: &Mutex<T>) -> MutexGuard<'_, T> {
    held.lock().unwrap_or_else(PoisonError::into_inner)
}
