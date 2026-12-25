// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Which addresses and headers a request may use, and which hosts a
//! manifest's egress reaches.

use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};

use ipnet::{IpNet, Ipv4Net, Ipv6Net};

/// What is asked of `judge` besides the address.
#[derive(Debug, Clone, Copy)]
pub struct Reach<'a> {
    /// The networks this home's own services answer on.
    pub own: &'a [IpNet],
    /// Whether the operator listed the request's host as a private one. A
    /// person's answer never sets this.
    pub private_host: bool,
}

/// What `judge` says of one address.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Verdict {
    Public,
    /// A private address of a host the operator listed.
    Private,
    Refused(Blocked),
}

/// Why an address is never dialed.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Blocked {
    Unspecified,
    Loopback,
    LinkLocal,
    Multicast,
    Broadcast,
    Documentation,
    /// A cloud's metadata service.
    Metadata,
    /// Reserved, and routed nowhere.
    Reserved,
    /// One of this home's own networks.
    Own,
    /// A private address of a host the operator did not list.
    Private,
}

const fn v4(a: u8, b: u8, c: u8, d: u8, prefix: u8) -> Ipv4Net {
    Ipv4Net::new_assert(Ipv4Addr::new(a, b, c, d), prefix)
}

const fn v6(head: [u16; 3], prefix: u8) -> Ipv6Net {
    Ipv6Net::new_assert(
        Ipv6Addr::new(head[0], head[1], head[2], 0, 0, 0, 0, 0),
        prefix,
    )
}

/// The metadata addresses, each inside a range that would name another
/// reason.
const METADATA_V4: [Ipv4Addr; 3] = [
    Ipv4Addr::new(169, 254, 169, 254),
    Ipv4Addr::new(169, 254, 170, 2),
    Ipv4Addr::new(100, 100, 100, 200),
];
const METADATA_V6: Ipv6Addr = Ipv6Addr::new(0xfd00, 0x0ec2, 0, 0, 0, 0, 0, 0x0254);

const BLOCKED_V4: [(Ipv4Net, Blocked); 12] = [
    (v4(0, 0, 0, 0, 8), Blocked::Unspecified),
    (v4(127, 0, 0, 0, 8), Blocked::Loopback),
    (v4(169, 254, 0, 0, 16), Blocked::LinkLocal),
    (v4(255, 255, 255, 255, 32), Blocked::Broadcast),
    (v4(224, 0, 0, 0, 4), Blocked::Multicast),
    (v4(192, 0, 2, 0, 24), Blocked::Documentation),
    (v4(198, 51, 100, 0, 24), Blocked::Documentation),
    (v4(203, 0, 113, 0, 24), Blocked::Documentation),
    (v4(192, 0, 0, 0, 24), Blocked::Reserved),
    (v4(192, 88, 99, 0, 24), Blocked::Reserved),
    (v4(198, 18, 0, 0, 15), Blocked::Reserved),
    (v4(240, 0, 0, 0, 4), Blocked::Reserved),
];

const PRIVATE_V4: [Ipv4Net; 4] = [
    v4(10, 0, 0, 0, 8),
    v4(172, 16, 0, 0, 12),
    v4(192, 168, 0, 0, 16),
    v4(100, 64, 0, 0, 10),
];

const BLOCKED_V6: [(Ipv6Net, Blocked); 6] = [
    (v6([0xfe80, 0, 0], 10), Blocked::LinkLocal),
    (v6([0xfec0, 0, 0], 10), Blocked::Reserved),
    (v6([0xff00, 0, 0], 8), Blocked::Multicast),
    (v6([0x2001, 0x0db8, 0], 32), Blocked::Documentation),
    (v6([0x3fff, 0, 0], 20), Blocked::Documentation),
    (v6([0x0100, 0, 0], 64), Blocked::Reserved),
];

const PRIVATE_V6: Ipv6Net = v6([0xfc00, 0, 0], 7);

/// The one classification of an address, asked before one is pinned and
/// again before it is dialed. The first rule that matches decides:
///
/// 1. An IPv4 address carried in an IPv6 one is judged by itself.
/// 2. What is never dialed is refused, whatever anyone allowed.
/// 3. A private address passes only for a host the operator listed.
/// 4. Every other address is public.
pub fn judge(address: IpAddr, reach: Reach<'_>) -> Verdict {
    let address = unwrapped(address);
    if let Some(blocked) = blocked(address, reach.own) {
        return Verdict::Refused(blocked);
    }
    let private = match address {
        IpAddr::V4(v4) => PRIVATE_V4.iter().any(|net| net.contains(&v4)),
        IpAddr::V6(v6) => PRIVATE_V6.contains(&v6),
    };
    match (private, reach.private_host) {
        (false, _) => Verdict::Public,
        (true, true) => Verdict::Private,
        (true, false) => Verdict::Refused(Blocked::Private),
    }
}

