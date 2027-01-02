// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Which addresses and headers a request may use, and which hosts a
//! manifest's egress reaches.

use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};

use ipnet::{IpNet, Ipv4Net, Ipv6Net};

use crate::link::is_private_host;

/// Whether `host`, as an address has it in lower case and without its port, is
/// the computer itself, which nobody reaches from elsewhere (RFC 6761). The
/// name a home has by its link is written as one of these and is none: whoever
/// comes by it comes from anywhere, and whoever goes there finds another than
/// that home.
pub fn is_this_computer(host: &str) -> bool {
    let address = host.trim_start_matches('[').trim_end_matches(']');
    let is_loopback = address.parse().is_ok_and(|at: IpAddr| at.is_loopback());
    let is_named = host == "localhost" || host.ends_with(".localhost") && !is_private_host(host);
    is_loopback || is_named
}

/// Where the host of an address leads that somebody else named.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Leads {
    /// To wherever the name leads. What holds there is the name's certificate:
    /// many have a name lead into their own house.
    Name,
    Abroad,
    /// Into a network that not everybody reaches.
    Private,
    /// To the computer that goes there itself, or to where no address may: a
    /// cloud's own machine, what its cable alone leads to, a home that only its
    /// link leads to, or an address in another spelling than its one.
    Nowhere,
}

/// Where `host` leads, as an address has it in lower case and without its port.
/// One whose last part begins with a digit is an address, or is none at all: a
/// browser and the system read `127.1`, `0x7f000001` and `2130706433` as one.
pub fn leads(host: &str) -> Leads {
    let last = host.rsplit('.').next().unwrap_or_default();
    if is_this_computer(host) || is_private_host(host) {
        return Leads::Nowhere;
    }
    if last.starts_with(|c: char| c.is_ascii_lowercase()) {
        return Leads::Name;
    }
    let reach = Reach {
        own: &[],
        private_host: true,
    };
    match host.parse().map(|at: Ipv4Addr| judge(at.into(), reach)) {
        Ok(Verdict::Public) => Leads::Abroad,
        Ok(Verdict::Private) => Leads::Private,
        Ok(Verdict::Refused(_)) | Err(_) => Leads::Nowhere,
    }
}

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
    /// Reserved, or given out by nobody: routed nowhere, or where only the
    /// network it is met on can say.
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

/// The metadata addresses, whatever a range around one would say of it.
/// Whatever Locus's guard refuses is refused here too
/// (`contracts/vectors/egress_blocks.json`).
const METADATA_V4: [Ipv4Addr; 5] = [
    Ipv4Addr::new(169, 254, 169, 254),
    Ipv4Addr::new(169, 254, 170, 2),
    Ipv4Addr::new(100, 100, 100, 200),
    Ipv4Addr::new(192, 0, 0, 192),
    // Azure's platform address, which serves its VM agent.
    Ipv4Addr::new(168, 63, 129, 16),
];
const METADATA_V6: [Ipv6Addr; 2] = [
    Ipv6Addr::new(0xfd00, 0x0ec2, 0, 0, 0, 0, 0, 0x0254),
    Ipv6Addr::new(0xfd20, 0x00ce, 0, 0, 0, 0, 0, 0x0254),
];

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

/// Where every global unicast address is. What is outside it is refused but
/// for the private range: routed nowhere, a network's own to translate or
/// given out by nobody yet.
const GLOBAL_V6: Ipv6Net = v6([0x2000, 0, 0], 3);

/// The whole of IANA's special-purpose registry that `GLOBAL_V6` does not
/// settle, but 6to4's, which `unwrapped` reads.
const BLOCKED_V6: [(Ipv6Net, Blocked); 5] = [
    (v6([0xfe80, 0, 0], 10), Blocked::LinkLocal),
    (v6([0xff00, 0, 0], 8), Blocked::Multicast),
    (v6([0x2001, 0x0db8, 0], 32), Blocked::Documentation),
    (v6([0x3fff, 0, 0], 20), Blocked::Documentation),
    // The IETF's own assignments: Teredo, benchmarking and ORCHID among
    // them.
    (v6([0x2001, 0, 0], 23), Blocked::Reserved),
];

