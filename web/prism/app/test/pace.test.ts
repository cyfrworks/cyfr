// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict";
import { test } from "node:test";

import { Pace, SLOW_MS, SPAN_MS, STILL_MS } from "../src/canvas/pace.ts";

/** A pace on a screen of `dpr` pixels for each of the page's, and what frames of it say. */
function paced(dpr: number) {
  (globalThis as { devicePixelRatio?: number }).devicePixelRatio = dpr;
  const pace = new Pace();
  let ms = 0;
  /** Frames that take as long as each of `took`, and whether what is drawn is to stand still by any of them. */
  const frames = (...took: number[]) => took.map((each) => pace.frame((ms += each))).some(Boolean);
  /** A span of frames that take `each` ms. */
  const span = (each: number) => frames(...Array<number>(Math.ceil(SPAN_MS / each)).fill(each));
  frames(1);
  return { pace, frames, span };
}
const over = () => delete (globalThis as { devicePixelRatio?: number }).devicePixelRatio;

test("what is slow is drawn with fewer pixels, and stands still only where it is slower than ten a second with the fewest", () => {
  for (const [dpr, full] of [[3, 2], [2, 2], [1.5, 1.5]] as const) {
    const { pace, frames, span } = paced(dpr);
    assert.deepEqual([pace.ratio, span(17), pace.ratio], [full, false, full], "a quick one is left as it is");
    assert.deepEqual([span(50), pace.ratio], [false, 1], `${dpr}`);
    assert.deepEqual([span(17), pace.ratio], [false, 1], "it is not drawn denser again, only to be slow again");
    assert.deepEqual([span(50), pace.ratio], [false, 1], "twenty a second can be turned");
    assert.deepEqual([span(STILL_MS), pace.ratio], [false, 1]);
    assert.deepEqual([span(STILL_MS + 1), pace.ratio], [true, 1]);
    pace.anew();
    assert.equal(pace.ratio, full, "tried again, nothing is held against it");
    frames(1);
    assert.deepEqual([span(300), pace.ratio], [false, 1], "fewer pixels first, however slow it is");
  }
  const { pace, span } = paced(1);
  assert.deepEqual([span(50), span(300), pace.ratio], [false, true, 1], "there is nothing fewer to draw");
  over();
});

test("a screen that shows thirty frames a second is quick enough, and one pause is no pace", () => {
  const { span, frames, pace } = paced(1);
  assert.ok(SLOW_MS > 1000 / 30);
  assert.equal(span(1000 / 30), false);
  // Something else took this computer for most of a second.
  assert.equal(frames(980, 17, 17), false);
  // The page was away for a minute, with quick frames before it or none: what follows is quick.
  assert.equal(frames(...Array<number>(20).fill(17), 60_000, ...Array<number>(45).fill(17)), false);
  pace.anew();
  assert.equal(frames(1, 60_000, ...Array<number>(80).fill(17)), false);
  // Nothing asked for the next frame at once: the time to it is nobody's.
  for (let nth = 0; nth < 40; nth++) {
    pace.pauses();
    assert.equal(frames(200), false);
  }
  over();
});

test("a computer that takes longer than a second for each frame is the slowest there is, and no page that was away", () => {
  for (const each of [999, 1000, 1500, 2900]) {
    const { pace, frames } = paced(2);
    // Two frames for fewer pixels, and two more to stand still.
    assert.deepEqual([frames(each), pace.ratio, frames(each), pace.ratio], [false, 2, false, 1], `${each} ms`);
    assert.deepEqual([frames(each), frames(each)], [false, true], `${each} ms`);
  }
  over();
});

test("a page that is hidden is given a frame now and then by some browsers, which is no pace", () => {
  const { pace, frames } = paced(2);
  const seen = globalThis as { document?: { visibilityState: string } };
  const { document } = seen;
  seen.document = { visibilityState: "hidden" };
  assert.deepEqual([frames(...Array<number>(9).fill(1000)), pace.ratio], [false, 2]);
  seen.document = { visibilityState: "visible" };
  // Neither is the time from the last of those to the first that is seen.
  assert.deepEqual([frames(1000, 17, 17), pace.ratio], [false, 2]);
  if (document) seen.document = document;
  else delete seen.document;
  over();
});

test("the frames after a turn are looked at for a moment, and no longer", () => {
  const { pace } = paced(1);
  assert.equal(pace.isTurned(1), false);
  pace.turns();
  pace.frame(100);
  assert.deepEqual([100, 299, 300].map((ms) => pace.isTurned(ms)), [true, true, false]);
  over();
});
