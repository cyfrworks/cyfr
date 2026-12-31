// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a person has written and not sent, for each thread apart. A draft is
// one thing: its words, its files, what it points at, and whom it is for. It
// is written, sent, given back and dropped whole, and nothing of one is ever
// part of another. So what was meant for a person's own Aqua goes nowhere else.

import type { Attachment, Pointing } from "./gen/message.ts";
import type { Kernel } from "./kernel.ts";

export interface Draft {
  readonly text: string;
  /** It is for the person's own Aqua alone, and not for everyone in the thread. */
  readonly aside: boolean;
  readonly files: readonly Attachment[];
  readonly pointing?: Pointing | undefined;
}
/** What a person asked their own Aqua alone: the message it is, and the thread of theirs where it is said and answered. */
export interface Asked {
  message: string;
  thread: string;
}
/** What became of one that was sent: the message it is, and what was asked with it where it went to the person's own Aqua and not to this thread, or why it did not go. */
export type Outcome = { message: string; asked?: Asked } | { why: string };
/** One that is not sent and is not what is being written: it went and came back, or was written before that. */
export interface Unsent {
  draft: Draft;
  why: string;
}

const BLANK: Draft = { text: "", aside: false, files: [] };
const isBlank = ({ text, aside, files, pointing }: Draft): boolean => text === "" && !aside && files.length === 0 && pointing === undefined;
const EARLIER = "You wrote this before, and did not send it.";

/** In which order the words of drafts were written, whatever became of them since. */
const written = new WeakMap<Draft, number>();
let writes = 0;

/** Where one thread's drafts lie. The page of that thread shows it, whichever page of it is open. */
export class Desk {
  /** What is being written. */
  draft: Draft = BLANK;
  /** What is on its way. */
  sending: Draft | undefined;
  /** What did not go, while something else was being written. */
  unsent: Unsent[] = [];
  /** Why the last one is written again, or why no files came for it, until the next is sent. */
  last: { why: string } | undefined;
  /** What went last, where that was asked of the person's own Aqua alone. It stands until its person goes there, or something else is sent. */
  asked: Asked | undefined;
  /** Its person chooses files for what is being written. They are that draft's from when they are asked for: it is not sent before they are there, or are let go of. */
  picking: AbortController | undefined;
  /** Its person sits in the thread no more: nothing is written there. */
  isOver = false;
  /** The page that shows it, told whenever anything lies here otherwise than it wrote itself. */
  shows: (() => void) | undefined;
  readonly #changed: () => void;

  constructor(changed: () => void) {
    this.#changed = changed;
  }

  write(draft: Draft): void {
    if (this.isOver) return;
    // Only other words make it a newer one: what else goes with them, and that it is sent, does not.
    written.set(draft, (draft.text === this.draft.text && written.get(this.draft)) || ++writes);
    this.draft = draft;
    this.#changed();
  }

  /** Has files chosen by `pick` for what is being written, once at a time. Why there are none is said as what became of the last one. */
  async picks(pick: (called: AbortSignal) => Promise<{ files: readonly Attachment[]; why?: string }>): Promise<void> {
    if (this.picking || this.isOver) return;
    const mine = (this.picking = new AbortController());
    this.#tells();
    const { files, why } = await pick(mine.signal);
    // Let go of meanwhile, they are no draft's.
    if (this.picking !== mine) return;
    this.picking = undefined;
    if (files.length > 0) this.write({ ...this.draft, files: [...this.draft.files, ...files] });
    if (why !== undefined) this.last = { why };
    this.#tells();
  }

  /** What is being written goes without the files that are chosen just now. */
  without(): void {
    this.picking?.abort();
    this.picking = undefined;
    this.#tells();
  }

  /**
   * Sends what is written, or `again` one that did not go. It is off the desk at once, and what is written from then on is
   * another draft. One that does not go is given back whole: to be written on where nothing was begun since, and else apart.
   */
  async send(say: (draft: Draft) => Promise<Outcome>, again?: Unsent): Promise<Outcome | undefined> {
    if (this.sending || this.isOver) return undefined;
    if (!again && this.picking) return undefined;
    const draft = again?.draft ?? this.draft;
    if (again) this.unsent = this.unsent.filter((one) => one !== again);
    else this.draft = BLANK;
    [this.sending, this.last] = [draft, undefined];
    this.#tells();
    const outcome = await say(draft);
    this.sending = undefined;
    if (this.isOver) return outcome;
    if (!("why" in outcome)) this.asked = outcome.asked;
    else if (this.gives({ draft, why: outcome.why })) this.last = outcome;
    this.#tells();
    return outcome;
  }

  /** Its page is closed: what it said of the last one was read. */
  closes(): void {
    [this.shows, this.last] = [undefined, undefined];
  }

  drop(unsent: Unsent): void {
    this.unsent = this.unsent.filter((one) => one !== unsent);
    this.#tells();
  }

