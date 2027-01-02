// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a person has written and not sent, for each thread apart. A draft is
// one thing: its words, its files, what it points at, and whom it is for. It
// is written, sent, given back and dropped whole, and nothing of one is ever
// part of another. So what was meant for a person's own Aqua goes nowhere else.
//
// What its person sent is said in the order they sent it, one at a time, and
// only while the home is in reach: until then it waits here, where they see
// it. What one is said as is made once, at its first saying, and it is said
// again as that to the letter: a home takes a key for one call. One that its
// host took no more waits for the next session. One whose answer was lost
// with the connection is said again under the key it was said under: a key
// is its person's in every session, so the home says it once, and answers as
// it did the first time. One the home said nothing of, for trouble of its
// own, is asked again. Only the home's word on that very message calls it
// not sent. Those that were sent after one that was refused, or of which
// nobody knows, wait for their writer: a later one can mean something else
// without the one before it.

import type { Draft as FormDraft } from "./canvas/store.ts";
import type { Args } from "./catalog.ts";
import type { Attachment, Pointing } from "./gen/message.ts";
import type { PickedFile, Kernel } from "./kernel.ts";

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
/**
 * What became of one that was sent: the message it is, and what was asked with it where it went to the person's own Aqua and
 * not to this thread, or why it did not go. One that goes `later` never left: its host took it no more in a session that was
 * over. Of one that is `lost` nobody knows whether it went: its answer did not come. One that is asked `again` the home said
 * nothing of: it had trouble of its own, or is still at a saying that was `begun`.
 */
export type Outcome = { message: string; asked?: Asked } | { why: string; later?: true; lost?: true; again?: true; begun?: true };
/** One that is not sent and is not what is being written: it went and came back, or was written before that. Of one that is `lost` nobody knows whether it was said. */
export interface Unsent {
  draft: Draft;
  why: string;
  lost?: true;
}
/** What a draft is said as at its home: the call it is, to the letter. */
export type Wording = Args<"message.send">;
/** Who says drafts at their home: what one is said as there, and the saying of that under `key`. */
export interface Says {
  says(draft: Draft): Wording;
  send(said: Wording, key: string): Promise<Outcome>;
}
/** One that its person sent and that is not said yet. It waits for those before it and for its home, and then is on its way. */
export interface Going {
  readonly draft: Draft;
  /** When its person sent it, by this screen's clock. */
  readonly since: number;
  /** It was handed to the home, and may have been said: it can be taken back no more. */
  left: boolean;
  /** What the home said last, where that was nothing of this one: it is asked again. */
  why?: string;
}
/** Whether the home is in reach, as all the desks of one application know it. */
interface Reach {
  live: boolean;
  /** Counts each time the connection went or its session began anew: an answer that is lost across one is the connection's doing. */
  turns: number;
  /** Who waits for the home to be in reach, or for the next word of how it stands. */
  waiting: (() => void)[];
}

const BLANK: Draft = { text: "", aside: false, files: [] };
const isBlank = ({ text, aside, files, pointing }: Draft): boolean => text === "" && !aside && files.length === 0 && pointing === undefined;
const EARLIER = "You wrote this earlier and didn’t send it.";
const TAKEN_BACK = "You took this back before it was sent.";
/** How long the home's next word is waited for before an answer that was lost is said to be: its host tells of that first, and that the home is away right after. */
const WORD_MS = 300;
/** After how long one that the home said nothing of is asked again at first, and at the most: each wait is twice the one before. */
const [AGAIN_MS, MOST_AGAIN_MS] = [1_000, 30_000];
/** What whoever leaves a thread is told of what lies there unsent. */
export const UNSENT_GOES = "Leaving discards what you haven’t sent in this thread. Copy it first.";
/** What is said of one whose answer was lost while the home stayed in reach: the home itself does not know. */
export const UNKNOWN = "This CYFR's answer was lost. Check whether it is in the thread before you send it again.";

/** One of which nobody knows whether it was sent. */
const unknown = (draft: Draft): Unsent => ({ draft, why: UNKNOWN, lost: true });

/** Under which key one of which nobody knows was said, and as what. Sent again as it is, it is said so again: then nothing stands twice. */
const SAID = new WeakMap<Draft, { key: string; said: Wording }>();
const isSame = (one: Draft, other: Draft): boolean => one.text === other.text && one.aside === other.aside && one.files === other.files && one.pointing === other.pointing;

