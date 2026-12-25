// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The application's one way out: the port the kernel hands it. It has no
// address to call and no cookie to call with, so every operation, stream
// and frame is asked of the kernel, which carries what it may.

import type * as channel from "./gen/channel.ts";
import type * as frame from "./gen/frame.ts";
import type * as message from "./gen/message.ts";
import type * as run from "./gen/run.ts";
import type * as system from "./gen/system.ts";
import type * as thread from "./gen/thread.ts";
import type * as vault from "./gen/vault.ts";

export type Operations = channel.Operations &
  frame.Operations &
  message.Operations &
  run.Operations &
  system.Operations &
  thread.Operations &
  vault.Operations;
export type Streams = channel.Streams &
  frame.Streams &
  message.Streams &
  run.Streams &
  system.Streams &
  thread.Streams &
  vault.Streams;

/** Why something was not done, as the home or the kernel said it. */
export interface Refusal {
  class: string;
  reason: string;
  /** A sentence for a person. */
  message: string;
  stage: string;
}

export class Refused extends Error {
  readonly refusal: Refusal;

  constructor(refusal: Refusal) {
    super(refusal.message);
    this.name = "Refused";
    this.refusal = refusal;
  }
}

export interface Rect {
  x: number;
  y: number;
  width: number;
  height: number;
}

/** What a frame's data is: the tincture's own, a thread of the person's, or a shared thread. */
export type FrameBinding = "tincture" | { thread: string } | { shared: string };

/** A frame the kernel opened beside the application. */
export interface Opened {
  frame_id: string;
  entry: string;
  title: string;
}

export type FrameVerb = { frame_id: string; verb: "ready" | "title" | "close"; args: Record<string, unknown> };

/** Who hears a stream. */
export interface Listener<Item> {
  item(item: Item): void;
  end(reason: string): void;
}

export interface Told {
  /** That the kernel shows a card, and how many wait. Never what one says. */
  sysState(open: boolean, waiting: number): void;
  frameVerb(verb: FrameVerb): void;
}

/** What a stream may still be sent before the application grants more. */
export const CREDIT = 64;

type Held = Record<string, unknown>;
const isObject = (value: unknown): value is Held => typeof value === "object" && value !== null && !Array.isArray(value);

export class Kernel {
  #next = 1;
  readonly #asked = new Map<number, { resolve(answer: unknown): void; reject(why: Refused): void }>();
  readonly #streams = new Map<number, { on: Listener<unknown>; unspent: number }>();
  readonly #post: (message: object) => void;
  readonly #told: Told;

  constructor(post: (message: object) => void, told: Told) {
    this.#post = post;
    this.#told = told;
  }

  /** Calls an operation. Rejects with `Refused` when it was not done. */
  call<Name extends keyof Operations>(op: Name, args: Operations[Name]["args"]): Promise<Operations[Name]["answer"]> {
    return this.#ask({ t: "op", op, args, idem: crypto.randomUUID() }) as Promise<Operations[Name]["answer"]>;
  }

  /** Reads a stream, after `cursor` when one is given. Returns what ends the reading. */
  sub<Name extends keyof Streams>(
    stream: Name,
    subject: Streams[Name]["subject"],
    on: Listener<Streams[Name]["item"]>,
    cursor?: string,
  ): () => void {
    const id = this.#next++;
    this.#streams.set(id, { on: on as Listener<unknown>, unspent: CREDIT });
    this.#post({ t: "sub", id, stream, args: subject, credit: CREDIT, ...(cursor === undefined ? {} : { cursor }) });
    return () => {
      if (this.#streams.delete(id)) this.#post({ t: "unsub", id });
    };
  }

  /** Opens an entry in a frame of the kernel's, on the data `binding` names. */
  openFrame(entry: string, binding: FrameBinding): Promise<Opened> {
    return this.#ask({ t: "open_frame", entry, binding }) as Promise<Opened>;
  }

  /** Says where a frame goes. Only its place is the application's to say. */
  placeFrame(frameId: string, rect: Rect, visible: boolean): void {
    this.#post({ t: "place_frame", frame_id: frameId, rect, visible });
  }

  closeFrame(frameId: string): void {
    this.#post({ t: "close_frame", frame_id: frameId });
  }

  /** Asks the kernel for one of its own forms. The application learns only how it ended. */
  form(act: "secret_form" | "pair_form"): Promise<{ state: "done" | "signing" | "closed" }> {
    return this.#ask({ t: "host", act }) as Promise<{ state: "done" | "signing" | "closed" }>;
  }

  /** One message of the kernel's. */
  heard(data: unknown): void {
    if (!isObject(data)) return;
    const id = typeof data.id === "number" ? data.id : -1;
    switch (data.t) {
      case "ret": {
        const asked = this.#asked.get(id);
        this.#asked.delete(id);
        if ("refusal" in data) asked?.reject(new Refused(data.refusal as Refusal));
        else asked?.resolve(data.ok);
        return;
      }
      case "ev": {
        const stream = this.#streams.get(id);
        if (!stream) return;
        if (--stream.unspent <= CREDIT / 2) {
          this.#post({ t: "credit", id, n: CREDIT - stream.unspent });
          stream.unspent = CREDIT;
        }
        stream.on.item(data.data);
        return;
      }
      case "end": {
        const stream = this.#streams.get(id);
        this.#streams.delete(id);
        stream?.on.end(String(data.reason));
        return;
      }
      case "sys_state":
        return this.#told.sysState(data.open === true, Number(data.waiting) || 0);
      case "frame_verb":
        return this.#told.frameVerb(data as FrameVerb);
    }
  }

  #ask(message: Held): Promise<unknown> {
    const id = this.#next++;
    return new Promise((resolve, reject) => {
      this.#asked.set(id, { resolve, reject });
      this.#post({ ...message, id });
    });
  }
}
