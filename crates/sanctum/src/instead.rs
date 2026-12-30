// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the card of a credential that takes another's place says of the one
//! that stands there now, and of whatever has that. The commit asks the same
//! of the rows as they are by then, and is refused where the card said
//! anything else.

use std::collections::BTreeSet;
use std::fmt::Display;

use prima::confirm::{Detail, MAX_ITEMS};
use prima::dest::Scheme;
use prima::digest::Digest;
use prima::teller::CredentialKind;
use prima::{Class, Reason, Refusal};

use crate::cards::{Also, Confirmed};
use crate::deck::{self, Goes, inert};
use crate::grants;
use crate::handlers::kind_word;
use crate::rows::{EntryRow, EntryState};
use crate::shares;
use crate::tables::Rows;

/// What the secret that is stored in a credential's place does to it.
pub(crate) const GONE: &str = "What it holds is gone for good once this is done.";
/// What an account that is connected again does to it.
pub(crate) const STAYS: &str = "It stays as it is until you have signed in.";

/// What a confirmation calls the digest of what stands there, as it is kept.
pub(crate) const BOUND: &str = "was_bound";

const TOO_MANY: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("too_many_have_it"),
    "More tool servers and programs have this credential than a card can name. Remove some, or give them another credential first.",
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
    let scheme = match to.scheme {
        Scheme::Https => "https",
        Scheme::Http => "http",
    };
    let paths = if is_sent && to.paths.is_empty() {
        vec!["Every path".to_owned()]
    } else {
        to.paths.iter().map(ToString::to_string).collect()
    };
    let held_back = "Held back since the restore. This puts it in use.";
    [
        Was::of(
            "was_held_back",
            "Until now: in use",
            (row.state == EntryState::Suspended).then_some(held_back),
        ),
        Was::of("was_kind", "Until now: kind", [kind_word(row.kind)]),
        Was::of("was_provider", "Until now: provider", &row.provider),
        Was::of(
            "was_client",
            "Until now: client",
            oauth.map(|it| &it.client_id),
        ),
        Was::of(
            "was_sign_in_url",
            "Until now: its sign-in page",
            &row.sign_in_url,
        ),
        Was::of(
            "was_exchange_url",
            "Until now: where tokens come from",
            oauth.map(|it| &it.token_endpoint),
        ),
        Was {
            none: "Nowhere",
            ..Was::of("was_hosts", "Until now: sent to", &to.hosts)
        },
        Was::of(
            "was_port",
            "Until now: scheme and port",
            is_sent.then(|| format!("{scheme}, {}", to.port)),
        ),
        Was::of(
            "was_methods",
            "Until now: methods",
            to.methods.iter().map(|method| method.word()),
        ),
        Was::of("was_paths", "Until now: paths", paths),
        Was {
            none: "In no request",
            ..Was::of("was_placement", "Until now: sent as", &row.placement)
        },
        Was::of("was_scopes", "Until now: what it asked for", scopes),
        Was::of(
            "was_seen",
            "Until now: code may see it",
            [if row.disclosable { "yes" } else { "no" }],
        ),
    ]
}

/// What becomes of the tool servers and programs that have `held` once `now`
/// stands there: each way one has it is said by itself, under what comes of
/// that way, as the commit decides each by itself (`deck::gives_instead`).
fn had_by(rows: &Rows<'_, '_>, held: &EntryRow, now: &EntryRow) -> Result<Vec<Was>, Refusal> {
    let given = deck::given_of(rows, held, now)?;
    let each: BTreeSet<_> = given.iter().map(|(it, _)| &it.definition).collect();
    let mut had = Vec::new();
    for (goes, name, label) in [
        (Goes::On, "was_had_by", "Goes on with the new one"),
        (
            Goes::Where,
            "was_had_where",
            "Goes on only where the new one may be sent",
        ),
        (Goes::No, "was_had", "Stops until you set it up again"),
    ] {
        let ways = given.iter().filter(|(_, it)| *it == goes);
        let ways: BTreeSet<_> = ways
            .map(|(answer, _)| format!("{}: {}", answer.named, answer.about))
            .collect();
        if each.len() > MAX_ITEMS || ways.len() > MAX_ITEMS {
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

/// What a card says of the credential whose place is taken, and the digest of
/// all that as it is kept. Nothing, where nothing stands there.
#[derive(Default)]
pub(crate) struct Taken {
    pub(crate) shown: Vec<Also>,
    pub(crate) bound: Option<Digest>,
}

impl Taken {
    /// Whether `signed` said just this. What is shown leaves out what nobody
    /// would see, so it is the digest that is held to.
    pub(crate) fn is_as_signed(&self, signed: &Confirmed<'_>) -> bool {
        let bound = self.bound.map(|it| Detail::Text(it.to_string()));
        signed.details.get(BOUND) == bound.as_ref()
    }
}

/// What a card says of `held`, the credential whose place `now` takes, if it
/// takes any: what it is called and what becomes of it (`fate`), each thing of
/// it that will be otherwise, and what becomes of whatever has it.
pub(crate) fn instead(
    rows: &Rows<'_, '_>,
    held: Option<&EntryRow>,
    now: &EntryRow,
    fate: &str,
) -> Result<Taken, Refusal> {
    // One whose person has not come back from its provider is none yet.
    let Some(held) = held.filter(|row| row.state != EntryState::Authorizing) else {
        return Ok(Taken::default());
    };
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
    was.extend(had_by(rows, held, now)?);
    let through = match cut_off(rows, held, now)? {
        0 => None,
        1 => Some("1. It has to be connected again.".to_owned()),
        many => Some(format!("{many}. Each has to be connected again.")),
    };
    if let Some(through) = through {
        let label = "Accounts connected through it";
        was.push(Was::of("was_through", label, [through]));
    }
    let kept: Vec<_> = was.iter().map(|it| (it.name, &it.items)).collect();
    let kept = serde_json::to_string(&(held.id, &held.name, kept)).map_err(|_| deck::UNSHOWN)?;
    let bound = Digest::of(kept.as_bytes());
    let of = format!("{}. {fate}", inert(&held.name));
    let mut shown = vec![Also::says("was_called", "Takes the place of", of)];
    shown.extend(was.into_iter().map(Was::shown));
    shown.push(Also::says(BOUND, "As it stands now", bound.to_string()));
    Ok(Taken {
        shown,
        bound: Some(bound),
    })
}
