// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The device's key in the desktop's own keyring, which any desktop's brings
//! by the Secret Service. It is an item of the keyring that programs use where
//! they name none, and what protects it at rest is what opens that keyring.
//!
//! The seed is read for one signature and overwritten. It passes over the
//! person's own bus, as it is: whoever can read there can ask the keyring for
//! it too, and what the bus itself held is not this program's to overwrite.
//!
//! A keyring may be locked, most often on a computer that signs its person in
//! by itself. The device counts as locked then, and the keyring's own window
//! asks them to open it: once as the program starts, and again whenever they
//! have a key made. Which key the device has is known meanwhile: its public
//! half is a file too, read only while the keyring does not say.

use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};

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
use zeroize::Zeroizing;

use super::login::Watch;
use super::{NOWHERE, asked, connected, is, is_of_service, property, signals, starts};

const SERVICE: &str = "org.freedesktop.secrets";
const ROOT: &str = "/org/freedesktop/secrets";
const KEEPER: &str = "org.freedesktop.Secret.Service";
const COLLECTION: &str = "org.freedesktop.Secret.Collection";
const ITEM: &str = "org.freedesktop.Secret.Item";
const PROMPT: &str = "org.freedesktop.Secret.Prompt";

/// Which of the two keys an item is.
#[derive(Clone, Copy)]
enum Which {
    Own,
    Pending,
}

impl Which {
    /// What an item is found by.
    fn attributes(self) -> HashMap<&'static str, &'static str> {
        let key = match self {
            Self::Own => "device",
            Self::Pending => "pending device",
        };
        HashMap::from([("application", "run.cyfr.app"), ("key", key)])
    }

    /// What the person's own view of their keyring calls it.
    fn label(self) -> &'static str {
        match self {
            Self::Own => "CYFR: this device's key",
            Self::Pending => "CYFR: a key for this device, while you sign in",
        }
    }
}

/// Why an item cannot be had.
#[derive(Debug)]
enum Shut {
    /// There is a keyring, and no such item.
    Absent,
    /// Its person has to open the keyring, or to make their first.
    Locked,
    /// There is no keyring, or it does not do what it is asked.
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

pub struct Keyring {
    watch: Watch,
    /// The public half of the device's own key.
    public: PathBuf,
}

impl Keyring {
    pub fn new(watch: Watch, folder: &Path) -> Self {
        Self {
            watch,
            public: folder.join("device.pub"),
        }
    }

    fn keeps(&self, key: &PublicKey) -> std::io::Result<()> {
        fs::create_dir_all(self.public.parent().unwrap_or(Path::new("")))?;
        let next = self.public.with_extension("next");
        fs::write(&next, b64::encode_url(&key.0))?;
        fs::rename(&next, &self.public)
    }

    fn kept(&self) -> Option<PublicKey> {
        let key = b64::decode_url(&fs::read_to_string(&self.public).ok()?)?;
        key.try_into().map(PublicKey).ok()
    }

    fn signs(&self, message: &[u8]) -> Result<Signature, HolderError> {
        visits(|ring| {
            if self.watch.state() != DeviceState::Unlocked {
                return Err(Shut::Locked);
            }
            Ok(ring.read(Which::Own)?.sign(message))
        })
    }
}

impl Holder for Keyring {
    fn kind(&self) -> HolderKind {
        HolderKind::Software
    }

    fn key(&self) -> Option<PublicKey> {
        match visits(|ring| ring.read(Which::Own).map(|seed| seed.key())) {
            Ok(key) => Some(key),
            Err(HolderError::Absent) => None,
            Err(_) => self.kept(),
        }
    }

    fn create_pending(&self, _: &Attempt) -> Result<PublicKey, HolderError> {
        let made = visits(|ring| {
            let seed = Seed::drawn(&SystemDraw);
            ring.store(Which::Pending, &seed)?;
            Ok(seed.key())
        });
        if made == Err(HolderError::Locked) {
            has_it_opened();
        }
        made
    }

    fn adopt(&self) -> Result<(), HolderError> {
        let key = visits(|ring| {
            let seed = ring.read(Which::Pending)?;
            ring.store(Which::Own, &seed)?;
            // One that stays is this very key, and goes with the next.
            let _ = ring.delete(Which::Pending);
            Ok(seed.key())
        })?;
        self.keeps(&key).map_err(|_| HolderError::Unavailable)
    }

    fn destroy_pending(&self) -> Result<(), HolderError> {
        visits(|ring| ring.delete(Which::Pending))
    }

