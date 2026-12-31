// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Where a screen looks on the board, and what its pointers mean. The board
// is one plane of board units, a pixel each at zoom 1. A camera and its zoom
// stay on their own screen unless their person lets others follow.

import type { Point, Placed } from "./types.ts";

/** The board reaches this far from its middle, each way. */
export const REACH = 1_000_000;
export const ZOOM_LEAST = 0.05;
export const ZOOM_MOST = 8;
/** Below this zoom a node is drawn as a proxy of itself. */
export const LEGIBLE = 0.3;

export interface Size {
  width: number;
  height: number;
}

const held = (value: number, least: number, most: number) => Math.min(most, Math.max(least, value));

export class Camera {
  /** The board's point at the middle of the screen. */
  x = 0;
  y = 0;
  zoom = 1;

  /** Where a point of the board is on a screen of `size`, in its pixels. */
  toScreen(point: Point, size: Size): Point {
    return { x: (point.x - this.x) * this.zoom + size.width / 2, y: (point.y - this.y) * this.zoom + size.height / 2 };
  }

  /** The point of the board under a place on the screen. */
  toBoard(point: Point, size: Size): Point {
    return { x: (point.x - size.width / 2) / this.zoom + this.x, y: (point.y - size.height / 2) / this.zoom + this.y };
  }

  /** Moves what is seen by a stretch of the screen. */
  pan(dx: number, dy: number): void {
    this.x = held(this.x - dx / this.zoom, -REACH, REACH);
    this.y = held(this.y - dy / this.zoom, -REACH, REACH);
  }

  /** Zooms by `factor`, keeping the board's point under `at` where it is. */
  zoomAt(factor: number, at: Point, size: Size): void {
    const under = this.toBoard(at, size);
    this.zoom = held(this.zoom * factor, ZOOM_LEAST, ZOOM_MOST);
    const now = this.toBoard(at, size);
    this.x = held(this.x + under.x - now.x, -REACH, REACH);
    this.y = held(this.y + under.y - now.y, -REACH, REACH);
  }

  /** What of the board a screen of `size` shows, and `margin` pixels of the screen around it. */
  seen(size: Size, margin = 0): Placed {
    const [w, h] = [(size.width + 2 * margin) / this.zoom, (size.height + 2 * margin) / this.zoom];
    return { x: this.x - w / 2, y: this.y - h / 2, w, h };
  }

  /** Looks at the whole of `rect`, with a little room around it, in what of the screen nothing lies over: `left` and `top` say how much of it is covered there. */
  fit(rect: Placed, size: Size, { left, top }: { left: number; top: number }): void {
    this.zoom = held(Math.min((size.width - left) / (rect.w + 96), (size.height - top) / (rect.h + 96), 1), ZOOM_LEAST, ZOOM_MOST);
    this.x = rect.x + rect.w / 2 - left / 2 / this.zoom;
    this.y = rect.y + rect.h / 2 - top / 2 / this.zoom;
  }
}

export const meets = (one: Placed, other: Placed): boolean => one.x < other.x + other.w && other.x < one.x + one.w && one.y < other.y + other.h && other.y < one.y + one.h;
export const holds = (rect: Placed, point: Point): boolean => point.x >= rect.x && point.x <= rect.x + rect.w && point.y >= rect.y && point.y <= rect.y + rect.h;
/** Less than this of a pixel is what rounding leaves where two edges meet, and nothing is seen of it. */
const HAIR = 1e-3;
/**
 * The free place for a square nearest to `middle`, with `gap` between it and
 * all that is `taken`, within the board's reach: of two that are as near, the
 * one beside before the one above or below. Where none is free, that middle
 * itself.
 */
