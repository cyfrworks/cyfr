// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a registry says it has. OCI has no search, so this is the list that
//! CYFR's own registry keeps beside its repositories (`GET /v1/entries`). A
//! registry without one says nothing, and what it has is still got by name.

use std::sync::Arc;

use prima::entry::EntryKind;
use prima::{Class, EntryRef, Reason, Refusal};
use sanctum::Admitted;
use serde::Deserialize;
use serde_json::Value;

use super::client::{Client, MAX_LIST_BYTES, NO_CREDENTIAL, Request};
use super::{Address, LOCAL, Place, chosen_for, defaults, own};
use crate::Core;
use crate::ops::RegistrySearch;
use crate::ops::registry::{Kind, Published};

const NO_LIST: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("registry_has_no_list"),
    "This registry does not say what it has. Get an entry from it by its name.",
);

const LIST_UNFIT: Refusal = Refusal::new(
    Class::SetupRequired,
    Reason::new("registry_list_credential_unfit"),
    "This registry shows what it has to nobody without a credential, and the one chosen for it may \
     not be sent to its list, /v1/entries. Choose one that may in Settings.",
);

/// What of these the person of a search can do something about.
#[cfg(test)]
pub(super) const MET: &[Refusal] = &[NO_LIST, LIST_UNFIT];

/// Where a registry that has a list keeps it.
const LIST: &str = "/v1/entries";
/// How many are asked for at once.
const PAGE: u64 = 50;
/// The last place a page begins at, as `registry.yaml` bounds `from` and `next`.
const MAX_FROM: u64 = 1_000_000;
/// The most characters of what an outsider says that are passed on.
const MAX_SAID: usize = 512;

/// A page of what a registry has.
pub(crate) struct Found {
    pub(crate) registry: String,
    pub(crate) entries: Vec<Published>,
    pub(crate) next: Option<u64>,
}

#[derive(Deserialize)]
struct Listing {
    entries: Vec<Value>,
    total: u64,
}

/// One version of an entry, as the list has it.
#[derive(Deserialize)]
struct Listed {
    kind: String,
    namespace_slug: String,
    name: String,
    version: String,
    description: Option<String>,
    status: Option<String>,
    status_reason: Option<String>,
}

impl Listed {
    /// It, if it can be got: a list may name what this home reads no
    /// reference of.
    fn published(self) -> Option<Published> {
        let Self {
            kind,
            namespace_slug: namespace,
            name,
            version,
            ..
        } = &self;
        let entry = EntryRef::parse(&format!("{kind}:{namespace}.{name}:{version}")).ok()?;
        let is_there = entry.namespace() == namespace && namespace != LOCAL;
        let said = |text: Option<String>| -> String {
            text.unwrap_or_default().chars().take(MAX_SAID).collect()
        };
        let is_deprecated = self.status.as_deref() == Some("deprecated");
        is_there.then(|| Published {
            deprecated: is_deprecated.then(|| said(self.status_reason)),
            description: said(self.description),
            entry,
        })
    }
}

/// What the page `bytes`, which begins at `from`, has, and where the next
/// one begins. None is a page that is no list.
fn read(bytes: &[u8], from: u64) -> Option<(Vec<Published>, Option<u64>)> {
    let Listing { entries, total } = serde_json::from_slice(bytes).ok()?;
    let past = from + entries.len().min(PAGE as usize) as u64;
    let next = (past > from && past < total && past <= MAX_FROM).then_some(past);
    let listed = entries.into_iter().take(PAGE as usize);
    let listed = listed.filter_map(|one| serde_json::from_value::<Listed>(one).ok());
    Some((listed.filter_map(Listed::published).collect(), next))
}

/// `text` as a value of a query.
fn escaped(text: &str) -> String {
    let byte = |byte: u8| match byte {
        b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'.' | b'_' | b'~' => {
            char::from(byte).to_string()
        }
        _ => format!("%{byte:02X}"),
    };
    text.bytes().map(byte).collect()
}

/// The path of the page that begins at `from`.
fn page(text: Option<&str>, kind: Option<EntryKind>, from: u64) -> String {
    let text = text.map(|text| format!("q={}&", escaped(text)));
    let kind = kind.map(|kind| format!("kind={}&", kind.letter()));
    let (text, kind) = (text.unwrap_or_default(), kind.unwrap_or_default());
    format!("{LIST}?{text}{kind}limit={PAGE}&offset={from}")
}

