// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import type { Transport } from "../src/bridge.ts";
import { Kernel } from "../src/kernel.ts";
import { reading } from "../src/reading.ts";
import { STOPPED } from "../src/stopped.ts";
import { type Page, page } from "./page.ts";

const wire = JSON.parse(readFileSync(new URL("../../../../contracts/vectors/sync_wire.json", import.meta.url), "utf8")) as { ends: string[]; revokes: string[] };

test("a stream that a home ends says why in a sentence, with what its person can do", () => {
  // One that fell behind is read again by itself, and nobody is told.
  const ends = [...new Set([...wire.ends, ...wire.revokes])].filter((reason) => reason !== "gap");
  assert.deepEqual(ends.filter((reason) => !(reason in STOPPED)), []);
  for (const [reason, says] of Object.entries(STOPPED)) {
    if (reason === "activation_changed") continue;
    page();
    let hear: (data: unknown) => void = () => {};
    const posts: { msg: { t: string; id: number } }[] = [];
    const bridge = { listen: (heard: typeof hear) => ((hear = heard), Promise.resolve()), post: (message: (typeof posts)[number]) => (posts.push(message), Promise.resolve()) };
    const kernel = new Kernel(bridge as unknown as Transport);
    hear({ t: "home", home: { state: "live", epoch: 1, activation: "a" } });
    const shown = reading(kernel, "this run", "run.events", { run: "exec_1" }, { item() {}, reread() {} }).element as unknown as Page;
    assert.equal(shown.textContent, "", reason);
    hear({ epoch: 1, msg: { t: "end", id: posts.find(({ msg }) => msg.t === "sub")?.msg.id, reason } });
    assert.equal(shown.textContent, `${says("this run")}Try again`, reason);
  }
});
