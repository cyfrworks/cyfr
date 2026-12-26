// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A tool server is disconnected by the call that says so, and by no other
//! its person was let in with.

use opus::ToolServers;
use opus::ops::ToolserverList;
use sanctum::Admitted;

fn disconnect(servers: &ToolServers<'_>, call: Admitted<ToolserverList>) {
    let _ = servers.delete(call);
}

fn main() {}
