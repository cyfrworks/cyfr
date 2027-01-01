// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the rows of a home say of its Gate, for a test that holds every
//! call to `contracts/authority.json`: each decision whole, where a card
//! stands, and people and standings in whatever state a table names.

use prima::Actor;
use prima::chat::Platform;
use prima::identity::State;
use prima::json;

use super::*;
use crate::authority::StandingKind;
use crate::rows::{
    AthanorRow, Bridged, CardState, Carried, ChannelRow, PendingCode, PersonRow, StandingRow,
};

/// One decision of a home's own Gate, with everything its row says of the
/// call.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Decision {
    pub person: PersonId,
    pub actor: Option<Actor>,
    pub named: String,
    pub stream: bool,
    /// The shared thread it reached, where it named one.
    pub scope: Option<String>,
    /// Of its arguments, where the call holds its key.
    pub digest: Option<Digest>,
    pub idem: Option<String>,
    pub admitted: bool,
    pub refusal: Option<Refusal>,
    pub ended: bool,
    /// What it came to, of one that was answered.
    pub came_to: Option<CameTo>,
    /// How many more calls it stands for.
    pub more: u64,
}

/// The number of the last decision `sanctum` has written.
pub async fn last_decision(sanctum: &Sanctum) -> u64 {
    let core = sanctum.core.clone();
    let read = sanctum
        .core
        .store
        .read(move |tx| core.rows(tx).last_decision(None).map_err(Refusal::from));
    read.await
        .expect("the decisions are counted")
        .unwrap_or_default()
}

/// Every decision `sanctum` keeps of those after the number `after`, in
/// order.
pub async fn decisions(sanctum: &Sanctum, after: u64) -> Vec<Decision> {
    let core = sanctum.core.clone();
    let read = sanctum.core.store.read(move |tx| {
        let rows = core.rows(tx);
        let mut written = Vec::new();
        for id in after + 1..=rows.last_decision(None)?.unwrap_or_default() {
            let Some(row) = rows.decision(id)? else {
                continue;
            };
            let actor = row.actor.as_deref().map(serde_json::from_str);
            let refusal = row.refusal.as_deref().map(serde_json::from_str);
            written.push(Decision {
                person: row.person,
                actor: actor.map(|actor| actor.expect("an actor reads")),
                named: row.named,
                stream: row.stream,
                scope: row.scope,
                digest: row.digest,
                idem: row.idem,
                admitted: row.admitted,
                refusal: refusal.map(|refusal| refusal.expect("a refusal reads")),
                ended: row.ended_at.is_some(),
                came_to: row.came_to,
                more: row.more,
            });
        }
        Ok::<_, Refusal>(written)
    });
    read.await.expect("the decisions are read")
}

/// The state of `card`, by the word `contracts/authority.json` has for it.
pub async fn card_state(sanctum: &Sanctum, card: CardId) -> &'static str {
    card_stands(sanctum, card).await.0
}

/// The same, with how often `card` was changed since it was raised.
pub async fn card_stands(sanctum: &Sanctum, card: CardId) -> (&'static str, u64) {
    let core = sanctum.core.clone();
    let read = sanctum
        .core
        .store
        .read(move |tx| core.rows(tx).card(card).map_err(Refusal::from));
    let row = read.await.expect("the card's row is read");
    let row = row.expect("the card is kept");
    let state = match row.state {
        CardState::Open => "open",
        CardState::Left => "left",
        CardState::Settled => "settled",
        CardState::Spent => "spent",
        CardState::Expired => "expired",
        CardState::Withdrawn => "withdrawn",
    };
    (state, row.revision)
}

/// What a home has read of an account, for a row nobody signs in by: a log
/// that is one, and of nobody here.
fn a_log() -> String {
    static READ: std::sync::OnceLock<String> = std::sync::OnceLock::new();
    let read = || {
        let entries = alice().log;
        let entries: Vec<_> = entries.iter().map(|it| json::read(it.as_bytes())).collect();
        let entries: Result<Vec<_>, _> = entries.into_iter().collect();
        let state = State::walk(&entries.expect("a log is JSON"), &crate::people::Curves);
        json::write(&state.expect("the log is whole").to_json())
    };
    READ.get_or_init(read).clone()
}