/// The assignments inside 2001::/23 that are reached from anywhere.
const REACHED_V6: [Ipv6Net; 7] = [
    // The anycast addresses of port control, TURN and service registration.
    Ipv6Net::new_assert(Ipv6Addr::new(0x2001, 1, 0, 0, 0, 0, 0, 1), 128),
    Ipv6Net::new_assert(Ipv6Addr::new(0x2001, 1, 0, 0, 0, 0, 0, 2), 128),
    Ipv6Net::new_assert(Ipv6Addr::new(0x2001, 1, 0, 0, 0, 0, 0, 3), 128),
    // AMT, AS112, ORCHIDv2 and drones' remote ids.
    v6([0x2001, 3, 0], 32),
    v6([0x2001, 4, 0x0112], 48),
    v6([0x2001, 0x20, 0], 28),
    v6([0x2001, 0x30, 0], 28),
];

const PRIVATE_V6: Ipv6Net = v6([0xfc00, 0, 0], 7);

/// The one classification of an address, asked before one is pinned and
/// again before it is dialed. An address is judged by every one it carries
/// (`carried`), and the first rule that any of them matches decides:
///
/// 1. A cloud's metadata service is refused.
/// 2. What is on one of this home's own networks is refused, by the address
///    as it is written or by one it carries.
/// 3. What is never dialed is refused, whatever anyone allowed.
/// 4. A private address passes only for a host the operator listed.
/// 5. Every other address is public.
pub fn judge(address: IpAddr, reach: Reach<'_>) -> Verdict {
    let carried = carried(address);
    if carried.iter().any(is_metadata) {
        return Verdict::Refused(Blocked::Metadata);
    }
    let is_own = |net: &IpNet| net.contains(&address) || carried.iter().any(|at| net.contains(at));
    if reach.own.iter().any(is_own) {
        return Verdict::Refused(Blocked::Own);
    }
    let mut others = carried.iter().filter(|at| !is_private(at));
    if let Some(why) = others.find_map(|at| blocked(*at)) {
        return Verdict::Refused(why);
    }
    match (carried.iter().any(is_private), reach.private_host) {
        (false, _) => Verdict::Public,
        (true, true) => Verdict::Private,
        (true, false) => Verdict::Refused(Blocked::Private),
    }
}

/// Whether what is sent to `address` goes to a private network and to no other:
/// it is private itself, and so is every address it carries. `judge` calls an
/// address private for a private one anywhere in it, which is reason to ask the
/// operator and says nothing of where its packets are routed: by its own
/// prefix. An IPv4-mapped address is its IPv4 address on every wire.
pub fn stays_private(address: IpAddr) -> bool {
    let itself = match address {
        IpAddr::V6(v6) => v6.to_ipv4_mapped().map_or(address, IpAddr::V4),
        IpAddr::V4(_) => address,
    };
    is_private(&itself) && carried(address).iter().all(is_private)
}

fn is_metadata(address: &IpAddr) -> bool {
    match address {
        IpAddr::V4(v4) => METADATA_V4.contains(v4),
        IpAddr::V6(v6) => METADATA_V6.contains(v6),
    }
}

fn is_private(address: &IpAddr) -> bool {
    match address {
        IpAddr::V4(v4) => PRIVATE_V4.iter().any(|net| net.contains(v4)),
        IpAddr::V6(v6) => PRIVATE_V6.contains(v6),
    }
}

/// Why an address that is not private is never dialed, if it is not.
fn blocked(address: IpAddr) -> Option<Blocked> {
    match address {
        IpAddr::V4(v4) => BLOCKED_V4
            .iter()
            .find(|(net, _)| net.contains(&v4))
            .map(|(_, why)| *why),
        IpAddr::V6(v6) if v6.is_unspecified() => Some(Blocked::Unspecified),
        IpAddr::V6(v6) if v6.is_loopback() => Some(Blocked::Loopback),
        IpAddr::V6(v6) if REACHED_V6.iter().any(|net| net.contains(&v6)) => None,
        IpAddr::V6(v6) => BLOCKED_V6
            .iter()
            .find(|(net, _)| net.contains(&v6))
            .map(|(_, why)| *why)
            .or_else(|| (!GLOBAL_V6.contains(&v6)).then_some(Blocked::Reserved)),
    }
}

