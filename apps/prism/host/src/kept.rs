// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the device keeps between one start of the program and the next: the
//! account, a sign-in that waits for its return, and the homes with what each
//! calls this device. The device's key is none of it: that is `Holder`'s. The account
//! names it by its ID, and no other is theirs. Nor is the recovery key of an account
//! that was begun here (`unfinished`): what is kept of that is public.
//!
//! Each home is kept with the account it was added under. Whoever signs out
//! sees none of theirs and finds them again, and another account begins with
//! none. An account goes with all that is kept of it where its person says so, and
//! with nothing else. What a home calls this device is kept with the key it was given
//! to: by another key the device is a new one there.
//!
//! A home that has let the device in is kept with its own key, by which it is
//! known from then on (`whose`). One without that is a new one still: what such
//! a one called the device counts for nothing.
//!
//! It is kept under the address its person added it by, or under the name its
//! private link gives it, with the other ways there (`routes`): where its person
//! found it too, what it told of its ways last, and its link, with the key this
//! device has in its tunnel and the public half of that. No other home has any of
//! it.
//!
//! It is one record, read whole or not at all.

use prima::device::Id;
use prima::device::whose::HomeKey;
use prima::device::wire::{FromHome, Ways};
use prima::digest::Digest;
use prima::identity::Identifier;
use prima::identity::grammar::Home;
use prima::json::{self, Members, Value, object};
use prima::link::{PeerKey, PlainLink, is_private_host};
use semver::Version;

use crate::by_link::{ByLink, TunnelKey, home_of};
use crate::channel::Known;
use crate::links::AttemptId;
use crate::making::Begun;
use crate::routes::{Asked, Places};
use crate::signin::{Account, Attempt};
use crate::system::page::{MAX_NAME_CHARS, Seen};
use crate::wire::{Fields, Unfit, text};

const VERSION: u64 = 1;
/// The most accounts that are kept to be finished here.
const MAX_UNFINISHED: usize = 8;

/// There is a record, and it can't be read: nothing is known of what was kept, but
/// that it is there.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Unread;

/// What a home calls the device that has this key.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Client {
    pub id: Id,
    pub key: Digest,
}

/// An address that a browser has too.
fn address(value: &Value) -> Option<Home> {
    Home::parse(value.as_text()?).filter(|it| !is_private_host(it.host()))
}

/// The ways that a home alone told and that were gone to.
fn asked(value: &Value) -> Option<Vec<Asked>> {
    let one = |it: &Value| {
        let way = it.get("way")?.as_text()?.to_owned();
        let at = it.get("at")?.as_integer()?;
        Some(Asked { way, at })
    };
    value.as_list()?.iter().map(one).collect()
}

/// What a home told of its ways, as it told it.
fn told(value: &Value) -> Option<Ways> {
    match FromHome::read(value).ok()? {
        FromHome::Ways(ways) => Some(ways),
        _ => None,
    }
}

/// A home in an account's list here, whether it has let the device in or not.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct KeptHome {
    /// Whose it is.
    pub account: Identifier,
    pub home: Home,
    /// The ways there beside that address.
    pub places: Places,
    /// The key that it is known by, once that is known.
    pub home_key: Option<HomeKey>,
    /// As its person named it.
    pub name: String,
    /// None before the home has let the device in.
    pub client: Option<Client>,
}

impl KeptHome {
    fn is_of(&self, account: &Identifier, home: &Home) -> bool {
        self.account == *account && self.home == *home
    }

    /// What the home calls the device by its key of now. None where it has not
    /// let that one in, or is not known itself.
    fn client_by(&self, key: Option<Digest>) -> Option<&Id> {
        let client = self.client.as_ref().filter(|_| self.home_key.is_some())?;
        (key == Some(client.key)).then_some(&client.id)
    }

    /// The home lets the device of `key` in no more. What it called one by another
    /// key stands until it has let this one in.
    pub fn lets_out(&mut self, key: Option<Digest>) {
        self.client.take_if(|it| Some(it.key) == key);
    }