pub(super) async fn search(
    core: &Arc<Core>,
    op: Admitted<RegistrySearch>,
) -> Result<Found, Refusal> {
    let _open = core.pulls.open(op.person())?;
    let op = Arc::new(op);
    let args = op.args();
    let (cards, call) = (core.sanctum.cards(), op.clone());
    let place = core.store().read(move |tx| {
        let address = Address::parse(&call.args().registry)?;
        let (own, _) = own(&tx.athanor(&call.enter(tx)?))?;
        let (home, _) = defaults(&tx.home())?;
        let chosen = chosen_for(&own, &home, &address.to_string())?;
        // What is for the entries alone is not sent to the list.
        let list = format!("{address}{LIST}");
        let sent = match chosen {
            Some(entry) if cards.registry_reads(tx, &call, entry, &list)? => Some(entry),
            _ => None,
        };
        let place = Place {
            address,
            credential: chosen,
            namespace: None,
            signer: None,
        };
        Ok::<_, Refusal>((place, sent))
    });
    let (place, sent) = place.await?;
    let kind = args.kind.map(|kind| match kind {
        Kind::Reagent => EntryKind::Reagent,
        Kind::Tincture => EntryKind::Tincture,
        Kind::Scroll => EntryKind::Scroll,
    });
    let from = args.from.unwrap_or_default();
    let path = page(args.text.as_deref(), kind, from);
    let client = Client::new(core, &op, &place, sent).await?;
    let request = Request::get(path, "application/json", MAX_LIST_BYTES);
    let answer = client.send(request).await.map_err(|why| {
        let unsent = place.credential.is_some() && why.reason == NO_CREDENTIAL.reason;
        if unsent { LIST_UNFIT } else { why }
    })?;
    if answer.status == 404 {
        return Err(NO_LIST);
    }
    let (entries, next) = read(&answer.expect(&[200])?.body, from).ok_or(NO_LIST)?;
    Ok(Found {
        registry: place.address.to_string(),
        entries,
        next,
    })
}

#[cfg(test)]
mod tests {
    use prima::testkit::vectors;

    use super::*;

    /// The list as CYFR and its registry pin it: every entry of it is one
    /// that can be got, and nothing is asked under a name it does not read.
    #[test]
    fn the_registrys_list_is_read_as_it_is_pinned() {
        let cases = vectors("registry_wire").section("entries");
        let cases = cases.as_array().unwrap().iter();
        let lists = cases.filter(|case| case["request"]["path"] == "/v1/entries");
        let (mut read_of, mut keys) = (0, Vec::new());
        for case in lists.filter(|case| case["answer"]["status"] == 200) {
            let body = serde_json::to_vec(&case["answer"]["body"]).unwrap();
            let (found, next) = read(&body, 0).unwrap();
            let expected = case["result"]["entries"].as_array().unwrap();
            assert_eq!((found.len(), next), (expected.len(), None));
            for (found, expected) in found.iter().zip(expected) {
                let of = |name: &str| expected[name].as_str().unwrap_or_default();
                let named = ["kind", "namespace_slug", "name", "version"].map(of);
                let [kind, namespace, name, version] = named;
                let named = format!("{kind}:{namespace}.{name}:{version}");
                assert_eq!(found.entry.to_string(), named);
                assert_eq!(found.description, of("description"));
                let deprecated = of("status") == "deprecated";
                let why = deprecated.then(|| of("status_reason").to_owned());
                assert_eq!(found.deprecated, why);
                read_of += 1;
            }
            let query = case["request"]["query"].as_array().unwrap().iter();
            keys.extend(query.map(|pair| pair[0].as_str().unwrap().to_owned()));
        }
        assert!(read_of > 0);
        let asked = page(Some("a b&c"), Some(EntryKind::Scroll), 50);
        assert_eq!(asked, "/v1/entries?q=a%20b%26c&kind=s&limit=50&offset=50");
        let (_, query) = asked.split_once('?').unwrap();
        for pair in query.split('&') {
            let (key, _) = pair.split_once('=').unwrap();
            assert!(keys.iter().any(|known| known == key), "{key}");
        }
    }

    #[test]
    fn what_cannot_be_got_is_left_out_and_the_rest_is_there() {
        let one = |namespace: &str, name: &str| {
            serde_json::json!({
                "kind": "r", "namespace_slug": namespace, "name": name, "version": "1.0.0",
                "description": "x".repeat(MAX_SAID + 1),
            })
        };
        let entries = [
            one("local", "mine"),
            one("alice", "NOT ONE"),
            serde_json::json!("no entry"),
            one("example.com", "weather"),
        ];
        let page = serde_json::json!({ "entries": entries, "total": 9 });
        let (found, next) = read(&serde_json::to_vec(&page).unwrap(), 2).unwrap();
        let [found] = &found[..] else {
            panic!("one can be got")
        };
        assert_eq!(found.entry.to_string(), "r:example.com.weather:1.0.0");
        assert_eq!(found.description.len(), MAX_SAID);
        assert_eq!(next, Some(6));
        // A page past the end says that there is no more.
        let (none, next) = read(br#"{"entries":[],"total":9}"#, 50).unwrap();
        assert!(none.is_empty() && next.is_none());
        assert!(read(b"<!doctype html>", 0).is_none());
        // However much more it says there is, none begins past the bound.
        let page = |from| {
            read(br#"{"entries":[{}],"total":9000000}"#, from)
                .unwrap()
                .1
        };
        assert_eq!(page(MAX_FROM - 1), Some(MAX_FROM));
        assert_eq!(page(MAX_FROM), None);
    }
}
