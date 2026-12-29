// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The way to the home's Locus: one TCP connection, over TLS 1.3, to whoever
//! has a key that the machine says is a Locus's of the home's.
//!
//! That key is all there is to know them by. No authority vouches for a
//! Locus, so what else its certificate says, its names and its dates among
//! it, is read by nobody.

use std::fs::File;
use std::io::{self, Read as _};
use std::os::unix::fs::OpenOptionsExt as _;
use std::path::PathBuf;
use std::sync::{Arc, Mutex, PoisonError};

use opus::ports::{DialedLocus, LocusDial, NoLocus};
use prima::locus::identity::{Identities, MAX_BYTES};
use prima::locus::stream::{ALPN, EXPORTER};
use prima::task::BoxFuture;
use rustix::fs::OFlags;
use rustls::client::Resumption;
use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::crypto::{CryptoProvider, verify_tls13_signature};
use rustls::pki_types::{CertificateDer, ServerName, UnixTime};
use rustls::server::ParsedCertificate;
use rustls::version::TLS13;
use rustls::{
    CertificateError, ClientConfig, DigitallySignedStruct, Error, PeerIncompatible, PeerMisbehaved,
    SignatureScheme,
};
use tokio::net::TcpStream;
use tokio_rustls::TlsConnector;

/// What a Locus's key signs with, and nothing else does.
const SIGNS: SignatureScheme = SignatureScheme::ED25519;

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

/// What connects to whoever `identities` name, and to nobody else. Each
/// connection is made anew: nothing is sent before the other end has proved
/// who it is, and none goes on from another.
fn connector(identities: Identities) -> Result<TlsConnector, Error> {
    let provider = Arc::new(rustls::crypto::aws_lc_rs::default_provider());
    let pinned = Pinned {
        identities,
        provider: provider.clone(),
    };
    let mut config = ClientConfig::builder_with_provider(provider)
        .with_protocol_versions(&[&TLS13])?
        .dangerous()
        .with_custom_certificate_verifier(Arc::new(pinned))
        .with_no_client_auth();
    config.alpn_protocols = vec![ALPN.to_vec()];
    config.resumption = Resumption::disabled();
    config.enable_early_data = false;
    config.enable_sni = false;
    Ok(TlsConnector::from(Arc::new(config)))
}

/// What dials the home's Locus.
pub(crate) struct Dial {
    /// A host and a port.
    address: String,
    /// The file that says who it is. Its Locus writes it as it starts, so
    /// that it is read anew for each connection.
    identities: PathBuf,
    /// What was last said of there being none.
    said: Mutex<Option<NoLocus>>,
}

impl Dial {
    pub(crate) fn new(address: String, identities: PathBuf) -> Self {
        Self {
            address,
            identities,
            said: Mutex::default(),
        }
    }

    fn identities(&self) -> Result<Identities, String> {
        let read = || {
            let mut text = Vec::new();
            // It is opened as itself: no link leads elsewhere, and nothing that
            // is no regular file is waited for.
            let flags = OFlags::NOFOLLOW | OFlags::NONBLOCK;
            let mut opens = File::options();
            let file = opens
                .read(true)
                .custom_flags(flags.bits().cast_signed())
                .open(&self.identities)?;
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

    async fn connects(&self) -> Result<DialedLocus, String> {
        let tls = connector(self.identities()?).map_err(|why| why.to_string())?;
        let connects = async {
            let stream = TcpStream::connect(&self.address).await?;
            stream.set_nodelay(true)?;
            // Nobody reads the name.
            let name = ServerName::try_from("locus").map_err(io::Error::other)?;
            tls.connect(name, stream).await
        };
        let stream = connects.await.map_err(|why| why.to_string())?;
        let (_, session) = stream.get_ref();
        if session.alpn_protocol() != Some(ALPN) {
            return Err("it speaks another protocol".to_owned());
        }
        let exporter = session
            .export_keying_material([0; 32], EXPORTER.as_bytes(), None)
            .map_err(|why| why.to_string())?;
        let (from, to) = tokio::io::split(stream);
        Ok(DialedLocus {
            from: Box::new(from),
            to: Box::new(to),
            exporter,
        })
    }
}

impl LocusDial for Dial {
    fn dial(&self) -> BoxFuture<'_, Result<DialedLocus, String>> {
        Box::pin(self.connects())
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
