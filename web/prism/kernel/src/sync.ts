// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The one socket to the home, `/sync`: calls and their answers, streams
// with their credit and cursors, the frames of open tinctures, and the
// home's word that the session is over. The home writes on three lanes:
// lane 0 (`system`) carries the cards and needs no credit, and lanes 1
// (`interactive`) and 2 (`bulk`) send each item against credit the reader
// gave. A socket that closes or falls silent is opened again, and what was
// asked is asked again as it was, lane 0 first.

import { utf8 } from "./bytes.ts";
import { type Call, type Rejection, readRejection } from "./wire/rejection.ts";

export interface Socket {
  send(text: string): void;
  close(): void;
}

/** What a socket tells whoever opened it. */
export interface Heard {
  open(): void;
  message(data: unknown): void;
  close(): void;
}

/** Opens a socket to the home. */
export type Dial = (heard: Heard) => Socket;

export interface Clock {
  after(ms: number, run: () => void): unknown;
  cancel(timer: unknown): void;
}

/** What a session's kernel is told first. */
export interface Ready {
  activation: string;
  session_expires: number;
  /** The bundle the application loads from. */
  app: string;
}

export interface Hooks {
  ready(ready: Ready): void;
  /** The session is over, or there is none. */
  revoke(reason: string): void;
  connected(is: boolean): void;
  frame(frameId: string, msg: unknown): void;
}

export type Outcome = { ok: unknown } | { refusal: Rejection };
export type Seq = string | number;

/** Who hears a stream. */
export interface Listener {
  ev(seq: Seq, data: unknown): void;
  end(reason: string): void;
}

interface Asked {
  call: Call;
  done: (outcome: Outcome) => void;
  /** The home answers it once: sent, it is never sent again. */
  once: boolean;
  sent: boolean;
}

interface Stream {
  stream: string;
  args: unknown;
  cursor?: Seq;
  /** What the home may still send on lane 1 or 2. Lane 0 has none and needs none. */
  credit?: number;
  on: Listener;
}

/** The most a text frame of `/sync` holds. */
export const FRAME_BYTES = 256 * 1024;
/** How long nothing may come in before the socket is taken for gone. */
export const SILENCE_MS = 10_000;
const FIRST_RETRY_MS = 250;
const LAST_RETRY_MS = 8_000;

/** A refusal of the kernel's own, before the home was asked. */
export function refused(cls: Rejection["class"] & string, reason: string, message: string): Rejection {
  return { class: cls, reason, message, stage: "surface" } as Rejection;
}

const isObject = (value: unknown): value is Record<string, unknown> =>
  typeof value === "object" && value !== null && !Array.isArray(value);

export class Sync {
  #socket: Socket | undefined;
  #ready = false;
  #stopped = true;
  #activation: string | undefined;
  #next = 1;
  #retry = FIRST_RETRY_MS;
  #silence: unknown;
  #again: unknown;
  readonly #calls = new Map<number, Asked>();
  readonly #streams = new Map<number, Stream>();
  readonly #dial: Dial;
  readonly #hooks: Hooks;
  readonly #clock: Clock;
  readonly #random: () => number;

  constructor(dial: Dial, hooks: Hooks, clock: Clock, random: () => number = Math.random) {
    this.#dial = dial;
    this.#hooks = hooks;
    this.#clock = clock;
    this.#random = random;
  }

