// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A device let in by its person, there.
//!
//! It is the one way in for a device of somebody the home knows, whether it is
//! new here, was removed, or was put out by a restore. The device proved its key
//! as it said hello. It asks what its person signs, they sign it with a passkey
//! on their account's pages, and the device says the answer: for this home, this
//! key and five minutes, and good once.
//!
//! A device that waits calls nothing by it. It has these two words on its
//! channel and no right that the Gate would find. Nobody else can use the answer,
//! since it is heard from that key alone.

use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use arca::{Lane, WriteTx};
use prima::device::shown_code;
use prima::digest::Digest;
use prima::identity::sign_in::{LIFETIME_MS, PasskeyAnswer, Purpose, Request};
use prima::op::CameTo;
use prima::{Actor, CardId, Class, PersonId, Reason, Refusal};

use crate::Core;
use crate::cards::FactKind;
use crate::deck::{self, ShownFact};
use crate::devices::{Devices, NOT_LET_IN, Waits, admit, calls_itself, key_of};
use crate::entropy;
use crate::people::{Signed, held_of, make_athanor, removed, signed_by};
use crate::rates::{Counted, Kind, Tried};
use crate::rows::{AthanorRow, DecisionRow, DeviceRow, DeviceState, Kept, PersonRow, Through};
use crate::tables::{Rows, RowsMut};

/// What its person is told a let-in is, in the list of what was done as them: no
/// operation is called so, since nobody calls it.
pub(crate) const LET_IN: (&str, &str) = ("device.let_in", "Let this device in");

/// Who raises what a person is told of a device of theirs.
const TELLS: &str = "device";
const TITLE: &str = "Another device, not this one, was let in with your passkey";
/// How long that waits to be read, for whoever is signed in nowhere else.
const TOLD_MS: u64 = 30 * 24 * 60 * 60 * 1_000;

/// Said to a device whose person signed too late, or what was asked before the
/// last time.
const ASKED_ANEW: Refusal = Refusal::new(
    Class::Stale,
    Reason::new("let_in_over"),
    "That took too long, or was asked again in the meantime. Confirm with your passkey again.",
);

/// What devices asked for, and nobody answered yet: the last request of each.
/// It is this opening's own memory, and a device asks again after that.
#[derive(Default)]
pub(crate) struct Letting(Mutex<Vec<(Digest, Request)>>);

impl Letting {
    fn held(&self) -> MutexGuard<'_, Vec<(Digest, Request)>> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Keeps `request` at `now`, in the place of any other of the device `kid`.
    fn asks(&self, kid: Digest, request: Request, now: u64) {
        let mut held = self.held();
        held.retain(|(of, it)| *of != kid && now < it.expires_at);
        held.push((kid, request));
    }

    fn asked(&self, kid: &Digest) -> Option<Request> {
        let held = self.held();
        let its = held.iter().find(|(of, _)| of == kid);
        its.map(|(_, request)| request.clone())
    }

    fn forgets(&self, kid: &Digest) {
        self.held().retain(|(of, _)| of != kid);
    }

    /// Whether `request` is the one the device `kid` still has, which it has no
    /// more from then on.
    fn takes(&self, kid: &Digest, request: &Request) -> bool {
        let mut held = self.held();
        let all = held.len();
        held.retain(|(of, it)| of != kid || it != request);
        held.len() < all
    }
}

/// The device `kid` of `of`'s with its person, who is let in and whose account, as
/// the home read it last, has its key still. It is refused otherwise as it would
/// be if it said hello again.
pub(crate) fn still_theirs(
    rows: &Rows<'_, '_>,
    of: PersonId,
    kid: &Digest,
) -> Result<(PersonRow, DeviceRow), Refusal> {
    let person = rows.person(of)?.ok_or(NOT_LET_IN)?;
    if !person.admitted {
        return Err(removed(rows, &person, false)?);
    }
    let device = rows.device(kid)?.filter(|row| row.person == of);
    let device = device.ok_or(NOT_LET_IN)?;
    key_of(&held_of(&person)?, kid).ok_or(NOT_LET_IN)?;
    Ok((person, device))
}

impl Devices {
    /// What the person of a device that waits signs to let it in there.
    pub async fn asked(&self, waits: &Waits) -> Result<Request, Refusal> {
        self.counts(waits.kid)?;
        let (core, kid, of) = (self.core.clone(), waits.kid, waits.person);
        let found = self.core.store.read(move |tx| {
            let (_, device) = still_theirs(&core.rows(tx), of, &kid)?;
            Ok::<_, Refusal>(device.is_out())
        });
        let now = self.core.store.now().0;
        let request = Request {
            audience: waits.home.clone(),
            challenge: entropy::bytes()?,
            expires_at: now + LIFETIME_MS,
            return_to: None,
            purpose: Purpose::LetIn {
                kid,
                removed: found.await?,
            },
        };
        self.core.letting.asks(kid, request.clone(), now);
        Ok(request)
    }