/// The addresses `address` is judged by. The first is the IPv4 address an
/// IPv4-mapped, NAT64 or 6to4 address carries, in whose place it is judged, or
/// the address itself. The second is the one an ISATAP interface identifier
/// carries (RFC 5214), under any prefix, which has a judgment of its own, or
/// the first again.
///
/// Where a network's own NAT64 prefix (64:ff9b:1::/48) puts the IPv4
/// address is that network's to say (RFC 6052 §2.2), so none is read from
/// it.
fn carried(address: IpAddr) -> [IpAddr; 2] {
    let IpAddr::V6(v6) = address else {
        return [address; 2];
    };
    let embedded = |high: u16, low: u16| {
        let ([a, b], [c, d]) = (high.to_be_bytes(), low.to_be_bytes());
        IpAddr::V4(Ipv4Addr::new(a, b, c, d))
    };
    let segments = v6.segments();
    let stands_for = match segments {
        [0, 0, 0, 0, 0, 0xffff, high, low]
        | [0x64, 0xff9b, 0, 0, 0, 0, high, low]
        | [0x2002, high, low, ..] => embedded(high, low),
        _ => address,
    };
    match segments {
        [_, _, _, _, 0 | 0x0200, 0x5efe, high, low] => [stands_for, embedded(high, low)],
        _ => [stands_for; 2],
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

/// Headers that ask for a part of an answer. A credential is masked in one
/// that comes whole: of one that is echoed in two, neither half is found.
const PART_HEADERS: [&str; 3] = ["range", "if-range", "request-range"];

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

/// Whether this header asks for a part of an answer, in any case.
pub fn asks_for_a_part(name: &str) -> bool {
    PART_HEADERS
        .iter()
        .any(|part| name.eq_ignore_ascii_case(part))
}

/// Whether an answer of `status` with these `headers` is a part, asked for
/// or not.
pub fn is_a_part<'a>(status: u16, mut headers: impl Iterator<Item = &'a str>) -> bool {
    status == 206 || headers.any(|name| name.eq_ignore_ascii_case("content-range"))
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

/// Whether a manifest's egress `methods` hold `method`, the case of ASCII
/// letters aside and of no other: the Locus's relay decides it so too.
pub fn method_allowed(method: &str, methods: &[String]) -> bool {
    methods
        .iter()
        .any(|allowed| allowed.eq_ignore_ascii_case(method))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testkit::{own_vectors, text, vectors};

    fn judged(address: &str, private_host: bool) -> Verdict {
        let own = [
            "172.16.231.0/24".parse().unwrap(),
            "2600:1::/64".parse().unwrap(),
            "2002:909:909::/48".parse().unwrap(),
            "64:ff9b:1:7::/64".parse().unwrap(),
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
    fn a_host_that_somebody_named_leads_where_it_says() {
        for (hosts, where_to) in [
            (
                &["alice.example", "cyfr.tail1a2b3c.ts.net", "a", "x1", "1.x"][..],
                Leads::Name,
            ),
            (&["1.1.1.1", "8.8.8.8"], Leads::Abroad),
            (
                &["10.0.0.1", "172.16.0.1", "192.168.1.1", "100.64.0.1"],
                Leads::Private,
            ),
            (
                &[
                    "localhost",
                    "alice.localhost",
                    "127.0.0.1",
                    "127.1",
                    "2130706433",
                    "0x7f000001",
                    "0177.0.0.1",
                    "0.0.0.0",
                    "0.1.2.3",
                    "169.254.169.254",
                    "168.63.129.16",
                    "100.100.100.200",
                    "224.0.0.1",
                    "255.255.255.255",
                    "1.1.1",
                    "1.1.1.1.1",
                    "alice.1",
                    "",
                ],
                Leads::Nowhere,
            ),
        ] {
            for host in hosts {
                assert_eq!(leads(host), where_to, "{host}");
            }
        }
        // It is a name, and its home's: a link leads there and no address.
        let links = vectors("link");
        for case in links.cases("names") {
            let host = format!("{}.localhost", text(&case["name"]));
            assert_eq!(leads(&host), Leads::Nowhere);
        }
    }

    #[test]
    fn a_homes_name_by_its_link_is_no_name_of_this_computer() {
        for here in [
            "localhost",
            "alice.localhost",
            "h-one.localhost",
            "127.0.0.1",
            "127.8.0.1",
            "[::1]",
        ] {
            assert!(is_this_computer(here), "{here}");
        }
        let links = vectors("link");
        let linked = links.cases("names").iter();
        let linked = linked.map(|case| format!("{}.localhost", text(&case["name"])));
        let others = [
            "alice.example",
            "localhost.example",
            "10.0.0.1",
            "0.0.0.0",
            "[2001:db8::1]",
            "",
        ];
        for other in linked.chain(others.map(str::to_owned)) {
            assert!(!is_this_computer(&other), "{other}");
        }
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
            ("192.0.0.192", Blocked::Metadata),
            ("168.63.129.16", Blocked::Metadata),
            ("fd00:ec2::254", Blocked::Metadata),
            ("fd20:ce::254", Blocked::Metadata),
            ("224.0.0.1", Blocked::Multicast),
            ("ff02::1", Blocked::Multicast),
            ("255.255.255.255", Blocked::Broadcast),
            ("240.0.0.1", Blocked::Reserved),
            ("198.18.0.1", Blocked::Reserved),
            ("203.0.113.10", Blocked::Documentation),
            ("2001:db8::1", Blocked::Documentation),
            ("172.16.231.2", Blocked::Own),
            ("2600:1::7", Blocked::Own),
            // As it is written, and by the address it carries.
            ("2002:909:909::7", Blocked::Own),
            ("::ffff:172.16.231.2", Blocked::Own),
            ("2606:4700::5efe:172.16.231.2", Blocked::Own),
            // An own network says more of an address than its range does.
            ("64:ff9b:1:7::1", Blocked::Own),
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

    /// Every block of IANA's IPv6 special-purpose address registry, by its
    /// first address and its last, and what lies outside global unicast.
    #[test]
    fn no_special_purpose_ipv6_address_is_public_but_those_reached_from_anywhere() {
        use Blocked::{Documentation, LinkLocal, Loopback, Multicast, Reserved, Unspecified};
        let refused = [
            ("::", "::", Unspecified),
            ("::1", "::1", Loopback),
            // IPv4-compatible.
            ("::2", "::ffff:ffff", Reserved),
            // IPv4-translated.
            ("::ffff:0:0:0", "::ffff:0:ffff:ffff", Reserved),
            // A network's own NAT64 prefix, wherever it holds an address.
            (
                "64:ff9b:1::",
                "64:ff9b:1:ffff:ffff:ffff:ffff:ffff",
                Reserved,
            ),
            ("64:ff9b:1::808:808", "64:ff9b:1:808:8:800::", Reserved),
            // Discard-only, and the dummy prefix after it.
            ("100::", "100::ffff:ffff:ffff:ffff", Reserved),
            ("100:0:0:1::", "100:0:0:1:ffff:ffff:ffff:ffff", Reserved),
            // Teredo.
            ("2001::", "2001:0:ffff:ffff:ffff:ffff:ffff:ffff", Reserved),
            ("2001:1::", "2001:1::", Reserved),
            (
                "2001:1::4",
                "2001:1:ffff:ffff:ffff:ffff:ffff:ffff",
                Reserved,
            ),
            // Benchmarking.
            ("2001:2::", "2001:2:0:ffff:ffff:ffff:ffff:ffff", Reserved),
            ("2001:4::", "2001:4:111:ffff:ffff:ffff:ffff:ffff", Reserved),
            // ORCHID.
            (
                "2001:10::",
                "2001:1f:ffff:ffff:ffff:ffff:ffff:ffff",
                Reserved,
            ),
            (
                "2001:40::",
                "2001:1ff:ffff:ffff:ffff:ffff:ffff:ffff",
                Reserved,
            ),
            (
                "2001:db8::",
                "2001:db8:ffff:ffff:ffff:ffff:ffff:ffff",
                Documentation,
            ),
            (
                "3fff::",
                "3fff:fff:ffff:ffff:ffff:ffff:ffff:ffff",
                Documentation,
            ),
            // Segment routing.
            (
                "5f00::",
                "5f00:ffff:ffff:ffff:ffff:ffff:ffff:ffff",
                Reserved,
            ),
            // Given out by nobody.
            ("200::", "1fff:ffff:ffff:ffff:ffff:ffff:ffff:ffff", Reserved),
            (
                "4000::",
                "fbff:ffff:ffff:ffff:ffff:ffff:ffff:ffff",
                Reserved,
            ),
            (
                "fe00::",
                "fe7f:ffff:ffff:ffff:ffff:ffff:ffff:ffff",
                Reserved,
            ),
            (
                "fe80::",
                "febf:ffff:ffff:ffff:ffff:ffff:ffff:ffff",
                LinkLocal,
            ),
            (
                "fec0::",
                "feff:ffff:ffff:ffff:ffff:ffff:ffff:ffff",
                Reserved,
            ),
            (
                "ff00::",
                "ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff",
                Multicast,
            ),
        ];
        for (first, last, why) in refused {
            for address in [first, last] {
                for private_host in [false, true] {
                    let judged = judged(address, private_host);
                    assert_eq!(judged, Verdict::Refused(why), "{address}");
                }
            }
        }
        let public = [
            ("2001:1::1", "2001:1::3"),
            ("2001:3::", "2001:3:ffff:ffff:ffff:ffff:ffff:ffff"),
            ("2001:4:112::", "2001:4:112:ffff:ffff:ffff:ffff:ffff"),
            ("2001:20::", "2001:3f:ffff:ffff:ffff:ffff:ffff:ffff"),
            // Beside the IETF's assignments, and between the two ranges for
            // documentation.
            ("2000::", "2000:ffff:ffff:ffff:ffff:ffff:ffff:ffff"),
            ("2001:200::", "2001:db7:ffff:ffff:ffff:ffff:ffff:ffff"),
            ("2001:db9::", "2001:ffff:ffff:ffff:ffff:ffff:ffff:ffff"),
            ("2620:4f:8000::", "2620:4f:8000:ffff:ffff:ffff:ffff:ffff"),
            ("2003::", "3ffe:ffff:ffff:ffff:ffff:ffff:ffff:ffff"),
            ("3fff:1000::", "3fff:ffff:ffff:ffff:ffff:ffff:ffff:ffff"),
        ];
        for (first, last) in public {
            for address in [first, last] {
                assert_eq!(judged(address, false), Verdict::Public, "{address}");
            }
        }
    }

    #[test]
    fn an_own_network_makes_no_address_public() {
        let everything = ["::/0".parse().unwrap(), "0.0.0.0/0".parse().unwrap()];
        let reach = Reach {
            own: &everything,
            private_host: true,
        };
        for (address, why) in [
            ("5f00::1", Blocked::Own),
            ("fd00::1", Blocked::Own),
            ("2606:4700::1111", Blocked::Own),
            ("fd00:ec2::254", Blocked::Metadata),
            ("::ffff:169.254.169.254", Blocked::Metadata),
        ] {
            let judged = judge(address.parse().unwrap(), reach);
            assert_eq!(judged, Verdict::Refused(why), "{address}");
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
                format!("2002:{high:x}:{low:x}::1"),
                format!("2606:4700::5efe:{high:x}:{low:x}"),
                format!("2606:4700::200:5efe:{high:x}:{low:x}"),
            ] {
                assert_eq!(judged(&spelled, false), plain, "{spelled}");
            }
        }
    }

    /// Why an address is refused, as `egress_blocks.json` names it, and none
    /// for one that is public. A private one is `private` for a host that is
    /// not listed, and passes for one that is.
    fn refused_as(address: IpAddr) -> Option<&'static str> {
        let judged = |private_host| {
            judge(
                address,
                Reach {
                    own: &[],
                    private_host,
                },
            )
        };
        let (unlisted, listed) = (judged(false), judged(true));
        if unlisted == Verdict::Refused(Blocked::Private) {
            assert_eq!(listed, Verdict::Private, "{address}");
            return Some("private");
        }
        assert_eq!(listed, unlisted, "{address}");
        match unlisted {
            Verdict::Public => None,
            Verdict::Refused(why) => Some(match why {
                Blocked::Unspecified => "unspecified",
                Blocked::Loopback => "loopback",
                Blocked::LinkLocal => "link_local",
                Blocked::Multicast => "multicast",
                Blocked::Broadcast => "broadcast",
                Blocked::Documentation => "documentation",
                Blocked::Metadata => "metadata",
                Blocked::Reserved => "reserved",
                Blocked::Own | Blocked::Private => panic!("{address}: {why:?}"),
            }),
            Verdict::Private => panic!("{address} passes unlisted"),
        }
    }

    /// `v4` as a carrier of `egress_blocks.json` has it: each of its bytes
    /// at its place in the address around it.
    fn carried_by(carrier: &serde_json::Value, v4: Ipv4Addr) -> IpAddr {
        let around: Ipv6Addr = text(&carrier["around"]).parse().unwrap();
        let mut bytes = around.octets();
        for (at, byte) in carrier["at"].as_array().unwrap().iter().zip(v4.octets()) {
            let place = usize::try_from(at.as_u64().unwrap()).unwrap();
            let inverted = carrier["inverted"] == true;
            bytes[place] = if inverted { !byte } else { byte };
        }
        IpAddr::V6(Ipv6Addr::from(bytes))
    }

    /// Locus's guard holds its own table to the same vector
    /// (`apps/locus/keeper/guard/egress_blocks_test.go`).
    #[test]
    fn what_is_refused_is_what_the_guards_vector_has() {
        let blocks = own_vectors("egress_blocks");
        blocks.assert_sections(&["addresses", "carriers"], &[]);
        let mut named = Vec::new();
        for case in blocks.cases("addresses") {
            let address: IpAddr = text(&case["address"]).parse().unwrap();
            let refused = case["refused"].as_str();
            assert_eq!(refused_as(address), refused, "{address}");
            // The guard refuses nothing that is dialed from here.
            assert!(refused.is_some() || case["guard"].is_null(), "{address}");
            named.push(address);
            let IpAddr::V4(v4) = address else { continue };
            for carrier in blocks.cases("carriers") {
                let carried = carried_by(carrier, v4);
                let judged = refused_as(carried);
                match text(&carrier["refused"]) {
                    "as_carried" => assert_eq!(judged, refused, "{carried} carries {address}"),
                    "always" => assert!(judged.is_some(), "{carried} carries {address}"),
                    other => panic!("a carrier is refused {other}"),
                }
            }
        }
        // A range that is added here is added there.
        let ranges = BLOCKED_V4.iter().map(|(net, _)| IpNet::V4(*net));
        let ranges = ranges.chain(BLOCKED_V6.iter().map(|(net, _)| IpNet::V6(*net)));
        let ranges = ranges.chain(PRIVATE_V4.map(IpNet::V4));
        let ranges = ranges.chain(REACHED_V6.map(IpNet::V6));
        for range in ranges.chain([IpNet::V6(PRIVATE_V6)]) {
            assert!(named.contains(&range.network()), "{range} has no case");
        }
        let metadata = METADATA_V4.map(IpAddr::V4);
        for address in metadata.into_iter().chain(METADATA_V6.map(IpAddr::V6)) {
            assert!(named.contains(&address), "{address} has no case");
        }
    }

    /// An ISATAP address is where its prefix leads and where the address it
    /// carries does: neither makes the other one public.
    #[test]
    fn an_isatap_address_is_judged_by_its_prefix_too() {
        for (address, why) in [
            ("fe80::5efe:808:808", Blocked::LinkLocal),
            ("fe80::5efe:a9fe:a9fe", Blocked::Metadata),
            ("2001:db8::5efe:808:808", Blocked::Documentation),
            ("2001:db8::5efe:a00:1", Blocked::Documentation),
            ("fd00::5efe:7f00:1", Blocked::Loopback),
            ("2002:808:808:0:200:5efe:a9fe:a9fe", Blocked::Metadata),
            ("2002:a9fe:a9fe:0:0:5efe:808:808", Blocked::Metadata),
        ] {
            for private_host in [false, true] {
                let judged = judged(address, private_host);
                assert_eq!(judged, Verdict::Refused(why), "{address}");
            }
        }
        for address in ["fd00::5efe:808:808", "2606:4700::5efe:a00:1"] {
            assert_eq!(judged(address, true), Verdict::Private, "{address}");
        }
    }

    /// A private address inside another says nothing of where that one leads.
    #[test]
    fn what_stays_private_is_private_itself_and_in_all_it_carries() {
        for (address, stays) in [
            ("10.0.0.7", true),
            ("100.64.0.7", true),
            ("::ffff:10.0.0.7", true),
            ("fd00::7", true),
            ("fd00::5efe:a00:7", true),
            ("93.184.216.34", false),
            ("::ffff:93.184.216.34", false),
            ("2606:4700::7", false),
            // Each is routed by its own prefix: over a public network, or to
            // whoever translates it.
            ("2606:4700::5efe:a00:7", false),
            ("2002:a00:7::1", false),
            ("64:ff9b::a00:7", false),
            ("2001:0:a00:7::1", false),
            ("fd00::5efe:808:808", false),
            ("127.0.0.1", false),
        ] {
            assert_eq!(stays_private(address.parse().unwrap()), stays, "{address}");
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
    fn a_part_is_known_by_what_asks_for_it_and_by_what_it_says() {
        for name in ["range", "Range", "IF-RANGE", "request-range"] {
            assert!(asks_for_a_part(name), "{name}");
        }
        for name in ["accept-ranges", "content-range", "x-range", ""] {
            assert!(!asks_for_a_part(name), "{name}");
        }
        let says = |status, name: &str| is_a_part(status, ["accept", name].into_iter());
        assert!(says(206, "etag") && says(200, "Content-Range") && says(416, "content-range"));
        assert!(!says(200, "accept-ranges") && !says(204, "etag"));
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
