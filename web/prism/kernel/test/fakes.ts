// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What the kernel's rules are tried against in plain Node: a home that says
// what a test scripts, a clock a test moves, a tab's storage, and as much
// of a document as the kernel touches.

import type { Clock, Dial, Heard, Hooks, Posted, Ready } from "../src/sync.ts";
import type { Guard } from "../src/guard.ts";
import { CATALOG_DIGEST } from "../src/gen/catalog_digest.ts";
import { Sync } from "../src/sync.ts";
import { checkedCall } from "../../test/checked-calls.ts";
import { fixtureId } from "../../test/fixture-names.ts";
import { OTHER_PERSON, reads } from "./stub-roster.ts";

export type Json = Record<string, any>;

export class FakeClock implements Clock {
  now = 0;
  #timers: { at: number; run: () => void }[] = [];

  after(ms: number, run: () => void): unknown {
    const timer = { at: this.now + ms, run };
    this.#timers.push(timer);
    return timer;
  }

  cancel(timer: unknown): void {
    this.#timers = this.#timers.filter((held) => held !== timer);
  }

  advance(ms: number): void {
    this.now += ms;
    const due = this.#timers.filter(({ at }) => at <= this.now);
    this.#timers = this.#timers.filter(({ at }) => at > this.now);
    for (const { run } of due) run();
  }
}

/** The session a fake home's sockets are of, and another. */
export const SESSION = "ses_01a09fee-045b-770b-b745-a62792bb8801";
export const OTHER = "ses_01a09fee-045b-770b-b745-a62792bb8802";

/** What a home that this kernel goes with says of itself. */
export const BUILT = { catalog: CATALOG_DIGEST, release: "2.0.0" };
// What the build gives the kernel of its own.
(globalThis as Json).CYFR_RELEASE = BUILT.release;

/** The account a fake home's session is of. */
export const SAM_ACCOUNT = "per_5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a3d00f3";

/** The home's end of `/sync`: every socket a kernel opened, and what it sent on each. */
export class FakeHome {
  readonly sockets: { heard: Heard; sent: Json[]; texts: string[]; closing: boolean; broken: boolean; closed: boolean; refused: Set<number> }[] = [];
  readonly #malformedCalls: readonly string[];
  /** Who this home says is signed in, to whoever asks who they are. A test that leaves it unset answers that itself. */
  who: Json | undefined;
  /** Whose session it is, which it tells the kernel alone and whenever that asks. A test that unsets it has the home refuse to say. */
  account: string | undefined = SAM_ACCOUNT;

  constructor(malformedCalls: readonly string[] = []) {
    this.#malformedCalls = malformedCalls;
  }

