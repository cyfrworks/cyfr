// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The home's Loci, whose word it is that a key is a recipient's own
//! (`prima::locus::recipient`).
//!
//! Who they are is in the file that `--locus-identities` names, which whoever
//! runs the machine shows this teller: the Locus's own, or, of a home that may
//! be placed on other nodes, one that names each node's where it is placed. It
//! is read for each disclosure, so a Locus that is another by now, or that the
//! home has left, vouches for nothing. The home says neither whose the file is
//! nor what is in it: what a home that is not itself any more says of its Locus
//! is worth nothing.

use std::fs::File;
use std::io::{self, Read as _};
use std::os::unix::fs::OpenOptionsExt as _;
use std::path::PathBuf;

use prima::b64;
use prima::locus::identity::{Identities, MAX_BYTES};
use prima::teller::Recipient;
use rustix::fs::OFlags;
use rustls::SignatureScheme;
use rustls::crypto::aws_lc_rs;

use crate::log;

/// Where it is said who they are, or nothing: then nobody vouches for a key,
/// and nothing is disclosed.
#[derive(Debug, Clone, Default)]
pub(crate) struct Loci(Option<PathBuf>);

/// Whether `signature` is Ed25519's of `message` by the key `public`.
fn is_signed(public: &[u8; 32], message: &[u8], signature: &[u8]) -> bool {
    let algorithms = aws_lc_rs::default_provider().signature_verification_algorithms;
    let ed25519 = algorithms
        .mapping
        .iter()
        .find(|(scheme, _)| *scheme == SignatureScheme::ED25519);
    ed25519.is_some_and(|(_, ways)| {
        let mut ways = ways.iter();
        ways.any(|way| way.verify_signature(public, message, signature).is_ok())
    })
}

impl Loci {
    pub(crate) fn at(path: Option<PathBuf>) -> Self {
        Self(path)
    }

    fn read(&self) -> io::Result<Identities> {
        let unread = |why| io::Error::new(io::ErrorKind::InvalidData, why);
        let path = self.0.as_ref();
        let path = path.ok_or_else(|| unread("--locus-identities is not given"))?;
        // It is opened as itself: no link leads elsewhere, and nothing that is
        // no regular file is waited for.
        let flags = OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC;
        let mut opens = File::options();
        let file = opens
            .read(true)
            .custom_flags(flags.bits().cast_signed())
            .open(path)?;
        if !file.metadata()?.is_file() {
            return Err(unread("it is no regular file"));
        }
        let mut text = Vec::new();
        file.take(MAX_BYTES as u64 + 1).read_to_end(&mut text)?;
        let read = (text.len() <= MAX_BYTES).then(|| Identities::read(&text).ok());
        read.flatten().ok_or_else(|| unread("it names no Locus"))
    }

    /// Whether one of them signed that the key of `to` is that recipient's.
    pub(crate) fn vouch_for(&self, to: &Recipient) -> bool {
        let identities = match self.read() {
            Ok(identities) => identities,
            Err(why) => {
                log::trouble("locus.json", &why);
                return false;
            }
        };
        let Ok(statement) = to.statement() else {
            return false;
        };
        let Some(signature) = b64::decode_url(&to.key().signature) else {
            return false;
        };
        // A service's key is its own Locus's to sign, by the name it has here.
        let may_sign = |name: &str| match to {
            Recipient::Runner { .. } => true,
            Recipient::Session { service, .. } => service == name,
        };
        let mut its = identities.keys().filter(|(name, _)| may_sign(name));
        its.any(|(_, key)| is_signed(key, statement.as_bytes(), &signature))
    }
}

#[cfg(test)]
mod tests {
    use std::os::unix::fs::symlink;
    use std::time::{Duration, Instant};

    use prima::teller::Job;
    use rustix::fs::{CWD, FileType, Mode, mknodat};

    use super::*;
    use crate::testing::{Locus, Scratch};