  /** Opens the socket, and keeps one open until `stop` or the home's revoke. */
  start(): void {
    if (!this.#stopped) return;
    this.#stopped = false;
    this.#connect();
  }

  /** Ends every stream and call, and opens nothing again. */
  stop(reason: string): void {
    this.#stopped = true;
    this.#drop();
    for (const [id, stream] of [...this.#streams]) {
      this.#streams.delete(id);
      stream.on.end(reason);
    }
    for (const [id, { done }] of [...this.#calls]) {
      this.#calls.delete(id);
      done({ refusal: refused("unauthenticated", reason, "You are signed out.") });
    }
  }

  /**
   * Makes a call, and makes it again over a new socket until it is answered.
   * One the home answers `once` only is sent a single time: when its answer
   * is lost with the socket, it resolves as uncertain.
   */
  call(op: string, args: object, idem: string, confirmation?: string, once = false): Promise<Outcome> {
    const call: Call = { t: "call", id: this.#next++, op, args, idem, ...(confirmation ? { confirmation } : {}) };
    if (utf8(JSON.stringify(call)).length > FRAME_BYTES) {
      return Promise.resolve({ refusal: refused("invalid_argument", "too_large", "That is more than one request holds.") });
    }
    return new Promise((done) => {
      const asked: Asked = { call, done, once, sent: false };
      this.#calls.set(call.id, asked);
      if (this.#ready) this.#ask(asked);
    });
  }

  /** Opens a stream. With no `credit` it is one of lane 0, which needs none. */
  sub(stream: string, args: unknown, on: Listener, credit?: number, cursor?: Seq): number {
    const id = this.#next++;
    const held: Stream = { stream, args, on };
    if (credit !== undefined) held.credit = credit;
    if (cursor !== undefined) held.cursor = cursor;
    this.#streams.set(id, held);
    if (this.#ready) this.#subscribe(id, held);
    return id;
  }

  unsub(id: number): void {
    if (this.#streams.delete(id) && this.#ready) this.#send({ t: "unsub", id });
  }

  credit(id: number, n: number): void {
    const stream = this.#streams.get(id);
    if (stream?.credit === undefined) return;
    stream.credit += n;
    if (this.#ready) this.#send({ t: "credit", id, n });
  }

  /** Carries a frame's message to the home. False when it was not sent. */
  frame(frameId: string, msg: unknown): boolean {
    const frame = { t: "frame", frame_id: frameId, msg };
    if (!this.#ready || utf8(JSON.stringify(frame)).length > FRAME_BYTES) return false;
    this.#send(frame);
    return true;
  }

  #connect(): void {
    const socket: Socket = this.#dial({
      open: () => {
        if (socket !== this.#socket) return;
        this.#heard();
        socket.send(JSON.stringify({ t: "hello", v: 1, ...(this.#activation ? { resume: this.#activation } : {}) }));
      },
      message: (data) => {
        if (socket !== this.#socket) return;
        this.#heard();
        if (typeof data === "string") this.#read(data);
      },
      close: () => {
        if (socket === this.#socket) this.#lost();
      },
    });
    this.#socket = socket;
    // One that never opens is given up as one that fell silent is.
    this.#heard();
  }

  #heard(): void {
    this.#clock.cancel(this.#silence);
    this.#silence = this.#clock.after(SILENCE_MS, () => this.#lost());
  }

  #drop(): void {
    this.#clock.cancel(this.#silence);
    this.#clock.cancel(this.#again);
    const socket = this.#socket;
    this.#socket = undefined;
    this.#ready = false;
    socket?.close();
  }

  #lost(): void {
    this.#drop();
    for (const [id, asked] of [...this.#calls]) {
      if (!asked.once || !asked.sent) continue;
      this.#calls.delete(id);
      asked.done({ refusal: refused("uncertain", "answer_lost", "Your CYFR's answer was lost: this may or may not have been done.") });
    }
    this.#hooks.connected(false);
    if (this.#stopped) return;
    // Between half the wait and all of it: kernels a home dropped together do not all come back at once.
    this.#again = this.#clock.after(this.#retry * (0.5 + this.#random() / 2), () => this.#connect());
    this.#retry = Math.min(this.#retry * 2, LAST_RETRY_MS);
  }

  #ask(asked: Asked): void {
    asked.sent = true;
    this.#send(asked.call);
  }

  #send(frame: object): void {
    this.#socket?.send(JSON.stringify(frame));
  }

  #subscribe(id: number, { stream, args, cursor, credit }: Stream): void {
    this.#send({
      t: "sub",
      id,
      stream,
      args,
      ...(cursor === undefined ? {} : { cursor }),
      ...(credit === undefined ? {} : { credit }),
    });
  }

  #read(text: string): void {
    let frame: unknown;
    try {
      frame = JSON.parse(text);
    } catch {
      return;
    }
    if (!isObject(frame)) return;
    const id = typeof frame.id === "number" ? frame.id : -1;
    switch (frame.t) {
      case "ready": {
        const { activation, session_expires, app } = frame;
        if (typeof activation !== "string" || typeof session_expires !== "number" || typeof app !== "string") return;
        this.#activation = activation;
        this.#ready = true;
        this.#retry = FIRST_RETRY_MS;
        this.#hooks.connected(true);
        const streams = [...this.#streams];
        for (const [held, stream] of streams) if (stream.credit === undefined) this.#subscribe(held, stream);
        for (const asked of this.#calls.values()) this.#ask(asked);
        for (const [held, stream] of streams) if (stream.credit !== undefined) this.#subscribe(held, stream);
        this.#hooks.ready({ activation, session_expires, app });
        return;
      }
      case "ping":
        this.#send({ t: "pong" });
        return;
      case "ev": {
        const stream = this.#streams.get(id);
        const seq = frame.seq;
        if (!stream || (typeof seq !== "string" && typeof seq !== "number")) return;
        if (stream.credit === 0) {
          // The home sends against credit alone. What comes past it is not the stream as it was asked for.
          this.unsub(id);
          return stream.on.end("gap");
        }
        if (stream.credit !== undefined) stream.credit--;
        stream.cursor = seq;
        stream.on.ev(seq, frame.data);
        return;
      }
      case "end": {
        const stream = this.#streams.get(id);
        if (!stream) return;
        this.#streams.delete(id);
        stream.on.end(typeof frame.reason === "string" ? frame.reason : "ended");
        return;
      }
      case "ret": {
        const asked = this.#calls.get(id);
        if (!asked) return;
        this.#calls.delete(id);
        const refusal = readRejection(frame.refusal);
        if ("ok" in frame && !("refusal" in frame)) asked.done({ ok: frame.ok });
        else asked.done({ refusal: refusal ?? refused("corrupt", "unreadable_answer", "The answer could not be read.") });
        return;
      }
      case "frame":
        if (typeof frame.frame_id === "string") this.#hooks.frame(frame.frame_id, frame.msg);
        return;
      case "revoke": {
        const reason = typeof frame.reason === "string" ? frame.reason : "revoked";
        // The session is over before anything that ends with it is told so:
        // what hears a stream or a call end finds no session to act in.
        this.#stopped = true;
        this.#drop();
        this.#hooks.connected(false);
        this.#hooks.revoke(reason);
        this.stop(reason);
        return;
      }
    }
  }
}