    /// Lets the device that waits in, on `answer`, which a passkey of its
    /// person's signed for it. The account is read again first. What it was
    /// asked is good no more then, and its person is told of it wherever else
    /// they are signed in.
    pub async fn confirmed(&self, waits: &Waits, answer: PasskeyAnswer) -> Result<(), Refusal> {
        self.counts(waits.kid)?;
        let core = &self.core;
        let (kid, of, nth, name) = (waits.kid, waits.person, waits.nth, waits.name.clone());
        let request = core.letting.asked(&kid).ok_or(ASKED_ANEW)?;
        if core.store.now().0 >= request.expires_at || answer.challenge != request.challenge {
            return Err(ASKED_ANEW);
        }
        // It asked where it waits: what is signed for one address is good at no
        // other, where the device came again meanwhile.
        let home = &waits.home;
        let signer = signed_by(core, of, home, &request, &Signed::Passkey(answer)).await?;
        let (held, home, drawn) = (core.clone(), home.clone(), entropy::bytes()?);
        let let_in = core.store.write(Lane::Normal, move |tx| {
            let (rows, now) = (held.rows_mut(tx), tx.now().0);
            let (person, mut device) = still_theirs(&rows, of, &kid)?;
            // It was asked as the device stood then. What lets in a new one says
            // nothing of one that its person sent away since.
            let removed = device.is_out();
            let stands = request.purpose == Purpose::LetIn { kid, removed };
            if !stands || !held.letting.takes(&kid, &request) {
                return Err(ASKED_ANEW);
            }
            if device.state == DeviceState::Admitted {
                return Ok(());
            }
            // What they kept here before was erased: they begin again.
            if rows.athanor_of(of)?.is_none() {
                make_athanor(&rows, of, now, drawn)?;
            }
            if held.link.is_newest(nth, &kid) {
                calls_itself(&mut device, &name);
            }
            admit(&held, &rows, &person, &mut device, (signer, &home), now)?;
            rows.set_device_here(&kid, now)?;
            let athanor = rows.athanor_of(of)?.ok_or(NOT_LET_IN)?;
            tells(&rows, &athanor, &device, now)?;
            Ok(rows.add_decision(&mut decision(of, &request, now))?)
        });
        let_in.await
    }

    /// Counts a word of the waiting device `kid`, each of which reads the rows or
    /// its person's account: by its key, so nobody else spends them.
    fn counts(&self, kid: Digest) -> Result<(), Refusal> {
        self.core.count(&[Tried {
            by: Counted::Device(kid),
            kind: Kind::Device,
        }])
    }
}

/// What is written down of it, as of any change that its person made.
fn decision(person: PersonId, request: &Request, now: u64) -> DecisionRow {
    DecisionRow {
        id: 0,
        person,
        place: 0,
        actor: serde_json::to_string(&Actor::Person(person)).ok(),
        named: LET_IN.0.to_owned(),
        stream: false,
        scope: None,
        digest: request.digest(),
        bytes: 0,
        idem: None,
        keyed: false,
        admitted: true,
        refusal: None,
        at: now,
        ended_at: Some(now),
        answer_bytes: 0,
        came_to: Some(CameTo::Done),
        read_scopes: None,
        more: 0,
        card: None,
    }
}

/// Tells the person of `device`, which was just let in, of it: wherever they are
/// signed in but there, since whoever has it could put that away.
fn tells(
    rows: &RowsMut<'_, '_>,
    athanor: &AthanorRow,
    device: &DeviceRow,
    now: u64,
) -> Result<(), Refusal> {
    tells_no_more(rows, athanor, device.kid, now)?;
    let fact = |label: &str, value: String, untrusted| ShownFact {
        label: label.to_owned(),
        value,
        untrusted,
        kind: FactKind::Plain,
    };
    let facts = vec![
        fact("Code", shown_code(&device.kid), false),
        fact(
            "Calls itself",
            device.calls_itself.as_ref().unwrap_or(&device.name).clone(),
            true,
        ),
        fact(
            "If it wasn't you",
            "Remove the device here, and remove the passkey that was used from your account."
                .to_owned(),
            false,
        ),
    ];
    let id = CardId::mint(now, entropy::bytes()?);
    let mut card = deck::news(id, athanor, TELLS, (TITLE, facts))?;
    card.kept_from = Some(Through::Device(device.kid));
    card.deadline = Some(now + TOLD_MS);
    Ok(deck::raise(rows, &mut card)?)
}

/// Once `tx` has committed, what the device `kid` asked before is good no more: it
/// ended, and its person was sent the question while it had not.
pub(crate) fn asks_no_more(core: &Arc<Core>, tx: &WriteTx<'_>, kid: Digest) {
    let held = core.clone();
    tx.after_commit(move || held.letting.forgets(&kid));
}

/// What is still told of the device `kid` is over: it is let in anew, or no more.
pub(crate) fn tells_no_more(
    rows: &RowsMut<'_, '_>,
    athanor: &AthanorRow,
    kid: Digest,
    now: u64,
) -> Kept<()> {
    let of_it = Some(Through::Device(kid));
    for card in rows.cards_waiting(athanor.id)? {
        if card.kept_from == of_it {
            deck::withdrawn(rows, card, now)?;
        }
    }
    Ok(())
}
