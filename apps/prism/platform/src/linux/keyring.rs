// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The device's key in the desktop's own keyring, which any desktop's brings
//! by the Secret Service. A seed is an item of the keyring that programs use
//! where they name none, and what protects it at rest is what opens that
//! keyring. The item goes by the key's public half.
//!
//! Which key is the device's is said by a file beside it, that public half
//! alone. So whoever asks which it is opens no seed, whether or not the keyring
//! is locked, and another takes its place in one step. A seed is read for one
//! signature and overwritten.
//!
//! A key that is let go while the keyring is locked is nobody's from then on. A
//! file says which that is until its item is deleted, once the keyring is open
//! (`clears`): an item that no file names may be another installation's.
//!
//! A keyring may be locked, most often on a computer that signs its person in
//! by itself. The device is locked with it, and the keyring's own window asks
//! them to open it: as the program starts, when they have a key made, and
//! whenever the host has them asked. Nothing waits for them.
//!
//! One that asks its person for every item it keeps or gives, as KeePassXC
//! does, is no keyring for this: a device proves itself with nobody there.

use std::collections::HashMap;
use std::fs;
use std::io::{self, Write as _};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};

use prism_host::app::NAME;
use prism_host::keys::{
    Attended, ConfirmRecord, Holder, HolderError, HolderKind, PublicKey, Seed, Signature,
    Unattended,
};
use prism_host::lock::{DeviceState, LockWatch as _};
use prism_host::outside::SystemDraw;
use prism_host::prima::b64;
use prism_host::signin::Attempt;
use zbus::blocking::connection::Builder;
use zbus::blocking::{Connection, Proxy};
use zbus::zvariant::{ObjectPath, OwnedObjectPath, OwnedValue, Value};

use super::login::Watch;
use super::sealed::{ALGORITHM, Agreed, agree};
use super::{ANSWERS_WITHIN, NOWHERE, Service, asked, connected, property, signals, starts};
use crate::own;

pub const SERVICE: Service = Service {
    name: "org.freedesktop.secrets",
    under: "/org/freedesktop/secrets",
};
const KEEPER: &str = "org.freedesktop.Secret.Service";
const COLLECTION: &str = "org.freedesktop.Secret.Collection";
const ITEM: &str = "org.freedesktop.Secret.Item";
const PROMPT: &str = "org.freedesktop.Secret.Prompt";

/// Why an item cannot be had.
#[derive(Debug)]
enum Shut {
    /// There is a keyring, and no such item.
    Absent,
    /// Its person has to open the keyring, or to make their first.
    Locked,
    /// There is no keyring, or none that does what it is asked.
    Failed,
}

impl From<zbus::Error> for Shut {
    fn from(_: zbus::Error) -> Self {
        Self::Failed
    }
}

impl From<zbus::zvariant::Error> for Shut {
    fn from(_: zbus::zvariant::Error) -> Self {
        Self::Failed
    }
}

impl From<Shut> for HolderError {
    fn from(shut: Shut) -> Self {
        match shut {
            Shut::Absent => Self::Absent,
            Shut::Locked => Self::Locked,
            Shut::Failed => Self::Unavailable,
        }
    }
}

/// Which keys the device has, each by its public half in a file of the app's
/// own folder.
#[derive(Clone)]
pub struct Records(PathBuf);

#[derive(Clone, Copy)]
enum Which {
    Own,
    Pending,
}

impl Records {
    pub fn of(folder: &Path) -> Self {
        Self(folder.to_owned())
    }

    fn path(&self, which: Which) -> PathBuf {
        self.0.join(match which {
            Which::Own => "device.pub",
            Which::Pending => "pending.pub",
        })
    }

    /// Where it says which key was the one of `which`, and is to be deleted. One
    /// has room for it: the next is made only as all that are left are deleted.
    fn left(&self, which: Which) -> PathBuf {
        self.path(which).with_extension("left")
    }

    fn read(&self, which: Which) -> Option<PublicKey> {
        key_in(&self.path(which))
    }

