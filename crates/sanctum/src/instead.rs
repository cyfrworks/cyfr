// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the card of a credential that takes another's place says of the one
//! that stands there now, and of whatever has that. The commit asks the same
//! of the rows as they are by then, and is refused where the card said
//! anything else.

use std::collections::BTreeSet;
use std::fmt::Display;

use arca::AthanorRead;
use prima::confirm::{Detail, MAX_ITEMS};
use prima::teller::CredentialKind;
use prima::{Class, Reason, Refusal};

use crate::Core;
use crate::authority::StandingKind;
use crate::called::quoted;
use crate::cards::Also;
use crate::channels;
use crate::deck::{self, Goes, MAX_VALUE_CHARS, Stands, inert, shortened};
use crate::grants;
use crate::handlers::{kind_named, paths_said};
use crate::rows::{ChannelRow, EntryRow, EntryState, StandingState};
use crate::shares;
use crate::tables::Rows;

/// What the secret that is stored in a credential's place does to it.
const GONE: &str = "What it holds is gone for good once this is done.";
/// What an account that is connected again does to it.
const STAYS: &str = "It stays as it is until you have signed in.";

pub(crate) const TOO_MANY: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("too_many_have_it"),
    "More tool servers, programs, webhooks and chats have this credential than a card can name. Remove some, or give them another credential first.",
);

/// One detail of a credential: each thing that is so of it, as it is kept, and
/// what is said where nothing is.
struct Was {
    name: &'static str,
    label: &'static str,
    items: Vec<String>,
    none: &'static str,
}

impl Was {
    fn of<T: Display>(
        name: &'static str,
        label: &'static str,
        items: impl IntoIterator<Item = T>,
    ) -> Self {
        let items = items.into_iter().map(|item| item.to_string()).collect();
        let none = "There was none";
        Self {
            name,
            label,
            items,
            none,
        }
    }

    fn shown(self) -> Also {
        let mut items: Vec<_> = self.items.iter().map(|item| inert(item)).collect();
        let value = match items.len() {
            0 => Detail::Text(self.none.to_owned()),
            1 => Detail::Text(items.remove(0)),
            _ => Detail::List(items),
        };
        Also {
            name: self.name,
            label: self.label,
            value,
        }
    }
}

/// All that is known of `row` beside its name, each detail as what was so
/// until now.
fn known(row: &EntryRow) -> [Was; 13] {
    let (to, oauth) = (&row.destination, row.oauth.as_ref());
    let is_sent = !to.hosts.is_empty();
    let mut scopes = row.scopes.clone();
    scopes.sort();
    if !grants::are_scopes(&scopes) {
        scopes = vec![format!("{} things, more than a card names", scopes.len())];
    }
    let paths = if is_sent { paths_said(to) } else { Vec::new() };
    let held_back = "Held back since the restore. This puts it in use.";
    [
        Was::of(
            "was_held_back",
            "Until now: in use",
            (row.state == EntryState::Suspended).then_some(held_back),
        ),
        Was::of("was_kind", "Until now: kind", [kind_named(row.kind)]),
        Was::of("was_provider", "Until now: provider", &row.provider),
        Was::of(
            "was_client",
            "Until now: known there as",
            oauth.map(|it| &it.client_id),
        ),
        Was::of(
            "was_sign_in_url",
            "Until now: people sign in at",
            &row.sign_in_url,
        ),
        Was::of(
            "was_exchange_url",
            "Until now: its tokens come from",
            oauth.map(|it| &it.token_endpoint),
        ),
        Was {
            none: "Nowhere",
            ..Was::of("was_hosts", "Until now: CYFR sent it only to", &to.hosts)
        },
        Was::of(
            "was_port",
            "Until now: sent over, and at port",
            is_sent.then(|| format!("{}, {}", to.scheme.word(), to.port)),
        ),
        Was::of(
            "was_methods",
            "Until now: with these kinds of request",
            to.methods.iter().map(|method| method.word()),
        ),
        Was::of(
            "was_paths",
            "Until now: at these paths, and all below them",
            paths,
        ),
        Was {
            none: "In no request",
            ..Was::of(
                "was_placement",
                "Until now: sent as, with {} for the secret",
                &row.placement,
            )
        },
        Was::of("was_scopes", "Until now: the access on file", scopes),
        Was::of(
            "was_seen",
            "Until now: code may see it",
            [if row.disclosable { "yes" } else { "no" }],
        ),
    ]
}

