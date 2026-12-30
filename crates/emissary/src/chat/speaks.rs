// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a chat is told: what its person's Aqua answers it, and which cards
//! wait. What the Aqua says to anything its person asked elsewhere is in no
//! stream a chat reads: whoever owns the thread leaves it out.

use std::collections::{BTreeMap, VecDeque};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use prima::chat::{BridgeError, Outbound};
use prima::task::{Canceller, Token};
use prima::{CardId, Class, Seq, StreamName, ThreadRef};
use sanctum::{Caller, Event, Paired, RawSubject, Subscription};
use serde::{Deserialize, Serialize};
use serde_json::value::RawValue;
use tokio::sync::mpsc;
use tokio::time::sleep;

use super::card::Card;
use super::voice::{NOT_TAKEN, Rest, Voice, Went, text};
use super::{Backoff, FIRST_RETRY, lock, may_pass, read};
use crate::Home;
use crate::tables::{self, FOLLOWED, Owed, Told};

/// One item of `thread.events`, as far as a chat is told of it.
#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
enum Happened {
    Message { author: Author, body: String },
    Turn { state: String },
}

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
enum Author {
    Person(serde::de::IgnoredAny),
    Aqua(serde::de::IgnoredAny),
}

/// What a chat is told of `item`: what the Aqua said, and that it was
/// stopped or could not. What its person wrote there they know.
fn told(item: &RawValue) -> Option<String> {
    match read(item)? {
        Happened::Message {
            author: Author::Aqua(_),
            body,
        } => Some(body),
        Happened::Turn { state } if state == "stopped" => Some("Stopped.".to_owned()),
        Happened::Turn { state } if state == "failed" => {
            Some("Your Aqua could not answer.".to_owned())
        }
        Happened::Message { .. } | Happened::Turn { .. } => None,
    }
}

/// How many of the last things a chat was told are kept in mind, by the
/// platform's own ids of the messages they went in.
const MAX_SENT: usize = 32;

/// What a chat is told of.
#[derive(Clone, Copy, PartialEq, Eq)]
enum What {
    /// An item of a thread.
    Item(Told),
    Card(CardId),
}

/// What the platform took of a thing the chat is told of.
struct Sent {
    said: What,
    /// Its own ids of the messages of that it has not said to be lost.
    messages: Vec<String>,
    /// Whether nothing of it reached anyone if those did not, and it can be
    /// said again once the chat's person writes.
    is_whole: bool,
    /// Whether it was the notice in its place.
    is_notice: bool,
    /// How often the chat's person had written by then.
    wrote: u64,
}

/// Why a message the platform had taken did not reach the chat.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Lost {
    /// Its person wrote too long ago. It is taken once they write again.
    ForNow,
    ForGood,
}

/// What is left to do of what a chat is told.
enum Next {
    Done,
    /// What it is owed, once its person writes again.
    Later(Owed),
    Over,
}

/// One chat that is paired, while it is told what its person's Aqua says.
pub(super) struct Chat {
    paired: Paired,
    voice: Voice,
    /// Ends it once its right to read has ended. One that is given it back is
    /// begun anew.
    ends: Canceller,
    /// Ends one round of reading, and begins the next from what is kept.
    round: Mutex<Canceller>,
    /// Held while what came of a message is kept, so that what its platform
    /// says of it later is heard after that.
    sent: tokio::sync::Mutex<VecDeque<Sent>>,
    /// One more for each message on its way.
    sends: Arc<()>,
    /// The cards that wait and that it was told of, and what it is still owed
    /// of each.
    shown: Mutex<BTreeMap<CardId, Option<Owed>>>,
}

impl Chat {
    pub(super) fn new(paired: Paired, voice: Voice, ends: Canceller) -> Self {
        Self {
            paired,
            voice,
            ends,
            round: Mutex::new(Token::new().0),
            sent: tokio::sync::Mutex::default(),
            sends: Arc::default(),
            shown: Mutex::default(),
        }
    }

    /// Tells the chat what there is, round after round.
    pub(super) async fn speaks(self: Arc<Self>) {
        while !self.voice.over.is_cancelled() {
            let (over, until) = Token::new();
            *lock(&self.round) = over;
            let (there, mut gone) = mpsc::channel(1);
            let round = Round {
                chat: self.clone(),
                voice: self.voice.until(&until),
                _there: there,
            };
            round.goes().await;
            // What was on its way is known to have come to something before
            // anything more is said.
            gone.recv().await;
        }
    }

    /// Whether a message is on its way there, whose id nobody knows yet.
    pub(super) fn sends(&self) -> bool {
        Arc::strong_count(&self.sends) > 1
    }

