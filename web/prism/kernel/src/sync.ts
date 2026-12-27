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
import { CATALOG_DIGEST } from "./gen/catalog_digest.ts";
import { count, isObject, place } from "./wire/port.ts";
import { type Call, type Rejection, readRejection, uuidv7 } from "./wire/rejection.ts";

export type Socket = { send(text: string): void; close(): void };
/** What a socket tells whoever opened it. */
export type Heard = { open(): void; message(data: unknown): void; close(): void };
/** Opens a socket to the home. */
export type Dial = (heard: Heard) => Socket;
export type Clock = { after(ms: number, run: () => void): unknown; cancel(timer: unknown): void };

/** What a session's kernel is told first. `app` is the bundle the application loads from. */
export type Ready = { activation: string; session_id: string; session_expires: number; app: string };

export interface Hooks {
  ready(ready: Ready): void;
  /** The session is over, or there is none. As `session_changed` it gave way to another, which `ready` tells of next. As `mismatch` the home is of another wire catalog, and of the release it names. */
  revoke(reason: string, release?: unknown): void;
  connected(is: boolean): void;
  frame(frameId: string, msg: unknown): void;
  /** Makes a call at the home's own door for one, for what the socket does not hold, once the home on that socket is known. Nothing when it was not reached. */
  post(path: string, body: string, headers: Record<string, string>): Promise<Posted | undefined>;
}
/** What a door of the home's answered. */
export type Posted = { ok: boolean; json(): Promise<unknown> };

export type Outcome = { ok: unknown } | { refusal: Rejection };
export type Seq = string | number;

/** Who hears a stream. */
export type Listener = { ev(seq: Seq, data: unknown): void; end(reason: string): void };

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
/** The most the door for a call takes, of its body. */
const CALL_BYTES = 1024 * 1024;
/** How long nothing may come in before the socket is taken for gone. */
export const SILENCE_MS = 10_000;
/** The most credit a stream has at once. What the home is given past it, it does not count. */
export const CREDIT = 1024;
const FIRST_RETRY_MS = 250;
const LAST_RETRY_MS = 8_000;

/** A refusal of the kernel's own, before the home was asked. */
export function refused(cls: Rejection["class"] & string, reason: string, message: string): Rejection {
  return { class: cls, reason, message, stage: "surface" } as Rejection;
}

const sessionId = new RegExp(`^ses_${uuidv7}$`);

// JSON writes half of a surrogate pair as an escape of its own, and the home reads no such text.
const HALF = /(?:^|[^\\])(?:\\\\)*\\ud[89a-f]/;

/** `frame` as the text the home takes, or nothing: what JSON has no text for, text no home reads, or more than `most` bytes, which a frame holds. */
function written(frame: object, most = FRAME_BYTES): string | undefined {
  try {
    const text = JSON.stringify(frame);
    return HALF.test(text) || utf8(text).length > most ? undefined : text;
  } catch {
    return undefined;
  }
}
/** Whether the home takes a call, over the socket or at its door, whose body is the arguments alone: one that is kept to be made later is asked this before anything is spent on it. */
export const sendable = ({ args, ...beside }: Call): boolean => written(beside) !== undefined && written(args, CALL_BYTES) !== undefined;
/** Why what was asked is not known to be done, or not to be. */
export const lost = () => refused("uncertain", "answer_lost", "Your CYFR's answer was lost: this may or may not have been done.");
export const unreadable = () => refused("corrupt", "unreadable_answer", "The answer could not be read.");

export class Sync {
  #socket: Socket | undefined;
  #ready = false;
  #stopped = true;
  #activation: string | undefined;
  /** The session the home named last: what is asked and read here is its own. */
  #session: string | undefined;
  #next = 1;
  #retry = FIRST_RETRY_MS;
  #silence: unknown;
  #again: unknown;
  #steady: unknown;
  readonly #calls = new Map<number, Asked>();
  readonly #streams = new Map<number, Stream>();
  readonly #dial: Dial;
  readonly #hooks: Hooks;
  readonly #clock: Clock;
  readonly #random: () => number;

