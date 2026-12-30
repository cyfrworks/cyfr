// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What is offered in a shared thread: copies made as they are offered, at
//! the cost of whoever offers them, to one person who sits there too.
//!
//! Where a turn offers, its person is asked before anything is copied, and
//! only about what there is room for (`Files::offer`). It is decided once
//! more by the transaction that makes the offer, of the very bytes that were
//! copied (`cleared`).
//!
//! An offer is its two people's, for as long as both sit where it was made.
//! Each reaches it by their own seat, and every statement asks for one of the
//! two. It ends once, by one statement that lets its copies go whoever ends
//! it (`ends`), and with either's seat where nobody else does (`LostSeats`).
//! Which seats those were is told by the thread's revision and by no clock:
//! whoever left and is back sits there anew.

use std::sync::Arc;

use arca::{
    BlobRef, Blobs, Charge, Consumer, ConsumerSpec, Delivered, HolderId, Lane, Params, Reaction,
    Record, Row, ScopedRead, ScopedTx, SeatCheck, SharedTx, StandingRev, StoreError, Tx, Value,
    WriteTx,
};
use prima::digest::Digest;
use prima::flow::Widening;
use prima::json::object;
use prima::{
    AthanorId, CardId, Class, OfferId, PersonId, Reason, Refusal, Revision, ScopeId, ScopeSet,
    SharedThreadId, ThreadRef,
};
use sanctum::asking;
use sanctum::cards::{Checked, Fact, Line, LineKind};
use sanctum::{
    Admitted, Clearance, Execution, Left, Repeat, SEAT_CHANGED, Said, Sanctum, SeatChanged, Seated,
};

use super::sweep::{self, Kind};
use super::tree::{self, NO_FILE, Staged};
use super::{
    CORRUPT, Files, KEEPS_CHANGING, OFFER_CHANGED, PATH_INVALID, TRIES, athanor, has_read, id,
    natural, stored,
};
use crate::core::files::{FilePath, OfferState};
use crate::locus::random;
use crate::ops::{FileDecline, FileOffer, FileOffers, FileWithdraw};
use crate::rows::{read_scopes, write_scopes};
use crate::tables::{
    ADD_OFFER, CURSORS, END_OFFER, GIVEN_UP, OFFER, OFFERED_UNDER, OFFERS, OpusTables,
};

/// How long an offer waits for its recipient.
const OPEN_MS: u64 = 7 * 24 * 60 * 60 * 1_000;

/// An offer nobody made, and one that is other people's, said alike.
pub(super) const NO_OFFER: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("offer_not_found"),
    "There is no such offer here.",
);
const NOT_THERE: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("recipient_not_seated"),
    "They do not sit in this thread.",
);
const TO_YOURSELF: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("offer_to_yourself"),
    "These files are yours already.",
);
const NAMED_ALIKE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("offer_names_alike"),
    "Two of these files have the same name. Offer them one after the other.",
);

/// Why an offer does not go where it was asked to: it ended before, so.
pub(super) fn over(state: OfferState) -> Refusal {
    let (reason, message) = match state {
        OfferState::Accepted => ("offer_accepted", "These files were taken already."),
        OfferState::Declined => ("offer_declined", "These files were turned down."),
        OfferState::Withdrawn => ("offer_withdrawn", "These files were taken back."),
        OfferState::Offered | OfferState::Ended => ("offer_ended", "This offer has ended."),
    };
    Refusal::new(Class::Conflict, Reason::new(reason), message)
}

/// One file of an offer.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Offered {
    pub(crate) name: String,
    pub(crate) size: u64,
    pub(crate) digest: Digest,
    /// What the file drew on as it was offered, and once it is, all that the
    /// turn had read which offered it. Its recipient finds nothing here: it
    /// names threads that they may not know of.
    pub(crate) drew_on: ScopeSet,
}

impl Offered {
    /// Its bytes in `scope`: the file's in its sender's athanor, and those of
    /// the copy that waits in the thread.
    pub(super) fn blob(&self, scope: ScopeId) -> BlobRef {
        BlobRef {
            scope,
            digest: self.digest,
            size: self.size,
        }
    }
}

