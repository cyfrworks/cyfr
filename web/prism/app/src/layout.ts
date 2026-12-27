// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// How a person's screen is arranged: which canvas draws their threads, and
// which tinctures stand beside them and where, for a desk and for a hand.
// The home keeps the document (tests/fixtures/layout.json) and says what
// any screen of its person's made of it; a change is written at the
// revision it was made from.

import type { Kernel, Posture, Rect } from "./kernel.ts";
import { why } from "./thread.ts";

export type Placement =
  | { placement: "window"; geometry: { x: number; y: number; w: number; h: number } }
  | { placement: "tile"; side: "left" | "right"; share: number }
  | { placement: "full" };
export type Placed = { tincture: string; order: number; minimised: boolean } & Placement;

export interface Arrangement {
  version: 4;
  daily: string;
  workspace: string;
  playground?: object;
  postures: { [Name in Posture]?: { tinctures: Placed[] } };
}

/** All of a side, in hundredths of a percent. */
export const WHOLE = 10_000;
const MOST = 32;
const SHIPPED: Arrangement = { version: 4, daily: "t:local.canvas", workspace: "t:local.canvas", postures: {} };

/** A tincture's name with no version: a layout holds whichever is active. */
export const unversioned = (entry: string): string => entry.split(":").slice(0, 2).join(":");

export const placedIn = (document: Arrangement, posture: Posture): Placed[] => document.postures[posture]?.tinctures ?? [];

/** `document` with the tinctures of `posture` as `change` leaves them, in the order they stand in. */
function changed(document: Arrangement, posture: Posture, change: (placed: Placed[]) => Placed[]): Arrangement {
  const placed = change(placedIn(document, posture)).sort((a, b) => a.order - b.order);
  // Numbered anew: the order is which stands over which, and nothing else.
  return { ...document, postures: { ...document.postures, [posture]: { tinctures: placed.map((app, order) => ({ ...app, order })) } } };
}

const above = (placed: Placed[]) => Math.max(-1, ...placed.map(({ order }) => order)) + 1;

/** Opens a tincture, or brings back the one that is there. */
export function opened(document: Arrangement, posture: Posture, tincture: string): Arrangement {
  return changed(document, posture, (placed) => {
    const held = placed.find((app) => app.tincture === tincture);
    const others = placed.filter((app) => app !== held);
    const fresh: Placement = posture === "hand" ? { placement: "full" } : { placement: "tile", side: "right", share: 4000 };
    return [...others.slice(-(MOST - 1)), { ...(held ?? { tincture, ...fresh }), order: above(others), minimised: false }];
  });
}

export const closed = (document: Arrangement, posture: Posture, tincture: string): Arrangement => changed(document, posture, (placed) => placed.filter((app) => app.tincture !== tincture));

export const minimised = (document: Arrangement, posture: Posture, tincture: string): Arrangement =>
  changed(document, posture, (placed) => placed.map((app) => (app.tincture === tincture ? { ...app, minimised: true } : app)));

/** Puts a tincture somewhere else, over the others. */
export const moved = (document: Arrangement, posture: Posture, tincture: string, to: Placement): Arrangement =>
  changed(document, posture, (placed) => placed.map((app) => (app.tincture === tincture ? { tincture, order: above(placed), minimised: false, ...to } : app)));

// ── where each goes ──────────────────────────────────────────

/** The least a side of anything on the screen is, in pixels. */
const LEAST = 240;

/** Where the page itself goes, and each tincture that is shown, the one on top last. Every one of them is all in sight: what one stands over is not drawn. */
export interface Places {
  page: Rect | undefined;
  tinctures: { tincture: string; rect: Rect }[];
}

const meets = (a: Rect, b: Rect) => a.x < b.x + b.width && b.x < a.x + a.width && a.y < b.y + b.height && b.y < a.y + a.height;

/**
 * Where everything goes on a screen `width` by `height`. A frame is the
 * kernel's, and lies over all the application draws: two that met would hide
 * each other's edges, so of two that would, the later is shown.
 */
