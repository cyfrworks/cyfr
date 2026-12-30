// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Whether a request may be pinned at all, before its person is asked and
//! before anything is looked up, and which address it is pinned to.

use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};

use ipnet::IpNet;
use prima::locus::authority::Egress;
use prima::net::{self, Reach, Verdict};

use crate::core::Url;

/// What the operator says of where the requests of this home's people may go,
/// a run's and those to their tool servers.
#[derive(Debug, Clone, Default)]
pub struct EgressPolicy {
    /// The hosts whose private addresses a request may reach. A person's
    /// answer adds none.
    pub private_hosts: Vec<String>,
    /// The networks this home's own services answer on, which no request
    /// reaches.
    pub own: Vec<IpNet>,
}

impl EgressPolicy {
    /// Whether the operator listed `host` as one of their own.
    pub(crate) fn is_listed(&self, host: &str) -> bool {
        let is_it = |private: &String| private.eq_ignore_ascii_case(host);
        self.private_hosts.iter().any(is_it)
    }

    /// The `addresses` of `host`, each as the one rule judges it.
    pub(crate) fn judge(
        &self,
        host: &str,
        addresses: impl IntoIterator<Item = IpAddr>,
    ) -> Vec<(IpAddr, Verdict)> {
        let reach = Reach {
            own: &self.own,
            private_host: self.is_listed(host),
        };
        let judge = |address| (address, net::judge(address, reach));
        addresses.into_iter().map(judge).collect()
    }

    /// The addresses that `host` is known to be at before anyone looks it up:
    /// it is one itself, however it is spelled, or a name of this machine's own
    /// (RFC 6761 §6.3). None for any other, and for a name below `localhost`
    /// that the operator listed: theirs may be another machine's.
    pub(crate) fn known(&self, host: &str) -> Option<Vec<IpAddr>> {
        let spelled = host.parse().ok().or_else(|| numbers(host).map(IpAddr::V4));
        if let Some(address) = spelled {
            return Some(vec![address]);
        }
        let name = host.strip_suffix('.').unwrap_or(host);
        let is_below = || name.ends_with(".localhost") && !self.is_listed(host);
        (name == "localhost" || is_below())
            .then(|| vec![Ipv4Addr::LOCALHOST.into(), Ipv6Addr::LOCALHOST.into()])
    }

    /// Whether nothing is sent to `host`, as far as that is known before anyone
    /// looks it up.
    pub(crate) fn is_nowhere(&self, host: &str) -> bool {
        let known = self.known(host);
        known.is_some_and(|at| self.pick(host, at).is_none())
    }

    /// The one of the `addresses` of `host` that a request there is sent
    /// to, or none when it may reach none of them.
    pub fn pick(&self, host: &str, addresses: impl IntoIterator<Item = IpAddr>) -> Option<IpAddr> {
        chosen(&self.judge(host, addresses))
    }

    /// The same for a request to a tool server, which is reached with no TLS
    /// only at an address that stays private, of a host the operator listed:
    /// what is asked of it never crosses a public network in the clear, wherever
    /// its name leads by now.
    pub fn pick_server(
        &self,
        is_over_tls: bool,
        host: &str,
        addresses: impl IntoIterator<Item = IpAddr>,
    ) -> Option<IpAddr> {
        let mut judged = self.judge(host, addresses);
        let stays = |(address, verdict): &(IpAddr, Verdict)| {
            *verdict == Verdict::Private && net::stays_private(*address)
        };
        judged.retain(|it| is_over_tls || stays(it));
        chosen(&judged)
    }
}

/// The IPv4 address that `host` spells to whatever looks names up, which reads
/// one as `inet_aton` does: one to four numbers, each decimal, octal behind a
/// `0` or hexadecimal behind a `0x`, of which the last one fills what
/// the others leave.
fn numbers(host: &str) -> Option<Ipv4Addr> {
    let number = |part: &str| {
        let (digits, radix) = match part.strip_prefix("0x").or(part.strip_prefix("0X")) {
            Some(digits) => (digits, 16),
            None if part.len() > 1 && part.starts_with('0') => (part, 8),
            None => (part, 10),
        };
        // A sign is none of a number's digits here.
        let whole = digits.bytes().all(|b| b.is_ascii_hexdigit());
        whole.then(|| u32::from_str_radix(digits, radix).ok())?
    };
    let parts: Option<Vec<u32>> = host.split('.').map(number).collect();
    let parts = parts?;
    let (last, before) = parts.split_last()?;
    let left = 32 - 8 * u32::try_from(before.len()).ok().filter(|many| *many < 4)?;
    let fits = before.iter().all(|part| *part < 256) && u64::from(*last) < 1 << left;
    let begun = before
        .iter()
        .fold(0, |all, part| (all << 8) | u64::from(*part));
    let whole = u32::try_from((begun << left) | u64::from(*last)).ok()?;
    fits.then(|| Ipv4Addr::from(whole))
}

/// The address a request is pinned to, among those `judged`: one that may
/// be reached, and an IPv4 one where there is one, since the island's guard
/// forwards nothing else from the role.
pub(crate) fn chosen(judged: &[(IpAddr, Verdict)]) -> Option<IpAddr> {
    let reached =
        |(_, verdict): &&(IpAddr, Verdict)| matches!(verdict, Verdict::Public | Verdict::Private);
    let mut reached = judged.iter().filter(reached).map(|(address, _)| *address);
    let first = reached.next()?;
    Some(if first.is_ipv4() {
        first
    } else {
        reached.find(IpAddr::is_ipv4).unwrap_or(first)
    })
}