  check(op: string, args: unknown): { class: string; reason: string; message: string; stage: string } | undefined {
    if (this.#malformedCalls.includes(op)) return;
    const why = checkedCall(op, args);
    if (why) return { class: "invalid_argument", reason: "malformed_arguments", message: why, stage: "shaped" };
  }

  checkPost(path: string, body: string) {
    const call = path.match(/^\/api\/v2\/call\/([^/]+)$/);
    const refusal = call ? this.check(call[1]!, JSON.parse(body)) : undefined;
    return refusal && { ok: false, status: 400, headers: new Headers(), json: async () => refusal };
  }

  readonly dial: Dial = (heard) => {
    const socket = { heard, sent: [] as Json[], texts: [] as string[], closing: false, broken: false, closed: false, refused: new Set<number>() };
    this.sockets.push(socket);
    return {
      send: (text) => {
        if (socket.broken) throw new Error("InvalidStateError");
        if (socket.closing) return false;
        const frame: Json = JSON.parse(text);
        socket.texts.push(text);
        socket.sent.push(frame);
        const refusal = frame.t === "call" ? this.check(frame.op, frame.args) : undefined;
        if (refusal) {
          socket.refused.add(frame.id);
          queueMicrotask(() => heard.message(JSON.stringify({ t: "ret", id: frame.id, refusal })));
        } else if (frame.op === "session.whose") {
          const { account } = this;
          const said = account === undefined ? { refusal: { class: "unavailable", reason: "busy", message: "Not now.", stage: "handler" } } : { ok: { whose: { account } } };
          queueMicrotask(() => socket.closed || heard.message(JSON.stringify({ t: "ret", id: frame.id, ...said })));
        } else if (frame.op === "athanor.get" && this.who) {
          const athanor = this.who;
          queueMicrotask(() => socket.closed || heard.message(JSON.stringify({ t: "ret", id: frame.id, ok: { athanor } })));
        }
        return true;
      },
      close: () => void (socket.closed = true),
    };
  };

  get last() {
    return this.sockets.at(-1)!;
  }

  /** What the kernel sent on its newest socket. */
  get sent(): Json[] {
    return this.last.sent;
  }

  say(frame: Json): void {
    if (frame.t === "ret" && this.last.refused.has(frame.id)) return;
    this.last.heard.message(JSON.stringify(frame));
  }

  /** Opens the newest socket and greets it as a session's. */
  greet(app = "app1", activation = "act_1", session_id = SESSION): void {
    this.last.heard.open();
    this.say({ t: "ready", activation, ...BUILT, session_id, session_expires: 1790000000000, app });
  }
}

export interface Told {
  ready: Ready[];
  revoked: string[];
  connected: boolean[];
  /** What was posted to the door for a call, and how it answers: at first it is not reached. */
  posted: [path: string, body: string, headers: Record<string, string>][];
  door: Posted | undefined;
}

/** A kernel's socket to a fake home, with what its hooks were told. It waits the whole of each wait, unless `random` says less. */
export function wired(random = () => 1, { malformedCalls }: { malformedCalls?: readonly string[] } = {}): { sync: Sync; home: FakeHome; clock: FakeClock; told: Told } {
  const home = new FakeHome(malformedCalls);
  const clock = new FakeClock();
  const told: Told = { ready: [], revoked: [], connected: [], posted: [], door: undefined };
  const hooks: Hooks = {
    ready: (ready) => void told.ready.push(ready),
    revoke: (reason) => void told.revoked.push(reason),
    connected: (is) => void told.connected.push(is),
    post: async (...posted) => (told.posted.push(posted), home.checkPost(posted[0], posted[1]) ?? told.door),
  };
  return { sync: new Sync(home.dial, hooks, clock, random), home, clock, told };
}

export const wiredWithMalformedCalls = (...operations: string[]) => wired(undefined, { malformedCalls: operations });

export class FakeStore {
  readonly held = new Map<string, string>();
  getItem = (key: string) => this.held.get(key) ?? null;
  setItem = (key: string, value: string) => void this.held.set(key, value);
  removeItem = (key: string) => void this.held.delete(key);
}

/** Whether the tab keeps a call for `card`, to make again once the card is signed. */
export const keeps = (store: FakeStore, card: string): boolean => Object.hasOwn(JSON.parse(store.getItem("cyfr.waiting") ?? "{}"), card);

/** Sends the form open in `dialog` as its person does: by a press of its key. */
export function send(dialog: FakeElement): void {
  const key = dialog.querySelectorAll("button").find((made) => made.getAttribute("type") === "submit");
  if (key && !key.disabled) key.click();
}

/** A guard for where no guard is tried: time passes by more than its wait whenever it looks. */
export const unguarded = () => {
  let now = 0;
  return () => (now += 1000);
};

/** Whoever a fake home says is signed in, where a test says nobody else. */
export const SAM = { person: "usr_01a09fee-045b-770b-b745-a62792bb87f3", name: "sam", name_read: true, administrator: true, athanor: "ath_01a09fee-045b-770b-b745-a62792bb87f3", state: "live", bytes: 0 };
/** What the kernel's own line says of them, at the origin a fake document has. */
export const WHOSE = "https://home.example @sam (…5a3d00f3)";

/** `guard`, with who is signed in said: what approves and sends waits for that. */
export const known = (guard: Guard): Guard => (guard.sure(true), guard);

/** Lets every promise that is ready run. */
export const settle = () => new Promise<void>((resolve) => setImmediate(resolve));

/** Waits for what takes real time, such as a seal, to make `check` true. */
export async function until(check: () => boolean): Promise<void> {
  for (let tries = 0; tries < 2000 && !check(); tries++) await new Promise((resolve) => setTimeout(resolve, 1));
  if (!check()) throw new Error("it never came true");
}

/** What a home holds that the share form chooses from: two keys of one name, one that it does not share, a bot's, one that has to be narrowed first, somebody else, and a thread with them. */
export const LENT = fixtureId("ent", 1);
export const LENT_IN = fixtureId("sth", 1);
const key = (nth: number, more: Json) => ({ entry: fixtureId("ent", nth), revision: 1, kind: "api_key", hosts: ["api.openai.com"], disclosable: false, default: false, state: "live", shareable: "now", ...more });
const SHAREABLE: Json = {
  "vault.list": { entries: { more: false, entries: [key(1, { name: "OpenAI" }), key(2, { name: "OpenAI" }), key(3, { name: "Seen", disclosable: true, shareable: undefined }), key(4, { name: "Bot", kind: "chat", shareable: undefined }), key(5, { name: "Wide", shareable: "narrowed" })] } },
  "athanor.get": reads("athanor.get", {}),
  "shared_thread.everyone": reads("shared_thread.everyone", {}),
  "shared_thread.list": { threads: { more: false, threads: [{ thread: LENT_IN, kind: "group", title: "Plans", others: [OTHER_PERSON], seated: 2, archived: false, aqua_listens: true }] } },
};

/** Answers what the share form asked last, before it opens or as it is sent, once each, with `more` in place of what is there. */
export async function opensShare(home: FakeHome, more: Json = {}): Promise<void> {
  const held: Json = { ...SHAREABLE, ...more };
  for (const op of Object.keys(held)) {
    const asked = home.sent.findLast((frame) => frame.op === op);
    if (asked) home.say({ t: "ret", id: asked.id, ...(held[op] === undefined ? { refusal: { class: "unavailable", reason: "unavailable", message: "No.", stage: "handler" } } : { ok: held[op] }) });
  }
  await settle();
}

// ── a document ───────────────────────────────────────────────

type Listener = (event: Json) => void;

export class FakeElement {
  readonly tagName: string;
  readonly attributes = new Map<string, string>();
  /** What was set on the element itself, as a page's policy lets a script set it: by name, and never as text. */
  readonly style: Record<string, string> & { setProperty(name: string, value: string): void } = Object.defineProperty({} as Record<string, string> & { setProperty(name: string, value: string): void }, "setProperty", { value(this: Record<string, string>, name: string, value: string) { this[name] = value; } });
  /** What was posted to a frame's window. */
  readonly posted: { data: unknown; origin: string; ports: MessagePort[] }[] = [];
  readonly contentWindow = {
    postMessage: (data: unknown, origin: string, ports: MessagePort[]) => void this.posted.push({ data, origin, ports }),
  };
  children: (FakeElement | string)[] = [];
  parent: FakeElement | undefined;
  open = false;
  /** How often it was opened as a modal. */
  shows = 0;
  #disabled = false;
  clientWidth = 0;
  clientHeight = 0;
  scrollHeight = 0;
  /** Where it stands. */
  offsetLeft = 0;
  offsetTop = 0;
  offsetWidth = 0;
  offsetHeight = 0;
  getBoundingClientRect = () => ({ x: this.offsetLeft, y: this.offsetTop });
  scrollTop = 0;
  /** Where the keyboard is in a field. */
  selectionStart = 0;
  selectionEnd = 0;
  #value: string | undefined;
  readonly #listeners = new Map<string, { run: Listener; once: boolean }[]>();
  readonly #document: FakeDocument;