    /// The jobs of the vectors that disclose something, one for each kind of
    /// recipient.
    fn recipients() -> [Recipient; 2] {
        let vectors = prima::testkit::own_vectors("teller_wire");
        let jobs = vectors.cases("frames").iter();
        let jobs = jobs.filter(|case| case["control"]["job"] == "disclose");
        let to = jobs.map(
            |case| match serde_json::from_value(case["control"].clone()) {
                Ok(Job::Disclose { to, .. }) => to,
                other => panic!("{other:?}"),
            },
        );
        to.collect::<Vec<_>>().try_into().unwrap()
    }

    fn public(at: usize) -> Vec<u8> {
        let homes = prima::testkit::vectors("locus_homes");
        let text = homes.cases("public")[at]["text"].as_str().unwrap();
        text.as_bytes().to_vec()
    }

    #[test]
    fn a_key_is_taken_on_the_word_of_the_locus_the_file_names_now() {
        let scratch = Scratch::new();
        let path = scratch.path().join("locus.json");
        let loci = Loci::at(Some(path.clone()));
        let vouches = || recipients().each_ref().map(|to| loci.vouch_for(to));
        assert_eq!(vouches(), [false; 2], "there is no file yet");
        // One Locus, and that one beside another.
        for at in [0, 1] {
            std::fs::write(&path, public(at)).unwrap();
            assert_eq!(vouches(), [true; 2]);
        }
        // Another Locus has its place by now, under its very name.
        let one = String::from_utf8(public(0)).unwrap();
        let (before, key) = one.split_once("\"tls_key\":\"").unwrap();
        let other = format!("{before}\"tls_key\":\"7{}", &key[1..]);
        assert_ne!(other, one);
        std::fs::write(&path, &other).unwrap();
        assert_eq!(vouches(), [false; 2]);
        // The file says so in one way alone.
        let spelt = [one.replace(',', ", "), format!("{one}\n"), String::new()];
        for text in spelt {
            std::fs::write(&path, &text).unwrap();
            assert_eq!(vouches(), [false; 2], "{text:?}");
        }
        let long = [one.as_bytes(), &vec![b' '; MAX_BYTES]].concat();
        std::fs::write(&path, long).unwrap();
        assert_eq!(vouches(), [false; 2]);
        assert!(!Loci::at(None).vouch_for(&recipients()[0]));
    }

    /// Of a home's Loci each may say whose a runner's key is, and of the
    /// services' keys its own service's alone.
    #[test]
    fn a_services_key_is_its_own_locuss_to_sign_for() {
        let scratch = Scratch::new();
        let path = scratch.path().join("locus.json");
        let (its, another) = (Locus::new(1), Locus::new(2));
        let key = |locus: &Locus| {
            let public: serde_json::Value = serde_json::from_str(&locus.public()).unwrap();
            public["loci"][Locus::NAME].clone()
        };
        let both = serde_json::json!({
            "loci": { "loc_another": key(&another), Locus::NAME: key(&its) }, "v": 1,
        });
        std::fs::write(&path, both.to_string()).unwrap();
        let loci = Loci::at(Some(path));
        for mut to in recipients() {
            let is_services = matches!(to, Recipient::Session { .. });
            if let Recipient::Session { service, .. } = &mut to {
                Locus::NAME.clone_into(service);
            }
            assert!(loci.vouch_for(&its.vouches_for(to.clone())));
            assert_eq!(loci.vouch_for(&another.vouches_for(to)), !is_services);
        }
    }

