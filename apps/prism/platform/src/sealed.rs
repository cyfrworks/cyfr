// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The device's key as files of a folder, for a system that seals a seed and
//! has no store for it: the device's own, and beside it one that waits for
//! the account's log. Each says in the clear which key it is.
//!
//! A file starts with the digest of the rest, and one that was damaged is
//! never handed to the system.

use std::fs::{self, OpenOptions};
use std::io::{self, Write as _};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use prism_host::keys::{
    Attended, ConfirmRecord, Holder, HolderError, HolderKind, PublicKey, Seed, Signature,
    Unattended,
};
use prism_host::lock::{DeviceState, LockWatch};
use prism_host::outside::SystemDraw;
use prism_host::prima::digest::Digest;
use prism_host::signin::Attempt;

/// How a system seals a seed, so that this device alone opens it.
pub trait Seal: Send + Sync {
    /// How `sealed`, which is what `seal` made, is kept.
    fn kind(&self, sealed: &[u8]) -> HolderKind;
    fn seal(&self, seed: &Seed) -> Option<Vec<u8>>;
    /// The seed in `sealed`, which is what `seal` made, to the byte, here or
    /// on another device.
    fn open(&self, sealed: &[u8]) -> Option<Seed>;
}

const OWN: &str = "device.key";
const PENDING: &str = "pending.key";

pub struct Files<S> {
    seal: S,
    folder: PathBuf,
    watch: Arc<dyn LockWatch>,
}

fn failed(why: &io::Error) -> HolderError {
    match why.kind() {
        io::ErrorKind::NotFound => HolderError::Absent,
        _ => HolderError::Unavailable,
    }
}

impl<S: Seal> Files<S> {
    pub fn new(seal: S, folder: &Path, watch: Arc<dyn LockWatch>) -> Self {
        Self {
            seal,
            folder: folder.to_owned(),
            watch,
        }
    }

    /// Which key the file `name` is of, and its sealed seed.
    fn read(&self, name: &str) -> Result<(PublicKey, Vec<u8>), HolderError> {
        let whole = fs::read(self.folder.join(name)).map_err(|why| failed(&why))?;
        let parts = whole.split_first_chunk::<32>().and_then(|(digest, rest)| {
            let is_whole = Digest::of(rest).as_bytes() == digest;
            is_whole.then(|| rest.split_first_chunk::<32>())?
        });
        let (public, sealed) = parts.ok_or(HolderError::Unavailable)?;
        Ok((PublicKey(*public), sealed.to_vec()))
    }

    /// Writes the file `name`, for its person alone, in the place of any
    /// before.
    fn write(&self, name: &str, key: PublicKey, sealed: &[u8]) -> io::Result<()> {
        let rest = [&key.0, sealed].concat();
        fs::create_dir_all(&self.folder)?;
        let path = self.folder.join(name);
        if let Err(why) = fs::remove_file(&path)
            && why.kind() != io::ErrorKind::NotFound
        {
            return Err(why);
        }
        let mut new = OpenOptions::new();
        new.write(true).create_new(true);
        #[cfg(unix)]
        std::os::unix::fs::OpenOptionsExt::mode(&mut new, 0o600);
        let mut file = new.open(path)?;
        file.write_all(Digest::of(&rest).as_bytes())?;
        file.write_all(&rest)?;
        file.sync_all()
    }

    fn remove(&self, name: &str) -> Result<(), HolderError> {
        fs::remove_file(self.folder.join(name)).map_err(|why| failed(&why))
    }

    fn is_unlocked(&self) -> Result<(), HolderError> {
        match self.watch.state() {
            DeviceState::Unlocked => Ok(()),
            _ => Err(HolderError::Locked),
        }
    }

    /// A chip takes its time over a seed, so the device is looked at once
    /// more right before it signs.
    fn signs(&self, message: &[u8]) -> Result<Signature, HolderError> {
        self.is_unlocked()?;
        let (_, sealed) = self.read(OWN)?;
        let seed = self.seal.open(&sealed).ok_or(HolderError::Unavailable)?;
        self.is_unlocked()?;
        Ok(seed.sign(message))
    }
}

impl<S: Seal> Holder for Files<S> {
    /// How the key that is offered is kept, or else the device's own. Of a
    /// device that has neither, nothing better than the least can be said.
    fn kind(&self) -> HolderKind {
        let kept = self.read(PENDING).or_else(|_| self.read(OWN));
        kept.map_or(HolderKind::Software, |(_, sealed)| self.seal.kind(&sealed))
    }

    fn key(&self) -> Option<PublicKey> {
        self.read(OWN).ok().map(|(key, _)| key)
    }