  /** Gives one back, and says whether it is what is being written now. */
  gives(unsent: Unsent): boolean {
    const isFree = isBlank(this.draft) && !this.picking;
    if (isFree) this.draft = unsent.draft;
    else this.unsent = [...this.unsent, unsent];
    return isFree;
  }

  /** Takes over what lies on `other`, which is the same thread's. */
  takes(other: Desk): void {
    for (const unsent of other.held()) this.gives(unsent);
    this.#tells();
  }

  /** Nothing lies here any more, and nothing will. */
  ends(): void {
    [this.isOver, this.draft, this.unsent, this.last, this.asked] = [true, BLANK, [], undefined, undefined];
    this.without();
  }

  /** All that is not said yet. */
  held(): Unsent[] {
    const lies = [this.sending, this.draft].filter((draft) => draft !== undefined && !isBlank(draft)) as Draft[];
    return [...lies.map((draft) => ({ draft, why: EARLIER })), ...this.unsent];
  }

  #tells(): void {
    this.#changed();
    this.shows?.();
  }
}

/** The desks of all the threads. The host holds their words, for the application that is loaded next in this session. */
export class Drafts {
  readonly #desks = new Map<string, Desk>();
  readonly #kernel: Pick<Kernel, "draft">;
  /** What the host was given last. */
  #given = "";

  constructor(kernel: Pick<Kernel, "draft">) {
    this.#kernel = kernel;
  }

  /** Takes up what the host held. Another release of the application may have written it, in a way this one does not read. */
  restore(held: string): void {
    this.#given = held;
    const drafts = read(held).map(([thread, text, aside]) => ({ thread, draft: { text, aside, files: [] } as Draft }));
    for (const { draft } of drafts) written.set(draft, ++writes);
    // What was written last is written on, and what else there is of its thread lies apart.
    for (const { thread, draft } of drafts.reverse()) this.at(thread).gives({ draft, why: EARLIER });
  }

  /** The desk of `thread`. */
  at(thread: string): Desk {
    const desk = this.#desks.get(thread) ?? new Desk(() => this.#hold());
    if (!this.#desks.has(thread)) this.#desks.set(thread, desk);
    return desk;
  }

  /** The days whose thread was written in before it was known which it is. */
  days(): number[] {
    return [...this.#desks.keys()].filter((name) => name.startsWith(DAY)).map((name) => Number(name.slice(DAY.length)));
  }

  /** What lies at `from` is `to`'s. */
  binds(from: string, to: string): void {
    const [one, other] = [this.#desks.get(from), this.#desks.get(to)];
    if (!one || one === other) return;
    this.#desks.delete(from);
    // The one that is on the screen stays there.
    const [stays, goes] = other?.shows ? [other, one] : [one, other];
    this.#desks.set(to, stays);
    if (goes) stays.takes(goes);
    else this.#hold();
  }

  /** Lets go of the threads that are not `kept`: their person sits there no more. */
  keeps(kept: (thread: string) => boolean): void {
    for (const [thread, desk] of this.#desks) {
      if (kept(thread)) continue;
      this.#desks.delete(thread);
      desk.ends();
    }
  }

  /** Lets go of every one of them, and has the host hold none: its person is let in here no more, and nothing they wrote stays on this computer. */
  forget(): void {
    for (const desk of this.#desks.values()) desk.ends();
    this.#desks.clear();
    this.#hold();
  }

  /** Has the host hold the words of all of them, or as many as it holds: whichever was written longest ago gives way, on its way, given back or not. */
  #hold(): void {
    const all = [...this.#desks].flatMap(([thread, desk]) => desk.held().map(({ draft }) => ({ thread, draft }))).filter(({ draft }) => draft.text !== "");
    all.sort((one, other) => (written.get(one.draft) ?? 0) - (written.get(other.draft) ?? 0));
    const held = all.map(({ thread, draft }): Held => [thread, draft.text, draft.aside]);
    for (;;) {
      const words = held.length > 0 ? JSON.stringify(held) : "";
      if (words === this.#given || this.#kernel.draft(words)) return void (this.#given = words);
      held.shift();
    }
  }
}

const DAY = "today ";
/** The name of the desk of the thread of `day`, until it is known which that is. */
export const dayOf = (day: number): string => `${DAY}${day}`;

/** A draft as the host holds it: its thread, its words, and whether they are for the person's own Aqua alone. */
type Held = [thread: string, text: string, aside: boolean];

function read(held: string): Held[] {
  try {
    const all: unknown = JSON.parse(held);
    return Array.isArray(all) ? all.filter((one): one is Held => Array.isArray(one) && one.length === 3 && typeof one[0] === "string" && typeof one[1] === "string" && typeof one[2] === "boolean") : [];
  } catch {
    return [];
  }
}
