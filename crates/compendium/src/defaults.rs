// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a version leaves its person to change, and what it is run with once
//! they did.
//!
//! A manifest writes a host as `{base_url}` where it is that of a default:
//! the host its person's address has goes in its place, and no other does. A
//! changed address says where a run may try to send, and gives nobody's
//! credential to anyone: which of them may go there is their person's to say.

use std::collections::{BTreeMap, BTreeSet};

use prima::dest::{HostPattern, PathPrefix};
use prima::entry::{EntryKind, compare_versions};
use prima::json::{self, Members, Value};
use prima::locus::authority::Egress;
use prima::net::domain_allowed;
use prima::{Class, Reason, Refusal, jcs};
use sanctum::cards::Fact;
use serde::Serialize;

use crate::manifest::{MAX_MANIFEST_BYTES, Manifest, NO_DEFAULT, Need, TOO_LARGE};
use crate::ops::entry;
use crate::rows::{CORRUPT, Changes};

const NOT_AN_ADDRESS: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("default_not_an_address"),
    "This default is an address: https:// and the name of a host, and a path if it needs one. It \
     has no port and no question mark. A / at its end makes no difference.",
);

const DO_NOT_FIT: Reason = Reason::new("changes_do_not_fit");

/// The most names a refusal says, and the most characters of each.
const MAX_NAMED: usize = 4;
const MAX_NAMED_CHARS: usize = 64;
/// The most of them that an entry's page says are used for nothing.
const MAX_UNUSED: usize = 64;
/// The most characters that one fact of a card shows.
const MAX_FACT_CHARS: usize = 512;
/// The most bytes of an address.
const MAX_ADDRESS_BYTES: usize = 512;

/// An address its person changed, whose host a manifest leaves to them.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Moved {
    /// The default it is.
    pub default: String,
    /// Where it goes now.
    pub host: String,
    /// The needs whose credential goes there for that reason alone, by name.
    pub needs: Vec<String>,
}

/// Some of the places a version sends to.
#[derive(Default)]
struct Places {
    /// Whole, each that is a default's, and whether that is as it ships.
    addresses: BTreeMap<String, bool>,
    /// The names of hosts, and patterns of them, that the manifest itself has.
    hosts: BTreeSet<String>,
}

/// Whether `wider`, the name of a host or a pattern of them, has `host` in it.
fn covers(wider: &str, host: &str) -> bool {
    let is_within = match (HostPattern::parse(host), HostPattern::parse(wider)) {
        (Ok(host), Ok(wider)) => host.is_within(&wider),
        _ => false,
    };
    wider == "*" || wider == host || is_within
}

impl Places {
    /// Whether a host or a pattern of these has the host of `place` in it, which
    /// may be sent to then, whatever becomes of `place`.
    fn reach(&self, place: &str) -> bool {
        let host = host_in(place).unwrap_or(place);
        self.hosts.iter().any(|it| covers(it, host))
    }

    /// Those that one of `places` has in it, or that are at the host of one.
    fn beside(&self, places: &BTreeSet<String>) -> BTreeSet<String> {
        let is_within = |host: &str| {
            let mut places = places.iter().map(|it| host_in(it).unwrap_or(it));
            places.any(|it| covers(it, host))
        };
        let addresses = self.addresses.keys();
        let addresses = addresses.filter(|it| host_in(it).is_some_and(is_within));
        let hosts = self.hosts.iter().filter(|it| is_within(it));
        addresses.chain(hosts).cloned().collect()
    }

    /// Those `before` did not have, as a person reads them.
    ///
    /// An address is another one by its path too: whoever answers there may be
    /// somebody else. Only where a version calls a host by its name that
    /// another has as an address, and nobody changed that, is it the same.
    fn beyond(&self, before: &Self) -> BTreeSet<String> {
        let at = |address: &str| host_in(address).map(str::to_owned);
        let has = |places: &Self, host: &str| {
            let mut addresses = places.addresses.keys();
            addresses.any(|it| at(it).as_deref() == Some(host))
        };
        let addresses = self.addresses.iter().filter(|(address, ships)| {
            let host = at(address).unwrap_or_default();
            let named = **ships && before.hosts.contains(&host) && !has(before, &host);
            !before.addresses.contains_key(*address) && !named
        });
        let is_within = |host: &str| before.hosts.iter().any(|it| covers(it, host));
        let shipped = |host: &str| {
            let mut addresses = before.addresses.iter();
            addresses.any(|(it, ships)| *ships && at(it).as_deref() == Some(host))
        };
        let hosts = self
            .hosts
            .iter()
            .filter(|it| !is_within(it) && !shipped(it));
        addresses.map(|(it, _)| it).chain(hosts).cloned().collect()
    }
}