    /// What is known of the home, for the device of `key`.
    pub fn known_by(&self, key: Option<Digest>) -> Option<Known> {
        Some(Known {
            key: self.home_key?,
            client: self.client_by(key).cloned(),
        })
    }

    fn to_json(&self) -> Value {
        let mut members = Members::from([
            (
                "account".to_owned(),
                self.account.to_string().as_str().into(),
            ),
            ("home".to_owned(), self.home.as_str().into()),
            ("name".to_owned(), self.name.as_str().into()),
        ]);
        if let Some(client) = &self.client {
            let id = client.id.as_str();
            members.insert("client".to_owned(), id.into());
            members.insert("key".to_owned(), client.key.to_string().as_str().into());
        }
        if let Some(home_key) = &self.home_key {
            let key = home_key.to_string();
            members.insert("home_key".to_owned(), key.as_str().into());
        }
        let Places {
            also,
            link,
            is_link_told,
            told,
            last,
            asked,
        } = &self.places;
        if *is_link_told {
            members.insert("link_told".to_owned(), Value::Bool(true));
        }
        if let Some(last) = last {
            members.insert("last".to_owned(), last.as_str().into());
        }
        if !asked.is_empty() {
            let asked = asked.iter().map(|Asked { way, at }| {
                object([("way", way.as_str().into()), ("at", (*at).into())])
            });
            members.insert("asked".to_owned(), Value::List(asked.collect()));
        }
        if !also.is_empty() {
            let also = also.iter().map(|it| it.as_str().into()).collect();
            members.insert("also".to_owned(), Value::List(also));
        }
        if let Some(told) = told {
            let told = FromHome::Ways(told.clone()).to_json();
            members.insert("ways".to_owned(), told);
        }
        if let Some(ByLink { link, key, own }) = link {
            members.insert("link".to_owned(), link.as_str().into());
            members.insert("tunnel".to_owned(), key.hex().into());
            members.insert("own".to_owned(), own.hex().as_str().into());
        }
        Value::Object(members)
    }

    fn read(value: &Value) -> Result<Self, Unfit> {
        let fields = Fields::of(value, "home")?;
        fields.only(
            "home",
            &["account", "home", "name"],
            &[
                "client",
                "key",
                "home_key",
                "link",
                "link_told",
                "tunnel",
                "own",
                "also",
                "ways",
                "last",
                "asked",
            ],
        )?;
        let id = fields.may("client", |it| Id::parse(it.as_text()?))?;
        let key = fields.may("key", |it| Digest::parse(it.as_text()?).ok())?;
        let client = match (id, key) {
            (Some(id), Some(key)) => Some(Client { id, key }),
            (None, None) => None,
            (_, _) => return Err(Unfit("client")),
        };
        let home = fields.need("home", |it| Home::parse(it.as_text()?))?;
        let home_key = fields.may("home_key", |it| HomeKey::parse(it.as_text()?))?;
        let link = fields.may("link", |it| PlainLink::parse(it.as_text()?).ok())?;
        let tunnel = fields.may("tunnel", |it| TunnelKey::parse(it.as_text()?))?;
        let own = fields.may("own", |it| PeerKey::parse(it.as_text()?))?;
        let by = match (link, tunnel, own) {
            (Some(link), Some(key), Some(own)) => Some(ByLink { link, key, own }),
            (None, None, None) => None,
            (_, _, _) => return Err(Unfit("link")),
        };
        let is_by_link = is_private_host(home.host());
        let is_its = |by: &ByLink| {
            let is_called_so = home_of(&by.link).host() == home.host();
            home_key == Some(*by.link.home_key()) && (is_called_so || !is_by_link)
        };
        if !by.as_ref().is_none_or(is_its) {
            return Err(Unfit("link"));
        }
        let addresses = |value: &Value| {
            let all: Option<Vec<Home>> = value.as_list()?.iter().map(address).collect();
            all.filter(|all| !all.is_empty())
        };
        let also = fields.may("also", addresses)?.unwrap_or_default();
        let told = fields.may("ways", told)?;
        let link = told.as_ref().and_then(|it| it.link.as_ref());
        if link.is_some_and(|it| home_key != Some(*it.home_key())) {
            return Err(Unfit("ways"));
        }
        let is_link_told = fields.may("link_told", Value::as_bool)?.unwrap_or(false);
        let places = Places {
            also,
            is_link_told: is_link_told && by.is_some(),
            link: by,
            told,
            last: fields.may("last", |it| Home::parse(it.as_text()?))?,
            asked: fields.may("asked", asked)?.unwrap_or_default(),
        };
        // Nobody is kept whom no way leads to.
        if !places.lead_to(&home) {
            return Err(Unfit("link"));
        }
        Ok(Self {
            account: fields.need("account", |it| Identifier::parse(it.as_text()?))?,
            home,
            places,
            home_key,
            name: fields
                .need("name", |it| text(it, MAX_NAME_CHARS))?
                .to_owned(),
            client,
        })
    }
}