/// Someone the home lets in, of the account it answers: one the door knows
/// by its name, though nobody signs in with it. Each `number` is another
/// person.
pub async fn lodger(sanctum: &Sanctum, number: u64, administrator: bool) -> (PersonId, String) {
    let core = sanctum.core.clone();
    let id = PersonId::mint(3, numbered(number));
    let account = format!("per_{}", Digest::of(id.to_string().as_bytes()).hex());
    let named = account.clone();
    let written = sanctum.core.store.write(Lane::Normal, move |tx| {
        let rows = core.rows_mut(tx);
        rows.add_person(&PersonRow {
            id,
            account: named,
            administrator,
            admitted: true,
            rev: 1,
            log: a_log(),
            read_at: tx.now().0,
            paused: crate::rows::Paused::No,
            closed_after: None,
            unread: false,
        })?;
        rows.add_athanor(&AthanorRow {
            id: athanor_of(id),
            person: id,
            name: ATHANOR.to_owned(),
            state: AthanorState::Live,
            rev: 1,
            archived_at: None,
        })
    });
    written.await.expect("the person's rows are written");
    (id, account)
}

/// A standing a test has made without the operation that makes one. Each
/// `number` is another.
pub struct Made {
    pub number: u64,
    pub kind: StandingKind,
    /// Whether a chat calls with a token of its own, and no bridge carries it.
    pub by_token: bool,
    /// Why it is suspended, where it is.
    pub suspended: Option<&'static str>,
    pub revoked: bool,
}

/// What a chat that is `unpaired` waits for, as its bot is sent it.
pub const CODE: &str = "CODE234567";

/// Puts `made` in the rows as a standing of `person`'s, with the chat it is:
/// one of `bot`, or one whose token is its own id.
pub async fn stands(sanctum: &Sanctum, person: PersonId, bot: EntryId, made: Made) -> StandingId {
    let core = sanctum.core.clone();
    let id = StandingId::mint(3, numbered(made.number));
    let written = sanctum.core.store.write(Lane::Normal, move |tx| {
        let (rows, now) = (core.rows_mut(tx), tx.now().0);
        let athanor = rows.athanor_of(person)?.expect("they have an athanor").id;
        rows.add_standing(&StandingRow {
            id,
            athanor,
            kind: made.kind,
            state: match made.suspended {
                _ if made.revoked => StandingState::Revoked,
                Some(reason) => StandingState::Suspended(reason.to_owned()),
                None => StandingState::Active,
            },
            signing: None,
            rev: 1,
            made_at: now,
        })?;
        let waits = made.suspended == Some(crate::standings::UNPAIRED);
        let said = |what: &str| (!waits).then(|| format!("{what}-{}", made.number));
        match made.kind {
            StandingKind::Channel => rows.add_channel(&ChannelRow {
                standing: id,
                athanor,
                allow_once: false,
                by: if made.by_token {
                    Carried::Token {
                        label: format!("Chat {}", made.number),
                        hash: Digest::of(id.to_string().as_bytes()),
                    }
                } else {
                    Carried::Bridge(Bridged {
                        platform: Platform::Telegram,
                        bot,
                        opener: None,
                        verify: None,
                        chat: said("chat"),
                        user: said("user"),
                        paired_by: said("message"),
                        code: waits.then(|| PendingCode {
                            hash: crate::channels::hashed(CODE),
                            expires_at: now + 60_000,
                            tries: 0,
                        }),
                    })
                },
            }),
            StandingKind::Schedule | StandingKind::Webhook | StandingKind::Feed => Ok(()),
        }
    });
    written.await.expect("the standing's rows are written");
    id
}
