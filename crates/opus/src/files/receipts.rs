// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What becomes of files once they are accepted.
//!
//! They are their recipient's first: a copy in their own athanor, which
//! nobody who leaves takes with them, in the same commit that ends the
//! offer. That commit writes down the folder they go to, which is the
//! offer's own, and is made only where they have a place and there may be so
//! many files. Each then goes into the recipient's tree by itself, where it
//! writes over nothing.
//!
//! Whoever puts one there claims it for a while (`claim`). The file and the
//! word that it is there are one commit (`publish`), so nobody has to ask
//! what somebody who was interrupted had done, and one whose claim has run
//! out by then commits neither. The copy is let go of last (`complete`).
//! What nobody goes on with is the sweep's.

use std::sync::Arc;

use arca::{
    AthanorTx, BlobRef, Charge, HolderId, Lane, Record, Row, ScopedRead, ScopedTx, StoreError,
    Value, WriteTx,
};
use prima::digest::Digest;
use prima::{AthanorId, Class, OfferId, Reason, Refusal, ScopeId, ScopeSet, b64};
use sanctum::Admitted;

use super::offers::{self, NO_OFFER, Offer, ends, over, sitting};
use super::sweep::{self, Kind};
use super::tree::{self, Staged, TAKEN};
use super::{
    CORRUPT, Files, KEEPS_CHANGING, OFFER_CHANGED, PATH_INVALID, TRIES, Transfers, athanor, id,
    made, natural, own, stored,
};
use crate::core::files::{FilePath, FolderPath, OfferState, ReceiptState, first, landing};
use crate::locus::random;
use crate::ops::FileAccept;
use crate::tables::{
    ADD_RECEIPT, CLAIM_RECEIPT, COMPLETED, OpusTables, PUBLISHED, RECEIPTS, UNCLAIM,
};

/// How long whoever claimed a receipt has it to themselves.
pub(super) const CLAIM_MS: u64 = 30_000;

const PATH_TOO_LONG: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("file_path_too_long"),
    "One of these files would have too long a path there. Take them into another folder.",
);
/// Nobody has a claim that has run out, and somebody else may have one: they
/// are putting the file in its place, or have.
pub(super) const NOT_YOURS: Refusal = Refusal::new(
    Class::Stale,
    Reason::new("receipt_claimed"),
    "This file is being put in its place.",
);
const NO_PLACE: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("no_place_left"),
    "There is something in every folder these files could go to. Take them into another one.",
);
/// What whoever accepts is told, who may have room for some of the files.
const TOO_MANY: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("files_at_cap"),
    "With these you would have more files than this CYFR keeps for one person. Delete some first.",
);

/// One accepted file, as its row has it.
#[derive(Clone)]
struct Receipt {
    n: u64,
    name: String,
    folder: FolderPath,
    size: u64,
    digest: Digest,
    state: ReceiptState,
    place: u64,
}

impl Record for Receipt {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            n: natural(row, "n")?,
            name: row.text("name")?.to_owned(),
            folder: FolderPath::parse(row.text("folder")?).ok_or(CORRUPT)?,
            size: natural(row, "size")?,
            digest: id(row, "digest", Digest::parse)?,
            state: ReceiptState::from_name(row.text("state")?).ok_or(CORRUPT)?,
            place: natural(row, "place")?,
        })
    }
}

impl Receipt {
    /// Where the file is at the place `place` of `offer`.
    fn at(&self, offer: OfferId, place: u64) -> Result<FilePath, Refusal> {
        let folder = landing(&self.folder, offer, place);
        let path = folder.and_then(|folder| folder.file(&self.name));
        path.ok_or(PATH_TOO_LONG)
    }
}

/// What holds the copy a person has of the `n`th file of `offer` until it is
/// in its place.
fn holder(offer: OfferId, n: u64) -> HolderId {
    HolderId(format!("receipt:{offer}:{n}"))
}

/// The receipts of `offer`, in the order its files were offered.
fn receipts(rows: &impl ScopedRead, offer: OfferId) -> Result<Vec<Receipt>, StoreError> {
    let offer = offer.to_string();
    rows.many(RECEIPTS, [("offer_id", Value::Text(&offer))])
}