/// Whether a manifest's `egress` reaches `url`, or the name of what refuses
/// it. A redirect's hop is `from` the request that was answered with it: one
/// to another origin would carry that request's credentials there, and is
/// refused whether or not the manifest reaches it.
pub(crate) fn reaches(egress: &Egress, url: &Url, from: Option<&Url>) -> Result<(), &'static str> {
    if from.is_some_and(|from| !from.same_origin(url)) {
        return Err("redirect_credentials");
    }
    let scheme = egress.schemes.iter().any(|scheme| scheme == url.scheme);
    (scheme && net::domain_allowed(url.name(), &egress.domains))
        .then_some(())
        .ok_or("domain")
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeMap;

    use prima::json;
    use prima::locus::host_api::{PinPurpose, read_call, read_egress_pin};
    use prima::testkit::{text, vectors};

    use super::*;

    fn egress(domains: Vec<String>) -> Egress {
        Egress {
            domains,
            methods: vec!["GET".to_owned()],
            schemes: vec!["https".to_owned(), "http".to_owned()],
            private_ips: Vec::new(),
        }
    }

    #[test]
    fn a_host_is_known_by_every_spelling_that_is_looked_up_as_an_address() {
        let policy = EgressPolicy {
            // This machine itself is reached by nobody, listed or not.
            private_hosts: ["localhost", "models.localhost", "10.1.2.5"]
                .map(str::to_owned)
                .to_vec(),
            own: Vec::new(),
        };
        for (host, address) in [
            ("127.0.0.1", "127.0.0.1"),
            ("127.1", "127.0.0.1"),
            ("2130706433", "127.0.0.1"),
            ("0x7f000001", "127.0.0.1"),
            ("0x7f.0.0x1", "127.0.0.1"),
            ("0177.0.0.01", "127.0.0.1"),
            ("192.168.257", "192.168.1.1"),
            ("0", "0.0.0.0"),
            ("4294967295", "255.255.255.255"),
            ("10.1.2.5", "10.1.2.5"),
            ("::1", "::1"),
        ] {
            let address = address.parse().unwrap();
            assert_eq!(policy.known(host), Some(vec![address]), "{host}");
        }
        let here = ["localhost", "localhost.", "api.localhost"];
        for host in here {
            assert_eq!(policy.known(host).unwrap().len(), 2, "{host}");
        }
        for host in [
            "models.localhost",
            "mylocalhost",
            "localhost.example.com",
            "example.com",
            "4294967296",
            "1.2.3.256",
            "1.256.3",
            "1.16777216",
            "1.2.3.4.5",
            "1..2",
            "127.1.",
            "08.0.0.1",
            "0x",
            "0x7g",
            "a.1",
            "+1",
            "",
        ] {
            assert_eq!(policy.known(host), None, "{host}");
        }
    }

    /// The calls one attempt makes, in order: a hop is held to the request
    /// its pin was given to.
    #[test]
    fn a_first_request_is_held_to_the_domains_and_a_hop_to_its_origin() {
        let vectors = vectors("host_api");
        let mut pinned = BTreeMap::new();
        for case in vectors.cases("egress_policy_cases") {
            let named = text(&case["name"]);
            let callback = prima::locus::host_api::Callback::EgressPin;
            let args = read_call(callback, text(&case["body"]).as_bytes()).unwrap();
            let request = read_egress_pin(&args).unwrap();
            let url = Url::parse(&request.url).unwrap();
            let domains = case["domains"].as_array().unwrap();
            let egress = egress(domains.iter().map(|it| text(it).to_owned()).collect());
            let from: Option<&Url> = match &request.purpose {
                PinPurpose::Redirect { from } => Some(&pinned[from]),
                PinPurpose::Fetch | PinPurpose::Stream => None,
            };

            let expect = &case["expect"];
            let allowed = net::domain_allowed(url.name(), &egress.domains);
            assert_eq!(expect["domain_allowed"], allowed, "{named}");
            let origin = from.map(|from| from.same_origin(&url));
            assert_eq!(
                expect.get("same_origin").and_then(|it| it.as_bool()),
                origin
            );

            let answer = json::read(text(&case["answer"]).as_bytes()).unwrap();
            let refused = answer.get("error").and_then(json::Value::as_text);
            let reached = reaches(&egress, &url, from);
            assert_eq!(reached.err(), refused, "{named}");
            if let Some(pin) = answer.get("ok") {
                let id = pin.get("id").and_then(json::Value::as_text).unwrap();
                pinned.insert(id.to_owned(), url);
            }
        }
        // A hop elsewhere is told so though the manifest does not reach it.
        let first = Url::parse("https://api.example.test/v1").unwrap();
        let hop = Url::parse("http://login.other.test/session").unwrap();
        let egress = egress(vec!["api.example.test".to_owned()]);
        assert_eq!(reaches(&egress, &hop, None), Err("domain"));
        assert_eq!(
            reaches(&egress, &hop, Some(&first)),
            Err("redirect_credentials")
        );
    }

    #[test]
    fn a_scheme_the_manifest_does_not_name_is_not_reached() {
        let mut only = egress(vec!["*".to_owned()]);
        only.schemes = vec!["https".to_owned()];
        let url = |text| Url::parse(text).unwrap();
        assert_eq!(reaches(&only, &url("https://a.test/"), None), Ok(()));
        assert_eq!(reaches(&only, &url("http://a.test/"), None), Err("domain"));
        let nothing = Egress::default();
        assert_eq!(
            reaches(&nothing, &url("https://a.test/"), None),
            Err("domain")
        );
    }
}
