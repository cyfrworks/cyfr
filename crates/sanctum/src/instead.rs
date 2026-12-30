// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the card of a credential that takes another's place says of the one
//! that stands there now. The commit asks the same of the rows as they are by
//! then, and is refused where the card did not say it.

use std::fmt::Display;

use prima::Refusal;
use prima::confirm::Detail;
use prima::dest::Scheme;

use crate::cards::Also;
use crate::deck::inert;
use crate::handlers::kind_word;
use crate::rows::{EntryRow, EntryState};
use crate::shares;
use crate::tables::Rows;

/// What the secret that is stored in a credential's place does to it.
pub(crate) const GONE: &str = "What it holds is gone for good once this is done.";
/// What an account that is connected again does to it.
pub(crate) const STAYS: &str = "It stays as it is until you have signed in.";

/// A detail that lists `items`, or says `none` where there are none.
fn each<T: Display>(
    name: &'static str,
    label: &'static str,
    items: impl IntoIterator<Item = T>,
    none: &str,
) -> Also {
    let mut items: Vec<_> = items
        .into_iter()
        .map(|item| inert(&item.to_string()))
        .collect();
    let value = match items.len() {
        0 => Detail::Text(none.to_owned()),
        1 => Detail::Text(items.remove(0)),
        _ => Detail::List(items),
    };
    Also { name, label, value }
}

/// All that is known of `row` beside its name, each detail as what was so
/// until now.
fn known(row: &EntryRow) -> [Also; 12] {
    let (to, oauth) = (&row.destination, row.oauth.as_ref());
    let mut scopes = row.scopes.clone();
    scopes.sort();
    let methods = to.methods.iter().map(|method| method.word());
    let scheme = match to.scheme {
        Scheme::Https => "https",
        Scheme::Http => "http",
    };
    let goes = (!to.hosts.is_empty()).then(|| format!("{scheme}, {}", to.port));
    let every_path = if to.hosts.is_empty() {
        "None"
    } else {
        "Every path"
    };
    let seen = if row.disclosable { "yes" } else { "no" };
    [
        each("was_kind", "Until now: kind", [kind_word(row.kind)], ""),
        each("was_provider", "Until now: provider", &row.provider, "None"),
        each(
            "was_client",
            "Until now: client",
            oauth.map(|it| &it.client_id),
            "None",
        ),
        each(
            "was_sign_in_url",
            "Until now: its sign-in page",
            &row.sign_in_url,
            "None",
        ),
        each(
            "was_exchange_url",
            "Until now: where tokens come from",
            oauth.map(|it| &it.token_endpoint),
            "Nowhere",
        ),
        each("was_hosts", "Until now: sent to", &to.hosts, "Nowhere"),
        each("was_port", "Until now: scheme and port", goes, "None"),
        each("was_methods", "Until now: methods", methods, "None"),
        each("was_paths", "Until now: paths", &to.paths, every_path),
        each(
            "was_placement",
            "Until now: sent as",
            &row.placement,
            "In no request",
        ),
        each("was_scopes", "Until now: what it asked for", scopes, "None"),
        each("was_seen", "Until now: code may see it", [seen], ""),
    ]
}

/// What a card says of `held`, the credential whose place `now` takes, if it
/// takes any: what it is called and what becomes of it (`fate`), each thing of
/// it that will be otherwise, and what ends with it.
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
    let mut shown = vec![Also::says("instead_of", "Takes the place of", of)];
    let both = known(held).into_iter().zip(known(now));
    shown.extend(both.filter_map(|(was, will)| (was.value != will.value).then_some(was)));
    if held.preferred && !now.preferred {
        let no_more = "It is now, and is no more once this is done.";
        shown.push(Also::says("was_first", "Used first", no_more));
    }
    if shares::end_with(rows, held, now)? {
        let end = "They end once this is done.";
        shown.push(Also::says("was_shared", "What you share of it", end));
    }
    Ok(shown)
}
