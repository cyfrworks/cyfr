// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a chat is told: what its person's Aqua answers it, and which cards
//! wait. What the Aqua says to anything its person asked elsewhere is in no
//! stream a chat reads: whoever owns the thread leaves it out.

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use prima::chat::{BridgeError, Outbound};
use prima::digest::Digest;
use prima::task::{Canceller, Token};
use prima::{CardId, Class, Seq, StreamName, ThreadRef};
use sanctum::{Caller, Event, Paired, RawSubject, Subscription};
use serde::{Deserialize, Serialize};
use serde_json::value::RawValue;
use tokio::sync::mpsc;
use tokio::time::{sleep, timeout};

use super::card::Card;
use super::unanswered;
use super::voice::{NOT_TAKEN, Rest, Voice, Went, text};
use super::{Backoff, FIRST_RETRY, lock, may_pass, read};
use crate::Home;
use crate::tables::{self, FOLLOWED, Heard, Owed, Sent, Told, What, Word};

/// One item of `thread.events`, as far as a chat is told of it.
#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
enum Happened {
    Message {
        author: Author,
        body: String,
    },
    Turn {
        state: String,
        why: Option<String>,
        program: Option<String>,
        says: Option<String>,
    },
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
        Happened::Turn {
            state,
            why,
            program,
            says,
        } if state == "failed" => Some(unanswered::told(
            why.as_deref(),
            program.as_deref(),
            says.as_deref(),
        )),
        Happened::Message { .. } | Happened::Turn { .. } => None,
    }
}

/// How long an item that is there is waited for.
const READ_WITHIN: Duration = Duration::from_secs(30);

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
    /// One more for each message on its way.
    sends: Arc<()>,
}

