// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// One socket carries calls and streams to the home. The system lane carries
// cards without credit and resumes first. The interactive and bulk lanes
// resume from their cursors and send against the reader's credit.

import { may } from "./allow.ts";
import { parsed, utf8 } from "./bytes.ts";
import { CATALOG_DIGEST } from "./gen/catalog_digest.ts";
import { type Outcome, unreadable } from "./outcome.ts";
import { count, fault, isObject, place } from "./wire/port.ts";
import { type Call, readRejection, refused, uuidv7 } from "./wire/rejection.ts";

/** A socket to the home. One that is closing takes nothing more, and says so: what had arrived before may still be read from it. */
export type Socket = { send(text: string): boolean; close(): void };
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
  /** Makes a call at the home's own door for one, for what the socket does not hold, once the home on that socket is known. Nothing when it was not reached. */
  post(path: string, body: string, headers: Record<string, string>): Promise<Posted | undefined>;
}
/** What a door of the home's answered. */
export type Posted = { ok: boolean; json(): Promise<unknown> };

export type Seq = string | number;

/** Who hears a stream. `cut` is told that the socket is gone: the stream goes on once there is another, and says nothing until then. */
export type Listener = { ev(seq: Seq, data: unknown): void; cut?(): void; end(reason: string): void };

interface Asked {
  call: Call & { idem: string };
  text: string | undefined;
  own: boolean;
  done: (outcome: Outcome) => void;
  /** The home answers it once: sent, it is never sent again. */
  once: boolean;
  sent: boolean;
  /** It was sent, over this socket or one that fell, or at the HTTP door: it may have been done. */
  left: boolean;
}

interface Stream {
  stream: string;
  args: unknown;
  cursor: Seq | undefined;
  /** What the home may still send on lane 1 or 2. Lane 0 has none and needs none. */
  credit: number | undefined;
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