    /// Has the one of `which` be nobody's, and to be deleted.
    fn lets_go(&self, which: Which) -> Result<(), HolderError> {
        fs::rename(self.path(which), self.left(which)).map_err(|why| match why.kind() {
            io::ErrorKind::NotFound => HolderError::Absent,
            _ => HolderError::Unavailable,
        })
    }

    /// Keeps the pending one, in the place of the last.
    fn begins(&self, key: &PublicKey) -> io::Result<()> {
        own::folder(&self.0)?;
        let next = self.0.join("next.pub");
        // One that a program before this left there.
        let _ = fs::remove_file(&next);
        own::file(&next)?.write_all(b64::encode_url(&key.0).as_bytes())?;
        fs::rename(next, self.path(Which::Pending))
    }

    /// Has the pending one be the device's own.
    fn adopts(&self) -> io::Result<()> {
        fs::rename(self.path(Which::Pending), self.path(Which::Own))
    }
}

fn key_in(path: &Path) -> Option<PublicKey> {
    let key = b64::decode_url(&fs::read_to_string(path).ok()?)?;
    key.try_into().map(PublicKey).ok()
}

pub struct Keyring {
    watch: Watch,
    records: Records,
}

impl Keyring {
    pub fn new(watch: Watch, records: Records) -> Self {
        Self { watch, records }
    }

    fn signs(&self, message: &[u8]) -> Result<Signature, HolderError> {
        let key = self.records.read(Which::Own).ok_or(HolderError::Absent)?;
        let is_open = || match self.watch.state() {
            DeviceState::Unlocked => Ok(()),
            _ => Err(Shut::Locked),
        };
        visits(|ring| {
            is_open()?;
            let seed = ring.read(&key)?;
            // The keyring may have taken its time over it.
            is_open()?;
            Ok(seed.sign(message))
        })
    }
}

impl Holder for Keyring {
    fn kind(&self) -> HolderKind {
        HolderKind::Software
    }

    fn key(&self) -> Option<PublicKey> {
        let key = self.records.read(Which::Own)?;
        let found = visits(|ring| ring.find(&key).map(drop));
        // A keyring that is open and has it no more was emptied.
        (found != Err(HolderError::Absent)).then_some(key)
    }

    fn create_pending(&self, _: &Attempt) -> Result<PublicKey, HolderError> {
        let made = visits(|ring| {
            // What an attempt before this one left goes, and never the
            // device's own.
            ring.sweeps(self.records.read(Which::Own).as_ref())?;
            let seed = Seed::drawn(&SystemDraw);
            ring.stores(&seed)?;
            self.records.begins(&seed.key()).map_err(|_| Shut::Failed)?;
            Ok(seed.key())
        });
        if made == Err(HolderError::Locked) {
            self.asks_to_open();
        }
        made
    }

    fn adopt(&self) -> Result<(), HolderError> {
        let pending = self.records.read(Which::Pending);
        let pending = pending.ok_or(HolderError::Absent)?;
        visits(|ring| ring.find(&pending).map(drop))?;
        let before = self.records.read(Which::Own);
        self.records
            .adopts()
            .map_err(|_| HolderError::Unavailable)?;
        if let Some(before) = before.filter(|it| *it != pending) {
            // One that stays signs nothing, and goes as the next is made.
            let _ = visits(|ring| ring.deletes(&before));
        }
        Ok(())
    }

    fn destroy_pending(&self) -> Result<(), HolderError> {
        self.records.lets_go(Which::Pending)?;
        self.deletes_left(Which::Pending)
    }

    /// Which key it is stays known until the keyring has it no more: whoever is
    /// told that it is there still has it destroyed again.
    fn destroy_device(&self) -> Result<(), HolderError> {
        let key = self.records.read(Which::Own).ok_or(HolderError::Absent)?;
        let gone = visits(|ring| ring.deletes(&key));
        if matches!(gone, Ok(()) | Err(HolderError::Absent)) {
            let _ = fs::remove_file(self.records.path(Which::Own));
        }
        gone
    }