/// What the next start finds. It is one record, but where a write ended in such a way
/// that nobody can say: then it may be any of these.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct There(Vec<Kept>);

impl There {
    pub fn is(kept: Kept) -> Self {
        Self(vec![kept])
    }

    /// The same, or this.
    #[must_use]
    pub fn or(mut self, kept: Kept) -> Self {
        if !self.0.contains(&kept) {
            self.0.push(kept);
        }
        self
    }

    pub fn each(&self) -> impl Iterator<Item = &Kept> {
        self.0.iter()
    }

    pub fn any(&self, is_so: impl FnMut(&Kept) -> bool) -> bool {
        self.each().any(is_so)
    }

    pub fn all(&self, is_so: impl FnMut(&Kept) -> bool) -> bool {
        self.each().all(is_so)
    }
}

impl Default for There {
    /// Nothing was written yet.
    fn default() -> Self {
        Self::is(Kept::default())
    }
}

/// What its person asked for, and is not done: the next start does it before
/// anything else.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Owed {
    /// They pressed to sign out, and did not say how, nor that they stay.
    SignOut,
    /// Everything is being removed. Whether the device's key is gone by then is not
    /// known.
    Removal,
}

impl Owed {
    const ALL: [(Self, &str); 2] = [(Self::SignOut, "sign_out"), (Self::Removal, "removal")];

    fn named(name: &str) -> Option<Self> {
        let all = Self::ALL.into_iter();
        all.into_iter()
            .find(|(_, its)| *its == name)
            .map(|(it, _)| it)
    }

    fn name(self) -> &'static str {
        let its = Self::ALL.iter().find(|(it, _)| *it == self);
        its.map(|(_, name)| *name).unwrap_or_default()
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Kept {
    pub account: Option<Account>,
    pub owed: Option<Owed>,
    /// The attempt to sign in that was open.
    pub pending: Option<Attempt>,
    /// The attempts to sign in that the app began of late: one that comes back once
    /// it is over is known for its own.
    pub begun: Vec<Attempt>,
    /// The accounts that were begun here for somebody new, each once its person had saved
    /// the code and until they are in by it, in the order that they were begun in.
    pub unfinished: Vec<Begun>,
    /// The home its person was at last.
    pub shown: Option<Home>,
    /// The release the program ran as last: one that starts as a newer one
    /// says so once.
    pub release: Option<Version>,
    /// Whether its person wants no notice of what is new, and no number of it.
    pub hushed: bool,
    /// Whether its person wants the app to go on as they close its window, where
    /// they ever said so.
    pub stays: Option<bool>,
    /// Where they were told last that it is seen then, if they ever were.
    pub told_stays: Option<Seen>,
    /// Whether the app came to be of this account and its person has opened none
    /// of the homes yet that were kept for it. None is gone to before.
    pub unopened: bool,
    homes: Vec<KeptHome>,
}

impl Kept {
    /// The record `bytes` are.
    pub fn read(bytes: &[u8]) -> Result<Self, Unread> {
        let value = json::read(bytes).map_err(|_| Unread)?;
        Self::read_value(&value).map_err(|_| Unread)
    }

