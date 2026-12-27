// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// `window.cyfr` in a tincture's frame. The frame has no address to call
// and no credential to call with: everything it asks goes over the one
// port its parent hands it, and the home decides by the frame's own row.

import { type Link, links } from "./links.ts";
import { type After, CyfrError, type Page, Port, errorOf, noFrame } from "./port.ts";
import { type Act, type Held, type Subject, VALUE_BYTES, bytesOf, count, isActs, isEntry, isFunction, isItem, isKey, isObject, isOperation, isSubject, copyOf, jsonOf } from "./shapes.ts";
import { type StreamEvent, type StreamHandle, Streams, hears } from "./streams.ts";

export { CyfrError };
export type { Act, After, Link, Page, StreamEvent, StreamHandle, Subject };

/** How the person's screen shows CYFR. */
export interface Appearance {
  mode: "light" | "dark";
  accent: string;
  locale: string;
  time_zone: string;
  safe_areas: { top: number; right: number; bottom: number; left: number };
}

/** What a canvas is told of its person. A shared thread's has no preferences: no one person's are read there. */
export interface Canvas {
  prefs?: { document: unknown; revision: number };
  appearance: Appearance;
  person: { name: string | null };
}

export interface Thread {
  kind: "daily" | "workspace" | "crew" | "shared";
  id: string;
  title: string;
}

type Cancelled = { outcome: "cancelled"; reason?: string };
type Refused = { outcome: "refused"; reason: string };
export type Opened = { outcome: "opened" } | Refused | Cancelled;
export type Written = { outcome: "saved" | "stale"; document: object; revision: number } | (Refused & { document?: object; revision?: number }) | Cancelled;
/** `at` is the act that was refused, by its place in the list, and `revision` that of its card where it had changed. */
export type Sent = { outcome: "accepted" } | (Refused & { at?: number; revision?: number }) | Cancelled;
export type Decided = { outcome: "approved" } | Refused | Cancelled;
export type Put = { outcome: "saved"; revision: number } | (Refused & { revision?: number; value?: unknown }) | { outcome: "unknown" };

/** What a page hears of the screen it is on. */
export const EVENTS = ["installed", "posture", "covered", "state", "canvas", "subject"] as const;
export type Event = (typeof EVENTS)[number];

export interface InvokeOptions {
  /** Hears the run the call starts, as it happens. */
  onEvent?: ((event: object) => void) | null;
}

export interface Cyfr {
  readonly frame: string | null;
  /** No page a frame shows is a public one. */
  readonly public: null;
  /** On a canvas, its person's preferences for it, how their screen looks and their name. */
  readonly canvas: Canvas | null;
  /** On a canvas, the thread it draws. */
  readonly thread: Thread | null;
  /** What the tincture was opened on. */
  readonly subject: Subject | null;
  ready(): void;
  title(title: string): void;
  close(): void;
  /** Calls a function of a reagent the tincture depends on, and resolves to what it returned. */
  invoke(ref: string, fn: string, args?: object, options?: InvokeOptions | null): Promise<unknown>;
  /** Does what the manifest declares under `name`. */
  action(name: string, args?: object): Promise<unknown>;
  /** Reads a stream. `frame.state` and `frame.told` are every frame's, and a canvas has those its manifest declares. */
  stream(name: string, subject: string | null, onEvent: (event: StreamEvent) => void): Promise<StreamHandle> & { close(): void };
  /**
   * Keeps `value` under `key` for every frame of the same binding, or, as
   * null, removes it. `base` is the key's revision as the page read it, and
   * 0 for one that was never there. It is sent once: where its answer is
   * lost it is `unknown` whether it was kept.
   */
  put(key: string, value: unknown, options: { base: number; send?: boolean }): Promise<Put>;
  /** Tells `value` to the other open frames of the same binding. It is kept nowhere. */
  tell(value: unknown): Promise<void>;
  /** Opens another tincture, on a subject where it takes one. */
  open(ref: string, on?: Subject | null): Promise<Opened>;
  /** Opens a link of a card's text as it was at `revision`, once the person says so. */
  openLink(card: string, revision: number, url: string): Promise<Opened>;
  /** The links of a text, each with its place in it. */
  links(text: string): Link[];
  /** On a canvas, writes the person's preferences for it over those it holds. */
  prefs(document: object): Promise<Written>;
  /** Shows one of CYFR's own pages, at one record on it where one is named. */
  settings(page: string, ref?: string | null): void;
  /**
   * Asks the person to have `operation` done as them. `requested` resolves
   * to the request once they are asked, and to null where it was decided
   * without them.
   */
  request(operation: string, args?: object): Promise<Decided> & { requested: Promise<string | null> };
  /** Shows a file of the thread a canvas draws. */
  show(file: string): void;
  /** On a canvas, does each act on its thread's cards, or none of them. */
  card(acts: Act[]): Promise<Sent>;
  /** Hears `event`, from what stands now, and returns what stops it. */
  on(event: Event, handler: (value: unknown) => void): () => void;
  /** Asks the person for the secret `name`. The page learns whether one was stored, and never what it is. */
  credential(name: string): Promise<{ saved: boolean }>;
}

