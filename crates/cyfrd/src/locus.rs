// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The way to the home's Locus: over TLS 1.3, to whoever has a key that the
//! machine says is a Locus's of the home's, and to each role of it that has none
//! of its own, to whoever that key certified as that role.
//!
//! The key is all there is to know a Locus by. No authority vouches for one, so
//! what else its own certificate says, its names and its dates among it, is read
//! by nobody. A role's says which role it is and until when, and both are held
//! to: a role has its key from nobody, and what it could do by it ends by itself.

use std::collections::BTreeMap;
use std::fmt::Display;
use std::fs::File;
use std::io::{self, Read as _};
use std::os::unix::fs::OpenOptionsExt as _;
use std::path::PathBuf;
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use opus::ports::{DialedLocus, LocusDial, LocusRole, NoLocus, RoleBytes};
use prima::locus::identity::{Identities, MAX_BYTES};
use prima::locus::stream::{ALPN, EXPORTER};
use prima::task::BoxFuture;
use rustix::fs::OFlags;
use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::client::{Resumption, WebPkiServerVerifier};
use rustls::crypto::{CryptoProvider, verify_tls13_signature};
use rustls::pki_types::{CertificateDer, ServerName, TrustAnchor, UnixTime};
use rustls::server::ParsedCertificate;
use rustls::version::TLS13;
use rustls::{
    AlertDescription, CertificateError, ClientConfig, DigitallySignedStruct, Error,
    PeerIncompatible, PeerMisbehaved, RootCertStore, SignatureScheme,
};
use tokio::net::TcpStream;
use tokio::time::timeout;
use tokio_rustls::TlsConnector;
use tokio_rustls::client::TlsStream;

/// What a Locus's key signs with, and nothing else does.
const SIGNS: SignatureScheme = SignatureScheme::ED25519;
/// How long a role has to take a connection and to prove that it is one: less than
/// whoever asks it waits for all of its answer, so that why it is not reached is
/// known by then.
const TAKES_WITHIN: Duration = Duration::from_secs(4);
/// What a role is spoken to by.
const HTTP: &[u8] = b"http/1.1";
/// What a name that is one common name begins with, its length after it (RFC
/// 5280, 4.1.2.4): the attribute, and its value as UTF-8.
const COMMON_NAME: [u8; 5] = [0x06, 0x03, 0x55, 0x04, 0x03];
/// What the public key info of an Ed25519 key says before its 32 bytes (RFC 8410).
const ED25519: [u8; 10] = [0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x03, 0x21, 0x00];

/// Why nobody is reached where what answers speaks no TLS, or not this protocol.
const OTHER_RELEASE: &str = "it answers as a Locus of another release does. \
                             Bring both to the same one, the Locus first";

fn provider() -> Arc<CryptoProvider> {
    Arc::new(rustls::crypto::aws_lc_rs::default_provider())
}

/// Takes the certificate of a key that `identities` name, from whoever
/// proves on this connection to have its private half.
#[derive(Debug)]
struct Pinned {
    identities: Identities,
    provider: Arc<CryptoProvider>,
}

impl ServerCertVerifier for Pinned {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        _intermediates: &[CertificateDer<'_>],
        _server_name: &ServerName<'_>,
        _ocsp_response: &[u8],
        _now: UnixTime,
    ) -> Result<ServerCertVerified, Error> {
        let key = ParsedCertificate::try_from(end_entity)?.subject_public_key_info();
        let its = self.identities.whose(&key);
        its.map(|_| ServerCertVerified::assertion())
            .ok_or(CertificateError::ApplicationVerificationFailure.into())
    }