    fn read_value(value: &Value) -> Result<Self, Unfit> {
        let fields = Fields::of(value, "kept")?;
        fields.only(
            "kept",
            &["v", "homes"],
            &[
                "account",
                "owed",
                "pending",
                "begun",
                "unfinished",
                "shown",
                "release",
                "hushed",
                "stays",
                "told_stays",
                "unopened",
            ],
        )?;
        fields.need("v", |it| (it.as_integer()? == VERSION).then_some(()))?;
        let mut kept = Self {
            account: fields.may("account", |it| Account::read(it).ok())?,
            owed: fields.may("owed", |it| Owed::named(it.as_text()?))?,
            pending: fields.may("pending", |it| Attempt::read(it).ok())?,
            begun: fields
                .may("begun", |it| {
                    let all = it.as_list()?.iter();
                    all.map(|it| Attempt::read(it).ok()).collect()
                })?
                .unwrap_or_default(),
            unfinished: fields
                .may("unfinished", |it| {
                    let all = it.as_list()?.iter();
                    all.map(|it| Begun::read(it).ok()).collect()
                })?
                .unwrap_or_default(),
            shown: fields.may("shown", |it| Home::parse(it.as_text()?))?,
            release: fields.may("release", |it| Version::parse(it.as_text()?).ok())?,
            hushed: fields.may("hushed", Value::as_bool)?.unwrap_or_default(),
            stays: fields.may("stays", Value::as_bool)?,
            told_stays: fields.may("told_stays", |it| Seen::named(it.as_text()?))?,
            unopened: fields.may("unopened", Value::as_bool)?.unwrap_or_default(),
            homes: Vec::new(),
        };
        for home in fields.need("homes", Value::as_list)? {
            let home = KeptHome::read(home)?;
            let is_known = home.home_key.is_some();
            // One home is one row, whichever ways lead to it.
            let is_it =
                |it: &KeptHome| it.home == home.home || is_known && it.home_key == home.home_key;
            let is_twice = kept.homes_of(&home.account).any(is_it);
            if is_twice {
                return Err(Unfit("homes"));
            }
            kept.homes.push(home);
        }
        Ok(kept)
    }

    /// The record's bytes, which `read` reads back.
    pub fn write(&self) -> String {
        let homes = self.homes.iter().map(KeptHome::to_json).collect();
        let mut members = Members::from([
            ("v".to_owned(), VERSION.into()),
            ("homes".to_owned(), Value::List(homes)),
        ]);
        if let Some(account) = &self.account {
            members.insert("account".to_owned(), account.to_json());
        }
        if let Some(owed) = self.owed {
            members.insert("owed".to_owned(), owed.name().into());
        }
        if let Some(pending) = &self.pending {
            members.insert("pending".to_owned(), pending.to_json());
        }
        if !self.begun.is_empty() {
            let begun = self.begun.iter().map(Attempt::to_json).collect();
            members.insert("begun".to_owned(), Value::List(begun));
        }
        if !self.unfinished.is_empty() {
            let unfinished = self.unfinished.iter().map(Begun::to_json).collect();
            members.insert("unfinished".to_owned(), Value::List(unfinished));
        }
        if let Some(shown) = &self.shown {
            members.insert("shown".to_owned(), shown.as_str().into());
        }
        if let Some(release) = &self.release {
            members.insert("release".to_owned(), release.to_string().as_str().into());
        }
        if self.hushed {
            members.insert("hushed".to_owned(), Value::Bool(true));
        }
        if let Some(stays) = self.stays {
            members.insert("stays".to_owned(), Value::Bool(stays));
        }
        if let Some(seen) = self.told_stays {
            members.insert("told_stays".to_owned(), seen.name().into());
        }
        if self.unopened {
            members.insert("unopened".to_owned(), Value::Bool(true));
        }
        json::write(&Value::Object(members))
    }