    /// A home that is placed on other nodes than its own has those nodes' Loci
    /// in its file for as long, beside the one of its own node.
    #[test]
    fn a_locus_elsewhere_is_taken_at_its_word_while_the_home_is_placed_there() {
        let scratch = Scratch::new();
        let path = scratch.path().join("loci.json");
        let (own, placed, unplaced) = (Locus::new(1), Locus::new(2), Locus::new(3));
        let key = |locus: &Locus| {
            let public: serde_json::Value = serde_json::from_str(&locus.public()).unwrap();
            public["loci"][Locus::NAME].clone()
        };
        let named = |loci: &[(&str, &Locus)]| {
            let loci = loci
                .iter()
                .map(|(name, its)| ((*name).to_owned(), key(its)));
            let loci: serde_json::Map<_, _> = loci.collect();
            serde_json::json!({ "loci": loci, "v": 1 }).to_string()
        };
        // Whoever writes it puts another file in its place, and changes none.
        let says = |loci: &[(&str, &Locus)]| {
            let next = scratch.path().join("loci.json.next");
            std::fs::write(&next, named(loci)).unwrap();
            std::fs::rename(&next, &path).unwrap();
        };
        let loci = Loci::at(Some(path.clone()));
        // Whether each kind of recipient is taken on the word of `by`, a
        // session's service being the Locus that is called `name`.
        let takes = |name: &str, by: &Locus| {
            recipients().map(|mut to| {
                if let Recipient::Session { service, .. } = &mut to {
                    name.clone_into(service);
                }
                loci.vouch_for(&by.vouches_for(to))
            })
        };
        assert!(matches!(
            recipients(),
            [Recipient::Runner { .. }, Recipient::Session { .. }]
        ));
        says(&[("loc_own", &own)]);
        assert_eq!(takes("loc_own", &own), [true; 2]);
        assert_eq!(takes("loc_placed", &placed), [false; 2], "not placed yet");

        says(&[("loc_own", &own), ("loc_placed", &placed)]);
        assert_eq!(takes("loc_own", &own), [true; 2]);
        assert_eq!(takes("loc_placed", &placed), [true; 2]);
        // Neither signs for a session of the other's service, and no node that
        // the home is not at signs for anything, whatever it calls itself.
        assert_eq!(takes("loc_own", &placed), [true, false]);
        assert_eq!(takes("loc_placed", &own), [true, false]);
        for name in ["loc_own", "loc_placed", "loc_unplaced"] {
            assert_eq!(takes(name, &unplaced), [false; 2], "{name}");
        }

        // It has left there: what that Locus signed before is worth nothing.
        says(&[("loc_own", &own)]);
        assert_eq!(takes("loc_placed", &placed), [false; 2]);
        assert_eq!(takes("loc_own", &own), [true; 2]);
        // On a node with no Locus of its own, the one elsewhere is the only one.
        says(&[("loc_placed", &placed)]);
        assert_eq!(takes("loc_placed", &placed), [true; 2]);
        assert_eq!(takes("loc_own", &own), [false; 2]);
        // Where there is none left there is no file, and one of nobody is none.
        std::fs::remove_file(&path).unwrap();
        assert_eq!(takes("loc_placed", &placed), [false; 2]);
        says(&[]);
        assert_eq!(takes("loc_placed", &placed), [false; 2]);
    }

    /// Nobody writes to what is no file, and nobody waits until somebody does.
    #[test]
    fn what_is_no_file_of_its_own_names_nobody() {
        let scratch = Scratch::new();
        let at = |name: &str| scratch.path().join(name);
        std::fs::write(at("true.json"), public(0)).unwrap();
        symlink(at("true.json"), at("link")).unwrap();
        mknodat(CWD, at("fifo"), FileType::Fifo, Mode::RUSR | Mode::WUSR, 0).unwrap();
        std::fs::create_dir(at("folder")).unwrap();
        let began = Instant::now();
        let vouches = |name: &str| Loci::at(Some(at(name))).vouch_for(&recipients()[0]);
        assert!(vouches("true.json"));
        for name in ["link", "fifo", "folder"] {
            assert!(!vouches(name), "{name}");
        }
        assert!(began.elapsed() < Duration::from_secs(1));
        // Nor does it while the very words wait in it for whoever reads.
        let mut waits = std::fs::File::options();
        waits.custom_flags(OFlags::NONBLOCK.bits().cast_signed());
        let reads = waits.read(true).open(at("fifo")).unwrap();
        std::fs::write(at("fifo"), public(0)).unwrap();
        assert!(!vouches("fifo"));
        drop(reads);
    }
}
