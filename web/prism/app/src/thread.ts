// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// One thread: what was said in it, the tiles placed there, what its Aqua
// is doing, and what a person does there. All of it is the home's: a page
// that opens reads it from the home, and one that fell behind reads it anew.
// While the home is out of reach a page that opens shows what the last page
// of its thread had read, as it was: that is kept for as long as the
// application runs, and nowhere else.

import { fromBase64, joined } from "./blobs.ts";
import type { Draft, Outcome, Wording } from "./drafts.ts";
import { messageSendHasWords } from "./gen/message.ts";
import type { Attachment, MessageAttachmentAnswer } from "./gen/message.ts";
import type { Attached, Author, PlacedTile, ThreadEvent, TurnChange } from "./gen/thread.ts";
import { type FileOf, type Kernel, Refused, saysNothing } from "./kernel.ts";
import { told } from "./refusals.ts";
import { zone } from "./starting.ts";
import { UNOPENED, isWithSession, stopped } from "./stopped.ts";
import { givenAt } from "../../shared/src/names.ts";

/** Something said. */
export interface Said {
  id: string;
  /** Whether this page's person said it. */
  mine: boolean;
  body: string;
  author?: Author;
  at?: number;
  attachments?: Attached[];
}

/** What stands at a place in the thread. Of what came of a turn: which one of the crew answered that, where one did, and that it is `unsigned` where it is not known who that was. Of a tile that is that it was put there: the tile itself is read of the home by whoever draws it. A turn that was `stopped` stands where that was, under what it was asked. */
export type Item = { place: number; member?: string; unsigned?: true } & ({ said: Said } | { tile: PlacedTile } | { stopped: true });

export interface State {
  /** The thread, once it is known: today's is, once something was said in it. */
  thread?: string;
  /** What is in it, by its place. */
  items: Item[];
  /** What the Aqua's turn last became. */
  turn?: TurnChange;
  /** Why the last thing asked was not done. */
  trouble?: string;
  /** The home said that the person may read it no more. */
  isOver?: true;
  /** It did not open, for whatever reason. */
  isUnopened?: true;
}

/** What was not done, in a sentence for a person. */
export const why = (error: unknown, otherwise: string): string => (error instanceof Refused ? (told(error.refusal.reason) ?? error.message) : otherwise);

/** The most bytes a file is of that a message carries. */
export const FILE_BYTES = 344_064;

export const hasMessage = (body: string, attachments: readonly Attachment[]): boolean => messageSendHasWords(body) || attachments.some((file) => file.base64.length > 0);

/**
 * The bytes of a file of a message's, read a piece at a time, or nothing
 * once `over` says that nobody waits for them. It never changes, so a home
 * that says it is longer than a message carries, or goes on from where it
 * has been, is not read any further.
 */
export async function attachment(kernel: Pick<Kernel, "call">, file: FileOf, over: () => boolean): Promise<Uint8Array<ArrayBuffer> | undefined> {
  const pieces: Uint8Array[] = [];
  let read = 0;
  for (let from: number | undefined = 0; from !== undefined; ) {
    const start: number = from;
    const { piece }: MessageAttachmentAnswer = await kernel.call("message.attachment", { ...file, ...(start > 0 ? { from: start } : {}) });
    if (over()) return undefined;
    const bytes = fromBase64(piece.base64);
    read += bytes.length;
    const { next, size } = piece;
    if (size > FILE_BYTES || read !== (next ?? size) || (next !== undefined && next <= start)) throw new Error("unreadable");
    pieces.push(bytes);
    from = next;
  }
  return joined(pieces);
}

/** A turn that is not over, or is taken up again once its person has answered. */
const GOES_ON: readonly TurnChange["state"][] = ["working", "waiting", "paused"];

/** Whether it is something an Aqua said. */
const isWord = (item: Item): boolean => "said" in item && item.said.author !== undefined && "aqua" in item.said.author;
const madeAt = (item: Item & ({ said: Said } | { tile: PlacedTile })): number => ("said" in item ? (item.said.at ?? 0) : item.tile.at);