/// Everything that `files` drew on.
fn drawn<'f>(files: impl IntoIterator<Item = &'f Offered>) -> ScopeSet {
    let mut drew_on = ScopeSet::new();
    for file in files {
        drew_on.absorb(&file.drew_on);
    }
    drew_on
}

/// An offer, as its rows have it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Offer {
    pub(crate) id: OfferId,
    pub(crate) sender: PersonId,
    pub(crate) recipient: PersonId,
    pub(crate) files: Vec<Offered>,
    pub(crate) state: OfferState,
    /// The revision of its thread as it was made.
    pub(super) thread_rev: Revision,
    pub(crate) offered_at: u64,
    pub(crate) expires_at: u64,
}

impl Record for Offer {
    /// One file of it.
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            id: id(row, "offer_id", OfferId::parse)?,
            sender: id(row, "sender", PersonId::parse)?,
            recipient: id(row, "recipient", PersonId::parse)?,
            files: vec![Offered {
                name: row.text("name")?.to_owned(),
                size: natural(row, "size")?,
                digest: id(row, "digest", Digest::parse)?,
                drew_on: read_scopes(row.text("source_scopes")?)?,
            }],
            state: OfferState::from_name(row.text("state")?).ok_or(CORRUPT)?,
            thread_rev: Revision(natural(row, "thread_rev")?),
            offered_at: natural(row, "offered_at")?,
            expires_at: natural(row, "expires_at")?,
        })
    }
}

/// Copies each of `files` from one scope into another, for a transaction to
/// publish. All of them are on one `charge`. One that is not there any more
/// is refused as `NotFound`.
pub(super) async fn copies(
    blobs: &Blobs,
    files: &[Offered],
    (from, to): (ScopeId, ScopeId),
    charge: &mut Charge,
) -> Result<Vec<Staged>, Refusal> {
    let mut copies = Vec::with_capacity(files.len());
    for file in files {
        let bytes = blobs.read(&file.blob(from)).await?;
        let charge = charge.part(file.size)?;
        let blob = blobs.stage(to, &charge, bytes).await?;
        copies.push(Staged { blob, charge });
    }
    Ok(copies)
}

/// The offers whose files `rows` are, each file's row beside the others of
/// its offer.
fn whole(rows: Vec<Offer>) -> Vec<Offer> {
    let mut offers: Vec<Offer> = Vec::new();
    for mut row in rows {
        match offers.last_mut().filter(|offer| offer.id == row.id) {
            Some(offer) => offer.files.append(&mut row.files),
            None => offers.push(row),
        }
    }
    offers
}

impl Offer {
    /// How it stands at `now`, where `sitting` are who sits in its thread.
    /// One past its time and one whose two people have not both sat there
    /// since it was made wait for nobody, whether or not anything has ended
    /// them yet.
    pub(super) fn stands(&self, now: u64, sitting: &[Seated]) -> OfferState {
        let since = |it: &Seated| it.since <= self.thread_rev;
        let sits = |who| sitting.iter().any(|it| it.person == who && since(it));
        let both = sits(self.sender) && sits(self.recipient);
        self.state.stands(now >= self.expires_at || !both)
    }
}

/// What holds the copies of `offer` in its thread. The same bytes in another
/// offer are held, and paid for, beside these.
fn holder(offer: OfferId) -> HolderId {
    HolderId(format!("offer:{offer}"))
}

/// The offer `id` of whoever has the seat, or none.
pub(super) fn find(rows: &impl ScopedRead, id: OfferId) -> Result<Offer, Refusal> {
    let id = id.to_string();
    let rows = rows.many(OFFER, [("offer_id", Value::Text(&id))])?;
    whole(rows).pop().ok_or(NO_OFFER)
}

/// One of the two of an offer, as whom it is ended: by their seat, or once
/// they left or its time came as what they had begun.
pub(super) trait Ends {
    fn ends(&self, params: impl Params) -> Result<(), StoreError>;
    fn lets_go(&self, holder: HolderId) -> Result<(), StoreError>;
}