  constructor(document: FakeDocument, tagName: string) {
    this.#document = document;
    this.tagName = tagName;
  }

  setSelectionRange(from: number, to: number): void {
    [this.selectionStart, this.selectionEnd] = [from, to];
  }

  removeAttribute(name: string): void {
    this.attributes.delete(name);
  }

  /** The desktop app's engine on Linux hands these words on to nobody (`test/told.json`), so no page is given them: by the attribute, however it is spelt, or by the property a browser writes into it. */
  get ariaDescription(): string | null {
    return null;
  }
  set ariaDescription(words: string | null) {
    throw new Error(`"${words}" as an aria-description is told to nobody on Linux: an element that it is described by says it`);
  }

  setAttribute(name: string, value: string): void {
    if (name.toLowerCase() === "aria-description") this.ariaDescription = value;
    this.attributes.set(name, value);
  }

  getAttribute(name: string): string | null {
    return this.attributes.get(name) ?? null;
  }

  get hidden(): boolean {
    return this.attributes.has("hidden");
  }

  set hidden(is: boolean) {
    if (is) this.attributes.set("hidden", "");
    else this.attributes.delete("hidden");
    this.#document.changed("hidden");
  }

  get value(): string {
    const first = this.tagName === "select" ? this.elements[0]?.getAttribute("value") : undefined;
    return this.#value ?? this.getAttribute("value") ?? first ?? "";
  }