/** In which order the words of drafts were written, whatever became of them since. */
const written = new WeakMap<Draft, number>();
let writes = 0;

/** Where one thread's drafts lie. The page of that thread shows it, whichever page of it is open. */
/** What somebody picked and wrote for a tile's question and did not send, and the question it is for. */
export interface Answering {
  question: string;
  picked: number[];
  words: string;
}

export class Desk {
  /** What is being written. */
  draft: Draft = BLANK;
  /**
   * What else its person began in this thread and did not send: an answer to a tile, by the tile, and what they filled in
   * in a form of its canvas, by its node. It lies here with the thread as the message does that is being written, so that
   * looking elsewhere and coming back loses none of it. The host is handed none of it: it is there while the page is.
   */
  readonly answers = new Map<string, Answering>();
  readonly forms = new Map<string, FormDraft>();
  /** What its person sent and is not said yet, in the order they sent it. The first is the one that is said next, or is on its way. */
  going: Going[] = [];
  /** What did not go, while something else was being written. */
  unsent: Unsent[] = [];
  /** The one of those that those that are going wait for: they were sent after it, and it was refused, or nobody knows of it. */
  holds: Unsent | undefined;
  /** Why the last one is written again, or why files did not come for it, with those that are too large for a message, until the next is sent. */
  last: { why: string; tooLarge?: readonly PickedFile[] } | undefined;
  /** What went last, where that was asked of the person's own Aqua alone. It stands until its person goes there, or something else is sent. */
  asked: Asked | undefined;
  /** Its person chooses files for what is being written. They are that draft's from when they are asked for: it is not sent before they are there, or are let go of. */
  picking: AbortController | undefined;
  /** Its person sits in the thread no more: nothing is written there. */
  isOver = false;
  /** The page that shows it, told whenever anything lies here otherwise than it wrote itself. */
  shows: (() => void) | undefined;
  readonly #changed: () => void;
  readonly #reach: Reach;
  /** How each of those that are going is said: by whom, under which key, as what once it was said, whether it may have been said, and who hears what became of it. */
  readonly #says = new Map<Going, { to: Says; key: string; said?: Wording; mayBeSaid: boolean; ends(outcome: Outcome | undefined): void }>();
  /** One of them is being said, or waits for the home. */
  #saying = false;
  /** Ends the wait there is, where the one that is waited with goes no more. */
  #wakes: (() => void) | undefined;