impl Ends for SharedTx<'_, '_> {
    fn ends(&self, params: impl Params) -> Result<(), StoreError> {
        self.run(END_OFFER, params).map(drop)
    }

    fn lets_go(&self, holder: HolderId) -> Result<(), StoreError> {
        self.release_blob(holder)
    }
}

impl Ends for Left<'_, '_> {
    fn ends(&self, params: impl Params) -> Result<(), StoreError> {
        self.run(END_OFFER, params).map(drop)
    }

    fn lets_go(&self, holder: HolderId) -> Result<(), StoreError> {
        self.release_blob(holder)
    }
}

/// Ends the open offer `id` as `state`, which lets its copies go and gives
/// its sender back what they were charged. It is asked by one of its two.
pub(super) fn ends(
    tx: &WriteTx<'_>,
    by: &impl Ends,
    id: OfferId,
    state: OfferState,
) -> Result<(), Refusal> {
    let offer = id.to_string();
    let ended = [
        ("state", Value::Text(state.name())),
        ("offer_id", Value::Text(&offer)),
    ];
    by.ends(ended)?;
    by.lets_go(holder(id))?;
    let home = tx.home::<OpusTables>();
    sweep::settled(&home, Kind::Offer, id)?;
    home.signal(OFFER_CHANGED);
    Ok(())
}

/// Of exactly these files, offered by a turn to `to` in `thread`: what it is
/// cleared for is what it offers.
fn said(thread: SharedThreadId, to: PersonId, files: &[Offered]) -> Result<Digest, Refusal> {
    let file = |file: &Offered| {
        object([
            ("name", file.name.as_str().into()),
            ("digest", file.digest.to_string().as_str().into()),
        ])
    };
    let offer = object([
        ("what", "file.offer".into()),
        ("thread", thread.to_string().as_str().into()),
        ("to", to.to_string().as_str().into()),
        (
            "files",
            prima::json::Value::List(files.iter().map(file).collect()),
        ),
    ]);
    Ok(Digest::of_json(&offer).map_err(|_| CORRUPT)?)
}

/// What its person is asked about an offer: these files, chosen from what
/// `read` names, for those who read there now. With any of it another, so is
/// the question.
fn question(offer: Digest, readers: Revision, read: &ScopeSet) -> Result<Digest, StoreError> {
    let read = write_scopes(read)?;
    Ok(Digest::of(
        format!("{offer} {} {read}", readers.0).as_bytes(),
    ))
}

/// What a card shows of an offer beside where it goes and who reads there:
/// whom it is to, and every file, as many to a line as one holds.
fn shown(to: PersonId, files: &[Offered]) -> Vec<Fact> {
    const MOST: usize = 512;
    let mut lines: Vec<String> = Vec::new();
    for Offered { name, .. } in files {
        match lines.last_mut() {
            Some(line) if line.chars().count() + 2 + name.chars().count() <= MOST => {
                line.push_str(", ");
                line.push_str(name);
            }
            _ => lines.push(name.clone()),
        }
    }
    let to = Fact {
        label: "To".to_owned(),
        value: to.to_string(),
        untrusted: false,
    };
    let files = lines.into_iter().map(|value| Fact {
        label: "Files".to_owned(),
        value,
        untrusted: true,
    });
    std::iter::once(to).chain(files).collect()
}

