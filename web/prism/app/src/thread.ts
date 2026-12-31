// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// One thread: what was said in it, the tiles placed there, what its Aqua
// is doing, and what a person does there. All of it is the home's: a page
// that opens reads it from the home, and one that fell behind reads it anew.

import { fromBase64, joined } from "./blobs.ts";
import type { Draft, Outcome } from "./drafts.ts";
import { messageSendHasWords } from "./gen/message.ts";
import type { Attachment, MessageAttachmentAnswer } from "./gen/message.ts";
import type { Attached, Author, PlacedTile, ThreadEvent, TurnChange } from "./gen/thread.ts";
import { type FileOf, type Kernel, Refused } from "./kernel.ts";
import { told } from "./refusals.ts";
import { zone } from "./starting.ts";
import { UNOPENED, stopped } from "./stopped.ts";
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

/** A turn that is not over. */
const GOES_ON: readonly TurnChange["state"][] = ["working", "waiting"];

/** Whether it is something an Aqua said. */
const isWord = (item: Item): boolean => "said" in item && item.said.author !== undefined && "aqua" in item.said.author;
const madeAt = (item: Item & ({ said: Said } | { tile: PlacedTile })): number => ("said" in item ? (item.said.at ?? 0) : item.tile.at);

/** Whether a thread is one several people sit in. */
export const isShared = (thread: string | undefined): boolean => thread?.startsWith("sth_") === true;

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

  get working(): boolean {
    return this.state.turn?.state === "working" || this.state.turn?.state === "waiting";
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
    this.#set({ thread });
    this.#follow();
  }

  /** Says `draft` here, or to the person's Aqua alone. */
  async send({ text: body, aside, files, pointing }: Draft): Promise<Outcome> {
    const attachments = files.filter((file) => file.base64.length > 0);
    this.#set({ trouble: undefined });
    try {
      const { thread } = this.state;
      const { sent } = await this.#kernel.call("message.send", {
        body,
        ...(thread ? { thread } : {}),
        ...(attachments.length > 0 ? { attachments } : {}),
        ...(aside ? { aside } : {}),
        ...(pointing ? { pointing } : {}),
        zone: zone(),
      });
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
      return { why: why(error, "That could not be sent.") };
    }
  }

  /** Stops what the Aqua is doing here. */
  async stop(): Promise<void> {
    const { thread } = this.state;
    if (thread) await this.#ask(() => this.#kernel.call("thread.stop", { thread }), "That could not be stopped.");
  }

  /** Nobody looks at it any more. */
  end(): void {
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
          if (reason === "session" || reason === "session_changed" || reason === "activation_changed") return this.#clear({ trouble: undefined });
          if (reason === "refused") return this.#set({ trouble: message ?? UNOPENED, isUnopened: true });
          this.#set({ trouble: stopped(reason, "this thread", message), ...(reason === "revoked" ? { isOver: true } : {}) });
        },
      },
      { retryActivation: false },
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