/** How long an answer that needs nobody is waited for, once it was asked for. */
const ANSWER_MS = 30_000;
/** How long a person has to decide what they were asked. */
const DECISION_MS = 10 * 60_000;

const CANCELLED = Object.freeze({ outcome: "cancelled" });
const UNCERTAIN = Object.freeze({ outcome: "refused", reason: "uncertain" });
const UNKNOWN = Object.freeze({ outcome: "unknown" });
type Outcome = Readonly<{ outcome: string } & Held>;

const invalid = (sentence: string) => new CyfrError(sentence, "invalid_argument");
const NOT_JSON = "A value is JSON as it is given, and null removes a key.";
const timer: After = (ms, run) => {
  const timer = setTimeout(run, ms);
  return () => clearTimeout(timer);
};

/** What a home's answer came to: the one member it has is the outcome, and holds what else there is to say of it. */
function outcomeOf(ok: unknown): Outcome {
  const [said, more] = isObject(ok) ? Object.entries(ok) : [];
  return said && !more ? Object.freeze({ ...(isObject(said[1]) ? said[1] : {}), outcome: said[0] }) : UNCERTAIN;
}

/** The SDK of `page`. Its port is the first its parent sends, and no other. */
export function connect(page: Page, after: After = timer): Cyfr {
  let frame: string | null = null;
  let canvas: Canvas | null = null;
  let thread: Thread | null = null;
  let subject: Subject | null = null;
  /** What stands of what the page hears, and who hears it. */
  const latest = new Map<Event, unknown>();
  const handlers = new Map(EVENTS.map((event) => [event, new Set<{ handler: (value: unknown) => void }>()]));
  /** Whether the person is being asked for a secret. */
  let asking = false;

  const port: Port = new Port(page, after, {
    handed(handshake) {
      frame = typeof handshake.frame === "string" ? handshake.frame : null;
      if (isObject(handshake.thread)) thread = Object.freeze({ ...handshake.thread }) as unknown as Thread;
      if (isSubject(handshake.subject)) subject = Object.freeze(handshake.subject);
      drawn(handshake.canvas);
    },
    told(message) {
      const { on, value } = message;
      if (on === undefined) return streams.told(message);
      if (!EVENTS.includes(on as Event)) return;
      if (on === "canvas") return drawn(value);
      if (on === "subject") {
        if (!isSubject(value)) return;
        subject = Object.freeze(value);
      }
      say(on as Event, value);
      if (on === "state") streams.show(canvas !== null && value !== "live");
    },
    over: (sent) => streams.over(sent),
  });
  const streams = new Streams(port);

  function say(event: Event, value: unknown): void {
    latest.set(event, value);
    for (const entry of handlers.get(event) ?? []) hand(event, entry, value);
  }

  /** Each handler is called on its own, once the page is done with what it is at, unless it stopped listening. */
  function hand(event: Event, entry: { handler: (value: unknown) => void }, value: unknown): void {
    queueMicrotask(() => {
      if (handlers.get(event)?.has(entry)) hears(() => entry.handler(value));
    });
  }

  /** What the canvas is told of itself. Preferences older than those it holds are passed over. */
  function drawn(value: unknown): void {
    if (!isObject(value)) return;
    const { prefs, ...rest } = value as unknown as Canvas;
    const held: Canvas | null = canvas;
    const newer = prefs && prefs.revision >= (held?.prefs?.revision ?? 0) ? prefs : held?.prefs;
    canvas = Object.freeze({ ...held, ...rest, ...(newer ? { prefs: newer } : {}) });
    // It reads nothing until its person is known to see it.
    if (!held) streams.show(latest.get("state") !== "live");
    wear();
    say("canvas", canvas);
  }

  /**
   * Shows a page that declared both a light and a dark look, by its root's
   * `color-scheme`, in the one its person's screen has. What it declared is
   * read once the page is parsed, and before it is first set.
   */
  let both: boolean | undefined;
  function wear(): void {
    const { document } = page;
    const mode = canvas?.appearance?.mode;
    if (!document || !page.getComputedStyle || (mode !== "light" && mode !== "dark")) return;
    if (document.readyState === "loading") return document.addEventListener("DOMContentLoaded", wear, { once: true });
    const root = document.documentElement;
    if (both === undefined) {
      const declared = page.getComputedStyle(root).colorScheme.split(/\s+/);
      both = declared.includes("light") && declared.includes("dark");
    }
    if (both) root.style.colorScheme = mode;
  }

  const verb = (verb: string, args: Held = {}) => port.send({ t: "verb", verb, args });

  /** Asks for a value: what comes back is the call's own, and a refusal rejects. */
  function call(message: Held, onEvent?: (event: object) => void): Promise<unknown> {
    return new Promise((resolve, reject) => {
      port.ask(message, {
        ok: resolve,
        refused: (refusal) => reject(errorOf(refusal)),
        lost: (sent) => reject(sent ? new CyfrError("The answer was lost: this may or may not have been done.", "uncertain") : noFrame()),
        ...(onEvent ? { event: (event) => hears(() => onEvent(event)) } : {}),
      });
    });
  }

  /** Asks for an outcome, which a refusal is one of. One that no answer comes to is `late`. */
  function settled<Came>(message: Held, late: Outcome = UNCERTAIN, more: { asked?(request: string): void; came?(outcome: Outcome): void } = {}): Promise<Came> {
    return new Promise((resolve) => {
      const came = (outcome: Outcome) => {
        more.came?.(outcome);
        resolve(outcome as Came);
      };
      const call = port.ask(
        message,
        {
          ok: (ok) => came(outcomeOf(ok)),
          refused: (refusal) => came(refusal.class === "uncertain" ? late : Object.freeze({ outcome: "refused", reason: refusal.class })),
          lost: (sent) => came(sent ? late : CANCELLED),
          event({ requested }) {
            if (typeof requested !== "string") return;
            // A person takes as long as they take.
            port.extend(call, DECISION_MS);
            more.asked?.(requested);
          },
        },
        ANSWER_MS,
      );
    });
  }

  /** Asks once it is known whether the page is a canvas, which comes with its port. What is not its kind's to ask for is not done. */
  const as = <Came>(kind: "canvas" | "app", ask: () => Promise<Came>): Promise<Came> =>
    new Promise((resolve) => {
      const cancelled = () => resolve(CANCELLED as Came);
      port.once(() => ((kind === "canvas") === (canvas !== null) ? resolve(ask()) : cancelled()), cancelled);
    });

  return {
    get frame() {
      return frame;
    },
    public: null,
    get canvas() {
      return canvas;
    },
    get thread() {
      return thread;
    },
    get subject() {
      return subject;
    },
    ready: () => verb("ready"),
    title: (title) => verb("title", { title: String(title) }),
    close: () => verb("close"),
    async invoke(ref, fn, args = {}, options = {}) {
      const onEvent = options?.onEvent ?? undefined;
      const sent = copyOf(args);
      if (!isEntry(ref, "r") || !isFunction(fn) || !isObject(sent)) throw invalid("A call names a reagent, a function and its arguments.");
      if (onEvent !== undefined && typeof onEvent !== "function") throw invalid("onEvent is a function.");
      return call({ t: "invoke", ref, fn, args: sent }, onEvent);
    },
    async action(name, args = {}) {
      const sent = copyOf(args);
      if (typeof name !== "string" || name === "" || !isObject(sent)) throw invalid("An action has a name and its arguments.");
      return call({ t: "action", name, args: sent });
    },
    stream(name, subject, onEvent) {
      const whole = typeof name === "string" && name !== "" && (subject === null || typeof subject === "string") && typeof onEvent === "function";
      if (whole) return streams.open(name, subject, onEvent);
      return Object.assign(Promise.reject(invalid("A stream has a name, a subject or null, and who hears it.")), { close() {} });
    },
    async put(key, value, options) {
      if (typeof key !== "string") throw invalid("A key is text.");
      const text = jsonOf(value);
      if (text === null) throw invalid(NOT_JSON);
      if (!isObject(options) || !count(options.base)) throw invalid("base is the key's revision as it was read, and 0 for one that was never there.");
      const { base, send = false } = options;
      if (typeof send !== "boolean") throw invalid("send is true or false.");
      if (!isKey(key)) return { outcome: "refused", reason: "invalid_argument" };
      if (bytesOf(text) > VALUE_BYTES) return { outcome: "refused", reason: "too_big" };
      // What is sent is the value as it stood at the call.
      const put = await settled<Put | Cancelled>({ t: "put", key, value: JSON.parse(text), base, send }, UNKNOWN);
      if (put.outcome === "cancelled") throw noFrame();
      return put;
    },
    async tell(value) {
      const text = jsonOf(value);
      if (text === null) throw invalid(NOT_JSON);
      if (bytesOf(text) > VALUE_BYTES) throw new CyfrError(`What is told is at most ${VALUE_BYTES} bytes of JSON.`, "too_big");
      if (port.over) throw noFrame();
      port.send({ t: "tell", value: JSON.parse(text) });
    },
    async open(ref, on = null) {
      if (!isEntry(ref, "t")) throw invalid("What is opened is a tincture.");
      if (on !== null && !isSubject(on)) throw invalid("A subject is exactly a kind and an id.");
      return settled<Opened>({ t: "verb", verb: "open", args: on ? { ref, subject: { ...on } } : { ref } });
    },
    async openLink(card, revision, url) {
      if (!isItem(card) || !count(revision) || typeof url !== "string" || url === "") throw invalid("A link is of a card, at a revision.");
      return settled<Opened>({ t: "open_link", card, revision, url });
    },
    links,
    async prefs(document) {
      const sent = copyOf(document);
      if (!isObject(sent)) throw invalid("Preferences are an object.");
      return as("canvas", async () => {
        if (!canvas?.prefs) return CANCELLED as Written;
        return settled<Written>({ t: "prefs", document: sent, base: canvas.prefs.revision }, UNCERTAIN, {
          came({ document, revision }) {
            if (isObject(document) && count(revision)) drawn({ prefs: { document, revision } });
          },
        });
      });
    },
    settings: (page, ref = null) => verb("settings", ref === null ? { page: String(page) } : { page: String(page), ref: String(ref) }),
    request(operation, args = {}) {
      const sent = copyOf(args);
      if (!isOperation(operation) || !isObject(sent)) {
        return Object.assign(Promise.reject(invalid("A request names an operation and its arguments.")), { requested: Promise.resolve(null) });
      }
      let asked!: (request: string | null) => void;
      const requested = new Promise<string | null>((resolve) => void (asked = resolve));
      const decided = as("app", () => settled<Decided>({ t: "request", operation, args: sent }, UNCERTAIN, { asked }));
      // Decided without asking them, there is no request to name.
      void decided.then(() => asked(null));
      return Object.assign(decided, { requested });
    },
    show: (file) => verb("show", { file: String(file) }),
    async card(acts) {
      const sent = copyOf(acts);
      if (!isActs(sent)) throw invalid("Acts are one or more, each whole and each on a card of its own.");
      return as("canvas", () => settled<Sent>({ t: "card", acts: sent }));
    },
    on(event, handler) {
      const heard = handlers.get(event);
      if (!heard) throw new TypeError(`cyfr.on takes ${EVENTS.join(", ")}.`);
      if (typeof handler !== "function") throw new TypeError("cyfr.on takes a function.");
      const entry = { handler };
      heard.add(entry);
      if (latest.has(event)) hand(event, entry, latest.get(event));
      return () => void heard.delete(entry);
    },
    async credential(name) {
      if (typeof name !== "string" || name === "") throw invalid("A secret has a name.");
      if (asking) throw new CyfrError("The person is being asked already.", "pending");
      asking = true;
      try {
        return (await call({ t: "credential", name })) as { saved: boolean };
      } finally {
        asking = false;
      }
    },
  };
}
