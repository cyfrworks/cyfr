// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// How quickly this computer draws what moves in 3D, taken from the time
// between one frame and the next. Where a second of them is slow, fewer
// pixels are drawn, and where the fewest are so slow that nobody turns
// anything by them, it is drawn no more. Nothing is asked of the graphics
// card: a slow one and none measure the same, and an engine may name one that
// is not there.

import { pixelRatio } from "./preflight.ts";

/** Where half of a second's frames take longer than this, fewer pixels are drawn. A screen that is given thirty a second, as a browser that saves power gives it, takes a little less. */
export const SLOW_MS = 34;
/** Where half of them take longer than this with the fewest pixels, a still picture is more use: slower than ten a second, nothing is turned by hand. */
export const STILL_MS = 100;
/** How much drawing is looked at together. */
export const SPAN_MS = 1000;
/** How long the frames after a turn are looked at: a hand that turns something says so again sooner. */
const TURN_MS = 200;

/** Some browsers give a page that is out of sight a frame now and then, and that is no pace of its own. */
const isHidden = () => globalThis.document?.visibilityState === "hidden";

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

  /** A frame begins at `ms`. Answers whether what is drawn is to stand still from now on. Where there are fewer pixels to draw, that is done first. */
  frame(ms: number): boolean {
    if (this.#turned) this.#until = ms + TURN_MS;
    this.#turned = false;
    const took = this.#last === undefined ? 0 : ms - this.#last;
    this.#last = isHidden() ? undefined : ms;
    if (took <= 0 || this.#last === undefined) return false;
    this.#took.push(took);
    // However long it took, one frame alone is a pause and no pace: the page was away, or something else had this computer.
    if (this.#took.length < 2 || this.#took.reduce((sum, one) => sum + one, 0) < SPAN_MS) return false;
    const sorted = this.#took.sort((one, other) => one - other);
    this.#took = [];
    // Of two the quicker one counts, for the same reason.
    const median = sorted[(sorted.length - 1) >> 1] as number;
    if (this.ratio <= 1) return median > STILL_MS;
    this.#isSparse = median > SLOW_MS;
    return false;
  }

  /** Whether a hand has just turned what is drawn, so that the frame after the one at `ms` is asked for at once. */
  isTurned(ms: number): boolean {
    return ms < this.#until;
  }
}
