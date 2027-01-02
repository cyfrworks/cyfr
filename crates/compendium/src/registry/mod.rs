// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The registries entries are pulled from and published to: which one a
//! namespace comes from, and who has to have signed it.
//!
//! A person chooses for themselves, and the home's administrator for whoever
//! chose nothing. Until they do, it is CYFR's own. No other is asked,
//! whoever names it: what is asked of a registry goes out of the home, so an
//! address that was not there before is signed for (`add`, `offer`). No token
//! is here: a registry's credential is an entry of the vault, and the teller
//! attaches it. A registry nobody chose one for is asked as anybody would ask
//! it.

mod client;
mod oci;
mod open;
mod search;
mod signature;

use std::sync::Arc;

use arca::{
    HomeRead, HomeTx, Lane, ReadTx, Record, Row, ScopedRead, ScopedTx, StoreError, Value, WriteTx,
};
use prima::{Class, EntryId, EntryRef, Operation, Reason, Refusal, Revision};
use sanctum::{Admitted, Repeat};
use serde::{Deserialize, Serialize};

pub(crate) use client::{Names, SystemNames, publish, published, pull, would_release};
pub use client::{Published, Pulled, Released};
pub(crate) use open::Pulls;
pub(crate) use search::Found;
use signature::Signer;

use crate::Core;
use crate::ops::registry::{Defaults, Namespace, Registry};
use crate::ops::{
    RegistryAdd, RegistryDefaults, RegistryInspect, RegistryOffer, RegistrySearch, RegistrySet,
};
use crate::rows::{CORRUPT, Columns, number};
use crate::tables::{
    ADD_DEFAULTS, ADD_REGISTRIES, CompendiumTables, DEFAULTS, DROP_DEFAULTS, DROP_REGISTRIES,
    REGISTRIES,
};

/// The namespace that never leaves a home and is never pulled into one.
pub(crate) const LOCAL: &str = "local";

/// The registry a home uses until its administrator says otherwise.
const CYFRS_OWN: &str = "https://registry.cyfr.run";

/// The registries one person, or a home for everyone, has at once.
const MAX_REGISTRIES: usize = 16;

const ADDRESS_INVALID: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("registry_address_invalid"),
    "Write a registry's address as https://registry.example, with nothing after it.",
);
const NAMESPACE_INVALID: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("namespace_invalid"),
    "That isn't a valid namespace, or it is there twice.",
);
const NAMED_TWICE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("registry_named_twice"),
    "Add each registry only once.",
);
const NO_REGISTRY: Refusal = Refusal::new(
    Class::SetupRequired,
    Reason::new("registry_missing"),
    "There is no registry for this. Add one under Settings → Registries.",
);
const NOT_CHOSEN: Refusal = Refusal::new(
    Class::SetupRequired,
    Reason::new("registry_not_chosen"),
    "You don't use this registry yet. Add it under Settings → Registries first.",
);
const IN_USE: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("registry_in_use"),
    "A namespace still uses a registry you are removing. Choose another registry for it first, \
     or remove the namespace too.",
);
const CHANGED: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("registry_changed"),
    "The settings of this registry or the signing key of its namespace changed in the meantime, \
     so this was stopped. Try again.",
);
const FULL: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("registries_full"),
    "You have as many registries as you can have. Remove one first.",
);

/// Where a registry answers: its scheme, its host and its port, in one
/// spelling.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Address {
    host: String,
    port: u16,
    https: bool,
}

impl Address {
    /// `http` is for a registry on this machine and for no other: anywhere
    /// else somebody on the way could answer in its place, or read the
    /// credential that is sent.
    pub(crate) fn parse(text: &str) -> Result<Self, Refusal> {
        let (scheme, rest) = text.split_once("://").ok_or(ADDRESS_INVALID)?;
        let rest = rest.strip_suffix('/').unwrap_or(rest);
        let https = scheme == "https";
        let (host, port) = match rest.rsplit_once(':') {
            Some((host, port)) if !port.is_empty() && port.bytes().all(|b| b.is_ascii_digit()) => {
                (host, Some(port.parse().map_err(|_| ADDRESS_INVALID)?))
            }
            _ => (rest, None),
        };
        let host = host.to_ascii_lowercase();
        let label = |label: &str| {
            (1..=63).contains(&label.len())
                && !label.starts_with('-')
                && !label.ends_with('-')
                && label
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'-')
        };
        let named = host.len() <= 253 && host.split('.').all(label);
        let here = host == "localhost" || host == "127.0.0.1";
        let known = https || (scheme == "http" && here);
        let port = port.unwrap_or(if https { 443 } else { 80 });
        (named && known && port != 0)
            .then_some(Self { host, port, https })
            .ok_or(ADDRESS_INVALID)
    }

    pub(crate) fn host(&self) -> &str {
        &self.host
    }

    pub(crate) fn port(&self) -> u16 {
        self.port
    }
}