    /// It is opened once before anybody is offered it: a key that its system
    /// seals and cannot open is of no use to the account it is added to.
    fn create_pending(&self, _: &Attempt) -> Result<PublicKey, HolderError> {
        let seed = Seed::drawn(&SystemDraw);
        let key = seed.key();
        let sealed = self.seal.seal(&seed).ok_or(HolderError::Unavailable)?;
        if self.seal.open(&sealed).map(|opened| opened.key()) != Some(key) {
            return Err(HolderError::Unavailable);
        }
        let kept = self.write(PENDING, key, &sealed);
        kept.map_err(|_| HolderError::Unavailable)?;
        Ok(key)
    }

    fn adopt(&self) -> Result<(), HolderError> {
        let [pending, own] = [PENDING, OWN].map(|name| self.folder.join(name));
        fs::rename(pending, own).map_err(|why| failed(&why))
    }

    fn destroy_pending(&self) -> Result<(), HolderError> {
        self.remove(PENDING)
    }

    fn destroy_device(&self) -> Result<(), HolderError> {
        self.remove(OWN)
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

#[cfg(test)]
mod tests {
    use std::sync::Mutex;

    use ed25519_dalek::VerifyingKey;
    use prism_host::links::AttemptId;
    use prism_host::testkit::FakeLockWatch;
    use zeroize::Zeroizing;

    use super::*;

    /// Turns every bit of a seed over, and counts how often it is opened.
    #[derive(Default)]
    struct Turned(Mutex<u32>);

    impl Seal for Arc<Turned> {
        fn kind(&self, _: &[u8]) -> HolderKind {
            HolderKind::Chip
        }

        fn seal(&self, seed: &Seed) -> Option<Vec<u8>> {
            Some(seed.bytes().iter().map(|byte| !byte).collect())
        }

        fn open(&self, sealed: &[u8]) -> Option<Seed> {
            *self.0.lock().unwrap() += 1;
            let sealed: &[u8; 32] = sealed.try_into().unwrap();
            Some(Seed::new(Zeroizing::new(sealed.map(|byte| !byte))))
        }
    }

    struct Device {
        folder: PathBuf,
        seal: Arc<Turned>,
        watch: Arc<FakeLockWatch>,
        files: Files<Arc<Turned>>,
    }

    impl Device {
        fn new() -> Self {
            let id = AttemptId::draw(&SystemDraw);
            let folder = format!("prism-platform-{}", id.encoded().as_str());
            let folder = std::env::temp_dir().join(folder);
            let (seal, watch) = (
                Arc::new(Turned::default()),
                Arc::new(FakeLockWatch::unlocked()),
            );
            let files = Files::new(seal.clone(), &folder, watch.clone());
            Self {
                folder,
                seal,
                watch,
                files,
            }
        }

        fn offers(&self) -> PublicKey {
            let attempt = Attempt {
                id: AttemptId::draw(&SystemDraw),
                expires_at: 1,
            };
            self.files.create_pending(&attempt).unwrap()
        }

        fn signs_with(&self, key: PublicKey) -> bool {
            let signature = self.files.signs(b"a proof").unwrap();
            let signature = ed25519_dalek::Signature::from_bytes(&signature.0);
            let key = VerifyingKey::from_bytes(&key.0).unwrap();
            key.verify_strict(b"a proof", &signature).is_ok()
        }
    }

    impl Drop for Device {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.folder);
        }
    }

    #[test]
    fn a_key_signs_once_it_is_the_devices_own() {
        let device = Device::new();
        let first = device.offers();
        assert_eq!(device.files.signs(b"a proof"), Err(HolderError::Absent));
        assert_eq!(device.files.key(), None);
        device.files.adopt().unwrap();
        assert!(device.signs_with(first) && device.files.key() == Some(first));
        assert_eq!(device.files.adopt(), Err(HolderError::Absent));

        // One that is offered beside it changes nothing until it is adopted,
        // and is the last that was made.
        let (second, third) = (device.offers(), device.offers());
        assert!(second != third && device.signs_with(first));
        device.files.adopt().unwrap();
        assert!(device.signs_with(third) && device.files.key() == Some(third));
    }

    #[test]
    fn a_device_says_which_key_is_its_own_and_how_it_is_kept() {
        let device = Device::new();
        let says = || (device.files.key(), device.files.kind());
        assert_eq!(says(), (None, HolderKind::Software));
        let own = device.offers();
        assert_eq!(says(), (None, HolderKind::Chip));
        device.files.adopt().unwrap();
        assert_eq!(says(), (Some(own), HolderKind::Chip));
        device.offers();
        assert_eq!(says(), (Some(own), HolderKind::Chip));
    }

    /// A system that seals and cannot open.
    struct Shut;