    fn disown_device(&self) {
        if self.records.lets_go(Which::Own).is_ok() {
            let _ = self.deletes_left(Which::Own);
        }
    }

    fn clears(&self) {
        for which in [Which::Own, Which::Pending] {
            let _ = self.deletes_left(which);
        }
    }

    fn sign_unattended(&self, what: Unattended<'_>) -> Result<Signature, HolderError> {
        self.signs(&what.message())
    }

    fn sign_confirmation(
        &self,
        _: Attended,
        record: &ConfirmRecord,
    ) -> Result<Signature, HolderError> {
        self.signs(&record.message())
    }

    fn asks_to_open(&self) {
        has_it_opened(self.records.clone());
    }
}

impl Keyring {
    /// Deletes the item of the one that was let go last, where there is one. It
    /// stays known until the keyring has it no more.
    fn deletes_left(&self, which: Which) -> Result<(), HolderError> {
        let left = self.records.left(which);
        let Some(key) = key_in(&left) else {
            return Ok(());
        };
        let gone = visits(|ring| ring.deletes(&key));
        if matches!(gone, Ok(()) | Err(HolderError::Absent)) {
            let _ = fs::remove_file(left);
        }
        gone
    }
}

/// Whether the device's key is locked away, or where it has none, whether one
/// could not be kept.
pub fn is_locked(records: &Records) -> bool {
    let locked = visits(|ring| match records.read(Which::Own) {
        Some(key) => ring.find(&key).map(drop),
        None if ring.is_locked()? => Err(Shut::Locked),
        None => Ok(()),
    });
    locked == Err(HolderError::Locked)
}

/// Has the keyring's own window ask its person to open it, or to make their
/// first, unless it asks them already.
pub fn has_it_opened(records: Records) {
    static ASKS: AtomicBool = AtomicBool::new(false);
    if ASKS.swap(true, Ordering::AcqRel) {
        return;
    }
    starts(move || {
        // Whatever comes of it, the keyring says how it stands after.
        let own = records.read(Which::Own);
        let _ = Ring::visited().and_then(|ring| ring.opens(own.as_ref()));
        ASKS.store(false, Ordering::Release);
    });
}

fn visits<T: Send>(does: impl FnOnce(&Ring) -> Result<T, Shut> + Send) -> Result<T, HolderError> {
    let done = asked(|| does(&Ring::visited()?));
    Ok(done.unwrap_or(Err(Shut::Failed))?)
}

/// The keyring, as one connection asks it.
struct Ring(Connection);

impl Ring {
    /// GNOME's keyring writes down whoever is new to it beside their first
    /// question, and now and then answers that before it has: with an error, or
    /// as if there were nothing. So the first is one whose answer says nothing.
    fn visited() -> Result<Self, Shut> {
        let ring = Self(connected(Builder::session(), ANSWERS_WITHIN)?);
        let greets = ring
            .at(SERVICE.under, KEEPER)?
            .call_method("ReadAlias", &("default",));
        match greets {
            Ok(_) | Err(zbus::Error::MethodError(..)) => Ok(ring),
            Err(why) => Err(why.into()),
        }
    }