export function freePlace(taken: readonly Placed[], middle: Point, side: number, gap: number): Placed {
  const [least, most] = [-REACH, REACH - side];
  const [left, top] = [middle.x, middle.y].map((at) => held(Math.round(at - side / 2), least, most)) as [number, number];
  const isWithin = (at: number) => at >= least && at <= most;
  // The nearest one is in line with the middle, or right beside something: only there it is looked for, and in each such column once upwards and once downwards.
  const columns = [left, ...taken.flatMap(({ x, w }) => [x - gap - side, x + w + gap])].filter(isWithin).sort((one, other) => Math.abs(one - left) - Math.abs(other - left));
  let nearest: { x: number; y: number; far: number } | undefined;
  for (const x of columns) {
    if (nearest && Math.abs(x - left) > nearest.far) break;
    const among = taken.filter((one) => one.x < x + side + gap && x < one.x + one.w + gap);
    let [down, up] = [top, top];
    for (const one of among.toSorted((one, other) => one.y - other.y)) if (one.y < down + side + gap && down < one.y + one.h + gap) down = one.y + one.h + gap;
    for (const one of among.toSorted((one, other) => other.y + other.h - one.y - one.h)) if (one.y < up + side + gap && up < one.y + one.h + gap) up = one.y - gap - side;
    for (const y of [down, up].filter(isWithin)) {
      const far = Math.hypot(x - left, y - top);
      if (!nearest || far < nearest.far || (far === nearest.far && x !== nearest.x)) nearest = { x, y, far };
    }
  }
  return { x: nearest?.x ?? left, y: nearest?.y ?? top, w: side, h: side };
}
/** What two rectangles have in common, where they do. */
export function common(one: Placed, other: Placed): Placed | undefined {
  const [x, y] = [Math.max(one.x, other.x), Math.max(one.y, other.y)];
  const [w, h] = [Math.min(one.x + one.w, other.x + other.w) - x, Math.min(one.y + one.h, other.y + other.h) - y];
  return w > HAIR && h > HAIR ? { x, y, w, h } : undefined;
}
/** Where an element is on the screen. */
export function onScreen(element: Element): Placed {
  const { x, y, width, height } = element.getBoundingClientRect();
  return { x, y, w: width, h: height };
}
/** What the boxes around an element leave of it, on the screen or off it: a box shows no more than itself, on the board and as it opens in a world. */
export function leftOf(element: Element): Placed | undefined {
  let left: Placed | undefined = onScreen(element);
  for (let above = element.parentElement; left && above; above = above.parentElement) if (["cv-box", "cv-world-panel"].some((name) => above?.classList.contains(name))) left = common(left, onScreen(above));
  return left;
}
/** The least rectangle around two points. */
export const around = (one: Point, other: Point): Placed => ({ x: Math.min(one.x, other.x), y: Math.min(one.y, other.y), w: Math.abs(one.x - other.x), h: Math.abs(one.y - other.y) });

/** What a pointer went down on. */
export type Under = "empty" | "selected" | "node";
/** What a movement of the pointers means. */
export type Motion =
  | { pan: Point }
  | { drag: Point; from: Point }
  | { marquee: Placed }
  | { pinch: number; at: Point; pan: Point };
/** How a gesture ended: a press that did not move, or what it had become. */
export type Ended = "press" | "pan" | "drag" | "marquee" | "pinch" | "none";

/** A pointer moved less than this is a press. */
export const STILL = 4;

/**
 * Reads pointers on the board. One finger on empty space pans and on a
 * selected node drags; two fingers pinch and pan. A mouse drags a node it
 * went down on, draws a marquee on empty space, and pans with its middle
 * button or with `grab` held.
 */
export class Gestures {
  readonly #down = new Map<number, { from: Point; at: Point }>();
  #does: Exclude<Ended, "press" | "none"> | undefined;
  #wants: "pan" | "drag" | "marquee" = "pan";

  get active(): boolean {
    return this.#down.size > 0;
  }

  down(id: number, at: Point, touch: boolean, under: Under, grab = false): void {
    this.#down.set(id, { from: at, at });
    if (this.#down.size === 2) this.#does = "pinch";
    if (this.#down.size !== 1) return;
    this.#does = undefined;
    this.#wants = grab ? "pan" : touch ? (under === "selected" ? "drag" : "pan") : under === "empty" ? "marquee" : "drag";
  }

  move(id: number, at: Point): Motion | undefined {
    const pointer = this.#down.get(id);
    if (!pointer) return undefined;
    const before = pointer.at;
    if (this.#down.size >= 2) {
      const [one = pointer, other = pointer] = [...this.#down.values()];
      const spread = (first: Point, second: Point) => Math.hypot(first.x - second.x, first.y - second.y) || 1;
      const was = spread(one.at, other.at);
      pointer.at = at;
      const middle = { x: (one.at.x + other.at.x) / 2, y: (one.at.y + other.at.y) / 2 };
      return { pinch: spread(one.at, other.at) / was, at: middle, pan: { x: (at.x - before.x) / 2, y: (at.y - before.y) / 2 } };
    }
    if (this.#does === "pinch") return undefined;
    pointer.at = at;
    if (!this.#does && Math.hypot(at.x - pointer.from.x, at.y - pointer.from.y) < STILL) return undefined;
    this.#does = this.#wants;
    if (this.#does === "pan") return { pan: { x: at.x - before.x, y: at.y - before.y } };
    if (this.#does === "drag") return { drag: { x: at.x - pointer.from.x, y: at.y - pointer.from.y }, from: pointer.from };
    return { marquee: around(pointer.from, at) };
  }

  up(id: number): Ended {
    if (!this.#down.delete(id)) return "none";
    if (this.#down.size > 0) return "none";
    const did = this.#does ?? "press";
    this.#does = undefined;
    return did;
  }
}
