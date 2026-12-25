// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// `window.cyfr` in a tincture's frame. The frame has no address to call
// and no credential to call with: everything it asks goes over the one
// port its parent hands it, and the home decides by the frame's own row.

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

export interface InvokeOptions {
  /** Hears the run the call starts, as it happens. */
  onEvent?: (event: object) => void;
}

export interface Cyfr {
  readonly frame: string | null;
  readonly public: null;
  readonly canvas: null;
  readonly thread: null;
  readonly subject: null;
  ready(): void;
  title(title: string): void;
  close(): void;
  invoke(ref: string, fn: string, args?: object, options?: InvokeOptions): Promise<unknown>;
}

/** The page's window, as far as the SDK uses it. */
export interface Page {
  readonly parent: unknown;
  addEventListener(type: "message", heard: (event: MessageEvent) => void): void;
}

interface Asked {
  resolve(result: unknown): void;
  reject(error: CyfrError): void;
  onEvent?: (event: object) => void;
}

/** How long a page waits for its port before it is taken for no frame. */
export const HANDSHAKE_MS = 30_000;

const isObject = (value: unknown): value is Record<string, unknown> =>
  typeof value === "object" && value !== null && !Array.isArray(value);
const noFrame = () => new CyfrError("This page is not a frame your CYFR opened.", "no_frame");

/** The SDK of `page`. Its port is the first its parent sends, and no other. */
export function connect(page: Page, after = (ms: number, run: () => void): void => void setTimeout(run, ms)): Cyfr {
  const asked = new Map<number, Asked>();
  let waiting: object[] | undefined = [];
  let port: MessagePort | undefined;
  let frame: string | null = null;
  let next = 1;

  const send = (message: object) => (port ? port.postMessage(message) : waiting?.push(message));

  function heard(data: unknown): void {
    if (!isObject(data) || typeof data.id !== "number") return;
    const call = asked.get(data.id);
    if (!call) return;
    if (data.t === "event") {
      if (isObject(data.event)) call.onEvent?.(data.event);
      return;
    }
    if (data.t !== "result") return;
    asked.delete(data.id);
    const { refusal } = data;
    if ("ok" in data) call.resolve(data.ok);
    else if (isObject(refusal)) call.reject(new CyfrError(String(refusal.message), String(refusal.class), String(refusal.stage)));
    else call.reject(new CyfrError("The answer could not be read.", "invalid_answer"));
  }

  page.addEventListener("message", (event) => {
    const [offered] = event.ports;
    if (port || !waiting || event.source !== page.parent || !isObject(event.data) || event.data.cyfr !== "port" || !offered) return;
    port = offered;
    frame = typeof event.data.frame === "string" ? event.data.frame : null;
    port.onmessage = (message) => heard(message.data);
    for (const message of waiting) port.postMessage(message);
    waiting = undefined;
  });

  after(HANDSHAKE_MS, () => {
    if (port) return;
    waiting = undefined;
    for (const call of asked.values()) call.reject(noFrame());
    asked.clear();
  });

  return {
    get frame() {
      return frame;
    },
    public: null,
    canvas: null,
    thread: null,
    subject: null,
    ready: () => void send({ t: "verb", verb: "ready", args: {} }),
    title: (title) => void send({ t: "verb", verb: "title", args: { title: String(title) } }),
    close: () => void send({ t: "verb", verb: "close", args: {} }),
    invoke(ref, fn, args = {}, options = {}) {
      const { onEvent } = options;
      if (typeof ref !== "string" || typeof fn !== "string" || !isObject(args)) {
        return Promise.reject(new CyfrError("A call names a reagent, a function and its arguments.", "invalid_argument"));
      }
      if (onEvent !== undefined && typeof onEvent !== "function") {
        return Promise.reject(new CyfrError("onEvent is a function.", "invalid_argument"));
      }
      if (!port && !waiting) return Promise.reject(noFrame());
      const id = next++;
      return new Promise((resolve, reject) => {
        asked.set(id, { resolve, reject, ...(onEvent ? { onEvent } : {}) });
        send({ t: "invoke", id, ref, fn, args });
      });
    },
  };
}
