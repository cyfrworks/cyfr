// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// One thread: what was said in it, the cards placed there, what its Aqua
// is doing, and what a person does there. All of it is the home's: a page
// that opens reads it from the home, and one that fell behind reads it anew.

import { fromBase64, joined } from "./blobs.ts";
import { messageSendHasWords } from "./gen/message.ts";
import type { Attachment, MessageAttachmentAnswer, Pointing } from "./gen/message.ts";
import type { Attached, Author, PlacedCard, ThreadEvent, TurnChange } from "./gen/thread.ts";
import { type FileOf, type Kernel, Refused } from "./kernel.ts";
import { told } from "./refusals.ts";
import { stopped } from "./stopped.ts";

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

/** What stands at a place in the thread. Of a card that is that it was put there: the card itself is read of the home by whoever draws it. */
export type Item = { place: number } & ({ said: Said } | { card: PlacedCard });

export interface State {
  /** The thread, once it is known: today's is, once something was said in it. */
  thread?: string;
  /** What is in it, by its place. */
  items: Item[];
  /** What the Aqua's turn last became. */
  turn?: TurnChange;
  sending: boolean;
  /** Why the last thing asked was not done. */
  trouble?: string;
  /** Where the last thing said went, where it is not here. */
  elsewhere?: string;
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

/** Whether a thread is one several people sit in. */
export const isShared = (thread: string | undefined): boolean => thread?.startsWith("sth_") === true;

/** The draft the host keeps for this workspace, owned by the composer that wrote it. */
export class Draft {
  #kept: { owner: symbol; text: string } | undefined;
  readonly #kernel: Pick<Kernel, "draft">;

  constructor(kernel: Pick<Kernel, "draft">) {
    this.#kernel = kernel;
  }

  restore(owner: symbol, text: string): void {
    this.#kept = { owner, text };
  }

  edit(owner: symbol, text: string): void {
    this.restore(owner, text);
    this.#kernel.draft(text);
  }

  /** Captures the draft being sent. A later edit replaces it, even if the text is identical. */
  clearOnSend(owner: symbol, text: string): (() => void) | undefined {
    const sent = this.#kept;
    if (sent?.owner !== owner || sent.text !== text) return undefined;
    return () => {
      if (this.#kept !== sent) return;
      this.#kept = undefined;
      this.#kernel.draft("");
    };
  }
}

export class Thread {
  state: State;
  /** Who this page's person is, where it is known: in a shared thread others say things too. */
  me: string | undefined;
  #stop: (() => void) | undefined;
  #live: boolean;
  /** Nobody looks at it any more: what was on its way changes nothing and reads nothing. */
  #ended = false;
  readonly #kernel: Pick<Kernel, "call" | "follow">;
  readonly #changed: (state: State) => void;
  readonly #draft: Draft | undefined;
  readonly #composer = Symbol();

  /** Follows `thread`, or today's once something is said in it. */
  constructor(kernel: Pick<Kernel, "call" | "follow">, changed: (state: State) => void, thread?: string, me?: string, live = true, draft?: Draft) {
    this.state = { items: [], sending: false, ...(thread ? { thread } : {}) };
    this.me = me;
    this.#kernel = kernel;
    this.#changed = changed;
    this.#live = live;
    this.#draft = draft;
    this.#follow();
  }

  /** Reads again when a new session starts, or when a lost reading can resume. */
  reach(live: boolean, restarted: boolean): void {
    if (!restarted && live === this.#live) return;
    this.#live = live;
    if (restarted) {
      this.#stop?.();
      this.#stop = undefined;
      this.#set({ items: [], turn: undefined, trouble: undefined });
    }
    this.#follow();
  }

  get working(): boolean {
    return this.state.turn?.state === "working" || this.state.turn?.state === "waiting";
  }

  /** This is the thread that was meant where none was named. */
  adopt(thread: string): void {
    if (this.state.thread || this.#ended) return;
    this.#set({ thread });
    this.#follow();
  }

  editDraft(text: string): void {
    this.#draft?.edit(this.#composer, text);
  }

  restoreDraft(text: string): void {
    this.#draft?.restore(this.#composer, text);
  }

  /** Says `body` here, with what its person picked out on the thread's canvas, and resolves to the message it became, or nothing where it was not said. */
  async send(body: string, attachments: Attachment[] = [], aside = false, pointing?: Pointing): Promise<string | undefined> {
    if (this.state.sending || !hasMessage(body, attachments)) return undefined;
    attachments = attachments.filter((file) => file.base64.length > 0);
    const clearDraft = this.#draft?.clearOnSend(this.#composer, body);
    this.#set({ sending: true, trouble: undefined, elsewhere: undefined });
    try {
      const { thread } = this.state;
      const { sent } = await this.#kernel.call("message.send", {
        body,
        ...(thread ? { thread } : {}),
        ...(attachments.length > 0 ? { attachments } : {}),
        ...(aside ? { aside } : {}),
        ...(pointing ? { pointing } : {}),
      });
      clearDraft?.();
      if (this.#ended) return sent.message;
      // To one's Aqua alone, it is said in today's thread and answered there: this one holds none of it.
      if (thread !== undefined && sent.thread !== thread) {
        this.#set({ sending: false, elsewhere: "Said to your Aqua alone, in today's thread. It answers there." });
        return sent.message;
      }
      const attached = attachments.map(({ name, media_type, base64 }) => ({ name, media_type, size: sizeOf(base64) }));
      this.#hear({ place: sent.seq, said: { id: sent.message, mine: true, body, ...(attached.length > 0 ? { attachments: attached } : {}) } });
      this.#set({ sending: false, thread: sent.thread });
      this.#follow();
      return sent.message;
    } catch (error) {
      this.#set({ sending: false, trouble: why(error, "That could not be sent.") });
      return undefined;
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
        reread: () => this.#set({ items: [], turn: undefined }),
        end: (reason, message) => {
          this.#stop = undefined;
          if (reason === "session" || reason === "session_changed" || reason === "activation_changed") return this.#set({ items: [], turn: undefined, trouble: undefined });
          this.#set({ trouble: stopped(reason, "this thread", message) });
        },
      },
      { retryActivation: false },
    );
  }

  #apply(event: ThreadEvent, place: number): void {
    if ("turn" in event) return this.#set({ turn: event.turn });
    if ("card" in event) return this.#hear({ place, card: event.card });
    const { id, author, body, at, attachments } = event.message;
    const mine = "person" in author && (!isShared(this.state.thread) || author.person === this.me);
    this.#hear({ place, said: { id, mine, body, author, at, ...(attachments ? { attachments } : {}) } });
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
    for (const name of ["thread", "turn", "trouble", "elsewhere"] as const) if (next[name] === undefined) delete next[name];
    this.state = next as State;
    this.#changed(this.state);
  }
}

/** How many bytes `base64` spells. */
const sizeOf = (base64: string) => Math.floor((base64.replace(/=+$/, "").length * 3) / 4);