    fn destroy_device(&self) -> Result<(), HolderError> {
        // Whoever has no such file has nothing to forget.
        let _ = fs::remove_file(&self.public);
        visits(|ring| ring.delete(Which::Own))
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
}

/// Tells `watch` whether the keyring is locked, now and whenever that
/// changes. One that is locked as the program starts is asked to open. Where
/// there is no keyring nothing is locked, and there is no key either.
pub fn follow(watch: Watch) {
    starts(move || {
        let _ = follows(&watch);
        watch.keyring(false);
    });
}

fn follows(watch: &Watch) -> Result<(), Shut> {
    let signals = signals(&Ring::visited()?.0, SERVICE, ROOT)?;
    let ring = Ring::visited()?;
    let is_locked = || matches!(ring.find(Which::Own), Err(Shut::Locked));
    if is_locked() {
        watch.keyring(true);
        has_it_opened();
    }
    for _ in signals {
        watch.keyring(is_locked());
    }
    Ok(())
}

/// Has the keyring's own window ask its person to open it, or to make their
/// first, unless it asks them already.
fn has_it_opened() {
    static ASKS: AtomicBool = AtomicBool::new(false);
    if ASKS.swap(true, Ordering::AcqRel) {
        return;
    }
    starts(|| {
        // Whatever comes of it, the keyring says how it stands after.
        let _ = Ring::visited().and_then(|ring| ring.opens());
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
    fn visited() -> Result<Self, Shut> {
        Ok(Self(connected(Builder::session())?))
    }

    fn at<'a>(
        &self,
        path: impl TryInto<ObjectPath<'a>, Error: Into<zbus::Error>>,
        interface: &'static str,
    ) -> Result<Proxy<'a>, Shut> {
        Ok(Proxy::new(&self.0, SERVICE, path, interface)?)
    }

    /// The items of `which` that are open, and those that are locked.
    fn search(&self, which: Which) -> Result<(Vec<OwnedObjectPath>, Vec<OwnedObjectPath>), Shut> {
        let of = which.attributes();
        Ok(self.at(ROOT, KEEPER)?.call("SearchItems", &(of,))?)
    }

    /// The keyring programs use where they name none.
    fn default(&self) -> Result<Option<OwnedObjectPath>, Shut> {
        let path: OwnedObjectPath = self.at(ROOT, KEEPER)?.call("ReadAlias", &("default",))?;
        Ok(Some(path).filter(|it| it.as_str() != NOWHERE))
    }

    fn is_locked(&self, collection: &OwnedObjectPath) -> Result<bool, Shut> {
        Ok(property(
            &self.0, SERVICE, collection, COLLECTION, "Locked",
        )?)
    }

    fn find(&self, which: Which) -> Result<Vec<OwnedObjectPath>, Shut> {
        let (open, locked) = self.search(which)?;
        if !open.is_empty() {
            return Ok(open);
        }
        // One that is locked does not always say what it has.
        let is_locked = match self.default()? {
            _ if !locked.is_empty() => true,
            Some(collection) => self.is_locked(&collection)?,
            None => false,
        };
        Err(if is_locked {
            Shut::Locked
        } else {
            Shut::Absent
        })
    }

    /// Where secrets pass, as they are.
    fn session(&self) -> Result<OwnedObjectPath, Shut> {
        let plain = ("plain", Value::from(""));
        let answer: (OwnedValue, OwnedObjectPath) =
            self.at(ROOT, KEEPER)?.call("OpenSession", &plain)?;
        Ok(answer.1)
    }

    fn read(&self, which: Which) -> Result<Seed, Shut> {
        let items = self.find(which)?;
        let item = items.first().ok_or(Shut::Absent)?;
        let session = self.session()?;
        let answer = self.at(item, ITEM)?.call_method("GetSecret", &(session,))?;
        let body = answer.body();
        let secret: (ObjectPath<'_>, &[u8], &[u8], &str) = body.deserialize()?;
        let mut seed = Zeroizing::new([0; 32]);
        if secret.2.len() != seed.len() {
            return Err(Shut::Failed);
        }
        seed.copy_from_slice(secret.2);
        Ok(Seed::new(seed))
    }

    /// Keeps `seed` as `which`, in the place of the one there was.
    fn store(&self, which: Which, seed: &Seed) -> Result<(), Shut> {
        let collection = self.default()?.ok_or(Shut::Locked)?;
        if self.is_locked(&collection)? {
            return Err(Shut::Locked);
        }
        let properties = HashMap::from([
            (
                "org.freedesktop.Secret.Item.Label",
                Value::from(which.label()),
            ),
            (
                "org.freedesktop.Secret.Item.Attributes",
                Value::from(which.attributes()),
            ),
        ]);
        let none: &[u8] = &[];
        let secret = (
            self.session()?,
            none,
            seed.bytes().as_slice(),
            "application/octet-stream",
        );
        let made: (OwnedObjectPath, OwnedObjectPath) = self
            .at(&collection, COLLECTION)?
            .call("CreateItem", &(properties, secret, true))?;
        let (item, _) = made;
        if item.as_str() == NOWHERE {
            return Err(Shut::Locked);
        }
        // Another keyring, which was the default one before, may have one too.
        for other in self.find(which)?.iter().filter(|it| **it != item) {
            self.drops(other)?;
        }
        Ok(())
    }

    fn delete(&self, which: Which) -> Result<(), Shut> {
        self.find(which)?.iter().try_for_each(|it| self.drops(it))
    }

    fn drops(&self, item: &OwnedObjectPath) -> Result<(), Shut> {
        let prompt: OwnedObjectPath = self.at(item, ITEM)?.call("Delete", &())?;
        if prompt.as_str() == NOWHERE {
            Ok(())
        } else {
            Err(Shut::Locked)
        }
    }

    /// Has its person asked, and waits for as long as they take.
    fn opens(&self) -> Result<(), Shut> {
        let mut signals = signals(&self.0, SERVICE, ROOT)?;
        let (_, locked) = self.search(Which::Own)?;
        let prompt = match self.default()? {
            None => {
                let label = ("org.freedesktop.Secret.Collection.Label", "Default keyring");
                let properties = HashMap::from([(label.0, Value::from(label.1))]);
                let made: (OwnedObjectPath, OwnedObjectPath) = self
                    .at(ROOT, KEEPER)?
                    .call("CreateCollection", &(properties, "default"))?;
                made.1
            }
            Some(collection) => {
                let what = if locked.is_empty() {
                    vec![collection]
                } else {
                    locked
                };
                let opened: (Vec<OwnedObjectPath>, OwnedObjectPath) =
                    self.at(ROOT, KEEPER)?.call("Unlock", &(what,))?;
                opened.1
            }
        };
        if prompt.as_str() != NOWHERE {
            let () = self.at(&prompt, PROMPT)?.call("Prompt", &("",))?;
            signals.find(|it| is(it, "Completed", &prompt) || is_of_service(it));
        }
        Ok(())
    }
}