/// The card its person is asked on before `files` are offered as `call` says,
/// or none where they may be: nobody is asked about what a person offers
/// themselves, and what a turn does is said to everyone who sits in the
/// thread. That draws on its person's athanor, whose files these are, on what
/// the files drew on, and on all the turn has read, by which it chose them. It
/// is decided of exactly these bytes. A yes to one use is used up by the
/// transaction that finds it, if that commits.
fn cleared<'x>(
    (sanctum, tx): (&Sanctum, &WriteTx<'x>),
    rows: &SharedTx<'_, 'x>,
    call: &Admitted<FileOffer>,
    files: &[Offered],
) -> Result<Option<CardId>, Refusal> {
    let own = tx.athanor(&call.enter(tx)?).scope();
    // What comes of it is between the two, wherever it is asked.
    let mut drew_on = drawn(files);
    drew_on.insert(own);
    has_read(call, &drew_on);
    let Some(execution) = call.execution() else {
        return Ok(None);
    };
    drew_on.absorb(&call.read_scopes(tx)?);
    let args = call.args();
    let (Execution::Run { attempt: fence, .. } | Execution::Turn { fence, .. }) = execution;
    let said = Said {
        by: call.actor(),
        fence,
        manifest: asking::aqua(own),
        read_scopes: drew_on,
        digest: said(args.thread, args.to, files)?,
    };
    let widening: Widening = match sanctum.flow().clear(rows, &said)? {
        Clearance::Cleared(clear)
            if clear.thread() == args.thread && clear.digest() == said.digest =>
        {
            return Ok(None);
        }
        Clearance::Cleared(_) => return Err(CORRUPT.into()),
        Clearance::Wider(widening) => widening,
    };
    let (question, cards) = (
        question(said.digest, widening.audience_rev, &said.read_scopes)?,
        sanctum.cards(),
    );
    let line = Line {
        by: said.by,
        fence,
        number: asking::number(question, |it| cards.is_used_up(tx, said.by, fence, it))?,
        manifest: said.manifest,
        entry: None,
        digest: said.digest,
        kind: LineKind::Aloud { widening },
        facts: shown(args.to, files),
    };
    match cards.check(tx, line)? {
        Checked::Asked(card) => Ok(Some(card)),
        Checked::Refused(why) => Err(why),
        // Whatever is allowed was cleared above.
        Checked::Allowed(_) => Err(CORRUPT.into()),
    }
}

/// What came of offering files.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Offering {
    Made(Made),
    /// Nothing is offered until its person says yes to this card.
    Asked(CardId),
}

/// An offer that was made, and until when it waits.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Made {
    pub(crate) id: OfferId,
    pub(crate) expires_at: u64,
}

impl Record for Made {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            id: id(row, "offer_id", OfferId::parse)?,
            expires_at: natural(row, "expires_at")?,
        })
    }
}

/// Everyone who sits where `seat` is, and since when.
pub(super) fn sitting<'x>(
    sanctum: &Sanctum,
    tx: &impl Tx<'x>,
    seat: &SeatCheck<'x>,
) -> Result<Vec<Seated>, Refusal> {
    sanctum.shared_threads().seats(tx, seat)
}

/// The seat of whoever offers something as `call` says, while the one they
/// offer it to sits there too. A turn offers where it was asked to act.
fn beside<'x>(
    sanctum: &Sanctum,
    tx: &impl Tx<'x>,
    call: &Admitted<FileOffer>,
) -> Result<SeatCheck<'x>, Refusal> {
    let (thread, to) = (call.args().thread, call.args().to);
    call.acts_in(tx, ThreadRef::Shared(thread))?;
    let seat = call.seat(tx, thread)?;
    // Who sits there is told by a refusal too.
    call.drew_on(ScopeId::Shared(seat.thread()));
    if to == seat.person() {
        return Err(TO_YOURSELF);
    }
    let there = sanctum.shared_threads().people(tx, &seat)?;
    there.contains(&to).then_some(seat).ok_or(NOT_THERE)
}

/// The files at `paths`, if each may be there and no two have one name.
fn named(paths: &[String]) -> Result<Vec<FilePath>, Refusal> {
    let paths: Option<Vec<_>> = paths.iter().map(|path| FilePath::parse(path)).collect();
    let paths = paths.ok_or(PATH_INVALID)?;
    let mut names: Vec<_> = paths.iter().map(FilePath::name).collect();
    names.sort_unstable();
    names.dedup();
    let is_alike = names.len() != paths.len();
    if is_alike {
        return Err(NAMED_ALIKE);
    }
    Ok(paths)
}

/// Why nothing is kept of having looked whether somebody is to be asked.
enum Unasked {
    /// Nobody is. What they allowed once is for the offer to use up, and for
    /// nothing that comes to none.
    Goes,
    Failed(Refusal),
}