export function arranged(placed: Placed[], width: number, height: number): Places {
  const shown = placed.filter((app) => !app.minimised).sort((a, b) => a.order - b.order);
  const full = shown.findLast(({ placement }) => placement === "full");
  if (full) return { page: undefined, tinctures: [{ tincture: full.tincture, rect: { x: 0, y: 0, width, height } }] };
  const page = { x: 0, y: 0, width, height };
  const tiles: Places["tinctures"] = [];
  // The later a tile was put, the surer it has its room.
  for (const app of shown.toReversed()) {
    if (app.placement !== "tile") continue;
    const wide = Math.max(LEAST, Math.round((width * app.share) / WHOLE));
    if (page.width - wide < LEAST) continue;
    page.width -= wide;
    if (app.side === "left") page.x += wide;
    tiles.push({ tincture: app.tincture, rect: { x: app.side === "left" ? page.x - wide : page.x + page.width, y: 0, width: wide, height } });
  }
  const windows: Places["tinctures"] = [];
  for (const app of shown.toReversed()) {
    if (app.placement !== "window") continue;
    const { x, y, w, h } = app.geometry;
    const wide = Math.min(width, Math.max(LEAST, Math.round((width * w) / WHOLE)));
    const high = Math.min(height, Math.max(LEAST, Math.round((height * h) / WHOLE)));
    const rect = { x: Math.min(Math.round((width * x) / WHOLE), width - wide), y: Math.min(Math.round((height * y) / WHOLE), height - high), width: wide, height: high };
    if (!windows.some((over) => meets(over.rect, rect))) windows.push({ tincture: app.tincture, rect });
  }
  return { page, tinctures: [...tiles.filter(({ rect }) => !windows.some((over) => meets(over.rect, rect))), ...windows.reverse()] };
}

/** What of `rect` the rects in `over` cover, from its own corner. */
export function covering(rect: Rect, over: Rect[]): Rect[] {
  return over
    .filter((other) => meets(rect, other))
    .map((other) => {
      const [x, y] = [Math.max(rect.x, other.x), Math.max(rect.y, other.y)];
      return { x: x - rect.x, y: y - rect.y, width: Math.min(rect.x + rect.width, other.x + other.width) - x, height: Math.min(rect.y + rect.height, other.y + other.height) - y };
    });
}

// ── the home's copy ──────────────────────────────────────────

type Change = (document: Arrangement) => Arrangement;

/** How often a change is made again over what another screen wrote meanwhile. */
const TRIES = 4;

export class Layout {
  /** Why a change is on this screen alone. */
  trouble: string | undefined;
  /** What the home holds, as far as it said, and the changes it has not taken yet. Each comes to the same however often it is made. */
  #home: { document: Arrangement; revision: number } = { document: SHIPPED, revision: 0 };
  #waiting: Change[] = [];
  #writing: Promise<void> = Promise.resolve();
  readonly #kernel: Pick<Kernel, "call" | "follow">;
  readonly #changed: () => void;

  constructor(kernel: Pick<Kernel, "call" | "follow">, changed: () => void) {
    this.#kernel = kernel;
    this.#changed = changed;
    kernel.follow("layout.changes", {}, { item: (layout) => this.#take(layout), reread() {}, end() {} });
  }

  /** How the screen stands: as the home has it, with what waits to be written. */
  get document(): Arrangement {
    return this.#waiting.reduce((document, change) => change(document), this.#home.document);
  }

  /** Makes a change, on this screen at once and then at the home, one after another. */
  change(change: Change): Promise<void> {
    this.#waiting.push(change);
    this.#changed();
    this.#writing = this.#writing.then(() => this.#write(change));
    return this.#writing;
  }

  async #write(change: Change): Promise<void> {
    this.trouble = undefined;
    try {
      for (let tries = 0; tries < TRIES; tries++) {
        const { document } = this;
        const answer = await this.#kernel.call("layout.put", { document: document as unknown as Record<string, unknown>, at: this.#home.revision });
        if ("written" in answer) {
          this.#waiting = this.#waiting.filter((waits) => waits !== change);
          this.#take({ document, revision: answer.written.revision });
          return;
        }
        // Another screen arranged it first: this change is made to what that one left.
        this.#take(answer.changed);
      }
      this.trouble = "Another screen of yours keeps changing this. How it stands here is not saved.";
    } catch (error) {
      this.trouble = why(error, "How your screen is arranged could not be saved.");
    }
    this.#changed();
  }

  #take({ document, revision }: { document: object; revision: number }): void {
    if (revision < this.#home.revision || (document as Arrangement).version !== SHIPPED.version) return;
    this.#home = { document: document as Arrangement, revision };
    this.#changed();
  }
}