impl std::fmt::Display for Address {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let (scheme, own) = if self.https {
            ("https", 443)
        } else {
            ("http", 80)
        };
        write!(f, "{scheme}://{}", self.host)?;
        if self.port == own {
            Ok(())
        } else {
            write!(f, ":{}", self.port)
        }
    }
}

/// Which registries are used and which namespaces come from each, as a row
/// keeps it.
#[derive(Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Settings {
    pub(crate) registries: Vec<Registry>,
    pub(crate) namespaces: Vec<Namespace>,
}

impl Settings {
    /// The same in one spelling, or why it is refused.
    fn checked(mut self) -> Result<Self, Refusal> {
        let mut met = Vec::new();
        for registry in &mut self.registries {
            registry.address = Address::parse(&registry.address)?.to_string();
            if met.contains(&registry.address) {
                return Err(NAMED_TWICE);
            }
            met.push(registry.address.clone());
        }
        let mut met: Vec<String> = Vec::new();
        for of in &mut self.namespaces {
            of.registry = Address::parse(&of.registry)?.to_string();
            let named = EntryRef::parse(&format!("r:{}.a", of.namespace));
            let is_one = named.is_ok_and(|entry| entry.namespace() == of.namespace);
            if !is_one || of.namespace == LOCAL || met.contains(&of.namespace) {
                return Err(NAMESPACE_INVALID);
            }
            of.signer.as_deref().map(Signer::parse).transpose()?;
            met.push(of.namespace.clone());
        }
        Ok(self)
    }

    /// Whether the registry at `address`, in its one spelling, is one of these.
    /// That a namespace is to come from one makes it none.
    fn has(&self, address: &str) -> bool {
        self.registries.iter().any(|it| it.address == address)
    }

    /// Fails unless this may take the place of `before`, `beside` what the home
    /// has for everyone. It has no registry that was not there, and no
    /// namespace that comes from one it takes away. A namespace whose registry
    /// went otherwise is let stand: nothing is asked for it.
    fn follows(&self, before: &Self, beside: &Self) -> Result<(), Refusal> {
        let mut registries = self.registries.iter();
        if !registries.all(|it| before.has(&it.address) || beside.has(&it.address)) {
            return Err(NOT_CHOSEN);
        }
        let mut placed = self.namespaces.iter();
        placed.try_for_each(|of| match &of.registry {
            at if self.has(at) || beside.has(at) => Ok(()),
            at if before.has(at) => Err(IN_USE),
            _ if before.namespaces.contains(of) => Ok(()),
            _ => Err(NOT_CHOSEN),
        })
    }

    /// It with `registry`, in the place of the one of its address or last.
    fn with_one(mut self, registry: Registry) -> Result<Self, Refusal> {
        let address = Address::parse(&registry.address)?.to_string();
        let registry = Registry {
            address,
            ..registry
        };
        let mut there = self.registries.iter();
        match there.position(|it| it.address == registry.address) {
            Some(at) => self.registries[at] = registry,
            None if self.registries.len() >= MAX_REGISTRIES => return Err(FULL),
            None => self.registries.push(registry),
        }
        Ok(self)
    }

    fn of(&self, namespace: &str) -> Option<&Namespace> {
        self.namespaces.iter().find(|of| of.namespace == namespace)
    }

    /// What holds in a home whose administrator chose nothing.
    fn shipped() -> Self {
        let registry = Registry {
            address: CYFRS_OWN.to_owned(),
            credential: None,
        };
        Self {
            registries: vec![registry],
            namespaces: Vec::new(),
        }
    }

