// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Where a guest's URL goes.

use std::net::IpAddr;

/// Where a guest's URL goes, as the keeper sends it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Url {
    /// `http` or `https`.
    pub(crate) scheme: &'static str,
    /// In lower case, an IPv6 address in its brackets.
    pub(crate) host: String,
    /// The scheme's own where the URL names none.
    pub(crate) port: u16,
    /// The path, `/` for none, and the query after its `?`, as written.
    pub(crate) target: String,
}

/// The host and port of the URL `text` as they are written there.
pub(crate) fn authority(text: &str) -> &str {
    let rest = text.split_once("://").map_or(text, |(_, rest)| rest);
    rest.split(['/', '?', '#']).next().unwrap_or_default()
}

impl Url {
    /// The URL `text` spells: `http` or `https`, a host, perhaps a port,
    /// and no credential.
    pub(crate) fn parse(text: &str) -> Option<Self> {
        let (scheme, rest) = text.split_once("://")?;
        let scheme = match scheme.to_ascii_lowercase().as_str() {
            "http" => "http",
            "https" => "https",
            _ => return None,
        };
        let rest = rest.split_once('#').map_or(rest, |(rest, _)| rest);
        let end = rest.find(['/', '?']).unwrap_or(rest.len());
        let (authority, target) = rest.split_at(end);
        if authority.contains('@') {
            return None;
        }
        let (host, port) = match authority.strip_prefix('[') {
            Some(bracketed) => {
                let (address, after) = bracketed.split_once(']')?;
                address.parse::<std::net::Ipv6Addr>().ok()?;
                let port = match after {
                    "" => None,
                    after => Some(after.strip_prefix(':')?),
                };
                (format!("[{}]", address.to_ascii_lowercase()), port)
            }
            None => match authority.split_once(':') {
                Some((host, port)) => (host.to_ascii_lowercase(), Some(port)),
                None => (authority.to_ascii_lowercase(), None),
            },
        };
        let named = |b: u8| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'-' | b'_');
        let bracketed = host.starts_with('[');
        if host.is_empty() || !(bracketed || host.bytes().all(named)) {
            return None;
        }
        let default = if scheme == "https" { 443 } else { 80 };
        let port = match port {
            None => default,
            Some(digits) => {
                let digits = digits.trim_start_matches('0');
                let written = digits.len() <= 6 && digits.bytes().all(|b| b.is_ascii_digit());
                written.then(|| digits.parse::<u16>().ok()).flatten()?
            }
        };
        let target = match target.strip_prefix('?') {
            Some(query) => format!("/?{query}"),
            None if target.is_empty() => "/".to_owned(),
            None => target.to_owned(),
        };
        Some(Self {
            scheme,
            host,
            port,
            target,
        })
    }

    /// The host as a name is matched and resolved: without brackets.
    pub(crate) fn name(&self) -> &str {
        let bare = self.host.strip_prefix('[');
        bare.and_then(|host| host.strip_suffix(']'))
            .unwrap_or(&self.host)
    }

    /// The address the host itself is, when it is one.
    pub(crate) fn literal(&self) -> Option<IpAddr> {
        self.name().parse().ok()
    }

    /// The path alone.
    pub(crate) fn path(&self) -> &str {
        let target = &self.target;
        target
            .split_once('?')
            .map_or(target.as_str(), |(path, _)| path)
    }

    /// The query as written, for one that has any.
    pub(crate) fn query(&self) -> Option<&str> {
        self.target.split_once('?').map(|(_, query)| query)
    }

    fn default_port(&self) -> bool {
        self.port == if self.scheme == "https" { 443 } else { 80 }
    }

    /// Its scheme, host and port, with nothing of what is asked there: a path
    /// and a query can hold what must not be written down. A query never is, and
    /// a path only on the card that asks about it, for as long as that waits.
    pub(crate) fn origin(&self) -> String {
        let port = if self.default_port() {
            String::new()
        } else {
            format!(":{}", self.port)
        };
        format!("{}://{}{port}", self.scheme, self.host)
    }

    /// The one spelling a request's number is bound to.
    pub(crate) fn form(&self) -> String {
        format!("{}{}", self.origin(), self.target)
    }

    /// Whether a request to `other` would carry this one's credentials to
    /// the place they were meant for: the same scheme, host and port.
    pub(crate) fn same_origin(&self, other: &Self) -> bool {
        let same_host = match (self.literal(), other.literal()) {
            (Some(one), Some(other)) => one == other,
            _ => self.host == other.host,
        };
        self.scheme == other.scheme && same_host && self.port == other.port
    }
}

#[cfg(test)]
mod tests {
    use prima::testkit::{text, vectors};

    use super::*;

    #[test]
    fn a_url_is_pinned_and_sent_as_the_keeper_sends_it() {
        for case in vectors("host_api").cases("pinned_urls") {
            let url = Url::parse(text(&case["url"])).unwrap();
            let pin = &case["pin"];
            assert_eq!(url.target, text(&case["target"]));
            assert_eq!(url.scheme, text(&pin["scheme"]));
            assert_eq!(url.host, text(&pin["host"]));
            assert_eq!(u64::from(url.port), pin["port"].as_u64().unwrap());
            assert_eq!(url.form(), text(&case["form"]));
        }
    }

    #[test]
    fn what_names_no_host_or_carries_a_credential_is_no_url() {
        for text in [
            "ftp://example.com/",
            "https:///path",
            "https://user:pass@example.com/",
            "https://@example.com/",
            "https://example.com:99999/",
            "https://example.com:1234567/",
            "https://example.com:x/",
            "https://[::1/",
            "https://[not-an-address]/",
            "https://exa mple.com/",
            "example.com",
        ] {
            assert_eq!(Url::parse(text), None, "{text}");
        }
    }

    #[test]
    fn an_origin_is_a_scheme_a_host_and_a_port() {
        let url = |text| Url::parse(text).unwrap();
        let first = url("https://api.example.test/v1/items");
        assert!(first.same_origin(&url("https://API.example.test:443/v1/items/3")));
        assert!(!first.same_origin(&url("https://api.example.test:8443/v1/items/2")));
        assert!(!first.same_origin(&url("https://static.cdn.example.test/v1/items/4")));
        assert!(!first.same_origin(&url("http://api.example.test:443/")));
        // An address is the same origin however it is spelled.
        let v6 = url("http://[2001:db8::20]:8080/events");
        assert!(v6.same_origin(&url("http://[2001:0db8:0:0:0:0:0:20]:8080/events/next")));
        assert_eq!(v6.name(), "2001:db8::20");
        // What is kept of one says where it goes and nothing it asks.
        let asked = url("https://api.example.test:8443/v1?key=s3cr3t");
        assert_eq!(asked.origin(), "https://api.example.test:8443");
        assert!(asked.same_origin(&url(&asked.origin())));
        assert_eq!(first.path(), "/v1/items");
    }
}