    fn verify_tls12_signature(
        &self,
        _message: &[u8],
        _cert: &CertificateDer<'_>,
        _dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, Error> {
        Err(PeerIncompatible::Tls12NotOffered.into())
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, Error> {
        if dss.scheme != SIGNS {
            return Err(PeerMisbehaved::SignedHandshakeWithUnadvertisedSigScheme.into());
        }
        let algorithms = &self.provider.signature_verification_algorithms;
        verify_tls13_signature(message, cert, dss, algorithms)
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        vec![SIGNS]
    }
}

/// What a certificate by the key `key` of the Locus called `name` is held
/// against: a name and a key are all there is of a trust anchor.
fn anchor(name: &str, key: &[u8; 32]) -> TrustAnchor<'static> {
    let tagged = |tag: u8, value: Vec<u8>| {
        // A name is of 68 bytes at the most, so that one byte says how long each is.
        let length = u8::try_from(value.len()).unwrap_or(u8::MAX);
        [vec![tag, length], value].concat()
    };
    let said = [COMMON_NAME.to_vec(), tagged(0x0c, name.into())].concat();
    let subject = tagged(0x31, tagged(0x30, said));
    TrustAnchor {
        subject: subject.into(),
        subject_public_key_info: [ED25519.as_slice(), key].concat().into(),
        name_constraints: None,
    }
}

/// Takes the certificate that a Locus of `identities` made for the role it is
/// asked for, while that is good, from whoever has its key.
fn certified(identities: &Identities) -> Result<Arc<dyn ServerCertVerifier>, Error> {
    let mut roots = RootCertStore::empty();
    roots.extend(identities.keys().map(|(name, key)| anchor(name, key)));
    let verifies = WebPkiServerVerifier::builder_with_provider(roots.into(), provider()).build();
    Ok(verifies.map_err(|why| Error::General(why.to_string()))?)
}

/// Takes whoever `identities` name for the Locus itself.
fn pinned(identities: Identities) -> Arc<dyn ServerCertVerifier> {
    Arc::new(Pinned {
        identities,
        provider: provider(),
    })
}

/// Why a certificate proves nothing, in the same words for as long as it is so.
fn unproved(why: &CertificateError) -> String {
    match why {
        CertificateError::Expired
        | CertificateError::ExpiredContext { .. }
        | CertificateError::NotValidYet
        | CertificateError::NotValidYetContext { .. } => {
            "its certificate is not good now, by this machine's clock".to_owned()
        }
        why => format!("its certificate is refused: {why:?}"),
    }
}

/// What connects to whoever `takes` takes, to speak `protocol` to, and to nobody
/// else. Each connection is made anew: nothing is sent before the other end has
/// proved who it is, and none goes on from another.
fn connector(takes: Arc<dyn ServerCertVerifier>, protocol: &[u8]) -> Result<TlsConnector, Error> {
    let mut config = ClientConfig::builder_with_provider(provider())
        .with_protocol_versions(&[&TLS13])?
        .dangerous()
        .with_custom_certificate_verifier(takes)
        .with_no_client_auth();
    config.alpn_protocols = vec![protocol.to_vec()];
    config.resumption = Resumption::disabled();
    config.enable_early_data = false;
    config.enable_sni = false;
    Ok(TlsConnector::from(Arc::new(config)))
}

/// Who a home takes for a Locus.
enum Whom {
    /// Whoever this file says. Its Locus writes it as it starts, so that it is
    /// read anew each time.
    Says(PathBuf),
    /// These, as whoever placed the home there said.
    These(Identities),
}

/// Whether `signature` is Ed25519's of `message` by the key `public`.
fn is_signed(public: &[u8; 32], message: &[u8], signature: &[u8]) -> bool {
    let algorithms =
        rustls::crypto::aws_lc_rs::default_provider().signature_verification_algorithms;
    let mut each = algorithms.mapping.iter();
    let ways = each.find(|(scheme, _)| *scheme == SIGNS);
    ways.is_some_and(|(_, ways)| {
        let mut ways = ways.iter();
        ways.any(|way| way.verify_signature(public, message, signature).is_ok())
    })
}

/// What dials a Locus of the home's.
pub(crate) struct Dial {
    /// A host and a port.
    address: String,
    whom: Whom,
    /// What was last said of there being none.
    said: Mutex<Option<NoLocus>>,
    /// The same of each role that is not reached.
    said_of: Mutex<BTreeMap<LocusRole, NoLocus>>,
}

impl Dial {
    /// The one of the home's own, which the file `identities` says who it is.
    pub(crate) fn new(address: String, identities: PathBuf) -> Self {
        Self::of(address, Whom::Says(identities))
    }

    /// One of a node where the home was given a place.
    pub(crate) fn to(address: String, identities: Identities) -> Self {
        Self::of(address, Whom::These(identities))
    }

    fn of(address: String, whom: Whom) -> Self {
        Self {
            address,
            whom,
            said: Mutex::default(),
            said_of: Mutex::default(),
        }
    }

    fn identities(&self) -> Result<Identities, String> {
        let file = match &self.whom {
            Whom::These(identities) => return Ok(identities.clone()),
            Whom::Says(file) => file,
        };
        let read = || {
            let mut text = Vec::new();
            // It is opened as itself: no link leads elsewhere, and nothing that
            // is no regular file is waited for.
            let flags = OFlags::NOFOLLOW | OFlags::NONBLOCK;
            let mut opens = File::options();
            let file = opens
                .read(true)
                .custom_flags(flags.bits().cast_signed())
                .open(file)?;
            if !file.metadata()?.is_file() {
                return Err(io::Error::other("it is no regular file"));
            }
            file.take(MAX_BYTES as u64 + 1).read_to_end(&mut text)?;
            Ok::<_, io::Error>(text)
        };
        let text = read().map_err(|why| format!("nothing says who it is: {why}"))?;
        let read = (text.len() <= MAX_BYTES).then(|| Identities::read(&text).ok());
        read.flatten()
            .ok_or_else(|| "what says who it is does not read".to_owned())
    }

