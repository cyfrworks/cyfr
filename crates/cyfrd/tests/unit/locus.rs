// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Whom a home takes for its Locus, and whom it does not.

use std::sync::atomic::{AtomicUsize, Ordering};

use prima::b64;
use rcgen::{CertificateParams, KeyPair, PKCS_ECDSA_P256_SHA256, PKCS_ED25519, PublicKeyData as _};
use rustls::pki_types::PrivateKeyDer;
use rustls::server::{ClientHello, ResolvesServerCert};
use rustls::sign::CertifiedKey;
use rustls::version::TLS12;
use rustls::{HandshakeKind, ServerConfig, SupportedProtocolVersion};
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
use tokio::net::TcpListener;
use tokio::sync::mpsc;
use tokio_rustls::TlsAcceptor;

use super::*;

/// The file a test's Loci are named in, gone when this is.
struct Said(PathBuf);

impl Said {
    fn new() -> Self {
        static MADE: AtomicUsize = AtomicUsize::new(0);
        let nth = MADE.fetch_add(1, Ordering::Relaxed);
        let name = format!("cyfrd-locus-{}-{nth}.json", std::process::id());
        Self(std::env::temp_dir().join(name))
    }

    /// It names whoever has these keys.
    fn names(&self, keys: &[&KeyPair]) {
        let named = keys.iter().enumerate().map(|(nth, key)| {
            let key = b64::encode_url(key.der_bytes());
            format!(r#""loc_{nth}":{{"tls_key":"{key}"}}"#)
        });
        let named: Vec<_> = named.collect();
        self.is(&format!(r#"{{"loci":{{{}}},"v":1}}"#, named.join(",")));
    }

    fn is(&self, text: &str) {
        std::fs::write(&self.0, text).unwrap();
    }
}

impl Drop for Said {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.0);
    }
}

fn ed25519() -> KeyPair {
    KeyPair::generate_for(&PKCS_ED25519).unwrap()
}

/// A certificate of `key`'s as its Locus makes one.
fn certificate(key: &KeyPair) -> CertificateDer<'static> {
    let params = CertificateParams::new(vec!["locus".to_owned()]).unwrap();
    params.self_signed(key).unwrap().der().clone()
}

/// Shows `certificate`, and proves with whatever key it was given.
#[derive(Debug)]
struct Shows(Arc<CertifiedKey>);

impl ResolvesServerCert for Shows {
    fn resolve(&self, _: ClientHello<'_>) -> Option<Arc<CertifiedKey>> {
        Some(self.0.clone())
    }
}

fn config(
    certificate: CertificateDer<'static>,
    signs: &KeyPair,
    version: &'static SupportedProtocolVersion,
    alpn: &[&[u8]],
) -> ServerConfig {
    let provider = Arc::new(rustls::crypto::aws_lc_rs::default_provider());
    let signs = PrivateKeyDer::try_from(signs.serialize_der()).unwrap();
    let signs = provider.key_provider.load_private_key(signs).unwrap();
    let shows = Shows(Arc::new(CertifiedKey::new(vec![certificate], signs)));
    let mut config = ServerConfig::builder_with_provider(provider)
        .with_protocol_versions(&[version])
        .unwrap()
        .with_no_client_auth()
        .with_cert_resolver(Arc::new(shows));
    config.alpn_protocols = alpn.iter().map(|it| it.to_vec()).collect();
    config
}

/// One whose Locus is as the shipped one, but for its certificate and its key.
fn usual(certificate: CertificateDer<'static>, signs: &KeyPair) -> ServerConfig {
    config(certificate, signs, &TLS13, &[ALPN])
}

/// What came of a connection at the Locus's end: how it was made, and the
/// bytes TLS gives out for it.
type Made = Option<(HandshakeKind, [u8; 32])>;

/// A Locus of a test's own: where it is, and what came of each connection.
/// It says one byte on each and answers one.
#[expect(
    clippy::disallowed_methods,
    reason = "a test starts work of its own, under no home's scope"
)]
async fn locus(tls: ServerConfig) -> (String, mpsc::UnboundedReceiver<Made>) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let at = listener.local_addr().unwrap().to_string();
    let (makes, made) = mpsc::unbounded_channel();
    let tls = TlsAcceptor::from(Arc::new(tls));
    tokio::spawn(async move {
        while let Ok((stream, _)) = listener.accept().await {
            let Ok(mut stream) = tls.accept(stream).await else {
                makes.send(None).unwrap();
                continue;
            };
            let _ = stream.write_all(b"!").await;
            let _ = stream.flush().await;
            // Whoever does not take it says so by now.
            let came = stream.read_u8().await.ok();
            let (_, session) = stream.get_ref();
            let exporter = session.export_keying_material([0; 32], EXPORTER.as_bytes(), None);
            let kind = session.handshake_kind().unwrap();
            makes.send(came.map(|_| (kind, exporter.unwrap()))).unwrap();
        }
    });
    (at, made)
}