    fn at<'a>(
        &self,
        path: impl TryInto<ObjectPath<'a>, Error: Into<zbus::Error>>,
        interface: &'static str,
    ) -> Result<Proxy<'a>, Shut> {
        Ok(Proxy::new(&self.0, SERVICE.name, path, interface)?)
    }

    /// The items with `attributes` that are open, and those that are locked.
    fn search(
        &self,
        attributes: &HashMap<&str, String>,
    ) -> Result<(Vec<OwnedObjectPath>, Vec<OwnedObjectPath>), Shut> {
        let keeper = self.at(SERVICE.under, KEEPER)?;
        Ok(keeper.call("SearchItems", &(attributes,))?)
    }

    /// The keyring programs use where they name none.
    fn default(&self) -> Result<Option<OwnedObjectPath>, Shut> {
        let keeper = self.at(SERVICE.under, KEEPER)?;
        let path: OwnedObjectPath = keeper.call("ReadAlias", &("default",))?;
        Ok(Some(path).filter(|it| it.as_str() != NOWHERE))
    }

    fn is_locked(&self) -> Result<bool, Shut> {
        let Some(ring) = self.default()? else {
            return Ok(false);
        };
        Ok(property(
            &self.0,
            SERVICE.name,
            &ring,
            COLLECTION,
            "Locked",
        )?)
    }

    fn find(&self, key: &PublicKey) -> Result<OwnedObjectPath, Shut> {
        let (open, locked) = self.search(&named(Some(key)))?;
        if let Some(item) = open.into_iter().next() {
            return Ok(item);
        }
        // One that is locked does not always say what it has.
        Err(if !locked.is_empty() || self.is_locked()? {
            Shut::Locked
        } else {
            Shut::Absent
        })
    }

    /// Where secrets pass, and the key they pass under.
    fn session(&self) -> Result<(OwnedObjectPath, Agreed), Shut> {
        let keeper = self.at(SERVICE.under, KEEPER)?;
        let agreed = agree(|mine| {
            let says = (ALGORITHM, Value::from(mine.to_vec()));
            let (theirs, path): (OwnedValue, OwnedObjectPath) =
                keeper.call("OpenSession", &says)?;
            Ok::<_, Shut>((theirs.try_into()?, path))
        });
        agreed?.ok_or(Shut::Failed)
    }

    fn read(&self, key: &PublicKey) -> Result<Seed, Shut> {
        let item = self.at(self.find(key)?, ITEM)?;
        let (session, agreed) = self.session()?;
        let answer = item.call_method("GetSecret", &(session,))?;
        let body = answer.body();
        let secret: (ObjectPath<'_>, &[u8], &[u8], &str) = body.deserialize()?;
        let seed = agreed.open(secret.1, secret.2);
        // What somebody else put there is no key of this device's.
        seed.filter(|seed| seed.key() == *key).ok_or(Shut::Failed)
    }

    fn stores(&self, seed: &Seed) -> Result<(), Shut> {
        let ring = self.default()?.ok_or(Shut::Locked)?;
        if self.is_locked()? {
            return Err(Shut::Locked);
        }
        let label = "CYFR: the key of this device";
        let properties = HashMap::from([
            ("org.freedesktop.Secret.Item.Label", Value::from(label)),
            (
                "org.freedesktop.Secret.Item.Attributes",
                Value::from(named(Some(&seed.key()))),
            ),
        ]);
        let (session, agreed) = self.session()?;
        let (with, sealed) = agreed.seal(seed);
        let secret = (
            session,
            with.as_slice(),
            sealed.as_slice(),
            "application/octet-stream",
        );
        let made: (OwnedObjectPath, OwnedObjectPath) = self
            .at(ring, COLLECTION)?
            .call("CreateItem", &(properties, secret, true))?;
        if made.0.as_str() != NOWHERE {
            return Ok(());
        }
        // It wants its person asked: to open it, or, where it is open, for
        // every item, and that is no keyring for this.
        Err(if self.is_locked()? {
            Shut::Locked
        } else {
            Shut::Failed
        })
    }

    fn deletes(&self, key: &PublicKey) -> Result<(), Shut> {
        self.drops(&self.find(key)?)
    }

    fn drops(&self, item: &OwnedObjectPath) -> Result<(), Shut> {
        let prompt: OwnedObjectPath = self.at(item, ITEM)?.call("Delete", &())?;
        if prompt.as_str() == NOWHERE {
            Ok(())
        } else {
            Err(Shut::Locked)
        }
    }

    /// Deletes every key of the app's but `own`.
    fn sweeps(&self, own: Option<&PublicKey>) -> Result<(), Shut> {
        let (all, _) = self.search(&named(None))?;
        let kept = own.map(|own| self.search(&named(Some(own)))).transpose()?;
        let is_kept = |item: &&OwnedObjectPath| {
            let mut kept = kept.iter().flat_map(|(open, _)| open);
            kept.any(|it| it == *item)
        };
        let mut left = all.iter().filter(|item| !is_kept(item));
        left.try_for_each(|item| self.drops(item))
    }

    /// Has its person asked, and waits for as long as they take.
    fn opens(&self, own: Option<&PublicKey>) -> Result<(), Shut> {
        let mut signals = signals(&self.0, &[SERVICE])?;
        let keeper = self.at(SERVICE.under, KEEPER)?;
        let (_, locked) = self.search(&named(own))?;
        let prompt = match self.default()? {
            None => {
                let label = "org.freedesktop.Secret.Collection.Label";
                let properties = HashMap::from([(label, Value::from("Default keyring"))]);
                let made: (OwnedObjectPath, OwnedObjectPath) =
                    keeper.call("CreateCollection", &(properties, "default"))?;
                made.1
            }
            Some(ring) => {
                let what = if locked.is_empty() {
                    vec![ring]
                } else {
                    locked
                };
                let opened: (Vec<OwnedObjectPath>, OwnedObjectPath) =
                    keeper.call("Unlock", &(what,))?;
                opened.1
            }
        };
        if prompt.as_str() != NOWHERE {
            let () = self.at(&prompt, PROMPT)?.call("Prompt", &("",))?;
            signals.find(|it| it.is_another() || it.says("Completed", &prompt));
        }
        Ok(())
    }
}

