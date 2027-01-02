// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Time that passes as a test has it pass, for what waits for a moment, is
// drawn no oftener than so, or says something once all is still. By the
// machine's own clock a test of it is as good as the machine is idle: on a busy
// one what is looked at after a while is not there yet.

import assert from "node:assert/strict";
import type { TestContext } from "node:test";

import { settle } from "./page.ts";

/** What waits for a moment of its own, and when that is. */
interface Waiting {
  at: number;
  run(): void;
}

/** More than anything here waits for, one after another: past it something waits anew for ever. */
const MOST = 100_000;

export interface Clock {
  /** So many milliseconds pass, with all that comes of each moment in them. */
  passes(ms: number): Promise<void>;
  /** As much time passes as it takes until nothing waits for any. */
  rests(): Promise<void>;
}

/** From here on, and until the test is over, `setTimeout` and `performance.now` go by the clock that this answers. */
export function clock(t: TestContext): Clock {
  let now = performance.now();
  let nth = 0;
  const waiting = new Map<number, Waiting>();
  t.mock.method(performance, "now", () => now);
  t.mock.method(globalThis, "setTimeout", (run: (...args: unknown[]) => void, ms = 0, ...args: unknown[]) => {
    waiting.set(++nth, { at: now + Math.max(ms, 1), run: () => run(...args) });
    return nth;
  });
  t.mock.method(globalThis, "clearTimeout", (one: number | undefined) => void (one !== undefined && waiting.delete(one)));
  /** What waits runs, the soonest first, as far as it comes by `to`. The page has its turn after each, and is drawn. */
  async function runs(to: number): Promise<void> {
    await settle();
    for (let many = 0; waiting.size > 0; many++) {
      assert.ok(many < MOST, "something waits anew for ever");
      const [one, { at, run }] = [...waiting].reduce((first, other) => (other[1].at < first[1].at ? other : first));
      if (at > to) return;
      waiting.delete(one);
      now = Math.max(now, at);
      run();
      await settle();
    }
  }
  return {
    async passes(ms) {
      const to = now + ms;
      await runs(to);
      now = to;
    },
    rests: () => runs(Infinity),
  };
}