    fn defaults(self, at: Revision) -> Defaults {
        Defaults {
            revision: at.0,
            registries: self.registries.into_iter().map(|it| it.address).collect(),
            namespaces: self.namespaces,
        }
    }
}

/// Where one call goes, and who has to have signed what comes from there.
pub(crate) struct Place {
    pub(crate) address: Address,
    /// What the person keeps for it. None is a registry that is asked
    /// without one.
    pub(crate) credential: Option<EntryId>,
    /// The namespace that is asked for there, where it is one's entries.
    pub(crate) namespace: Option<String>,
    pub(crate) signer: Option<Signer>,
}

impl Place {
    /// What its requests are let out by.
    pub(crate) fn chosen(&self) -> Chosen {
        let held = self.namespace.clone();
        Chosen {
            address: self.address.to_string(),
            credential: self.credential,
            held: held.map(|namespace| (namespace, self.signer.clone())),
        }
    }
}

/// What the person keeps for the registry at `address`, in its one spelling,
/// if they or the home have that registry at all.
fn chosen_for(own: &Settings, home: &Settings, address: &str) -> Result<Option<EntryId>, Refusal> {
    if !own.has(address) && !home.has(address) {
        return Err(NOT_CHOSEN);
    }
    let used = own.registries.iter().find(|it| it.address == address);
    Ok(used.and_then(|it| it.credential))
}

/// Fails unless a request may still go, decided where it is let out: its
/// registry is one there is, and what was `chosen` before its name was looked
/// up is chosen still.
pub(crate) fn still_chosen<O: Operation>(
    tx: &ReadTx<'_>,
    call: &Admitted<O>,
    chosen: &Chosen,
) -> Result<(), Refusal> {
    let (own, _) = own(&tx.athanor(&call.enter(tx)?))?;
    let (home, _) = defaults(&tx.home())?;
    chosen.stands(&own, &home)
}

/// Where `namespace` comes from: the registry `asked` for, if it is one that
/// the person or the home has, the person's own choice, the home's, or
/// whichever of the two is named first. What the home
/// says has to be signed has to be, whatever the person chose.
pub(crate) fn place(
    own: &Settings,
    home: &Settings,
    namespace: &str,
    asked: Option<&str>,
) -> Result<Place, Refusal> {
    let (mine, theirs) = (own.of(namespace), home.of(namespace));
    let chosen = asked
        .or(mine.map(|of| of.registry.as_str()))
        .or(theirs.map(|of| of.registry.as_str()))
        .or(own.registries.first().map(|it| it.address.as_str()))
        .or(home.registries.first().map(|it| it.address.as_str()));
    let address = Address::parse(chosen.ok_or(NO_REGISTRY)?)?;
    let named = address.to_string();
    let credential = chosen_for(own, home, &named)?;
    Ok(Place {
        address,
        credential,
        namespace: Some(namespace.to_owned()),
        signer: held_to(own, home, namespace)?,
    })
}

/// The key `namespace` is held to: the home's, whatever its person chose, else
/// their own, else none.
fn held_to(own: &Settings, home: &Settings, namespace: &str) -> Result<Option<Signer>, Refusal> {
    let signer = |of: Option<&Namespace>| of.and_then(|of| of.signer.clone());
    let signer = signer(home.of(namespace)).or(signer(own.of(namespace)));
    signer.as_deref().map(Signer::parse).transpose()
}

/// What the requests of one call are let out by, as it stood before the
/// first of them: the registry, what its person keeps for it, and the key its
/// namespace is held to, where it is of one.
#[derive(Clone)]
pub(crate) struct Chosen {
    address: String,
    credential: Option<EntryId>,
    held: Option<(String, Option<Signer>)>,
}

impl Chosen {
    /// Fails unless all of it is chosen still. A namespace that is held to
    /// another key by now, or to one where it was held to none, is as a
    /// registry that was given another credential: what was begun is not
    /// gone on with.
    fn stands(&self, own: &Settings, home: &Settings) -> Result<(), Refusal> {
        let mut same = chosen_for(own, home, &self.address)? == self.credential;
        if let Some((namespace, signer)) = &self.held {
            same &= held_to(own, home, namespace)? == *signer;
        }
        same.then_some(()).ok_or(CHANGED)
    }
}