    /// The platform says that it did not deliver `message` after all. What
    /// that was of is owed to the chat: all of it, once its person writes,
    /// where nothing of it reached them and that is why, and otherwise the
    /// notice. False where this chat was sent no such message, or that is
    /// known already: a platform may say so twice, and late.
    pub(super) async fn loses(&self, message: &str, lost: Lost) -> Result<bool, arca::StoreError> {
        let mut all = self.sent.lock().await;
        let is_it = |it: &Sent| it.messages.iter().any(|one| one == message);
        let Some(at) = all.iter().position(is_it) else {
            return Ok(false);
        };
        let sent = &mut all[at];
        let is_answered = match sent.said {
            What::Item(_) => false,
            What::Card(card) => !lock(&self.shown).contains_key(&card),
        };
        if is_answered {
            all.remove(at);
            return Ok(true);
        }
        let is_whole = sent.is_whole && lost == Lost::ForNow;
        let owed = if is_whole && sent.messages.len() == 1 {
            Owed::Whole
        } else {
            Owed::Notice
        };
        self.keeps(sent.said, Some(owed)).await?;
        // Whoever does not get even the notice gets nothing there now.
        if lost == Lost::ForNow || sent.is_notice {
            self.voice.windows.shuts(self.paired.channel, sent.wrote);
        }
        sent.is_whole = is_whole;
        sent.messages.retain(|it| it != message);
        if sent.messages.is_empty() {
            all.remove(at);
        }
        lock(&self.round).cancel();
        Ok(true)
    }

    /// Keeps that the chat was told of `said`, but for what it is `owed`.
    async fn keeps(&self, said: What, owed: Option<Owed>) -> Result<(), arca::StoreError> {
        match (said, owed) {
            (What::Item(at), owed) => {
                let store = self.voice.home.sanctum.store();
                tables::tells(store, self.paired.channel, at, owed).await?;
            }
            // It is shown again as one it was never told of.
            (What::Card(card), Some(Owed::Whole)) => drop(lock(&self.shown).remove(&card)),
            (What::Card(card), owed) => drop(lock(&self.shown).insert(card, owed)),
        }
        Ok(())
    }

    /// The same once it was said, with what went out of it: it is tried until
    /// it is kept, or `voice` is over, as it would be said again.
    async fn settles(&self, voice: &Voice, said: What, owed: Option<Owed>, sent: Option<Sent>) {
        let mut all = self.sent.lock().await;
        // Whatever becomes of what went out of it before, there is no more
        // to do about it.
        all.retain(|it| it.said != said);
        if let Some(sent) = sent {
            if all.len() == MAX_SENT {
                all.pop_front();
            }
            all.push_back(sent);
        }
        while self.keeps(said, owed).await.is_err() {
            tokio::select! {
                () = voice.over.cancelled() => return,
                () = sleep(FIRST_RETRY) => {}
            }
        }
    }
}

/// What a chat reads until something of it is to be said again.
#[derive(Clone)]
struct Round {
    chat: Arc<Chat>,
    /// Over with the round, or the chat.
    voice: Voice,
    /// Gone once nothing goes on of it.
    _there: mpsc::Sender<()>,
}

impl Round {
    /// Tells the chat what its person's Aqua says in the thread they wrote in
    /// last from there, and which cards wait for them.
    async fn goes(self) {
        let tasks = &self.voice.home.tasks;
        let store = self.voice.home.sanctum.store();
        tasks.effect("chat.cards", Box::pin(self.clone().tells_cards()));

        // A turn that began before its day ended answers in that day's
        // thread, though its person has written in the next one's since. So
        // the one before is read too.
        let (mut before, mut last) = (None::<Canceller>, None::<Canceller>);
        let (mut followed, mut read) = (store.signal(FOLLOWED), None);
        let mut owes = true;
        loop {
            // Marked as seen before the row is read.
            followed.borrow_and_update();
            let told = tables::told(store, self.voice.channel).await;
            if let Ok(Some(told)) = told
                && read != Some(told.thread)
            {
                read = Some(told.thread);
                let (over, ended) = Token::new();
                if let Some(oldest) = std::mem::replace(&mut before, last.replace(over)) {
                    oldest.cancel();
                }
                let owes = std::mem::take(&mut owes);
                let tells = self.clone().tells_thread(told, owes, ended);
                tasks.effect("chat.thread", Box::pin(tells));
            }
            let unread = told.is_err();
            tokio::select! {
                () = self.voice.over.cancelled() => return,
                _ = followed.changed() => {}
                () = sleep(FIRST_RETRY), if unread => {}
            }
        }
    }