    impl Seal for Shut {
        fn kind(&self, _: &[u8]) -> HolderKind {
            HolderKind::Chip
        }

        fn seal(&self, _: &Seed) -> Option<Vec<u8>> {
            Some(Vec::new())
        }

        fn open(&self, _: &[u8]) -> Option<Seed> {
            None
        }
    }

    #[test]
    fn a_key_that_cannot_be_opened_is_offered_to_nobody() {
        let device = Device::new();
        let files = Files::new(Shut, &device.folder, device.watch.clone());
        let attempt = Attempt {
            id: AttemptId::draw(&SystemDraw),
            expires_at: 1,
        };
        let offered = files.create_pending(&attempt);
        assert_eq!(offered, Err(HolderError::Unavailable));
        assert_eq!(files.adopt(), Err(HolderError::Absent));
    }

    #[test]
    fn each_key_is_destroyed_by_itself() {
        let device = Device::new();
        assert_eq!(device.files.destroy_device(), Err(HolderError::Absent));
        let own = device.offers();
        device.files.adopt().unwrap();
        device.offers();
        device.files.destroy_pending().unwrap();
        assert_eq!(device.files.destroy_pending(), Err(HolderError::Absent));
        assert!(device.signs_with(own));
        device.offers();
        device.files.destroy_device().unwrap();
        assert_eq!(device.files.signs(b"a proof"), Err(HolderError::Absent));
        assert!(device.files.adopt().is_ok());
    }

    #[test]
    fn a_seed_is_opened_only_while_the_device_is_unlocked() {
        let device = Device::new();
        let key = device.offers();
        device.files.adopt().unwrap();
        *device.seal.0.lock().unwrap() = 0;
        for state in [
            DeviceState::Locked,
            DeviceState::Suspended,
            DeviceState::Unknown,
        ] {
            device.watch.set(state);
            assert_eq!(device.files.signs(b"a proof"), Err(HolderError::Locked));
            assert_eq!(device.files.key(), Some(key));
        }
        assert_eq!(*device.seal.0.lock().unwrap(), 0);
        device.watch.set(DeviceState::Unlocked);
        assert!(device.signs_with(key));
        assert_eq!(*device.seal.0.lock().unwrap(), 1);
    }

    /// A system over whose opening of a seed the device is locked.
    struct Slow(Arc<FakeLockWatch>);

    impl Seal for Slow {
        fn kind(&self, _: &[u8]) -> HolderKind {
            HolderKind::Chip
        }

        fn seal(&self, seed: &Seed) -> Option<Vec<u8>> {
            Arc::<Turned>::default().seal(seed)
        }

        fn open(&self, sealed: &[u8]) -> Option<Seed> {
            self.0.set(DeviceState::Locked);
            Arc::<Turned>::default().open(sealed)
        }
    }

    #[test]
    fn a_device_that_is_locked_while_its_seed_is_opened_signs_nothing() {
        let device = Device::new();
        let key = device.offers();
        device.files.adopt().unwrap();
        let slow = Slow(device.watch.clone());
        let files = Files::new(slow, &device.folder, device.watch.clone());
        assert_eq!(files.signs(b"a proof"), Err(HolderError::Locked));
        device.watch.set(DeviceState::Unlocked);
        assert!(device.signs_with(key));
    }

    #[test]
    fn a_damaged_file_never_reaches_the_system() {
        let device = Device::new();
        let own = device.folder.join(OWN);
        device.offers();
        device.files.adopt().unwrap();
        *device.seal.0.lock().unwrap() = 0;
        let whole = fs::read(&own).unwrap();
        for at in 0..whole.len() {
            let mut damaged = whole.clone();
            damaged[at] ^= 1;
            fs::write(&own, damaged).unwrap();
            let signed = device.files.signs(b"a proof");
            assert_eq!(signed, Err(HolderError::Unavailable), "{at}");
            assert_eq!(device.files.key(), None, "{at}");
        }
        for length in [0, 31, 32, 63, 64, whole.len() - 1] {
            fs::write(&own, &whole[..length]).unwrap();
            let signed = device.files.signs(b"a proof");
            assert_eq!(signed, Err(HolderError::Unavailable), "{length}");
        }
        assert_eq!(*device.seal.0.lock().unwrap(), 0);
    }

    #[cfg(unix)]
    #[test]
    fn a_file_is_its_persons_alone() {
        use std::os::unix::fs::PermissionsExt as _;

        let device = Device::new();
        fs::create_dir_all(&device.folder).unwrap();
        let pending = device.folder.join(PENDING);
        fs::write(&pending, "left there, for everybody to read").unwrap();
        device.offers();
        let mode = fs::metadata(&pending).unwrap().permissions().mode();
        assert_eq!(mode & 0o777, 0o600);
    }
}
