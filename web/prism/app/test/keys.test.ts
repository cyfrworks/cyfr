// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Which key is Tab (shared/src/keys.ts). What is done with it stands in the
// tests of whoever asks: the host's dialogs, the world, and the thread.

import assert from "node:assert/strict";
import { test } from "node:test";

import { isTab } from "../../shared/src/keys.ts";
import { BACK_ON_LINUX } from "../../test/pressed.ts";

test("Tab is known by its name, and by its place where an engine has no name for it, and no other key in that place is Tab", () => {
  for (const [pressed, is] of [
    [{ key: "Tab", code: "Tab" }, true],
    [BACK_ON_LINUX, true],
    // Whoever gave their keyboard another order.
    [{ key: "Tab", code: "CapsLock" }, true],
    [{ key: "Escape", code: "Tab" }, false],
    [{ key: "Unidentified", code: "" }, false],
    [{ key: "a", code: "KeyA" }, false],
  ] as const) assert.equal(isTab(pressed), is, JSON.stringify(pressed));
});
