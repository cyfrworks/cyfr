// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import { portTransport } from "./bridge.ts";
import { tauriTransport } from "./host/tauri.ts";
import { workspace } from "./workspace.ts";

if (window === parent) {
  const transport = tauriTransport();
  if (transport) workspace(transport);
} else {
  // The port is the first the kernel's page sends, and no other.
  addEventListener("message", function take(event) {
    const [port] = event.ports;
    if (event.source !== parent || event.data?.cyfr !== "port" || !port) return;
    removeEventListener("message", take);
    workspace(portTransport(port));
  });
}
