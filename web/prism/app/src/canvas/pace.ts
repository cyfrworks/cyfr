// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// How quickly this computer draws what moves in 3D, taken from the time
// between one frame and the next. Where a second of them is too slow, fewer
// pixels are drawn, and where the fewest are too slow as well it is drawn no
// more. Nothing is asked of the graphics card: a slow one and none measure
// the same, and an engine may name one that is not there.

import { pixelRatio } from "./preflight.ts";

/** Half of a second's frames taking longer than this is too slow. A screen that is given thirty a second, as a browser that saves power gives it, takes a little less. */
export const SLOW_MS = 34;
/** How much drawing is looked at together. */
export const SPAN_MS = 1000;
/** Nobody waited this long for a frame: the page was away in between. */
const AWAY_MS = 1000;
/** How long the frames after a turn are looked at: a hand that turns something says so again sooner. */
const TURN_MS = 200;

export class Pace {
  /** What the frames of this span took, each. */
  #took: number[] = [];
  /** When the last frame was, where the next is to follow it at once. */
  #last: number | undefined;
  /** Something was turned since the last frame, and until when what follows is looked at. */
  #turned = false;
  #until = 0;
  #isSparse = false;

  /** The pixels to draw for each of the page's: as many as the screen has, up to two, or one where that was too slow. */
  get ratio(): number {
    const full = pixelRatio(globalThis.devicePixelRatio ?? 1);
    return this.#isSparse ? Math.min(full, 1) : full;
  }

  /** A hand turned what is drawn. */
  turns(): void {
    this.#turned = true;
  }

  /** What is drawn is another, or is tried again: nothing is held against it. */
  anew(): void {
    this.#took = [];
    this.#last = undefined;
    this.#isSparse = false;
  }

  /** The time until the next frame says nothing: nothing asks for it at once, or something else is at work meanwhile. */
  pauses(): void {
    this.#last = undefined;
  }

  /** A frame begins at `ms`. Whether it is too slow with the fewest pixels there are: where there are fewer to draw, that is done first. */
  frame(ms: number): boolean {
    if (this.#turned) this.#until = ms + TURN_MS;
    this.#turned = false;
    const took = this.#last === undefined ? 0 : ms - this.#last;
    this.#last = ms;
    if (took <= 0 || took >= AWAY_MS) return false;
    this.#took.push(took);
    if (this.#took.reduce((sum, one) => sum + one, 0) < SPAN_MS) return false;
    const sorted = this.#took.sort((one, other) => one - other);
    this.#took = [];
    // Of two frames that took a second between them, one long one is a pause and no pace.
    if ((sorted[(sorted.length - 1) >> 1] as number) <= SLOW_MS) return false;
    const isLeast = this.ratio <= 1;
    this.#isSparse = true;
    return isLeast;
  }

  /** Whether a hand has just turned what is drawn, so that the frame after the one at `ms` is asked for at once. */
  isTurned(ms: number): boolean {
    return ms < this.#until;
  }
}