/// The key of one receipt.
fn key(offer: &str, n: u64) -> [(&'static str, Value<'_>); 2] {
    [("offer_id", Value::Text(offer)), ("n", stored(n))]
}

/// A file that was accepted.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Landed {
    pub(crate) name: String,
    /// Where it was put, once it is there.
    pub(crate) path: Option<String>,
}

/// What a call that accepts an offer finds.
enum Found {
    Open(AthanorId, Offer),
    /// It was accepted before, by the same person.
    Taken(Transfers),
}

/// What is left to do of one receipt once it is claimed.
enum Claimed {
    /// The copy, in this athanor, is to be put in the tree.
    Publish(AthanorId, Receipt),
    /// It is there, and the copy is to be let go of.
    Complete,
}

/// The number of the folder under `folder` that the files of `offer` go to:
/// the first at which nothing is. Whoever has none, or more files with these
/// than there may be, does not accept them.
fn place(rows: &impl ScopedRead, folder: &FolderPath, offer: &Offer) -> Result<u64, Refusal> {
    if !tree::has_room_for(rows, offer.files.len())? {
        return Err(TOO_MANY);
    }
    let at = |place| landing(folder, offer.id, place).ok_or(PATH_TOO_LONG);
    let called = |place| at(place)?.as_file().ok_or(PATH_TOO_LONG);
    // No number helps where what they would all be in is a file.
    if !tree::may_hold(rows, &called(1)?)? {
        return Err(TAKEN);
    }
    let place = first(1, |place| tree::is_free(rows, &called(place)?))?.ok_or(NO_PLACE)?;
    let folder = at(place)?;
    for file in &offer.files {
        folder.file(&file.name).ok_or(PATH_TOO_LONG)?;
    }
    Ok(place)
}

/// Claims the `n`th file of `offer` for `by`, for a while. None once it is
/// completed.
fn claim(
    rows: &AthanorTx<'_, '_>,
    offer: OfferId,
    n: u64,
    by: &str,
) -> Result<Option<Claimed>, Refusal> {
    let mut all = receipts(rows, offer)?.into_iter();
    let receipt = all.find(|it| it.n == n).ok_or(NO_OFFER)?;
    if receipt.state == ReceiptState::Completed {
        return Ok(None);
    }
    let (offer, now) = (offer.to_string(), rows.now().0);
    let [id, n] = key(&offer, n);
    let claimed = [
        ("completer", Value::Text(by)),
        ("completer_until", stored(now + CLAIM_MS)),
        ("now", stored(now)),
        id,
        n,
    ];
    if rows.run(CLAIM_RECEIPT, claimed)?.0 != 1 {
        return Err(NOT_YOURS);
    }
    Ok(Some(match receipt.state {
        ReceiptState::Received => Claimed::Publish(athanor(rows)?, receipt),
        ReceiptState::Published | ReceiptState::Completed => Claimed::Complete,
    }))
}

/// Puts the claimed file in the tree and says so in its receipt, in one
/// commit. Where its person has something of that name by now it goes to the
/// next folder, and nothing is written over. It draws on nothing: it is what
/// its person chose to take, and where its sender's runs had read is not
/// theirs to be told.
fn publish(
    rows: &AthanorTx<'_, '_>,
    offer: OfferId,
    receipt: &Receipt,
    by: &str,
    staged: Staged,
) -> Result<(), Refusal> {
    let free = |place| tree::is_free(rows, &receipt.at(offer, place)?);
    let place = first(receipt.place, free)?.ok_or(NO_PLACE)?;
    let text = offer.to_string();
    let [id, n] = key(&text, receipt.n);
    let published = [
        ("place", stored(place)),
        ("completer", Value::Text(by)),
        ("now", stored(rows.now().0)),
        id,
        n,
    ];
    if rows.run(PUBLISHED, published)?.0 != 1 {
        return Err(NOT_YOURS);
    }
    // It counts as a file from here on, and no longer as one on its way.
    tree::add(rows, &receipt.at(offer, place)?, staged, &ScopeSet::new())?;
    rows.signal(OFFER_CHANGED);
    Ok(())
}

