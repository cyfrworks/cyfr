// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Who else has this canvas open, and where this screen is. Opening the
// stream makes this screen, and its first item names it; until then nothing
// is told. Whoever was there comes in as many items as it takes, and until
// the last of them nobody is said to be absent.

import { readPresent } from "./reads.ts";
import type { CanvasPort, Here, Where } from "./types.ts";

/** At most twenty a second. */
export const TELL_MS = 50;
/** The most one telling is, as JSON. */
export const TELL_BYTES = 8192;

export interface Clock {
  now(): number;
  /** Runs `run` after `ms`. Returns what calls it off. */
  after(ms: number, run: () => void): () => void;
  /** Whether the app is on a screen someone can see. */
  shown(): boolean;
}

export const CLOCK: Clock = {
  now: () => performance.now(),
  after: (ms, run) => {
    const timer = setTimeout(run, ms);
    return () => clearTimeout(timer);
  },
  shown: () => document.visibilityState !== "hidden",
};

const sized = (text: string) => new TextEncoder().encode(text).length;

export class Presence {
  /** This screen, once the home named it. */
  you: number | undefined;
  /** Everyone who was there as the stream opened has been told. */
  complete = false;
  /** Whether others may follow this screen's view. */
  followed = false;

  readonly #port: CanvasPort;
  readonly #thread: string;
  readonly #changed: () => void;
  readonly #clock: Clock;
  readonly #screens = new Map<number, Here>();
  #stop: (() => void) | undefined;
  /** Each opening has its own number: what an earlier one was told is dropped. */
  #opening = 0;
  /** The newest place, where it has not been told yet. */
  #next: Where | undefined;
  /** The place this screen last had, which a new screen tells once. */
  #last: Where | undefined;
  #flying = false;
  #waits: (() => void) | undefined;
  #toldAt = Number.NEGATIVE_INFINITY;

  constructor(port: CanvasPort, thread: string, changed: () => void, clock: Clock = CLOCK) {
    this.#port = port;
    this.#thread = thread;
    this.#changed = changed;
    this.#clock = clock;
  }

  /** The other screens, as far as they have been told. */
  get others(): readonly Here[] {
    return [...this.#screens.values()].filter(({ screen }) => screen !== this.you);
  }

  /** Makes a new screen: nothing of an earlier one is resumed, and its place is told once it has a name. */
  open(): void {
    const opening = ++this.#opening;
    this.#stop?.();
    this.#forget();
    this.#next = this.#last;
    this.#stop = this.#port.sub("canvas.presence", { thread: this.#thread }, { item: (item) => opening === this.#opening && this.#hear(item), end: () => opening === this.#opening && this.lost() });
  }

  /** The stream ended, or the home is out of reach: every other screen is cleared at once. */
  lost(): void {
    this.#opening++;
    this.#stop?.();
    this.#stop = undefined;
    this.#forget();
    this.#changed();
  }

  /** Nobody looks at it any more: nothing that waited to be told is told. */
  end(): void {
    this.#opening++;
    this.#stop?.();
    this.#stop = undefined;
    this.#forget();
    [this.#next, this.#last] = [undefined, undefined];
  }

  /** Says where this screen is now: the whole of it, each time. The newest replaces what was not told yet. */
  tell(now: Where): void {
    const { view, ...rest } = now;
    this.#last = this.followed && view ? now : rest;
    this.#next = this.#last;
    this.#pace();
  }

  /** The app came back to a screen someone sees. */
  shown(): void {
    this.#pace();
  }

  #forget(): void {
    this.you = undefined;
    this.complete = false;
    this.#screens.clear();
    this.#waits?.();
    this.#waits = undefined;
  }

  /**
   * One rule, in the stream's order: each screen in `left` is removed, and
   * each in `here` replaces what was held of it. Another number of this
   * screen's own is another reading: nobody of the one before is kept. What
   * is no item of the stream is not taken.
   */
  #hear(item: unknown): void {
    const present = readPresent(item);
    if (!present) return;
    const { you, here, left, done } = present;
    if (you !== undefined && you !== this.you) {
      this.#screens.clear();
      this.complete = false;
      this.you = you;
    }
    for (const screen of left) this.#screens.delete(screen);
    for (const screen of here) this.#screens.set(screen.screen, screen);
    if (done) this.complete = true;
    this.#changed();
    if (you !== undefined) this.#pace();
  }

  #pace(): void {
    if (this.#flying || this.#waits || !this.#next || this.you === undefined || !this.#clock.shown()) return;
    const wait = this.#toldAt + TELL_MS - this.#clock.now();
    if (wait > 0) {
      this.#waits = this.#clock.after(wait, () => {
        this.#waits = undefined;
        this.#pace();
      });
      return;
    }
    const now = this.#next;
    this.#next = undefined;
    const args = { thread: this.#thread, screen: this.you, now };
    if (sized(JSON.stringify(args)) > TELL_BYTES) return;
    this.#flying = true;
    this.#toldAt = this.#clock.now();
    const done = () => {
      this.#flying = false;
      this.#pace();
    };
    this.#port.call("canvas.tell", args).then(done, done);
  }
}