/// The same as `still_chosen`, in the write that keeps what a pull brought:
/// what was chosen may have changed after the last request went.
pub(crate) fn chosen_as_kept(
    tx: &WriteTx<'_>,
    rows: &impl ScopedRead,
    chosen: &Chosen,
) -> Result<(), Refusal> {
    let (own, _) = own(rows)?;
    let Kept(home, _) = Kept::of_home(tx.home::<CompendiumTables>().one(DEFAULTS, ())?);
    chosen.stands(&own, &home)
}

/// A row of settings, and the revision it is at.
struct Kept(Settings, Revision);

impl Record for Kept {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let settings = serde_json::from_str(row.text("document")?).map_err(|_| CORRUPT)?;
        Ok(Self(settings, Revision(row.count("revision")?)))
    }
}

/// What the person of `rows` chose, and where it stands.
pub(crate) fn own(rows: &impl ScopedRead) -> Result<(Settings, Revision), Refusal> {
    let kept: Option<Kept> = rows.one(REGISTRIES, ())?;
    Ok(kept.map_or_else(Default::default, |Kept(settings, at)| (settings, at)))
}

impl Kept {
    /// What the home's administrator chose, or what holds until they do.
    fn of_home(kept: Option<Self>) -> Self {
        kept.unwrap_or_else(|| Self(Settings::shipped(), Revision(0)))
    }
}

/// What holds for whoever chose nothing, and where it stands.
pub(crate) fn defaults(
    home: &HomeRead<'_, '_, CompendiumTables>,
) -> Result<(Settings, Revision), Refusal> {
    let Kept(settings, at) = Kept::of_home(home.one(DEFAULTS, ())?);
    Ok((settings, at))
}

/// Keeps `next` as what the person of `rows` chose, after what stood at `at`,
/// and answers where it stands.
pub(crate) fn keeps(
    rows: &impl ScopedTx,
    next: &Settings,
    at: Revision,
) -> Result<Revision, Refusal> {
    let document = serde_json::to_string(next).map_err(|_| CORRUPT)?;
    let document = ("document", Value::Text(&document));
    let revision = ("revision", Value::Integer(number(at.0 + 1)?));
    rows.run(ADD_REGISTRIES, [document, revision])?;
    rows.run(DROP_REGISTRIES, [revision])?;
    Ok(Revision(at.0 + 1))
}

/// The same of what holds for whoever chose nothing.
fn keeps_for_all(
    home: &HomeTx<'_, '_, CompendiumTables>,
    next: &Settings,
    at: Revision,
) -> Result<Revision, Refusal> {
    let document = serde_json::to_string(next).map_err(|_| CORRUPT)?;
    let document = ("document", Value::Text(&document));
    let revision = ("revision", Value::Integer(number(at.0 + 1)?));
    home.run(ADD_DEFAULTS, [document, revision])?;
    home.run(DROP_DEFAULTS, [revision])?;
    Ok(Revision(at.0 + 1))
}

/// Below which address everything that is asked of the registry at `address`
/// is.
fn api(address: &str) -> String {
    format!("{address}/v2/")
}

/// What a person chose, at which revision, and what holds where they chose
/// nothing.
pub(crate) struct Stands {
    pub(crate) own: Settings,
    pub(crate) at: Revision,
    pub(crate) defaults: Defaults,
}

/// What came of a change of what somebody saw.
pub(crate) enum Changed<T> {
    Done(T),
    /// It is at this revision by now, and nothing was done.
    Meanwhile(Revision),
}

pub struct Registries {
    core: Arc<Core>,
}

impl Registries {
    pub(crate) fn new(core: Arc<Core>) -> Self {
        Self { core }
    }

    /// What the caller chose, and what holds where they chose nothing.
    pub(crate) async fn inspect(&self, op: Admitted<RegistryInspect>) -> Result<Stands, Refusal> {
        let stands = self.core.store().read(move |tx| {
            let (own, at) = own(&tx.athanor(&op.enter(tx)?))?;
            let (home, of_home) = defaults(&tx.home())?;
            Ok::<_, Refusal>(Stands {
                own,
                at,
                defaults: home.defaults(of_home),
            })
        });
        stands.await
    }