    /// Who comes in at a start that finds this: whoever is signed in, and whoever brings
    /// back what was signed for the attempt that is open.
    pub fn lets_in(&self) -> (Option<Identifier>, Option<AttemptId>) {
        let account = self.account.as_ref().filter(|it| it.signed_in);
        let account = account.filter(|_| self.owed.is_none());
        let open = self.pending.as_ref();
        let open = open.filter(|_| self.owed != Some(Owed::Removal));
        (account.map(|it| it.identifier), open.map(|it| it.id))
    }

    /// Whether a start that finds this would do what its person wants no more, who has
    /// `next` kept: let somebody in who is not to come in, or remove what is to stay.
    pub fn is_called_off_by(&self, next: &Self) -> bool {
        let ((account, open), (next_account, next_open)) = (self.lets_in(), next.lets_in());
        let removes = |it: &Self| it.owed == Some(Owed::Removal);
        let has_any =
            next.account.is_some() || !next.unfinished.is_empty() || !next.homes.is_empty();
        account.is_some() && account != next_account
            || open.is_some() && open != next_open
            || removes(self) && !removes(next) && has_any
    }

    /// The same once it is set aside, where what came after it could not be written. The
    /// next start goes by the more careful of the two: it has whoever is signed in here
    /// signed out, takes nothing that an attempt brings back, and removes nothing.
    #[must_use]
    pub fn aside(mut self) -> Self {
        (self.owed, self.pending) = (Some(Owed::SignOut), None);
        self
    }

    /// What a start that finds this makes of it: whoever asked to be out is, and nothing
    /// is there of anybody where all of it was to be removed.
    #[must_use]
    pub fn comes_to(&self) -> Self {
        let mut kept = self.clone();
        match kept.owed.take() {
            None => {}
            Some(Owed::Removal) => kept.leave_all(),
            Some(Owed::SignOut) => {
                if let Some(account) = &mut kept.account {
                    account.signed_in = false;
                }
            }
        }
        kept
    }

    /// The homes of this account, in the order they were added.
    pub fn homes_of(&self, account: &Identifier) -> impl Iterator<Item = &KeptHome> {
        self.homes.iter().filter(move |it| it.account == *account)
    }

    fn of(&mut self, account: &Identifier, home: &Home) -> Option<&mut KeptHome> {
        self.homes.iter_mut().find(|it| it.is_of(account, home))
    }

    pub fn has(&self, account: &Identifier, home: &Home) -> bool {
        self.homes.iter().any(|it| it.is_of(account, home))
    }

    /// Whether the home has let in the device of this key.
    pub fn is_in(&self, account: &Identifier, home: &Home, key: Option<Digest>) -> bool {
        let mut homes = self.homes.iter();
        let kept = homes.find(|it| it.is_of(account, home));
        kept.is_some_and(|it| it.client_by(key).is_some())
    }

    /// The tunnel key that this account has at the home of `key`.
    pub fn tunnel(&self, account: &Identifier, key: &HomeKey) -> Option<&TunnelKey> {
        let kept = self.homes_of(account).find(|it| it.home_key == Some(*key));
        Some(&kept?.places.link.as_ref()?.key)
    }

    /// Keeps a home, with what it calls this device now and the ways
    /// there.
    pub fn put(&mut self, kept: KeptHome) {
        match self.of(&kept.account, &kept.home) {
            Some(before) => {
                (before.client, before.places) = (kept.client, kept.places);
                before.home_key = kept.home_key;
            }
            None => self.homes.push(kept),
        }
    }

    pub fn rename(&mut self, account: &Identifier, home: &Home, name: &str) {
        if let Some(kept) = self.of(account, home) {
            name.clone_into(&mut kept.name);
        }
    }

    pub fn remove(&mut self, account: &Identifier, home: &Home) {
        self.retain(|it| !it.is_of(account, home));
    }

    /// The app is of this account, as it stands now. One that it was not of
    /// until here has its person choose first where there are homes kept for it:
    /// that is kept with the account, for a start that finds no more than this.
    pub fn take_account(&mut self, account: Account) {
        let before = self.account.as_ref().map(|it| it.identifier);
        if before != Some(account.identifier) {
            let has_homes = self.homes_of(&account.identifier).next().is_some();
            self.unopened = has_homes;
        }
        // It is finished once they are in by it, with its name.
        if account.signed_in && account.handle.is_some() {
            self.unfinished
                .retain(|it| it.account() != account.identifier);
        }
        self.account = Some(account);
    }

