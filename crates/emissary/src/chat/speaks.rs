// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a chat is told: what its person's Aqua answers it, and which cards
//! wait. What the Aqua says to anything its person asked elsewhere is in no
//! stream a chat reads: whoever owns the thread leaves it out.

use std::collections::{BTreeSet, VecDeque};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use prima::chat::{BridgeError, Outbound};
use prima::task::{Canceller, Token};
use prima::{CardId, Class, Seq, StreamName, ThreadRef};
use sanctum::{Caller, Event, Paired, RawSubject, Subscription};
use serde::{Deserialize, Serialize};
use serde_json::value::RawValue;
use tokio::time::sleep;

use super::card::Card;
use super::unanswered;
use super::voice::{Voice, Went, text};
use super::{Backoff, FIRST_RETRY, lock, may_pass, read};
use crate::Home;
use crate::tables::{self, FOLLOWED, Told};

/// One item of `thread.events`, as far as a chat is told of it.
#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
enum Happened {
    Message { author: Author, body: String },
    Turn { state: String, why: Option<String> },
}

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
enum Author {
    Person(serde::de::IgnoredAny),
    Aqua(serde::de::IgnoredAny),
}

/// What a chat is told of `item`: what the Aqua said, that it was stopped, or
/// why it could not answer. What its person wrote there they know.
fn told(item: &RawValue) -> Option<String> {
    match read(item)? {
        Happened::Message {
            author: Author::Aqua(_),
            body,
        } => Some(body),
        Happened::Turn { state, .. } if state == "stopped" => Some("Stopped.".to_owned()),
        Happened::Turn { state, why } if state == "failed" => {
            let says = why.as_deref().and_then(unanswered::says);
            let failed = "Your Aqua could not answer.";
            Some(says.map_or_else(|| failed.to_owned(), |says| format!("{failed} {says}")))
        }
        Happened::Message { .. } | Happened::Turn { .. } => None,
    }
}

/// How many of the last messages of a chat are kept in mind, by the
/// platform's own ids.
const MAX_SENT: usize = 32;

/// What a message said.
#[derive(Clone, Copy)]
enum What {
    /// An item of a thread.
    Item(Told),
    Card(CardId),
}

/// A message the platform took.
struct Sent {
    message: String,
    said: What,
    /// How often the chat's person had written by then.
    wrote: u64,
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
    sent: Mutex<VecDeque<Sent>>,
    /// The cards that wait and that went out to it.
    shown: Mutex<BTreeSet<CardId>>,
}

impl Chat {
    pub(super) fn new(paired: Paired, voice: Voice, ends: Canceller) -> Self {
        Self {
            paired,
            voice,
            ends,
            round: Mutex::new(Token::new().0),
            sent: Mutex::default(),
            shown: Mutex::default(),
        }
    }

    /// Tells the chat what there is, round after round.
    pub(super) async fn speaks(self: Arc<Self>) {
        while !self.voice.over.is_cancelled() {
            let (over, until) = Token::new();
            *lock(&self.round) = over;
            let round = Round {
                chat: self.clone(),
                voice: self.voice.until(&until),
            };
            round.goes().await;
        }
    }

    /// The platform says that it did not deliver `message` after all, since
    /// the chat's person wrote too long ago. It is said again once they
    /// write: how far the chat was told goes back to before it. False where
    /// this chat was sent no such message, or that of it is said anew
    /// already: a platform may say so twice, and late.
    pub(super) async fn unsent(&self, message: &str) -> Result<bool, arca::StoreError> {
        let channel = self.paired.channel;
        let (said, wrote) = {
            let sent = lock(&self.sent);
            let Some(sent) = sent.iter().find(|it| it.message == message) else {
                return Ok(false);
            };
            (sent.said, sent.wrote)
        };
        match said {
            What::Item(Told { thread, seq }) => {
                let store = self.voice.home.sanctum.store();
                let before = Seq(seq.0.saturating_sub(1));
                let on = Told {
                    thread,
                    seq: before,
                };
                tables::untells(store, channel, on).await?;
            }
            What::Card(card) => drop(lock(&self.shown).remove(&card)),
        }
        // All from there on is said anew, each under another id: what is
        // heard later of these says nothing of that.
        let is_anew = |it: &Sent| match (it.said, said) {
            (What::Item(one), What::Item(from)) => one.thread == from.thread && one.seq >= from.seq,
            _ => it.message == message,
        };
        lock(&self.sent).retain(|it| !is_anew(it));
        self.voice.windows.shuts(channel, wrote);
        lock(&self.round).cancel();
        Ok(true)
    }

    fn remembers(&self, sent: Sent) {
        let mut all = lock(&self.sent);
        if all.len() == MAX_SENT {
            all.pop_front();
        }
        all.push_back(sent);
    }
}

/// What a chat reads until something of it is to be said again.
#[derive(Clone)]
struct Round {
    chat: Arc<Chat>,
    /// Over with the round, or the chat.
    voice: Voice,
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
                let tells = self.clone().tells_thread(told, ended);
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

    async fn tells_thread(self, on: Told, passed: Token) {
        #[derive(Serialize)]
        struct Subject {
            thread: ThreadRef,
        }
        let (home, thread) = (&self.voice.home, on.thread);
        let voice = self.voice.until(&passed);
        let _one = home.opened();
        let mut reading = self.reads("thread.events", &Subject { thread }, voice.over.clone());
        reading.after = Some(on.seq);
        let mut kept = on.seq;
        while let Some(Event { seq, data }) = reading.next().await {
            let at = Told { thread, seq };
            if let Some(body) = told(&data) {
                let out = text(self.chat.paired.chat.clone(), body);
                match voice.says(&out).await {
                    Went::Out { message, wrote } => self.chat.remembers(Sent {
                        message,
                        said: What::Item(at),
                        wrote,
                    }),
                    Went::Nowhere => {}
                    // `says` waits where a message goes later.
                    Went::Later | Went::Over => break,
                }
            }
            // Said and then kept: an item is said twice rather than never.
            // One that is not kept is said again after the next opening.
            let store = home.sanctum.store();
            if tables::tells(store, voice.channel, at, kept).await.is_ok() {
                kept = seq;
            }
        }
        if !voice.over.is_cancelled() {
            self.chat.ends.cancel();
        }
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
            // counts once it went out: what the round before has on its way
            // may not, and is shown twice rather than never.
            if lock(&chat.shown).contains(&card.card) {
                continue;
            }
            let shown = card.shown(self.voice.channel, chat.paired.chat.clone());
            match self.shows(&shown).await {
                Went::Out { message, wrote } => {
                    lock(&chat.shown).insert(card.card);
                    chat.remembers(Sent {
                        message,
                        said: What::Card(card.card),
                        wrote,
                    });
                }
                Went::Nowhere => drop(lock(&chat.shown).insert(card.card)),
                // What waited then may be answered by the time its person
                // writes: those that wait still are read anew.
                Went::Later => {
                    if !self.voice.may_write().await {
                        break;
                    }
                    reading.begins_anew();
                }
                Went::Over => break,
            }
        }
        if !self.voice.over.is_cancelled() {
            self.chat.ends.cancel();
        }
    }

    /// Shows a card, if its platform lets the bot write there now.
    async fn shows(&self, card: &Outbound) -> Went {
        if self.voice.windows.of(self.voice.channel).is_shut {
            return Went::Later;
        }
        self.voice.delivers(card).await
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
