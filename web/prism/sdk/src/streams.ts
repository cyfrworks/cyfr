// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The streams of a page. One that opened once is the page's until it is
// denied, ends or is closed: where it cannot be read for now it opens again
// by itself, and while its canvas is out of sight it is let go. Each time it
// opens again a `resync` says that a fresh picture follows.

import { type Held, count, isObject } from "./shapes.ts";
import { type Call, CyfrError, type Port, type Refusal, errorOf, noFrame } from "./port.ts";

export type StreamState = "live" | "unavailable" | "suspended" | "stale" | "denied" | "ended";

/**
 * What a stream's handler hears: a change of the stream, `event` its name,
 * or how the stream stands. `snapshot` says its picture is whole, `resync`
 * that a fresh one follows, `stale` how old it is, `unavailable` when it is
 * opened again, and `denied` why it is read no more.
 */
export interface StreamEvent {
  id: number | null;
  event: string;
  data: unknown;
  revision: number | null;
  at: string | null;
}

export interface StreamHandle {
  close(): void;
  /** Settles when the stream is over. */
  readonly closed: Promise<void>;
  readonly state: StreamState;
}

/** How long a stream waits before it opens again: twice as long each time no picture came, up to the most. */
const FIRST_REOPEN_MS = 1_000;
const LAST_REOPEN_MS = 30_000;
/** How long the home has to answer that a stream is open. */
const OPEN_MS = 30_000;
/** How long a picture that was replaced waits to be read again: what changes at once is read once. */
const REREAD_MS = 250;
/** What the frames of one binding tell each other: heard by every open one, so there is nothing to ask the home for. */
const TOLD = "frame.told";
/** The refusals that say nothing of the stream itself: it may open later. */
const FOR_NOW = ["cancelled", "corrupt", "internal", "setup_required", "timeout", "uncertain", "unavailable", "rate_limited"];
const UNANSWERED: Refusal = { class: "unavailable", message: "Your CYFR could not be reached.", stage: "surface" };

interface Stream {
  name: string;
  subject: string | null;
  onEvent: (event: StreamEvent) => void;
  /** `waiting` to be asked for, `asked`, `open`, or `over` for good. */
  phase: "waiting" | "asked" | "open" | "over";
  state: StreamState;
  /** Whether it opened before: the page has its handle. */
  opened: boolean;
  /** The call it was asked for in last. */
  call: Call | undefined;
  tries: number;
  stop: () => void;
  /** The revision of the picture the page holds, and that of each item it heard since. */
  picture: number;
  seen: Map<string, number>;
  resolve(): void;
  reject(why: CyfrError): void;
  ended(): void;
}

export class Streams {
  readonly #port: Port;
  readonly #streams = new Set<Stream>();
  /** Whether the page's canvas is out of sight, or not yet known to be in it: it reads nothing. */
  #hidden = false;

  constructor(port: Port) {
    this.#port = port;
  }

  open(name: string, subject: string | null, onEvent: (event: StreamEvent) => void): Promise<StreamHandle> & { close(): void } {
    if (this.#port.over) return Object.assign(Promise.reject(noFrame()), { close() {} });
    const stream: Stream = { name, subject, onEvent, phase: "waiting", state: "live", opened: false, call: undefined, tries: 0, stop() {}, picture: -1, seen: new Map(), resolve() {}, reject() {}, ended() {} };
    const closed = new Promise<void>((resolve) => void (stream.ended = resolve));
    const close = () => this.#close(stream);
    const handle: StreamHandle = {
      close,
      closed,
      get state() {
        return stream.state;
      },
    };
    const opened = new Promise<StreamHandle>((resolve, reject) => {
      stream.resolve = () => resolve(handle);
      stream.reject = reject;
    });
    this.#streams.add(stream);
    this.#port.once(() => this.#ask(stream));
    return Object.assign(opened, { close });
  }

  /** The page's canvas went out of sight, or came back into it. */
  show(hidden: boolean): void {
    if (hidden === this.#hidden) return;
    this.#hidden = hidden;
    for (const stream of [...this.#streams]) {
      if (hidden) this.#suspend(stream);
      else if (stream.phase === "waiting") this.#ask(stream);
    }
  }

  /** The page has no port any more, or, where nothing was ever `sent`, never had one. */
  over(sent: boolean): void {
    for (const stream of [...this.#streams]) {
      this.#end(stream, "ended");
      if (!stream.opened) stream.reject(sent ? new CyfrError(UNANSWERED.message, "unavailable") : noFrame());
    }
  }

  /** What another frame of the same binding told, with as much as is said of who told it and when. */
  told({ value, from = null, at = null, revision = null }: Held): void {
    for (const stream of [...this.#streams]) {
      if (stream.name === TOLD && stream.phase === "open") this.#hear(stream, "told", { value, from, at }, at as string | null, revision as number | null);
    }
  }

  #ask(stream: Stream): void {
    stream.stop();
    if (this.#hidden || stream.phase !== "waiting") return;
    stream.phase = "asked";
    if (stream.name === TOLD) {
      this.#opened(stream);
      return this.#hear(stream, "snapshot", null, new Date().toISOString());
    }
    stream.call = this.#port.ask(
      { t: "sub", stream: stream.name, subject: stream.subject },
      {
        ok: () => this.#over(stream, null),
        refused: (refusal) => this.#over(stream, refusal),
        lost() {},
        event: (event) => this.#heard(stream, event),
      },
    );
    // Its number is waited on for as long as it is open. Only that it opens has a time.
    stream.stop = this.#port.after(OPEN_MS, () => {
      if (stream.phase !== "asked") return;
      this.#leave(stream);
      this.#over(stream, UNANSWERED);
    });
  }

  #opened(stream: Stream): void {
    stream.stop();
    Object.assign(stream, { phase: "open", state: "live" });
    if (stream.opened) return this.#hear(stream, "resync");
    stream.opened = true;
    stream.resolve();
  }

  #heard(stream: Stream, { type, ...said }: Held): void {
    const at = typeof said.at === "string" ? said.at : null;
    if (type === "subscribed") {
      if (stream.phase === "asked") this.#opened(stream);
    } else if (type === "ended") {
      if (stream.call) this.#port.drop(stream.call);
      if (said.reason === "frame_suspended" && stream.opened) return void this.#later(stream, "suspended");
      this.#over(stream, isObject(said.error) ? (said.error as unknown as Refusal) : null);
    } else if (stream.phase !== "open") {
      return;
    } else if (type === "event") {
      const { data } = said;
      // The picture the page holds is no longer how things stand, and what follows is not said item by item: it is read again.
      if (stream.name === "cards.changes" && isObject(data) && data.kind === "reset") return this.#reread(stream);
      const revision = isObject(data) && count(data.revision) ? data.revision : null;
      if (!this.#isNews(stream, data, revision)) return;
      const changed = isObject(data) && typeof data.at === "string" ? data.at : null;
      this.#hear(stream, stream.name, data, changed, revision, count(said.id) ? said.id : null);
    } else if (type === "snapshot") {
      const revision = count(said.revision) ? said.revision : null;
      Object.assign(stream, { state: "live", tries: 0, picture: revision ?? stream.picture });
      this.#hear(stream, "snapshot", null, at, revision);
    } else if (type === "resync") {
      this.#hear(stream, "resync");
    } else if (type === "stale") {
      stream.state = "stale";
      this.#hear(stream, "stale", null, at);
    }
  }

  /** Of a key and of a card the page hears only what is newer than what it holds. */
  #isNews({ name, picture, seen }: Stream, data: unknown, revision: number | null): boolean {
    if (!isObject(data) || revision === null) return true;
    const item = name === "frame.state" ? data.key : name === "cards.changes" && data.kind === "card" ? data.id : undefined;
    if (typeof item !== "string") return true;
    if (revision <= Math.max(picture, seen.get(item) ?? -1)) return false;
    seen.set(item, revision);
    return true;
  }