/// What comes of a way that something has a credential, and what a card calls
/// that.
const WAYS: [(Goes, &str, &str); 3] = [
    (Goes::On, "was_had_by", "Goes on with the new one"),
    (
        Goes::Where,
        "was_had_where",
        "Goes on only where the new one may be sent",
    ),
    (Goes::No, "was_had", "Stops until you set it up again"),
];

/// Whether `it` is what a card says of those that have the credential.
pub(crate) fn is_of_holders(it: &Also) -> bool {
    WAYS.iter().any(|(_, name, _)| *name == it.name)
}

/// The webhooks and chats that go by `held`, each as its person knows it, and
/// what becomes of it once `now` stands there. They name the credential itself,
/// and so have whatever stands there: one that signs what is sent to them, or a
/// token that a chat's bridge can use. One that has ended has nothing, and one
/// that `held` was of no use to loses nothing.
fn acting_by(
    core: &Core,
    rows: &Rows<'_, '_>,
    own: &AthanorRead<'_, '_>,
    held: &EntryRow,
    now: &EntryRow,
) -> Result<Vec<(String, Goes)>, Refusal> {
    let mut acting = Vec::new();
    for standing in rows.standings_of(held.athanor)? {
        if standing.state == StandingState::Revoked {
            continue;
        }
        let channel = rows.channel(standing.id)?;
        let bridged = channel.as_ref().and_then(ChannelRow::bridged);
        let signs = |it: &EntryRow| {
            standing.signing == Some(it.id) && it.live() && it.kind == CredentialKind::Signing
        };
        let has = |it: &EntryRow| {
            signs(it) || bridged.is_some_and(|chat| channels::goes_by(&core.chats, chat, it))
        };
        let goes = match (has(held), has(now)) {
            (_, true) => Goes::On,
            (true, false) => Goes::No,
            (false, false) => continue,
        };
        let what = match (bridged, standing.kind) {
            (Some(chat), _) => format!("{} chat", chat.platform.name()),
            (None, StandingKind::Webhook) => match core.definitions.called(own, standing.id)? {
                Some(title) => format!("Webhook {}", quoted(&title)),
                None => "Webhook".to_owned(),
            },
            // Nothing signed is sent to any of these.
            (None, StandingKind::Channel | StandingKind::Schedule | StandingKind::Feed) => continue,
        };
        acting.push((format!("{what} ({})", standing.id), goes));
    }
    Ok(acting)
}

/// What becomes of whatever has `held` once `now` stands there. Each way that a
/// tool server or a program has it is said by itself, under what comes of that
/// way, as the commit decides each by itself (`deck::gives_instead`), and
/// beside them stand the webhooks and chats that go by it (`acting`).
fn had_by(
    rows: &Rows<'_, '_>,
    held: &EntryRow,
    now: &EntryRow,
    acting: &[(String, Goes)],
) -> Result<Vec<Was>, Refusal> {
    let given = deck::given_of(rows, held, now)?;
    let each: BTreeSet<_> = given.iter().map(|(it, _)| &it.definition).collect();
    let each = each.len() + acting.len();
    let mut had = Vec::new();
    for (goes, name, label) in WAYS {
        let ways = given.iter().filter(|(_, it)| *it == goes);
        let ways = ways.map(|(answer, _)| format!("{}: {}", answer.named, answer.about));
        let acting = acting.iter().filter(|(_, it)| *it == goes);
        let ways: BTreeSet<_> = ways
            .chain(acting.map(|(named, _)| named.clone()))
            .map(|said| shortened(&said, MAX_VALUE_CHARS))
            .collect();
        if each > MAX_ITEMS || ways.len() > MAX_ITEMS {
            return Err(TOO_MANY);
        }
        if !ways.is_empty() {
            had.push(Was::of(name, label, ways));
        }
    }
    Ok(had)
}