  wake = (): void => {
    if (this.#stopped || this.#socket) return;
    this.#clock.cancel(this.#again);
    this.#connect();
  };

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

  /** Ends what the session began. Of a call that was on its way nobody knows what became of it. One that never left was not done: its session is over. */
  #end(reason: string): void {
    this.#session = undefined;
    this.#over(reason);
    for (const [id, { done, left }] of [...this.#calls]) {
      this.#calls.delete(id);
      done({ refusal: left ? fault("uncertain") : refused("unauthenticated", reason, "Your sign-in ended before this was sent. Try again.") });
    }
  }

  /** Queues a call until catalog agreement. HTTP calls and calls marked `once` are sent once. */
  call(op: string, args: object, idem: string, confirmation?: string, once = false, own = true): Promise<Outcome> {
    const call: Asked["call"] = { t: "call", id: this.#next++, op, args, idem, ...(confirmation ? { confirmation } : {}) };
    if (this.#stopped) return Promise.resolve({ refusal: refused("unauthenticated", "no_session", "You are signed out.") });
    if (!sendable(call)) return Promise.resolve({ refusal: fault("unsendable") });
    return new Promise((done) => {
      this.#calls.set(call.id, { call, text: may("http", op) ? undefined : written(call), done, once, own, sent: false, left: false });
      this.#pump();
    });
  }

  async #post({ op, args, idem, confirmation }: Asked["call"]): Promise<Outcome> {
    const said = await this.#hooks.post(`/api/v2/call/${op}`, JSON.stringify(args), { "idempotency-key": idem, ...(confirmation ? { "cyfr-confirmation": confirmation } : {}) });
    const answer = await said?.json().catch(() => undefined);
    return said?.ok && answer !== undefined ? { ok: answer } : { refusal: readRejection(answer) ?? fault("uncertain") };
  }

  /**
   * Opens a stream. With no `credit` it is one of lane 0, which needs none.
   * One the home could not be asked for, now or with a later cursor, is not
   * held: there is no number for it.
   */
  sub(stream: string, args: unknown, on: Listener, credit?: number, cursor?: Seq): number | undefined {
    const id = this.#next++;
    if (!written({ t: "sub", id, stream, args, cursor: "18446744073709551615", credit: CREDIT })) return undefined;
    const held: Stream = { stream, args, cursor, credit: credit === undefined ? undefined : Math.min(credit, CREDIT), on };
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
    this.#interrupted();
    if (this.#stopped) return;
    // Between half the wait and all of it: kernels a home dropped together do not all come back at once.
    this.#again = this.#clock.after(this.#retry * (0.5 + this.#random() / 2), this.wake);
    this.#retry = Math.min(this.#retry * 2, LAST_RETRY_MS);
  }

  #interrupted(): void {
    for (const [id, asked] of [...this.#calls]) {
      if (!asked.text || !asked.sent) continue;
      if (!asked.once) {
        asked.sent = false;
        continue;
      }
      this.#calls.delete(id);
      asked.done({ refusal: fault("uncertain") });
    }
    for (const { on } of [...this.#streams.values()]) on.cut?.();
    this.#hooks.connected(false);
  }

  /** At most eight calls wait on the socket. The kernel's calls go first. */
  #pump(): void {
    if (!this.#ready) return;
    let room = 8 - [...this.#calls.values()].filter(({ sent, text }) => sent && text).length;
    for (const own of [true, false]) for (const [id, asked] of this.#calls) {
      if (asked.sent || asked.own !== own || (asked.text && room === 0)) continue;
      const { left } = asked;
      [asked.sent, asked.left] = [true, true];
      // What it did not take never left, and is asked on the next. It is said to have left before, so that nothing that goes wrong meanwhile has it asked twice.
      if (asked.text && !this.#socket?.send(asked.text)) {
        [asked.sent, asked.left] = [false, left];
        return;
      }
      if (asked.text) room--;
      else void this.#post(asked.call).then((outcome) => this.#answer(id, outcome));
    }
  }

  #answer(id: number, outcome: Outcome): void {
    const asked = this.#calls.get(id);
    if (!asked?.sent) return;
    this.#calls.delete(id);
    asked.done(outcome);
    this.#pump();
  }

  #send(frame: object): void {
    this.#socket?.send(JSON.stringify(frame));
  }

  #subscribe(id: number, { stream, args, cursor, credit }: Stream): void {
    this.#send({ t: "sub", id, stream, args, cursor, credit });
  }

  #read(text: string): void {
    const frame = parsed(() => text);
    if (!isObject(frame)) return;
    if (!this.#ready && frame.t !== "ready" && frame.t !== "revoke") return;
    const id = typeof frame.id === "number" ? frame.id : -1;
    switch (frame.t) {
      case "ready": {
        const { activation, session_id, session_expires, app, catalog, release } = frame;
        const anonymous = session_id === undefined && session_expires === undefined && app === undefined;
        const identified = typeof session_id === "string" && sessionId.test(session_id) && typeof session_expires === "number" && typeof app === "string";
        if (typeof activation !== "string" || (!anonymous && !identified)) return;
        // Before anything is asked: a home of another catalog and this page do not read each other.
        if (catalog !== CATALOG_DIGEST) return this.#revoked("mismatch", release);
        // A home says none of these to whoever carries a chat. Here there is a session, or there is nobody.
        if (!identified) return this.#revoked("no_session");
        if (typeof release !== "string") return;
        if (this.#session !== undefined && this.#session !== session_id) {
          // Another session's: what the last one began ends before anything is asked in this one.
          this.#stopped = true;
          this.#ready = false;
          this.#hooks.revoke("session_changed");
          this.#end("session_changed");
          this.#stopped = false;
        }
        // Another run of the home goes on with no stream of the last one: each is over, and read again from its start.
        if (this.#activation !== undefined && this.#activation !== activation) {
          if (this.#ready) {
            this.#ready = false;
            this.#interrupted();
          }
          this.#over("activation_changed");
        }
        [this.#session, this.#activation] = [session_id, activation];
        this.#ready = true;
        // Only a socket that held is a reason to come back quickly after the next one is lost.
        this.#steady = this.#clock.after(SILENCE_MS, () => void (this.#retry = FIRST_RETRY_MS));
        this.#hooks.connected(true);
        const streams = [...this.#streams];
        for (const [held, stream] of streams) if (stream.credit === undefined) this.#subscribe(held, stream);
        this.#pump();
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
        this.#streams.delete(id);
        stream?.on.end(typeof frame.reason === "string" ? frame.reason : "ended");
        return;
      }
      case "ret": {
        const asked = this.#calls.get(id);
        if (!asked?.text || !asked.sent) return;
        // An answer is what was done or why not. One that says both, or neither, says nothing: its card is no card.
        return this.#answer(id, "ok" in frame && !("refusal" in frame)
          ? { ok: frame.ok }
          : { refusal: ("ok" in frame ? undefined : readRejection(frame.refusal)) ?? unreadable() });
      }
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
    this.#end(reason);
  }
}