    /// Keeps `begun`, in the place of what was of the same account.
    pub fn begins(&mut self, begun: Begun) {
        let account = begun.account();
        let its = self
            .unfinished
            .iter_mut()
            .find(|it| it.account() == account);
        match its {
            Some(its) => *its = begun,
            None => self.unfinished.push(begun),
        }
        let over = self.unfinished.len().saturating_sub(MAX_UNFINISHED);
        self.unfinished.drain(..over);
    }

    /// Nothing is kept of anybody: no account, no home and nothing that was begun.
    /// How the program goes on by itself is this computer's, and stays.
    pub fn leave_all(&mut self) {
        (self.account, self.owed) = (None, None);
        (self.pending, self.unopened) = (None, false);
        self.begun.clear();
        self.unfinished.clear();
        self.retain(|_| false);
    }

    fn is_anothers(&self, home: &KeptHome) -> bool {
        let own = self.account.as_ref().map(|it| it.identifier);
        own != Some(home.account)
    }

    /// Whether anything is kept of an account that is not the app's now.
    pub fn has_others(&self) -> bool {
        self.homes.iter().any(|it| self.is_anothers(it))
    }

    /// The home that was shown last is named no longer than it is kept.
    fn retain(&mut self, stays: impl FnMut(&KeptHome) -> bool) {
        self.homes.retain(stays);
        let homes = &self.homes;
        self.shown
            .take_if(|shown| !homes.iter().any(|it| it.home == *shown));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{Value as Json, json};

    const ALICE: &str = "per_4ee91ba73aee72e286aefcf58355ac22f64778aadfb55108293a65a9593fabb5";
    const BOB: &str = "per_b1e8c0782eb58d2ccbc1afcad8a9c2caaf0ad79e009cebab1e92083054ec057a";

    fn whole() -> Json {
        let digest = format!("sha256:{}", "7".repeat(64));
        json!({
            "v": 1,
            "account": {"identifier": ALICE, "handle": "alice", "seq": 3, "head": digest, "key": digest, "signed_in": true},
            "pending": {
                "attempt": "A".repeat(43), "expires_at": 9,
            },
            "begun": [
                {"attempt": format!("{}Q", "A".repeat(42)), "expires_at": 3},
                {"attempt": "A".repeat(43), "expires_at": 9},
            ],
            "shown": "https://alice.example",
            "release": "2.1.0",
            "hushed": true,
            "stays": false,
            "told_stays": "panel",
            "homes": [
                {"account": ALICE, "home": "https://alice.example", "name": "Alice", "client": "dev_1", "key": digest, "home_key": "A".repeat(43)},
                {
                    "account": ALICE, "home": "http://localhost:4000", "name": "This one", "home_key": "1kRloqAwklqM1JkCrv7svuGBcs0QMBRe8HXMhEV3QZQ",
                    "also": ["https://ours.example"], "last": "https://new.example", "asked": [{"way": "https://new.example", "at": 5}], "link_told": true,
                    "link": "cyfr://link/1/4000/tcAbc/1kRloqAwklqM1JkCrv7svuGBcs0QMBRe8HXMhEV3QZQ", "tunnel": "1f".repeat(32), "own": "5e".repeat(32),
                    "ways": {
                        "protocol": "cyfr-device/v1", "type": "ways", "at": 7, "addresses": ["https://new.example"],
                        "link": "cyfr://link/1/4000/tcAbc/1kRloqAwklqM1JkCrv7svuGBcs0QMBRe8HXMhEV3QZQ",
                    },
                },
                {
                    "account": ALICE, "home": "http://h-g4hdczs3qsndbmrid2bgpe6mfp.localhost:4000", "name": "Ours",
                    "link": "cyfr://link/1/4000/tcAbc/4cYxIsPrNWbu9FMUcDIval1FNltOfla7XQgPuc01Uys", "tunnel": "1f".repeat(32), "own": "5e".repeat(32), "home_key": "4cYxIsPrNWbu9FMUcDIval1FNltOfla7XQgPuc01Uys",
                },
                // The same home, added by somebody else before.
                {"account": BOB, "home": "http://localhost:4000", "name": "Bob’s"},
            ],
        })
    }

    fn read(json: &Json) -> Result<Kept, Unread> {
        Kept::read(json.to_string().as_bytes())
    }

    #[test]
    fn a_record_reads_back_as_it_was_written() {
        for json in [whole(), json!({"v": 1, "homes": []})] {
            let kept = read(&json).unwrap();
            let written = kept.write();
            assert_eq!(serde_json::from_str::<Json>(&written).unwrap(), json);
            assert_eq!(Kept::read(written.as_bytes()), Ok(kept));
        }
        assert_eq!(read(&json!({"v": 1, "homes": []})), Ok(Kept::default()));
    }

    /// What is owed is done by a start that reads it, and is nothing to be guessed.
    #[test]
    fn what_is_owed_reads_back() {
        for owed in [Owed::SignOut, Owed::Removal] {
            let mut kept = read(&whole()).unwrap();
            kept.owed = Some(owed);
            assert_eq!(Kept::read(kept.write().as_bytes()), Ok(kept));
        }
        let mut other = whole();
        other["owed"] = "update".into();
        assert_eq!(read(&other), Err(Unread));
    }

    /// Nothing is made out of a part of a record: whoever is signed in and
    /// what a home gave are not to be guessed.
    #[test]
    fn a_record_that_does_not_read_whole_is_not_read_at_all() {
        let changed = |change: &dyn Fn(&mut Json)| {
            let mut json = whole();
            change(&mut json);
            json
        };
        let refused = [
            ("another version", changed(&|it| it["v"] = 2.into())),
            ("a member more", changed(&|it| it["key"] = "x".into())),
            (
                "no homes",
                changed(&|it| drop(it.as_object_mut().unwrap().remove("homes"))),
            ),
            (
                "an account of no name",
                changed(&|it| it["account"]["identifier"] = "me".into()),
            ),
            (
                "a sign-in of no attempt",
                changed(&|it| it["pending"]["attempt"] = "".into()),
            ),
            (
                "one begun of no attempt",
                changed(&|it| it["begun"][1]["attempt"] = "".into()),
            ),
            (
                "a home of no address",
                changed(&|it| it["homes"][1]["home"] = "here".into()),
            ),
            (
                "a home of no name",
                changed(&|it| it["homes"][1]["name"] = "".into()),
            ),
            (
                "a home twice",
                changed(&|it| {
                    let home = it["homes"][1].clone();
                    it["homes"].as_array_mut().unwrap().push(home);
                }),
            ),
            (
                "a link's home by no link",
                changed(&|it| {
                    let home = it["homes"][2].as_object_mut().unwrap();
                    home.retain(|name, _| !["link", "tunnel", "own"].contains(&name.as_str()));
                }),
            ),
            (
                "one by a link without its key",
                changed(&|it| drop(it["homes"][2].as_object_mut().unwrap().remove("tunnel"))),
            ),
            (
                "one that is known by another key than its link names",
                changed(&|it| it["homes"][2]["home_key"] = "A".repeat(43).into()),
            ),
            (
                "one that no key of it is known of",
                changed(&|it| drop(it["homes"][2].as_object_mut().unwrap().remove("home_key"))),
            ),
            (
                "one by a link that lets somebody in",
                changed(&|it| {
                    let token = "0f".repeat(32);
                    let link = it["homes"][2]["link"].as_str().unwrap();
                    it["homes"][2]["link"] = format!("{link}/setup#{token}").into();
                }),
            ),
            (
                "one home in two rows",
                changed(&|it| {
                    let linked = it["homes"][2].clone();
                    it["homes"][1]["ways"]["link"] = linked["link"].clone();
                    for name in ["link", "tunnel", "own", "home_key"] {
                        it["homes"][1][name] = linked[name].clone();
                    }
                }),
            ),
            (
                "a way to another home",
                changed(&|it| it["homes"][1]["ways"]["link"] = it["homes"][2]["link"].clone()),
            ),
            (
                "an address that no browser has",
                changed(&|it| it["homes"][1]["also"] = json!([it["homes"][2]["home"]])),
            ),
            (
                "a home that calls this device by no id",
                changed(&|it| it["homes"][0]["client"] = "".into()),
            ),
            (
                "one that calls no key of it by an id",
                changed(&|it| drop(it["homes"][0].as_object_mut().unwrap().remove("key"))),
            ),
        ];
        for (why, json) in refused {
            assert_eq!(read(&json), Err(Unread), "{why}");
        }
        let whole = whole().to_string();
        for bytes in [
            &b""[..],
            b"{",
            b"null",
            &whole.as_bytes()[..whole.len() - 1],
        ] {
            assert_eq!(Kept::read(bytes), Err(Unread));
        }
    }

    /// What is there is set aside where a start by it would sign somebody in who is to be
    /// out, or remove what is to stay, and for nothing else.
    #[test]
    fn what_is_called_off_is_told_from_every_other_change() {
        let open = read(&whole()).unwrap();
        let (mut is_in, mut other) = (open.clone(), open.clone());
        is_in.pending = None;
        other.pending = open.begun.first().cloned();
        let owes = |owed: Option<Owed>, signed_in: bool| {
            let mut kept = is_in.clone();
            kept.owed = owed;
            kept.account.as_mut().unwrap().signed_in = signed_in;
            kept
        };
        let (out, asked) = (owes(None, false), owes(Some(Owed::SignOut), true));
        let removes = owes(Some(Owed::Removal), true);
        let nobodys = Kept::default();
        let mut hushed = is_in.clone();
        hushed.hushed = !is_in.hushed;
        let rows = [
            // They are to be out, whether or not they said how.
            (&is_in, &out, true),
            (&is_in, &asked, true),
            (&is_in, &nobodys, true),
            // A removal is called off, for whoever stays and for whoever does not.
            (&removes, &is_in, true),
            (&removes, &asked, true),
            (&removes, &out, true),
            // It is ended by the next start, and so is one that is begun.
            (&removes, &nobodys, false),
            (&is_in, &removes, true),
            (&asked, &removes, false),
            // They stay, or come in: the next start has them out, and that is careful.
            (&asked, &is_in, false),
            (&out, &is_in, false),
            (&nobodys, &is_in, false),
            (&is_in, &hushed, false),
            (&out, &out, false),
            // An attempt is over, or another is open in its place.
            (&open, &is_in, true),
            (&open, &other, true),
            (&open, &nobodys, true),
            (&open, &open, false),
            (&is_in, &open, false),
        ];
        for (nth, (there, next, is_called_off)) in rows.into_iter().enumerate() {
            assert_eq!(there.is_called_off_by(next), is_called_off, "{nth}");
            // By what is set aside nobody comes in, and everything is there.
            let aside = there.clone().aside();
            assert!(!aside.is_called_off_by(&out), "{nth}");
            assert_eq!(aside.lets_in(), (None, None), "{nth}");
            assert_eq!(aside.homes, there.homes);
        }
    }

    /// Whoever is of another account from now on chooses among its homes, signed
    /// in with that or later, and until they did.
    #[test]
    fn the_homes_of_another_account_wait_for_a_choice_from_its_first_record_on() {
        let mut kept = read(&whole()).unwrap();
        let alice = kept.account.clone().unwrap();
        let of = |identifier: &str, signed_in| Account {
            identifier: Identifier::parse(identifier).unwrap(),
            signed_in,
            ..alice.clone()
        };
        for signed_in in [false, true] {
            kept.take_account(of(BOB, signed_in));
            assert!(kept.unopened);
        }
        kept.unopened = false;
        kept.take_account(of(BOB, true));
        assert!(!kept.unopened, "they chose");
        kept.take_account(of(&format!("per_{}", "0".repeat(64)), true));
        assert!(!kept.unopened, "there is none to choose");
    }
}