/// What an item is found by: as the app's, and as this key's.
fn named(key: Option<&PublicKey>) -> HashMap<&'static str, String> {
    let app = ("application", NAME.to_owned());
    let key = key.map(|key| ("key", b64::encode_url(&key.0)));
    [app].into_iter().chain(key).collect()
}

#[cfg(test)]
mod tests {
    use std::env;
    use std::process::{self, Command};

    use super::*;

    /// It runs once more in a process that has no bus to find a keyring on, and
    /// leaves that of whoever runs it alone.
    #[test]
    fn a_key_that_stays_is_known_until_it_is_disowned() {
        const BUS: &str = "DBUS_SESSION_BUS_ADDRESS";
        const NO_BUS: &str = "unix:path=/nowhere";
        if env::var(BUS).as_deref() != Ok(NO_BUS) {
            let ran = Command::new(env::current_exe().unwrap())
                .args([
                    "--exact",
                    "system::keyring::tests::a_key_that_stays_is_known_until_it_is_disowned",
                ])
                .env(BUS, NO_BUS)
                .output()
                .unwrap();
            let says = String::from_utf8_lossy(&ran.stdout);
            assert!(says.contains("1 passed"), "{ran:?}");
            return;
        }
        let folder = env::temp_dir().join(format!("prism-keyring-{}", process::id()));
        let records = Records::of(&folder);
        let makes = || records.begins(&Seed::drawn(&SystemDraw).key()).unwrap();
        makes();
        records.adopts().unwrap();
        makes();
        let keyring = Keyring::new(Watch::new(records.clone()), records.clone());
        let known = || [Which::Own, Which::Pending].map(|it| records.read(it).is_some());
        for _ in 0..2 {
            assert_eq!(keyring.destroy_device(), Err(HolderError::Unavailable));
            assert_eq!(known(), [true, true]);
        }
        let all = [Which::Own, Which::Pending].map(|it| records.read(it));
        keyring.disown_device();
        assert_eq!(known(), [false, true]);
        assert_eq!(keyring.destroy_pending(), Err(HolderError::Unavailable));
        assert_eq!(known(), [false, false]);
        // Both are to be deleted still, also at the next start.
        keyring.clears();
        let left = [Which::Own, Which::Pending].map(|it| key_in(&records.left(it)));
        assert!(left == all && all.iter().all(Option::is_some));
        assert_eq!(keyring.destroy_pending(), Err(HolderError::Absent));
        fs::remove_dir_all(folder).unwrap();
    }
}
