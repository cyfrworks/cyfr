// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the operator allows beyond the defaults, in `policy.json`:
//!
//! ```json
//! {"private_hosts": ["models.lan"], "certificate_roots": ["-----BEGIN CERTIFICATE-----…"]}
//! ```
//!
//! Each member may be left out, and so may the file.

use std::sync::{Arc, OnceLock};

use prima::dest::HostPattern;
use rustls::client::Resumption;
use rustls::pki_types::CertificateDer;
use rustls::pki_types::pem::PemObject as _;
use rustls::{ClientConfig, RootCertStore};
use serde::{Deserialize, Serialize};

use crate::folder::Folder;
use crate::{Refused, Stop};

pub(crate) const FILE: &str = "policy.json";

#[derive(Default, Serialize, Deserialize)]
#[serde(remote = "Self", default, deny_unknown_fields)]
struct Stored {
    private_hosts: Vec<HostPattern>,
    certificate_roots: Vec<String>,
}

prima::object_only!(Stored);

pub(crate) struct Policy {
    private_hosts: Vec<String>,
    added: RootCertStore,
    tls: OnceLock<Arc<ClientConfig>>,
}

fn refused(why: &str) -> Stop {
    Refused::Policy(why.to_owned()).into()
}

impl Policy {
    /// What holds where the operator says nothing.
    #[cfg(feature = "testkit")]
    pub(crate) fn nothing_more() -> Self {
        Self {
            private_hosts: Vec::new(),
            added: RootCertStore::empty(),
            tls: OnceLock::new(),
        }
    }

    pub(crate) fn load(folder: &Folder) -> Result<Self, Stop> {
        let text = folder
            .read(FILE)
            .map_err(Stop::failed("reading policy.json"))?;
        Self::read(text.as_ref().map(|text| text.as_slice()))
    }

    /// The policy a file's `text` spells, or that of an operator who says
    /// nothing.
    pub(crate) fn read(text: Option<&[u8]>) -> Result<Self, Stop> {
        let stored = match text {
            Some(text) => serde_json::from_slice(text)
                .map_err(|_| refused("is not a policy: private_hosts and certificate_roots"))?,
            None => Stored::default(),
        };
        let private_hosts = stored
            .private_hosts
            .into_iter()
            .map(|host| match host {
                HostPattern::Exact(name) => Ok(name),
                HostPattern::Below(_) => Err(refused("names each private host whole, without *")),
            })
            .collect::<Result<_, _>>()?;
        let mut added = RootCertStore::empty();
        for pem in stored.certificate_roots {
            let before = added.len();
            for root in CertificateDer::pem_slice_iter(pem.as_bytes()) {
                root.ok()
                    .and_then(|root| added.add(root).ok())
                    .ok_or_else(|| refused("has a certificate root that does not read"))?;
            }
            if added.len() == before {
                return Err(refused("has a certificate root that is no certificate"));
            }
        }
        Ok(Self {
            private_hosts,
            added,
            tls: OnceLock::new(),
        })
    }

    /// Whether `host` may be at a private address.
    pub(crate) fn is_private(&self, host: &str) -> bool {
        self.private_hosts.iter().any(|listed| listed == host)
    }

    /// Who may vouch for a host: the public authorities and the operator's.
    fn roots(&self) -> RootCertStore {
        let mut roots = self.added.clone();
        roots.extend(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
        roots
    }

    /// How a connection is secured: by those roots alone, for HTTP/1.1,
    /// and with nothing of one connection kept for the next.
    pub(crate) fn tls(&self) -> Arc<ClientConfig> {
        let made = self.tls.get_or_init(|| {
            let provider = Arc::new(rustls::crypto::aws_lc_rs::default_provider());
            let mut config = ClientConfig::builder_with_provider(provider)
                .with_safe_default_protocol_versions()
                .expect("the provider has a suite for each default version")
                .with_root_certificates(self.roots())
                .with_no_client_auth();
            config.alpn_protocols = vec![b"http/1.1".to_vec()];
            config.resumption = Resumption::disabled();
            Arc::new(config)
        });
        made.clone()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testing::{Authority, Scratch};

    #[test]
    fn a_policy_says_all_it_means_or_nothing_starts() {
        let scratch = Scratch::new();
        let folder = scratch.folder();
        let none = Policy::load(&folder).unwrap();
        assert!(!none.is_private("models.lan") && none.added.is_empty());

        let load = |text: &str| {
            folder.replace(FILE, text.as_bytes(), 0o600).unwrap();
            Policy::load(&folder)
        };
        let root = serde_json::to_string(&Authority::new().pem()).unwrap();
        let policy = load(&format!(
            r#"{{"private_hosts":["models.lan"],"certificate_roots":[{root}]}}"#
        ))
        .unwrap();
        assert!(policy.is_private("models.lan"));
        assert!(!policy.is_private("a.models.lan") && !policy.is_private("lan"));
        let public = webpki_roots::TLS_SERVER_ROOTS;
        assert!(public.len() > 50);
        assert_eq!(policy.roots().len(), public.len() + 1);
        assert_eq!(none.roots().len(), public.len());

        for text in [
            "",
            "[]",
            r#"{"private_host":[]}"#,
            r#"{"private_hosts":["*.lan.example"]}"#,
            r#"{"private_hosts":["Models.lan"]}"#,
            r#"{"certificate_roots":[""]}"#,
            r#"{"certificate_roots":["-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----"]}"#,
        ] {
            assert!(
                matches!(load(text), Err(Stop::Refused(Refused::Policy(_)))),
                "{text}"
            );
        }
    }
}