/// Where a version sends, as it stands with what was changed of it.
#[derive(Default)]
pub(crate) struct Sends {
    requests: Places,
    /// Where each kind of credential goes that is attached to a request.
    keys: BTreeMap<String, Places>,
    /// Whether its code is shown a secret, which it may send wherever it
    /// sends.
    reads: bool,
}

impl Sends {
    /// What of it is somewhere else than `before` sent.
    pub(crate) fn beyond(&self, before: &Self) -> Elsewhere {
        let none = Places::default();
        let of = |sends: &Self, other: &Self| {
            let keys = sends.keys.iter().flat_map(|(kind, places)| {
                let there = other.keys.get(kind).unwrap_or(&none);
                places.beyond(there)
            });
            (sends.requests.beyond(&other.requests), keys.collect())
        };
        let (requests, keys) = of(self, before);
        let mut left = before.requests.beyond(&self.requests);
        left.retain(|place| !self.requests.reach(place));
        Elsewhere {
            requests,
            keys,
            stays: self.requests.beside(&left),
            left,
            reads: self.reads,
            others: Others::default(),
        }
    }
}

/// Where an entry would send that it does not send now.
#[derive(Default, Serialize)]
pub(crate) struct Elsewhere {
    requests: BTreeSet<String>,
    keys: BTreeSet<String>,
    /// Where it would send no more.
    left: BTreeSet<String>,
    /// Where it sends still, within any of that or at the same host.
    stays: BTreeSet<String>,
    /// Whether its code is shown a secret.
    reads: bool,
    /// Where another of its versions would, which runs where it is named.
    others: Others,
}

/// Where the versions of an entry that are not the chosen one would send that
/// they do not send now.
#[derive(Default, Serialize)]
pub(crate) struct Others {
    requests: BTreeSet<String>,
    keys: BTreeSet<String>,
    /// Whether the code of one that does is shown a secret.
    reads: bool,
}

impl Others {
    /// Of `versions` but the `chosen` one, which run with `was` of the
    /// defaults changed now, and would with `next`.
    pub(crate) fn of(
        chosen: &Manifest,
        versions: &[Manifest],
        was: Option<&Changes>,
        next: Option<&Changes>,
    ) -> Result<Self, Refusal> {
        let mut others = Self::default();
        if was == next {
            return Ok(others);
        }
        for version in versions.iter().filter(|it| it.entry != chosen.entry) {
            let Some(would) = version.reaches(next)? else {
                continue;
            };
            // One that is not run now sends nowhere.
            let does = version.reaches(was)?.unwrap_or_default();
            let Elsewhere {
                requests,
                keys,
                reads,
                ..
            } = would.beyond(&does);
            others.reads |= reads && !requests.is_empty();
            others.requests.extend(requests);
            others.keys.extend(keys);
        }
        Ok(others)
    }
}

/// What a card calls where an entry sends that it could send to before. It is
/// new to nobody, and left out of a card that has no room for it.
pub(crate) const STILL: &str = "Still sends to";

/// Where an entry sends that it could send to before: as many as one fact
/// holds, and how many more.
fn still(places: &[&String]) -> Option<Fact> {
    let said = |shown: usize| {
        let mut words: Vec<_> = places[..shown].iter().map(ToString::to_string).collect();
        if shown < places.len() {
            let and = if shown == 0 { "" } else { "and " };
            let more = places.len() - shown;
            words.push(format!("{and}{more} more it could send to before"));
        }
        Fact::written(STILL, words.join(", "))
    };
    let fits = |fact: &Fact| fact.value.chars().count() <= MAX_FACT_CHARS;
    let all = Some(said(places.len())).filter(fits);
    let some = || (0..places.len()).map(said).take_while(fits).last();
    all.or_else(some).filter(|_| !places.is_empty())
}

impl Elsewhere {
    /// The same, with where the others would send.
    pub(crate) fn beside(self, others: Others) -> Self {
        Self { others, ..self }
    }