    /// Tells the chat what is said in the thread of `on` after that, and
    /// first what it `owes` it.
    async fn tells_thread(self, on: Told, owes: bool, passed: Token) {
        let (home, thread) = (&self.voice.home, on.thread);
        let voice = self.voice.until(&passed);
        let _one = home.opened();
        if owes && !self.tells_owed(&voice).await {
            return;
        }
        let mut reading = self.reads_thread(on, &voice);
        while let Some(Event { seq, data }) = reading.next().await {
            let at = Told { thread, seq };
            match told(&data) {
                Some(body) => {
                    if !self.says(&voice, at, body, Owed::Whole).await {
                        break;
                    }
                }
                None => {
                    let said = What::Item(at);
                    self.chat.settles(&voice, said, None, None).await;
                }
            }
        }
        if !voice.over.is_cancelled() {
            self.chat.ends.cancel();
        }
    }

    /// The thread of `after`, from the item after that on.
    fn reads_thread(&self, after: Told, voice: &Voice) -> Reading {
        #[derive(Serialize)]
        struct Subject {
            thread: ThreadRef,
        }
        let thread = after.thread;
        let mut reading = self.reads("thread.events", &Subject { thread }, voice.over.clone());
        reading.after = Some(after.seq);
        reading
    }

    /// Tells the chat what it is owed of what it was told before. False once
    /// `voice` is over.
    async fn tells_owed(&self, voice: &Voice) -> bool {
        let store = self.voice.home.sanctum.store();
        let owed = loop {
            if let Ok(owed) = tables::owed(store, voice.channel).await {
                break owed;
            }
            tokio::select! {
                () = voice.over.cancelled() => return false,
                () = sleep(FIRST_RETRY) => {}
            }
        };
        for (at, owed) in owed {
            let body = match owed {
                Owed::Notice => String::new(),
                Owed::Whole => match self.reads_again(at, voice).await {
                    Some(Some(body)) => body,
                    // There is no such item any more.
                    Some(None) => {
                        let said = What::Item(at);
                        self.chat.settles(voice, said, None, None).await;
                        continue;
                    }
                    // Whether its thread is there still is not known.
                    None => continue,
                },
            };
            if !self.says(voice, at, body, owed).await {
                return false;
            }
        }
        !voice.over.is_cancelled()
    }

    /// What the chat was told of the item `at`, if that is there still. None
    /// where it cannot be read.
    async fn reads_again(&self, at: Told, voice: &Voice) -> Option<Option<String>> {
        let before = Told {
            seq: Seq(at.seq.0.saturating_sub(1)),
            ..at
        };
        let mut reading = self.reads_thread(before, voice);
        while let Some(Event { seq, data }) = reading.next().await {
            if seq >= at.seq {
                return Some(told(&data).filter(|_| seq == at.seq));
            }
        }
        None
    }

    /// Tells the chat what is `owed` of the item `at`, whose text is `body`,
    /// however long it is until the platform may take it. False once `voice`
    /// is over.
    async fn says(&self, voice: &Voice, at: Told, body: String, mut owed: Owed) -> bool {
        let out = text(self.chat.paired.chat.clone(), body);
        while voice.may_write().await {
            match self.tells(voice, What::Item(at), &out, owed).await {
                Next::Done => return true,
                Next::Later(then) => owed = then,
                Next::Over => return false,
            }
        }
        false
    }

    /// Tells the chat what is `owed` of `said`, which is `out`: that, or, where
    /// its platform does not take it, that there is something. What went out
    /// is never sent again: once a part of it did, the notice is all that is
    /// owed. A platform that takes neither takes nothing there, as one does
    /// whose person has blocked the bot: what is owed waits until they write.
    async fn tells(&self, voice: &Voice, said: What, out: &Outbound, mut owed: Owed) -> Next {
        let _one = self.chat.sends.clone();
        if owed == Owed::Whole {
            match voice.delivers(out).await {
                // Kept before the notice goes: that may be a long time yet.
                Went::Out {
                    rest: Rest::Missing,
                    ..
                } => {
                    owed = Owed::Notice;
                    self.chat.settles(voice, said, Some(owed), None).await;
                }
                Went::Out {
                    messages,
                    rest,
                    wrote,
                } => {
                    let sent = Sent {
                        said,
                        messages,
                        is_whole: rest == Rest::Out,
                        is_notice: false,
                        wrote,
                    };
                    self.chat.settles(voice, said, None, Some(sent)).await;
                    return Next::Done;
                }
                Went::Unknown => {
                    self.chat.settles(voice, said, None, None).await;
                    return Next::Done;
                }
                Went::Refused { .. } => {}
                Went::Later => return Next::Later(owed),
                Went::Over => return Next::Over,
            }
        }
        if voice.is_shut() {
            return Next::Later(owed);
        }
        let notice = text(out.chat.clone(), NOT_TAKEN);
        let sent = match voice.delivers(&notice).await {
            Went::Out {
                messages, wrote, ..
            } => Some(Sent {
                said,
                messages,
                is_whole: false,
                is_notice: true,
                wrote,
            }),
            Went::Unknown => None,
            Went::Refused { wrote } => {
                voice.windows.shuts(voice.channel, wrote);
                return Next::Later(owed);
            }
            Went::Later => return Next::Later(owed),
            Went::Over => return Next::Over,
        };
        self.chat.settles(voice, said, None, sent).await;
        Next::Done
    }

