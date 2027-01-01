// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What the app is called by a system, as its package has it.

import conf from "../../apps/prism/shell/tauri.conf.json" with { type: "json" };

export const { identifier: APP } = conf;