    /// The same, with where the version that `would` send so sends that it did
    /// not itself, where it was named. Whatever ran beside it may have sent to
    /// that very host, and by no address.
    pub(crate) fn than_itself(mut self, would: &Sends, did: &Sends) -> Self {
        let Self { requests, keys, .. } = would.beyond(did);
        self.requests.extend(requests);
        self.keys.extend(keys);
        self
    }

    /// What its person is told of it: every place that is new, and each of them
    /// whole.
    pub(crate) fn facts(&self) -> Vec<Fact> {
        let said = |label: &str, places: &BTreeSet<String>| {
            if places.iter().eq(["*"]) {
                return vec![Fact::said(label, "Any public host")];
            }
            Fact::listed(label, places)
        };
        let others = &self.others;
        let left = if self.requests.is_empty() {
            "No longer sends to"
        } else {
            "Instead of"
        };
        let mut facts = said("Sends requests to", &self.requests);
        facts.extend(said(left, &self.left));
        let stays: Vec<_> = self.stays.difference(&self.requests).collect();
        facts.extend(still(&stays));
        facts.extend(said("Another version sends to", &others.requests));
        if self.reads && !self.requests.is_empty() || others.reads {
            let secret = "Could be sent there too: nothing limits where it goes";
            facts.push(Fact::said("A secret it can read", secret));
        }
        if self.keys != self.requests {
            facts.extend(said("Sends your credential to", &self.keys));
        }
        if others.keys != others.requests {
            facts.extend(said(
                "Another version sends your credential to",
                &others.keys,
            ));
        }
        if self.keys.is_empty() && others.keys.is_empty() {
            return facts;
        }
        let key = "Is sent there only if you allowed it for that host";
        facts.push(Fact::said("Your credential", key));
        facts
    }

    /// Whether there is any place among them.
    pub(crate) fn is_any(&self) -> bool {
        let mut places = [
            &self.requests,
            &self.keys,
            &self.others.requests,
            &self.others.keys,
        ]
        .into_iter();
        places.any(|places| !places.is_empty())
    }
}

/// A version as it is run.
pub(crate) struct Given {
    /// Every default, as its person has it.
    pub(crate) defaults: Members,
    /// What of the changes is this version's, as RFC 8785 writes it.
    pub(crate) changes: Option<String>,
    /// The defaults that were changed and this version has none of.
    pub(crate) unused: Vec<String>,
    /// The addresses the manifest leaves to its person, as they have them.
    pub(crate) addresses: Vec<String>,
    pub(crate) egress: Egress,
    pub(crate) needs: Vec<Need>,
    pub(crate) moved: Vec<Moved>,
}

/// The default whose host is meant by `host`, where it is written as one's.
pub(crate) fn named(host: &str) -> Option<&str> {
    host.strip_prefix('{')?.strip_suffix('}')
}

/// The host of the address `value` is. An address of a number is none: it
/// is of no host a credential is kept for, and one that a card has no room to
/// show is none.
fn host_in(address: &str) -> Option<&str> {
    let rest = address.strip_prefix("https://")?;
    let (host, path) = rest.split_at(rest.find('/').unwrap_or(rest.len()));
    let last = host.rsplit('.').next()?;
    let is_name = matches!(HostPattern::parse(host), Ok(HostPattern::Exact(_)))
        && last.bytes().any(|b| b.is_ascii_alphabetic())
        && !last.starts_with("0x");
    let is_path = path.is_empty() || !path.ends_with('/') && PathPrefix::parse(path).is_ok();
    (is_name && is_path && address.len() <= MAX_ADDRESS_BYTES).then_some(host)
}

fn host_of(value: &Value) -> Option<&str> {
    host_in(value.as_text()?)
}

/// The address a person wrote, if it is one: what is asked is added to it, so
/// one that ends in `/` is the same as one that does not.
fn written(value: &Value) -> Option<&str> {
    let address = value.as_text()?;
    let address = address.strip_suffix('/').unwrap_or(address);
    host_in(address).map(|_| address)
}

/// What kind of value one is, which no change of it is of another than.
fn kind(value: &Value) -> u8 {
    match value {
        Value::Null => 0,
        Value::Bool(_) => 1,
        Value::Integer(_) | Value::Float(_) => 2,
        Value::Text(_) => 3,
        Value::List(_) => 4,
        Value::Object(_) => 5,
    }
}

