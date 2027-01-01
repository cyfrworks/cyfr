// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Which key is Tab (shared/src/keys.ts). What is done with it stands in the
// tests of whoever asks: the host's dialogs, the world, and the thread.

import assert from "node:assert/strict";
import { test } from "node:test";

import { isTab } from "../../shared/src/keys.ts";
import { BACK_ON_LINUX } from "../../test/pressed.ts";

test("Tab is known by its name, and by its number where an engine has no name for it, wherever it is on the keyboard", () => {
  for (const [pressed, is] of [
    [{ key: "Tab", code: "Tab", keyCode: 9 }, true],
    [BACK_ON_LINUX, true],
    // Whoever gave their keyboard another order, or turned a key of it off.
    [{ key: "Tab", code: "CapsLock", keyCode: 9 }, true],
    [{ ...BACK_ON_LINUX, code: "CapsLock" }, true],
    [{ key: "Escape", code: "Tab", keyCode: 27 }, false],
    [{ key: "Unidentified", code: "Tab", keyCode: 229 }, false],
    [{ key: "a", code: "KeyA", keyCode: 65 }, false],
  ] as [Parameters<typeof isTab>[0] & { code: string }, boolean][]) assert.equal(isTab(pressed), is, JSON.stringify(pressed));
});