/** Whether a thread is one several people sit in. */
export const isShared = (thread: string | undefined): boolean => thread?.startsWith("sth_") === true;

/**
 * What a refusal says of whether the thing was done, beyond why. Its host took it no more, since the session it was said in is
 * over (`epoch_over`): it never left, and is said in the next (`later`). Or its answer did not come (`uncertain`): it is `lost`,
 * and nobody here knows. Or the home had trouble of its own, or is still at it: that says nothing of the message, and it is
 * asked `again`. All else is the home's word that it was not said.
 */
const became = (error: unknown): { later?: true; lost?: true; again?: true; begun?: true } => {
  if (!(error instanceof Refused)) return {};
  if (error.refusal.reason === "epoch_over") return { later: true };
  if (error.refusal.class === "uncertain") return { lost: true };
  return saysNothing(error.refusal) ? { again: true, ...(error.refusal.reason === "call_in_progress" && { begun: true }) } : {};
};

/** What a page of a thread had read as it was left, with how its turns stood. */
interface Read {
  state: State;
  changes: { place: number; turn: TurnChange; begun: number }[];
  last: number;
}
/** What was read of each thread, for each home's kernel: a page that opens out of reach shows it. The thread that was left last is the last of them. */
const READ = new WeakMap<object, Map<string, Read>>();
/** Of how many threads that is kept: those that were left last. */
const MOST_READ = 24;

/** The home began again: what was read of its threads is of before, and no page shows it. */
export const forgets = (kernel: object): void => void READ.delete(kernel);

export class Thread {
  state: State;
  /** Who this page's person is, where it is known: in a shared thread others say things too. */
  me: string | undefined;
  #stop: (() => void) | undefined;
  #live: boolean;
  /** Nobody looks at it any more: what was on its way changes nothing and reads nothing. */
  #ended = false;
  /** How each of its turns changed last, at its place, and when it was begun. The home says no more of them to whoever reads the thread anew. */
  #changes: { place: number; turn: TurnChange; begun: number }[] = [];
  readonly #kernel: Pick<Kernel, "call" | "follow">;
  readonly #changed: (state: State) => void;