impl Manifest {
    /// Every default whose host the manifest names as one it reaches.
    fn addresses(&self) -> BTreeSet<&str> {
        let needed = self.needs.iter().flat_map(|need| &need.hosts);
        let hosts = self.egress.domains.iter().chain(needed);
        hosts.filter_map(|host| named(host)).collect()
    }

    /// Whether each host it names by a default is that of an address it
    /// ships, and each a credential may go to is one it reaches, whatever its
    /// person makes of the address.
    pub(crate) fn reaches_what_it_names(&self) -> bool {
        let shipped = |name: &str| self.defaults.get(name).and_then(host_of).is_some();
        let domains = &self.egress.domains;
        let reached = |host: &String| match (named(host), host.strip_prefix("*.")) {
            (Some(_), _) => domains.iter().any(|it| it == host || it == "*"),
            (None, Some(base)) => domain_allowed(&format!("any.{base}"), domains),
            (None, None) => domain_allowed(host, domains),
        };
        let mut needed = self.needs.iter().flat_map(|need| &need.hosts);
        self.addresses().into_iter().all(shipped) && needed.all(reached)
    }

    /// Why the version cannot have the default `name` be `value`.
    fn unfit(&self, name: &str, value: &Value) -> Option<Refusal> {
        let shipped = self.defaults.get(name);
        if shipped.is_none_or(|shipped| kind(shipped) != kind(value)) {
            return Some(NO_DEFAULT);
        }
        let is_address = self.addresses().contains(name);
        (is_address && written(value).is_none()).then_some(NOT_AN_ADDRESS)
    }

    /// What of `changes` a run of this version makes nothing of, and the latest
    /// of `versions` that would use it. One that has the default, and names no
    /// host by it where another does, sends to a host of its own all the same,
    /// also where what is written there is an address to none of them.
    pub(crate) fn unused(
        &self,
        versions: &[Self],
        changes: &str,
    ) -> Result<Vec<entry::Unused>, Refusal> {
        let changes = json::read(changes.as_bytes()).map_err(|_| CORRUPT)?;
        let mut unused = Vec::new();
        for (name, value) in changes.as_object().ok_or(CORRUPT)?.iter() {
            let is_own = self.unfit(name, value).is_none();
            let sends = |it: &Self| it.addresses().contains(name);
            if is_own && sends(self) {
                continue;
            }
            let uses = |it: &&Self| it.unfit(name, value).is_none() && (!is_own || sends(it));
            let of = |it: &Self| it.entry.version().map(str::to_owned);
            let latest = versions.iter().filter(uses).filter_map(of);
            let latest = latest.max_by(|a, b| compare_versions(a, b));
            if is_own && !versions.iter().any(sends) {
                continue;
            }
            unused.push(entry::Unused {
                address: is_own,
                default: name.chars().take(MAX_NAMED_CHARS).collect(),
                version: latest,
            });
        }
        unused.truncate(MAX_UNUSED);
        Ok(unused)
    }

    /// What a person changes of the version's defaults, held to them: each
    /// is one the version has, and a value it can be, or stands so already for
    /// another version.
    pub(crate) fn customized(
        &self,
        changes: &Value,
        stands: Option<&str>,
    ) -> Result<String, Refusal> {
        let stands = stands.map(|it| json::read(it.as_bytes())).transpose();
        let stands = stands.map_err(|_| CORRUPT)?;
        let stands = |name: &str| stands.as_ref().and_then(|it| it.get(name));
        for (name, value) in changes.as_object().ok_or(NO_DEFAULT)?.iter() {
            if stands(name) == Some(value) {
                continue;
            }
            if let Some(why) = self.unfit(name, value) {
                return Err(why);
            }
        }
        let canonical = jcs::canonical(changes).map_err(|_| NO_DEFAULT)?;
        (canonical.len() <= MAX_MANIFEST_BYTES)
            .then_some(canonical)
            .ok_or(TOO_LARGE)
    }

    /// The names of what `changes` has that are addresses of this version.
    pub(crate) fn addressed(&self, changes: &str) -> Result<BTreeSet<String>, Refusal> {
        let changes = json::read(changes.as_bytes()).map_err(|_| CORRUPT)?;
        let changed = |name: &&str| changes.get(name).is_some();
        let own = self.addresses().into_iter().filter(changed);
        Ok(own.map(str::to_owned).collect())
    }

