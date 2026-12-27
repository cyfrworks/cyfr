// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The frames the application has open: tinctures, each on its own data or
// on a thread. The kernel makes each and holds its port; the application
// asks for one, says where it goes, and hears what it did.

import { type FrameBinding, type FrameVerb, type Kernel, type Opened, type Placing, Refused, type Subject } from "./kernel.ts";

/** One frame the application asked for, by the key it asked under. */
export interface Held {
  state: "opening" | "open" | "refused";
  /** What it calls itself, or its tincture's title until it does. */
  title: string;
  /** Whether its page said it is drawn. */
  ready: boolean;
  /** Why it did not open. */
  trouble?: string;
}

/** What a frame asked of the application with its verb. */
export type Wanted = Extract<FrameVerb, { verb: "open" | "settings" | "show" }>;

interface Entry extends Held {
  frame?: Opened;
  /** Where it was last put, as text: it is not put there twice. */
  placed?: string;
}

export class Frames {
  readonly #held = new Map<string, Entry>();
  readonly #kernel: Pick<Kernel, "openFrame" | "closeFrame" | "placeFrame">;
  readonly #changed: () => void;
  readonly #wanted: (verb: Wanted, key: string) => void;
  readonly #gone: (key: string) => void;

  /** `changed` hears that something about a frame is new, `wanted` what one asked for, and `gone` of one that ended by itself or by the home's word. */
  constructor(kernel: Pick<Kernel, "openFrame" | "closeFrame" | "placeFrame">, on: { changed(): void; wanted(verb: Wanted, key: string): void; gone(key: string): void }) {
    this.#kernel = kernel;
    this.#changed = on.changed;
    this.#wanted = on.wanted;
    this.#gone = on.gone;
  }

  get(key: string): Held | undefined {
    return this.#held.get(key);
  }

  keys(): string[] {
    return [...this.#held.keys()];
  }

  /** Opens `entry` under `key`, on `subject` where there is one, unless one is there. One that was refused is asked for again. */
  async open(key: string, entry: string, binding: FrameBinding, subject?: Subject): Promise<void> {
    if (this.#held.get(key)?.state === "open" || this.#held.get(key)?.state === "opening") return;
    const held: Entry = { state: "opening", title: entry, ready: false };
    this.#held.set(key, held);
    this.#changed();
    try {
      const frame = await this.#kernel.openFrame(entry, binding, subject);
      // It was closed before it was there.
      if (this.#held.get(key) !== held) return this.#kernel.closeFrame(frame.frame_id);
      Object.assign(held, { state: "open", frame, title: frame.title || entry });
    } catch (error) {
      if (this.#held.get(key) !== held) return;
      Object.assign(held, { state: "refused", trouble: error instanceof Refused ? error.message : "That could not be opened." });
    }
    this.#changed();
  }

  close(key: string): void {
    const held = this.#held.get(key);
    if (!held) return;
    this.#held.delete(key);
    if (held.frame) this.#kernel.closeFrame(held.frame.frame_id);
    this.#changed();
  }

  /** Puts a frame somewhere, or out of sight. */
  place(key: string, placing: Placing): void {
    const held = this.#held.get(key);
    const said = JSON.stringify(placing);
    if (!held?.frame || held.placed === said) return;
    held.placed = said;
    this.#kernel.placeFrame(held.frame.frame_id, placing);
  }

  /** What a frame did, as the kernel says it. */
  heard(verb: FrameVerb): void {
    const [key, held] = [...this.#held].find(([, { frame }]) => frame?.frame_id === verb.frame_id) ?? [];
    if (key === undefined || !held) return;
    switch (verb.verb) {
      case "ready":
        held.ready = true;
        return this.#changed();
      case "title":
        held.title = verb.args.title;
        return this.#changed();
      case "close":
        // The kernel ended it already: there is nothing to ask of it.
        this.#held.delete(key);
        this.#gone(key);
        return this.#changed();
      default:
        return this.#wanted(verb, key);
    }
  }
}