fn blocked(address: IpAddr, own: &[IpNet]) -> Option<Blocked> {
    let metadata = match address {
        IpAddr::V4(v4) => METADATA_V4.contains(&v4),
        IpAddr::V6(v6) => v6 == METADATA_V6,
    };
    if metadata {
        return Some(Blocked::Metadata);
    }
    let listed = match address {
        IpAddr::V4(v4) => BLOCKED_V4
            .iter()
            .find(|(net, _)| net.contains(&v4))
            .map(|(_, why)| *why),
        IpAddr::V6(v6) if v6.is_unspecified() => Some(Blocked::Unspecified),
        IpAddr::V6(v6) if v6.is_loopback() => Some(Blocked::Loopback),
        IpAddr::V6(v6) => BLOCKED_V6
            .iter()
            .find(|(net, _)| net.contains(&v6))
            .map(|(_, why)| *why),
    };
    listed.or_else(|| {
        own.iter()
            .any(|net| net.contains(&address))
            .then_some(Blocked::Own)
    })
}

/// The IPv4 address an IPv4-mapped, NAT64 or 6to4 address carries, or the
/// address itself.
fn unwrapped(address: IpAddr) -> IpAddr {
    let IpAddr::V6(v6) = address else {
        return address;
    };
    let segments = v6.segments();
    let embedded = |high: u16, low: u16| {
        let ([a, b], [c, d]) = (high.to_be_bytes(), low.to_be_bytes());
        IpAddr::V4(Ipv4Addr::new(a, b, c, d))
    };
    match segments {
        [0, 0, 0, 0, 0, 0xffff, high, low] | [0x64, 0xff9b, 0, 0, 0, 0, high, low] => {
            embedded(high, low)
        }
        [0x2002, high, low, ..] => embedded(high, low),
        // 64:ff9b:1::/48, a network's own NAT64 prefix.
        [0x64, 0xff9b, 1, _, _, _, high, low] => embedded(high, low),
        _ => address,
    }
}

/// Headers that route or frame a request: only the client making it sets
/// them.
pub const FRAMING_HEADERS: [&str; 10] = [
    "host",
    "content-length",
    "transfer-encoding",
    "connection",
    "keep-alive",
    "te",
    "trailer",
    "upgrade",
    "proxy-connection",
    "expect",
];

/// Headers that override a request's method or target, or claim where it
/// came from.
pub const OVERRIDE_HEADERS: [&str; 16] = [
    "x-http-method-override",
    "x-http-method",
    "x-method-override",
    "x-original-url",
    "x-rewrite-url",
    "x-original-host",
    "x-host",
    "x-forwarded-host",
    "x-forwarded-proto",
    "x-forwarded-port",
    "x-forwarded-prefix",
    "x-forwarded-server",
    "forwarded",
    "via",
    "x-real-ip",
    "true-client-ip",
];

/// A name beginning with one of these overrides too.
pub const OVERRIDE_PREFIXES: [&str; 1] = ["x-forwarded-"];

/// Headers that carry a credential.
pub const CREDENTIAL_HEADERS: [&str; 7] = [
    "authorization",
    "cookie",
    "proxy-authorization",
    "x-api-key",
    "x-auth-token",
    "x-access-token",
    "x-csrf-token",
];

/// A name ending in one of these carries a credential too.
const CREDENTIAL_SUFFIXES: [&str; 3] = ["-key", "-token", "-secret"];

/// Whether a caller may never set this header, in any case.
pub fn is_framing_or_override(name: &str) -> bool {
    let name = name.to_ascii_lowercase();
    FRAMING_HEADERS.contains(&name.as_str())
        || OVERRIDE_HEADERS.contains(&name.as_str())
        || OVERRIDE_PREFIXES
            .iter()
            .any(|prefix| name.starts_with(prefix))
}

/// Whether this header carries a credential, in any case.
pub fn is_credential(name: &str) -> bool {
    let name = name.to_ascii_lowercase();
    CREDENTIAL_HEADERS.contains(&name.as_str())
        || CREDENTIAL_SUFFIXES
            .iter()
            .any(|suffix| name.ends_with(suffix))
}

/// Whether a manifest's egress `patterns` reach `host`: `*` is any host,
/// `*.name` a name below `name`, and anything else that name itself, all
/// without case and with one trailing dot dropped on either side.
pub fn domain_allowed(host: &str, patterns: &[String]) -> bool {
    let host = folded(host);
    !host.is_empty()
        && patterns.iter().any(|pattern| {
            if pattern == "*" {
                return true;
            }
            let pattern = folded(pattern);
            match pattern.strip_prefix("*.") {
                Some(base) => {
                    !base.is_empty()
                        && host
                            .strip_suffix(base)
                            .is_some_and(|head| head.ends_with('.'))
                }
                None => pattern == host,
            }
        })
}