  constructor(changed: () => void, reach: Reach = { live: true, turns: 0, waiting: [] }) {
    [this.#changed, this.#reach] = [changed, reach];
  }

  /** Whether the home is in reach: what is going waits where it is not. */
  get live(): boolean {
    return this.#reach.live;
  }

  write(draft: Draft): void {
    if (this.isOver) return;
    // Only other words make it a newer one: what else goes with them, and that it is sent, does not.
    written.set(draft, (draft.text === this.draft.text && written.get(this.draft)) || ++writes);
    const said = SAID.get(this.draft);
    if (said && isSame(draft, this.draft)) SAID.set(draft, said);
    this.draft = draft;
    this.#changed();
  }

  /** Has files chosen by `pick` for what is being written, once at a time. Why some are not there is said as what became of the last one. */
  async picks(pick: (called: AbortSignal) => Promise<{ files: readonly Attachment[]; why?: string; tooLarge?: readonly PickedFile[] }>): Promise<void> {
    if (this.picking || this.isOver) return;
    const mine = (this.picking = new AbortController());
    this.#tells();
    const { files, why, tooLarge } = await pick(mine.signal);
    // Let go of meanwhile, they are no draft's.
    if (this.picking !== mine) return;
    this.picking = undefined;
    if (files.length > 0) this.write({ ...this.draft, files: [...this.draft.files, ...files] });
    if (why !== undefined) this.last = { why, ...(tooLarge && { tooLarge }) };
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
   * another draft. It is said after those that were sent before it, once the home is in reach, and before those that wait
   * for it. One that does not go is given back whole: to be written on where nothing was begun since, and else apart.
   */
  send(to: Says, again?: Unsent): Promise<Outcome | undefined> {
    if (this.isOver || (!again && this.picking)) return Promise.resolve(undefined);
    const draft = again?.draft ?? this.draft;
    if (again) this.unsent = this.unsent.filter((one) => one !== again);
    else this.draft = BLANK;
    const one: Going = { draft, since: Date.now(), left: false };
    const first = again !== undefined && again === this.holds;
    if (first) this.holds = undefined;
    [this.going, this.last] = [first ? [one, ...this.going] : [...this.going, one], undefined];
    const was = SAID.get(draft);
    const sent = new Promise<Outcome | undefined>((ends) => void this.#says.set(one, { to, key: was?.key ?? crypto.randomUUID(), ...(was && { said: was.said }), mayBeSaid: was !== undefined, ends }));
    this.#tells();
    void this.#goes();
    return sent;
  }

  /** Takes back one that has not left yet: it is written on where nothing was begun since, and else lies apart. */
  back(one: Going): void {
    if (one.left || !this.going.includes(one)) return;
    this.#ends(one, undefined);
    this.gives({ draft: one.draft, why: TAKEN_BACK });
    this.#tells();
    // The next waits for nothing that this one waited for.
    this.#wakes?.();
  }

  /** Says those that are going, the first of them first, each once the home is in reach and the one before it is answered, for as long as they wait for none that was given back. */
  async #goes(): Promise<void> {
    if (this.#saying) return;
    this.#saying = true;
    let wait = AGAIN_MS;
    let asked: Going | undefined;
    for (let one = this.going[0]; one && !this.isOver && !this.holds; one = this.going[0]) {
      // How long the home is left alone is of the one it said nothing of.
      if (one !== asked) [asked, wait] = [one, AGAIN_MS];
      while (!this.#reach.live && !this.isOver) await this.#told();
      const held = this.#says.get(one);
      // Taken back while it waited, or its person sits here no more.
      if (!held || this.isOver) continue;
      const { turns } = this.#reach;
      const turned = () => !this.#reach.live || this.#reach.turns !== turns;
      if (!one.left) {
        one.left = true;
        this.#tells();
      }
      const outcome = await held.to.send((held.said ??= held.to.says(one.draft)), held.key);
      if (this.isOver) return void held.ends(outcome);
      if ("why" in outcome && (outcome.later || outcome.again)) {
        // The home is at it, or its host said it once more by itself over a new line: one before this answer may have been said.
        if (outcome.again && (outcome.begun || turned())) held.mayBeSaid = true;
        // This saying came to nothing. Where none before it may have, it never left: it waits as one that was not said.
        one.left = held.mayBeSaid;
        if (outcome.again) one.why = outcome.why;
        this.#tells();
        // For the session its host tells of next, or a while that grows.
        if (outcome.again) await this.#told(wait);
        else if (!turned()) await this.#told();
        if (outcome.again) wait = Math.min(wait * 2, MOST_AGAIN_MS);
        continue;
      }
      wait = AGAIN_MS;
      delete one.why;
      if ("why" in outcome && outcome.lost) {
        held.mayBeSaid = true;
        // Lost with the connection, which its host may tell of a moment after: it is said again under its key, which the home says once.
        if (!turned()) await this.#told(WORD_MS);
        if (this.isOver) return void held.ends(outcome);
        if (turned()) continue;
        if (held.said) SAID.set(one.draft, { key: held.key, said: held.said });
      }
      // What the home refused under a key it refuses under it for as long as it keeps the key: sent again, it is another call.
      if ("why" in outcome && !outcome.lost) SAID.delete(one.draft);
      this.#ends(one, outcome);
      if (!("why" in outcome)) this.asked = outcome.asked;
      else {
        const unsent = outcome.lost ? unknown(one.draft) : { draft: one.draft, why: outcome.why };
        // Those that were sent after it wait for their writer, and it lies apart for them to see.
        if (this.going.length > 0) [this.unsent, this.holds] = [[...this.unsent, unsent], unsent];
        else if (this.gives(unsent)) this.last = { why: unsent.why };
      }
      this.#tells();
    }
    this.#saying = false;
  }

  /** Waits for the next word of how the home stands, and no longer than `most` ms where that is given. */
  #told(most?: number): Promise<void> {
    return new Promise((told) => {
      this.#reach.waiting.push(told);
      this.#wakes = told;
      if (most === undefined) return;
      const late = setTimeout(told, most);
      (late as { unref?(): void }).unref?.();
    });
  }

  /** One of those that are going goes no more, and whoever sent it hears what became of it. */
  #ends(one: Going, outcome: Outcome | undefined): void {
    this.going = this.going.filter((other) => other !== one);
    const held = this.#says.get(one);
    this.#says.delete(one);
    held?.ends(outcome);
  }

  /** Its page is closed: what it said of the last one was read. */
  closes(): void {
    [this.shows, this.last] = [undefined, undefined];
  }

  /** Lets go of one that did not go. Those that waited for it go on. */
  drop(unsent: Unsent): void {
    this.unsent = this.unsent.filter((one) => one !== unsent);
    if (unsent === this.holds) this.holds = undefined;
    this.#tells();
    void this.#goes();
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

  /** Nothing lies here any more, and nothing will. What waited to be said is not said. */
  ends(): void {
    [this.isOver, this.draft, this.unsent, this.holds, this.last, this.asked] = [true, BLANK, [], undefined, undefined, undefined];
    this.answers.clear();
    this.forms.clear();
    for (const one of this.going.filter(({ left }) => !left)) this.#ends(one, undefined);
    this.going = [];
    this.without();
  }

  /** All that is not said yet, or is not known to be: of one that has left nobody knows until its home has answered. */
  held(): Unsent[] {
    const lies = [...this.going, { draft: this.draft, left: false }].filter(({ draft }) => !isBlank(draft));
    return [...lies.map(({ draft, left }) => (left ? unknown(draft) : { draft, why: EARLIER })), ...this.unsent];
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
  readonly #reach: Reach;

  /** `live` says whether the home is in reach as the application begins. */
  constructor(kernel: Pick<Kernel, "draft">, live = true) {
    this.#kernel = kernel;
    this.#reach = { live, turns: 0, waiting: [] };
  }

  /** The home is in reach, or out of it, and may have begun again since: what waited for it is said now. */
  reach(live: boolean, restarted: boolean): void {
    const reach = this.#reach;
    if (!live || restarted) reach.turns++;
    const changed = reach.live !== live;
    reach.live = live;
    for (const told of reach.waiting.splice(0)) told();
    if (changed) for (const desk of this.#desks.values()) desk.shows?.();
  }

  /** Takes up what the host held. Another release of the application may have written it, in a way this one does not read. */
  restore(held: string): void {
    this.#given = held;
    const drafts = read(held).map(([thread, text, aside, left]) => ({ thread, left, draft: { text, aside, files: [] } as Draft }));
    for (const { draft } of drafts) written.set(draft, ++writes);
    // What was written last is written on, and what else there is of its thread lies apart. One that had left says so wherever it lies.
    for (const { thread, left, draft } of drafts.reverse()) {
      const desk = this.at(thread);
      if (desk.gives(left ? unknown(draft) : { draft, why: EARLIER }) && left) desk.last = { why: UNKNOWN };
    }
  }

  /** The desk of `thread`. */
  at(thread: string): Desk {
    const desk = this.#desks.get(thread) ?? new Desk(() => this.#hold(), this.#reach);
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
    const all = [...this.#desks].flatMap(([thread, desk]) => desk.held().map(({ draft, lost }) => ({ thread, draft, lost }))).filter(({ draft }) => draft.text !== "");
    all.sort((one, other) => (written.get(one.draft) ?? 0) - (written.get(other.draft) ?? 0));
    const held = all.map(({ thread, draft, lost }): Held => (lost ? [thread, draft.text, draft.aside, true] : [thread, draft.text, draft.aside]));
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

/** A draft as the host holds it: its thread, its words, whether they are for the person's own Aqua alone, and of one that had left, that nobody knows whether it was sent. */
type Held = [thread: string, text: string, aside: boolean, left?: true];

function read(held: string): Held[] {
  try {
    const all: unknown = JSON.parse(held);
    return Array.isArray(all) ? all.filter((one): one is Held => Array.isArray(one) && (one.length === 3 || (one.length === 4 && one[3] === true)) && typeof one[0] === "string" && typeof one[1] === "string" && typeof one[2] === "boolean") : [];
  } catch {
    return [];
  }
}