impl From<StoreError> for Unasked {
    fn from(why: StoreError) -> Self {
        Self::Failed(why.into())
    }
}

impl From<Refusal> for Unasked {
    fn from(why: Refusal) -> Self {
        Self::Failed(why)
    }
}

impl Files<'_> {
    /// Offers a copy of each file the call names, as it is now, to one
    /// person who sits in its thread. What becomes of the files after it
    /// changes nothing of the offer.
    ///
    /// One charge is for every copy, and is made before anyone is asked:
    /// nobody is asked about what there is no room for, and a yes is not
    /// used up by it. It is given back where somebody is asked, and what they
    /// allow is charged and copied then.
    pub(crate) async fn offer(&self, call: Admitted<FileOffer>) -> Result<Offering, Refusal> {
        let paths = named(&call.args().files);
        let (call, paths) = (Arc::new(call), Arc::new(paths));
        for _ in 0..TRIES {
            let (own, files) = self.looked_at(&call, &paths).await?;
            let size = files.iter().map(|file| file.size).sum();
            let mut charge = self.opus.blobs.charge(own, size).await?;
            let files = Arc::new(files);
            if let Some(card) = self.asks(&call, &files).await? {
                return Ok(Offering::Asked(card));
            }
            let into = (ScopeId::Athanor(own), ScopeId::Shared(call.args().thread));
            match copies(&self.opus.blobs, &files, into, &mut charge).await {
                // It was written again since, and is another file.
                Err(why) if why.class == Class::NotFound => {}
                copies => return self.makes(&call, files, copies?).await,
            }
        }
        Err(KEEPS_CHANGING)
    }

    /// The files at `paths` as they are, in the athanor of whoever offers
    /// them.
    async fn looked_at(
        &self,
        call: &Arc<Admitted<FileOffer>>,
        paths: &Arc<Result<Vec<FilePath>, Refusal>>,
    ) -> Result<(AthanorId, Vec<Offered>), Refusal> {
        let (call, paths) = (call.clone(), paths.clone());
        let sanctum = self.opus.sanctum.clone();
        let looked = self.opus.sanctum.store().read(move |tx| {
            // Before it says anything, also of what the call itself lacks.
            drop(beside(&sanctum, tx, &call)?);
            let paths = paths.as_ref().as_ref().map_err(Clone::clone)?;
            let rows = tx.athanor(&call.enter(tx)?);
            let files = paths.iter().map(|path| {
                let held = tree::find(&rows, path)?.ok_or(NO_FILE)?;
                // There may be no room for a copy of it.
                has_read(&call, &held.drew_on);
                Ok(Offered {
                    name: path.name().to_owned(),
                    size: held.size,
                    digest: held.blob.digest,
                    drew_on: held.drew_on,
                })
            });
            let files: Result<_, Refusal> = files.collect();
            Ok((athanor(&rows)?, files?))
        });
        looked.await
    }

    /// The card that is raised before `files` are offered, or none where they
    /// may be. Only a card is kept of having looked.
    async fn asks(
        &self,
        call: &Arc<Admitted<FileOffer>>,
        files: &Arc<Vec<Offered>>,
    ) -> Result<Option<CardId>, Refusal> {
        if call.execution().is_none() {
            return Ok(None);
        }
        let (call, files) = (call.clone(), files.clone());
        let sanctum = self.opus.sanctum.clone();
        let asked = self.opus.sanctum.store().write(Lane::Normal, move |tx| {
            let rows = tx.shared(&beside(&sanctum, tx, &call)?);
            cleared((&sanctum, tx), &rows, &call, &files)?.ok_or(Unasked::Goes)
        });
        match asked.await {
            Ok(card) => Ok(Some(card)),
            Err(Unasked::Goes) => Ok(None),
            Err(Unasked::Failed(why)) => Err(why),
        }
    }

    /// Offers `files`, whose `copies` are these, in one commit. Who sits
    /// there and what was allowed may be otherwise by now, so it is decided
    /// here again, and somebody may be asked after all.
    async fn makes(
        &self,
        call: &Arc<Admitted<FileOffer>>,
        files: Arc<Vec<Offered>>,
        copies: Vec<Staged>,
    ) -> Result<Offering, Refusal> {
        let (call, sanctum) = (call.clone(), self.opus.sanctum.clone());
        let made = self.opus.sanctum.store().write(Lane::Normal, move |tx| {
            let args = call.args();
            let seat = beside(&sanctum, tx, &call)?;
            let rows = tx.shared(&seat);
            if let Some(card) = cleared((&sanctum, tx), &rows, &call, &files)? {
                return Ok(Offering::Asked(card));
            }
            let (now, StandingRev(at)) = (tx.now().0, seat.standing());
            let made = Made {
                id: OfferId::mint(now, random()?),
                expires_at: now + OPEN_MS,
            };
            let (offer, sender) = (made.id.to_string(), rows.person().to_string());
            let (recipient, holder) = (args.to.to_string(), holder(made.id));
            let key = call.key().map(|key| key.key().to_owned());
            let read = call.read_scopes(tx)?;
            for (n, (file, copy)) in (1..).zip(files.iter().zip(copies)) {
                let digest = file.digest.to_string();
                let mut sources = file.drew_on.clone();
                sources.absorb(&read);
                let sources = write_scopes(&sources)?;
                let row = [
                    ("offer_id", Value::Text(&offer)),
                    ("n", stored(n)),
                    ("sender", Value::Text(&sender)),
                    ("recipient", Value::Text(&recipient)),
                    ("name", Value::Text(&file.name)),
                    ("size", stored(file.size)),
                    ("digest", Value::Text(&digest)),
                    ("source_scopes", Value::Text(&sources)),
                    ("snapshot", Value::Text(&digest)),
                    ("holder", Value::Text(&holder.0)),
                    ("state", Value::Text(OfferState::Offered.name())),
                    ("thread_rev", stored(at.0)),
                    ("offered_at", stored(now)),
                    ("expires_at", stored(made.expires_at)),
                    ("call_key", key.as_deref().map_or(Value::Null, Value::Text)),
                ];
                rows.run(ADD_OFFER, row)?;
                rows.publish_blob(copy.blob, holder.clone(), copy.charge)?;
            }
            let (home, between) = (tx.home::<OpusTables>(), [rows.person(), args.to]);
            sweep::offered(&home, made.id, (rows.scope(), at), between, made.expires_at)?;
            rows.signal(OFFER_CHANGED);
            Ok(Offering::Made(made))
        });
        made.await
    }

    /// The offer this very call made when it was first asked, by the key its
    /// rows hold. Nothing is offered.
    pub(crate) async fn offered(&self, call: Repeat<FileOffer>) -> Result<Made, Refusal> {
        let found = self.opus.sanctum.store().read(move |tx| {
            call.acts_in(tx, ThreadRef::Shared(call.args().thread))?;
            let key = [("call_key", Value::Text(call.key().key()))];
            let made: Option<Made> = call.read(tx)?.one(OFFERED_UNDER, key)?;
            made.ok_or(Repeat::<FileOffer>::unanswerable())
        });
        found.await
    }

    /// Up to `most` of the offers to and by whoever asks in one thread, the
    /// last one made first, each as it stands now. The rows are the thread's
    /// and what is in them is not: nobody else who sits there is told of an
    /// offer, so it is read from the caller's own athanor. A turn is told of
    /// them where its person's Aqua hears what is in the thread.
    pub(crate) async fn offers(
        &self,
        call: Admitted<FileOffers>,
        most: usize,
    ) -> Result<Vec<Offer>, Refusal> {
        let sanctum = self.opus.sanctum.clone();
        let listed = self.opus.sanctum.store().read(move |tx| {
            let args = call.args();
            let seat = call.seat(tx, args.thread)?;
            sanctum.shared_threads().hears(tx, &call, &seat)?;
            let there = sitting(&sanctum, tx, &seat)?;
            // Past every id there is.
            let before = args.before.map_or("p".to_owned(), |id| id.to_string());
            let which = [
                ("offer_id", Value::Text(&before)),
                ("most", stored(most as u64)),
            ];
            let mut offers = whole(tx.shared(&seat).many(OFFERS, which)?);
            for offer in &mut offers {
                offer.state = offer.stands(tx.now().0, &there);
            }
            let mut drew_on = drawn(offers.iter().flat_map(|offer| &offer.files));
            drew_on.insert(tx.athanor(&call.enter(tx)?).scope());
            has_read(&call, &drew_on);
            Ok(offers)
        });
        listed.await
    }

    /// Turns an offer down, for whoever it was made to.
    pub(crate) async fn decline(&self, call: Admitted<FileDecline>) -> Result<(), Refusal> {
        let (thread, id) = (call.args().thread, call.args().offer);
        let theirs = |offer: &Offer| offer.recipient;
        self.end(call, thread, id, theirs, OfferState::Declined)
            .await
    }

    /// Takes an offer back, for whoever made it. A turn takes back what was
    /// offered where it was asked to act, as its person would: it tells nobody
    /// anything.
    pub(crate) async fn withdraw(&self, call: Admitted<FileWithdraw>) -> Result<(), Refusal> {
        let (thread, id) = (call.args().thread, call.args().offer);
        let theirs = |offer: &Offer| offer.sender;
        self.end(call, thread, id, theirs, OfferState::Withdrawn)
            .await
    }

    /// Ends an open offer as `state`, for the one of its two people who may
    /// end it so. Asked again it is as it was. That there was one is between
    /// the two, as what is told of it is.
    async fn end<O: prima::Operation>(
        &self,
        call: Admitted<O>,
        thread: SharedThreadId,
        id: OfferId,
        whose: fn(&Offer) -> PersonId,
        state: OfferState,
    ) -> Result<(), Refusal>
    where
        Admitted<O>: Send + 'static,
    {
        let sanctum = self.opus.sanctum.clone();
        let ended = self.opus.sanctum.store().write(Lane::Control, move |tx| {
            call.acts_in(tx, ThreadRef::Shared(thread))?;
            let seat = call.seat(tx, thread)?;
            let rows = tx.shared(&seat);
            let offer = find(&rows, id)?;
            if whose(&offer) != rows.person() {
                return Err(NO_OFFER);
            }
            // How it ended before is told by a refusal too.
            call.drew_on(rows.scope());
            call.drew_on(tx.athanor(&call.enter(tx)?).scope());
            let stands = offer.stands(tx.now().0, &sitting(&sanctum, tx, &seat)?);
            if stands.goes(state).ok_or_else(|| over(stands))? {
                ends(tx, &rows, id, state)?;
            }
            Ok(())
        });
        ended.await
    }
}

