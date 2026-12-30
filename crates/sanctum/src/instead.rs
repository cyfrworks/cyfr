// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the card of a credential that takes another's place says of the one
//! that stands there now, and of whatever has that. The commit asks the same
//! of the rows as they are by then, and is refused where the card said
//! anything else.

use std::collections::BTreeMap;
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

/// What the name of each detail here begins with, and of none elsewhere.
const WAS: &str = "was_";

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

/// What becomes of the tool servers and programs that have `held`, each by
/// what its person calls it, once `now` stands there.
fn had_by(rows: &Rows<'_, '_>, held: &EntryRow, now: &EntryRow) -> Result<Vec<Also>, Refusal> {
    let mut each: BTreeMap<String, Goes> = BTreeMap::new();
    for (answer, goes) in deck::given_of(rows, held, now)? {
        // One that has it for several things is as the worst off of them.
        let worst = each.entry(inert(&answer.named)).or_insert(goes);
        *worst = (*worst).max(goes);
    }
    let mut shown = Vec::new();
    for (goes, name, label) in [
        (Goes::On, "was_had_by", "Goes on with the new one"),
        (
            Goes::Where,
            "was_had_where",
            "Goes on only where the new one may be sent",
        ),
        (Goes::No, "was_had", "Stops until you set it up again"),
    ] {
        let named = each.iter().filter(|(_, it)| **it == goes);
        let named = Was::of(name, label, named.map(|(named, _)| named));
        if named.items.len() > MAX_ITEMS {
            return Err(TOO_MANY);
        }
        if !named.items.is_empty() {
            shown.push(named.shown());
        }
    }
    Ok(shown)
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

/// What a card says of `held`, the credential whose place `now` takes, if it
/// takes any: what it is called and what becomes of it (`fate`), each thing of
/// it that will be otherwise, and what becomes of whatever has it.
pub(crate) fn instead(
    rows: &Rows<'_, '_>,
    held: Option<&EntryRow>,
    now: &EntryRow,
    fate: &str,
) -> Result<Vec<Also>, Refusal> {
    // One whose person has not come back from its provider is none yet.
    let Some(held) = held.filter(|row| row.state != EntryState::Authorizing) else {
        return Ok(Vec::new());
    };
    let of = format!("{}. {fate}", inert(&held.name));
    let mut shown = vec![Also::says("was_called", "Takes the place of", of)];
    // As they are kept, and not as they are written: a provider may be called
    // what is said where there is none.
    let both = known(held).into_iter().zip(known(now));
    let otherwise = both.filter(|(was, will)| was.items != will.items);
    shown.extend(otherwise.map(|(was, _)| was.shown()));
    if held.preferred && !now.preferred {
        let no_more = "It is now, and is no more once this is done.";
        shown.push(Also::says("was_first", "Used first", no_more));
    }
    if shares::end_with(rows, held, now)? {
        let end = "They end once this is done.";
        shown.push(Also::says("was_shared", "What you share of it", end));
    }
    shown.extend(had_by(rows, held, now)?);
    match cut_off(rows, held, now)? {
        0 => {}
        1 => shown.push(Also::says(
            "was_through",
            "Accounts connected through it",
            "1. It has to be connected again.",
        )),
        many => shown.push(Also::says(
            "was_through",
            "Accounts connected through it",
            format!("{many}. Each has to be connected again."),
        )),
    }
    debug_assert!(shown.iter().all(|it| it.name.starts_with(WAS)));
    Ok(shown)
}

/// Whether `signed` said just this of what stands there: nothing that is so no
/// more, and nothing less than is so.
pub(crate) fn is_as_signed(signed: &Confirmed<'_>, instead: &[Also]) -> bool {
    let said = signed.details.keys().filter(|name| name.starts_with(WAS));
    said.count() == instead.len() && signed.shows(instead)
}

/// The digest of what a card said of what stands there, to be held to it once
/// its person is back from somewhere else.
pub(crate) fn digest(instead: &[Also]) -> Result<Digest, Refusal> {
    let said: Vec<_> = instead
        .iter()
        .map(|it| match &it.value {
            Detail::Text(text) => (it.name, std::slice::from_ref(text)),
            Detail::List(items) => (it.name, items.as_slice()),
        })
        .collect();
    let said = serde_json::to_string(&said).map_err(|_| deck::UNSHOWN)?;
    Ok(Digest::of(said.as_bytes()))
}
