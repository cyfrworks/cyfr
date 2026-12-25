// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The search of `scan.mjs` over memory that is made up, so that the proof
// can hold its own judgement to it. The input is `scan.mjs`'s. It writes
// what each of these came to:
//
//   short   a page of which 32 bytes are read and then no more
//   failing a page whose second half fails to be read
//   pieces  a page read 32 bytes at a time, each thing sought in it
//   guarded two pages, the first a guard and each thing sought in the second

import { readFileSync } from "node:fs";
import { scan, wantedOf } from "./scan.mjs";

const wanted = wantedOf(readFileSync(0, "utf8"));
const START = 0x7000n;

/** A mapping of `page`, whose first `readable` bytes come `most` at a time. */
const over = (page, most, readable, beyond, isGuard) => {
  const read = (into, length, at) => {
    const from = Number(at - START);
    if (from >= readable || isGuard?.(at)) return beyond();
    return page.copy(into, 0, from, Math.min(from + length, from + most, readable));
  };
  return scan([{ start: START, end: START + BigInt(page.length), name: "made up" }], read, wanted, isGuard);
};

const nothing = () => 0;
const fails = () => {
  throw Object.assign(new Error("made up"), { code: "EIO" });
};
const empty = Buffer.alloc(4096);
const holding = Buffer.concat(Object.values(wanted).flatMap((bytes) => [Buffer.alloc(7), bytes]));
process.stdout.write(
  `${JSON.stringify({
    short: over(empty, 32, 32, nothing),
    failing: over(empty, 4096, 2048, fails),
    pieces: over(holding, 32, holding.length, nothing),
    guarded: over(Buffer.concat([empty, holding]), 4096, 4096 + holding.length, fails, (at) => at === START),
  })}\n`,
);