impl Chat {
    pub(super) fn new(paired: Paired, voice: Voice, ends: Canceller) -> Self {
        Self {
            paired,
            voice,
            ends,
            round: Mutex::new(Token::new().0),
            sends: Arc::default(),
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

    /// Hears the `word` its platform says of `message`. What is lost is owed
    /// to the chat from here on. False where it was sent no such message.
    pub(super) async fn hears(&self, message: &str, word: Word) -> Result<bool, arca::StoreError> {
        let (store, channel) = (self.voice.home.sanctum.store(), self.paired.channel);
        match tables::hears(store, channel, message.to_owned(), word).await? {
            Heard::NotIts => return Ok(false),
            Heard::Nothing => {}
            Heard::Lost { is_notice, wrote } => {
                // Whoever does not get even the notice gets nothing there now.
                if word == Word::Failed || is_notice {
                    self.voice.windows.shuts(channel, wrote);
                }
                lock(&self.round).cancel();
            }
        }
        Ok(true)
    }

    /// Keeps that the chat was told of `said`, but for what it is `owed`, and
    /// what of it went out. It is tried until it is kept, or `voice` is over:
    /// it would be said again otherwise.
    async fn settles(&self, voice: &Voice, said: What, owed: Option<Owed>, sent: Option<Sent>) {
        let store = self.voice.home.sanctum.store();
        let keeps = || tables::tells(store, self.paired.channel, said, owed, sent.clone());
        while keeps().await.is_err() {
            if !voice.waits().await {
                return;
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
            // One that nothing was written in since it was given back follows
            // no thread, and is owed what it was.
            if told == Ok(None) && std::mem::take(&mut owes) {
                let this = self.clone();
                let tells = async move {
                    let _one = this.voice.home.opened();
                    this.tells_owed(&this.voice).await;
                };
                tasks.effect("chat.owed", Box::pin(tells));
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
        // Whether it was just told that there is something: what it missed
        // besides is said with that.
        let mut is_noticed = false;
        if owes {
            match self.tells_owed(&voice).await {
                Some(noticed) => is_noticed = noticed,
                None => return,
            }
        }
        let mut reading = self.reads_thread(on, &voice);
        while let Some(read) = reading.next().await {
            let goes_on = match read {
                Read::Item(Event { seq, data }) => {
                    is_noticed = false;
                    let at = Told { thread, seq };
                    match told(&data) {
                        Some(body) => self.says(&voice, at, body, Owed::Whole).await,
                        None => {
                            let said = What::Item(at);
                            self.chat.settles(&voice, said, None, None).await;
                            Some(())
                        }
                    }
                }
                // It goes on from the end of what it missed, which is kept with
                // what it is told of that: the next opening finds no gap there.
                Read::Gap(through) => {
                    let at = Told {
                        thread,
                        seq: through,
                    };
                    if std::mem::take(&mut is_noticed) {
                        let said = What::Item(at);
                        self.chat.settles(&voice, said, None, None).await;
                        Some(())
                    } else {
                        self.owes_notice(&voice, at).await
                    }
                }
            };
            if goes_on.is_none() {
                break;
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

    /// Tells the chat what it is owed of the items it was told of before, and
    /// whether the notice was all of one that it could be told. None once
    /// `voice` is over.
    async fn tells_owed(&self, voice: &Voice) -> Option<bool> {
        let store = self.voice.home.sanctum.store();
        let owed = loop {
            match tables::owed(store, voice.channel).await {
                Ok(owed) => break owed,
                Err(_) => voice.waits().await.then_some(())?,
            }
        };
        let mut is_noticed = false;
        for (said, owed) in owed {
            let (What::Item(at), Some(owed)) = (said, owed) else {
                continue;
            };
            if owed != Owed::Whole {
                self.says(voice, at, String::new(), Owed::Notice).await?;
                is_noticed = true;
                continue;
            }
            match self.reads_again(at, voice).await {
                Again::Said(body) => {
                    self.says(voice, at, body, owed).await?;
                }
                // It is in CYFR still, or nobody can say what it was.
                Again::Gone => {
                    self.owes_notice(voice, at).await?;
                    is_noticed = true;
                }
                Again::Unknown => {}
            }
        }
        (!voice.over.is_cancelled()).then_some(is_noticed)
    }

    /// What the chat was told of the item `at`, which has been there: it is
    /// not waited for where it is no more.
    async fn reads_again(&self, at: Told, voice: &Voice) -> Again {
        let before = Told {
            seq: Seq(at.seq.0.saturating_sub(1)),
            ..at
        };
        let mut reading = self.reads_thread(before, voice);
        match reading.opens().await {
            Some(Opened::At(opened)) => reading.opened = Some(opened),
            Some(Opened::Gap) => return Again::Gone,
            None => return Again::Unknown,
        }
        match timeout(READ_WITHIN, reading.next()).await {
            Ok(Some(Read::Item(Event { seq, data }))) if seq == at.seq => {
                told(&data).map_or(Again::Gone, Again::Said)
            }
            Ok(Some(_)) | Err(_) => Again::Gone,
            Ok(None) => Again::Unknown,
        }
    }

    /// Tells the chat in the place of the item `at` that there is something,
    /// which is all it is owed from here on. It answers as `says` does.
    async fn owes_notice(&self, voice: &Voice, at: Told) -> Option<()> {
        let owed = Some(Owed::Notice);
        self.chat.settles(voice, What::Item(at), owed, None).await;
        self.says(voice, at, String::new(), Owed::Notice).await
    }

    /// Tells the chat what is `owed` of the item `at`, whose text is `body`,
    /// however long it is until the platform may take it. None once `voice` is
    /// over.
    async fn says(&self, voice: &Voice, at: Told, body: String, mut owed: Owed) -> Option<()> {
        let (said, out) = (What::Item(at), text(self.chat.paired.chat.clone(), body));
        let mut waited = false;
        while voice.may_write().await {
            match self.tells(voice, said, &out, owed).await {
                Next::Done => return Some(()),
                Next::Later(then) => {
                    // The next opening has to know as well.
                    if !waited && then == Owed::Whole {
                        self.chat.settles(voice, said, Some(then), None).await;
                    }
                    (owed, waited) = (then, true);
                }
                Next::Over => return None,
            }
        }
        None
    }

    /// Tells the chat what is `owed` of `said`, which is `out`: that, or, where
    /// its platform does not take it, that there is something. What went out
    /// is never sent again. Once a part of an answer did, the notice is all
    /// that is owed of it; of a card the rest is, which its buttons are in,
    /// for as long as the platform may take that. A platform that takes not
    /// even the notice takes nothing there, as one does whose person has
    /// blocked the bot: what is owed waits until they write.
    async fn tells(&self, voice: &Voice, said: What, out: &Outbound, mut owed: Owed) -> Next {
        let (_one, before) = (self.chat.sends.clone(), owed);
        let platform = self.voice.bridge.platform();
        let digest = Digest::of(platform.text(&out.body, out.link.as_deref()).as_bytes());
        let until = || {
            let now = self.voice.home.sanctum.store().now().0;
            let within = self.voice.bridge.reports_within()?;
            Some(now.saturating_add(within.as_millis() as u64))
        };
        let sent = |taken, messages, wrote| Sent {
            taken,
            messages,
            is_unsure: false,
            is_notice: false,
            wrote,
            until: until(),
        };
        loop {
            let taken = match owed {
                Owed::Whole => 0,
                Owed::Rest { taken, text } if text == digest => taken,
                Owed::Rest { .. } | Owed::Notice => break,
            };
            match voice.delivers(out, taken).await {
                Went::Out {
                    messages,
                    rest: Rest::Missing(why),
                    wrote,
                } if matches!(said, What::Card(_)) && why != BridgeError::Refused => {
                    owed = Owed::Rest {
                        taken: taken + messages.len(),
                        text: digest,
                    };
                    let sent = Some(sent(taken, messages, wrote));
                    self.chat.settles(voice, said, Some(owed), sent).await;
                    if voice.is_shut() {
                        return Next::Later(owed);
                    }
                }
                Went::Out {
                    rest: Rest::Missing(_),
                    ..
                } => owed = Owed::Notice,
                Went::Out {
                    messages,
                    rest,
                    wrote,
                } => {
                    let sent = Sent {
                        is_unsure: rest == Rest::Unknown,
                        ..sent(taken, messages, wrote)
                    };
                    self.chat.settles(voice, said, None, Some(sent)).await;
                    return Next::Done;
                }
                Went::Unknown => {
                    let wrote = voice.windows.of(voice.channel).wrote;
                    let sent = Sent {
                        is_unsure: true,
                        ..sent(taken, Vec::new(), wrote)
                    };
                    self.chat.settles(voice, said, None, Some(sent)).await;
                    return Next::Done;
                }
                Went::Refused { .. } if taken > 0 => owed = Owed::Notice,
                Went::Refused { .. } => break,
                Went::Later => return Next::Later(owed),
                Went::Over => return Next::Over,
            }
        }
        if owed != Owed::Whole && before != Owed::Notice {
            // Kept before the notice goes: that may be a long time yet.
            owed = Owed::Notice;
            self.chat.settles(voice, said, Some(owed), None).await;
        }
        if voice.is_shut() {
            return Next::Later(owed);
        }
        let notice = text(out.chat.clone(), NOT_TAKEN);
        let sent = match voice.delivers(&notice, 0).await {
            Went::Out {
                messages, wrote, ..
            } => Some(Sent {
                is_notice: true,
                ..sent(0, messages, wrote)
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

    /// The cards that wait and that the chat was told of, and what it is still
    /// owed of each. None once the round is over.
    async fn shown(&self) -> Option<BTreeMap<CardId, Option<Owed>>> {
        let (sanctum, channel) = (&self.voice.home.sanctum, self.voice.channel);
        let cards = sanctum.cards();
        loop {
            let read = async {
                let owed = tables::owed(sanctum.store(), channel).await.ok()?;
                let mut shown: BTreeMap<_, _> = owed
                    .into_iter()
                    .filter_map(|(said, owed)| match said {
                        What::Card(card) => Some((card, owed)),
                        What::Item(_) => None,
                    })
                    .collect();
                // Those that were answered while nobody read are listed no
                // more.
                let over = cards.over(shown.keys().copied().collect());
                let over = over.await.ok()?;
                shown.retain(|card, _| !over.contains(card));
                let forgets = tables::forget_cards(sanctum.store(), channel, over);
                forgets.await.ok().map(|()| shown)
            };
            if let Some(shown) = read.await {
                return Some(shown);
            }
            self.voice.waits().await.then_some(())?;
        }
    }

    /// Forgets `card`, which was answered or waits no more.
    async fn forgets(&self, card: CardId) {
        let (store, channel) = (self.voice.home.sanctum.store(), self.voice.channel);
        // One that is not forgotten now is by the next round.
        let _ = tables::forget_cards(store, channel, vec![card]).await;
    }

    async fn tells_cards(self) {
        #[derive(Serialize)]
        struct Subject {}
        let _one = self.voice.home.opened();
        let mut reading = self.reads("system.cards", &Subject {}, self.voice.over.clone());
        let Some(mut shown) = self.shown().await else {
            return;
        };
        while let Some(item) = reading.next().await {
            // Every change of a card is sent again, from wherever it is read:
            // there is no gap in them, and nothing is to be made up for.
            let Read::Item(Event { data, .. }) = item else {
                continue;
            };
            let Some(card) = read::<Card>(&data) else {
                continue;
            };
            if !card.is_for_a_chat() {
                if shown.remove(&card.card).is_some() {
                    self.forgets(card.card).await;
                }
                continue;
            }
            // Each is shown once, however often it changes while it waits. It
            // counts once it went out: what the round before had on its way
            // may not.
            let owed = match shown.get(&card.card) {
                None => Owed::Whole,
                Some(Some(owed)) => *owed,
                Some(None) => continue,
            };
            let next = if self.voice.is_shut() {
                Next::Later(owed)
            } else {
                let chat = self.chat.paired.chat.clone();
                let platform = self.voice.bridge.platform();
                let now = self.voice.home.sanctum.store().now();
                let out = card.shown(platform, self.voice.channel, chat, now);
                let said = What::Card(card.card);
                self.tells(&self.voice, said, &out, owed).await
            };
            match next {
                Next::Done => drop(shown.insert(card.card, None)),
                // What waited then may be answered by the time its person
                // writes: those that wait still are read anew.
                Next::Later(then) => {
                    if then != Owed::Whole {
                        shown.insert(card.card, Some(then));
                    }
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

/// What a chat was told of an item, as it is looked for again.
enum Again {
    Said(String),
    /// It is further back than its thread is read, or is there no more.
    Gone,
    /// The chat may not read it now.
    Unknown,
}

/// What comes next of a stream.
enum Read {
    Item(Event<Arc<RawValue>>),
    /// More has happened since than is sent again: what comes next is from as
    /// far back as it goes, which is after this place.
    Gap(Seq),
}

/// A stream as it was opened from its place.
enum Opened {
    At(Subscription),
    Gap,
}

/// A stream a chat reads for its person, opened again whenever it breaks
/// off and for as long as they may read it.
struct Reading {
    home: Arc<Home>,
    caller: Caller,
    name: &'static str,
    subject: Option<Arc<RawValue>>,
    /// The last item that was read, or the place it goes on after.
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
    async fn next(&mut self) -> Option<Read> {
        let (mut wait, mut is_gap) = (Duration::ZERO, false);
        loop {
            if self.opened.is_none() {
                tokio::select! {
                    () = self.over.cancelled() => return None,
                    () = sleep(wait) => {}
                }
                match self.opens().await? {
                    Opened::At(opened) => {
                        let from = opened.items.from();
                        self.opened = Some(opened);
                        if let Some(from) = from.filter(|_| std::mem::take(&mut is_gap)) {
                            self.after = Some(from);
                            return Some(Read::Gap(from));
                        }
                    }
                    Opened::Gap => {
                        (self.after, is_gap, wait) = (None, true, Duration::ZERO);
                        continue;
                    }
                }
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
                    return Some(Read::Item(item));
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
    async fn opens(&mut self) -> Option<Opened> {
        let gate = self.home.sanctum.gate();
        let (after, mut backoff) = (self.after, Backoff::new());
        loop {
            let subject = RawSubject(self.subject.clone()?);
            let name = StreamName::declared(self.name);
            let opened = tokio::select! {
                () = self.over.cancelled() => return None,
                opened = gate.subscribe(&self.caller, name, subject, after) => opened,
            };
            let wait = match opened {
                Ok(opened) => return Some(Opened::At(opened)),
                Err(why) if why.class == Class::Stale && after.is_some() => {
                    return Some(Opened::Gap);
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