/// What a home of its own comes to at `at`, once it took what is there for its
/// Locus: the bytes TLS gives out for the connection.
async fn reaches(dial: &Dial) -> Result<[u8; 32], String> {
    let mut dialed = dial.dial().await?;
    dialed.to.write_all(b"?").await.unwrap();
    dialed.to.flush().await.unwrap();
    assert_eq!(dialed.from.read_u8().await.unwrap(), b'!');
    Ok(dialed.exporter)
}

#[tokio::test]
async fn whoever_has_a_key_that_is_named_is_the_homes_locus() {
    let (key, other, said) = (ed25519(), ed25519(), Said::new());
    let (at, mut made) = locus(usual(certificate(&key), &key)).await;
    let dial = Dial::new(at, said.0.clone());
    // One among others. Each time is a connection of its own, which goes on
    // from no other.
    said.names(&[&other, &key]);
    let mut all = Vec::new();
    for _ in 0..3 {
        let exporter = reaches(&dial).await.unwrap();
        let made = made.recv().await.unwrap();
        assert!(
            matches!(made, Some((HandshakeKind::Full | HandshakeKind::FullWithHelloRetryRequest, its)) if its == exporter)
        );
        assert!(!all.contains(&exporter));
        all.push(exporter);
    }
    // The file is read each time.
    said.names(&[&other]);
    assert!(reaches(&dial).await.is_err());
    assert_eq!(made.recv().await, Some(None));
    said.names(&[&key]);
    assert!(reaches(&dial).await.is_ok());
}

/// What else a certificate says is nobody's to say: when it is good, whom it
/// is for and who vouches for it.
#[tokio::test]
async fn a_locus_is_known_by_its_key_and_by_nothing_else_of_its_certificate() {
    let (key, authority, said) = (ed25519(), ed25519(), Said::new());
    said.names(&[&key]);
    let mut over = CertificateParams::new(vec!["elsewhere.example".to_owned()]).unwrap();
    over.not_before = rcgen::date_time_ymd(1975, 1, 1);
    over.not_after = rcgen::date_time_ymd(1975, 1, 2);
    let mut vouches = CertificateParams::new(Vec::new()).unwrap();
    vouches.is_ca = rcgen::IsCa::Ca(rcgen::BasicConstraints::Unconstrained);
    let issuer = rcgen::Issuer::new(vouches, &authority);
    let vouched = CertificateParams::new(Vec::new()).unwrap();
    for shown in [
        over.self_signed(&key).unwrap(),
        vouched.signed_by(&key, &issuer).unwrap(),
    ] {
        let (at, _made) = locus(usual(shown.der().clone(), &key)).await;
        reaches(&Dial::new(at, said.0.clone())).await.unwrap();
    }
}

#[tokio::test]
async fn whoever_shows_the_key_and_cannot_prove_it_is_not_taken_for_the_locus() {
    let (key, other, said) = (ed25519(), ed25519(), Said::new());
    said.names(&[&key]);
    let p256 = KeyPair::generate_for(&PKCS_ECDSA_P256_SHA256).unwrap();
    for (tls, why) in [
        // The very certificate of the Locus's, which anybody may have seen,
        // by whoever has another key.
        (usual(certificate(&key), &other), "signature"),
        // Another key, and its own certificate.
        (
            usual(certificate(&other), &other),
            "ApplicationVerification",
        ),
        // A key of another kind is asked for by nobody.
        (usual(certificate(&p256), &p256), ""),
        (usual(certificate(&key), &p256), ""),
        // Another protocol, or none that is said.
        (config(certificate(&key), &key, &TLS13, &[b"h2"]), ""),
        (config(certificate(&key), &key, &TLS13, &[]), "protocol"),
        // TLS as it was before.
        (config(certificate(&key), &key, &TLS12, &[ALPN]), ""),
    ] {
        let (at, mut made) = locus(tls).await;
        let refused = reaches(&Dial::new(at, said.0.clone())).await.unwrap_err();
        assert!(
            refused.to_lowercase().contains(&why.to_lowercase()),
            "{refused}"
        );
        // Nothing the home says ever came to it.
        assert_eq!(made.recv().await, Some(None), "{refused}");
    }
}