    /// Refuses to run this version where the one its person uses, or used
    /// last, sends to an address they gave it and this one knows of no such: it
    /// would go on sending where they moved it from. So it does where this one
    /// alone takes for an address what they were not told is one, which it is
    /// told by being chosen, or by the changes being made again.
    pub(crate) fn follows(&self, changes: &Changes) -> Result<(), Refusal> {
        let own = self.addressed(&changes.text)?;
        let lost = changes.used.difference(&own);
        let untold = own.difference(&changes.told);
        let names: Vec<_> = lost.clone().chain(untold).map(String::as_str).collect();
        if names.is_empty() {
            return Ok(());
        }
        if lost.count() > 0 {
            return Err(self.cannot_be(&names));
        }
        // What is no address at all is to be changed, whoever is told.
        self.given(Some(&changes.text))?;
        Err(self.is_untold(&names))
    }

    /// Where a run of it that names it sends, with `changes` made of the
    /// defaults, or `None` where it is not run so.
    pub(crate) fn reaches(&self, changes: Option<&Changes>) -> Result<Option<Sends>, Refusal> {
        let follows = changes.map_or(Ok(()), |changes| self.follows(changes));
        match follows.and_then(|()| self.sends(changes.map(|it| &*it.text))) {
            Ok(sends) => Ok(Some(sends)),
            Err(why) if why.reason == DO_NOT_FIT => Ok(None),
            Err(why) => Err(why),
        }
    }

    /// What it is run with where its person changed `changes`, of this
    /// version or of another. What it has no such default for is left out.
    /// An address that it cannot send to is not: it is refused, since it would
    /// send somewhere they did not choose.
    pub(crate) fn given(&self, changes: Option<&str>) -> Result<Given, Refusal> {
        let changes = match changes {
            Some(changes) => json::read(changes.as_bytes()).map_err(|_| CORRUPT)?,
            None => Value::Object(Members::new()),
        };
        let addresses = self.addresses();
        let (mut own, mut unused, mut unfit) = (Members::new(), Vec::new(), Vec::new());
        for (name, value) in changes.as_object().ok_or(CORRUPT)?.iter() {
            if self.unfit(name, value).is_none() {
                let address = written(value).filter(|_| addresses.contains(name));
                let value = address.map_or_else(|| value.clone(), Value::from);
                own.insert(name.to_owned(), value);
            } else if addresses.contains(name) {
                unfit.push(name);
            } else {
                unused.push(name.to_owned());
            }
        }
        if !unfit.is_empty() {
            return Err(self.cannot_be(&unfit));
        }
        let changes = &own;
        let mut defaults = self.defaults.clone();
        for (name, value) in changes.iter() {
            defaults.insert(name.to_owned(), value.clone());
        }
        let (mut of, mut moved) = (BTreeMap::new(), Vec::new());
        // Whether a need's own word for a host, or another default's, is it.
        let is_at = |word: &str, host: &str| match named(word) {
            Some(other) => defaults.get(other).and_then(host_of) == Some(host),
            None => domain_allowed(host, &[word.to_owned()]),
        };
        for name in self.addresses() {
            let host = defaults.get(name).and_then(host_of).ok_or(CORRUPT)?;
            if self.defaults.get(name).and_then(host_of) != Some(host) {
                let only = |need: &&Need| {
                    let by_it = |it: &String| named(it) == Some(name);
                    let anyway = |it: &String| named(it) != Some(name) && is_at(it, host);
                    need.hosts.iter().any(by_it) && !need.hosts.iter().any(anyway)
                };
                let needs = self.needs.iter().filter(only);
                moved.push(Moved {
                    default: name.to_owned(),
                    host: host.to_owned(),
                    needs: needs.map(|need| need.name.clone()).collect(),
                });
            }
            of.insert(name.to_owned(), host.to_owned());
        }
        let hosts = |all: &[String]| -> Result<Vec<String>, Refusal> {
            let host = |it: &String| match named(it) {
                Some(name) => Ok(of.get(name).ok_or(CORRUPT)?.clone()),
                None => Ok(it.clone()),
            };
            all.iter().map(host).collect()
        };
        let needs = self.needs.iter().map(|need| {
            let hosts = hosts(&need.hosts)?;
            Ok::<_, Refusal>(Need {
                hosts,
                ..need.clone()
            })
        });
        let needs = needs.collect::<Result<_, _>>()?;
        let written = (!own.is_empty()).then(|| jcs::canonical(&Value::Object(own.clone())));
        let has = |name: &&str| defaults.get(name).and_then(Value::as_text);
        let addresses = addresses.iter().filter_map(has).map(str::to_owned);
        let addresses = addresses.collect();
        let egress = Egress {
            domains: hosts(&self.egress.domains)?,
            ..self.egress.clone()
        };
        Ok(Given {
            changes: written.transpose().map_err(|_| CORRUPT)?,
            unused,
            addresses,
            defaults,
            egress,
            needs,
            moved,
        })
    }