  /** Follows `thread`, or today's once something is said in it. */
  constructor(kernel: Pick<Kernel, "call" | "follow">, changed: (state: State) => void, thread?: string, me?: string, live = true) {
    this.state = { items: [], ...(thread ? { thread } : {}) };
    this.me = me;
    this.#kernel = kernel;
    this.#changed = changed;
    this.#live = live;
    const read = thread === undefined ? undefined : this.#read(thread);
    if (read) [this.state, this.#changes, this.last] = [read.state, read.changes, read.last];
    this.#follow();
  }

  /** Reads again when a new session starts, or when a lost reading can resume. */
  reach(live: boolean, restarted: boolean): void {
    if (!restarted && live === this.#live) return;
    this.#live = live;
    if (restarted) {
      this.#stop?.();
      this.#stop = undefined;
      this.#clear({ trouble: undefined });
    }
    this.#follow();
  }

  /** Whether a turn goes on here, which can be stopped. */
  get working(): boolean {
    return this.state.turn?.state === "working" || this.state.turn?.state === "waiting";
  }

  /** The turn here that waits for its person’s answer, be it over but for that or not: the one that goes on, or else the last that was left so, whatever was answered after it. */
  get waits(): TurnChange | undefined {
    const { turn } = this.state;
    if (this.working) return turn?.state === "waiting" ? turn : undefined;
    return this.#changes.findLast(({ turn: { state } }) => state === "paused")?.turn;
  }

  /** What became of the turn that answers what was said at `said`: the first that was begun since. Another may be asked and answered while that one waits for its person. */
  answering(said: number): TurnChange | undefined {
    const since = this.#changes.filter(({ begun }) => begun >= said);
    return since.toSorted((one, other) => one.begun - other.begun)[0]?.turn;
  }

  /** How far its stream has said it. What a send answers is no part of that: what others said before it may be on its way still. */
  last = 0;

  /** This is the thread that was meant where none was named. */
  adopt(thread: string): void {
    if (this.state.thread || this.#ended) return;
    const read = this.#read(thread);
    if (read) [this.#changes, this.last] = [read.changes, read.last];
    this.#set(read?.state ?? { thread });
    this.#follow();
  }

  /** What the last page of `thread` had read, while the home is out of reach. In reach it is read from the home. */
  #read(thread: string): Read | undefined {
    return this.#live ? undefined : READ.get(this.#kernel)?.get(thread);
  }

  /** What `draft` is said as here, or to the person's Aqua alone: to the thread this is now, by the clock as it stands now. Whoever says it again says this. */
  says({ text: body, aside, files, pointing }: Draft): Wording {
    const { thread } = this.state;
    const attachments = files.filter((file) => file.base64.length > 0);
    return { body, ...(thread ? { thread } : {}), ...(attachments.length > 0 ? { attachments } : {}), ...(aside ? { aside } : {}), ...(pointing ? { pointing } : {}), zone: zone() };
  }

  /** Says it, under `key`: said again under it, the home says it once. */
  async send(said: Wording, key?: string): Promise<Outcome> {
    const { body, thread, attachments = [] } = said;
    this.#set({ trouble: undefined });
    try {
      const { sent } = await this.#kernel.call("message.send", said, key);
      // To one's Aqua alone, it is said in today's thread and answered there: this one holds none of it.
      if (thread !== undefined && sent.thread !== thread) return { message: sent.message, asked: { message: sent.message, thread: sent.thread } };
      if (this.#ended) return { message: sent.message };
      const attached = attachments.map(({ name, media_type, base64 }) => ({ name, media_type, size: sizeOf(base64) }));
      // The thread may have said it already, as the home has it, and else does soon: when it was said is the home's to say.
      if (!this.state.items.some(({ place }) => place === sent.seq)) this.#hear({ place: sent.seq, said: { id: sent.message, mine: true, body, ...(attached.length > 0 ? { attachments: attached } : {}) } });
      this.#set({ thread: sent.thread });
      this.#follow();
      return { message: sent.message };
    } catch (error) {
      return { why: why(error, "That could not be sent."), ...became(error) };
    }
  }

  /** Stops what the Aqua is doing here. */
  async stop(): Promise<void> {
    const { thread } = this.state;
    if (thread) await this.#ask(() => this.#kernel.call("thread.stop", { thread }), "That could not be stopped.");
  }

  /** Nobody looks at it any more. What it had read is kept for the page that opens it next, unless its person may read it no more. */
  end(): void {
    const { thread, isOver, isUnopened } = this.state;
    if (thread !== undefined) {
      const read = READ.get(this.#kernel) ?? new Map<string, Read>();
      READ.set(this.#kernel, read);
      if (isOver || isUnopened || this.state.items.length > 0) read.delete(thread);
      if (!isOver && !isUnopened && this.state.items.length > 0) {
        // Why the last thing was not done was said to whoever was there.
        const { trouble: _, ...state } = this.state;
        read.set(thread, { state, changes: this.#changes, last: this.last });
        for (const oldest of [...read.keys()].slice(0, -MOST_READ)) read.delete(oldest);
      }
    }
    this.#ended = true;
    this.#stop?.();
    this.#stop = undefined;
  }

  async #ask(does: () => Promise<unknown>, otherwise: string): Promise<void> {
    this.#set({ trouble: undefined });
    try {
      await does();
    } catch (error) {
      this.#set({ trouble: why(error, otherwise) });
    }
  }

  #follow(): void {
    const { thread } = this.state;
    if (!this.#live || !thread || this.#stop || this.#ended) return;
    this.#stop = this.#kernel.follow(
      "thread.events",
      { thread },
      {
        item: (event, seq) => this.#apply(event, Number(seq)),
        reread: () => this.#clear(),
        end: (reason, message) => {
          this.#stop = undefined;
          if (isWithSession(reason) || reason === "activation_changed") return this.#clear({ trouble: undefined });
          if (reason === "refused") return this.#set({ trouble: message ?? UNOPENED, isUnopened: true });
          this.#set({ trouble: stopped(reason, "this thread", message), ...(reason === "revoked" ? { isOver: true } : {}) });
        },
      },
      { resumes: false },
    );
  }

  #apply(event: ThreadEvent, place: number): void {
    this.last = Math.max(this.last, place);
    // What the home sends of it is its word that the person may read it, whatever it said before.
    if (this.state.isOver || this.state.isUnopened) this.#set({ isOver: undefined, isUnopened: undefined, trouble: undefined });
    if ("turn" in event) return this.#turns(event.turn, place);
    if ("tile" in event) return this.#hear({ place, ...this.#whose({ place, tile: event.tile }), tile: event.tile });
    const { id, author, body, at, attachments } = event.message;
    const mine = "person" in author && (!isShared(this.state.thread) || author.person === this.me);
    const said = { id, mine, body, author, at, ...(attachments ? { attachments } : {}) };
    this.#hear({ place, ...("aqua" in author ? this.#whose({ place, said }) : {}), said });
  }

  /**
   * Whose `item` is, of those who answer here. A turn says its last words with its end, right before it. Of all else the home
   * does not say which turn it came of: it may be any that was begun by then and changed since, or goes on, as one that waits
   * while another is answered. Where those are not all of one, it is nobody's.
   */
  #whose(item: Parameters<typeof madeAt>[0]): { member?: string; unsigned?: true } {
    const { place } = item;
    const next = this.#changes.find((change) => change.place > place);
    const between = () => this.state.items.filter((one) => one.place > place && one.place < (next?.place ?? 0) && isWord(one)).length;
    const isLast = "said" in item && next?.turn.state === "answered" && between() === next.place - place - 1;
    const of = isLast ? [next] : this.#changes.filter((change) => change.begun <= madeAt(item) && (change.place > place || GOES_ON.includes(change.turn.state)));
    const [who, ...others] = new Set(of.map(({ turn }) => turn.member));
    if (of.length === 0 || others.length > 0) return { unsigned: true };
    return who === undefined ? {} : { member: who };
  }

  #turns(turn: TurnChange, place: number): void {
    const begun = givenAt(turn.id);
    this.#changes = [...this.#changes.filter((change) => change.turn.id !== turn.id), { place, turn, begun }].sort((one, other) => one.place - other.place);
    const items = this.state.items.map((item) => {
      // What was there before the turn is none of its.
      if ("stopped" in item || madeAt(item) < begun || !("tile" in item || isWord(item))) return item;
      const { member, unsigned, ...is } = item;
      const of = this.#whose(item);
      // What was signed rightly is the thing it was, and is not drawn anew.
      return of.unsigned !== unsigned || of.member !== member ? ({ ...is, ...of } as Item) : item;
    });
    this.#set({ turn: this.#changes.at(-1)?.turn ?? turn, items });
    if (turn.state === "stopped") this.#hear({ place, stopped: true, ...(turn.member !== undefined && { member: turn.member }) });
  }

  /** Nothing is held of it any more: it is read from its start. */
  #clear(change: { trouble?: undefined } = {}): void {
    this.#changes = [];
    this.last = 0;
    this.#set({ items: [], turn: undefined, ...change });
  }

  /** What is heard again stands where it stood, as it is now. */
  #hear(item: Item): void {
    const { items } = this.state;
    const at = items.findLastIndex(({ place }) => place <= item.place);
    this.#set({ items: items[at]?.place === item.place ? items.with(at, item) : items.toSpliced(at + 1, 0, item) });
  }

  #set(change: { [Key in keyof State]?: State[Key] | undefined }): void {
    if (this.#ended) return;
    const next = { ...this.state, ...change };
    for (const name of ["thread", "turn", "trouble", "isOver", "isUnopened"] as const) if (next[name] === undefined) delete next[name];
    this.state = next as State;
    this.#changed(this.state);
  }
}

/** How many bytes `base64` spells. */
const sizeOf = (base64: string) => Math.floor((base64.replace(/=+$/, "").length * 3) / 4);