/// One letter at a time: a name's last sigma is folded as its others are.
fn folded(name: &str) -> String {
    let name = name.strip_suffix('.').unwrap_or(name);
    name.chars().flat_map(char::to_lowercase).collect()
}

/// Whether a manifest's egress `methods`, in any case, hold `method`.
pub fn method_allowed(method: &str, methods: &[String]) -> bool {
    methods.iter().any(|allowed| {
        allowed
            .chars()
            .flat_map(char::to_uppercase)
            .eq(method.chars())
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testkit::vectors;

    fn judged(address: &str, private_host: bool) -> Verdict {
        let own = [
            "172.16.231.0/24".parse().unwrap(),
            "2600:1::/64".parse().unwrap(),
        ];
        judge(
            address.parse().unwrap(),
            Reach {
                own: &own,
                private_host,
            },
        )
    }

    #[test]
    fn an_address_is_judged_by_what_it_is() {
        let public = [
            "1.1.1.1",
            "8.8.8.8",
            "172.15.255.255",
            "2606:4700::1111",
            "192.0.1.1",
        ];
        for address in public {
            assert_eq!(judged(address, false), Verdict::Public, "{address}");
        }
        let refused = [
            ("0.0.0.0", Blocked::Unspecified),
            ("0.1.2.3", Blocked::Unspecified),
            ("::", Blocked::Unspecified),
            ("127.0.0.1", Blocked::Loopback),
            ("127.255.0.1", Blocked::Loopback),
            ("::1", Blocked::Loopback),
            ("169.254.1.1", Blocked::LinkLocal),
            ("fe80::1", Blocked::LinkLocal),
            ("169.254.169.254", Blocked::Metadata),
            ("fd00:ec2::254", Blocked::Metadata),
            ("224.0.0.1", Blocked::Multicast),
            ("ff02::1", Blocked::Multicast),
            ("255.255.255.255", Blocked::Broadcast),
            ("240.0.0.1", Blocked::Reserved),
            ("198.18.0.1", Blocked::Reserved),
            ("203.0.113.10", Blocked::Documentation),
            ("2001:db8::1", Blocked::Documentation),
            ("172.16.231.2", Blocked::Own),
            ("2600:1::7", Blocked::Own),
        ];
        for (address, why) in refused {
            // The operator's list opens none of these.
            for private_host in [false, true] {
                assert_eq!(
                    judged(address, private_host),
                    Verdict::Refused(why),
                    "{address}"
                );
            }
        }
    }

    #[test]
    fn a_private_address_needs_its_host_listed() {
        for address in [
            "10.0.0.1",
            "172.31.0.1",
            "192.168.1.1",
            "100.64.0.1",
            "fc00::1",
            "fd12::1",
        ] {
            assert_eq!(
                judged(address, false),
                Verdict::Refused(Blocked::Private),
                "{address}"
            );
            assert_eq!(judged(address, true), Verdict::Private, "{address}");
        }
    }

    #[test]
    fn every_spelling_of_an_ipv4_address_is_judged_alike() {
        for (a, b, c, d) in [
            (127, 0, 0, 1),
            (10, 0, 0, 1),
            (169, 254, 169, 254),
            (8, 8, 8, 8),
        ] {
            let plain = judged(&format!("{a}.{b}.{c}.{d}"), false);
            let (high, low) = (u16::from_be_bytes([a, b]), u16::from_be_bytes([c, d]));
            for spelled in [
                format!("::ffff:{high:x}:{low:x}"),
                format!("64:ff9b::{high:x}:{low:x}"),
                format!("64:ff9b:1::{high:x}:{low:x}"),
                format!("2002:{high:x}:{low:x}::1"),
            ] {
                assert_eq!(judged(&spelled, false), plain, "{spelled}");
            }
        }
    }

    #[test]
    fn host_api_header_rosters() {
        let vectors = vectors("host_api");
        assert_eq!(vectors.texts("framing_headers"), FRAMING_HEADERS);
        assert_eq!(vectors.texts("override_headers"), OVERRIDE_HEADERS);
        assert_eq!(vectors.texts("override_prefixes"), OVERRIDE_PREFIXES);
        assert_eq!(vectors.texts("credential_headers"), CREDENTIAL_HEADERS);
        for case in vectors.cases("header_rules") {
            let name = case["name"].as_str().unwrap();
            assert_eq!(is_credential(name), case["credential"] == true, "{name}");
            assert_eq!(
                is_framing_or_override(name),
                case["framing_or_override"] == true,
                "{name}"
            );
        }
    }

    #[test]
    fn host_api_domain_cases() {
        for case in vectors("host_api").cases("domain_cases") {
            let patterns: Vec<String> = serde_json::from_value(case["patterns"].clone()).unwrap();
            let allowed = domain_allowed(case["host"].as_str().unwrap(), &patterns);
            assert_eq!(allowed, case["allowed"] == true, "{}", case["why"]);
        }
    }
}
