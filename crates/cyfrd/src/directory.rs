// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Reading the account directory over HTTP (`directory_wire.json`), at the
//! one address the home was told. It is believed about nothing but the order
//! of a log: Sanctum verifies every entry itself.

use std::pin::pin;
use std::sync::Arc;
use std::time::Duration;

use emissary::io::{self, Io, Whole};
use hyper::client::conn::http1;
use hyper::header::{ACCEPT, CONNECTION, HOST, HeaderValue};
use hyper::{Request, StatusCode, Uri};
use prima::identity::grammar::Address;
use prima::task::BoxFuture;
use prima::{Class, Reason, Refusal};
use rustls::pki_types::pem::PemObject as _;
use rustls::pki_types::{CertificateDer, ServerName};
use rustls::{ClientConfig, RootCertStore};
use sanctum::DirectoryTransport;
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::net::TcpStream;
use tokio::time::timeout;
use tokio_rustls::TlsConnector;

use crate::opening::Stop;

/// How long one page may take, and the most it spans.
const WITHIN: Duration = Duration::from_secs(10);
const MAX_PAGE_BYTES: usize = 256 * 1024;

const UNREAD: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("directory_unreachable"),
    "The account directory cannot be reached just now.",
);
const UNKNOWN: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("account_unknown"),
    "The account directory knows no such account.",
);

pub(crate) struct PinnedDirectory {
    address: Address,
    host: String,
    port: u16,
    /// None for an address without TLS.
    tls: Option<(TlsConnector, ServerName<'static>)>,
}

/// How a directory is known: by the public authorities and by `roots`, each
/// as PEM.
fn trusts(roots: &[String]) -> Result<ClientConfig, Stop> {
    let wrong = || Stop::Refused("the description: directory_roots does not read".to_owned());
    let mut store = RootCertStore::empty();
    store.extend(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
    for pem in roots {
        let before = store.len();
        for root in CertificateDer::pem_slice_iter(pem.as_bytes()) {
            let root = root.map_err(|_| wrong())?;
            store.add(root).map_err(|_| wrong())?;
        }
        if store.len() == before {
            return Err(wrong());
        }
    }
    let provider = Arc::new(rustls::crypto::aws_lc_rs::default_provider());
    let config = ClientConfig::builder_with_provider(provider)
        .with_safe_default_protocol_versions()
        .map_err(|why| Stop::Faulted(format!("no TLS: {why}")))?;
    let mut config = config.with_root_certificates(store).with_no_client_auth();
    config.alpn_protocols = vec![b"http/1.1".to_vec()];
    Ok(config)
}

impl PinnedDirectory {
    pub(crate) fn new(address: Address, roots: &[String]) -> Result<Self, Stop> {
        let wrong = || Stop::Refused("the description: directory is not an address".to_owned());
        let url: Uri = address.as_str().parse().map_err(|_| wrong())?;
        let host = url.host().ok_or_else(wrong)?.to_owned();
        let secure = url.scheme_str() == Some("https");
        // Read whether or not they are needed: a root that is none is a
        // mistake somebody has to hear of.
        let config = trusts(roots)?;
        let tls = secure.then(|| {
            let name = ServerName::try_from(host.clone()).map_err(|_| wrong())?;
            Ok::<_, Stop>((TlsConnector::from(Arc::new(config)), name))
        });
        Ok(Self {
            host,
            port: url.port_u16().unwrap_or(if secure { 443 } else { 80 }),
            tls: tls.transpose()?,
            address,
        })
    }

    /// One page of `account`'s log, from its entry `from`.
    async fn page(&self, account: &str, from: u64) -> Result<Vec<u8>, Refusal> {
        let named = |b: u8| b.is_ascii_alphanumeric() || b == b'_';
        if account.is_empty() || !account.bytes().all(named) {
            return Err(UNKNOWN);
        }
        // The page after the entry before it, and the first after none.
        let after = match from {
            0 => "-1".to_owned(),
            from => (from - 1).to_string(),
        };
        let base = self.address.as_str();
        let url = format!("{base}/directory/v1/{account}?after={after}");
        let url: Uri = url.parse().map_err(|_| UNKNOWN)?;
        let stream = TcpStream::connect((self.host.as_str(), self.port)).await;
        let stream = stream.map_err(|_| UNREAD)?;
        match &self.tls {
            None => ask(stream, &url).await,
            Some((tls, name)) => {
                let stream = tls.connect(name.clone(), stream).await;
                ask(stream.map_err(|_| UNREAD)?, &url).await
            }
        }
    }
}

/// Asks for `url` over `stream`, which is used for nothing else.
async fn ask<S>(stream: S, url: &Uri) -> Result<Vec<u8>, Refusal>
where
    S: AsyncRead + AsyncWrite + Unpin + 'static,
{
    let handshake = http1::handshake(Io(stream)).await;
    let (mut sender, connection) = handshake.map_err(|_| UNREAD)?;
    let mut request = Request::new(Whole::default());
    let target = url.path_and_query().ok_or(UNKNOWN)?;
    *request.uri_mut() = target.as_str().parse().map_err(|_| UNKNOWN)?;
    let authority = url.authority().ok_or(UNKNOWN)?.as_str();
    let headers = request.headers_mut();
    headers.insert(HOST, HeaderValue::from_str(authority).map_err(|_| UNKNOWN)?);
    headers.insert(ACCEPT, HeaderValue::from_static("application/json"));
    headers.insert(CONNECTION, HeaderValue::from_static("close"));
    let asked = async {
        let response = sender.send_request(request).await.map_err(|_| UNREAD)?;
        match response.status() {
            StatusCode::OK => {}
            // It has none by that name, or has one no more.
            StatusCode::NOT_FOUND | StatusCode::GONE => return Err(UNKNOWN),
            // Whatever else it says, and wherever it points, is no log.
            _ => return Err(UNREAD),
        }
        let page = io::read(response.into_body(), MAX_PAGE_BYTES).await;
        page.map_err(|_| UNREAD)
    };
    let mut asked = pin!(asked);
    tokio::select! {
        biased;
        answered = &mut asked => answered,
        // It has read the whole answer by then, or never will.
        _ = connection => asked.await,
    }
}

impl DirectoryTransport for PinnedDirectory {
    fn log(&self, account: &str, from: u64) -> BoxFuture<'_, Result<Vec<u8>, Refusal>> {
        let account = account.to_owned();
        Box::pin(async move {
            let page = timeout(WITHIN, self.page(&account, from)).await;
            page.unwrap_or(Err(UNREAD))
        })
    }
}

#[cfg(test)]
#[expect(
    clippy::disallowed_methods,
    reason = "a test starts work of its own, under no home's scope"
)]
mod tests {
    use rustls::ServerConfig;
    use rustls::pki_types::PrivateKeyDer;
    use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
    use tokio::net::TcpListener;
    use tokio::sync::mpsc;
    use tokio_rustls::TlsAcceptor;

