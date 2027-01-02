// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A device let in by its person, there.
//!
//! It is the one way in for a device, whoever's it is: of somebody new, who brings
//! what lets them in, or of somebody the home knows, whether the device is new here,
//! was removed, or was put out by a restore. The device proved its key as it said
//! hello. It asks what its person signs, they sign it with a passkey, and the device
//! says the answer: for this home, this key, what the device's own app drew, and five
//! minutes, and good once. The account that the passkey is of is whose the device is
//! from then on, and the home keeps that by itself.
//!
//! A device that waits calls nothing by it. It has these two words on its
//! channel and no right that the Gate would find. Nobody else can use the answer,
//! since it is heard from that key alone.

use arca::Lane;
use prima::device::shown_code;
use prima::digest::Digest;
use prima::identity::sign_in::{CHALLENGE_BYTES, LIFETIME_MS, PasskeyAnswer, Purpose, Request};
use prima::op::CameTo;
use prima::{Actor, CardId, Class, PersonId, Reason, Refusal};

use crate::cards::FactKind;
use crate::deck::{self, ShownFact};
use crate::devices::{self, Devices, LetIn, NOT_LET_IN, Waits, certify, connected};
use crate::entropy;
use crate::link;
use crate::people::{ASKED_ANEW, Arrival};
use crate::rates::{Kind, Tried};
use crate::rows::{AthanorRow, DecisionRow, DeviceRow, DeviceState, Kept, Through};
use crate::tables::RowsMut;

/// What its person is told a let-in is, in the list of what was done as them: no
/// operation is called so, since nobody calls it.
pub(crate) const LET_IN: (&str, &str) = ("device.let_in", "Let this device in");

/// Who raises what a person is told of a device of theirs.
const TELLS: &str = "device";
const TITLE: &str = "A device was let in with your passkey";
/// How long that waits to be read, for whoever is signed in nowhere else.
const TOLD_MS: u64 = 30 * 24 * 60 * 60 * 1_000;

/// Said to somebody the home knows who comes by the link with a device that nobody
/// expects there, or no more.
const NOT_EXPECTED: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("device_not_expected"),
    "To add a computer here, open Security on one that already opens this CYFR and press Add \
     another computer, or ask an administrator. Then try again.",
);

impl Devices {
    /// What the person of a device that waits signs to let it in there. It names what
    /// the device's own app drew for it, `attempt`. The one before is over by it.
    pub async fn asked(
        &self,
        waits: &Waits,
        attempt: [u8; CHALLENGE_BYTES],
    ) -> Result<Request, Refusal> {
        self.core
            .count(&[Tried::from(self.client, Kind::Challenge)])?;
        let (core, kid) = (self.core.clone(), waits.kid);
        let stands = self.core.store.read(move |tx| {
            let device = core.rows(tx).device(&kid)?;
            Ok::<_, Refusal>(device.map(|device| device.state))
        });
        let removed = stands.await? == Some(DeviceState::Removed);
        let now = self.core.store.now().0;
        let request = Request {
            audience: waits.home.clone(),
            challenge: entropy::bytes()?,
            expires_at: now + LIFETIME_MS,
            return_to: None,
            purpose: Purpose::LetIn {
                kid,
                attempt,
                removed,
            },
        };
        self.core.questions.asks(request.clone(), false, now);
        Ok(request)
    }