  set value(value: string) {
    this.#value = value;
  }

  get elements(): FakeElement[] {
    return this.children.filter((child) => child instanceof FakeElement);
  }

  get disabled(): boolean {
    return this.#disabled;
  }

  set disabled(disabled: boolean) {
    this.#disabled = disabled;
    this.#document.changed("disabled");
  }

  append(...children: (FakeElement | string)[]): void {
    for (const child of children) if (child instanceof FakeElement) child.parent = this;
    this.children.push(...children);
    this.#document.changed();
  }

  prepend(...children: (FakeElement | string)[]): void {
    for (const child of children) if (child instanceof FakeElement) child.parent = this;
    this.children.unshift(...children);
  }

  before(...children: (FakeElement | string)[]): void {
    const { parent } = this;
    parent?.replaceChildren(...parent.children.flatMap((child) => (child === this ? [...children, child] : [child])));
  }

  replaceChildren(...children: (FakeElement | string)[]): void {
    for (const child of this.children) if (child instanceof FakeElement) child.parent = undefined;
    this.children = [];
    this.append(...children);
  }

  remove(): void {
    if (this.parent) this.parent.children = this.parent.children.filter((child) => child !== this);
    this.parent = undefined;
    this.#document.changed();
  }

  get textContent(): string {
    return this.children.map((child) => (typeof child === "string" ? child : child.textContent)).join("");
  }

  set textContent(text: string) {
    this.children = [text];
    this.#document.changed();
  }

  /** Every element under this one, in the document's order. */
  get all(): FakeElement[] {
    return this.elements.flatMap((child) => [child, ...child.all]);
  }

  get parentNode(): FakeElement | undefined {
    return this.parent;
  }

  /** Whether `other` is this element or under it. */
  contains(other: FakeElement | null | undefined): boolean {
    for (let at = other ?? undefined; at; at = at.parent) if (at === this) return true;
    return false;
  }

  /** Whether it is there to be seen: neither it nor what it is in is hidden, and it is in no part of the page that is closed, but for what opens that. */
  checkVisibility(): boolean {
    const { parent } = this;
    const isShut = parent?.tagName === "details" && !parent.attributes.has("open") && this.tagName !== "summary";
    return !this.hidden && !isShut && (parent?.checkVisibility() ?? true);
  }

  get parentElement(): FakeElement | undefined {
    return this.parent;
  }

  /** The first element under this one by tag. */
  querySelector(tags: string): FakeElement | null {
    return this.querySelectorAll(tags)[0] ?? null;
  }

  /** Elements under this one by tag: `"input, select, button"`. */
  querySelectorAll(tags: string): FakeElement[] {
    const wanted = tags.split(",").map((tag) => tag.trim());
    return this.all.filter((element) => wanted.includes(element.tagName));
  }

  addEventListener(type: string, run: Listener, options: { once?: boolean } = {}): void {
    this.#listeners.set(type, [...(this.#listeners.get(type) ?? []), { run, once: options.once === true }]);
  }

  /** Tells this element's listeners of an event, and resolves to the event. */
  dispatch(type: string, with_: Json = {}): Json {
    let stopped = false;
    const event = { type, defaultPrevented: false, preventDefault: () => void (event.defaultPrevented = true), stopImmediatePropagation: () => void (stopped = true), ...with_ };
    const listeners = this.#listeners.get(type) ?? [];
    this.#listeners.set(type, listeners.filter(({ once }) => !once));
    for (const { run } of listeners) if (!stopped) run(event);
    const handler = (this as unknown as Record<string, unknown>)[`on${type}`];
    if (typeof handler === "function") handler.call(this, event);
    // What is typed in a field is heard of by whatever it is in.
    if (type === "input") this.parent?.dispatch(type, { target: this, ...with_ });
    return event;
  }

