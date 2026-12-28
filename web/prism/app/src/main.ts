// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import { Channel, invoke, isTauri } from "@tauri-apps/api/core";

import { portTransport } from "./bridge.ts";
import { nativeTransport } from "./host/tauri.ts";
import { workspace } from "./workspace.ts";

if (window === parent && isTauri()) {
  workspace(nativeTransport({ Channel, invoke }));
} else if (window !== parent) {
  // The port is the first the kernel's page sends, and no other.
  addEventListener("message", function take(event) {
    const [port] = event.ports;
    if (event.source !== parent || event.data?.cyfr !== "port" || !port) return;
    removeEventListener("message", take);
    workspace(portTransport(port));
  });
}