/// Lets go of the copy of a file that is in its place. The last of an offer
/// takes it off the sweep's list.
fn complete(
    tx: &WriteTx<'_>,
    rows: &AthanorTx<'_, '_>,
    offer: OfferId,
    n: u64,
    by: &str,
) -> Result<(), Refusal> {
    let text = offer.to_string();
    let [id, number] = key(&text, n);
    let completed = [
        id,
        number,
        ("completer", Value::Text(by)),
        ("now", stored(rows.now().0)),
    ];
    if rows.run(COMPLETED, completed)?.0 != 1 {
        return Err(NOT_YOURS);
    }
    rows.release_blob(holder(offer, n))?;
    let left = receipts(rows, offer)?
        .iter()
        .any(|it| it.state != ReceiptState::Completed);
    if !left {
        sweep::settled(&tx.home::<OpusTables>(), Kind::Receipt, offer)?;
    }
    Ok(())
}

impl Files<'_> {
    /// Takes the files of an offer into the folder the call names, for whoever
    /// they were offered to. They are theirs once this answers, and what is
    /// not in its place by then is put there by itself. Asked again it goes on
    /// with what is left, wherever it was first asked to put them.
    pub(crate) async fn accept(&self, call: Admitted<FileAccept>) -> Result<Vec<Landed>, Refusal> {
        let folder = FolderPath::parse(&call.args().folder).ok_or(PATH_INVALID)?;
        let call = Arc::new(call);
        let (whose, mut charge) = self.take(&call, &folder).await?;
        let left = self.left(whose, call.args().offer).await;
        for receipt in left.unwrap_or_default() {
            // The room for it was charged with the copy's.
            let room = charge.as_mut().and_then(|all| all.part(receipt.size).ok());
            // What does not come to its place now does later.
            let _ = self.lands(whose, call.args().offer, receipt.n, room).await;
        }
        let landed = self.opus.sanctum.store().read(move |tx| {
            let rows = tx.athanor(&call.enter(tx)?);
            call.drew_on(rows.scope());
            let offer = call.args().offer;
            let landed = receipts(&rows, offer)?.into_iter().map(|receipt| {
                let landed = receipt.state.landed();
                let path = landed.then(|| receipt.at(offer, receipt.place));
                let path = path.transpose()?;
                Ok(Landed {
                    path: path.map(|path| path.as_str().to_owned()),
                    name: receipt.name,
                })
            });
            landed.collect()
        });
        landed.await
    }

    /// Makes the files the caller's own, unless they are already: a copy of
    /// each in their athanor, in the commit that ends the offer. It answers
    /// what their transfers go on as, with the room they were charged for
    /// each file to be put in its place.
    async fn take(
        &self,
        call: &Arc<Admitted<FileAccept>>,
        folder: &FolderPath,
    ) -> Result<(Transfers, Option<Charge>), Refusal> {
        for _ in 0..TRIES {
            let (own, offer) = match self.found(call, folder).await? {
                Found::Open(own, offer) => (own, offer),
                Found::Taken(whose) => return Ok((whose, None)),
            };
            // The copy and the file are both there for a while, and both are
            // asked for at once: the second is not refused half way.
            let size: u64 = offer.files.iter().map(|file| file.size).sum();
            let mut charge = self.opus.blobs.charge(own, 2 * size).await?;
            let copies = match self.copies(call, own, &offer, &mut charge).await {
                // Whatever ended the offer let its copies go.
                Err(why) if why.class == Class::NotFound => continue,
                copies => copies?,
            };
            let whose = self.received(call, folder, copies).await?;
            return Ok((whose, Some(charge)));
        }
        Err(KEEPS_CHANGING)
    }

    /// The offer as it stands, if it is the caller's to accept.
    async fn found(
        &self,
        call: &Arc<Admitted<FileAccept>>,
        folder: &FolderPath,
    ) -> Result<Found, Refusal> {
        let (call, folder) = (call.clone(), folder.clone());
        let sanctum = self.opus.sanctum.clone();
        let found = self.opus.sanctum.store().read(move |tx| {
            let args = call.args();
            let seat = call.seat(tx, args.thread)?;
            let offer = offers::find(&tx.shared(&seat), args.offer)?;
            if offer.recipient != call.person() {
                return Err(NO_OFFER);
            }
            let rows = tx.athanor(&call.enter(tx)?);
            match offer.stands(tx.now().0, &sitting(&sanctum, tx, &seat)?) {
                OfferState::Offered => {}
                OfferState::Accepted => {
                    // Accepting made it.
                    let tree = made(&rows)?.ok_or(CORRUPT)?;
                    return Ok(Found::Taken(Transfers::of(&tree, call.person())));
                }
                ended => return Err(over(ended)),
            }
            // Whoever cannot take them is told so before they pay for any.
            place(&rows, &folder, &offer)?;
            Ok(Found::Open(athanor(&rows)?, offer))
        });
        found.await
    }

    /// Copies each snapshot of `offer` into the athanor `own`, at its
    /// person's cost.
    async fn copies(
        &self,
        call: &Admitted<FileAccept>,
        own: AthanorId,
        offer: &Offer,
        charge: &mut Charge,
    ) -> Result<Vec<Staged>, Refusal> {
        let (blobs, thread) = (&self.opus.blobs, call.args().thread);
        let mut copies = Vec::with_capacity(offer.files.len());
        for file in &offer.files {
            let charge = charge.part(file.size)?;
            let bytes = blobs.read(&Offer::snapshot(thread, file)).await?;
            let blob = blobs.stage(ScopeId::Athanor(own), &charge, bytes).await?;
            copies.push(Staged { blob, charge });
        }
        Ok(copies)
    }

    /// Ends the offer as accepted, and writes down each file as its
    /// recipient's own, in one commit: it is one of the two people's at every
    /// moment, and both of theirs at none.
    async fn received(
        &self,
        call: &Arc<Admitted<FileAccept>>,
        folder: &FolderPath,
        copies: Vec<Staged>,
    ) -> Result<Transfers, Refusal> {
        let (call, folder) = (call.clone(), folder.clone());
        let sanctum = self.opus.sanctum.clone();
        let received = self.opus.sanctum.store().write(Lane::Normal, move |tx| {
            let args = call.args();
            let seat = call.seat(tx, args.thread)?;
            let (theirs, shared) = (tx.athanor(&call.enter(tx)?), tx.shared(&seat));
            let whose = Transfers::of(&own(&theirs)?, call.person());
            let offer = offers::find(&shared, args.offer)?;
            let stands = offer.stands(tx.now().0, &sitting(&sanctum, tx, &seat)?);
            let goes = stands.goes(OfferState::Accepted);
            if !goes.ok_or_else(|| over(stands))? {
                // The same person was faster by another call. Their copies
                // are the ones that are kept.
                return Ok(whose);
            }
            let place = place(&theirs, &folder, &offer)?;
            let text = offer.id.to_string();
            for (n, (file, copy)) in (1..).zip(offer.files.iter().zip(copies)) {
                let (digest, holder) = (file.digest.to_string(), holder(offer.id, n));
                let [id, number] = key(&text, n);
                let row = [
                    id,
                    number,
                    ("name", Value::Text(&file.name)),
                    ("folder", Value::Text(folder.as_str())),
                    ("size", stored(file.size)),
                    ("digest", Value::Text(&digest)),
                    ("custody", Value::Text(&digest)),
                    ("holder", Value::Text(&holder.0)),
                    ("state", Value::Text(ReceiptState::Received.name())),
                    ("place", stored(place)),
                    ("completer", Value::Null),
                    ("completer_until", Value::Null),
                ];
                theirs.run(ADD_RECEIPT, row)?;
                theirs.publish_blob(copy.blob, holder, copy.charge)?;
            }
            ends(tx, &shared, offer.id, OfferState::Accepted)?;
            // Whoever accepts puts them in their places themselves. The sweep
            // looks once they had the time.
            let due_at = tx.now().0 + CLAIM_MS;
            let of = (Kind::Receipt, offer.id);
            sweep::awaits(&tx.home::<OpusTables>(), of, theirs.scope(), &whose, due_at)?;
            Ok(whose)
        });
        received.await
    }

    /// `f`, in a transaction of the athanor that `whose` transfers are of.
    async fn among<T: Send + 'static>(
        &self,
        lane: Lane,
        whose: Transfers,
        f: impl FnOnce(&WriteTx<'_>, &AthanorTx<'_, '_>) -> Result<T, Refusal> + Send + 'static,
    ) -> Result<T, Refusal> {
        let sanctum = self.opus.sanctum.clone();
        let done = self.opus.sanctum.store().write(lane, move |tx| {
            let rows = tx.athanor(&whose.enter(&sanctum, tx)?);
            f(tx, &rows)
        });
        done.await
    }

    /// The receipts of `offer` that are not completed.
    async fn left(&self, whose: Transfers, offer: OfferId) -> Result<Vec<Receipt>, Refusal> {
        let left = self.among(Lane::Control, whose, move |_, rows| {
            let mut left = receipts(rows, offer)?;
            left.retain(|it| it.state != ReceiptState::Completed);
            Ok(left)
        });
        left.await
    }

    /// Puts what is left of an accepted offer in its place. Each file is
    /// tried, whatever becomes of another.
    pub(super) async fn land(&self, whose: Transfers, offer: OfferId) -> Result<(), Refusal> {
        let mut done = Ok(());
        for receipt in self.left(whose, offer).await? {
            done = done.and(self.lands(whose, offer, receipt.n, None).await);
        }
        done
    }

    /// Puts one accepted file in its place, from wherever whoever was at it
    /// before left it. `room` is what its person was charged for that: without
    /// it they are charged now, and it waits while they have none.
    async fn lands(
        &self,
        whose: Transfers,
        offer: OfferId,
        n: u64,
        room: Option<Charge>,
    ) -> Result<(), Refusal> {
        let by = b64::encode_url(&random::<16>()?);
        let mine = by.clone();
        let claimed = self.among(Lane::Normal, whose, move |_, rows| {
            claim(rows, offer, n, &mine)
        });
        let landed = match claimed.await? {
            None => return Ok(()),
            Some(Claimed::Complete) => Ok(()),
            Some(Claimed::Publish(own, receipt)) => {
                self.puts(whose, offer, (own, receipt), &by, room).await
            }
        };
        let lane = Lane::Control;
        if let Err(why) = landed {
            // The next to try need not wait until the claim has run out.
            let given_up = self.among(lane, whose, move |_, rows| {
                let offer = offer.to_string();
                let [id, n] = key(&offer, n);
                let mine = ("completer", Value::Text(&by));
                rows.run(UNCLAIM, [id, n, mine, ("now", stored(rows.now().0))])?;
                Ok(())
            });
            let _ = given_up.await;
            return Err(why);
        }
        self.among(lane, whose, move |tx, rows| {
            complete(tx, rows, offer, n, &by)
        })
        .await
    }

    /// Copies the claimed file into its person's tree.
    async fn puts(
        &self,
        whose: Transfers,
        offer: OfferId,
        (own, receipt): (AthanorId, Receipt),
        by: &str,
        room: Option<Charge>,
    ) -> Result<(), Refusal> {
        let blobs = &self.opus.blobs;
        let scope = ScopeId::Athanor(own);
        let copy = BlobRef {
            scope,
            digest: receipt.digest,
            size: receipt.size,
        };
        let bytes = blobs.read(&copy).await?;
        let charge = match room {
            Some(room) => room,
            None => blobs.charge(own, receipt.size).await?,
        };
        let blob = blobs.stage(scope, &charge, bytes).await?;
        let (staged, by) = (Staged { blob, charge }, by.to_owned());
        self.among(Lane::Normal, whose, move |_, rows| {
            publish(rows, offer, &receipt, &by, staged)
        })
        .await
    }
}

#[cfg(test)]
mod tests;