    /// A connection to `at`, whose other end is the one `takes` took for `name`,
    /// and speaks `protocol`.
    async fn connects(
        &self,
        at: &str,
        takes: Arc<dyn ServerCertVerifier>,
        (name, protocol): (&'static str, &[u8]),
    ) -> Result<TlsStream<TcpStream>, NoLocus> {
        let unreached = |why: &dyn Display| NoLocus::Unreached(why.to_string());
        let tls = connector(takes, protocol).map_err(|why| unreached(&why))?;
        let connects = async {
            let stream = TcpStream::connect(at).await?;
            stream.set_nodelay(true)?;
            let name = ServerName::try_from(name).map_err(io::Error::other)?;
            tls.connect(name, stream).await
        };
        let stream = connects.await.map_err(|why| {
            let its = why.get_ref().and_then(|its| its.downcast_ref());
            match its {
                Some(Error::InvalidCertificate(its)) => NoLocus::Another(unproved(its)),
                Some(
                    Error::InvalidMessage(_)
                    | Error::AlertReceived(AlertDescription::NoApplicationProtocol),
                ) => unreached(&OTHER_RELEASE),
                _ => unreached(&why),
            }
        })?;
        if stream.get_ref().1.alpn_protocol() != Some(protocol) {
            return Err(unreached(&OTHER_RELEASE));
        }
        Ok(stream)
    }

    async fn dials(&self) -> Result<DialedLocus, NoLocus> {
        let takes = pinned(self.identities().map_err(NoLocus::Unreached)?);
        // Nobody reads the name.
        let stream = self.connects(&self.address, takes, ("locus", ALPN)).await?;
        let (_, session) = stream.get_ref();
        let exporter = session
            .export_keying_material([0; 32], EXPORTER.as_bytes(), None)
            .map_err(|why| NoLocus::Unreached(why.to_string()))?;
        let (from, to) = tokio::io::split(stream);
        Ok(DialedLocus {
            from: Box::new(from),
            to: Box::new(to),
            exporter,
        })
    }

    async fn dials_role(&self, role: LocusRole, at: &str) -> Result<RoleBytes, NoLocus> {
        let identities = self.identities().map_err(NoLocus::Unreached)?;
        let takes = certified(&identities).map_err(|why| NoLocus::Unreached(why.to_string()))?;
        let stream = self.connects(at, takes, (role.name(), HTTP)).await?;
        Ok(Box::new(stream))
    }

    /// Says why `role` is not reached at `at`, once for as long as it is the same,
    /// and that it is again.
    fn tells_of(&self, role: LocusRole, at: &str, told: Option<&NoLocus>) {
        let mut said = self.said_of.lock().unwrap_or_else(PoisonError::into_inner);
        if said.get(&role) == told {
            return;
        }
        let name = role.name();
        match told {
            None => eprintln!("cyfrd: its Locus is reached for {name} at {at} again"),
            Some(NoLocus::Another(why)) => {
                eprintln!("cyfrd: its Locus is not who answers for {name} at {at}: {why}");
            }
            Some(NoLocus::Unreached(why)) => {
                eprintln!("cyfrd: its Locus is not reached for {name} at {at}: {why}");
            }
            // A role is greeted by nobody.
            Some(NoLocus::Refused(_) | NoLocus::Silent) => {}
        }
        match told {
            None => said.remove(&role),
            Some(why) => said.insert(role, why.clone()),
        };
    }
}

impl LocusDial for Dial {
    fn dial(&self) -> BoxFuture<'_, Result<DialedLocus, NoLocus>> {
        Box::pin(self.dials())
    }

    fn reaches<'a>(
        &'a self,
        role: LocusRole,
        at: &'a str,
    ) -> BoxFuture<'a, Result<RoleBytes, NoLocus>> {
        Box::pin(async move {
            let reached = timeout(TAKES_WITHIN, self.dials_role(role, at)).await;
            let reached = reached.unwrap_or_else(|_| {
                let within = TAKES_WITHIN.as_secs();
                Err(NoLocus::Unreached(format!(
                    "it did not answer within {within} seconds. A firewall between the two has to \
                     let this machine reach that port"
                )))
            });
            self.tells_of(role, at, reached.as_ref().err());
            reached
        })
    }

    fn whom(&self) -> Option<&Identities> {
        match &self.whom {
            Whom::These(identities) => Some(identities),
            Whom::Says(_) => None,
        }
    }

    fn vouches(&self, name: &str, statement: &str, signature: &[u8]) -> bool {
        let Ok(identities) = self.identities() else {
            return false;
        };
        let mut its = identities.keys().filter(|(its, _)| *its == name);
        its.any(|(_, key)| is_signed(key, statement.as_bytes(), signature))
    }

    /// Once for as long as it is the same, so that no log fills with it.
    fn comes_to(&self, told: Result<(), &NoLocus>) {
        let told = told.err().cloned();
        let mut said = self.said.lock().unwrap_or_else(PoisonError::into_inner);
        if *said == told {
            return;
        }
        match &told {
            None => eprintln!("cyfrd: the home is on its Locus"),
            Some(NoLocus::Unreached(why)) => eprintln!("cyfrd: no Locus is reached: {why}"),
            Some(NoLocus::Another(why)) => {
                eprintln!("cyfrd: its Locus is another than it was: {why}");
            }
            Some(NoLocus::Refused(why)) => {
                eprintln!("cyfrd: its Locus does not take the home: {why:?}");
            }
            Some(NoLocus::Silent) => eprintln!("cyfrd: its Locus says nothing that reads"),
        }
        *said = told;
    }
}

#[cfg(test)]
#[path = "../tests/unit/locus.rs"]
mod tests;
