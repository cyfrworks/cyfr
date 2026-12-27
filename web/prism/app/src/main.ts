// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The application's page: its port, and once it is there, the workspace.

import { workspace } from "./workspace.ts";

// The port is the first the kernel's page sends, and no other.
addEventListener("message", function take(event) {
  const [port] = event.ports;
  if (event.source !== parent || event.data?.cyfr !== "port" || !port) return;
  removeEventListener("message", take);
  workspace(port);
});