    /// Has the caller's registries be what is said, whole, if they are as the
    /// caller saw them. A credential they choose for one is one they keep for
    /// it. One that was chosen before is let stand whatever became of it, so
    /// that the rest can be changed.
    pub(crate) async fn set(&self, op: Admitted<RegistrySet>) -> Result<Changed<Stands>, Refusal> {
        let cards = self.core.sanctum.cards();
        let set = self.core.store().write(Lane::Normal, move |tx| {
            let rows = tx.athanor(&op.enter(tx)?);
            let (before, at) = own(&rows)?;
            let args = op.args();
            if args.seen != at.0 {
                return Ok(Changed::Meanwhile(at));
            }
            let next = Settings {
                registries: args.registries.clone(),
                namespaces: args.namespaces.clone(),
            };
            let next = next.checked()?;
            let home = tx.home::<CompendiumTables>();
            let Kept(home, of_home) = Kept::of_home(home.one(DEFAULTS, ())?);
            next.follows(&before, &home)?;
            let chosen = next.registries.iter();
            for registry in chosen.filter(|it| !before.registries.contains(it)) {
                if let Some(credential) = registry.credential {
                    let api = api(&registry.address);
                    cards.is_for_registry(tx, &op, credential, &api, &client::bearer())?;
                }
            }
            let at = match next == before {
                true => at,
                false => keeps(&rows, &next, at)?,
            };
            Ok::<_, Refusal>(Changed::Done(Stands {
                own: next,
                at,
                defaults: home.defaults(of_home),
            }))
        });
        set.await
    }

    /// What a registry of the caller's or the home's says it has.
    pub(crate) async fn search(&self, op: Admitted<RegistrySearch>) -> Result<Found, Refusal> {
        search::search(&self.core, op).await
    }

    /// Has the caller use a registry they signed for, with the credential
    /// they chose for it, if any.
    pub(crate) async fn add(&self, op: Admitted<RegistryAdd>) -> Result<Stands, Refusal> {
        let cards = self.core.sanctum.cards();
        let added = self.core.store().write(Lane::Normal, move |tx| {
            let rows = tx.athanor(&op.enter(tx)?);
            let (before, at) = own(&rows)?;
            let args = op.args();
            let registry = Registry {
                address: args.address.clone(),
                credential: args.entry,
            };
            let next = before.with_one(registry)?;
            if let Some(credential) = args.entry {
                let address = Address::parse(&args.address)?.to_string();
                cards.is_for_registry(tx, &op, credential, &api(&address), &client::bearer())?;
            }
            // Everything that could refuse it has: the signature is used up
            // in the commit that keeps it.
            drop(op.consume_confirmation(tx)?);
            let at = keeps(&rows, &next, at)?;
            let home = tx.home::<CompendiumTables>();
            let Kept(home, of_home) = Kept::of_home(home.one(DEFAULTS, ())?);
            Ok::<_, Refusal>(Stands {
                own: next,
                at,
                defaults: home.defaults(of_home),
            })
        });
        added.await
    }

    /// The same call again, once it was made: what stands, if the registry is
    /// among it.
    pub(crate) async fn added(&self, op: Repeat<RegistryAdd>) -> Result<Stands, Refusal> {
        let added = self.core.store().read(move |tx| {
            let (own, at) = own(&op.read(tx)?)?;
            let address = Address::parse(&op.args().address)?.to_string();
            let is_there = own.registries.iter().any(|it| it.address == address);
            let (home, of_home) = defaults(&tx.home())?;
            is_there
                .then(|| Stands {
                    own,
                    at,
                    defaults: home.defaults(of_home),
                })
                .ok_or_else(Repeat::<RegistryAdd>::unanswerable)
        });
        added.await
    }

    /// Has whoever chose nothing use a registry an administrator signed for.
    pub(crate) async fn offer(&self, op: Admitted<RegistryOffer>) -> Result<Defaults, Refusal> {
        let offered = self.core.store().write(Lane::Normal, move |tx| {
            drop(op.enter(tx)?);
            let home = tx.home::<CompendiumTables>();
            let Kept(before, at) = Kept::of_home(home.one(DEFAULTS, ())?);
            let registry = Registry {
                address: op.args().address.clone(),
                credential: None,
            };
            let next = before.with_one(registry)?;
            drop(op.consume_confirmation(tx)?);
            let at = keeps_for_all(&home, &next, at)?;
            Ok::<_, Refusal>(next.defaults(at))
        });
        offered.await
    }