    use super::*;

    const ACCOUNT: &str = "per_55517eb2";

    async fn answers<S: AsyncRead + AsyncWrite + Unpin>(
        mut stream: S,
        answer: &str,
        asked: &mpsc::UnboundedSender<String>,
    ) {
        let mut request = Vec::new();
        while !request.ends_with(b"\r\n\r\n") {
            match stream.read_u8().await {
                Ok(byte) => request.push(byte),
                Err(_) => return,
            }
        }
        asked.send(String::from_utf8(request).unwrap()).unwrap();
        let _ = stream.write_all(answer.as_bytes()).await;
        let _ = stream.shutdown().await;
    }

    /// A directory that answers every request so, with TLS if it is given a
    /// key. It answers its port and what it is asked.
    async fn directory(
        answer: &'static str,
        tls: Option<Arc<ServerConfig>>,
    ) -> (u16, mpsc::UnboundedReceiver<String>) {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let (asks, asked) = mpsc::unbounded_channel();
        tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                match &tls {
                    None => answers(stream, answer, &asks).await,
                    Some(tls) => {
                        let accepted = TlsAcceptor::from(tls.clone()).accept(stream).await;
                        if let Ok(stream) = accepted {
                            answers(stream, answer, &asks).await;
                        }
                    }
                }
            }
        });
        (port, asked)
    }

    fn at(address: &str, roots: &[String]) -> PinnedDirectory {
        let address = Address::parse(address).unwrap();
        PinnedDirectory::new(address, roots).ok().unwrap()
    }

    const PAGE: &str = "HTTP/1.1 200 OK\r\ncontent-length: 4\r\n\r\npage";

    #[tokio::test]
    async fn a_page_is_asked_for_by_the_entry_before_it() {
        let (port, mut asked) = directory(PAGE, None).await;
        let directory = at(&format!("http://127.0.0.1:{port}/at"), &[]);
        for (from, after) in [(0, "-1"), (1, "0"), (7, "6")] {
            assert_eq!(directory.log(ACCOUNT, from).await.unwrap(), b"page");
            let request = asked.recv().await.unwrap();
            let line = format!("GET /at/directory/v1/{ACCOUNT}?after={after} HTTP/1.1\r\n");
            assert!(request.starts_with(&line), "{request}");
            assert!(request.contains(&format!("host: 127.0.0.1:{port}\r\n")));
        }
        // A name that would be another path is nobody's.
        for account in ["", "per_1/../x", "per_1?after=0", "per 1"] {
            let refused = directory.log(account, 0).await.unwrap_err();
            assert_eq!(refused.class, Class::NotFound);
        }
        assert!(asked.try_recv().is_err());
    }

    #[tokio::test]
    async fn a_directory_that_answers_no_log_is_one_that_cannot_be_read() {
        for (answer, class) in [
            (
                "HTTP/1.1 404 No\r\ncontent-length: 0\r\n\r\n",
                Class::NotFound,
            ),
            (
                "HTTP/1.1 410 No\r\ncontent-length: 0\r\n\r\n",
                Class::NotFound,
            ),
            (
                "HTTP/1.1 302 Found\r\nlocation: http://127.0.0.1/\r\ncontent-length: 0\r\n\r\n",
                Class::Unavailable,
            ),
            (
                "HTTP/1.1 429 No\r\ncontent-length: 0\r\n\r\n",
                Class::Unavailable,
            ),
            (
                "HTTP/1.1 503 No\r\ncontent-length: 0\r\n\r\n",
                Class::Unavailable,
            ),
            (
                "HTTP/1.1 200 OK\r\ncontent-length: 9\r\n\r\ncut",
                Class::Unavailable,
            ),
            (
                "HTTP/1.1 200 OK\r\ncontent-length: 262145\r\n\r\n",
                Class::Unavailable,
            ),
            ("no HTTP", Class::Unavailable),
            ("", Class::Unavailable),
        ] {
            let (port, _asked) = directory(answer, None).await;
            let directory = at(&format!("http://127.0.0.1:{port}"), &[]);
            let refused = directory.log(ACCOUNT, 0).await.unwrap_err();
            assert_eq!(refused.class, class, "{answer}");
        }
        let nobody = at("http://127.0.0.1:1", &[]);
        assert_eq!(nobody.log(ACCOUNT, 0).await.unwrap_err(), UNREAD);
    }

    #[tokio::test]
    async fn a_directory_is_known_by_its_certificate_or_not_at_all() {
        let made = rcgen::generate_simple_self_signed(vec!["localhost".to_owned()]).unwrap();
        let provider = Arc::new(rustls::crypto::aws_lc_rs::default_provider());
        let key = PrivateKeyDer::try_from(made.signing_key.serialize_der()).unwrap();
        let tls = ServerConfig::builder_with_provider(provider)
            .with_safe_default_protocol_versions()
            .unwrap()
            .with_no_client_auth()
            .with_single_cert(vec![made.cert.der().clone()], key)
            .unwrap();
        let (port, mut asked) = directory(PAGE, Some(Arc::new(tls))).await;
        let address = format!("https://localhost:{port}");
        let vouched = at(&address, &[made.cert.pem()]);
        assert_eq!(vouched.log(ACCOUNT, 0).await.unwrap(), b"page");
        asked.recv().await.unwrap();
        // Nobody vouches for it, or it is vouched for under another name.
        let elsewhere = format!("https://127.0.0.1:{port}");
        for unknown in [at(&address, &[]), at(&elsewhere, &[made.cert.pem()])] {
            assert_eq!(unknown.log(ACCOUNT, 0).await.unwrap_err(), UNREAD);
        }
        assert!(asked.try_recv().is_err(), "nothing was asked of it");
    }

    #[test]
    fn a_root_that_is_none_is_refused() {
        let empty = "-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----";
        for root in ["", "a certificate", empty] {
            let address = Address::parse("http://127.0.0.1:1").unwrap();
            let refused = PinnedDirectory::new(address, &[root.to_owned()]);
            assert!(matches!(refused, Err(Stop::Refused(_))), "{root}");
        }
    }
}