  click(): void {
    if (!this.disabled) this.dispatch("click");
  }

  /** Whether every field under this form that has to be filled in is. */
  reportValidity(): boolean {
    const asked = (field: FakeElement) => (field as unknown as { required?: boolean }).required ?? field.attributes.has("required");
    return this.querySelectorAll("input, select").every((field) => field.disabled || !asked(field) || field.value !== "");
  }

  /** Gives it the keyboard, as a browser does: nothing that is disabled or not to be seen takes it, and what it is in hears of it. */
  focus(): void {
    if (this.disabled || !this.checkVisibility()) return;
    this.#document.activeElement = this;
    for (let at: FakeElement | undefined = this; at; at = at.parent) at.dispatch("focusin", { target: this });
  }

  blur(): void {
    if (this.#document.activeElement === this) this.#document.activeElement = undefined;
  }

  /** Opens it as a browser does a long one: scrolled to its end, where what it gives the focus is. */
  showModal(): void {
    this.shows++;
    this.open = true;
    this.scrollTop = this.children.length > 0 ? 4060 : 0;
  }

  /** Closes it now, and tells of it after, as a browser does: what closed may be open again by then. */
  close(): void {
    this.open = false;
    queueMicrotask(() => this.dispatch("close"));
  }
}

export class FakeDocument {
  activeElement: FakeElement | undefined;
  /** Whether the window has the focus: the page, or a frame of the page's. */
  focused = true;
  hasFocus = () => this.focused;
  /** What listens to the window itself. */
  readonly heard: [type: string, run: Listener][] = [];
  /** Tells the window's listeners of something of the window's own. */
  tell(type: string): void {
    for (const [heard, run] of this.heard) if (heard === type) run({ type, target: globalThis });
  }
  /** What watches the page for a change of what stands in it, each with the attributes it hears of. */
  readonly watching = new Map<() => void, readonly string[]>();
  readonly #told = new Set<() => void>();
  /** Tells them of a change, of `attribute` where it is one's, once the step that made it is over, as a browser does, however many it made. */
  changed(attribute?: string): void {
    const isFirst = this.#told.size === 0;
    for (const [run, hears] of this.watching) if (attribute === undefined || hears.includes(attribute)) this.#told.add(run);
    if (isFirst && this.#told.size > 0) queueMicrotask(() => {
      const told = [...this.#told];
      this.#told.clear();
      for (const run of told) run();
    });
  }
  readonly body = new FakeElement(this, "body");
  /** Every element ever made, mounted or not. */
  readonly made: FakeElement[] = [];
  createElement = (tag: string) => {
    const element = new FakeElement(this, tag);
    this.made.push(element);
    return element;
  };
  /** A drawing's element is one as any other here. */
  createElementNS = (_of: string, tag: string) => this.createElement(tag);
}

/**
 * A window a guard watches: what `heard` hears of it, and whether it is
 * `away`, without the focus. `look()` is the guard looking whether it is,
 * as it does again and again, and `soon()` what it put off for a moment.
 * `blur()` and `focus()` are the window's own, as a browser tells of them.
 */
export function watchedBy(heard: FakeElement) {
  const looks: (() => void)[] = [];
  let later: (() => void)[] = [];
  const window = {
    away: false,
    addEventListener: (type: string, run: (event: Event) => void) => heard.addEventListener(type, run as unknown as Listener),
    setInterval: (run: () => void) => looks.push(run),
    setTimeout: (run: () => void) => later.push(run),
    look: () => looks.forEach((run) => run()),
    soon() {
      const due = later;
      later = [];
      for (const run of due) run();
    },
    blur: () => void heard.dispatch("blur", { target: window }),
    focus: () => void heard.dispatch("focus", { target: window }),
  };
  return window;
}

/**
 * A person's hands on a page a guard watches, which hears of them as
 * `watched` does: pointers and keys as a browser tells of them, each with
 * the click a browser makes of it, where the page did not prevent that.
 */
export function hand(watched: FakeElement) {
  const key = (type: string, on: FakeElement, key: string, code: string, repeat = false, metaKey = false) => watched.dispatch(type, { target: on, key, code, repeat, metaKey });
  /** The mouse is pointer 1, and any other is a finger. */
  const pointer = (type: string, target: FakeElement, pointerId: number, button: number) => void watched.dispatch(type, { target, pointerId, pointerType: pointerId === 1 ? "mouse" : "touch", button });
  return {
    /** A pointer goes down on `on`: the mouse's left button, unless it is another pointer or the middle button (1). */
    down: (on: FakeElement, pointerId = 1, button = 0) => pointer("pointerdown", on, pointerId, button),
    /** It comes up over `on`, which a browser clicks where it went down there too, and says which pointer did. */
    up(on: FakeElement, pointerId = 1, button = 0): Json {
      pointer("pointerup", on, pointerId, button);
      return on.dispatch(button === 1 ? "auxclick" : "click", { pointerId, button, detail: 1 });
    },
    /** It comes up somewhere else, or is taken away: a browser clicks nothing. */
    off: (on: FakeElement, pointerId = 1, type = "pointerup") => pointer(type, on, pointerId, 0),
    /** The mouse moves over `on`, with what it holds: nothing, or the left button (1). */
    moves: (on: FakeElement, buttons = 0) => void watched.dispatch("pointermove", { target: on, pointerId: 1, pointerType: "mouse", buttons }),
    /** The browser says of the mouse alone that `button` went down on `on`, as it does right after it said so of its pointer. `buttons` are all that are held then. */
    mouse: (on: FakeElement, button = 0, buttons = [1, 4, 2][button]) => void watched.dispatch("mousedown", { target: on, button, buttons }),
    /** Enter goes down on `on`, or is still down: a browser clicks a button at each. `clicks` is what it clicks, where that is another: a form's key, for a field. `code` is which Enter key it is, and `metaKey` whether the command key is held with it. */
    enter(on: FakeElement, repeat = false, clicks = on, code = "Enter", metaKey = false): Json {
      const went = key("keydown", on, "Enter", code, repeat, metaKey);
      if (!went.defaultPrevented) clicks.dispatch("click", { pointerId: -1, detail: 0 });
      return went;
    },
    /** A key that presses nothing goes down on `on` and comes up, as a letter does. */
    types(on: FakeElement, letter: string): Json {
      const went = key("keydown", on, letter, `Key${letter.toUpperCase()}`);
      key("keyup", on, letter, `Key${letter.toUpperCase()}`);
      return went;
    },
    /** Escape goes down in `dialog`, or is still down: a browser cancels the dialog at each. */
    escape(dialog: FakeElement, repeat = false): void {
      if (!key("keydown", dialog, "Escape", "Escape", repeat).defaultPrevented) dialog.dispatch("cancel");
    },
    /** Space goes down on `on`, or is still down. */
    space: (on: FakeElement, repeat = false) => void key("keydown", on, " ", "Space", repeat),
    /** A key comes up over `on`. A browser clicks a button that Space comes up on. */
    release(on: FakeElement, pressed: "Enter" | " " | "Escape", code = pressed === " " ? "Space" : pressed) {
      const came = key("keyup", on, pressed, code);
      if (pressed === " " && on.tagName === "button" && !came.defaultPrevented) on.dispatch("click", { pointerId: -1, detail: 0 });
    },
  };
}

/** Makes `document` a fake one at an address of its own, and resolves to it. */
export function fakeDocument(): FakeDocument {
  const document = new FakeDocument();
  (globalThis as Json).location = { origin: "https://home.example" };
  (globalThis as Json).document = document;
  (globalThis as Json).addEventListener = (type: string, run: Listener) => void document.heard.push([type, run]);
  (globalThis as Json).requestAnimationFrame = (run: () => void) => setImmediate(run);
  (globalThis as Json).MutationObserver = class {
    readonly #run: () => void;
    constructor(run: () => void) {
      this.#run = run;
    }
    observe(_: unknown, { attributeFilter = [] }: { attributeFilter?: string[] }): void {
      document.watching.set(this.#run, attributeFilter);
    }
  };
  return document;
}
