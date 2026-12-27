// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The application's one way out: the port the kernel hands it. It has no
// address to call and no cookie to call with, so every operation, stream
// and frame is asked of the kernel, which carries what it may.

import type { Answer, Args, Operation, Streams } from "./catalog.ts";

/** An asset's bytes, whole. */
export interface AssetBytes {
  media: "glb" | "vrm" | "png" | "jpeg" | "webp" | "ktx2";
  size: number;
  bytes: ArrayBuffer;
}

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

/** A file of a message's: the thread it is in, the message, and its place among that message's files. */
export type FileOf = { thread: string; message: string; index: number };
/** What a person saves: a file of their own, or one of a message's. */
export type Saved = { kind: "file"; path: string } | ({ kind: "attachment" } & FileOf);

/** What a tincture is opened on. */
export interface Subject {
  kind: "run" | "thread" | "schedule" | "entry" | "file";
  id: string;
}

/** What an open frame did, as the kernel read it. */
export type FrameVerb = { frame_id: string } & (
  | { verb: "ready" | "close"; args: Record<string, never> }
  | { verb: "title"; args: { title: string } }
  | { verb: "open"; args: { ref: string; subject?: Subject } }
  | { verb: "settings"; args: { page: string; ref?: string } }
  | { verb: "show"; args: { file: string } }
);

/** Where a frame goes: what covers it is said from its own corner. */
export interface Placing {
  rect: Rect;
  visible: boolean;
  posture?: Posture;
  covered?: Rect[];
}

/** A screen of a desk, or one held in a hand. */
export type Posture = "desk" | "hand";

/** How one of the kernel's own forms ended. */
export interface Filled {
  state: "done" | "signing" | "closed";
}

/** Who hears a stream. */
export interface Listener<Item> {
  /** One item, and its place in the stream. */
  item(item: Item, seq: string): void;
  end(reason: string): void;
}

/** Who follows a stream past what the home replays: `reread` drops what was read, which the stream then says anew. */
export interface Follower<Item> {
  item(item: Item, seq: string): void;
  reread(): void;
  /** It is over, and not for having fallen behind. */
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
  call<Name extends Operation>(op: Name, args: Args<Name>): Promise<Answer<Name>> {
    return this.#ask({ t: "op", op, args, idem: crypto.randomUUID() }) as Promise<Answer<Name>>;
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

  /**
   * Reads a stream for as long as there is one. Fallen behind what the home
   * replays (`gap`), or where the home was started again
   * (`activation_changed`), it is read again from what the home still holds,
   * and its reader is told first. Returns what ends the reading.
   */
  follow<Name extends keyof Streams>(stream: Name, subject: Streams[Name]["subject"], on: Follower<Streams[Name]["item"]>): () => void {
    let stop: () => void;
    let over = false;
    const read = () => {
      stop = this.sub(stream, subject, {
        item: (item, seq) => on.item(item, seq),
        end: (reason) => {
          if (reason !== "gap" && reason !== "activation_changed") return on.end(reason);
          on.reread();
          if (!over) read();
        },
      });
    };
    read();
    return () => {
      over = true;
      stop();
    };
  }

  /** Opens an entry in a frame of the kernel's, on the data `binding` names. Its page is told the `subject` it is opened on, which the home may refuse, and may read nothing more by it. */
  openFrame(entry: string, binding: FrameBinding, subject?: Subject): Promise<Opened> {
    return this.#ask({ t: "open_frame", entry, binding, ...(subject ? { subject } : {}) }) as Promise<Opened>;
  }

  /** Says where a frame goes. Only its place is the application's to say. */
  placeFrame(frameId: string, placing: Placing): void {
    this.#post({ t: "place_frame", frame_id: frameId, ...placing });
  }

  closeFrame(frameId: string): void {
    this.#post({ t: "close_frame", frame_id: frameId });
  }

  /** Asks for an asset of a thread's canvas by its hash. The host reads it of the home, and hands over the whole once it has checked it. */
  asset(thread: string, blob: string, called?: AbortSignal): Promise<AssetBytes> {
    return this.#ask({ t: "asset", thread, blob }, called) as Promise<AssetBytes>;
  }

  /** Asks the kernel for one of its own forms. The application learns only how it ended. */
  form(act: "secret_form" | "pair_form" | "share_form"): Promise<Filled> {
    return this.#ask({ t: "host", act }) as Promise<Filled>;
  }

  /** Asks to open a web page in a tab of its own, which its person allows in the kernel's bar. Resolves to whether they did. */
  async openLink(url: string): Promise<boolean> {
    return "opened" in ((await this.#ask({ t: "host", act: "open_link", arg: url })) as object);
  }

  /** Asks to copy plain text, which its person allows in the kernel's bar. Resolves to whether they did. */
  async copy(text: string): Promise<boolean> {
    return "copied" in ((await this.#ask({ t: "host", act: "copy", arg: text })) as object);
  }

  /** Asks to save a file, which its person allows in the kernel's bar. The kernel reads it of the home itself. Resolves to whether they did. */
  async download(file: Saved): Promise<boolean> {
    return "saved" in ((await this.#ask({ t: "host", act: "download", arg: file })) as object);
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
        stream.on.item(data.data, String(data.seq));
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

  /**
   * Asks the kernel for something, by a number of its own. Where `called`
   * calls it off while it waits, the kernel is told to cancel it, nothing
   * answers that, and whoever asked is refused here.
   */
  #ask(message: Held, called?: AbortSignal): Promise<unknown> {
    const id = this.#next++;
    return new Promise((resolve, reject) => {
      const off = () => {
        if (!this.#asked.delete(id)) return;
        this.#post({ t: "cancel", id });
        reject(new Refused({ class: "cancelled", reason: "cancelled", message: "That was called off.", stage: "application" }));
      };
      if (called?.aborted) return reject(new Refused({ class: "cancelled", reason: "cancelled", message: "That was called off.", stage: "application" }));
      this.#asked.set(id, { resolve, reject });
      this.#post({ ...message, id });
      called?.addEventListener("abort", off, { once: true });
    });
  }
}
