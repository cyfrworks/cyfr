// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the device keeps between one start of the program and the next: the
//! account, a sign-in that waits for its return, and the homes with what each
//! calls this device. The device's key is none of it: that is `Holder`'s.
//!
//! Each home is kept with the account it was added under. Whoever signs out
//! sees none of theirs and finds them again, and another account begins with
//! none. An account goes with all that is kept of it once its log lists the
//! device no more, or its person says so. What a home calls this device is kept with the key it was given to:
//! by another key the device is a new one there.
//!
//! It is one record, read whole or not at all.

use prima::device::Id;
use prima::digest::Digest;
use prima::identity::Identifier;
use prima::identity::grammar::Home;
use prima::json::{self, Members, Value};
use semver::Version;

use crate::signin::{Account, Pending};
use crate::system::page::MAX_NAME_CHARS;
use crate::wire::{Fields, Unfit, text};

const VERSION: u64 = 1;

/// There is a record, and it does not read: nothing is known of what was
/// kept.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Unread;

/// What a home calls the device that has this key.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Client {
    pub id: Id,
    pub key: Digest,
}

/// A home the device is enrolled at, or asks to be.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct KeptHome {
    /// Whose it is.
    pub account: Identifier,
    pub home: Home,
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
    /// let that one in.
    pub fn client_by(&self, key: Option<Digest>) -> Option<&Id> {
        let client = self.client.as_ref()?;
        (key == Some(client.key)).then_some(&client.id)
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
        Value::Object(members)
    }

    fn read(value: &Value) -> Result<Self, Unfit> {
        let fields = Fields::of(value, "home")?;
        fields.only("home", &["account", "home", "name"], &["client", "key"])?;
        let id = fields.may("client", |it| Id::parse(it.as_text()?))?;
        let key = fields.may("key", |it| Digest::parse(it.as_text()?).ok())?;
        let client = match (id, key) {
            (Some(id), Some(key)) => Some(Client { id, key }),
            (None, None) => None,
            (_, _) => return Err(Unfit("client")),
        };
        Ok(Self {
            account: fields.need("account", |it| Identifier::parse(it.as_text()?))?,
            home: fields.need("home", |it| Home::parse(it.as_text()?))?,
            name: fields
                .need("name", |it| text(it, MAX_NAME_CHARS))?
                .to_owned(),
            client,
        })
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Kept {
    pub account: Option<Account>,
    pub pending: Option<Pending>,
    /// What the app began of late, each attempt to sign in and the key made for
    /// it: one that comes back once it is over is known for its own.
    pub begun: Vec<Pending>,
    /// The home its person was at last.
    pub shown: Option<Home>,
    /// The release the program ran as last: one that starts as a newer one
    /// says so once.
    pub release: Option<Version>,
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
            &["account", "pending", "begun", "shown", "release"],
        )?;
        fields.need("v", |it| (it.as_integer()? == VERSION).then_some(()))?;
        let mut kept = Self {
            account: fields.may("account", |it| Account::read(it).ok())?,
            pending: fields.may("pending", |it| Pending::read(it).ok())?,
            begun: fields
                .may("begun", |it| {
                    let all = it.as_list()?.iter();
                    all.map(|it| Pending::read(it).ok()).collect()
                })?
                .unwrap_or_default(),
            shown: fields.may("shown", |it| Home::parse(it.as_text()?))?,
            release: fields.may("release", |it| Version::parse(it.as_text()?).ok())?,
            homes: Vec::new(),
        };
        for home in fields.need("homes", Value::as_list)? {
            let home = KeptHome::read(home)?;
            if kept.has(&home.account, &home.home) {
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
        if let Some(pending) = &self.pending {
            members.insert("pending".to_owned(), pending.to_json());
        }
        if !self.begun.is_empty() {
            let begun = self.begun.iter().map(Pending::to_json).collect();
            members.insert("begun".to_owned(), Value::List(begun));
        }
        if let Some(shown) = &self.shown {
            members.insert("shown".to_owned(), shown.as_str().into());
        }
        if let Some(release) = &self.release {
            members.insert("release".to_owned(), release.to_string().as_str().into());
        }
        json::write(&Value::Object(members))
    }

    /// Whether `before` had somebody signed in who is not signed in here. A
    /// start that went by `before` would sign them in again.
    pub fn signs_out(&self, before: &Self) -> bool {
        let signed_in = |it: &Self| {
            let account = it.account.as_ref().filter(|it| it.signed_in);
            account.map(|it| it.identifier)
        };
        signed_in(before).is_some() && signed_in(self) != signed_in(before)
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

    /// Keeps a home, with what it calls this device now.
    pub fn put(&mut self, account: Identifier, home: &Home, name: &str, client: Option<Client>) {
        match self.of(&account, home) {
            Some(kept) => kept.client = client,
            None => self.homes.push(KeptHome {
                account,
                home: home.clone(),
                name: name.to_owned(),
                client,
            }),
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

    /// The app has this account no more: nothing of it is kept.
    pub fn leave_account(&mut self) {
        if let Some(account) = self.account.take() {
            self.begun.clear();
            self.retain(|it| it.account != account.identifier);
        }
    }

    fn is_anothers(&self, home: &KeptHome) -> bool {
        let own = self.account.as_ref().map(|it| it.identifier);
        own != Some(home.account)
    }

    /// Whether anything is kept of an account that is not the app's now.
    pub fn has_others(&self) -> bool {
        self.homes.iter().any(|it| self.is_anothers(it))
    }

    /// Nothing is kept of any account but the app's own.
    pub fn leave_others(&mut self) {
        let own = self.account.as_ref().map(|it| it.identifier);
        self.begun.clear();
        self.retain(|it| own == Some(it.account));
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
            "account": {"identifier": ALICE, "handle": "alice", "seq": 3, "head": digest, "signed_in": true},
            "pending": {
                "attempt": "A".repeat(43), "kid": digest, "expires_at": 9, "account": ALICE,
            },
            "begun": [
                {"attempt": format!("{}Q", "A".repeat(42)), "kid": digest, "expires_at": 3},
                {"attempt": "A".repeat(43), "kid": digest, "expires_at": 9},
            ],
            "shown": "https://alice.example",
            "release": "2.1.0",
            "homes": [
                {"account": ALICE, "home": "https://alice.example", "name": "Alice", "client": "dev_1", "key": digest},
                {"account": ALICE, "home": "http://localhost:4000", "name": "This one"},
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
                "one begun for no key",
                changed(&|it| drop(it["begun"][0].as_object_mut().unwrap().remove("kid"))),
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

    #[test]
    fn signing_out_is_told_from_every_other_change() {
        let signed_in = read(&whole()).unwrap();
        let mut signed_out = signed_in.clone();
        signed_out.account.as_mut().unwrap().signed_in = false;
        let mut waits_no_more = signed_in.clone();
        waits_no_more.pending = None;
        assert!(signed_out.signs_out(&signed_in));
        assert!(Kept::default().signs_out(&signed_in));
        for (now, before) in [
            (&waits_no_more, &signed_in),
            (&signed_in, &signed_out),
            (&signed_out, &signed_out),
            (&signed_in, &Kept::default()),
        ] {
            assert!(!now.signs_out(before));
        }
    }
}
