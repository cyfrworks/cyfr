// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The one port of a frame's page. Its parent hands it over once, as the page
// loads, and no other window can: what is asked before it comes waits for it.
// Every call has a number of its own, by which its answer finds it.

import { type Held, isObject } from "./shapes.ts";

/** A refusal, as a page reads it: the sentence, the class as `code`, and the stage. */
export class CyfrError extends Error {
  readonly code: string;
  readonly stage?: string;

  constructor(message: string, code: string, stage?: string) {
    super(message);
    this.name = "CyfrError";
    this.code = code;
    if (stage) this.stage = stage;
  }
}

/** Why something was not done, as the home or the kernel says it. */
export interface Refusal {
  class: string;
  message: string;
  stage: string;
}
export const errorOf = ({ message, class: code, stage }: Refusal) => new CyfrError(message, code, stage);
export const noFrame = () => new CyfrError("This page is not a frame your CYFR opened.", "no_frame");

/** The page's window, as far as the SDK uses it. */
export interface Page {
  readonly parent: unknown;
  addEventListener(type: "message", heard: (event: MessageEvent) => void): void;
  removeEventListener(type: "message", heard: (event: MessageEvent) => void): void;
  readonly document?: Document;
  getComputedStyle?(element: Element): CSSStyleDeclaration;
}

/** Runs `run` in `ms`, and resolves to what stops it. */
export type After = (ms: number, run: () => void) => () => void;

/** Who waits for a call's answer. */
export interface Asked {
  ok(value: unknown): void;
  refused(refusal: Refusal): void;
  /** No answer will come. `sent` says whether it was ever asked. */
  lost(sent: boolean): void;
  event?(event: Held): void;
}

/** Something asked, which has no number until it is sent: each is numbered higher than what was sent before it. */
export interface Call {
  id: number | undefined;
  by: Asked;
  stop(): void;
}

/** What the page hears of its port, beside the answers of what it asked. */
export interface Hears {
  /** What came with the port, before anything is sent on it. */
  handed(handshake: Held): void;
  told(message: Held): void;
  /** There is no port any more, or, where nothing was ever `sent`, there never was. */
  over(sent: boolean): void;
}

/** How long a page waits for its port before it is taken for no frame. */
export const HANDSHAKE_MS = 30_000;

export class Port {
  readonly after: After;
  readonly #asked = new Map<number, Call>();
  /** What waits for the port, in order, until it comes. */
  #waiting: { run(): void; never(): void }[] = [];
  #port: MessagePort | undefined;
  #over = false;
  #next = 1;

  readonly #hears: Hears;

  constructor(page: Page, after: After, hears: Hears) {
    [this.after, this.#hears] = [after, hears];
    const heard = ({ source, data, ports: [offered] }: MessageEvent) => {
      if (this.#port || source !== page.parent || !isObject(data) || data.cyfr !== "port" || !offered) return;
      stop();
      page.removeEventListener("message", heard);
      this.#port = offered;
      offered.onmessage = ({ data: message }) => this.#heard(message);
      offered.addEventListener("close", () => this.#ends(true));
      hears.handed(data);
      for (const { run } of this.#waiting.splice(0)) run();
    };
    const stop = after(HANDSHAKE_MS, () => {
      page.removeEventListener("message", heard);
      this.#ends(false);
    });
    page.addEventListener("message", heard);
  }

  /** Whether there is no port, nor will there be. */
  get over(): boolean {
    return this.#over;
  }

  /** Runs `run` once the page has its port: now, where it has. Where it gets none, or has none any more, `never` is run. */
  once(run: () => void, never = () => {}): void {
    if (this.#over) never();
    else if (this.#port) run();
    else this.#waiting.push({ run, never });
  }

  send(message: Held): void {
    this.once(() => this.#port?.postMessage(message));
  }

  /** Asks `message` once it can be sent. Without an answer in `most` ms from then, where it is given, none is waited for. */
  ask(message: Held, by: Asked, most?: number): Call {
    const call: Call = { id: undefined, by, stop() {} };
    const send = () => {
      const id = (call.id = this.#next++);
      this.#asked.set(id, call);
      if (most !== undefined) this.extend(call, most);
      this.#port?.postMessage({ ...message, id });
    };
    this.once(send, () => by.lost(false));
    return call;
  }

  /** Waits `most` ms from now for the answer of `call`. */
  extend(call: Call, most: number): void {
    call.stop();
    call.stop = this.after(most, () => {
      this.drop(call);
      call.by.lost(true);
    });
  }

  /** Waits for no answer of `call` any more. */
  drop(call: Call): void {
    call.stop();
    if (call.id !== undefined) this.#asked.delete(call.id);
  }

  #ends(sent: boolean): void {
    this.#over = true;
    for (const { never } of this.#waiting.splice(0)) never();
    for (const call of [...this.#asked.values()]) {
      this.drop(call);
      call.by.lost(sent);
    }
    this.#hears.over(sent);
  }

  #heard(message: unknown): void {
    if (!isObject(message)) return;
    if (message.t === "told") return this.#hears.told(message);
    const call = this.#asked.get(message.id as number);
    if (!call) return;
    const { by } = call;
    if (message.t === "event") {
      if (isObject(message.event)) by.event?.(message.event);
    } else if (message.t === "result") {
      this.drop(call);
      const { refusal } = message;
      if ("ok" in message) by.ok(message.ok);
      else by.refused(isObject(refusal) ? (refusal as unknown as Refusal) : { class: "corrupt", message: "The answer could not be read.", stage: "surface" });
    }
  }
}
