// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// One thread: what was said in it, what its Aqua is doing, and the two
// things a person does there, say something and stop.

import type { ThreadEvent, TurnChange } from "./gen/thread.ts";
import { type Kernel, Refused } from "./kernel.ts";

export interface Said {
  id: string;
  mine: boolean;
  body: string;
}

export interface State {
  /** The thread, once the first message made it known. */
  thread?: string;
  said: Said[];
  /** What the Aqua's turn last became. */
  turn?: TurnChange;
  sending: boolean;
  /** Why the last thing asked was not done. */
  trouble?: string;
}

const working = (turn: TurnChange | undefined) => turn?.state === "working" || turn?.state === "waiting";

export class Thread {
  state: State = { said: [], sending: false };
  #unsub: (() => void) | undefined;
  readonly #kernel: Pick<Kernel, "call" | "sub">;
  readonly #changed: (state: State) => void;

  constructor(kernel: Pick<Kernel, "call" | "sub">, changed: (state: State) => void) {
    this.#kernel = kernel;
    this.#changed = changed;
  }

  get working(): boolean {
    return working(this.state.turn);
  }

  /** Says `body` in the thread: today's, until one is known. */
  async send(body: string): Promise<void> {
    if (this.state.sending || body.trim() === "") return;
    this.#set({ sending: true, trouble: undefined });
    try {
      const { thread } = this.state;
      const { sent } = await this.#kernel.call("message.send", { body, ...(thread ? { thread } : {}) });
      this.#hear({ id: sent.message, mine: true, body });
      this.#set({ sending: false, thread: sent.thread });
      // What follows the message is read from the stream, from the message on.
      if (!this.#unsub) this.#read(sent.thread, String(sent.seq));
    } catch (why) {
      this.#set({ sending: false, trouble: why instanceof Refused ? why.message : "That could not be sent." });
    }
  }

  /** Stops what the Aqua is doing here. */
  async stop(): Promise<void> {
    const { thread } = this.state;
    if (!thread) return;
    try {
      await this.#kernel.call("thread.stop", { thread });
    } catch (why) {
      this.#set({ trouble: why instanceof Refused ? why.message : "That could not be stopped." });
    }
  }

  #read(thread: string, cursor?: string): void {
    this.#unsub = this.#kernel.sub(
      "thread.events",
      { thread },
      {
        item: (event) => this.#apply(event),
        end: (reason) => {
          this.#unsub = undefined;
          // Past what the home replays: read on from now.
          if (reason === "gap") this.#read(thread);
        },
      },
      cursor,
    );
  }

  #apply(event: ThreadEvent): void {
    if ("message" in event) {
      const { id, author, body } = event.message;
      this.#hear({ id, mine: "person" in author, body });
    } else if ("turn" in event) {
      this.#set({ turn: event.turn });
    }
  }

  /** A message is shown once, however often it is heard. */
  #hear(said: Said): void {
    if (this.state.said.some(({ id }) => id === said.id)) return;
    this.#set({ said: [...this.state.said, said] });
  }

  #set(change: { [Key in keyof State]?: State[Key] | undefined }): void {
    const next: Record<string, unknown> = { ...this.state, ...change };
    for (const [name, value] of Object.entries(next)) if (value === undefined) delete next[name];
    this.state = next as unknown as State;
    this.#changed(this.state);
  }
}