/// How many accounts were connected through the client `held` and can be
/// renewed through none once `now` stands there: an account is renewed through
/// a client of the same ID that trades at the same address.
fn cut_off(rows: &Rows<'_, '_>, held: &EntryRow, now: &EntryRow) -> Result<usize, Refusal> {
    let was = held.oauth.as_ref();
    let is_client = held.kind == CredentialKind::OauthClient;
    if !is_client || was == now.oauth.as_ref() && now.kind == held.kind {
        return Ok(0);
    }
    for other in rows.clients()? {
        let same = other.id != held.id && other.oauth.as_ref() == was;
        if same && grants::administers(rows, other.athanor)? {
            return Ok(0);
        }
    }
    let accounts = rows.accounts()?.into_iter();
    Ok(accounts.filter(|it| it.oauth.as_ref() == was).count())
}

/// What a card says of `held`, the credential whose place the secret that is
/// stored as `now` takes, if it takes any.
pub(crate) fn stored_instead(
    core: &Core,
    rows: &Rows<'_, '_>,
    own: &AthanorRead<'_, '_>,
    held: Option<&EntryRow>,
    now: &EntryRow,
) -> Result<Stands, Refusal> {
    // One whose person has not come back from its provider is none yet.
    let Some(held) = held.filter(|row| row.state != EntryState::Authorizing) else {
        return Ok(Stands::default());
    };
    let acting = acting_by(core, rows, own, held, now)?;
    instead(rows, held, now, (GONE, &acting))
}

/// The same of the account `held`, which is connected again as `now`. No
/// account signs anything, and no chat goes by one.
pub(crate) fn connected_instead(
    rows: &Rows<'_, '_>,
    held: Option<&EntryRow>,
    now: &EntryRow,
) -> Result<Stands, Refusal> {
    let Some(held) = held.filter(|row| row.state != EntryState::Authorizing) else {
        return Ok(Stands::default());
    };
    instead(rows, held, now, (STAYS, &[]))
}

/// What `held` is called and what becomes of it (`fate`), each thing of it that
/// will be otherwise, and what becomes of whatever has it.
fn instead(
    rows: &Rows<'_, '_>,
    held: &EntryRow,
    now: &EntryRow,
    (fate, acting): (&str, &[(String, Goes)]),
) -> Result<Stands, Refusal> {
    let both = known(held).into_iter().zip(known(now));
    let mut was: Vec<_> = both
        .filter_map(|(was, will)| (was.items != will.items).then_some(was))
        .collect();
    if held.preferred && !now.preferred {
        let no_more = "It is now, and is no more once this is done.";
        was.push(Was::of("was_first", "Used first", [no_more]));
    }
    if shares::end_with(rows, held, now)? {
        let end = "They end once this is done.";
        was.push(Was::of("was_shared", "What you share of it", [end]));
    }
    was.extend(had_by(rows, held, now, acting)?);
    let through = match cut_off(rows, held, now)? {
        0 => None,
        1 => Some("1. It has to be connected again.".to_owned()),
        many => Some(format!("{many}. Each has to be connected again.")),
    };
    if let Some(through) = through {
        let label = "Accounts connected through it";
        was.push(Was::of("was_through", label, [through]));
    }
    // What is shown leaves out what nobody would see: it is held to as kept.
    let kept: Vec<_> = was.iter().map(|it| (it.name, it.items.clone())).collect();
    let of = format!("{}. {fate}", quoted(&held.name));
    let mut shown = vec![Also::says("was_called", "Takes the place of", of)];
    shown.extend(was.into_iter().map(Was::shown));
    Stands::of(shown, &(held.id, &held.name, kept))
}