    /// Lets the device that waits in, on `answer`, which a passkey of its person's
    /// signed for it, as they are let in at a browser. In one commit they are let in,
    /// by what the device's hello brought where they need it, and the home keeps the
    /// device's key, whose it is, its name and the passkey. Its person is told of it
    /// wherever else they are signed in.
    pub async fn confirmed(&self, waits: &Waits, answer: &PasskeyAnswer) -> Result<LetIn, Refusal> {
        let core = &self.core;
        let kid = waits.kid;
        waits.brought.tried(core, self.client)?;
        if let Some(peer) = waits.peer {
            self.is_for(peer, &answer.identifier.to_string()).await?;
        }
        // It asked where it waits: what is signed for one address is good at no
        // other, where the device came again meanwhile.
        let is_its =
            |purpose: &Purpose| matches!(purpose, Purpose::LetIn { kid: of, .. } if *of == kid);
        let arrival = Arrival::of(core, &waits.home, answer, waits.brought, is_its).await?;
        let arrival = arrival.ok_or(ASKED_ANEW)?;
        let (held, waits) = (core.clone(), waits.clone());
        // A home whose storage is depleted still lets in whoever it knows, as at a
        // browser: by the link alone it may be how its administrator comes.
        let let_in = core.store.write(Lane::Control, move |tx| {
            let (rows, now) = (held.rows_mut(tx), tx.now().0);
            let known = rows.device(&kid)?;
            // It was asked as the device stood then. What lets in a new one says
            // nothing of one that its person sent away since.
            let stood = known.as_ref().map(|device| device.state);
            let asked = &arrival.question.request.purpose;
            if !matches!(asked, Purpose::LetIn { removed, .. }
                if *removed == (stood == Some(DeviceState::Removed)))
            {
                return Err(ASKED_ANEW);
            }
            if let Some(peer) = &waits.peer
                && !arrival.sets_up()
                && let Some(person) = rows.person_of(&arrival.account)?
                && person.admitted
                && rows.athanor_of(person.id)?.is_some()
                && !link::hears(&held, &rows, peer, &person, now)?
            {
                return Err(NOT_EXPECTED);
            }
            let (of, begins) = arrival.lets_in(&held, tx)?;
            // One key is one person's computer, whoever else's passkey is at it.
            if known.as_ref().is_some_and(|device| device.person != of) {
                return Err(NOT_LET_IN);
            }
            let person = rows.person(of)?.ok_or(NOT_LET_IN)?;
            // Its person knows one that comes back by the name it had.
            let name = known.map_or_else(|| waits.name.clone(), |device| device.name);
            let mut device = DeviceRow {
                kid,
                key: waits.key,
                person: of,
                calls_itself: (waits.name != name).then_some(waits.name),
                name,
                certificate: None,
                signer: arrival.signer,
                state: DeviceState::Admitted,
                at: now,
                here_at: now,
            };
            match stood {
                Some(_) => rows.set_device(&device)?,
                None => rows.add_device(&device)?,
            }
            if let Some(peer) = &waits.peer {
                link::lets_in(&held, tx, peer, &person, (kid, waits.nth))?;
            }
            let issued = certify(&held, &rows, &person, &mut device, &waits.home, now)?;
            // Whoever begins here is signed in nowhere else, and did not do it
            // without knowing.
            if !begins && stood != Some(DeviceState::Admitted) {
                let athanor = rows.athanor_of(of)?.ok_or(NOT_LET_IN)?;
                tells(&rows, &athanor, &device, now)?;
                rows.add_decision(&mut decision(of, now))?;
            }
            let at = (&waits.home, waits.ingress, waits.nth);
            connected(&held, tx, &device, (issued, true), at)
        });
        let_in.await
    }
}

/// What is written down of it, as of any change that its person made.
fn decision(person: PersonId, now: u64) -> DecisionRow {
    DecisionRow {
        id: 0,
        person,
        place: 0,
        actor: serde_json::to_string(&Actor::Person(person)).ok(),
        named: LET_IN.0.to_owned(),
        stream: false,
        scope: None,
        digest: None,
        idem: None,
        admitted: true,
        refusal: None,
        at: now,
        ended_at: Some(now),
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
    let (label, called) = match &device.calls_itself {
        Some(now) => (devices::NOW_CALLED, now),
        None => ("Name", &device.name),
    };
    let facts = vec![
        fact("Code", shown_code(&device.kid), false),
        fact(label, called.clone(), true),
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