/// How many offers one transaction ends.
const ENDED_AT_ONCE: usize = 200;

/// Ends the open offers of a thread that are to or by someone who left it, as
/// theirs: those that were made before they did, whoever else has left by
/// then and whether or not they are back. The home's own list says which
/// there are, since they may read the thread no more.
pub(crate) struct LostSeats(pub(crate) Arc<Sanctum>);

impl Consumer for LostSeats {
    type Domain = OpusTables;
    const SPEC: ConsumerSpec = ConsumerSpec {
        name: "opus.offer",
        subscribes: &[SEAT_CHANGED],
        cursors: CURSORS,
        parked: GIVEN_UP,
    };
    /// It takes back what someone who is gone was offered, or had offered.
    const REDUCES_AUTHORITY: bool = true;

    fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
        let SeatChanged { thread, .. } = record.read()?;
        let Some(left) = self.0.reactions().left(tx, record)? else {
            return Ok(Reaction::Done);
        };
        let of = (ScopeId::Shared(thread), record.source_revision());
        let home = tx.home::<OpusTables>();
        let over = sweep::offers_before(&home, of, left.person(), ENDED_AT_ONCE)?;
        for id in &over {
            ends(tx, &left, *id, OfferState::Ended)?;
        }
        Ok(if over.len() == ENDED_AT_ONCE {
            Reaction::More
        } else {
            Reaction::Done
        })
    }
}

#[cfg(test)]
mod tests;