    /// Where a run of it sends, where `changes` were made of its defaults.
    pub(crate) fn sends(&self, changes: Option<&str>) -> Result<Sends, Refusal> {
        let given = self.given(changes)?;
        let mut sends = Sends::default();
        // Nothing but a reagent runs, whatever another says it reaches.
        if self.entry.kind != EntryKind::Reagent {
            return Ok(sends);
        }
        let add = |places: &mut Places, host: &String| match named(host) {
            Some(name) => {
                let address = given.defaults.get(name);
                let ships = self.defaults.get(name) == address;
                let address = address.and_then(Value::as_text).unwrap_or_default();
                *places.addresses.entry(address.to_owned()).or_default() |= ships;
            }
            None => drop(places.hosts.insert(host.clone())),
        };
        for host in &self.egress.domains {
            add(&mut sends.requests, host);
        }
        sends.reads = self.needs.iter().any(|need| need.attach.is_none());
        for need in self.needs.iter().filter(|need| need.attach.is_some()) {
            let keys = sends.keys.entry(need.kind.clone()).or_default();
            need.hosts.iter().for_each(|host| add(keys, host));
        }
        Ok(sends)
    }

    /// The version cannot have what its person made of these defaults: which
    /// they are, and what to do about it.
    fn cannot_be(&self, names: &[&str]) -> Refusal {
        self.does_not_fit(
            names,
            "cannot be run so. Change it again on its page under Entries, or save {} there to go \
             back to what it ships with.",
        )
    }

    /// The version would send where its person changed these defaults to, and
    /// they were not told so: which they are, and how they are.
    fn is_untold(&self, names: &[&str]) -> Refusal {
        self.does_not_fit(
            names,
            "takes that for an address to send to, which you were not told when you changed it. \
             Choose that version on its page under Entries, and it can be run. If a version is in \
             use, saving the changes there again does the same.",
        )
    }

    fn does_not_fit(&self, names: &[&str], why: &str) -> Refusal {
        let name = |name: &&str| -> String { name.escape_debug().take(MAX_NAMED_CHARS).collect() };
        let shown: Vec<_> = names.iter().take(MAX_NAMED).map(name).collect();
        let message = format!(
            "You changed {} of {}, and version {} {why}",
            shown.join(", "),
            self.entry.unversioned(),
            self.entry.version().unwrap_or_default(),
        );
        Refusal {
            message: message.into(),
            ..Refusal::new(Class::Conflict, DO_NOT_FIT, "")
        }
    }
}

#[cfg(test)]
mod tests {
    use prima::{EntryRef, ScopeSet};

    use super::*;

