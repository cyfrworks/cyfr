// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Any address is judged, and an IPv4 address is judged alike however an
//! IPv6 one carries it. Any text is a header's name or a host, allowed or
//! not.
#![no_main]

use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};

use libfuzzer_sys::fuzz_target;
use prima::net::{self, Reach, Verdict};

fuzz_target!(|bytes: &[u8]| {
    if let Some((head, rest)) = bytes.split_first_chunk::<17>() {
        let reach = Reach {
            own: &[],
            private_host: head[16] & 1 == 1,
        };
        let v6 = Ipv6Addr::from(
            *head
                .first_chunk::<16>()
                .expect("seventeen bytes hold sixteen"),
        );
        let judged = net::judge(IpAddr::V6(v6), reach);
        assert!(reach.private_host || judged != Verdict::Private);

        let v4 = Ipv4Addr::new(head[0], head[1], head[2], head[3]);
        let plain = net::judge(IpAddr::V4(v4), reach);
        let [high, low] = [[head[0], head[1]], [head[2], head[3]]].map(u16::from_be_bytes);
        for carried in [
            v4.to_ipv6_mapped(),
            Ipv6Addr::new(0x64, 0xff9b, 0, 0, 0, 0, high, low),
            Ipv6Addr::new(0x2002, high, low, 0, 0, 0, 0, 1),
        ] {
            assert_eq!(net::judge(IpAddr::V6(carried), reach), plain);
        }
        if let Ok(text) = std::str::from_utf8(rest) {
            let _ = net::is_framing_or_override(text);
            let _ = net::is_credential(text);
            let _ = net::domain_allowed(text, &[text.to_owned(), format!("*.{text}")]);
            let _ = net::method_allowed(text, &[text.to_owned()]);
        }
    }
});
