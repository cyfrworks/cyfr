// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// How long the proof waits, and how near each wait came to the most that it is
// given. One that is given too little fails on a slow machine alone, and looks
// like a fault of whatever it waited for. So a proof that went well says too
// which of them came nearest.

import { until as comes } from "../../web/prism/test/browser.mjs";

const MOST = 15_000;
/** How long a hand looks for what it is told of (`hand.py`, `hand.swift`, `hand.cs`). */
export const HAND_MS = 20_000;
const taken = new Map();

/** Takes note of how long it takes `wait` to come to something, where `most` ms are given for `what`. */
export async function noted(what, most, wait) {
  const began = performance.now();
  const came = await wait;
  const part = (performance.now() - began) / most;
  if (part > (taken.get(what)?.part ?? 0)) taken.set(what, { part, most });
  return came;
}

/** What a hand is told, without what it is to type. */
export const byHand = ([does, ...rest]) => [does, ...(does === "writes" ? [] : rest.slice(0, 3))].join(" ");

/** `until` of `browser.mjs`, which is taken note of. */
export const until = (what, check, most = MOST) => noted(what, most, comes(what, check, most));

/** The three waits that came nearest to their most. */
export function nearest() {
  const all = [...taken].sort(([, one], [, other]) => other.part - one.part).slice(0, 3);
  return all.map(([what, { part, most }]) => `${((part * most) / 1000).toFixed(1)} s of ${most / 1000} for ${what}`).join("; ");
}
