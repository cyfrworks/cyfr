// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Where the parts of a model file are, worked out as its home works it out
// (`ModelFacts.low` and `high`): what a node does to all that is under it,
// and the corners of what is drawn, in the same order of the same sums, so
// that a file's corners come out the same on both sides.

import { unfit } from "./checked.ts";
import type { Vector } from "./types.ts";

export type Triple = readonly [number, number, number];

/** What a node does to a place under it: where one unit along each axis of its own goes, and where its middle is. */
export interface Placing {
  x: Triple;
  y: Triple;
  z: Triple;
  middle: Triple;
}

export const NOWHERE: Placing = { x: [1, 0, 0], y: [0, 1, 0], z: [0, 0, 1], middle: [0, 0, 0] };
/** The furthest anything is from the middle of a scene, in micrometres. */
const MAX_LENGTH = 10_000_000_000;
const WIDE = "It reaches further than a scene does.";

export const plus = ([a, b, c]: Triple, [x, y, z]: Triple): Triple => [a + x, b + y, c + z];
export const times = ([a, b, c]: Triple, by: number): Triple => [a * by, b * by, c * by];

/** What a matrix does, given a column after another. Its last row is always 0, 0, 0, 1 in glTF, and is not read. */
export function ofMatrix(matrix: ArrayLike<number>, from = 0): Placing {
  const at = (nth: number) => matrix[from + nth] as number;
  return { x: [at(0), at(1), at(2)], y: [at(4), at(5), at(6)], z: [at(8), at(9), at(10)], middle: [at(12), at(13), at(14)] };
}

/** What is made `scale` as large, then turned by the quaternion `rotation`, then moved. */
export function ofSteps(translation: Triple, [x, y, z, w]: readonly [number, number, number, number], [alongX, alongY, alongZ]: Triple): Placing {
  return {
    x: times([1 - 2 * (y * y + z * z), 2 * (x * y + z * w), 2 * (x * z - y * w)], alongX),
    y: times([2 * (x * y - z * w), 1 - 2 * (x * x + z * z), 2 * (y * z + x * w)], alongY),
    z: times([2 * (x * z + y * w), 2 * (y * z - x * w), 1 - 2 * (x * x + y * y)], alongZ),
    middle: translation,
  };
}

const turn = ({ x: [a, b, c], y: [d, e, f], z: [g, h, i] }: Placing, [x, y, z]: Triple): Triple => [a * x + d * y + g * z, b * x + e * y + h * z, c * x + f * y + i * z];
export const place = (by: Placing, point: Triple): Triple => plus(turn(by, point), by.middle);
/** What `inner` does, and `outer` after it. */
export const after = (outer: Placing, inner: Placing): Placing => ({ x: turn(outer, inner.x), y: turn(outer, inner.y), z: turn(outer, inner.z), middle: place(outer, inner.middle) });

/** The corners of every point that was taken. */
export class Corners {
  #low: Triple = [Number.POSITIVE_INFINITY, Number.POSITIVE_INFINITY, Number.POSITIVE_INFINITY];
  #high: Triple = [Number.NEGATIVE_INFINITY, Number.NEGATIVE_INFINITY, Number.NEGATIVE_INFINITY];

  /** Takes a point in, or refuses one that a chain of placings brought past every number. */
  take([x, y, z]: Triple): void {
    if (!Number.isFinite(x + y + z)) unfit(WIDE);
    const [[a, b, c], [d, e, f]] = [this.#low, this.#high];
    this.#low = [Math.min(a, x), Math.min(b, y), Math.min(c, z)];
    this.#high = [Math.max(d, x), Math.max(e, y), Math.max(f, z)];
  }

  /** Includes another box after placing each of its eight corners. */
  takeBox(box: Corners, by: Placing): void {
    const [low, high] = [box.#low, box.#high];
    if (low[0] > high[0]) return;
    for (const x of [low[0], high[0]]) for (const y of [low[1], high[1]]) for (const z of [low[2], high[2]]) this.take(place(by, [x, y, z]));
  }

  /** Both, in micrometres, each to the nearest whole one. Where nothing was taken, both are the middle. */
  micrometres(): { low: Vector; high: Vector } {
    if (this.#low[0] > this.#high[0]) return { low: { x: 0, y: 0, z: 0 }, high: { x: 0, y: 0, z: 0 } };
    return { low: vector(this.#low), high: vector(this.#high) };
  }
}

/** A length in whole micrometres: half a one goes away from nothing, as its home rounds it. */
function micrometres(metres: number): number {
  const scaled = metres * 1e6;
  const whole = Math.sign(scaled) * Math.round(Math.abs(scaled));
  return Math.abs(whole) <= MAX_LENGTH ? whole || 0 : unfit(WIDE);
}
const vector = ([x, y, z]: Triple): Vector => ({ x: micrometres(x), y: micrometres(y), z: micrometres(z) });
