// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Planted beside `io.rs`: what Prima does use of the same modules, which
//! its rules refuse none of. An address, a length of time and a path are
//! values, and reading one from text touches nothing.

use std::collections::{BTreeMap, BTreeSet};
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::path::{Path, PathBuf};
use std::time::Duration;

pub fn values(text: &str) -> Option<(SocketAddr, PathBuf, Duration)> {
    let address: IpAddr = text.parse().ok()?;
    let known: BTreeSet<IpAddr> = [IpAddr::V4(Ipv4Addr::LOCALHOST)].into();
    let ports: BTreeMap<IpAddr, u16> = known.iter().map(|address| (*address, 443)).collect();
    let port = ports.get(&address).copied()?;
    let folder = Path::new("tests").join(format!("{address}"));
    Some((SocketAddr::new(address, port), folder, Duration::from_millis(1)))
}