    const KEY: &str = r#","needs":{"key":{"type":"api_key:a","reason":"r","hosts":["{at}"],
        "attach":{"in":"header","name":"Authorization","template":"Bearer {value}"}}}"#;

    fn read(domains: &str, more: &str, defaults: &str) -> Result<Manifest, Refusal> {
        let text = format!(
            r#"{{"name":"a","publisher":"local","version":"1.0.0",
                "caps":{{"egress":{{"domains":{domains}}}}}{more},"defaults":{defaults}}}"#
        );
        let entry = EntryRef::parse("r:local.a:1.0.0").unwrap();
        Manifest::read(&entry, text.as_bytes())
    }

    fn addressed() -> Manifest {
        let defaults = r#"{"at":"https://a.example/v1","days":3}"#;
        read(r#"["{at}","b.example"]"#, KEY, defaults).unwrap()
    }

    #[test]
    fn an_address_is_that_of_a_named_host() {
        let host = |text: &str| host_of(&text.into()).map(str::to_owned);
        for (text, of) in [
            ("https://a.example", "a.example"),
            ("https://a.example/openai/v1", "a.example"),
            ("https://ollama/v1", "ollama"),
        ] {
            assert_eq!(host(text).as_deref(), Some(of), "{text}");
        }
        for text in [
            "",
            "a.example",
            "http://a.example",
            "HTTPS://a.example",
            "https://",
            "https:///v1",
            "https://A.example",
            "https://a.example.",
            "https://*.example.com",
            "https://a.example:443",
            "https://me@a.example",
            "https://a.example/",
            "https://a.example/v1/",
            "https://a.example/../v1",
            "https://a.example//v1",
            "https://a.example?at=b.example",
            "https://a.example/v1?q",
            "https://a.example/v1#f",
            "https://a.example\\@b.example",
            "https://10.0.0.1",
            "https://2130706433",
            "https://0x7f000001",
            "https://127.0x1",
            "https://[::1]",
            " https://a.example",
        ] {
            assert_eq!(host(text), None, "{text}");
        }
    }

    #[test]
    fn a_host_is_named_by_an_address_the_version_ships_and_reaches() {
        let at = r#"{"at":"https://a.example"}"#;
        assert!(read(r#"["{at}"]"#, KEY, at).is_ok());
        assert!(read(r#"["*"]"#, KEY, at).is_ok());
        for (domains, more, defaults) in [
            (r#"["{at}"]"#, KEY, "{}"),
            (r#"["{at}"]"#, KEY, r#"{"at":3}"#),
            (r#"["{at}"]"#, KEY, r#"{"at":"http://a.example"}"#),
            (r#"["*.{at}"]"#, "", at),
            (r#"["{at"]"#, "", at),
            (r#"["{}"]"#, "", at),
            // It may be made another host than the one that is reached.
            (r#"["a.example"]"#, KEY, at),
        ] {
            assert!(
                read(domains, more, defaults).is_err(),
                "{domains} {defaults}"
            );
        }
        // Nor is a host of its own reached because an address ships so.
        let own = KEY.replace("{at}", "a.example");
        assert!(read(r#"["{at}"]"#, &own, at).is_err());
    }

    #[test]
    fn a_version_is_run_with_what_its_person_made_of_it() {
        let manifest = addressed();
        let shipped = manifest.given(None).unwrap();
        assert_eq!(shipped.defaults, manifest.defaults);
        assert_eq!(shipped.egress.domains, ["a.example", "b.example"]);
        assert_eq!(shipped.needs[0].hosts, ["a.example"]);
        assert_eq!(shipped.moved, []);

        let made = r#"{"at":"https://gw.example/openai"}"#;
        let given = manifest.given(Some(made)).unwrap();
        let text = json::write(&Value::Object(given.defaults));
        assert_eq!(text, r#"{"at":"https://gw.example/openai","days":3}"#);
        // The host it ships with is reached no more, by its key least of all.
        assert_eq!(given.egress.domains, ["gw.example", "b.example"]);
        assert_eq!(given.needs[0].hosts, ["gw.example"]);
        let moved = Moved {
            default: "at".to_owned(),
            host: "gw.example".to_owned(),
            needs: vec!["key".to_owned()],
        };
        assert_eq!(given.moved, [moved]);

        // A need that names the host itself goes there whatever was changed.
        let both = KEY.replace(r#"["{at}"]"#, r#"["{at}","gw.example"]"#);
        let domains = r#"["{at}","gw.example"]"#;
        let both = read(domains, &both, r#"{"at":"https://a.example"}"#).unwrap();
        let given = both.given(Some(r#"{"at":"https://gw.example"}"#)).unwrap();
        assert_eq!(given.moved[0].needs, Vec::<String>::new());

        // Another path of the same host is no other host.
        let same = manifest.given(Some(r#"{"at":"https://a.example/v2"}"#));
        assert_eq!(same.unwrap().moved, []);
    }

    #[test]
    fn what_a_version_cannot_be_is_said_by_name() {
        let manifest = addressed();
        let changed = |text: &str| manifest.customized(&json::read(text.as_bytes()).unwrap(), None);
        assert_eq!(changed(r#"{ "days": 4 }"#), Ok(r#"{"days":4}"#.to_owned()));
        assert_eq!(changed(r#"{"days":"4"}"#), Err(NO_DEFAULT));
        assert_eq!(changed(r#"{"weeks":4}"#), Err(NO_DEFAULT));
        assert_eq!(changed(r#"{"at":"http://localhost"}"#), Err(NOT_AN_ADDRESS));

        // What stands already for another version may be said again with the
        // rest, and is none of this one's.
        let said = json::read(br#"{"days":4,"weeks":1}"#).unwrap();
        assert_eq!(manifest.customized(&said, None), Err(NO_DEFAULT));
        let whole = r#"{"days":4,"weeks":1}"#.to_owned();
        assert_eq!(
            manifest.customized(&said, Some(r#"{"weeks":1}"#)),
            Ok(whole.clone())
        );
        let given = manifest.given(Some(&whole)).unwrap();
        assert_eq!(given.changes.as_deref(), Some(r#"{"days":4}"#));
        assert_eq!(given.unused, ["weeks"]);
        assert_eq!(given.defaults.get("weeks"), None);

        let Err(why) = manifest.given(Some(r#"{"at":"http://localhost","weeks":1}"#)) else {
            panic!("it cannot be run so")
        };
        assert_eq!(
            why.message,
            "You changed at of r:local.a, and version 1.0.0 can't run with that. Change it again on its page under Entries, or save {} there to go back to its own defaults."
        );
    }

    #[test]
    fn a_version_that_knows_of_no_such_address_is_not_run_beside_one_that_moved() {
        let (moved, days) = (r#"{"at":"https://gw.example"}"#, r#"{"days":4}"#);
        let addressed = addressed();
        // It has the default, and sends to a host of its own all the same.
        let at = r#"{"at":"https://a.example","days":3}"#;
        let own = KEY.replace("{at}", "a.example");
        let named = read(r#"["a.example"]"#, &own, at).unwrap();
        let changes = |text: &str, used: &Manifest, there: &[&Manifest]| {
            let there: Vec<_> = there.iter().map(|it| (*it).clone()).collect();
            Changes::of(text.to_owned(), ScopeSet::default(), used, &there).unwrap()
        };
        let both = [&addressed, &named];
        assert!(named.follows(&changes(moved, &addressed, &both)).is_err());
        assert_eq!(named.follows(&changes(days, &addressed, &both)), Ok(()));
        for it in both {
            assert_eq!(it.follows(&changes(moved, &named, &both)), Ok(()));
        }
        // What only a version takes for an address that was not there yet.
        let before = changes(moved, &named, &[&named]);
        let why = addressed.follows(&before).unwrap_err();
        assert_eq!(why.reason, DO_NOT_FIT);
        assert_eq!(
            why.message,
            "You changed at of r:local.a, and version 1.0.0 takes that for an address to send to, \
             which you were not told when you changed it. Choose that version on its page under \
             Entries, and it can be run. If a version is in use, saving the changes there again \
             does the same."
        );
        assert_eq!(named.follows(&before), Ok(()));
        // And it can, by either.
        for used in both {
            assert_eq!(addressed.follows(&changes(moved, used, &both)), Ok(()));
        }
        // What is no address is to be changed whoever is told.
        let unfit = changes(r#"{"at":"nowhere"}"#, &named, &[&named]);
        let why = addressed.follows(&unfit).unwrap_err();
        assert!(why.message.contains("can't run with that"), "{why:?}");
    }

    #[test]
    fn what_stays_is_said_as_far_as_one_fact_holds_it() {
        let says = |places: &[String]| {
            let stays = places.iter().cloned().collect();
            let elsewhere = Elsewhere {
                stays,
                ..Elsewhere::default()
            };
            let facts = elsewhere.facts();
            assert!(facts.len() <= 1);
            facts.into_iter().next().map(|it| it.value)
        };
        assert_eq!(says(&[]), None);
        // Two that fill a fact to the last letter, and a letter more.
        let host = |first: &str, long: usize| format!("{first}{}", "m".repeat(long - 1));
        let (a, b) = (host("a", 255), host("b", 255));
        let whole = format!("{a}, {b}");
        assert_eq!(whole.len(), MAX_FACT_CHARS);
        assert_eq!(says(&[a.clone(), b]), Some(whole));
        let one = format!("{a}, and 1 more it could send to before");
        assert_eq!(says(&[a, host("b", 256)]), Some(one));
        // One that leaves no room for how many more there are.
        let none = "2 more it could send to before".to_owned();
        assert_eq!(says(&[host("a", 500), host("b", 20)]), Some(none));
    }
}