    /// The same call again, once it was made.
    pub(crate) async fn offered(&self, op: Repeat<RegistryOffer>) -> Result<Defaults, Refusal> {
        let offered = self.core.store().read(move |tx| {
            drop(op.enter(tx)?);
            let address = Address::parse(&op.args().address)?.to_string();
            let (home, at) = defaults(&tx.home())?;
            home.registries
                .iter()
                .any(|it| it.address == address)
                .then(|| home.defaults(at))
                .ok_or_else(Repeat::<RegistryOffer>::unanswerable)
        });
        offered.await
    }

    /// Changes what holds for everyone who chose nothing. The Gate lets the
    /// home's administrator through and nobody else.
    pub(crate) async fn set_defaults(
        &self,
        op: Admitted<RegistryDefaults>,
    ) -> Result<Changed<Defaults>, Refusal> {
        let set = self.core.store().write(Lane::Normal, move |tx| {
            // The right they were let through by still stands.
            drop(op.enter(tx)?);
            let home = tx.home::<CompendiumTables>();
            let Kept(before, at) = Kept::of_home(home.one(DEFAULTS, ())?);
            let args = op.args();
            if args.seen != at.0 {
                return Ok(Changed::Meanwhile(at));
            }
            let of = |address: &String| Registry {
                address: address.clone(),
                credential: None,
            };
            let next = Settings {
                registries: args.registries.iter().map(of).collect(),
                namespaces: args.namespaces.clone(),
            };
            let next = next.checked()?;
            next.follows(&before, &Settings::default())?;
            let at = match next == before {
                true => at,
                false => keeps_for_all(&home, &next, at)?,
            };
            Ok::<_, Refusal>(Changed::Done(next.defaults(at)))
        });
        set.await
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn registry(address: &str, credential: Option<u8>) -> Registry {
        Registry {
            address: address.to_owned(),
            credential: credential.map(|n| EntryId::mint(1, [n; 10])),
        }
    }

    fn namespace(name: &str, registry: &str, signer: Option<&str>) -> Namespace {
        Namespace {
            namespace: name.to_owned(),
            registry: registry.to_owned(),
            signer: signer.map(str::to_owned),
        }
    }

    #[test]
    fn an_address_has_one_spelling_and_goes_nowhere_else() {
        for (text, read) in [
            ("https://Registry.Example/", "https://registry.example"),
            ("https://registry.example:443", "https://registry.example"),
            (
                "https://registry.example:5000",
                "https://registry.example:5000",
            ),
            ("http://localhost:5000", "http://localhost:5000"),
            ("https://203.0.113.7", "https://203.0.113.7"),
        ] {
            assert_eq!(Address::parse(text).unwrap().to_string(), read);
        }
        for wrong in [
            "registry.example",
            "http://registry.example",
            "https://registry.example/v2",
            "https://user@registry.example",
            "https://registry.example:0",
            "https://registry.example:99999",
            "https://a..b",
            "https://",
            "ftp://registry.example",
            "https://registry.example?x",
        ] {
            assert_eq!(Address::parse(wrong), Err(ADDRESS_INVALID), "{wrong}");
        }
    }

    #[test]
    fn a_namespace_comes_from_where_its_person_or_the_home_says() {
        let own = Settings {
            registries: vec![
                registry("https://mine.example", Some(1)),
                registry("https://work.example", Some(2)),
                registry("https://bare.example", None),
            ],
            namespaces: vec![namespace("acme.com", "https://work.example", None)],
        };
        let home = Settings {
            registries: vec![registry("https://cyfr.run", None)],
            namespaces: vec![
                namespace("alice", "https://work.example", None),
                namespace("bob", "https://cyfr.run", None),
            ],
        };
        let at = |own: &Settings, of: &str, asked| {
            place(own, &home, of, asked).map(|it| it.address.to_string())
        };
        assert_eq!(at(&own, "acme.com", None).unwrap(), "https://work.example");
        assert_eq!(at(&own, "alice", None).unwrap(), "https://work.example");
        assert_eq!(at(&own, "carol", None).unwrap(), "https://mine.example");
        let asked = Some("https://mine.example");
        assert_eq!(at(&own, "acme.com", asked).unwrap(), "https://mine.example");
        assert_eq!(at(&own, "bob", None).unwrap(), "https://cyfr.run");
        // Nobody has one asked that nobody chose, however it is spelt.
        for unchosen in ["https://other.example", "https://mine.example:444"] {
            assert_eq!(at(&own, "carol", Some(unchosen)), Err(NOT_CHOSEN));
        }
        // Nor one that a namespace alone still names.
        let mut left = own.clone();
        left.registries.remove(1);
        assert_eq!(at(&left, "acme.com", None), Err(NOT_CHOSEN));
        let spelt = Some("https://Work.Example:443/");
        assert_eq!(at(&own, "carol", spelt).unwrap(), "https://work.example");
        // What its person keeps for a registry goes there, however it was
        // chosen, and to no other.
        let with = |of: &str, asked| place(&own, &home, of, asked).unwrap().credential;
        assert_eq!(with("alice", None), own.registries[1].credential);
        assert_eq!(with("bob", None), None);
        assert_eq!(with("carol", Some("https://bare.example")), None);
        let nothing = Settings::default();
        assert!(place(&nothing, &nothing, "carol", None).is_err_and(|why| why == NO_REGISTRY));
    }

    #[test]
    fn what_the_home_wants_signed_is_wanted_whatever_its_person_chose() {
        let own = Settings {
            registries: vec![registry("https://mine.example", Some(1))],
            namespaces: vec![namespace("acme.com", "https://mine.example", None)],
        };
        let key = signature::tests::signer(7);
        let home = Settings {
            registries: Vec::new(),
            namespaces: vec![namespace("acme.com", "https://cyfr.run", Some(&key))],
        };
        let found = place(&own, &home, "acme.com", None).unwrap();
        assert_eq!(found.address.to_string(), "https://mine.example");
        assert!(found.signer.is_some());
        assert!(place(&own, &home, "other", None).unwrap().signer.is_none());
    }

    #[test]
    fn settings_that_say_a_thing_twice_or_place_the_homes_own_are_refused() {
        let registries = |registries| Settings {
            registries,
            namespaces: Vec::new(),
        };
        let namespaces = |namespaces| Settings {
            registries: Vec::new(),
            namespaces,
        };
        let twice = registries(vec![
            registry("https://a.example", None),
            registry("https://A.example:443/", None),
        ]);
        assert!(twice.checked().is_err_and(|why| why == NAMED_TWICE));
        for wrong in ["local", "a..b", "A", "a b", ""] {
            let settings = namespaces(vec![namespace(wrong, "https://a.example", None)]);
            assert!(
                settings
                    .checked()
                    .is_err_and(|why| why == NAMESPACE_INVALID),
                "{wrong}"
            );
        }
        let one = || namespace("alice", "https://a.example", None);
        assert!(namespaces(vec![one(), one()]).checked().is_err());
        let unsigned = namespaces(vec![namespace("alice", "https://a.example", Some("a key"))]);
        assert!(unsigned.checked().is_err());
    }

    /// Every reason a catalog file says a registry's operation is refused for
    /// is one it is, and each that is a registry's own is said there.
    #[test]
    fn the_catalog_says_what_a_registry_is_refused_for() {
        let met = [
            ADDRESS_INVALID,
            NAMESPACE_INVALID,
            NAMED_TWICE,
            NO_REGISTRY,
            NOT_CHOSEN,
            IN_USE,
            CHANGED,
            FULL,
        ];
        let met = met.iter().chain(client::MET).chain(signature::MET);
        let met = met.chain(oci::MET).chain(open::MET).chain(search::MET);
        let mut met: Vec<&str> = met.map(|why| why.reason.as_str()).collect();
        // Sanctum's, of the credential that was chosen and of its teller.
        met.extend([
            "credentials_unavailable",
            "registry_credential_gone",
            "registry_credential_unfit",
        ]);
        met.sort_unstable();
        let mut said = Vec::new();
        for family in ["entry", "registry"] {
            let file = format!("generated/conformance/{family}.json");
            let file = prima::testkit::contracts_json(&file);
            for operation in file["operations"].as_object().unwrap().values() {
                let refuses = operation["refuses"].as_array();
                let refuses = refuses.into_iter().flatten();
                said.extend(refuses.map(|reason| reason.as_str().unwrap()));
            }
        }
        said.sort_unstable();
        said.dedup();
        assert_eq!(said, met);
    }
}