  constructor(dial: Dial, hooks: Hooks, clock: Clock, random: () => number = Math.random) {
    [this.#dial, this.#hooks, this.#clock, this.#random] = [dial, hooks, clock, random];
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
    this.#end(reason);
  }

  /** Ends every stream there is. One that is opened as another ends is not among them. */
  #over(reason: string): void {
    for (const [id, stream] of [...this.#streams]) {
      this.#streams.delete(id);
      stream.on.end(reason);
    }
  }

  /** Ends what the session began. */
  #end(reason: string): void {
    this.#session = undefined;
    this.#over(reason);
    for (const [id, { done }] of [...this.#calls]) {
      this.#calls.delete(id);
      done({ refusal: refused("unauthenticated", reason, "The session this was asked in is over.") });
    }
  }

  /**
   * Makes a call, and makes it again over a new socket until it is answered.
   * One the home answers `once` only is sent a single time: when its answer
   * is lost with the socket, it resolves as uncertain. One that is more
   * than a frame holds is made at the home's door for a call, and waits for
   * the home on the socket to be known as any other does.
   */
  call(op: string, args: object, idem: string, confirmation?: string, once = false): Promise<Outcome> {
    const call: Call = { t: "call", id: this.#next++, op, args, idem, ...(confirmation ? { confirmation } : {}) };
    if (this.#stopped) return Promise.resolve({ refusal: refused("unauthenticated", "no_session", "You are signed out.") });
    if (!sendable(call)) return Promise.resolve({ refusal: refused("invalid_argument", "unsendable", "That is not something a request holds, or more than one holds.") });
    return new Promise((done) => {
      const asked: Asked = { call, done, once, sent: false };
      this.#calls.set(call.id, asked);
      if (this.#ready) this.#ask(asked);
    });
  }

  async #post({ op, args, idem, confirmation }: Call): Promise<Outcome> {
    const said = await this.#hooks.post(`/api/v2/call/${op}`, JSON.stringify(args), { "idempotency-key": String(idem), ...(confirmation ? { "cyfr-confirmation": confirmation } : {}) });
    const answer = await said?.json().catch(() => undefined);
    return said?.ok && answer !== undefined ? { ok: answer } : { refusal: readRejection(answer) ?? lost() };
  }

  /**
   * Opens a stream. With no `credit` it is one of lane 0, which needs none.
   * One the home could not be asked for, now or with a later cursor, is not
   * held: there is no number for it.
   */
  sub(stream: string, args: unknown, on: Listener, credit?: number, cursor?: Seq): number | undefined {
    const id = this.#next++;
    if (!written({ t: "sub", id, stream, args, cursor: "18446744073709551615", credit: CREDIT })) return undefined;
    const held: Stream = { stream, args, on };
    if (credit !== undefined) held.credit = Math.min(credit, CREDIT);
    if (cursor !== undefined) held.cursor = cursor;
    this.#streams.set(id, held);
    if (this.#ready) this.#subscribe(id, held);
    return id;
  }

  unsub(id: number): void {
    if (this.#streams.delete(id) && this.#ready) this.#send({ t: "unsub", id });
  }

  /** Room for `more` items of a stream, up to the most it has: the home is told of no more than is counted here. */
  credit(id: number, more: number): void {
    const stream = this.#streams.get(id);
    if (stream?.credit === undefined) return;
    const n = Math.min(more, CREDIT - stream.credit);
    stream.credit += n;
    if (this.#ready && n > 0) this.#send({ t: "credit", id, n });
  }

  /** Carries a frame's message to the home. False when it was not sent. */
  frame(frameId: string, msg: unknown): boolean {
    const text = this.#ready ? written({ t: "frame", frame_id: frameId, msg }) : undefined;
    if (text !== undefined) this.#socket?.send(text);
    return text !== undefined;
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
    for (const timer of [this.#silence, this.#again, this.#steady]) this.#clock.cancel(timer);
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
      asked.done({ refusal: lost() });
    }
    this.#hooks.connected(false);
    if (this.#stopped) return;
    // Between half the wait and all of it: kernels a home dropped together do not all come back at once.
    this.#again = this.#clock.after(this.#retry * (0.5 + this.#random() / 2), () => this.#connect());
    this.#retry = Math.min(this.#retry * 2, LAST_RETRY_MS);
  }

  #ask(asked: Asked): void {
    asked.sent = true;
    if (written(asked.call)) return this.#send(asked.call);
    // The door answers it itself: it is made there once, and no socket that is lost asks it again.
    this.#calls.delete(asked.call.id);
    void this.#post(asked.call).then(asked.done);
  }

  #send(frame: object): void {
    this.#socket?.send(JSON.stringify(frame));
  }

  #subscribe(id: number, { stream, args, cursor, credit }: Stream): void {
    this.#send({ t: "sub", id, stream, args, ...(cursor === undefined ? {} : { cursor }), ...(credit === undefined ? {} : { credit }) });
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
        const { activation, session_id, session_expires, app, catalog, release } = frame;
        if (typeof activation !== "string") return;
        // Before anything is asked: a home of another catalog and this page do not read each other.
        if (catalog !== CATALOG_DIGEST) return this.#revoked("mismatch", release);
        // A home says none of these to whoever carries a chat. Here there is a session, or there is nobody.
        if (!["session_id", "session_expires", "app"].some((name) => name in frame)) return this.#revoked("no_session");
        if (typeof session_id !== "string" || !sessionId.test(session_id) || typeof session_expires !== "number" || typeof app !== "string" || typeof release !== "string") return;
        if (this.#session !== undefined && this.#session !== session_id) {
          // Another session's: what the last one began ends before anything is asked in this one.
          this.#stopped = true;
          this.#ready = false;
          this.#hooks.revoke("session_changed");
          this.#end("session_changed");
          this.#stopped = false;
        }
        // Another run of the home goes on with no stream of the last one: each is over, and read again from its start.
        if (this.#activation !== undefined && this.#activation !== activation) this.#over("activation_changed");
        [this.#session, this.#activation] = [session_id, activation];
        this.#ready = true;
        // Only a socket that held is a reason to come back quickly after the next one is lost.
        this.#steady = this.#clock.after(SILENCE_MS, () => void (this.#retry = FIRST_RETRY_MS));
        this.#hooks.connected(true);
        const streams = [...this.#streams];
        for (const [held, stream] of streams) if (stream.credit === undefined) this.#subscribe(held, stream);
        for (const asked of this.#calls.values()) this.#ask(asked);
        for (const [held, stream] of streams) if (stream.credit !== undefined) this.#subscribe(held, stream);
        this.#hooks.ready({ activation, session_id, session_expires, app });
        return;
      }
      case "ping":
        return this.#send({ t: "pong" });
      case "ev": {
        const stream = this.#streams.get(id);
        const seq = frame.seq;
        if (!stream || !(count(seq) || place(seq)) || !("data" in frame)) return;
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
        // An answer is what was done or why not. One that says both, or neither, says nothing: its card is no card.
        if ("ok" in frame && !("refusal" in frame)) return asked.done({ ok: frame.ok });
        return asked.done({ refusal: ("ok" in frame ? undefined : readRejection(frame.refusal)) ?? unreadable() });
      }
      case "frame":
        if (typeof frame.frame_id === "string" && "msg" in frame) this.#hooks.frame(frame.frame_id, frame.msg);
        return;
      case "revoke":
        return this.#revoked(typeof frame.reason === "string" ? frame.reason : "revoked");
    }
  }

  /** The session is over, or there is none. */
  #revoked(reason: string, release?: unknown): void {
    // It is over before anything that ends with it is told so: what hears a
    // stream or a call end finds no session to act in.
    this.#stopped = true;
    this.#drop();
    this.#hooks.connected(false);
    this.#hooks.revoke(reason, release);
    this.stop(reason);
  }
}