    async fn tells_cards(self) {
        #[derive(Serialize)]
        struct Subject {}
        let _one = self.voice.home.opened();
        let mut reading = self.reads("system.cards", &Subject {}, self.voice.over.clone());
        let chat = &self.chat;
        while let Some(Event { data, .. }) = reading.next().await {
            let Some(card) = read::<Card>(&data) else {
                continue;
            };
            if !card.is_for_a_chat() {
                lock(&chat.shown).remove(&card.card);
                continue;
            }
            // Each is shown once, however often it changes while it waits. It
            // counts once it went out: what the round before had on its way
            // may not.
            let owed = match lock(&chat.shown).get(&card.card) {
                None => Owed::Whole,
                Some(Some(owed)) => *owed,
                Some(None) => continue,
            };
            let next = if self.voice.is_shut() {
                Next::Later(owed)
            } else {
                let shown = card.shown(self.voice.channel, chat.paired.chat.clone());
                let said = What::Card(card.card);
                self.tells(&self.voice, said, &shown, owed).await
            };
            match next {
                Next::Done => {}
                // What waited then may be answered by the time its person
                // writes: those that wait still are read anew.
                Next::Later(_) => {
                    if !self.voice.may_write().await {
                        break;
                    }
                    reading.begins_anew();
                }
                Next::Over => break,
            }
        }
        if !self.voice.over.is_cancelled() {
            self.chat.ends.cancel();
        }
    }

    fn reads(&self, name: &'static str, subject: &impl Serialize, over: Token) -> Reading {
        Reading {
            home: self.voice.home.clone(),
            caller: self.chat.paired.caller.clone(),
            name,
            subject: serde_json::value::to_raw_value(subject).ok().map(Arc::from),
            after: None,
            opened: None,
            over,
        }
    }
}

/// A stream a chat reads for its person, opened again whenever it breaks
/// off and for as long as they may read it.
struct Reading {
    home: Arc<Home>,
    caller: Caller,
    name: &'static str,
    subject: Option<Arc<RawValue>>,
    /// The last item that was read.
    after: Option<Seq>,
    opened: Option<Subscription>,
    over: Token,
}

impl Reading {
    /// Forgets how far it was read.
    fn begins_anew(&mut self) {
        (self.after, self.opened) = (None, None);
    }

    /// The next item in order. None once the chat is over or its right has
    /// ended: nothing is handed out after.
    async fn next(&mut self) -> Option<Event<Arc<RawValue>>> {
        let mut wait = Duration::ZERO;
        loop {
            if self.opened.is_none() {
                tokio::select! {
                    () = self.over.cancelled() => return None,
                    () = sleep(wait) => {}
                }
                self.opened = Some(self.opens().await?);
            }
            let opened = self.opened.as_mut()?;
            let item = tokio::select! {
                biased;
                () = self.over.cancelled() => return None,
                () = opened.ends.revoked.cancelled() => return None,
                item = opened.items.next() => item,
            };
            match item {
                Some(item) if self.after.is_none_or(|after| item.seq > after) => {
                    self.after = Some(item.seq);
                    return Some(item);
                }
                // Read before it broke off.
                Some(_) => {}
                None => (self.opened, wait) = (None, FIRST_RETRY),
            }
        }
    }

    /// Opens the stream from after the last item that was read, trying again
    /// while the home cannot say. None once the chat is over, or may not
    /// read it.
    async fn opens(&mut self) -> Option<Subscription> {
        let gate = self.home.sanctum.gate();
        let (mut after, mut backoff) = (self.after, Backoff::new());
        loop {
            let subject = RawSubject(self.subject.clone()?);
            let name = StreamName::declared(self.name);
            let opened = tokio::select! {
                () = self.over.cancelled() => return None,
                opened = gate.subscribe(&self.caller, name, subject, after) => opened,
            };
            let wait = match opened {
                Ok(opened) => return Some(opened),
                // More has happened since than is sent again: from as far
                // back as it goes.
                Err(why) if why.class == Class::Stale && after.is_some() => {
                    after = None;
                    continue;
                }
                Err(why) if may_pass(why.class) => backoff.after(BridgeError::Unavailable),
                Err(_) => return None,
            };
            tokio::select! {
                () = self.over.cancelled() => return None,
                () = sleep(wait) => {}
            }
        }
    }
}