#[tokio::test]
async fn a_home_that_is_not_told_who_its_locus_is_connects_to_nobody() {
    let (key, said) = (ed25519(), Said::new());
    let (at, mut made) = locus(usual(certificate(&key), &key)).await;
    let dial = Dial::new(at, said.0.clone());
    let missing = reaches(&dial).await.unwrap_err();
    assert!(missing.starts_with("nothing says who it is"), "{missing}");
    said.names(&[&key]);
    let whole = std::fs::read_to_string(&said.0).unwrap();
    for text in [
        String::new(),
        "{}".to_owned(),
        whole.replace(r#""v":1"#, r#""v":2"#),
        whole.trim_end_matches('}').to_owned(),
        format!("{whole}{}", " ".repeat(MAX_BYTES)),
    ] {
        said.is(&text);
        let unread = reaches(&dial).await.unwrap_err();
        assert_eq!(unread, "what says who it is does not read");
    }
    assert!(made.try_recv().is_err());
    said.is(&whole);
    assert!(reaches(&dial).await.is_ok());
}

/// What says who a Locus is is read as the file it is: its Locus writes it, and
/// may be anybody by then.
#[tokio::test]
async fn a_home_reads_who_its_locus_is_from_a_file_and_nothing_else() {
    let (key, said, other) = (ed25519(), Said::new(), Said::new());
    let (at, mut made) = locus(usual(certificate(&key), &key)).await;
    let dial = Dial::new(at, said.0.clone());
    other.names(&[&key]);
    std::os::unix::fs::symlink(&other.0, &said.0).unwrap();
    let link = reaches(&dial).await.unwrap_err();
    assert!(link.starts_with("nothing says who it is"), "{link}");
    std::fs::remove_file(&said.0).unwrap();
    // A pipe that nobody writes to would be waited for.
    let mode = rustix::fs::Mode::from_raw_mode(0o600);
    rustix::fs::mknodat(
        rustix::fs::CWD,
        &said.0,
        rustix::fs::FileType::Fifo,
        mode,
        0,
    )
    .unwrap();
    let pipe = reaches(&dial).await.unwrap_err();
    assert!(pipe.ends_with("it is no regular file"), "{pipe}");
    std::fs::remove_file(&said.0).unwrap();
    assert!(made.try_recv().is_err());
    said.names(&[&key]);
    assert!(reaches(&dial).await.is_ok());
}

/// The scheme is the key's own, whatever else the library knows.
#[test]
fn a_locus_is_asked_for_a_signature_of_its_kind_alone() {
    let text =
        br#"{"loci":{"loc_a":{"tls_key":"c9ESyzLpV0TyUnPEBMv_HP4gHOGtD2edoJwFZSjguy4"}},"v":1}"#;
    let pinned = Pinned {
        identities: Identities::read(text).unwrap(),
        provider: Arc::new(rustls::crypto::aws_lc_rs::default_provider()),
    };
    assert_eq!(
        pinned.supported_verify_schemes(),
        [SignatureScheme::ED25519]
    );
}

fn named(name: &str, key: &KeyPair) -> Identities {
    let key = b64::encode_url(key.der_bytes());
    let text = format!(r#"{{"loci":{{"{name}":{{"tls_key":"{key}"}}}},"v":1}}"#);
    Identities::read(text.as_bytes()).unwrap()
}

/// The Locus of a node is whoever the home was told with its place, and what the
/// home's own file says has no part in that.
#[tokio::test]
async fn the_locus_of_a_node_is_known_by_the_key_the_home_was_placed_with() {
    let (key, own) = (ed25519(), ed25519());
    let (at, mut made) = locus(usual(certificate(&key), &key)).await;
    let mut last = Vec::new();
    for _ in 0..2 {
        let dial = Dial::to(at.clone(), named("loc_node", &key));
        let exporter = reaches(&dial).await.unwrap();
        let made = made.recv().await.unwrap();
        assert!(
            matches!(made, Some((HandshakeKind::Full | HandshakeKind::FullWithHelloRetryRequest, its)) if its == exporter)
        );
        assert!(!last.contains(&exporter), "it goes on from no other");
        last.push(exporter);
    }
    let dial = Dial::to(at, named("loc_node", &own));
    assert!(reaches(&dial).await.is_err());
    assert_eq!(made.recv().await, Some(None));
    // By TLS as it was before, or by another protocol, nobody is.
    for tls in [
        config(certificate(&key), &key, &TLS12, &[ALPN]),
        config(certificate(&key), &key, &TLS13, &[]),
    ] {
        let (at, _made) = locus(tls).await;
        let dial = Dial::to(at, named("loc_node", &key));
        assert!(reaches(&dial).await.is_err());
    }
}

/// A Locus's word is its own: by its key, for that very text, and by the name it
/// is asked for as.
#[test]
fn a_locuss_word_is_by_its_own_key_and_name() {
    let vectors = prima::testkit::vectors("locus_backends");
    let homes = prima::testkit::vectors("locus_homes");
    let text = homes.cases("public")[0]["text"].as_str().unwrap();
    let nowhere = || "127.0.0.1:1".to_owned();
    let dial = Dial::to(nowhere(), Identities::read(text.as_bytes()).unwrap());
    let its = vectors.section("vm");
    let (name, said) = (its["service"].as_str().unwrap(), &its["said"][1]);
    let statement = said["statement"].as_str().unwrap();
    let signature = b64::decode_url(said["signature"].as_str().unwrap()).unwrap();
    assert!(dial.vouches(name, statement, &signature));
    assert!(!dial.vouches("loc_other", statement, &signature));
    assert!(!dial.vouches(name, &statement.replace("true", "false"), &signature));
    assert!(!dial.vouches(name, statement, &signature[1..]));
    assert!(!dial.vouches(name, statement, &[]));
    let other = Dial::to(nowhere(), named(name, &ed25519()));
    assert!(!other.vouches(name, statement, &signature));
    // The home's own is whoever its file names as it is asked.
    let file = Said::new();
    let own = Dial::new(nowhere(), file.0.clone());
    assert!(!own.vouches(name, statement, &signature));
    file.is(text);
    assert!(own.vouches(name, statement, &signature));
}