  /** The home ended the stream, or opened none: for `refusal`, or for no reason it says. */
  #over(stream: Stream, refusal: Refusal | null): void {
    if (stream.phase === "over") return;
    const { opened, phase } = stream;
    const forNow = refusal ? FOR_NOW.includes(refusal.class) : phase !== "open";
    if (opened && forNow) {
      const wait = this.#later(stream, "unavailable");
      return this.#hear(stream, "unavailable", { retry_at: new Date(Date.now() + wait).toISOString() });
    }
    this.#end(stream, refusal && opened ? "denied" : "ended");
    if (!opened) stream.reject(forNow ? new CyfrError((refusal ?? UNANSWERED).message, "unavailable") : errorOf(refusal as Refusal));
    else if (refusal) this.#hear(stream, "denied", { class: refusal.class, message: refusal.message, stage: refusal.stage });
  }

  #end(stream: Stream, state: StreamState): void {
    stream.stop();
    Object.assign(stream, { phase: "over", state });
    this.#streams.delete(stream);
    stream.ended();
  }

  /** Opens the stream again in a while, and resolves to how long. */
  #later(stream: Stream, state: StreamState): number {
    const wait = Math.min(FIRST_REOPEN_MS * 2 ** stream.tries++, LAST_REOPEN_MS);
    stream.stop();
    Object.assign(stream, { phase: "waiting", state, stop: this.#port.after(wait, () => this.#ask(stream)) });
    return wait;
  }

  /** Lets the stream go and reads it anew: its page hears a `resync` and a fresh picture. */
  #reread(stream: Stream): void {
    this.#leave(stream);
    stream.stop();
    Object.assign(stream, { phase: "waiting", stop: this.#port.after(REREAD_MS, () => this.#ask(stream)) });
  }

  /** Lets the stream go while its canvas is out of sight. */
  #suspend(stream: Stream): void {
    this.#leave(stream);
    stream.stop();
    stream.phase = "waiting";
    if (stream.opened) stream.state = "suspended";
  }

  /** Tells the home that the stream is not read any more, where it was asked for. */
  #leave({ call, phase }: Stream): void {
    if (!call || (phase !== "asked" && phase !== "open")) return;
    this.#port.drop(call);
    this.#port.send({ t: "unsub", id: call.id });
  }

  #close(stream: Stream): void {
    if (stream.phase === "over") return;
    this.#leave(stream);
    this.#end(stream, "ended");
    if (!stream.opened) stream.reject(new CyfrError("The stream was closed before it opened.", "cancelled"));
  }

  #hear(stream: Stream, event: string, data: unknown = null, at: string | null = null, revision: number | null = null, id: number | null = null): void {
    // What it holds is replaced by what follows.
    if (event === "resync") Object.assign(stream, { picture: -1, seen: new Map() });
    hears(() => stream.onEvent({ id, event, data, revision, at }));
  }
}

/** Calls a handler of the page's. One that throws keeps nothing else from being heard. */
export function hears(run: () => void): void {
  try {
    run();
  } catch (why) {
    console.error(why);
  }
}
